// @trace spec:methodology-accountability
//
// trace_span.rs — OTel-shaped spans as LOCAL OTLP-JSON lines (openspec change
// build-telemetry-otel, design §3-§5).
//
// WHAT THIS IS. Every `script run` writes one span for itself, and gives the
// script a `tracing` table that lib/lua/common/trace.lua wraps, so a Lua
// script's own phases and the children it starts hang under it. One span is
// one JSON line holding a whole `ExportTraceServiceRequest` (resourceSpans >
// scopeSpans > spans), which is the OTLP JSON file format: a collector's
// otlpjsonfile receiver can read the file unchanged, and nothing here needs
// one. There is no SDK, no exporter thread, no socket and no endpoint.
//
// OFF BY DEFAULT, AND SILENT WHEN OFF. Nothing is written unless
// TILLANDSIAS_TRACE_DIR names a directory. A runner without it never falls
// back to a shared path (the 1204-3s2s rule the timing log learned).
//
// BEST-EFFORT BY CONSTRUCTION (the 682-emvg contract): no function here
// returns an error to the script or changes its exit code. A span that cannot
// be written is counted, and the count rides on the script's own span
// (`tillandsias.spans_dropped`), so loss is allowed and silent loss is not.
//
// THE CONTEXT crosses a process boundary in ONE variable,
// TILLANDSIAS_TRACE_PARENT, spelled as a W3C traceparent
// (`00-<32 hex trace id>-<16 hex span id>-01`). It is in the project
// namespace, so child_env's step 2 already passes it to every door child;
// `child_traceparent` rewrites it to the span that is current when the child
// starts, so a nested runner is a child of the call that started it.
//
// ATTRIBUTES ARE A CLOSED SHAPE, not free text: a key is `[a-z0-9_.]`, at most
// 64 bytes; a string value is cut at 256 bytes. A span with a key outside that
// shape is dropped and counted.

use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use mlua::prelude::*;

pub const TRACE_DIR_ENV: &str = "TILLANDSIAS_TRACE_DIR";
pub const TRACE_PARENT_ENV: &str = "TILLANDSIAS_TRACE_PARENT";
/// Every runner appends here: one `write` per line, O_APPEND.
pub const SCRIPT_FILE: &str = "script.otlp.jsonl";
const SCOPE: &str = "tillandsias-plan/script-run";
const VALUE_MAX: usize = 256;
const KEY_MAX: usize = 64;

#[derive(Debug, Clone, PartialEq)]
pub enum Attr {
    Str(String),
    Int(i64),
    Bool(bool),
    Double(f64),
}

#[derive(Debug, Clone)]
pub struct Span {
    pub name: String,
    pub span_id: String,
    pub parent_span_id: Option<String>,
    pub start_ns: u128,
    pub end_ns: u128,
    pub error: bool,
    pub attrs: Vec<(String, Attr)>,
}

#[derive(Debug, Clone)]
struct Active {
    dir: PathBuf,
    trace_id: String,
    /// The span this process was started under, if any.
    parent: Option<String>,
    /// This run's own span.
    root: String,
    /// The innermost open span (the root until common.trace opens one).
    current: String,
    start_ns: u128,
    cpu0_ms: Option<u64>,
}

static ACTIVE: Mutex<Option<Active>> = Mutex::new(None);
static DROPPED: AtomicU64 = AtomicU64::new(0);
static SEQ: AtomicU64 = AtomicU64::new(0);

pub fn now_ns() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
}

fn rand64() -> u64 {
    use std::hash::{BuildHasher, Hasher};
    // RandomState is seeded per process from the OS; the clock, pid and a
    // counter keep two ids of one process apart.
    let mut h = std::collections::hash_map::RandomState::new().build_hasher();
    h.write_u128(now_ns());
    h.write_u32(std::process::id());
    h.write_u64(SEQ.fetch_add(1, Ordering::Relaxed));
    match h.finish() {
        0 => 1, // an all-zero id is invalid in W3C trace context
        n => n,
    }
}

pub fn new_span_id() -> String {
    format!("{:016x}", rand64())
}

