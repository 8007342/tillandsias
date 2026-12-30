// @trace order:2804-rvnj, order:682-emvg, order:682-epud, order:765-dfry, order:1119-6wn6, order:1242-4x53, order:1299-s2sv, order:801-tpxd
//
// `tillandsias-plan metrics-emit <mode> [key=value ...]` — the five append
// writers that lived in scripts/cycle-metrics.sh (`--emit-timing`,
// `--emit-context`, `--emit-timing-batch`, `--emit-tokens`, `--emit-flow`),
// with the same record bytes. A plan-binary verb rather than Lua: a metrics log
// may live in /tmp, outside the checkout Lua's fs is confined to.
//
// BEST-EFFORT IS THE CONTRACT (methodology/agent-observability.yaml): a write
// can never fail the step it measures. Every mode exits 0; an unwritable log is
// silent, as the .sh's `{ ... } 2>/dev/null || true` was. The only stdout is
// what the .sh printed (`--emit-tokens --from-transcript` echoes its line), and
// the only stderr is the .sh's minted-cycle notes.
//
// Named differences from the .sh (pinned by test-metrics-emit-parity.lua):
//   R1 replace-on-retry (tokens, flow) matches `"host":"<h>","cycle":"<c>"`
//      LITERALLY; the .sh handed it to grep as a regex, so an id holding a
//      regex metacharacter matched other rows there. Ids are sanitised tokens,
//      so the two agree for every id the fleet writes.

use std::io::Write;
use std::path::{Path, PathBuf};

fn ts() -> String {
    chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string()
}
fn ts_compact() -> String {
    chrono::Utc::now().format("%Y%m%dT%H%M%SZ").to_string()
}

/// `case "$v" in ''|*[!0-9]*) v=0 ;; esac` — the digits, verbatim, or "0".
fn digits_or_zero(v: &str) -> String {
    if !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()) {
        v.to_string()
    } else {
        "0".to_string()
    }
}

/// `${v//[\"\\]/}` then `${v//[[:cntrl:]]/_}`.
fn strip_quotes_cntrl_to_underscore(v: &str) -> String {
    v.chars()
        .filter(|c| *c != '"' && *c != '\\')
        .map(|c| if c.is_control() { '_' } else { c })
        .collect()
}
/// `${v//[\"\\<extra>]/_}` then `${v//[[:cntrl:]<space?>]/_}`.
fn underscore(v: &str, extra: &[char], space: bool) -> String {
    v.chars()
        .map(|c| {
            if c == '"'
                || c == '\\'
                || extra.contains(&c)
                || c.is_control()
                || (space && c.is_whitespace())
            {
                '_'
            } else {
                c
            }
        })
        .collect()
}

fn kv<'a>(args: &'a [String], key: &str) -> Option<&'a str> {
    // the LAST `key=` wins, as the .sh's for-loop assignment does
    let p = format!("{key}=");
    args.iter().rev().find_map(|a| a.strip_prefix(p.as_str()))
}

fn append(path: &Path, line: &str) {
    let _ = (|| -> std::io::Result<()> {
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)?;
        f.write_all(line.as_bytes())
    })();
}

fn is_checkout(p: &Path) -> bool {
    p.join(".git").exists()
}

/// The CALLER's checkout, as the .sh resolved it (its own scripts dir, then
/// PROJECT_ROOT): `--root <dir>`, else PROJECT_ROOT, else the nearest `.git` above
/// the working directory. Never the binary's location: one binary serves every
/// checkout (and a run outside any checkout must fall back, not write into the
/// checkout the binary was built in — test-gate-step-metrics-isolation arm 3).
static ROOT: std::sync::OnceLock<Option<PathBuf>> = std::sync::OnceLock::new();
fn caller_root() -> Option<PathBuf> {
    ROOT.get().cloned().flatten().or_else(|| {
        if let Ok(r) = std::env::var("PROJECT_ROOT")
            && !r.is_empty()
        {
            return Some(PathBuf::from(r));
        }
        let mut d = std::env::current_dir().ok()?;
        loop {
            if d.join(".git").exists() {
                return Some(d);
            }
            if !d.pop() {
                return None;
            }
        }
    })
}
fn process_root() -> Option<PathBuf> {
    caller_root()
}

