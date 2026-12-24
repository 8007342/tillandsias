//! 3080-fcmw (task 2.2 of the local-resource-arbiter change): every Lemonade
//! load and unload the tray makes leaves one curated span, `arbiter.model.load`
//! or `arbiter.model.unload`: who asked, the model, its ctx_size, how long the
//! call took, how it ended, and the free RAM and GPU memory just before and
//! just after it.
//!
//! The span goes to the tray's own curated metrics socket (curated_socket.rs),
//! which admits it through `tillandsias_metrics::curated::admit` and appends it
//! to the local digest. Nothing is exported and no prompt is involved: a load
//! body carries a model name and options, and only the name and ctx_size are
//! read from it. Sending is best effort: a tray without the socket loses the
//! span, never the load.
//!
//! @trace order:3080-fcmw

use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

/// Which call a span describes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Op {
    Load,
    Unload,
}

impl Op {
    fn kind(self) -> &'static str {
        match self {
            Op::Load => "arbiter.model.load",
            Op::Unload => "arbiter.model.unload",
        }
    }
}

/// Free memory, in MiB, or `None` when this host cannot say.
pub(crate) trait MemMeter: Send + Sync {
    fn ram_free_mib(&self) -> Option<u64>;
    fn gpu_free_mib(&self) -> Option<u64>;
}

/// Production: `/proc/meminfo`'s MemAvailable, and the GPU arbiter's own
/// reading of free device memory (nvidia-smi, else amdgpu's sysfs counters).
struct HostMeter;

impl MemMeter for HostMeter {
    fn ram_free_mib(&self) -> Option<u64> {
        std::fs::read_to_string("/proc/meminfo")
            .ok()
            .and_then(|m| crate::gpu_queue::mem_available_bytes(&m))
            .map(|b| b >> 20)
    }
    fn gpu_free_mib(&self) -> Option<u64> {
        use crate::gpu_queue::VramMeter as _;
        crate::gpu_queue::HostVram.free_bytes().map(|b| b >> 20)
    }
}

type Sink = Arc<dyn Fn(&str) + Send + Sync>;

struct Seams {
    sink: Option<Sink>,
    meter: Option<Arc<dyn MemMeter>>,
}

fn seams() -> &'static Mutex<Seams> {
    static S: OnceLock<Mutex<Seams>> = OnceLock::new();
    S.get_or_init(|| {
        Mutex::new(Seams {
            sink: None,
            meter: None,
        })
    })
}

/// Tests: record spans and read memory from a fake instead of the host.
#[cfg(test)]
pub(crate) fn set_seams(sink: Option<Sink>, meter: Option<Arc<dyn MemMeter>>) {
    let mut s = seams().lock().unwrap_or_else(|p| p.into_inner());
    s.sink = sink;
    s.meter = meter;
}

fn meter() -> Arc<dyn MemMeter> {
    let s = seams().lock().unwrap_or_else(|p| p.into_inner());
    s.meter.clone().unwrap_or_else(|| Arc::new(HostMeter))
}

fn send(line: &str) {
    let sink = seams()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .sink
        .clone();
    match sink {
        Some(f) => f(line),
        None => send_to_socket(line),
    }
}

/// One line to the tray's curated socket, and its one verdict line back.
fn send_to_socket(line: &str) {
    use std::io::{BufRead as _, BufReader, Write as _};
    let Some(path) = std::env::var_os("XDG_RUNTIME_DIR")
        .filter(|v| !v.is_empty())
        .map(|d| {
            std::path::PathBuf::from(d)
                .join("tillandsias")
                .join(crate::CURATED_METRICS_DIR_NAME)
                .join(crate::CURATED_METRICS_SOCKET_FILE)
        })
    else {
        return;
    };
    let res = (|| -> std::io::Result<String> {
        let mut s = std::os::unix::net::UnixStream::connect(&path)?;
        let t = Some(std::time::Duration::from_millis(500));
        s.set_read_timeout(t)?;
        s.set_write_timeout(t)?;
        writeln!(s, "{line}")?;
        let mut verdict = String::new();
        BufReader::new(s).read_line(&mut verdict)?;
        Ok(verdict)
    })();
    match res {
        Ok(v) if v.starts_with("ok:") => {}
        Ok(v) => {
            tracing::debug!(target: "model_load_spans", verdict = %v.trim(), "span not admitted")
        }
        Err(e) => tracing::debug!(target: "model_load_spans", error = %e, "span not sent"),
    }
}

