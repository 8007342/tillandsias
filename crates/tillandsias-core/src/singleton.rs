//! Singleton enforcement via file locking (flock).
//! @trace spec:singleton-guard, spec:graceful-shutdown

use fs2::FileExt;
use std::fs::{File, OpenOptions};
use std::io;
use std::io::{Read, Seek, SeekFrom, Write};
use std::process;
use std::time::Duration;
#[cfg(unix)]
use std::time::Instant;
#[cfg(unix)]
use tracing::info;
use tracing::{debug, warn};

/// A guard that ensures only one instance of the application is running.
pub struct SingletonGuard {
    _file: File,
}

/// `true` when a failed `try_lock_exclusive` means "someone else holds the
/// lock" rather than a real I/O error. On Unix that surfaces as
/// `ErrorKind::WouldBlock` (EWOULDBLOCK); on Windows `LockFileEx` fails with
/// `ERROR_LOCK_VIOLATION`, which std maps to an uncategorized kind — so
/// compare against `fs2::lock_contended_error()` (the canonical
/// platform-specific contention errno) instead of the kind alone. The
/// kind-only check made every busy-lock path on Windows report a hard error:
/// a second tray instance died with "Failed to try-lock" instead of the
/// clean "already running" exit.
fn is_lock_contended(err: &io::Error) -> bool {
    err.kind() == io::ErrorKind::WouldBlock
        || err.raw_os_error() == fs2::lock_contended_error().raw_os_error()
}

impl SingletonGuard {
    /// Try to acquire the singleton lock without signalling or terminating an
    /// existing owner. Returns `Ok(None)` when another instance already holds
    /// the lock.
    pub fn try_acquire(name: &str) -> Result<Option<Self>, String> {
        if std::env::var("TILLANDSIAS_NO_SINGLETON").is_ok() {
            return Ok(Some(Self {
                _file: OpenOptions::new()
                    .read(true)
                    .write(true)
                    .create(true)
                    .truncate(false)
                    .open("/dev/null")
                    .unwrap(),
            }));
        }
        let name = std::env::var("TILLANDSIAS_LOCK_NAME").unwrap_or_else(|_| name.to_string());
        let lock_dir = dirs::runtime_dir()
            .or_else(dirs::cache_dir)
            .ok_or_else(|| "Could not determine runtime/cache directory".to_string())?
            .join("tillandsias");

        std::fs::create_dir_all(&lock_dir).map_err(|e| {
            format!(
                "Failed to create lock directory {}: {e}",
                lock_dir.display()
            )
        })?;

        let lock_path = lock_dir.join(format!("{}.lock", name));
        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|e| format!("Failed to open lockfile {}: {e}", lock_path.display()))?;

        match file.try_lock_exclusive() {
            Ok(()) => {}
            Err(err) if is_lock_contended(&err) => return Ok(None),
            Err(err) => return Err(format!("Failed to try-lock {}: {err}", lock_path.display())),
        }

        file.set_len(0)
            .map_err(|e| format!("Failed to truncate lockfile: {e}"))?;
        file.seek(SeekFrom::Start(0))
            .map_err(|e| format!("Failed to seek lockfile: {e}"))?;
        write!(file, "{}", process::id())
            .map_err(|e| format!("Failed to write PID to lockfile: {e}"))?;
        file.flush()
            .map_err(|e| format!("Failed to flush lockfile: {e}"))?;

