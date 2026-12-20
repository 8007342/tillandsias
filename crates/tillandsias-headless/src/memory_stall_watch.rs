//! ORDER 2067-dwqd — the tray names a container held at its `memory.high`.
//!
//! The detector is `tillandsias_metrics::memory_stall`; this is the resident
//! loop. Every [`INTERVAL`] it lists the running containers, samples every
//! `tillandsias-*` scope (forges and their siblings), and on the start of a
//! stall episode prints one `warn:memory-stall:` line and hands the message to
//! the tray's desktop notifier. A recovery prints one `ok:` line. Nothing is
//! killed: `memory.high` throttles by the operator's choice, and the watch
//! makes that throttling visible instead of silent.
//!
//! NEVER BLOCKS THE TRAY: a podman that cannot list, a host without PSI, a
//! scope it cannot read, each leaves that sample out and the loop continues.
// @trace order:2067-dwqd
// @trace order:2955-2itx — PSI trigger replaces the 15 s poll; poll is the fallback.

use std::path::Path;
use std::time::Duration;
use tillandsias_metrics::memory_stall::{StallVerdict, StallWatch, scan};

/// How often the watch samples. `full avg60` is a one-minute average, so a
/// 15 s cadence names a stall within about a minute of it starting.
pub(crate) const INTERVAL: Duration = Duration::from_secs(15);

const PREFIX: &str = "tillandsias-";

/// One pass: sample, fold, and return what to say. Pure over its inputs so the
/// tests drive it from a fixture tree.
pub(crate) fn pass(watch: &mut StallWatch, ps_json: &str, cgroup_root: &Path) -> Vec<StallVerdict> {
    let samples = scan(ps_json, cgroup_root, PREFIX);
    let present: Vec<String> = samples.iter().map(|s| s.name.clone()).collect();
    let verdicts = samples.iter().filter_map(|s| watch.observe(s)).collect();
    watch.retain(&present);
    verdicts
}

