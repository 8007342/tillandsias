//! 2949-5itv: lane teardown keeps the inference logs.
//!
//! yoga's e2e (#2549, linux-small-npu) could not say which model served each
//! turn: the router.decision spans lived only inside the `--rm` forge, and the
//! lemond log only in `tillandsias-inference`, and the last-lane teardown
//! removed both. Now the opencode forge appends its spans to a host-mounted
//! NDJSON file (unless the curated metrics socket already takes them), and
//! the teardown, BEFORE it removes anything, writes into the lane log (stderr)
//! and `<state>/lane-logs/<project>/last-teardown.log`:
//!
//! - one compact line per turn (ts, turn, model served, class, reason,
//!   tokens), the last [`MAX_DECISIONS`] only;
//! - the last [`LEMOND_TAIL_LINES`] lines of `podman logs tillandsias-inference`,
//!   token-like strings redacted;
//! - one `note:` line saying what was and was not captured.
//!
//! Best effort: a missing file or a container already gone is a note, never a
//! failure, and the podman read is bounded by [`LEMOND_TIMEOUT`].
//!
//! @trace order:2949-5itv, spec:inference-container

use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// In-forge mount point of the per-project lane-log directory.
pub(crate) const FORGE_LANE_LOG_DIR: &str = "/run/host/tillandsias-lane-log";
/// The router's NDJSON sink inside that directory.
pub(crate) const DECISIONS_FILE: &str = "router-decisions.ndjson";
/// The capture the last teardown wrote (overwritten each time).
pub(crate) const LAST_TEARDOWN_FILE: &str = "last-teardown.log";
/// At most this many decisions are summarized.
pub(crate) const MAX_DECISIONS: usize = 500;
/// At most this many trailing bytes of the decisions file are read.
pub(crate) const MAX_DECISION_BYTES: u64 = 4 * 1024 * 1024;
/// Lines of lemond's container log kept.
pub(crate) const LEMOND_TAIL_LINES: usize = 200;
/// Bound on the `podman logs` read.
pub(crate) const LEMOND_TIMEOUT: Duration = Duration::from_secs(10);
/// The container whose log is lemond's.
pub(crate) const INFERENCE_CONTAINER: &str = "tillandsias-inference";

const PREFIX: &str = "[tillandsias] lane-logs:";

/// Host directory for `project`'s lane logs.
pub(crate) fn host_dir(project: &str) -> PathBuf {
    tillandsias_core::config::state_dir()
        .join("lane-logs")
        .join(project)
}

/// The forge env value naming the in-forge decisions file.
pub(crate) fn forge_decisions_file() -> String {
    format!("{FORGE_LANE_LOG_DIR}/{DECISIONS_FILE}")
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

fn field(v: &serde_json::Value, k: &str) -> String {
    match v.get(k) {
        Some(serde_json::Value::String(s)) if !s.is_empty() => redact_line(s),
        Some(serde_json::Value::Number(n)) => n.to_string(),
        Some(serde_json::Value::Bool(b)) => b.to_string(),
        _ => "-".into(),
    }
}

/// One compact line for a router.decision span; `None` for anything else.
pub(crate) fn summarize_decision(turn: usize, line: &str) -> Option<String> {
    let v: serde_json::Value = serde_json::from_str(line.trim()).ok()?;
    if v.get("kind").and_then(|k| k.as_str()) != Some("router.decision") {
        return None;
    }
    let ts = v
        .get("ts_ms")
        .and_then(|t| t.as_i64())
        .and_then(chrono::DateTime::from_timestamp_millis)
        .map(|d| d.format("%Y-%m-%dT%H:%M:%SZ").to_string())
        .unwrap_or_else(|| "-".into());
    let class = match field(&v, "class") {
        c if c == "-" => field(&v, "lane"),
        c => c,
    };
    let reason = ["refusal", "cold_refused", "retry_reason", "note"]
        .iter()
        .map(|k| field(&v, k))
        .find(|r| r != "-")
        .unwrap_or_else(|| "-".into());
    Some(format!(
        "router.decision ts={ts} turn={turn} model={} class={class} role={} outcome={} reason={reason} tokens_in={} tokens_out={} latency_ms={}",
        field(&v, "model"),
        field(&v, "role"),
        field(&v, "outcome"),
        field(&v, "tokens_in"),
        field(&v, "tokens_out"),
        field(&v, "latency_ms"),
    ))
}

/// Summaries of the last [`MAX_DECISIONS`] spans in `ndjson`, plus the total seen.
pub(crate) fn summarize_decisions(ndjson: &str) -> (Vec<String>, usize) {
    let lines: Vec<&str> = ndjson.lines().filter(|l| !l.trim().is_empty()).collect();
    let total = lines.len();
    let skip = total.saturating_sub(MAX_DECISIONS);
    let out = lines
        .iter()
        .enumerate()
        .skip(skip)
        .filter_map(|(i, l)| summarize_decision(i + 1, l))
        .collect();
    (out, total)
}

const SECRET_KEYS: [&str; 7] = [
    "token",
    "secret",
    "password",
    "passwd",
    "apikey",
    "api_key",
    "authorization",
];
const SECRET_PREFIXES: [&str; 7] = [
    "hf_",
    "sk-",
    "ghp_",
    "gho_",
    "ghs_",
    "github_pat_",
    "glpat-",
];
const REDACTED: &str = "[redacted]";

fn is_secret_key(k: &str) -> bool {
    let k = k.to_ascii_lowercase().replace('-', "_");
    SECRET_KEYS.iter().any(|s| k.contains(s)) || k.ends_with("api_key") || k == "key"
}

fn tokenish(run: &str) -> bool {
    if SECRET_PREFIXES.iter().any(|p| run.starts_with(p)) && run.len() >= 12 {
        return true;
    }
    run.len() >= 32
        && run.chars().any(|c| c.is_ascii_digit())
        && run.chars().any(|c| c.is_ascii_alphabetic())
}

fn redact_runs(word: &str) -> String {
    let is_run =
        |c: char| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '+' | '/' | '=');
    let mut out = String::new();
    let mut run = String::new();
    for c in word.chars() {
        if is_run(c) {
            run.push(c);
        } else {
            out.push_str(if tokenish(&run) { REDACTED } else { &run });
            run.clear();
            out.push(c);
        }
    }
    out.push_str(if tokenish(&run) { REDACTED } else { &run });
    out
}