/// A path as a JSON string, quotes included. 2974-q53a: `C:\Users` pasted raw is not JSON, so
/// no reader could parse a record written on Windows.
fn json_string(s: &str) -> String {
    serde_json::Value::from(s).to_string()
}

/// `metrics_root_fields <path>` from scripts/metrics-log-path.sh (1299-s2sv):
/// where a record was written from, as a pre-rendered JSON fragment.
pub(crate) fn root_fields(log: &Path) -> String {
    let mut p = log.to_string_lossy().to_string();
    if let Ok(fb) = std::env::var("TILLANDSIAS_METRICS_FALLBACK_DIR")
        && !fb.is_empty()
        && fb != "/tmp"
        && let Some(rest) = p.strip_prefix(&format!("{fb}/"))
        && !rest.contains('/')
    {
        p = format!("/tmp/{rest}");
    }
    if let Some(i) = p.find("/.cache/metrics/") {
        return format!(",\"root\":{}", json_string(&p[..i]));
    }
    let of_process = || match process_root() {
        Some(r) if is_checkout(&r) => format!(",\"root\":{}", json_string(&r.to_string_lossy())),
        _ => String::new(),
    };
    if let Some(rest) = p.strip_prefix("/tmp/") {
        if rest.contains('/') {
            return of_process();
        }
        return match process_root() {
            None => ",\"root_unusable\":\"\",\"fallback_reason\":\"no-candidate-root\"".to_string(),
            Some(c) if !is_checkout(&c) => {
                format!(
                    ",\"root_unusable\":{},\"fallback_reason\":\"not-a-checkout\"",
                    json_string(&c.to_string_lossy())
                )
            }
            Some(c) if std::fs::create_dir_all(c.join(".cache/metrics")).is_err() => format!(
                ",\"root_unusable\":{},\"fallback_reason\":\"cache-dir-not-creatable\"",
                json_string(&c.to_string_lossy())
            ),
            Some(c) => format!(
                ",\"root_unusable\":{},\"fallback_reason\":\"resolved-elsewhere-then-usable\"",
                json_string(&c.to_string_lossy())
            ),
        };
    }
    of_process()
}

fn log_path(env: &str, base: &str) -> PathBuf {
    match std::env::var(env) {
        Ok(p) if !p.is_empty() => PathBuf::from(p),
        // A non-checkout root (or none) takes metrics_default_log's fallback,
        // never its exe-relative walk.
        _ => crate::metrics_default_log(
            base,
            Some(&caller_root().unwrap_or_else(|| PathBuf::from("/nonexistent-checkout"))),
        ),
    }
}

fn run_id_field() -> String {
    match std::env::var("TILLANDSIAS_TIMING_RUN_ID") {
        Ok(r)
            if !r.is_empty()
                && r.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b)) =>
        {
            format!(",\"run_id\":\"{r}\"")
        }
        _ => String::new(),
    }
}

/// `--emit-timing`
fn timing(args: &[String]) {
    let host = strip_quotes_cntrl_to_underscore(kv(args, "host").unwrap_or("-"));
    let mut step = strip_quotes_cntrl_to_underscore(kv(args, "step").unwrap_or("-"));
    let phase = strip_quotes_cntrl_to_underscore(kv(args, "phase").unwrap_or("-"));
    if step.is_empty() {
        step = "-".into();
    }
    let dur = digits_or_zero(kv(args, "duration_ms").unwrap_or("0"));
    let exit = digits_or_zero(kv(args, "exit").unwrap_or("0"));
    let repro = match kv(args, "reproduced").unwrap_or("") {
        r @ ("yes" | "no") => format!(",\"reproduced\":\"{r}\""),
        _ => String::new(),
    };
    let log = log_path("TILLANDSIAS_TIMING_LOG", "tillandsias-timing.jsonl");
    let line = format!(
        "{{\"ts\":\"{}\",\"host\":\"{host}\",\"step\":\"{step}\",\"phase\":\"{phase}\",\"duration_ms\":{dur},\"exit\":{exit}{}{repro}{}}}\n",
        ts(),
        root_fields(&log),
        run_id_field()
    );
    append(&log, &line);
}

