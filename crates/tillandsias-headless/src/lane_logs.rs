//! 2949-5itv: lane teardown keeps ONE aggregate summary, nothing per-turn.
//!
//! yoga's e2e (#2549, linux-small-npu) could not say which model served the
//! lane's turns: the router.decision spans lived only inside the `--rm` forge.
//! Forge and agent logs are ephemeral by design because they may carry PII
//! (ruling 2026-10-27), and the operator decided on 2026-12-19 (memo's
//! session): "Summary only". Only non-PII counts survive a forge's shutdown.
//!
//! So the opencode forge appends its spans to a per-forge host directory
//! (`<state>/lane-logs/<project>/decisions/<instance>/`, unless the curated
//! metrics socket already takes them), and the lane teardown:
//!
//! 1. folds every decisions file into one [`Summary`]: counts by outcome, by
//!    class and by model, token totals, turn count, first/last ts, and the
//!    last [`MAX_REFUSALS`] refusal codes that match a strict machine-token
//!    grammar ([`is_machine_token`]). Free text, paths and prompts never get
//!    in: anything off-grammar is counted as `other` or dropped;
//! 2. writes that single line to the lane log (stderr) and to
//!    `<state>/lane-logs/<project>/last-teardown.log` (nothing else there);
//! 3. truncates and removes the decisions files and their directory.
//!
//! A crash before teardown cannot leave the per-turn file forever: the next
//! forge start of the same instance summarises and removes the orphan first
//! ([`sweep_orphan`]). No container log (lemond) is read at all.
//!
//! @trace order:2949-5itv, spec:inference-container

use std::collections::BTreeMap;
use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::{Path, PathBuf};

/// In-forge mount point of the per-forge decisions directory.
pub(crate) const FORGE_LANE_LOG_DIR: &str = "/run/host/tillandsias-lane-log";
/// The router's NDJSON sink inside that directory.
pub(crate) const DECISIONS_FILE: &str = "router-decisions.ndjson";
/// Per-forge decisions directories live under this subdirectory.
pub(crate) const DECISIONS_SUBDIR: &str = "decisions";
/// The summary the last teardown wrote (overwritten each time).
pub(crate) const LAST_TEARDOWN_FILE: &str = "last-teardown.log";
/// At most this many trailing bytes of a decisions file are read.
pub(crate) const MAX_DECISION_BYTES: u64 = 4 * 1024 * 1024;
/// Refusal codes kept (the most recent ones).
pub(crate) const MAX_REFUSALS: usize = 10;
/// Distinct keys per count map; further distinct values fold into `other`.
pub(crate) const MAX_KEYS: usize = 16;

const PREFIX: &str = "[tillandsias] lane-logs:";
const OTHER: &str = "other";

/// Host directory for `project`'s lane logs.
pub(crate) fn host_dir(project: &str) -> PathBuf {
    tillandsias_core::config::state_dir()
        .join("lane-logs")
        .join(project)
}

/// Path-safe forge instance name (`default` when unset or not safe).
pub(crate) fn instance_name(raw: Option<&str>) -> String {
    match raw {
        Some(s)
            if !s.is_empty()
                && s.len() <= 64
                && !s.starts_with('.')
                && s.chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.')) =>
        {
            s.to_string()
        }
        _ => "default".into(),
    }
}

/// Host directory the forge `instance` writes its decisions into.
pub(crate) fn forge_decisions_dir(lane_dir: &Path, instance: &str) -> PathBuf {
    lane_dir.join(DECISIONS_SUBDIR).join(instance)
}

/// The forge env value naming the in-forge decisions file.
pub(crate) fn forge_decisions_file() -> String {
    format!("{FORGE_LANE_LOG_DIR}/{DECISIONS_FILE}")
}