/// A short token for why a call failed, never the engine's body: `http-<code>`
/// when an HTTP status is named, `unreachable` when the engine could not be
/// reached, else `failed`.
pub(crate) fn reason_token(err: &str) -> &'static str {
    const CODES: [&str; 10] = [
        "400", "404", "409", "422", "429", "500", "502", "503", "504", "507",
    ];
    for c in CODES {
        if err.contains(&format!("HTTP {c}")) {
            return match c {
                "400" => "http-400",
                "404" => "http-404",
                "409" => "http-409",
                "422" => "http-422",
                "429" => "http-429",
                "500" => "http-500",
                "502" => "http-502",
                "503" => "http-503",
                "504" => "http-504",
                _ => "http-507",
            };
        }
    }
    if err.contains("HTTP ") {
        return "http-other";
    }
    if err.contains("unreachable") || err.contains("connect") || err.contains("resolve") {
        return "unreachable";
    }
    "failed"
}

/// The span line for one finished call. Pure, for tests.
#[allow(clippy::too_many_arguments)]
pub(crate) fn span_line(
    op: Op,
    who: &str,
    model: &str,
    ctx: Option<u64>,
    dur_ms: u64,
    result: Result<(), &str>,
    before: (Option<u64>, Option<u64>),
    after: (Option<u64>, Option<u64>),
    ts_ms: u64,
) -> String {
    let mut v = serde_json::json!({
        "v": 1, "kind": op.kind(), "who": who, "model": model,
        "dur_ms": dur_ms, "outcome": if result.is_ok() { "ok" } else { "error" }, "ts_ms": ts_ms,
    });
    if let Some(c) = ctx {
        v["ctx_size"] = c.into();
    }
    if let Err(e) = result {
        v["reason"] = reason_token(e).into();
    }
    for (k, x) in [
        ("ram_free_mib_before", before.0),
        ("gpu_free_mib_before", before.1),
        ("ram_free_mib_after", after.0),
        ("gpu_free_mib_after", after.1),
    ] {
        if let Some(n) = x {
            v[k] = n.into();
        }
    }
    v.to_string()
}

/// Run one Lemonade load or unload, `call`, and leave its span.
pub(crate) fn timed<T>(
    op: Op,
    who: &'static str,
    model: &str,
    ctx: Option<u64>,
    call: impl FnOnce() -> Result<T, String>,
) -> Result<T, String> {
    let m = meter();
    let before = (m.ram_free_mib(), m.gpu_free_mib());
    let t = Instant::now();
    let out = call();
    let dur_ms = u64::try_from(t.elapsed().as_millis()).unwrap_or(u64::MAX);
    let after = (m.ram_free_mib(), m.gpu_free_mib());
    let ts_ms = u64::try_from(chrono::Utc::now().timestamp_millis()).unwrap_or(0);
    let result = out.as_ref().map(|_| ()).map_err(String::as_str);
    send(&span_line(
        op, who, model, ctx, dur_ms, result, before, after, ts_ms,
    ));
    out
}

/// The model and ctx_size of a `/api/v1/load` body, or `None` when the body
/// only flips `pinned` on a loaded model (that is not a load).
pub(crate) fn load_target(body: &str) -> Option<(String, Option<u64>)> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let o = v.as_object()?;
    if o.keys().all(|k| k == "model_name" || k == "pinned") && o.contains_key("pinned") {
        return None;
    }
    let model = o.get("model_name")?.as_str()?.to_string();
    Some((model, o.get("ctx_size").and_then(serde_json::Value::as_u64)))
}