/// `--emit-context`
fn context(args: &[String]) {
    let host = kv(args, "host").unwrap_or("-");
    let cycle = kv(args, "cycle").unwrap_or("-");
    let transcript = kv(args, "transcript").unwrap_or("-");
    let (mut bytes, mut lines) = ("0".to_string(), "0".to_string());
    if let Ok(md) = std::fs::metadata(transcript)
        && md.is_file()
        && let Ok(data) = std::fs::read(transcript)
    {
        bytes = data.len().to_string();
        lines = data.iter().filter(|b| **b == b'\n').count().to_string();
    }
    let tools = digits_or_zero(kv(args, "tools").unwrap_or("0"));
    let comp = digits_or_zero(kv(args, "compactions").unwrap_or("0"));
    let log = match std::env::var("TILLANDSIAS_CONTEXT_LOG") {
        Ok(p) if !p.is_empty() => PathBuf::from(p),
        _ => {
            let tmp = std::env::var("TMPDIR")
                .ok()
                .filter(|t| !t.is_empty())
                .unwrap_or_else(|| "/tmp".into());
            PathBuf::from(tmp).join("tillandsias-context.jsonl")
        }
    };
    append(
        &log,
        &format!(
            "{{\"ts\":\"{}\",\"host\":\"{host}\",\"cycle\":\"{cycle}\",\"transcript_bytes\":{},\"transcript_lines\":{},\"tool_calls\":{tools},\"compactions\":{comp}}}\n",
            ts(),
            digits_or_zero(&bytes),
            digits_or_zero(&lines)
        ),
    );
}

/// `--emit-timing-batch`: tab-separated stdin rows, as the .sh's awk program.
fn timing_batch() {
    let mut input = String::new();
    let _ = std::io::Read::read_to_string(&mut std::io::stdin(), &mut input);
    let log = log_path("TILLANDSIAS_TIMING_LOG", "tillandsias-timing.jsonl");
    let (t, rootf, runf) = (ts(), root_fields(&log), run_id_field());
    let is_digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let is_hex64 = |s: &str| {
        s.len() == 64
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    };
    let mut out = String::new();
    for raw in input.split('\n') {
        let f: Vec<&str> = raw.split('\t').collect();
        if f.len() < 3 || f[0].is_empty() {
            continue;
        }
        let col = |i: usize| f.get(i).copied().unwrap_or("");
        let dur: u64 = if is_digits(col(2)) {
            col(2).parse().unwrap_or(0)
        } else {
            0
        };
        if dur >= 86_400_000 {
            continue;
        }
        let ec: u64 = if is_digits(col(3)) {
            col(3).parse().unwrap_or(0)
        } else {
            0
        };
        let strip = |s: &str| s.replace(['"', '\\'], "");
        let step = strip(col(0));
        let phase = if col(1).is_empty() {
            "-".to_string()
        } else {
            strip(col(1))
        };
        let host = if col(4).is_empty() {
            "-".to_string()
        } else {
            strip(col(4))
        };
        let mut extra = String::new();
        // 2860-994d: `advisory` is its own status, never folded into pass.
        if matches!(col(5), "pass" | "fail" | "skip" | "advisory") {
            extra += &format!(",\"status\":\"{}\"", col(5));
        }
        if is_digits(col(6)) {
            extra += &format!(",\"failed_step\":{}", col(6));
        }
        if is_hex64(col(7)) {
            extra += &format!(",\"digest\":\"{}\"", col(7));
        }
        if !col(8).is_empty()
            && col(8)
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
        {
            extra += &format!(",\"regime\":\"{}\"", col(8));
        }
        if !col(9).is_empty()
            && col(9)
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        {
            extra += &format!(",\"spec\":\"{}\"", col(9));
        }
        if is_hex64(col(10)) {
            extra += &format!(",\"spec_digest\":\"{}\"", col(10));
        }
        if is_digits(col(11)) {
            extra += &format!(",\"wall_ms\":{}", col(11));
        }
        // 2860-994d: the steps that asserted and held, \x1f-joined; `-` is
        // the runner's "none". Absent column = an older producer, no field.
        if !col(12).is_empty() {
            let names: Vec<String> = if col(12) == "-" {
                Vec::new()
            } else {
                col(12)
                    .split('\u{1f}')
                    .filter(|n| !n.is_empty())
                    .map(|n| {
                        n.chars()
                            .map(|c| if c.is_control() { '_' } else { c })
                            .collect()
                    })
                    .collect()
            };
            extra += &format!(
                ",\"passed_steps\":{}",
                serde_json::to_string(&names).unwrap_or_else(|_| "[]".to_string())
            );
        }
        extra += &runf;
        out += &format!(
            "{{\"ts\":\"{t}\",\"host\":\"{host}\",\"step\":\"{step}\",\"phase\":\"{phase}\",\"duration_ms\":{dur},\"exit\":{ec}{rootf}{extra}}}\n"
        );
    }
    if !out.is_empty() {
        append(&log, &out);
    }
}