/// Strict machine-token grammar for refusal codes: lowercase segments of
/// `[a-z0-9_.-]` joined by `:`, 1..=8 segments, each starting alphanumeric,
/// at most 96 bytes. No spaces, no `/`, no uppercase: free text and paths fail.
pub(crate) fn is_machine_token(s: &str) -> bool {
    if s.is_empty() || s.len() > 96 {
        return false;
    }
    let segs: Vec<&str> = s.split(':').collect();
    segs.len() <= 8
        && segs.iter().all(|seg| {
            seg.chars()
                .next()
                .is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
                && seg.chars().all(|c| {
                    c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '_' | '.' | '-')
                })
        })
}

/// Grammar for count keys (model ids, classes, outcomes): `[A-Za-z0-9_.-]`,
/// 1..=64 bytes. Anything else counts as `other`.
fn is_label(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-'))
}

/// The aggregate kept from a lane's decisions: counts only, no text.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Summary {
    pub turns: u64,
    pub first_ts_ms: Option<i64>,
    pub last_ts_ms: Option<i64>,
    pub tokens_in: u64,
    pub tokens_out: u64,
    pub by_outcome: BTreeMap<String, u64>,
    pub by_class: BTreeMap<String, u64>,
    pub by_model: BTreeMap<String, u64>,
    /// Most recent last, at most [`MAX_REFUSALS`].
    pub refusals: Vec<String>,
    /// Refusal values dropped by the token grammar.
    pub refusals_dropped: u64,
}

fn bump(map: &mut BTreeMap<String, u64>, key: Option<&str>) {
    let key = match key {
        None => "-",
        Some(k) if is_label(k) => k,
        Some(_) => OTHER,
    };
    let key = if map.contains_key(key) || map.len() < MAX_KEYS {
        key
    } else {
        OTHER
    };
    *map.entry(key.to_string()).or_default() += 1;
}

impl Summary {
    /// Fold one NDJSON line; anything but a router.decision span is ignored.
    pub(crate) fn add_line(&mut self, line: &str) {
        let Ok(v) = serde_json::from_str::<serde_json::Value>(line.trim()) else {
            return;
        };
        if v.get("kind").and_then(|k| k.as_str()) != Some("router.decision") {
            return;
        }
        let s = |k: &str| v.get(k).and_then(|x| x.as_str()).filter(|x| !x.is_empty());
        self.turns += 1;
        if let Some(ts) = v.get("ts_ms").and_then(|t| t.as_i64()) {
            self.first_ts_ms = Some(self.first_ts_ms.map_or(ts, |f| f.min(ts)));
            self.last_ts_ms = Some(self.last_ts_ms.map_or(ts, |l| l.max(ts)));
        }
        self.tokens_in += v.get("tokens_in").and_then(|t| t.as_u64()).unwrap_or(0);
        self.tokens_out += v.get("tokens_out").and_then(|t| t.as_u64()).unwrap_or(0);
        bump(&mut self.by_outcome, s("outcome"));
        bump(&mut self.by_class, s("class").or_else(|| s("lane")));
        bump(&mut self.by_model, s("model"));
        for k in ["refusal", "cold_refused", "retry_reason", "reason"] {
            if let Some(r) = s(k) {
                if is_machine_token(r) {
                    self.refusals.push(r.to_string());
                    if self.refusals.len() > MAX_REFUSALS {
                        self.refusals.remove(0);
                    }
                } else {
                    self.refusals_dropped += 1;
                }
            }
        }
    }

    pub(crate) fn add_ndjson(&mut self, text: &str) {
        text.lines().for_each(|l| self.add_line(l));
    }

    /// The one persisted line.
    pub(crate) fn render(&self, source: &str) -> String {
        let ts = |t: Option<i64>| {
            t.and_then(chrono::DateTime::from_timestamp_millis)
                .map(|d| d.format("%Y-%m-%dT%H:%M:%SZ").to_string())
                .unwrap_or_else(|| "-".into())
        };
        let map = |m: &BTreeMap<String, u64>| {
            if m.is_empty() {
                "-".to_string()
            } else {
                m.iter()
                    .map(|(k, n)| format!("{k}={n}"))
                    .collect::<Vec<_>>()
                    .join(",")
            }
        };
        let refusals = if self.refusals.is_empty() {
            "-".to_string()
        } else {
            self.refusals.join(",")
        };
        format!(
            "{PREFIX} summary source={source} turns={} first_ts={} last_ts={} tokens_in={} tokens_out={} by_outcome={} by_class={} by_model={} last_refusals={refusals} refusals_dropped={}",
            self.turns,
            ts(self.first_ts_ms),
            ts(self.last_ts_ms),
            self.tokens_in,
            self.tokens_out,
            map(&self.by_outcome),
            map(&self.by_class),
            map(&self.by_model),
            self.refusals_dropped,
        )
    }
}