/// Redact anything token-like from one log line: `Bearer <x>`, `<secret-key>=<x>`
/// / `<secret-key>: <x>`, known token prefixes, and long mixed alphanumeric runs.
pub(crate) fn redact_line(line: &str) -> String {
    let mut out: Vec<String> = Vec::new();
    let mut redact_next = false;
    for word in line.split(' ') {
        if redact_next && !word.is_empty() {
            if word.eq_ignore_ascii_case("bearer") || word.eq_ignore_ascii_case("basic") {
                out.push(word.to_string());
                continue; // the value follows the scheme
            }
            out.push(REDACTED.into());
            redact_next = false;
            continue;
        }
        if word.eq_ignore_ascii_case("bearer") || word.eq_ignore_ascii_case("basic") {
            redact_next = true;
            out.push(word.to_string());
            continue;
        }
        let trimmed = word.trim_matches(|c: char| c == '"' || c == '\'' || c == ',');
        if let Some(key) = trimmed.strip_suffix(':').filter(|k| is_secret_key(k)) {
            let _ = key;
            redact_next = true;
            out.push(word.to_string());
            continue;
        }
        if let Some(pos) = word.find(['=', ':']) {
            let key = word[..pos]
                .trim_matches(|c: char| !c.is_ascii_alphanumeric() && c != '_' && c != '-');
            if !key.is_empty() && is_secret_key(key) && pos + 1 < word.len() {
                out.push(format!("{}{REDACTED}", &word[..=pos]));
                continue;
            }
        }
        out.push(redact_runs(word));
    }
    out.join(" ")
}

/// The last [`LEMOND_TAIL_LINES`] lines of `log`, redacted.
pub(crate) fn lemond_tail(log: &str) -> Vec<String> {
    let lines: Vec<&str> = log.lines().collect();
    let skip = lines.len().saturating_sub(LEMOND_TAIL_LINES);
    lines[skip..].iter().map(|l| redact_line(l)).collect()
}

