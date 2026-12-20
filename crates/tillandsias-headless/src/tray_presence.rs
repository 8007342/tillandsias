//! ORDER 1944-trsp — one tray per enclave, and a CLI that can tell.
//!
//! lenovinha 2026-11-01: `--studio comfyui` spawned a tray companion although a
//! tray had run for 16 h. The CLI judged presence by `connect()` to
//! `control.sock`, and that socket was gone: a tray's start removed any
//! existing `control.sock` and bound its own, and its graceful exit removed the
//! path again, so a second tray start (here at 20:52Z the day before, seen in
//! `launcher.lock`/`msg.sock` mtimes) left the live tray listening on an
//! unlinked socket — alive and unreachable. The companion then ran its start
//! (schedulers, the vault probe that recreates the vault) before the D-Bus
//! singleton check could refuse it.
//!
//! The fix is a lifetime lock that a socket cannot lose: the tray takes an
//! exclusive `flock` on `tray.lock` as its FIRST act and holds it until exit;
//! the kernel drops it when the process dies, so it is never stale. A second
//! tray that cannot take it refuses before any side effect, and the CLI reads
//! it to tell "no tray" from "a tray whose socket is gone".
// @trace order:1944-trsp, order:2121-detz, spec:singleton-guard, spec:tray-host-control-socket

use std::path::{Path, PathBuf};

pub(crate) const LOCK_FILE: &str = "tray.lock";

/// What the CLI found before deciding whether to start a tray companion.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Presence {
    /// A tray answers on its control socket: attach to it.
    Listening,
    /// A tray holds the lock but its control socket does not answer. Never
    /// spawn a second tray over it.
    AliveWithoutSocket { pid: Option<u32> },
    /// No tray: a companion may be started.
    Absent,
}

pub(crate) fn lock_path(dir: &Path) -> PathBuf {
    dir.join(LOCK_FILE)
}

/// Held for the tray's lifetime; dropping it (or the process dying) releases it.
#[cfg_attr(not(feature = "tray"), allow(dead_code))]
#[derive(Debug)]
pub(crate) struct TrayLock {
    #[allow(dead_code)]
    file: std::fs::File,
}

#[cfg(unix)]
impl Drop for TrayLock {
    fn drop(&mut self) {
        unlock(&self.file);
    }
}

/// Release the lock now. Closing the file is not enough (2121-detz): a child
/// forked from this process holds a copy of the descriptor until its exec, and
/// the lock lasts as long as any copy does. LOCK_UN ends it for all of them.
#[cfg(unix)]
fn unlock(file: &std::fs::File) {
    use std::os::fd::AsRawFd as _;
    // SAFETY: a valid open descriptor.
    unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_UN) };
}

/// Take the lock on `file` as `mode` (LOCK_EX or LOCK_SH) without waiting.
#[cfg(unix)]
fn try_flock(file: &std::fs::File, mode: libc::c_int) -> Result<bool, std::io::Error> {
    use std::os::fd::AsRawFd as _;
    // SAFETY: a valid open descriptor; LOCK_NB never blocks.
    let rc = unsafe { libc::flock(file.as_raw_fd(), mode | libc::LOCK_NB) };
    if rc == 0 {
        return Ok(true);
    }
    let err = std::io::Error::last_os_error();
    if err.raw_os_error() == Some(libc::EWOULDBLOCK) {
        Ok(false)
    } else {
        Err(err)
    }
}

fn holder_pid(dir: &Path) -> Option<u32> {
    std::fs::read_to_string(lock_path(dir))
        .ok()
        .and_then(|s| s.trim().parse().ok())
}

/// Take the tray lock in `dir`, or refuse naming the tray that holds it.
#[cfg_attr(not(feature = "tray"), allow(dead_code))]
#[cfg(unix)]
pub(crate) fn acquire(dir: &Path) -> Result<TrayLock, String> {
    use std::io::Write as _;
    std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let path = lock_path(dir);
    let mut file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(&path)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    match try_flock(&file, libc::LOCK_EX) {
        Ok(true) => {
            let _ = file.set_len(0);
            let _ = write!(file, "{}", std::process::id());
            Ok(TrayLock { file })
        }
        Ok(false) => Err(format!(
            "another tray already owns this enclave ({}); this one exits without touching it",
            holder_pid(dir).map_or_else(|| "pid unknown".to_string(), |p| format!("pid {p}"))
        )),
        Err(e) => Err(format!("{}: flock: {e}", path.display())),
    }
}

#[cfg_attr(not(feature = "tray"), allow(dead_code))]
#[cfg(not(unix))]
pub(crate) fn acquire(dir: &Path) -> Result<TrayLock, String> {
    std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let path = lock_path(dir);
    let file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(&path)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    Ok(TrayLock { file })
}