        Ok(Some(Self { _file: file }))
    }

    /// Acquire an exclusive lock on the singleton lockfile.
    ///
    /// If the lock is already held by another process:
    /// 1. Attempt to signal the existing process to exit.
    /// 2. Wait up to `timeout` for it to exit.
    /// 3. If it doesn't exit, forcefully terminate it.
    /// 4. Acquire the lock and write our own PID.
    pub fn acquire(name: &str, timeout: Duration) -> Result<Self, String> {
        Self::acquire_sparing(name, timeout, |_| false)
    }

    /// [`acquire`](Self::acquire), except that a holder for which `spare(pid)`
    /// is true is neither signalled nor terminated: the call fails instead
    /// (3072-cz4q). The takeover exists so a newer instance replaces an older
    /// one of its own kind; a caller of another kind names the holders it must
    /// leave alone.
    pub fn acquire_sparing(
        name: &str,
        timeout: Duration,
        spare: impl Fn(i32) -> bool,
    ) -> Result<Self, String> {
        if std::env::var("TILLANDSIAS_NO_SINGLETON").is_ok() {
            return Ok(Self {
                _file: OpenOptions::new()
                    .read(true)
                    .write(true)
                    .create(true)
                    .truncate(false)
                    .open("/dev/null")
                    .unwrap(),
            });
        }
        let name = std::env::var("TILLANDSIAS_LOCK_NAME").unwrap_or_else(|_| name.to_string());
        let lock_dir = dirs::runtime_dir()
            .or_else(dirs::cache_dir)
            .ok_or_else(|| "Could not determine runtime/cache directory".to_string())?
            .join("tillandsias");

        std::fs::create_dir_all(&lock_dir).map_err(|e| {
            format!(
                "Failed to create lock directory {}: {e}",
                lock_dir.display()
            )
        })?;

        let lock_path = lock_dir.join(format!("{}.lock", name));

        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|e| format!("Failed to open lockfile {}: {e}", lock_path.display()))?;

        // Try to acquire lock non-blocking first
        if let Err(_e) = file.try_lock_exclusive() {
            debug!(target: "tillandsias_core", path = %lock_path.display(), "lockfile is busy; attempting to terminate owner");

            // Read PID from lockfile
            let mut pid_str = String::new();
            let _ = file.read_to_string(&mut pid_str);
            let owner_pid = pid_str.trim().parse::<i32>().ok();

            if let Some(pid) = owner_pid.filter(|&pid| pid != process::id() as i32) {
                // 3072-cz4q: a holder the caller must not replace is refused,
                // never signalled.
                if spare(pid) {
                    return Err(format!(
                        "another instance (pid {:?}) still holds {}",
                        owner_pid,
                        lock_path.display()
                    ));
                }
                Self::terminate_process(pid, timeout);
            }

            // Poll for the lock with a hard deadline instead of a blocking
            // `lock_exclusive()`. The blocking wait hung FOREVER when the
            // owner never exited — on Windows `terminate_process` is a no-op,
            // so a second GUI tray instance (no console, no visible error)
            // just wedged invisibly, reading as a silent startup failure.
            // Bounded-wait-then-error is the honest behavior on every
            // platform: the caller logs the refusal and exits cleanly.
            let deadline = std::time::Instant::now() + timeout;
            loop {
                match file.try_lock_exclusive() {
                    Ok(()) => break,
                    Err(err) if is_lock_contended(&err) => {
                        if std::time::Instant::now() >= deadline {
                            return Err(format!(
                                "another instance (pid {:?}) still holds {} after {:?}",
                                owner_pid,
                                lock_path.display(),
                                timeout
                            ));
                        }
                        std::thread::sleep(Duration::from_millis(100));
                    }
                    Err(err) => {
                        return Err(format!(
                            "Failed to acquire exclusive lock on {}: {err}",
                            lock_path.display()
                        ));
                    }
                }
            }
        }

        // Truncate and write own PID
        file.set_len(0)
            .map_err(|e| format!("Failed to truncate lockfile: {e}"))?;
        file.seek(SeekFrom::Start(0))
            .map_err(|e| format!("Failed to seek lockfile: {e}"))?;
        write!(file, "{}", process::id())
            .map_err(|e| format!("Failed to write PID to lockfile: {e}"))?;
        file.flush()
            .map_err(|e| format!("Failed to flush lockfile: {e}"))?;

        Ok(Self { _file: file })
    }

    #[allow(unused_variables)]
    fn terminate_process(pid: i32, timeout: Duration) {
        #[cfg(unix)]
        {
            unsafe {
                // 1. Signal SIGTERM
                debug!(target: "tillandsias_core", %pid, "sending SIGTERM to existing instance");
                if libc::kill(pid, libc::SIGTERM) != 0 {
                    let err = std::io::Error::last_os_error();
                    if err.kind() != std::io::ErrorKind::NotFound {
                        warn!(target: "tillandsias_core", %pid, error = %err, "failed to send SIGTERM");
                    }
                    return;
                }

                // 2. Wait
                let start = Instant::now();
                while start.elapsed() < timeout {
                    // Check if process is still alive (0 means still alive, -1 and ESRCH means it's gone)
                    if libc::kill(pid, 0) != 0 {
                        info!(target: "tillandsias_core", %pid, "existing instance exited gracefully");
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(100));
                }

                // 3. SIGKILL
                warn!(target: "tillandsias_core", %pid, "existing instance did not exit; sending SIGKILL");
                let _ = libc::kill(pid, libc::SIGKILL);
            }
        }

        #[cfg(windows)]
        {
            // Windows implementation using windows-sys or winapi
            warn!(target: "tillandsias_core", pid, "cross-process termination not yet implemented on Windows");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::SingletonGuard;
    use std::process;

    #[test]
    fn acquire_times_out_instead_of_blocking_forever() {
        if std::env::var("TILLANDSIAS_NO_SINGLETON").is_ok() {
            return;
        }
        let name = format!("tillandsias-singleton-timeout-test-{}", process::id());
        let first = SingletonGuard::try_acquire(&name)
            .expect("first try_acquire should not error")
            .expect("first try_acquire should acquire");
        let timeout = std::time::Duration::from_millis(300);
        let start = std::time::Instant::now();
        let second = SingletonGuard::acquire(&name, timeout);
        assert!(
            second.is_err(),
            "acquire must refuse while the lock is held elsewhere"
        );
        assert!(
            start.elapsed() < std::time::Duration::from_secs(10),
            "acquire must return within the bounded deadline, not block forever"
        );
        drop(first);
    }

    /// 3072-cz4q: a holder the caller spares is refused and left running;
    /// the same holder not spared is what `acquire` signals.
    #[cfg(unix)]
    #[test]
    fn acquire_sparing_refuses_and_leaves_a_spared_holder_running() {
        if std::env::var("TILLANDSIAS_NO_SINGLETON").is_ok() {
            return;
        }
        let name = format!("tillandsias-singleton-sparing-test-{}", process::id());
        let first = SingletonGuard::try_acquire(&name)
            .expect("first try_acquire should not error")
            .expect("first try_acquire should acquire");
        // A stand-in holder: its pid goes into the held lockfile.
        let mut holder = process::Command::new("sleep")
            .arg("30")
            .spawn()
            .expect("spawn sleep");
        let holder_pid = holder.id() as i32;
        let lock_path = dirs::runtime_dir()
            .or_else(dirs::cache_dir)
            .expect("runtime or cache dir")
            .join("tillandsias")
            .join(format!("{name}.lock"));
        std::fs::write(&lock_path, holder_pid.to_string()).expect("write holder pid");

        let asked = std::cell::Cell::new(None);
        let refused =
            SingletonGuard::acquire_sparing(&name, std::time::Duration::from_millis(300), |pid| {
                asked.set(Some(pid));
                true
            });
        assert!(refused.is_err(), "a spared holder must be refused");
        assert_eq!(
            asked.get(),
            Some(holder_pid),
            "the predicate sees the holder's pid"
        );
        assert!(
            holder.try_wait().expect("try_wait").is_none(),
            "a spared holder must not be signalled"
        );

        let _ = holder.kill();
        let _ = holder.wait();
        drop(first);
        let _ = std::fs::remove_file(&lock_path);
    }

    #[test]
    fn try_acquire_returns_none_when_lock_is_busy() {
        if std::env::var("TILLANDSIAS_NO_SINGLETON").is_ok() {
            return;
        }

        let name = format!("tillandsias-singleton-test-{}", process::id());
        let first = SingletonGuard::try_acquire(&name)
            .expect("first try_acquire should not error")
            .expect("first try_acquire should acquire");
        let second =
            SingletonGuard::try_acquire(&name).expect("second try_acquire should not error");
        assert!(
            second.is_none(),
            "second try_acquire must not steal the lock"
        );
        drop(first);
        let third = SingletonGuard::try_acquire(&name)
            .expect("third try_acquire should not error")
            .expect("third try_acquire should acquire after drop");
        drop(third);
    }
}
