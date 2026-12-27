//! A4 (order 2699-thhe) step 3: the tray's curated metrics socket.
//!
//! One local unix socket, `$XDG_RUNTIME_DIR/tillandsias/curated-metrics/curated.sock`
//! (socket 0600, its directory 0700, or 0710 for the forge's group when served
//! as root in a VM guest, and holding nothing else, so a forge can
//! be given the directory: 2703-fjbp). A sender PUSHES newline-delimited JSON events; for every line
//! the tray answers one verdict line from
//! [`tillandsias_metrics::curated_digest::Digest::handle_line`]:
//! `ok:curated-event:<kind>` or a typed refusal. Nothing polls, nothing
//! scrapes. The tray is the only writer of the daily digest, which lives in
//! its state dir (`<state>/metrics-digest`), outside any repo.
//!
//! A line longer than the event cap is answered with the oversize refusal and
//! the connection is closed, so an unbounded sender cannot grow the tray's
//! memory.
//!
//! @trace order:2699-thhe

use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::time::Duration;

use tillandsias_metrics::curated::MAX_EVENT_BYTES;
use tillandsias_metrics::curated_digest::Digest;

pub(crate) fn socket_path() -> Option<PathBuf> {
    std::env::var_os("XDG_RUNTIME_DIR")
        .filter(|v| !v.is_empty())
        .map(|d| {
            PathBuf::from(d)
                .join("tillandsias")
                .join(crate::CURATED_METRICS_DIR_NAME)
                .join(crate::CURATED_METRICS_SOCKET_FILE)
        })
}

pub(crate) fn digest_dir() -> PathBuf {
    tillandsias_core::config::state_dir().join("metrics-digest")
}

/// Bind the socket (replacing a stale file) with owner-only permissions.
pub(crate) fn bind(path: &Path) -> Result<UnixListener, String> {
    use std::os::unix::fs::PermissionsExt as _;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("create {}: {e}", dir.display()))?;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| format!("chmod {}: {e}", dir.display()))?;
    }
    if path.exists() && UnixStream::connect(path).is_err() {
        let _ = std::fs::remove_file(path);
    }
    let l = UnixListener::bind(path).map_err(|e| format!("bind {}: {e}", path.display()))?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("chmod {}: {e}", path.display()))?;
    // 2953-e8fk: a VM guest serves as root, and the forge's account got EACCES.
    // It may connect; the directory is shared by every forge, so it stays
    // root's, and no forge can replace the socket there.
    if let Some(forge) = crate::mcp_socket::forge_owner_for_euid(unsafe { libc::geteuid() }) {
        std::os::unix::fs::lchown(path, Some(forge), Some(forge))
            .map_err(|e| format!("chown {}: {e}", path.display()))?;
        if let Some(dir) = path.parent() {
            std::os::unix::fs::lchown(dir, None, Some(forge))
                .map_err(|e| format!("chown {}: {e}", dir.display()))?;
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o710))
                .map_err(|e| format!("chmod {}: {e}", dir.display()))?;
        }
    }
    Ok(l)
}

/// 3080-ia7n: send one event to the curated socket at `path` and return the
/// verdict line. Best effort and bounded (1 s each way): telemetry never
/// holds up the work it describes, and no socket means no event.
pub(crate) fn send_to(path: &Path, line: &str) -> Option<String> {
    let mut s = UnixStream::connect(path).ok()?;
    let _ = s.set_write_timeout(Some(Duration::from_secs(1)));
    let _ = s.set_read_timeout(Some(Duration::from_secs(1)));
    s.write_all(line.trim_end().as_bytes()).ok()?;
    s.write_all(b"\n").ok()?;
    let _ = s.shutdown(std::net::Shutdown::Write);
    let mut verdict = String::new();
    BufReader::new(s).read_line(&mut verdict).ok()?;
    Some(verdict.trim_end().to_string())
}

/// [`send_to`] the tray's own socket.
pub(crate) fn send(line: &str) -> Option<String> {
    send_to(&socket_path()?, line)
}

/// Answer every line on one connection.
pub(crate) fn serve_conn(stream: UnixStream, digest: &Digest) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let Ok(mut out) = stream.try_clone() else {
        return;
    };
    let mut reader = BufReader::new(stream);
    loop {
        let mut line = String::new();
        let cap = (MAX_EVENT_BYTES + 2) as u64;
        match reader.by_ref().take(cap).read_line(&mut line) {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
        if !line.ends_with('\n') && line.len() as u64 >= cap {
            let _ = writeln!(
                out,
                "refused:curated-event:oversize:{}>{MAX_EVENT_BYTES}",
                line.len()
            );
            return;
        }
        if line.trim().is_empty() {
            continue;
        }
        let verdict = digest.handle_line(&line);
        // 2778-zczq: an admitted router.decision is the residency book's live
        // source: which model the router served on which lane.
        if verdict == "ok:curated-event:router.decision" {
            crate::router_residency::observe_line(&line);
        }
        if writeln!(out, "{verdict}").is_err() {
            return;
        }
    }
}

