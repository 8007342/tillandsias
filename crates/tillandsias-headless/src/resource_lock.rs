//! Advisory per-resource file locks serializing container check+act sections.
//!
//! Order 232 (R4 of the race-safeguards ratification, order 160): two parallel
//! tillandsias processes (a user launch + the vsock liveness probe, or two
//! cloud launches) could both observe "proxy not running" and both `podman run
//! --name tillandsias-proxy`, one losing with "name already in use". Every
//! shared-resource ensure path now takes an exclusive advisory flock across
//! its whole check+act window: one process wins, the loser waits (bounded) and
//! then observes the winner's result idempotently.
//!
//! Locks live under `$XDG_RUNTIME_DIR/tillandsias-locks/` (same directory the
//! smoke lock uses) so they vanish on reboot and never outlive the user
//! session; the fallback for sessions without a runtime dir is a per-uid
//! directory under the system temp dir. `flock(2)` releases on fd close, so
//! a killed process can never leave a stale lock.
//!
//! @trace plan/issues/race-safeguards-research-2026-07-02.md (R4)

use std::fs::{self, File};
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// How often a waiter re-polls a contended lock. Coarse on purpose — these
/// sections are seconds-to-minutes long (podman run / image build), so a
/// 100ms poll adds negligible latency while keeping the loop cheap.
const CONTENTION_POLL: Duration = Duration::from_millis(100);

/// RAII guard: the advisory lock is held for the guard's lifetime and
/// released when the guard (and its fd) drops — including on panic or kill.
#[derive(Debug)]
pub struct ResourceLockGuard {
    _file: File,
}

// @trace order:1845-8iqu
/// Pure resolution of the lock directory from an `XDG_RUNTIME_DIR` value.
/// Kept env-free so the fallback rules are testable without touching the
/// process environment.
// A non-unix TEST build has no caller: production lock_dir() is cfg(not(test))
// and this function's own test is cfg(all(test, unix)) — so the windows-gnu
// cross-target clippy (-D warnings) saw dead code and evicted #629.
#[cfg_attr(all(test, not(unix)), allow(dead_code))]
fn lock_dir_from(xdg_runtime_dir: Option<&str>) -> PathBuf {
    if let Some(dir) = xdg_runtime_dir {
        let trimmed = dir.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed).join("tillandsias-locks");
        }
    }
    // No user runtime dir (rare: system services, stripped CI sandboxes).
    // Per-uid suffix keeps multi-user hosts from sharing a lock namespace.
    #[cfg(unix)]
    let uid = unsafe { libc::getuid() };
    #[cfg(not(unix))]
    let uid = 0u32;
    std::env::temp_dir().join(format!("tillandsias-locks-{uid}"))
}

#[cfg(not(test))]
fn lock_dir() -> PathBuf {
    lock_dir_from(std::env::var("XDG_RUNTIME_DIR").ok().as_deref())
}

/// Test builds never read the process env for the lock dir (order 1845-8iqu).
/// Many tests set `XDG_RUNTIME_DIR` to a scratch dir under `env_lock()` and
/// delete it afterwards; any test that took a resource lock without holding
/// that mutex (the token-rotation tests) could resolve the scratch dir and
/// then find it gone (`resource-lock: open ...: No such file`). A
/// process-private dir makes every test in the crate immune, present and
/// future, while all of them still contend on the same files with each other.
#[cfg(test)]
fn lock_dir() -> PathBuf {
    tillandsias_core::test_scratch::path(format!("tillandsias-locks-test-{}", std::process::id()))
}

/// Lock-file name prefix/suffix shared by `lock_path` and the
/// `held_resources_with_prefix` scanner so the two cannot drift apart.
const LOCK_FILE_PREFIX: &str = "resource-";
const LOCK_FILE_SUFFIX: &str = ".lock";

fn lock_path(resource: &str) -> PathBuf {
    // Resource names are internal constants ("proxy", "image-forge"); keep
    // the file name shape obvious for operators inspecting the lock dir.
    lock_dir().join(format!("{LOCK_FILE_PREFIX}{resource}{LOCK_FILE_SUFFIX}"))
}