#[cfg_attr(not(feature = "tray"), allow(dead_code))]
#[cfg(unix)]
/// Bind the control socket at `path`, replacing only a STALE file: one that
/// still answers belongs to a live tray, and unlinking it is what left the
/// 16 h tray unreachable on 2026-11-01.
pub(crate) fn bind_control_socket(path: &Path) -> Result<std::os::unix::net::UnixListener, String> {
    use std::os::unix::net::{UnixListener, UnixStream};
    if path.exists() {
        if UnixStream::connect(path).is_ok() {
            return Err(format!(
                "control socket {} is served by another process; not replacing it",
                path.display()
            ));
        }
        std::fs::remove_file(path)
            .map_err(|err| format!("failed to remove stale control socket: {err}"))?;
    }
    UnixListener::bind(path).map_err(|err| format!("failed to bind control socket: {err}"))
}

/// Whether a tray holds the lock in `dir`, without keeping it.
#[cfg(unix)]
fn lock_is_held(dir: &Path) -> bool {
    let Ok(file) = std::fs::OpenOptions::new().read(true).open(lock_path(dir)) else {
        return false;
    };
    held_by_a_tray(&file)
}

/// Whether the lock on `file` is taken. The probe takes it shared, so two
/// probes at once do not mistake each other for a tray, and gives it back.
#[cfg(unix)]
fn held_by_a_tray(file: &std::fs::File) -> bool {
    match try_flock(file, libc::LOCK_SH) {
        Ok(true) => {
            unlock(file);
            false
        }
        Ok(false) => true,
        Err(_) => false,
    }
}

#[cfg(not(unix))]
fn lock_is_held(_dir: &Path) -> bool {
    false
}

/// `Some(holder pid)` when a process OTHER than this one holds the tray lock
/// in `dir` (1946-shsc): that process owns the enclave, and this one's exit
/// must leave its containers alone. `None` when this process holds it or
/// nobody does.
pub(crate) fn owner_elsewhere(dir: &Path) -> Option<Option<u32>> {
    if !lock_is_held(dir) {
        return None;
    }
    let pid = holder_pid(dir);
    if pid == Some(std::process::id()) {
        None
    } else {
        Some(pid)
    }
}