/// Accept connections until `stop()` says so. One connection at a time: the
/// events are tiny and the digest has one writer.
///
/// 2834-hr7z: the accept BLOCKS. It used to be non-blocking with a 100 ms
/// nap, ten wakeups a second on an idle tray (26 ticks in 300 s, measured on
/// yoga 2026-12-12). `stop()` is read after each accept, so a caller that must
/// stop it sets the flag and then connects once (the tests do). The tray's
/// resident is detached and ends with the process.
pub(crate) fn serve(listener: UnixListener, digest: Digest, stop: impl Fn() -> bool) {
    let _ = listener.set_nonblocking(false);
    while !stop() {
        match listener.accept() {
            Ok((s, _)) => {
                if stop() {
                    break;
                }
                serve_conn(s, &digest);
            }
            // An accept ERROR (fd exhaustion, say) backs off rather than spin;
            // this is the error path, not the idle one.
            Err(_) => std::thread::sleep(Duration::from_millis(100)),
        }
    }
}

/// Start the socket beside the tray's other residents. Refuses (and says
/// why) rather than running without a single writer.
pub(crate) fn spawn_resident(stop: impl Fn() -> bool + Send + 'static) {
    let Some(path) = socket_path() else {
        eprintln!("refused:curated-socket:no-runtime-dir");
        return;
    };
    let digest = match Digest::open(&digest_dir()) {
        Ok(d) => d,
        Err(r) => {
            eprintln!("{r}");
            return;
        }
    };
    let listener = match bind(&path) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("refused:curated-socket:bind:{e}");
            return;
        }
    };
    crate::router_residency::COLLECTS_REPORTS.store(true, std::sync::atomic::Ordering::Relaxed);
    // 2834-hr7z: named, so a /proc reading of the tray attributes this thread.
    let _ = std::thread::Builder::new()
        .name("curated-socket".to_string())
        .spawn(move || serve(listener, digest, stop));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    const GOOD: &str = r#"{"v":1,"kind":"ctx.first_turn","session":"s-1","harness":"opencode","profile":"linux-npu","model":"Qwen3-4B","tokens":2996,"token_source":"est-chars/3","chars":11810,"schema_chars":5600}"#;

    fn ask(path: &Path, payload: &str) -> Vec<String> {
        let mut s = UnixStream::connect(path).unwrap();
        // the server may close early (oversize), so a failed write is fine
        let _ = s.write_all(payload.as_bytes());
        let _ = s.shutdown(std::net::Shutdown::Write);
        // lines read before any reset (the oversize arm closes with input unread)
        BufReader::new(s).lines().map_while(Result::ok).collect()
    }

    /// 2778-zczq: a router.decision the digest admits lands in the router's
    /// residency book on its lane; a refused one does not.
    #[test]
    fn an_admitted_router_decision_fills_the_residency_book() {
        // gpu.status reconciles the same book; its tests hold this lock.
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let t = tempfile::tempdir().unwrap();
        let sock = t
            .path()
            .join("run")
            .join(crate::CURATED_METRICS_SOCKET_FILE);
        let digest = Digest::open(&t.path().join("state")).unwrap();
        let listener = bind(&sock).unwrap();
        let stop = Arc::new(AtomicBool::new(false));
        let s2 = Arc::clone(&stop);
        let h =
            std::thread::spawn(move || serve(listener, digest, move || s2.load(Ordering::SeqCst)));
        let span = r#"{"v":1,"kind":"router.decision","session":"s-1","trace":"t-1","harness":"claude","profile":"linux","lane":"expert","role":"EXPERTS","model":"zczq-fixture-explainer","candidates":1,"param_set":"-","params_source":"unknown","total":12,"outcome":"ok"}"#;
        let bad = span
            .replace("zczq-fixture-explainer", "zczq-fixture-refused")
            .replace(r#""total":12"#, r#""total":12,"answer":"SECRET""#);
        let got = ask(&sock, &format!("{span}\n{bad}\n"));
        stop.store(true, Ordering::SeqCst);
        // 2834-hr7z: the accept blocks; one connection wakes it to see stop.
        let _ = std::os::unix::net::UnixStream::connect(&sock);
        h.join().unwrap();
        assert_eq!(got[0], "ok:curated-event:router.decision", "{got:?}");
        assert!(got[1].starts_with("refused:"), "{got:?}");
        let book = crate::router_residency::residency();
        let book = book.lock().unwrap_or_else(|e| e.into_inner());
        let lane_of = |m: &str| book.residents.iter().find(|r| r.model == m).map(|r| r.lane);
        assert_eq!(
            lane_of("zczq-fixture-explainer"),
            Some(tillandsias_core::experts_rungs::Lane::Experts)
        );
        assert_eq!(lane_of("zczq-fixture-refused"), None);
    }

    /// 3080-ia7n: send_to delivers one studio.admission span, the digest
    /// admits it, and it lands in the day's curated file. With no socket,
    /// send_to answers None and does not wait.
    #[test]
    fn send_to_delivers_a_studio_admission_span_to_the_day_file() {
        let t = tempfile::tempdir().unwrap();
        let sock = t
            .path()
            .join("run")
            .join(crate::CURATED_METRICS_SOCKET_FILE);
        let digest = Digest::open(&t.path().join("state")).unwrap();
        let day_file = digest.path_for(chrono::Utc::now().date_naive());
        let listener = bind(&sock).unwrap();
        let stop = Arc::new(AtomicBool::new(false));
        let s2 = Arc::clone(&stop);
        let h =
            std::thread::spawn(move || serve(listener, digest, move || s2.load(Ordering::SeqCst)));
        let span = r#"{"v":1,"kind":"studio.admission","project":"lean-default","outcome":"refused","reason":"runtime_busy","need_mb":22016,"available_mb":47411,"reserved_mb":30720,"cap_mb":47616}"#;
        let got = send_to(&sock, span);
        stop.store(true, Ordering::SeqCst);
        let _ = std::os::unix::net::UnixStream::connect(&sock);
        h.join().unwrap();
        assert_eq!(got.as_deref(), Some("ok:curated-event:studio.admission"));
        let written = std::fs::read_to_string(&day_file).unwrap();
        assert!(written.contains(r#""reserved_mb":30720"#), "{written}");
        let t0 = std::time::Instant::now();
        assert_eq!(send_to(&t.path().join("absent.sock"), span), None);
        assert!(t0.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn the_socket_answers_each_line_and_only_admitted_events_reach_the_digest() {
        use std::os::unix::fs::PermissionsExt as _;
        let t = tempfile::tempdir().unwrap();
        let sock = t
            .path()
            .join("run")
            .join(crate::CURATED_METRICS_SOCKET_FILE);
        let digest = Digest::open(&t.path().join("state")).unwrap();
        let day_file = digest.path_for(chrono::Utc::now().date_naive());
        let listener = bind(&sock).unwrap();
        assert_eq!(
            std::fs::metadata(&sock).unwrap().permissions().mode() & 0o777,
            0o600
        );
        // 2703-fjbp: the directory a forge may be given holds only the socket.
        let dir = sock.parent().unwrap();
        // 2953-e8fk: served as root (a VM guest), the forge account may connect
        // but neither list the shared directory nor replace the socket.
        {
            use std::os::unix::fs::MetadataExt as _;
            let (d, s) = (
                std::fs::metadata(dir).unwrap(),
                std::fs::metadata(&sock).unwrap(),
            );
            match crate::mcp_socket::forge_owner_for_euid(unsafe { libc::geteuid() }) {
                Some(forge) => {
                    assert_eq!((s.uid(), s.gid()), (forge, forge));
                    assert_eq!((d.uid(), d.gid(), d.mode() & 0o777), (0, forge, 0o710));
                }
                None => assert_eq!(d.mode() & 0o777, 0o700),
            }
        }
        let entries: Vec<_> = std::fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(
            entries,
            vec![std::ffi::OsString::from(crate::CURATED_METRICS_SOCKET_FILE)]
        );
        let stop = Arc::new(AtomicBool::new(false));
        let s2 = Arc::clone(&stop);
        let h =
            std::thread::spawn(move || serve(listener, digest, move || s2.load(Ordering::SeqCst)));

        let bad = GOOD.replace(r#""chars":11810"#, r#""chars":11810,"answer":"SECRET""#);
        let got = ask(&sock, &format!("{GOOD}\n{bad}\n\n{GOOD}\n"));
        assert_eq!(
            got,
            vec![
                "ok:curated-event:ctx.first_turn",
                "refused:curated-event:text-field:answer",
                "ok:curated-event:ctx.first_turn",
            ]
        );
        let huge = format!("{}\n", "x".repeat(MAX_EVENT_BYTES * 4));
        let got = ask(&sock, &huge);
        assert_eq!(got.len(), 1);
        assert!(
            got[0].starts_with("refused:curated-event:oversize:"),
            "{got:?}"
        );

        stop.store(true, Ordering::SeqCst);
        // 2834-hr7z: the accept blocks; one connection wakes it to see stop.
        let _ = std::os::unix::net::UnixStream::connect(&sock);
        h.join().unwrap();
        let body = std::fs::read_to_string(day_file).unwrap();
        assert_eq!(body.lines().count(), 2);
        assert!(!body.contains("SECRET"));
    }
}