/// Lock mode: exclusive for check+act mutators, shared for operations that
/// only require the resource to REMAIN STABLE while they run (order 235:
/// vault exec readers/writers hold shared; a vault recreate holds exclusive,
/// so it waits for in-flight lease holders and vice versa — flock(2) LOCK_SH
/// vs LOCK_EX gives exactly read/write-lock semantics across processes).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LockMode {
    Exclusive,
    Shared,
}

#[cfg(unix)]
fn try_lock(file: &File, mode: LockMode) -> Result<bool, String> {
    use std::os::unix::io::AsRawFd;
    let op = match mode {
        LockMode::Exclusive => libc::LOCK_EX,
        LockMode::Shared => libc::LOCK_SH,
    };
    // flock(2) is interruptible: a signal delivered mid-call returns EINTR,
    // which is NOT a statement about the lock. Treating it as one is a silent
    // misreport in the worst direction — `is_held` maps every Err to "held",
    // so one stray SIGCHLD turns a released lock into a held one and the
    // teardown path leaks a container. Retry instead; EINTR carries no verdict.
    loop {
        let rc = unsafe { libc::flock(file.as_raw_fd(), op | libc::LOCK_NB) };
        if rc == 0 {
            return Ok(true);
        }
        let err = std::io::Error::last_os_error();
        return match err.raw_os_error() {
            Some(libc::EWOULDBLOCK) => Ok(false),
            Some(libc::EINTR) => continue,
            _ => Err(format!("flock: {err}")),
        };
    }
}

#[cfg(not(unix))]
fn try_lock(_file: &File, _mode: LockMode) -> Result<bool, String> {
    // Non-unix hosts do not run the podman ensure paths these locks protect
    // (the Windows host manages containers inside the WSL2 Linux guest, where
    // the unix implementation is active). Degrade to no serialization rather
    // than failing compilation.
    Ok(true)
}

/// Take the exclusive lock for `resource` if nobody has it: `Ok(None)` when
/// another holder does. For a caller with its own way of waiting.
#[cfg_attr(not(feature = "host-services"), allow(dead_code))]
pub(crate) fn try_acquire(resource: &str) -> Result<Option<ResourceLockGuard>, String> {
    let path = lock_path(resource);
    let file = fs::create_dir_all(lock_dir())
        .and_then(|()| {
            fs::OpenOptions::new()
                .create(true)
                .truncate(false)
                .write(true)
                .open(&path)
        })
        .map_err(|e| format!("resource-lock: {}: {e}", path.display()))?;
    Ok(try_lock(&file, LockMode::Exclusive)?.then_some(ResourceLockGuard { _file: file }))
}

/// A note every tillandsias process of this user can read until a restart.
#[cfg_attr(not(feature = "host-services"), allow(dead_code))]
pub(crate) fn note_path(name: &str) -> PathBuf {
    lock_dir().join(name)
}

/// Acquire the exclusive advisory lock for `resource`, waiting up to
/// `timeout` on contention. Returns a guard that releases on drop.
///
/// The wait is a bounded LOCK_NB poll (flock(2) has no native timeout).
/// Timing out is a loud error — it means another tillandsias process has
/// held the resource for the whole window (wedged build, hung podman), and
/// proceeding unserialized would recreate the exact race this lock exists
/// to prevent.
pub fn acquire(
    resource: &str,
    timeout: Duration,
    debug: bool,
) -> Result<ResourceLockGuard, String> {
    acquire_mode(resource, LockMode::Exclusive, timeout, debug)
}

/// Shared-mode acquire (order 235): concurrent shared holders coexist; an
/// exclusive holder excludes them all and vice versa.
#[cfg(any(test, feature = "vault"))]
pub fn acquire_shared(
    resource: &str,
    timeout: Duration,
    debug: bool,
) -> Result<ResourceLockGuard, String> {
    acquire_mode(resource, LockMode::Shared, timeout, debug)
}