/// The model of a `/api/v1/unload` body.
pub(crate) fn unload_target(body: &str) -> Option<String> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    Some(v.get("model_name")?.as_str()?.to_string())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use tillandsias_metrics::curated::admit;

    /// One test at a time may hold the process-wide seams.
    pub(crate) fn seam_lock() -> std::sync::MutexGuard<'static, ()> {
        static L: Mutex<()> = Mutex::new(());
        L.lock().unwrap_or_else(|p| p.into_inner())
    }

    pub(crate) struct FakeMeter(pub Mutex<Vec<(u64, u64)>>);
    impl MemMeter for FakeMeter {
        fn ram_free_mib(&self) -> Option<u64> {
            self.0.lock().unwrap().first().map(|x| x.0)
        }
        fn gpu_free_mib(&self) -> Option<u64> {
            // each gpu read moves to the next reading, so before != after
            let mut v = self.0.lock().unwrap();
            let g = v.first().map(|x| x.1);
            if v.len() > 1 {
                v.remove(0);
            }
            g
        }
    }

    #[test]
    fn a_span_is_admitted_by_the_curated_schema() {
        let ok = span_line(
            Op::Load,
            "preload",
            "Qwen3-4B-Instruct-2507-GGUF",
            Some(8192),
            5321,
            Ok(()),
            (Some(20480), Some(10240)),
            (Some(16384), Some(6144)),
            1,
        );
        assert_eq!(admit(&ok).expect(&ok).kind, "arbiter.model.load");
        let bad = span_line(
            Op::Unload,
            "warmth",
            "m",
            None,
            7,
            Err("host Lemonade answered HTTP 409 on /api/v1/unload: {\"error\":\"secret text\"}"),
            (None, None),
            (None, None),
            1,
        );
        let ev = admit(&bad).expect(&bad);
        assert_eq!(ev.fields["reason"], "http-409");
        assert!(
            !bad.contains("secret"),
            "the engine's body never rides along: {bad}"
        );
    }

    #[test]
    fn a_pin_flip_is_not_a_load() {
        assert_eq!(load_target(r#"{"model_name":"m","pinned":false}"#), None);
        assert_eq!(
            load_target(r#"{"model_name":"m","ctx_size":8192,"pinned":true}"#),
            Some(("m".into(), Some(8192)))
        );
        assert_eq!(
            load_target(r#"{"model_name":"e"}"#),
            Some(("e".into(), None))
        );
        assert_eq!(unload_target(r#"{"model_name":"m"}"#), Some("m".into()));
    }

    #[test]
    fn reasons_are_short_tokens() {
        assert_eq!(reason_token("x answered HTTP 503 on /load"), "http-503");
        assert_eq!(reason_token("x answered HTTP 418 on /load"), "http-other");
        assert_eq!(
            reason_token("inference_unreachable: host Lemonade: refused"),
            "unreachable"
        );
        assert_eq!(reason_token("odd"), "failed");
    }

    /// The exit criterion: one load and one unload through the tray's own
    /// HostAdmin, against a stub lemond, leave both spans with memory before
    /// and after. Before 3080-fcmw they left none.
    #[test]
    fn a_load_and_an_unload_through_the_tray_leave_two_spans() {
        use crate::lemonade_role_preload::PreloadAdmin as _;
        use std::io::{Read as _, Write as _};
        let _g = seam_lock();
        let l = std::net::TcpListener::bind("localhost:0").unwrap();
        let port = l.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for s in l.incoming().take(2) {
                let Ok(mut s) = s else { continue };
                let mut b = [0u8; 4096];
                let _ = s.read(&mut b);
                let _ = s.write_all(b"HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\n{}");
            }
        });
        let got = Arc::new(Mutex::new(Vec::<String>::new()));
        let g2 = got.clone();
        set_seams(
            Some(Arc::new(move |l: &str| {
                g2.lock().unwrap().push(l.to_string())
            })),
            Some(Arc::new(FakeMeter(Mutex::new(vec![
                (20480, 10240),
                (16384, 6144),
                (16384, 6144),
                (20000, 9000),
            ])))),
        );
        let a = crate::lemonade_role_preload::HostAdmin::at("localhost", port).with_who("warmth");
        a.load(r#"{"model_name":"Qwen3-4B","ctx_size":8192}"#)
            .unwrap();
        a.unload(r#"{"model_name":"Qwen3-4B"}"#).unwrap();
        set_seams(None, None);
        let got = got.lock().unwrap().clone();
        assert_eq!(got.len(), 2, "{got:?}");
        let load = admit(&got[0]).expect(&got[0]);
        let unload = admit(&got[1]).expect(&got[1]);
        assert_eq!(load.kind, "arbiter.model.load");
        assert_eq!(unload.kind, "arbiter.model.unload");
        assert_eq!(load.fields["who"], "warmth");
        assert_eq!(load.fields["ctx_size"], 8192);
        assert_eq!(load.fields["gpu_free_mib_before"], 10240);
        assert_eq!(load.fields["gpu_free_mib_after"], 6144);
        for f in [
            "ram_free_mib_before",
            "ram_free_mib_after",
            "gpu_free_mib_before",
            "gpu_free_mib_after",
        ] {
            assert!(unload.fields.contains_key(f), "{f} in {got:?}");
        }
    }
}