/// Build the capture: per-turn decision lines, the lemond tail, one note line.
/// `decisions`: the NDJSON text, or why it is missing. `lemond`: the container
/// log text, or why it could not be read.
pub(crate) fn render(
    decisions: Result<String, String>,
    lemond: Result<String, String>,
) -> Vec<String> {
    let mut out = Vec::new();
    let mut notes = Vec::new();
    match decisions {
        Ok(text) => {
            let (lines, total) = summarize_decisions(&text);
            notes.push(format!(
                "decisions={} of {total} (bound {MAX_DECISIONS})",
                lines.len()
            ));
            out.extend(lines.into_iter().map(|l| format!("{PREFIX} {l}")));
        }
        Err(why) => notes.push(format!("decisions=not-captured:{why}")),
    }
    match lemond {
        Ok(text) => {
            let tail = lemond_tail(&text);
            notes.push(format!(
                "lemond-tail={} lines (bound {LEMOND_TAIL_LINES}, redacted)",
                tail.len()
            ));
            out.extend(tail.into_iter().map(|l| format!("{PREFIX} lemond| {l}")));
        }
        Err(why) => notes.push(format!("lemond-tail=not-captured:{why}")),
    }
    out.push(format!("{PREFIX} note:captured {}", notes.join(" ")));
    out
}