/// Replace the row for host+cycle (R1: a literal match), else append.
fn replace_or_append(log: &Path, host: &str, cycle: &str, record: &str) {
    let needle = format!("\"host\":\"{host}\",\"cycle\":\"{cycle}\"");
    let _ = (|| -> std::io::Result<()> {
        if let Some(dir) = log.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        match std::fs::read_to_string(log) {
            Ok(body) if body.contains(&needle) => {
                let mut kept: String = body
                    .split_inclusive('\n')
                    .filter(|l| !l.contains(&needle))
                    .collect();
                if !kept.is_empty() && !kept.ends_with('\n') {
                    kept.push('\n');
                }
                kept += record;
                kept.push('\n');
                let tmp = PathBuf::from(format!("{}.{}", log.display(), std::process::id()));
                std::fs::write(&tmp, kept)?;
                std::fs::rename(&tmp, log)
            }
            _ => {
                append(log, &format!("{record}\n"));
                Ok(())
            }
        }
    })();
}

/// `--emit-tokens`
fn tokens(args: &[String]) {
    let mut host = kv(args, "host").unwrap_or("-").to_string();
    let mut cycle = kv(args, "cycle").unwrap_or("").to_string();
    let mut main_ctx = kv(args, "main_ctx").unwrap_or("0").to_string();
    let mut cum = kv(args, "main_ctx_cumulative").unwrap_or("0").to_string();
    let mut sub = kv(args, "subagent_tokens").unwrap_or("0").to_string();
    let mut agents = kv(args, "agents").unwrap_or("0").to_string();
    let mut by_model = kv(args, "by_model").unwrap_or("-").to_string();
    let mut label = kv(args, "label").unwrap_or("-").to_string();
    let mut source = "caller".to_string();
    if args.iter().any(|a| a == "--from-transcript") {
        let mut st: Vec<String> = vec!["session-tokens".into()];
        if let Some(t) = kv(args, "transcript").filter(|t| !t.is_empty()) {
            st.extend(["--transcript".into(), t.into()]);
        }
        if let Some(s) = kv(args, "since").filter(|s| !s.is_empty()) {
            st.extend(["--since".into(), s.into()]);
        }
        let line = std::env::current_exe()
            .ok()
            .and_then(|exe| std::process::Command::new(exe).args(&st).stderr(std::process::Stdio::null()).output().ok())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim_end_matches('\n').to_string())
            .filter(|l| !l.is_empty())
            .unwrap_or_else(|| "main_ctx=0 main_ctx_cumulative=0 subagent_tokens=0 agents=0 by_model=- source=absent".into());
        for tok in line.split_whitespace() {
            if let Some((k, v)) = tok.split_once('=') {
                match k {
                    "main_ctx" => main_ctx = v.into(),
                    "main_ctx_cumulative" => cum = v.into(),
                    "subagent_tokens" => sub = v.into(),
                    "agents" => agents = v.into(),
                    "by_model" => by_model = v.into(),
                    "source" => source = v.into(),
                    _ => {}
                }
            }
        }
        println!("{line}");
    }
    let source = underscore(&source, &[], true);
    let (main_ctx, sub, agents, cum) = (
        digits_or_zero(&main_ctx),
        digits_or_zero(&sub),
        digits_or_zero(&agents),
        digits_or_zero(&cum),
    );
    host = underscore(&host, &[], false);
    label = underscore(&label, &[','], true);
    by_model = underscore(&by_model, &[], true);
    for v in [&mut host, &mut label, &mut by_model] {
        if v.is_empty() {
            *v = "-".into();
        }
    }
    if cycle.is_empty() || cycle == "-" {
        let mint = if host.is_empty() || host == "-" {
            "unknown-host"
        } else {
            host.as_str()
        };
        cycle = format!("{mint}-{}", ts_compact());
        eprintln!(
            "note: --emit-tokens without a usable cycle=<id>; minted cycle={cycle} (order 801-tpxd)."
        );
    }
    let cycle = underscore(&cycle, &[], true);
    let record = format!(
        "{{\"ts\":\"{}\",\"host\":\"{host}\",\"cycle\":\"{cycle}\",\"label\":\"{label}\",\"main_ctx\":{main_ctx},\"main_ctx_cumulative\":{cum},\"subagent_tokens\":{sub},\"agents\":{agents},\"by_model\":\"{by_model}\",\"source\":\"{source}\"}}",
        ts()
    );
    replace_or_append(
        &log_path("TILLANDSIAS_TOKENS_LOG", "tillandsias-tokens.jsonl"),
        &host,
        &cycle,
        &record,
    );
}