pub fn new_trace_id() -> String {
    format!("{:016x}{:016x}", rand64(), rand64())
}

fn is_hex(s: &str, len: usize) -> bool {
    s.len() == len
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        && s.bytes().any(|b| b != b'0')
}

/// `00-<trace id>-<span id>-<flags>` → (trace id, span id). Anything else is
/// no context: the run then starts its own trace rather than guess.
pub fn parse_traceparent(s: &str) -> Option<(String, String)> {
    let mut p = s.trim().split('-');
    let (ver, trace, span, flags) = (p.next()?, p.next()?, p.next()?, p.next()?);
    if p.next().is_some() || ver != "00" || flags.len() != 2 {
        return None;
    }
    (is_hex(trace, 32) && is_hex(span, 16)).then(|| (trace.to_owned(), span.to_owned()))
}

pub fn format_traceparent(trace_id: &str, span_id: &str) -> String {
    format!("00-{trace_id}-{span_id}-01")
}

/// user + system CPU of this process and every child it has waited for, in
/// ms. None where the host cannot say (non-unix): the attribute is then left
/// out, never written as zero.
fn cpu_ms() -> Option<u64> {
    #[cfg(unix)]
    {
        let mut total: u64 = 0;
        for who in [libc::RUSAGE_SELF, libc::RUSAGE_CHILDREN] {
            // SAFETY: `ru` is a valid, writable rusage for the call's duration.
            let mut ru: libc::rusage = unsafe { std::mem::zeroed() };
            if unsafe { libc::getrusage(who, &mut ru) } != 0 {
                return None;
            }
            for tv in [ru.ru_utime, ru.ru_stime] {
                total += (tv.tv_sec as u64) * 1000 + (tv.tv_usec as u64) / 1000;
            }
        }
        Some(total)
    }
    #[cfg(not(unix))]
    {
        None
    }
}

fn host_name() -> String {
    for k in ["TILLANDSIAS_HOST_ID", "HOSTNAME", "COMPUTERNAME"] {
        if let Ok(v) = std::env::var(k)
            && !v.trim().is_empty()
        {
            return v.trim().to_owned();
        }
    }
    std::fs::read_to_string("/proc/sys/kernel/hostname")
        .map(|s| s.trim().to_owned())
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "unknown".to_owned())
}

/// Start this run's span, when TILLANDSIAS_TRACE_DIR is set. Called once,
/// before any script code runs, so every child sees the span as its parent.
pub fn begin() {
    let Some(dir) = std::env::var_os(TRACE_DIR_ENV).filter(|d| !d.is_empty()) else {
        return;
    };
    let inherited = std::env::var(TRACE_PARENT_ENV)
        .ok()
        .and_then(|v| parse_traceparent(&v));
    let (trace_id, parent) = match inherited {
        Some((t, s)) => (t, Some(s)),
        None => (new_trace_id(), None),
    };
    let root = new_span_id();
    if let Ok(mut a) = ACTIVE.lock() {
        *a = Some(Active {
            dir: PathBuf::from(dir),
            trace_id,
            parent,
            current: root.clone(),
            root,
            start_ns: now_ns(),
            cpu0_ms: cpu_ms(),
        });
    }
}

pub fn enabled() -> bool {
    ACTIVE.lock().map(|a| a.is_some()).unwrap_or(false)
}

/// The TILLANDSIAS_TRACE_PARENT a child started NOW should carry: the
/// innermost open span of this run. None when tracing is off.
pub fn child_traceparent() -> Option<String> {
    let a = ACTIVE.lock().ok()?;
    let a = a.as_ref()?;
    Some(format_traceparent(&a.trace_id, &a.current))
}

fn key_ok(k: &str) -> bool {
    !k.is_empty()
        && k.len() <= KEY_MAX
        && k.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'.')
}

fn cut(s: &str) -> String {
    if s.len() <= VALUE_MAX {
        return s.to_owned();
    }
    let mut end = VALUE_MAX;
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_owned()
}