/// The CLI's presence check: the socket answers, or the lock says a tray lives.
pub(crate) fn presence(dir: &Path, socket_listening: bool) -> Presence {
    if socket_listening {
        Presence::Listening
    } else if lock_is_held(dir) {
        Presence::AliveWithoutSocket {
            pid: holder_pid(dir),
        }
    } else {
        Presence::Absent
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    fn scratch(tag: &str) -> PathBuf {
        // /dev/shm on Linux; macOS has none, so its temp dir.
        let shm = PathBuf::from("/dev/shm");
        let root = if shm.is_dir() {
            shm
        } else {
            std::env::temp_dir()
        };
        let d = root.join(format!("trsp-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    /// The exact 2026-11-01 case: a live tray holds the lock and its control
    /// socket path is GONE (a second tray's start and exit unlinked it). The
    /// CLI must see a live tray and never spawn; a second tray must refuse.
    #[test]
    fn a_live_tray_whose_socket_was_unlinked_is_still_seen_and_never_doubled() {
        let dir = scratch("unlinked");
        let live = acquire(&dir).expect("the first tray takes the lock");
        assert!(
            !dir.join("control.sock").exists(),
            "no socket, as on lenovinha"
        );

        // Pre-fix decision: connect() failed, so the CLI spawned a companion.
        assert_eq!(
            presence(&dir, false),
            Presence::AliveWithoutSocket {
                pid: Some(std::process::id())
            }
        );
        let second = acquire(&dir).unwrap_err();
        assert!(second.contains("another tray already owns"), "{second}");

        // Once the live tray exits, its lock is gone with it: a new tray starts.
        drop(live);
        assert_eq!(presence(&dir, false), Presence::Absent);
        let next = acquire(&dir).expect("lock is free after the owner exits");
        // A listening socket always means attach.
        assert_eq!(presence(&dir, true), Presence::Listening);
        drop(next);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The 10-31 chain: tray A is live (lock + socket); tray B starts and is
    /// refused; A's control.sock still answers afterwards. Pre-fix B unlinked
    /// and rebound the socket and its exit removed the path.
    #[test]
    fn a_refused_second_tray_leaves_the_first_trays_socket_answering() {
        use std::os::unix::net::UnixStream;
        let dir = scratch("chain");
        let sock = dir.join("control.sock");
        let _a_lock = acquire(&dir).expect("tray A takes the lock");
        let _a_listener = bind_control_socket(&sock).expect("tray A binds its socket");
        assert!(UnixStream::connect(&sock).is_ok(), "A answers");

        // Tray B: refused at the lock, its first act, so it never reaches the
        // socket; and the bind guard refuses it even if it did.
        assert!(acquire(&dir).is_err());
        let b = bind_control_socket(&sock).unwrap_err();
        assert!(b.contains("served by another process"), "{b}");

        assert!(
            UnixStream::connect(&sock).is_ok(),
            "A still answers after B"
        );
        assert_eq!(presence(&dir, true), Presence::Listening);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Leave `path` as a dead tray leaves it: a socket file whose listener
    /// lived and died in another process.
    ///
    /// 2001-sock: the listener must never exist in THIS process. A listener
    /// bound and dropped here is copied into every child a parallel test forks
    /// before that child's exec, and while a copy lives, connect succeeds on
    /// the "dead" socket (measured: 5718 of 20000 trials with 8 spawning
    /// threads, 0 of 20000 with none). A child that binds, listens and exits
    /// holds the only copy, so the socket is dead once it is reaped.
    fn stale_socket_from_a_dead_process(path: &Path) {
        use std::os::unix::ffi::OsStrExt as _;
        let bytes = path.as_os_str().as_bytes();
        // SAFETY: all-zero is a valid sockaddr_un; built before the fork so
        // the child only makes syscalls.
        let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
        assert!(bytes.len() < addr.sun_path.len(), "socket path too long");
        addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
        for (dst, src) in addr.sun_path.iter_mut().zip(bytes) {
            *dst = *src as libc::c_char;
        }
        let len = std::mem::size_of::<libc::sockaddr_un>() as libc::socklen_t;
        // SAFETY: the child calls only async-signal-safe functions, then _exit.
        let pid = unsafe { libc::fork() };
        assert!(pid >= 0, "fork failed");
        if pid == 0 {
            unsafe {
                let fd = libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0);
                let ok = fd >= 0
                    && libc::bind(fd, (&raw const addr).cast(), len) == 0
                    && libc::listen(fd, 1) == 0;
                libc::_exit(if ok { 0 } else { 1 });
            }
        }
        let mut status = 0;
        // SAFETY: pid is our own child.
        assert_eq!(unsafe { libc::waitpid(pid, &mut status, 0) }, pid);
        assert!(
            libc::WIFEXITED(status) && libc::WEXITSTATUS(status) == 0,
            "the child could not bind {}",
            path.display()
        );
    }

    /// A stale socket file (its tray died) is replaced; the guard only
    /// protects a socket that answers.
    #[test]
    fn a_stale_socket_file_is_replaced() {
        let dir = scratch("stale");
        std::fs::create_dir_all(&dir).unwrap();
        let sock = dir.join("control.sock");
        stale_socket_from_a_dead_process(&sock);
        assert!(sock.exists(), "the dead listener left its file");
        if let Err(e) = bind_control_socket(&sock) {
            panic!("a dead tray's socket must be replaced: {e}");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 1946-shsc: while this process holds the lock it owns the enclave;
    /// when a lock is held by a pid that is not ours, another process owns
    /// it; with no lock, nobody does.
    #[test]
    fn the_enclave_owner_is_the_lock_holder() {
        let dir = scratch("owner");
        assert_eq!(owner_elsewhere(&dir), None, "no lock, no owner");
        let lock = acquire(&dir).unwrap();
        assert_eq!(owner_elsewhere(&dir), None, "we hold it: we own it");
        // Another holder: the pid recorded in the lock is not ours.
        std::fs::write(lock_path(&dir), "1").unwrap();
        assert_eq!(owner_elsewhere(&dir), Some(Some(1)));
        drop(lock);
        assert_eq!(owner_elsewhere(&dir), None, "released: nobody owns it");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 2121-detz: a child forked by another thread holds a copy of every
    /// descriptor until its exec. `try_clone` makes the same kind of copy. The
    /// lock must be free once its owner drops it, and after a probe, although
    /// the copy is still open.
    #[test]
    fn a_copied_descriptor_does_not_keep_the_lock() {
        let dir = scratch("copy");
        let lock = acquire(&dir).unwrap();
        let _copy = lock.file.try_clone().unwrap();
        drop(lock);
        assert_eq!(presence(&dir, false), Presence::Absent, "owner dropped it");

        let probe = std::fs::File::open(lock_path(&dir)).unwrap();
        let _probe_copy = probe.try_clone().unwrap();
        assert!(!held_by_a_tray(&probe));
        drop(probe);
        acquire(&dir).expect("a finished probe holds nothing");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Two CLIs may look at the same moment: neither is a tray.
    #[test]
    fn a_probe_in_progress_is_not_a_tray() {
        let dir = scratch("probes");
        drop(acquire(&dir).unwrap());
        let other = std::fs::File::open(lock_path(&dir)).unwrap();
        assert!(try_flock(&other, libc::LOCK_SH).unwrap());
        assert_eq!(presence(&dir, false), Presence::Absent);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn no_lock_file_means_no_tray() {
        let dir = scratch("absent");
        assert_eq!(presence(&dir, false), Presence::Absent);
    }
}