fn list_containers() -> Option<String> {
    let out = tillandsias_podman::podman_cmd_sync()
        .args(["ps", "--format", "json"])
        .output_bounded(Duration::from_secs(15))
        .ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

/// `tillandsias --memory-stall [--for <secs>]`: the same passes as the tray's
/// watch, every 5 s for `secs` (at least two samples, since a stall needs a
/// rise). Prints one `warn:memory-stall:` line per stalled container; exits 1
/// when any is, 0 when none is, 2 when podman cannot list containers.
pub(crate) fn run_cli(secs: u64) -> i32 {
    const STEP: Duration = Duration::from_secs(5);
    let samples = (secs / STEP.as_secs()).max(1) + 1;
    // ORDER 2955-2itx: report whether the tray's watch would register its PSI
    // trigger here (registered and dropped; this CLI keeps its 5 s passes).
    match choose(Path::new(PSI_MEMORY)) {
        Plan::Trigger(_) => println!(
            "ok:memory-stall-watch:psi-trigger: {} on {PSI_MEMORY}",
            psi_trigger_spec()
        ),
        Plan::Poll { note, .. } => println!("{note}"),
    }
    let mut watch = StallWatch::new();
    let mut stalled = 0usize;
    let mut seen = 0usize;
    for i in 0..samples {
        if i > 0 {
            std::thread::sleep(STEP);
        }
        let Some(ps) = list_containers() else {
            println!("could-not-run:memory-stall:podman-ps: podman could not list containers");
            return 2;
        };
        seen = scan(&ps, Path::new("/sys/fs/cgroup"), PREFIX).len();
        for v in pass(&mut watch, &ps, Path::new("/sys/fs/cgroup")) {
            match v {
                StallVerdict::Stalled(msg) => {
                    stalled += 1;
                    println!("warn:memory-stall: {msg}");
                }
                StallVerdict::Recovered(msg) => println!("ok:memory-stall-recovered: {msg}"),
            }
        }
    }
    if stalled > 0 {
        1
    } else {
        println!("ok:memory-stall:none: {seen} tillandsias container(s) sampled over {secs} s");
        0
    }
}

/// ORDER 2955-2itx — the system PSI file the trigger is registered on.
pub(crate) const PSI_MEMORY: &str = "/proc/pressure/memory";

/// PSI trigger window: 10 s, the largest window the kernel accepts, and a
/// multiple of 2 s so an unprivileged process may register it.
/// Kernel `Documentation/accounting/psi.rst`, "Monitoring for pressure
/// thresholds": "The kernel accepts window sizes ranging from 500ms to 10s
/// [...] Unprivileged users can also create monitors, with the only
/// limitation that the window size must be a multiple of 2s, in order to
/// prevent excessive resource usage."
pub(crate) const PSI_WINDOW_US: u64 = 10_000_000;

/// Stall time within [`PSI_WINDOW_US`] that fires the trigger. MAPPING: the
/// poll's threshold is `full avg60 >= STALL_FULL_AVG60` (10 %); the same 10 %
/// share of a 10 s window is 1 s. The trigger is `some` on the system file
/// because a task held at one container's `memory.high` stalls `some` of the
/// host, while system-wide `full` needs every task stalled. The trigger only
/// WAKES the watch: the verdict is still [`pass`] over each scope with the
/// unchanged `STALL_FULL_AVG60` / `RECOVER_FULL_AVG60` and [`StallWatch`]
/// episode debounce, so the payload and wording are identical.
pub(crate) const PSI_STALL_US: u64 =
    (tillandsias_metrics::memory_stall::STALL_FULL_AVG60 / 100.0 * PSI_WINDOW_US as f64) as u64;

/// The string written to [`PSI_MEMORY`]: `some 1000000 10000000`.
pub(crate) fn psi_trigger_spec() -> String {
    format!("some {PSI_STALL_US} {PSI_WINDOW_US}")
}

/// A pollable wake-up source: the PSI trigger fd (`POLLPRI`), or in tests a
/// pipe's read end (`POLLIN`) standing in for it.
pub(crate) struct Trigger {
    fd: std::os::fd::OwnedFd,
    events: libc::c_short,
}

impl Trigger {
    /// Register the PSI trigger on `path` (open O_RDWR|O_NONBLOCK, write the
    /// spec). Err carries the errno token for the fallback line.
    pub(crate) fn open_psi(path: &Path) -> Result<Self, String> {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let errno = |e: std::io::Error| match e.raw_os_error() {
            Some(n) => nix::errno::Errno::from_raw(n)
                .to_string()
                .split(':')
                .next()
                .unwrap_or("EIO")
                .to_string(),
            None => "unknown".to_string(),
        };
        let mut f = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_NONBLOCK)
            .open(path)
            .map_err(errno)?;
        // The kernel's psi_write() overwrites the LAST byte written with NUL
        // (the psi.rst example writes strlen(trig) + 1), so send the
        // terminator, or "10000000" is read as a 1 s window and refused EINVAL.
        let mut spec = psi_trigger_spec().into_bytes();
        spec.push(0);
        f.write_all(&spec).map_err(errno)?;
        Ok(Self {
            fd: f.into(),
            events: libc::POLLPRI,
        })
    }

    #[cfg(test)]
    fn from_fd(fd: std::os::fd::OwnedFd, events: libc::c_short) -> Self {
        Self { fd, events }
    }

    /// Block until the trigger fires (`true`) or `timeout` passes (`false`).
    /// `None` waits forever: no timer runs while no episode is open.
    pub(crate) fn wait(&self, timeout: Option<Duration>) -> std::io::Result<bool> {
        use std::os::fd::AsRawFd;
        let ms = timeout.map_or(-1, |t| t.as_millis().min(i32::MAX as u128) as i32);
        loop {
            let mut p = libc::pollfd {
                fd: self.fd.as_raw_fd(),
                events: self.events,
                revents: 0,
            };
            // SAFETY: one valid pollfd for the duration of the call.
            let n = unsafe { libc::poll(&mut p, 1, ms) };
            if n < 0 {
                let e = std::io::Error::last_os_error();
                if e.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(e);
            }
            if n == 0 {
                return Ok(false);
            }
            if p.revents & (libc::POLLERR | libc::POLLNVAL) != 0 {
                return Err(std::io::Error::other("psi trigger fd error"));
            }
            if p.revents & libc::POLLIN != 0 && self.events == libc::POLLIN {
                // Fixture pipe: drain so the next wait blocks again.
                let mut buf = [0u8; 64];
                // SAFETY: reading into a local buffer from an owned fd.
                unsafe { libc::read(self.fd.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
            }
            return Ok(true);
        }
    }
}

/// How the resident watch is driven.
pub(crate) enum Plan {
    /// PSI trigger registered: wake on stall, no periodic timer.
    Trigger(Trigger),
    /// No PSI trigger: the original every-[`INTERVAL`] poll, unchanged.
    Poll { interval: Duration, note: String },
}

/// Choose the plan: a PSI trigger on `psi_path`, else the 15 s poll with one
/// `note:memory-stall-watch:psi-unavailable:<errno>` token line.
pub(crate) fn choose(psi_path: &Path) -> Plan {
    match Trigger::open_psi(psi_path) {
        Ok(t) => Plan::Trigger(t),
        Err(errno) => Plan::Poll {
            interval: INTERVAL,
            note: format!("note:memory-stall-watch:psi-unavailable:{errno}"),
        },
    }
}

/// One sample-and-report step shared by both plans.
fn report(
    watch: &mut StallWatch,
    list: &mut dyn FnMut() -> Option<String>,
    cgroup_root: &Path,
    on_stall: &dyn Fn(String),
) {
    if let Some(ps) = list() {
        for v in pass(watch, &ps, cgroup_root) {
            match v {
                StallVerdict::Stalled(msg) => {
                    eprintln!("[tillandsias] warn:memory-stall: {msg}");
                    on_stall(msg);
                }
                StallVerdict::Recovered(msg) => {
                    eprintln!("[tillandsias] ok:memory-stall-recovered: {msg}");
                }
            }
        }
    }
}

/// Trigger-driven loop. A baseline pass first (a rise needs two samples),
/// then sample on each trigger. While an episode is open it also samples every
/// [`INTERVAL`] so the recovery is named; with none open it blocks with no
/// timeout. `rounds` bounds the loop for tests (`None` = forever).
pub(crate) fn drive_trigger(
    trigger: &Trigger,
    watch: &mut StallWatch,
    list: &mut dyn FnMut() -> Option<String>,
    cgroup_root: &Path,
    on_stall: &dyn Fn(String),
    rounds: Option<usize>,
) -> std::io::Result<()> {
    report(watch, list, cgroup_root, on_stall);
    let mut n = 0usize;
    while rounds.is_none_or(|r| n < r) {
        n += 1;
        let timeout = watch.any_stalled().then_some(INTERVAL);
        trigger.wait(timeout)?;
        report(watch, list, cgroup_root, on_stall);
    }
    Ok(())
}

/// Start the resident watch. `on_stall` gets the message of each new stall.
#[cfg_attr(not(feature = "tray"), allow(dead_code))]
pub(crate) fn spawn(on_stall: Box<dyn Fn(String) + Send + 'static>) {
    let _ = std::thread::Builder::new()
        .name("memory-stall".into())
        .spawn(move || {
            let root = Path::new("/sys/fs/cgroup");
            let mut watch = StallWatch::new();
            let mut list = list_containers;
            let interval = match choose(Path::new(PSI_MEMORY)) {
                Plan::Trigger(t) => {
                    eprintln!(
                        "[tillandsias] ok:memory-stall-watch:psi-trigger: {} on {PSI_MEMORY}",
                        psi_trigger_spec()
                    );
                    match drive_trigger(&t, &mut watch, &mut list, root, &*on_stall, None) {
                        Ok(()) => return,
                        Err(e) => {
                            eprintln!("[tillandsias] note:memory-stall-watch:psi-failed:{e}");
                            INTERVAL
                        }
                    }
                }
                Plan::Poll { interval, note } => {
                    eprintln!("[tillandsias] {note}");
                    interval
                }
            };
            loop {
                report(&mut watch, &mut list, root, &*on_stall);
                std::thread::sleep(interval);
            }
        });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    const ID: &str = "74eafb675de6cbadcf737486aad6257f84d48dd4177ce56362f1e53b32937062";

    fn write_scope(root: &Path, full60: f64, high: u64) {
        let scope = root
            .join("user.slice/user-1000.slice/user@1000.service/tillandsias.slice")
            .join(format!("libpod-{ID}.scope"));
        fs::create_dir_all(&scope).unwrap();
        fs::write(
            scope.join("memory.pressure"),
            format!("some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60={full60} avg300=0 total=0\n"),
        )
        .unwrap();
        fs::write(
            scope.join("memory.events"),
            format!("low 0\nhigh {high}\nmax 0\n"),
        )
        .unwrap();
    }

    /// Two passes over a forge pinned at high: the second names it, by name.
    #[test]
    fn a_pinned_forge_is_named_by_the_tray_pass() {
        let root = tempfile::tempdir().unwrap();
        let ps = format!(r#"[{{"Id":"{ID}","Names":["tillandsias-demon_attack-forge"]}}]"#);
        let mut w = StallWatch::new();
        write_scope(root.path(), 50.0, 10);
        assert!(pass(&mut w, &ps, root.path()).is_empty());
        write_scope(root.path(), 50.0, 50_000);
        let v = pass(&mut w, &ps, root.path());
        assert!(
            matches!(&v[..], [StallVerdict::Stalled(m)] if m.starts_with("tillandsias-demon_attack-forge is stalled on memory")),
            "{v:?}"
        );
    }

    fn ps() -> String {
        format!(r#"[{{"Id":"{ID}","Names":["tillandsias-demon_attack-forge"]}}]"#)
    }

    /// (a) A fixture trigger firing wakes the watch; the stall is notified
    /// exactly once even when the trigger fires again (episode debounce).
    #[test]
    fn a_fixture_trigger_fires_notify_once() {
        use std::cell::RefCell;
        use std::io::Write;
        let root = tempfile::tempdir().unwrap();
        write_scope(root.path(), 50.0, 10);
        let (r, w) = nix::unistd::pipe().unwrap();
        let trig = Trigger::from_fd(r, libc::POLLIN);
        let mut w = std::fs::File::from(w);
        w.write_all(b"xx").unwrap();
        let calls = RefCell::new(Vec::new());
        let mut n = 0;
        let rootp = root.path().to_path_buf();
        let mut list = || {
            n += 1;
            // After the baseline, the scope is pinned at high.
            if n == 2 {
                write_scope(&rootp, 50.0, 50_000);
            }
            if n > 1 {
                // Keep the fixture firing for the next round.
                let _ = w.write_all(b"x");
            }
            Some(ps())
        };
        let mut watch = StallWatch::new();
        drive_trigger(
            &trig,
            &mut watch,
            &mut list,
            root.path(),
            &|m| calls.borrow_mut().push(m),
            Some(3),
        )
        .unwrap();
        let calls = calls.into_inner();
        assert_eq!(calls.len(), 1, "{calls:?}");
        assert!(calls[0].starts_with("tillandsias-demon_attack-forge is stalled on memory"));
    }

    /// (b) No PSI: the fallback poll is chosen at the old cadence, with one
    /// token line naming the errno.
    #[test]
    fn psi_unavailable_falls_back_to_the_poll() {
        let dir = tempfile::tempdir().unwrap();
        match choose(&dir.path().join("no-such-pressure")) {
            Plan::Poll { interval, note } => {
                assert_eq!(interval, INTERVAL);
                assert_eq!(note, "note:memory-stall-watch:psi-unavailable:ENOENT");
            }
            Plan::Trigger(_) => panic!("a missing PSI file must fall back"),
        }
    }

    /// (c) PSI available (fixture file): the trigger plan is chosen, the spec
    /// is written, and no poll timer runs (no episode => wait has no timeout).
    #[test]
    fn psi_available_starts_no_poll_timer() {
        let dir = tempfile::tempdir().unwrap();
        let f = dir.path().join("memory");
        std::fs::write(&f, "").unwrap();
        assert!(matches!(choose(&f), Plan::Trigger(_)));
        assert_eq!(
            std::fs::read_to_string(&f).unwrap(),
            "some 1000000 10000000\0"
        );
        assert!(!StallWatch::new().any_stalled());
    }
}