fn attr_json(k: &str, v: &Attr) -> serde_json::Value {
    let value = match v {
        Attr::Str(s) => serde_json::json!({ "stringValue": cut(s) }),
        // OTLP JSON spells a 64-bit integer as a decimal string.
        Attr::Int(i) => serde_json::json!({ "intValue": i.to_string() }),
        Attr::Bool(b) => serde_json::json!({ "boolValue": b }),
        Attr::Double(d) => serde_json::json!({ "doubleValue": d }),
    };
    serde_json::json!({ "key": k, "value": value })
}

/// One span as one OTLP-JSON line (no trailing newline), or None when a key
/// is outside the attribute shape.
pub fn otlp_line(trace_id: &str, host: &str, run_id: Option<&str>, span: &Span) -> Option<String> {
    if span.attrs.iter().any(|(k, _)| !key_ok(k)) {
        return None;
    }
    let mut resource = vec![
        attr_json("service.name", &Attr::Str("tillandsias-build".into())),
        attr_json("host.name", &Attr::Str(host.to_owned())),
        attr_json("os.type", &Attr::Str(std::env::consts::OS.to_owned())),
    ];
    if let Some(r) = run_id {
        resource.push(attr_json("tillandsias.run_id", &Attr::Str(r.to_owned())));
    }
    let mut s = serde_json::json!({
        "traceId": trace_id,
        "spanId": span.span_id,
        "name": cut(&span.name),
        "kind": 1,
        "startTimeUnixNano": span.start_ns.to_string(),
        "endTimeUnixNano": span.end_ns.max(span.start_ns).to_string(),
        "attributes": span.attrs.iter().map(|(k, v)| attr_json(k, v)).collect::<Vec<_>>(),
        "status": { "code": if span.error { 2 } else { 1 } },
    });
    if let Some(p) = &span.parent_span_id {
        s["parentSpanId"] = serde_json::Value::String(p.clone());
    }
    Some(
        serde_json::json!({
            "resourceSpans": [{
                "resource": { "attributes": resource },
                "scopeSpans": [{
                    "scope": { "name": SCOPE, "version": env!("CARGO_PKG_VERSION") },
                    "spans": [s],
                }],
            }],
        })
        .to_string(),
    )
}

/// Append one span. Never an error to the caller: a failure is counted.
pub fn write(span: &Span) -> bool {
    let Some((dir, trace_id)) = ACTIVE
        .lock()
        .ok()
        .and_then(|a| a.as_ref().map(|a| (a.dir.clone(), a.trace_id.clone())))
    else {
        return false;
    };
    let run_id = std::env::var("TILLANDSIAS_TIMING_RUN_ID").ok();
    let wrote = otlp_line(&trace_id, &host_name(), run_id.as_deref(), span).is_some_and(|line| {
        let _ = std::fs::create_dir_all(&dir);
        std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(dir.join(SCRIPT_FILE))
            // ONE write per line, so concurrent runners appending to the same
            // file never interleave inside a line.
            .and_then(|mut f| f.write_all(format!("{line}\n").as_bytes()))
            .is_ok()
    });
    if !wrote {
        DROPPED.fetch_add(1, Ordering::Relaxed);
    }
    wrote
}