/// Read the decisions file under `dir` (bounded) and empty it for the next lane.
pub(crate) fn take_decisions(dir: &Path, metrics_socket: bool) -> Result<String, String> {
    let path = dir.join(DECISIONS_FILE);
    match read_tail(&path, MAX_DECISION_BYTES) {
        Ok(text) => {
            let _ = std::fs::write(&path, b"");
            Ok(text)
        }
        Err(_) if metrics_socket => Err("in-metrics-digest".into()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Err("no-decision-file".into()),
        Err(e) => Err(format!("unreadable:{}", e.kind())),
    }
}

/// Write `lines` to the lane log (stderr) and to `dir/last-teardown.log`.
pub(crate) fn persist(dir: &Path, lines: &[String]) {
    for l in lines {
        eprintln!("{l}");
    }
    let _ = std::fs::create_dir_all(dir);
    let mut body = lines.join("\n");
    body.push('\n');
    if let Err(e) = std::fs::write(dir.join(LAST_TEARDOWN_FILE), body) {
        eprintln!(
            "{PREFIX} note:last-teardown-file-not-written ({})",
            e.kind()
        );
    }
}

/// Fetch lemond's container log through podman, bounded by [`LEMOND_TIMEOUT`].
async fn fetch_lemond(client: &tillandsias_podman::PodmanClient) -> Result<String, String> {
    let argv: Vec<String> = [
        "logs",
        "--tail",
        &LEMOND_TAIL_LINES.to_string(),
        INFERENCE_CONTAINER,
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    match tokio::time::timeout(
        LEMOND_TIMEOUT,
        client.execute(tillandsias_podman::OperationKind::Logs, &argv),
    )
    .await
    {
        Err(_) => Err(format!("timeout-{}s", LEMOND_TIMEOUT.as_secs())),
        Ok(Err(_)) => Err(format!("{INFERENCE_CONTAINER}-gone-or-unreadable")),
        Ok(Ok(out)) if out.status.is_some_and(|s| s != 0) => {
            Err(format!("{INFERENCE_CONTAINER}-gone-or-unreadable"))
        }
        // podman logs replays the container's stdout and stderr separately.
        Ok(Ok(out)) => Ok(format!("{}{}", out.stdout, out.stderr)),
    }
}

/// Teardown hook: capture before the lane's containers are removed. Never fails.
pub(crate) async fn capture_before_teardown(
    client: &tillandsias_podman::PodmanClient,
    project: &str,
) {
    let dir = host_dir(project);
    let socket = std::env::var("TILLANDSIAS_CURATED_METRICS").ok().as_deref() == Some("1");
    let decisions = take_decisions(&dir, socket);
    let lemond = fetch_lemond(client).await;
    persist(&dir, &render(decisions, lemond));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn span(i: usize, model: &str) -> String {
        format!(
            r#"{{"v":1,"kind":"router.decision","session":"s","trace":"t-{i}","lane":"chat","role":"CODE","model":"{model}","class":"CODE","outcome":"ok","ts_ms":1766148000000,"tokens_in":{i},"tokens_out":7,"latency_ms":10}}"#
        )
    }

    /// Arm 1: decisions and the lemond tail land in the lane log, per turn.
    #[test]
    fn decisions_and_lemond_tail_are_captured_into_the_lane_log() {
        let t = tempfile::tempdir().unwrap();
        let nd = format!(
            "{}\n{}\n",
            span(1, "Qwen3-4B-GGUF"),
            span(2, "Qwen3-4B-NPU")
        );
        std::fs::write(t.path().join(DECISIONS_FILE), nd).unwrap();
        let lines = render(
            take_decisions(t.path(), false),
            Ok("lemond: loaded Qwen3-4B-NPU\nllama: offloaded 37/37 layers to GPU\n".into()),
        );
        persist(t.path(), &lines);
        let log = std::fs::read_to_string(t.path().join(LAST_TEARDOWN_FILE)).unwrap();
        assert!(
            log.contains("turn=1 model=Qwen3-4B-GGUF class=CODE"),
            "{log}"
        );
        assert!(log.contains("turn=2 model=Qwen3-4B-NPU"), "{log}");
        assert!(log.contains("ts=2025-12-19T12:40:00Z"), "{log}");
        assert!(
            log.contains("lemond| llama: offloaded 37/37 layers to GPU"),
            "{log}"
        );
        assert!(log.contains("note:captured decisions=2 of 2"), "{log}");
        assert!(log.contains("lemond-tail=2 lines"), "{log}");
        // emptied for the next lane
        assert_eq!(
            std::fs::read_to_string(t.path().join(DECISIONS_FILE)).unwrap(),
            ""
        );
    }

    /// Arm 2: containers already gone (and no decision file) -> a note, no failure.
    #[test]
    fn containers_already_gone_leave_a_note_and_teardown_proceeds() {
        let t = tempfile::tempdir().unwrap();
        let lines = render(
            take_decisions(t.path(), false),
            Err(format!("{INFERENCE_CONTAINER}-gone-or-unreadable")),
        );
        assert_eq!(lines.len(), 1, "{lines:?}");
        assert!(
            lines[0].contains("decisions=not-captured:no-decision-file"),
            "{lines:?}"
        );
        assert!(
            lines[0].contains("lemond-tail=not-captured:tillandsias-inference-gone-or-unreadable"),
            "{lines:?}"
        );
        persist(&t.path().join("fresh"), &lines);
        assert!(t.path().join("fresh").join(LAST_TEARDOWN_FILE).is_file());
    }

    /// Arm 3: the bounds hold (last 500 decisions, last 200 lemond lines).
    #[test]
    fn the_capture_bound_is_respected() {
        let nd: String = (1..=MAX_DECISIONS + 37)
            .map(|i| span(i, "m") + "\n")
            .collect();
        let log: String = (1..=LEMOND_TAIL_LINES + 50)
            .map(|i| format!("line {i}\n"))
            .collect();
        let lines = render(Ok(nd), Ok(log));
        let decisions: Vec<_> = lines
            .iter()
            .filter(|l| l.contains("router.decision"))
            .collect();
        let lemond: Vec<_> = lines.iter().filter(|l| l.contains("lemond| ")).collect();
        assert_eq!(decisions.len(), MAX_DECISIONS);
        assert!(decisions[0].contains("turn=38 "), "{}", decisions[0]);
        assert_eq!(lemond.len(), LEMOND_TAIL_LINES);
        assert!(lemond[0].ends_with("lemond| line 51"), "{}", lemond[0]);
        assert!(lines.last().unwrap().contains(&format!(
            "decisions={MAX_DECISIONS} of {}",
            MAX_DECISIONS + 37
        )));
        // the byte bound on the file read drops the partial first line
        let t = tempfile::tempdir().unwrap();
        let p = t.path().join("f");
        std::fs::write(&p, "aaaa\nbbbb\ncccc\n").unwrap();
        assert_eq!(read_tail(&p, 8).unwrap(), "cccc\n");
    }

    /// Arm 4: a token-like string in the lemond log is redacted.
    #[test]
    fn a_token_like_string_in_the_lemond_log_is_redacted() {
        let log = "GET /api/v1/models Authorization: Bearer abc123secretvalue\n\
                   HF_TOKEN=hf_AbCdEfGhIjKlMnOpQrStUv fetching\n\
                   key 9f8e7d6c5b4a39281706f5e4d3c2b1a0ffeeddcc used\n\
                   api_key: plainvalue\n\
                   loaded Qwen3-4B-GGUF on port 13305\n";
        let lines = render(Err("no-decision-file".into()), Ok(log.into()));
        let all = lines.join("\n");
        for secret in [
            "abc123secretvalue",
            "hf_AbCdEfGhIjKlMnOpQrStUv",
            "9f8e7d6c5b4a39281706f5e4d3c2b1a0ffeeddcc",
            "plainvalue",
        ] {
            assert!(!all.contains(secret), "{secret} leaked: {all}");
        }
        assert!(all.contains("Bearer [redacted]"), "{all}");
        assert!(all.contains("HF_TOKEN=[redacted]"), "{all}");
        assert!(all.contains("loaded Qwen3-4B-GGUF on port 13305"), "{all}");
    }
}