/// Non-blocking probe: is `resource` currently held (in EITHER mode) by any
/// process — including this one via another fd?
///
/// Order 443 slice 3: launch-in-flight markers are advisory flocks a launch
/// holds across its pre-create window (no container exists yet for `podman
/// ps` to see). The shared-stack teardown probes them here before deciding
/// "no forge anywhere → tear down". flock(2) is per open-file-description,
/// so probing on a FRESH fd never releases (or is satisfied by) a lock held
/// on another fd — even one owned by the calling process itself.
///
/// A missing lock file means "never acquired on this boot" → not held. Any
/// OTHER error (unreadable dir, flock failure) counts as HELD: the callers
/// use this to gate destructive teardown, and a wrong "held" merely leaks a
/// container while a wrong "free" tears the stack out from under a live
/// sibling's launch (leak-not-destroy bias, same as order 233).
pub fn is_held(resource: &str) -> bool {
    let path = lock_path(resource);
    let file = match File::options().write(true).open(&path) {
        Ok(file) => file,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return false,
        Err(_) => return true,
    };
    // Probe with a SHARED lock: two concurrent probes coexist instead of
    // colliding (an exclusive probe momentarily holds the flock, so a
    // concurrent scan of the same file reads it as "held" — a live flake
    // under parallel launch-path scans), while a real holder still blocks
    // the shared probe because every holder acquires EXCLUSIVE. Contract:
    // this probe cannot see `acquire_shared` holders; nothing scans those.
    match try_lock(&file, LockMode::Shared) {
        // Acquired instantly → nobody held it. The probe lock releases when
        // `file` drops at the end of this function.
        Ok(acquired) => !acquired,
        Err(_) => true,
    }
}

/// Resource names starting with `prefix` whose advisory locks are currently
/// HELD, discovered by scanning the lock directory.
///
/// Lock files are deliberately never unlinked (unlink + re-create races a
/// concurrent acquirer onto a different inode, making a held lock invisible
/// to probers), so the directory accumulates released files; `is_held`
/// filters those out. A missing/unreadable lock dir yields an empty list —
/// nothing could have acquired a lock through it either (acquire fails loud
/// on an unwritable dir).
pub fn held_resources_with_prefix(prefix: &str) -> Vec<String> {
    let dir = lock_dir();
    let entries = match fs::read_dir(&dir) {
        Ok(entries) => entries,
        Err(_) => return Vec::new(),
    };
    let mut held = Vec::new();
    for entry in entries.flatten() {
        let file_name = entry.file_name();
        let Some(file_name) = file_name.to_str() else {
            continue;
        };
        let Some(resource) = file_name
            .strip_prefix(LOCK_FILE_PREFIX)
            .and_then(|name| name.strip_suffix(LOCK_FILE_SUFFIX))
        else {
            continue;
        };
        if resource.starts_with(prefix) && is_held(resource) {
            held.push(resource.to_string());
        }
    }
    held.sort();
    held
}