/// Close this run's own span. `kind` is the closed verdict vocabulary of
/// `script_run::classify`; `head` is the verdict line's first token.
pub fn finish_script(name: &str, kind: &str, head: &str, code: i32) {
    let Some(a) = ACTIVE.lock().ok().and_then(|a| a.clone()) else {
        return;
    };
    let end = now_ns();
    let wall_ms = (end.saturating_sub(a.start_ns) / 1_000_000) as i64;
    let mut attrs = vec![
        (
            "tillandsias.kind".to_owned(),
            Attr::Str("script-run".into()),
        ),
        ("tillandsias.script".to_owned(), Attr::Str(name.to_owned())),
        ("tillandsias.verdict".to_owned(), Attr::Str(kind.to_owned())),
        (
            "tillandsias.verdict_head".to_owned(),
            Attr::Str(head.to_owned()),
        ),
        ("process.exit_code".to_owned(), Attr::Int(code as i64)),
        ("tillandsias.wall_ms".to_owned(), Attr::Int(wall_ms)),
    ];
    if let (Some(c0), Some(c1)) = (a.cpu0_ms, cpu_ms()) {
        let cpu = c1.saturating_sub(c0) as i64;
        attrs.push(("tillandsias.cpu_ms".to_owned(), Attr::Int(cpu)));
        // Wall clock no process of this run spent on a CPU: blocked on I/O, a
        // lock, a sleep, or a busy host. Parallel children can make cpu exceed
        // wall; the wait is then zero, not negative.
        attrs.push((
            "tillandsias.wait_ms".to_owned(),
            Attr::Int((wall_ms - cpu).max(0)),
        ));
    }
    let dropped = DROPPED.load(Ordering::Relaxed);
    if dropped > 0 {
        attrs.push((
            "tillandsias.spans_dropped".to_owned(),
            Attr::Int(dropped as i64),
        ));
    }
    write(&Span {
        name: format!("script-run {name}"),
        span_id: a.root,
        parent_span_id: a.parent,
        start_ns: a.start_ns,
        end_ns: end,
        error: code != 0,
        attrs,
    });
}

fn lua_attr(v: LuaValue) -> Option<Attr> {
    match v {
        LuaValue::String(s) => Some(Attr::Str(s.to_string_lossy().to_string())),
        LuaValue::Integer(i) => Some(Attr::Int(i)),
        LuaValue::Number(n) => Some(Attr::Double(n)),
        LuaValue::Boolean(b) => Some(Attr::Bool(b)),
        _ => None,
    }
}

