//! A4 (order 2699-thhe) step 3: the tray's curated metrics socket.
//!
//! One local unix socket, `$XDG_RUNTIME_DIR/tillandsias/curated-metrics/curated.sock`
//! (socket 0600, its directory 0700 and holding nothing else, so a forge can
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
    Ok(l)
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
        if writeln!(out, "{}", digest.handle_line(&line)).is_err() {
            return;
        }
    }
}

/// Accept connections until `stop()` says so. One connection at a time: the
/// events are tiny and the digest has one writer.
pub(crate) fn serve(listener: UnixListener, digest: Digest, stop: impl Fn() -> bool) {
    let _ = listener.set_nonblocking(true);
    while !stop() {
        match listener.accept() {
            Ok((s, _)) => {
                let _ = s.set_nonblocking(false);
                serve_conn(s, &digest);
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(100));
            }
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
    std::thread::spawn(move || serve(listener, digest, stop));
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
        assert_eq!(
            std::fs::metadata(dir).unwrap().permissions().mode() & 0o777,
            0o700
        );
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
        h.join().unwrap();
        let body = std::fs::read_to_string(day_file).unwrap();
        assert_eq!(body.lines().count(), 2);
        assert!(!body.contains("SECRET"));
    }
}