fn acquire_mode(
    resource: &str,
    mode: LockMode,
    timeout: Duration,
    debug: bool,
) -> Result<ResourceLockGuard, String> {
    let dir = lock_dir();
    fs::create_dir_all(&dir)
        .map_err(|e| format!("resource-lock: create lock dir {}: {e}", dir.display()))?;
    let path = lock_path(resource);
    let file = File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(&path)
        .map_err(|e| format!("resource-lock: open {}: {e}", path.display()))?;

    let start = Instant::now();
    let mut reported_contention = false;
    loop {
        if try_lock(&file, mode)? {
            return Ok(ResourceLockGuard { _file: file });
        }
        if !reported_contention {
            reported_contention = true;
            if debug {
                eprintln!(
                    "[tillandsias] waiting for '{resource}' lock ({mode:?}; held by another tillandsias process)"
                );
            }
        }
        if start.elapsed() >= timeout {
            return Err(format!(
                "resource-lock: timed out after {}s waiting for '{resource}' ({mode:?}; held by another tillandsias process; see {})",
                timeout.as_secs(),
                path.display()
            ));
        }
        std::thread::sleep(CONTENTION_POLL);
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    // Every test below resolves lock_dir(), which reads the PROCESS-GLOBAL
    // XDG_RUNTIME_DIR env var. Cargo runs tests as threads in one process, so
    // a sibling test elsewhere in this crate calling std::env::set_var on
    // that same var mid-test can transiently redirect where a lock file
    // lands — is_held_reflects_lock_lifecycle failed exactly this way in a
    // full parallel run and passed 3/3 alone (1242-4x53). Each test takes
    // crate::test_support::env_lock() (order 1437-5czv) for its duration.

    // @trace order:1845-8iqu
    /// Test builds ignore the env (see `lock_dir`); the production rules live
    /// in `lock_dir_from` and are pinned here without touching the env.
    #[test]
    fn lock_dir_from_follows_xdg_then_falls_back_per_uid() {
        assert_eq!(
            lock_dir_from(Some(" /run/user/1000 ")),
            PathBuf::from("/run/user/1000/tillandsias-locks")
        );
        for unset in [None, Some(""), Some("  ")] {
            let d = lock_dir_from(unset);
            assert!(
                d.to_string_lossy().contains("tillandsias-locks-"),
                "fallback must be a per-uid temp dir, got {}",
                d.display()
            );
        }
    }

    /// Two threads contending for the same resource serialize: the critical
    /// sections never overlap.
    #[test]
    fn same_resource_serializes_check_and_act() {
        let _env = crate::test_support::env_lock();
        let resource = format!("test-serialize-{}", std::process::id());
        let inside = Arc::new(AtomicBool::new(false));
        let overlaps = Arc::new(AtomicUsize::new(0));
        let mut handles = Vec::new();
        for _ in 0..4 {
            let resource = resource.clone();
            let inside = Arc::clone(&inside);
            let overlaps = Arc::clone(&overlaps);
            handles.push(std::thread::spawn(move || {
                let _g = acquire(&resource, Duration::from_secs(10), false)
                    .expect("acquire within timeout");
                if inside.swap(true, Ordering::SeqCst) {
                    overlaps.fetch_add(1, Ordering::SeqCst);
                }
                std::thread::sleep(Duration::from_millis(30));
                inside.store(false, Ordering::SeqCst);
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        assert_eq!(
            overlaps.load(Ordering::SeqCst),
            0,
            "critical sections overlapped despite the resource lock"
        );
    }

    /// Distinct resources do not serialize against each other: a held lock
    /// on resource A never blocks resource B.
    #[test]
    fn distinct_resources_do_not_contend() {
        let _env = crate::test_support::env_lock();
        let pid = std::process::id();
        let a = format!("test-distinct-a-{pid}");
        let b = format!("test-distinct-b-{pid}");
        let _ga = acquire(&a, Duration::from_secs(5), false).unwrap();
        // Must succeed immediately despite `a` being held.
        let started = Instant::now();
        let _gb = acquire(&b, Duration::from_secs(5), false).unwrap();
        assert!(
            started.elapsed() < Duration::from_secs(1),
            "distinct resource contended unexpectedly"
        );
    }

    /// A contended lock times out loudly instead of proceeding unserialized.
    #[test]
    fn contended_lock_times_out_loudly() {
        let _env = crate::test_support::env_lock();
        let resource = format!("test-timeout-{}", std::process::id());
        let _held = acquire(&resource, Duration::from_secs(5), false).unwrap();
        // flock is per open-file-description: a second open in the SAME
        // process contends exactly like another process would.
        let err = acquire(&resource, Duration::from_millis(250), false)
            .expect_err("second acquire must time out while held");
        assert!(
            err.contains("timed out") && err.contains(&resource),
            "timeout error must name the resource: {err}"
        );
    }

    /// Dropping the guard releases the lock for the next waiter.
    #[test]
    fn drop_releases_for_next_acquirer() {
        let _env = crate::test_support::env_lock();
        let resource = format!("test-release-{}", std::process::id());
        let guard = acquire(&resource, Duration::from_secs(5), false).unwrap();
        drop(guard);
        let reacquired = acquire(&resource, Duration::from_millis(500), false);
        assert!(reacquired.is_ok(), "lock not released on guard drop");
    }

    // ── Shared/exclusive semantics (order 235, R7) ──────────────────────────

    /// Two shared holders coexist without waiting.
    #[test]
    fn shared_holders_coexist() {
        let _env = crate::test_support::env_lock();
        let resource = format!("test-sh-coexist-{}", std::process::id());
        let _a = acquire_shared(&resource, Duration::from_secs(5), false).unwrap();
        let started = Instant::now();
        let _b = acquire_shared(&resource, Duration::from_millis(500), false)
            .expect("second shared holder must not wait");
        assert!(started.elapsed() < Duration::from_millis(400));
    }

    // ── Held-probe semantics (order 443 slice 3) ────────────────────────────

    /// `is_held` tracks the lock lifecycle: free before acquire, held while
    /// a guard lives (even when the prober is the SAME process — flock is
    /// per open-file-description), free again after the guard drops.
    #[test]
    fn is_held_reflects_lock_lifecycle() {
        let _env = crate::test_support::env_lock();
        let resource = format!("test-held-{}", std::process::id());
        assert!(!is_held(&resource), "never-acquired resource must be free");
        let guard = acquire(&resource, Duration::from_secs(5), false).unwrap();
        assert!(
            is_held(&resource),
            "held resource must probe as held from the same process"
        );
        drop(guard);
        // A sibling test's Command::spawn can fork while our fd is open; the
        // child holds the open-file-description until its exec closes the
        // CLOEXEC fd, so the probe may read "held" for a few ms after drop.
        let mut released = false;
        for _ in 0..200 {
            if !is_held(&resource) {
                released = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        assert!(released, "dropped guard must release the probe");
    }

    /// The prefix scanner returns only currently-HELD resources matching the
    /// prefix: released locks and other prefixes are invisible.
    #[test]
    fn held_resources_with_prefix_lists_only_live_matching_locks() {
        let _env = crate::test_support::env_lock();
        let pid = std::process::id();
        let prefix = format!("test-launch-{pid}-");
        let held_name = format!("{prefix}alpha");
        let released_name = format!("{prefix}beta");
        let other_name = format!("test-other-{pid}-gamma");

        let _held = acquire(&held_name, Duration::from_secs(5), false).unwrap();
        drop(acquire(&released_name, Duration::from_secs(5), false).unwrap());
        let _other = acquire(&other_name, Duration::from_secs(5), false).unwrap();

        let listed = held_resources_with_prefix(&prefix);
        assert_eq!(
            listed,
            vec![held_name.clone()],
            "scanner must list exactly the live lock with the prefix"
        );
        drop(_held);
        // A concurrent test may fork while the guard fd is open. O_CLOEXEC
        // closes that inherited fd at exec, but there is a brief fork-to-exec
        // window in which the conservative scanner correctly still sees the
        // lock as held. Bound the wait so a genuinely leaked fd still fails.
        let deadline = Instant::now() + Duration::from_millis(500);
        loop {
            let remaining = held_resources_with_prefix(&prefix);
            if remaining.is_empty() {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "released locks must vanish from the scan; still held: {remaining:?}"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// An exclusive holder excludes shared acquirers (recreate blocks new
    /// lease holders) and a shared holder excludes exclusive (recreate waits
    /// for in-flight lease holders).
    #[test]
    fn exclusive_and_shared_mutually_exclude() {
        let _env = crate::test_support::env_lock();
        let resource = format!("test-rw-excl-{}", std::process::id());
        {
            let _ex = acquire(&resource, Duration::from_secs(5), false).unwrap();
            let err = acquire_shared(&resource, Duration::from_millis(250), false)
                .expect_err("shared must wait behind exclusive");
            assert!(err.contains("timed out"), "{err}");
        }
        {
            let _sh = acquire_shared(&resource, Duration::from_secs(5), false).unwrap();
            let err = acquire(&resource, Duration::from_millis(250), false)
                .expect_err("exclusive must wait behind shared");
            assert!(err.contains("timed out"), "{err}");
        }
        // Both released — either mode acquires immediately again.
        assert!(acquire(&resource, Duration::from_millis(500), false).is_ok());
    }
}

// 1635-hbvw: off unix, try_lock is the documented no-op above, and two tests
// that exercise real locking are ignored there because of it. This pins the
// no-op, so the day resource_lock gains a real Windows implementation the
// ignores are flagged instead of quietly hiding a regression.
#[cfg(all(test, not(unix)))]
mod tests {
    use super::*;

    #[test]
    fn try_lock_is_a_no_op_off_unix() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("resource-no-op-probe.lock");
        let open = || {
            File::options()
                .create(true)
                .truncate(false)
                .write(true)
                .open(&path)
                .unwrap()
        };
        let (first, second) = (open(), open());
        let held = try_lock(&first, LockMode::Exclusive);
        let contended = try_lock(&second, LockMode::Exclusive);
        assert!(
            matches!((&held, &contended), (Ok(true), Ok(true))),
            "resource_lock gained a real Windows implementation: un-ignore \
             tests::shared_stack_launch_marker_lifecycle_and_own_exclusion (main.rs) and \
             vault_bootstrap::tests::github_token_auto_rotation_concurrent_checks_exchange_once \
             (1635-hbvw). Got {held:?} then {contended:?}"
        );
    }
}