/// The `tracing` table: the smallest host surface lib/lua/common/trace.lua
/// needs. Scripts call the library, not this.
///   tracing.enabled()            is a trace being recorded?
///   tracing.now_ns()             unix nanoseconds
///   tracing.new_span_id()        16 hex digits
///   tracing.current()            the innermost open span id, or nil
///   tracing.set_current(id)      what a child started now is parented to
///   tracing.traceparent()        the value a child started now would carry
///   tracing.emit{name=, span_id=, parent=, start_ns=, end_ns=, error=, attrs={}}
///                                true when the span was written
pub fn install(lua: &Lua) -> LuaResult<()> {
    let t = lua.create_table()?;
    t.set("enabled", lua.create_function(|_, ()| Ok(enabled()))?)?;
    t.set("now_ns", lua.create_function(|_, ()| Ok(now_ns() as i64))?)?;
    t.set(
        "new_span_id",
        lua.create_function(|_, ()| Ok(new_span_id()))?,
    )?;
    t.set(
        "current",
        lua.create_function(|_, ()| {
            Ok(ACTIVE
                .lock()
                .ok()
                .and_then(|a| a.as_ref().map(|a| a.current.clone())))
        })?,
    )?;
    t.set(
        "set_current",
        lua.create_function(|_, id: Option<String>| {
            if let Ok(mut a) = ACTIVE.lock()
                && let Some(a) = a.as_mut()
            {
                a.current = match id {
                    Some(i) if is_hex(&i, 16) => i,
                    _ => a.root.clone(),
                };
            }
            Ok(())
        })?,
    )?;
    t.set(
        "traceparent",
        lua.create_function(|_, ()| Ok(child_traceparent()))?,
    )?;
    t.set(
        "emit",
        lua.create_function(|_, s: LuaTable| {
            if !enabled() {
                return Ok(false);
            }
            let span = (|| -> LuaResult<Option<Span>> {
                let span_id: String = s.get("span_id")?;
                if !is_hex(&span_id, 16) {
                    return Ok(None);
                }
                let mut attrs = Vec::new();
                if let Some(at) = s.get::<Option<LuaTable>>("attrs")? {
                    for pair in at.pairs::<String, LuaValue>() {
                        let (k, v) = pair?;
                        match lua_attr(v) {
                            Some(a) => attrs.push((k, a)),
                            None => return Ok(None),
                        }
                    }
                }
                attrs.sort_by(|a, b| a.0.cmp(&b.0));
                Ok(Some(Span {
                    name: s.get("name")?,
                    span_id,
                    parent_span_id: s.get("parent")?,
                    start_ns: s.get::<i64>("start_ns")?.max(0) as u128,
                    end_ns: s.get::<i64>("end_ns")?.max(0) as u128,
                    error: s.get::<Option<bool>>("error")?.unwrap_or(false),
                    attrs,
                }))
            })();
            // A malformed span is telemetry's problem, never the script's.
            match span {
                Ok(Some(span)) => Ok(write(&span)),
                _ => {
                    DROPPED.fetch_add(1, Ordering::Relaxed);
                    Ok(false)
                }
            }
        })?,
    )?;
    lua.globals().set("tracing", t)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn traceparent_round_trips_and_refuses_what_is_not_one() {
        let (t, s) = (new_trace_id(), new_span_id());
        assert_eq!(
            parse_traceparent(&format_traceparent(&t, &s)),
            Some((t.clone(), s.clone()))
        );
        for bad in [
            "",
            "00-abc-def-01",
            &format!("01-{t}-{s}-01"),
            &format!("00-{t}-{s}"),
            &format!("00-{}-{s}-01", "0".repeat(32)),
            &format!("00-{}-{s}-01", t.to_uppercase()),
            &format!("00-{t}-{s}-01-extra"),
        ] {
            assert_eq!(parse_traceparent(bad), None, "{bad}");
        }
    }

    #[test]
    fn ids_are_the_w3c_widths_and_differ() {
        let (a, b) = (new_span_id(), new_span_id());
        assert!(is_hex(&a, 16) && is_hex(&b, 16) && a != b);
        assert!(is_hex(&new_trace_id(), 32));
    }

    fn span(attrs: Vec<(String, Attr)>) -> Span {
        Span {
            name: "script-run x".into(),
            span_id: "00000000000000aa".into(),
            parent_span_id: Some("00000000000000bb".into()),
            start_ns: 1_000_000_000,
            end_ns: 3_500_000_000,
            error: true,
            attrs,
        }
    }

    #[test]
    fn a_line_is_one_otlp_export_request() {
        let line = otlp_line(
            &"1".repeat(32),
            "h",
            Some("gate-1"),
            &span(vec![
                ("process.exit_code".into(), Attr::Int(1)),
                ("tillandsias.cache_hit".into(), Attr::Bool(false)),
                ("tillandsias.script".into(), Attr::Str("x".repeat(400))),
            ]),
        )
        .unwrap();
        assert!(!line.contains('\n'));
        let v: serde_json::Value = serde_json::from_str(&line).unwrap();
        let s = &v["resourceSpans"][0]["scopeSpans"][0]["spans"][0];
        assert_eq!(s["traceId"], "1".repeat(32));
        assert_eq!(s["parentSpanId"], "00000000000000bb");
        // 64-bit values are decimal strings in OTLP JSON.
        assert_eq!(s["startTimeUnixNano"], "1000000000");
        assert_eq!(s["endTimeUnixNano"], "3500000000");
        assert_eq!(s["status"]["code"], 2);
        assert_eq!(s["attributes"][0]["value"]["intValue"], "1");
        assert_eq!(s["attributes"][1]["value"]["boolValue"], false);
        assert_eq!(
            s["attributes"][2]["value"]["stringValue"]
                .as_str()
                .unwrap()
                .len(),
            VALUE_MAX
        );
        let r = &v["resourceSpans"][0]["resource"]["attributes"];
        assert_eq!(r[0]["key"], "service.name");
        assert_eq!(r[3]["value"]["stringValue"], "gate-1");
    }

    #[test]
    fn a_key_outside_the_shape_drops_the_span() {
        for bad in ["Free Text", "", "UPPER", &"k".repeat(65), "a-b"] {
            let s = span(vec![(bad.to_owned(), Attr::Int(1))]);
            assert!(otlp_line(&"1".repeat(32), "h", None, &s).is_none(), "{bad}");
        }
    }
}