/// `--emit-flow`
fn flow(args: &[String]) {
    let host = kv(args, "host").unwrap_or("-").to_string();
    let epic = kv(args, "batch_epic").unwrap_or("-");
    let seed = kv(args, "batch_seed").unwrap_or("-");
    let n = |k: &str| digits_or_zero(kv(args, k).unwrap_or("0"));
    let mut cycle = kv(args, "cycle").unwrap_or("").to_string();
    if cycle.is_empty() {
        let mint = if host.is_empty() || host == "-" {
            "unknown-host"
        } else {
            host.as_str()
        };
        cycle = format!("{mint}-{}", ts_compact());
        eprintln!(
            "note: --emit-flow without cycle=<id>; minted cycle={cycle} from host+UTC (order 801-tpxd). Pass cycle=<id> for replace-on-retry idempotency (682-epud)."
        );
    }
    if cycle == "-" {
        cycle = format!("unlabelled-{}", ts_compact());
        eprintln!(
            "note: --emit-flow cycle=- is not a cycle id; minted cycle={cycle} (order 801-tpxd)."
        );
    }
    let record = format!(
        "{{\"ts\":\"{}\",\"host\":\"{host}\",\"cycle\":\"{cycle}\",\"batch_epic\":\"{epic}\",\"batch_seed\":\"{seed}\",\"batch_size\":{},\"budget\":{},\"claimed\":{},\"completed\":{},\"filed\":{},\"commits\":{},\"plan_open\":{},\"plan_total\":{}}}",
        ts(),
        n("batch_size"),
        n("budget"),
        n("claimed"),
        n("completed"),
        n("filed"),
        n("commits"),
        n("plan_open"),
        n("plan_total")
    );
    replace_or_append(
        &log_path("TILLANDSIAS_CYCLE_FLOW_LOG", "tillandsias-cycle-flow.jsonl"),
        &host,
        &cycle,
        &record,
    );
}