/// Read the trailing `max_bytes` of `path`, dropping a partial first line.
fn read_tail(path: &Path, max_bytes: u64) -> std::io::Result<String> {
    let mut f = std::fs::File::open(path)?;
    let len = f.metadata()?.len();
    let start = len.saturating_sub(max_bytes);
    f.seek(SeekFrom::Start(start))?;
    let mut buf = Vec::new();
    f.read_to_end(&mut buf)?;
    let mut text = String::from_utf8_lossy(&buf).into_owned();
    if start > 0 {
        text = text
            .split_once('\n')
            .map(|(_, r)| r.to_string())
            .unwrap_or_default();
    }
    Ok(text)
}

/// Truncate then remove one per-turn file (best effort).
fn destroy(path: &Path) {
    let _ = std::fs::write(path, b"");
    let _ = std::fs::remove_file(path);
}

/// Fold and destroy the decisions file in one per-forge dir, then the dir.
/// Returns whether a file was found.
fn take_forge_dir(dir: &Path, summary: &mut Summary) -> bool {
    let path = dir.join(DECISIONS_FILE);
    let found = match read_tail(&path, MAX_DECISION_BYTES) {
        Ok(text) => {
            summary.add_ndjson(&text);
            true
        }
        Err(_) => path.exists(),
    };
    destroy(&path);
    let _ = std::fs::remove_dir_all(dir);
    found
}

/// Summarise every per-forge decisions dir under `lane_dir` and remove them
/// all (the whole `decisions/` subtree). Returns the line to persist.
pub(crate) fn take_all(lane_dir: &Path, metrics_socket: bool) -> String {
    let root = lane_dir.join(DECISIONS_SUBDIR);
    let mut summary = Summary::default();
    let mut files = 0usize;
    if let Ok(rd) = std::fs::read_dir(&root) {
        for e in rd.flatten() {
            if e.path().is_dir() && take_forge_dir(&e.path(), &mut summary) {
                files += 1;
            }
        }
    }
    // Pre-rework layout kept the file directly in the lane dir: destroy it too.
    let legacy = lane_dir.join(DECISIONS_FILE);
    if let Ok(text) = read_tail(&legacy, MAX_DECISION_BYTES) {
        summary.add_ndjson(&text);
        files += 1;
    }
    destroy(&legacy);
    let _ = std::fs::remove_dir_all(&root);
    let source = match (files, metrics_socket) {
        (0, true) => "in-metrics-digest".to_string(),
        (0, false) => "no-decision-file".to_string(),
        (n, _) => format!("teardown-files-{n}"),
    };
    summary.render(&source)
}

/// Write the one summary line to the lane log (stderr) and, alone, to
/// `lane_dir/last-teardown.log`.
pub(crate) fn persist(lane_dir: &Path, line: &str) {
    eprintln!("{line}");
    let _ = std::fs::create_dir_all(lane_dir);
    if let Err(e) = std::fs::write(lane_dir.join(LAST_TEARDOWN_FILE), format!("{line}\n")) {
        eprintln!(
            "{PREFIX} note:last-teardown-file-not-written ({})",
            e.kind()
        );
    }
}

/// Forge start: an orphaned decisions file for this instance (a crash before
/// teardown) is summarised and removed before the new forge mounts the dir.
pub(crate) fn sweep_orphan(lane_dir: &Path, instance: &str) {
    let dir = forge_decisions_dir(lane_dir, instance);
    let mut summary = Summary::default();
    if dir.exists() && take_forge_dir(&dir, &mut summary) {
        persist(lane_dir, &summary.render("orphan-at-start"));
    }
}