/// `metrics-emit <timing|context|timing-batch|tokens|flow> [key=value ...]`.
/// Always exits 0: a metrics write never fails the run it measures.
pub(crate) fn run(args: &[String]) -> ! {
    // `--root <dir>` (first, optional): the caller's checkout.
    let mut args = args.to_vec();
    if args.first().map(String::as_str) == Some("--root") && args.len() >= 2 {
        let _ = ROOT.set(Some(PathBuf::from(&args[1])));
        args.drain(0..2);
    }
    let args = &args[..];
    let rest = args.get(1..).unwrap_or(&[]);
    match args.first().map(String::as_str) {
        Some("timing") => timing(rest),
        Some("context") => context(rest),
        Some("timing-batch") => timing_batch(),
        Some("tokens") => tokens(rest),
        Some("flow") => flow(rest),
        _ => eprintln!(
            "note: metrics-emit <timing|context|timing-batch|tokens|flow> [key=value ...] (nothing written)"
        ),
    }
    std::process::exit(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn digits_and_sanitisers_match_the_sh() {
        assert_eq!(digits_or_zero("042"), "042");
        assert_eq!(digits_or_zero("4x"), "0");
        assert_eq!(digits_or_zero(""), "0");
        assert_eq!(strip_quotes_cntrl_to_underscore("a\"b\\c\nd"), "abc_d");
        assert_eq!(underscore("a b,c\"d", &[','], true), "a_b_c_d");
        assert_eq!(underscore("a b", &[], false), "a b");
    }

    /// 2804-rvnj: the WRITER's fallback-dir knob (1966-ubsw) now lives here,
    /// not in metrics-log-path.sh, so it is pinned here: a non-checkout root
    /// with TILLANDSIAS_METRICS_FALLBACK_DIR set writes into that dir, never the
    /// absolute /tmp (test-metrics-isolation-keeps-off-the-shared-log arm 4
    /// mutated the shell copy, which no longer decides where a record goes).
    #[test]
    fn a_non_checkout_root_honours_the_fallback_dir_knob() {
        let fb = tempfile::tempdir().unwrap();
        let not_a_checkout = tempfile::tempdir().unwrap();
        let prev = std::env::var_os("TILLANDSIAS_METRICS_FALLBACK_DIR");
        // SAFETY: single-threaded for this read; restored below.
        unsafe { std::env::set_var("TILLANDSIAS_METRICS_FALLBACK_DIR", fb.path()) };
        let got =
            crate::metrics_default_log("tillandsias-timing.jsonl", Some(not_a_checkout.path()));
        unsafe {
            match prev {
                Some(v) => std::env::set_var("TILLANDSIAS_METRICS_FALLBACK_DIR", v),
                None => std::env::remove_var("TILLANDSIAS_METRICS_FALLBACK_DIR"),
            }
        }
        assert_eq!(got, fb.path().join("tillandsias-timing.jsonl"));
    }

    /// 2974-q53a.
    #[test]
    fn a_root_with_backslashes_is_valid_json() {
        let log = Path::new(r"C:\Users\a b\repo/.cache/metrics/timing.jsonl");
        let rec = format!("{{\"ts\":\"x\"{}}}", root_fields(log));
        let v: serde_json::Value = serde_json::from_str(&rec).expect(&rec);
        assert_eq!(v["root"], r"C:\Users\a b\repo");
    }

    #[test]
    fn the_last_key_wins_as_in_the_sh_loop() {
        let a: Vec<String> = ["host=a", "host=b"].iter().map(|s| s.to_string()).collect();
        assert_eq!(kv(&a, "host"), Some("b"));
    }
}