/// Teardown hook: summarise and destroy before the lane goes. Never fails.
pub(crate) fn capture_before_teardown(project: &str) {
    let dir = host_dir(project);
    let socket = std::env::var("TILLANDSIAS_CURATED_METRICS").ok().as_deref() == Some("1");
    persist(&dir, &take_all(&dir, socket));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn span(i: usize, model: &str, outcome: &str, extra: &str) -> String {
        format!(
            r#"{{"v":1,"kind":"router.decision","session":"s","trace":"t-{i}","lane":"chat","role":"CODE","model":"{model}","class":"CODE","outcome":"{outcome}","ts_ms":{},"tokens_in":{i},"tokens_out":7,"latency_ms":10{extra}}}"#,
            1766148000000i64 + i as i64 * 1000
        )
    }

    fn seed(lane: &Path, instance: &str, body: &str) -> PathBuf {
        let d = forge_decisions_dir(lane, instance);
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join(DECISIONS_FILE), body).unwrap();
        d
    }

    /// Arm 1: the summary carries the right counts.
    #[test]
    fn the_summary_has_the_right_counts() {
        let t = tempfile::tempdir().unwrap();
        let mut nd = String::new();
        nd += &(span(1, "Qwen3-4B-GGUF", "ok", "") + "\n");
        nd += &(span(2, "Qwen3-4B-NPU", "ok", "") + "\n");
        nd += &(span(
            3,
            "Qwen3-4B-NPU",
            "refused",
            r#","refusal":"refused:router:upstream-busy:held-600s""#,
        ) + "\n");
        nd += "{\"kind\":\"other.span\"}\nnot json\n";
        seed(t.path(), "default", &nd);
        seed(t.path(), "b", &(span(4, "Qwen3-4B-GGUF", "ok", "") + "\n"));
        persist(t.path(), &take_all(t.path(), false));
        let log = std::fs::read_to_string(t.path().join(LAST_TEARDOWN_FILE)).unwrap();
        assert_eq!(log.lines().count(), 1, "{log}");
        for want in [
            "source=teardown-files-2",
            "turns=4 ",
            "first_ts=2025-12-19T12:40:01Z",
            "last_ts=2025-12-19T12:40:04Z",
            "tokens_in=10 ",
            "tokens_out=28 ",
            "by_outcome=ok=3,refused=1 ",
            "by_class=CODE=4 ",
            "by_model=Qwen3-4B-GGUF=2,Qwen3-4B-NPU=2 ",
            "last_refusals=refused:router:upstream-busy:held-600s ",
            "refusals_dropped=0",
        ] {
            assert!(log.contains(want), "missing {want}: {log}");
        }
        // refusal codes keep only the last MAX_REFUSALS
        let mut s = Summary::default();
        for i in 0..MAX_REFUSALS + 5 {
            s.add_line(&span(
                i,
                "m",
                "refused",
                &format!(r#","refusal":"refused:code-{i}""#),
            ));
        }
        assert_eq!(s.refusals.len(), MAX_REFUSALS);
        assert_eq!(s.refusals[0], "refused:code-5");
    }

    /// Arm 2: no text survives: prompt-like strings, model output and paths are never persisted.
    #[test]
    fn no_text_survives_teardown() {
        let t = tempfile::tempdir().unwrap();
        let prompt = "please refactor my secret diary for Alice";
        let path = "/home/alice/projects/diary/notes.md";
        let output = "Sure! Here is the refactored diary entry";
        let nd = [
            span(1, "m", "refused", &format!(r#","reason":"{prompt}""#)),
            span(2, "m", "refused", &format!(r#","refusal":"{path}""#)),
            span(
                3,
                prompt,
                "ok",
                &format!(r#","note":"{path}","prompt":"{prompt}""#),
            ),
            span(4, "m", path, ""),
            span(
                5,
                "m",
                "ok",
                &format!(r#","retry_reason":"{output}","output":"{output}""#),
            ),
        ]
        .join("\n");
        seed(t.path(), "default", &nd);
        persist(t.path(), &take_all(t.path(), false));
        let mut persisted = String::new();
        for e in walk(t.path()) {
            persisted += &std::fs::read_to_string(&e).unwrap_or_default();
        }
        for needle in [
            prompt,
            path,
            output,
            "Sure!",
            "refactored",
            "Alice",
            "alice",
            "diary",
            "/home",
        ] {
            assert!(!persisted.contains(needle), "{needle} leaked: {persisted}");
        }
        assert!(persisted.contains("refusals_dropped=3"), "{persisted}");
        assert!(persisted.contains("by_model=m=4,other=1"), "{persisted}");
        assert!(
            persisted.contains("by_outcome=ok=2,other=1,refused=2"),
            "{persisted}"
        );
        assert!(!is_machine_token("Refused: upstream busy"));
        assert!(!is_machine_token("refused:/etc/passwd"));
        assert!(is_machine_token("refused:router:upstream-busy:held-600s"));
    }

    fn walk(p: &Path) -> Vec<PathBuf> {
        let mut out = Vec::new();
        for e in std::fs::read_dir(p).unwrap().flatten() {
            if e.path().is_dir() {
                out.extend(walk(&e.path()));
            } else {
                out.push(e.path());
            }
        }
        out
    }

    /// Arm 3: the decisions file (and its per-forge dir) is gone after teardown.
    #[test]
    fn the_decisions_file_is_gone_after_teardown() {
        let t = tempfile::tempdir().unwrap();
        let d = seed(t.path(), "default", &(span(1, "m", "ok", "") + "\n"));
        std::fs::write(t.path().join(DECISIONS_FILE), span(2, "m", "ok", "")).unwrap();
        persist(t.path(), &take_all(t.path(), false));
        assert!(!d.exists());
        assert!(!t.path().join(DECISIONS_SUBDIR).exists());
        assert!(!t.path().join(DECISIONS_FILE).exists());
        let files: Vec<_> = walk(t.path());
        assert_eq!(files, vec![t.path().join(LAST_TEARDOWN_FILE)], "{files:?}");
    }

    /// Arm 4: an orphan left by a crash is summarised and removed at next start.
    #[test]
    fn an_orphaned_decisions_file_is_handled_at_next_start() {
        let t = tempfile::tempdir().unwrap();
        let d = seed(t.path(), "default", &(span(1, "m", "ok", "") + "\n"));
        let other = seed(t.path(), "sibling", &(span(2, "m", "ok", "") + "\n"));
        sweep_orphan(t.path(), "default");
        assert!(!d.exists());
        // a live sibling instance's file is left alone
        assert!(other.join(DECISIONS_FILE).exists());
        let log = std::fs::read_to_string(t.path().join(LAST_TEARDOWN_FILE)).unwrap();
        assert!(log.contains("source=orphan-at-start turns=1 "), "{log}");
        // nothing to sweep: no-op
        sweep_orphan(t.path(), "default");
        assert_eq!(instance_name(Some("../x")), "default");
        assert_eq!(instance_name(Some("lane-2")), "lane-2");
    }

    /// Arm 5: containers already gone (no decision file) -> a note, no failure.
    #[test]
    fn containers_already_gone_leave_a_note_and_teardown_proceeds() {
        let t = tempfile::tempdir().unwrap();
        let line = take_all(t.path(), false);
        assert!(line.contains("source=no-decision-file turns=0 "), "{line}");
        assert!(take_all(t.path(), true).contains("source=in-metrics-digest"));
        persist(&t.path().join("fresh"), &line);
        assert!(t.path().join("fresh").join(LAST_TEARDOWN_FILE).is_file());
        // the byte bound on the file read drops the partial first line
        let p = t.path().join("f");
        std::fs::write(&p, "aaaa\nbbbb\ncccc\n").unwrap();
        assert_eq!(read_tail(&p, 8).unwrap(), "cccc\n");
    }
}
