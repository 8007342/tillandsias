//! Asking the NVIDIA driver without ever hanging on it.
//!
//! macuahuitl, 2026-12-29: three Blender renders at once, with 3.4 GB of the
//! card free, met a known fault of the 620.x open kernel modules
//! (NVIDIA/open-gpu-kernel-modules issue 1540). One render spun inside the
//! driver while holding its lock. Every later `nvidia-smi` then waited for that
//! lock in an uninterruptible sleep, the desktop froze, and only a reset helped.
//!
//! So this module keeps three rules:
//!  - every `nvidia-smi` this program runs goes through [`smi`], which has a
//!    time limit;
//!  - an `nvidia-smi` that even SIGKILL cannot end proves the driver is stuck.
//!    It is remembered and the driver is not asked again until it is gone, so
//!    a stuck driver costs one stuck process, not one per question;
//!  - the kernel log names the fault, often before the freeze ([`fault`],
//!    [`spawn_watch`]). No new GPU job starts after it until a reboot.
//!
//! @trace spec:gpu-driver-guard

use std::io::Read;
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// A healthy `nvidia-smi` answers in well under a second; one that has to load
/// the driver first takes a few.
const LIMIT: Duration = Duration::from_secs(10);
/// How long a killed process may take to leave. One waiting inside the driver
/// never does.
const REAP: Duration = Duration::from_secs(2);

/// The kernel line that means the driver's own memory tables are damaged.
pub(crate) const FAULT_LINE: &str = "Failed to insert new mapping node for range";

const REBOOT: &str = "Save your work and restart the computer soon: the screen may freeze.";

/// What one bounded question came to.
#[derive(Debug, PartialEq)]
enum Asked {
    Answer(String),
    /// Not installed, failed, or too slow but killable: no figure this time.
    NoAnswer,
    /// It cannot be killed, now or since an earlier question.
    Stuck,
}

/// The one process that could not be killed, if any.
#[derive(Default)]
struct Gate(Mutex<Option<Child>>);

impl Gate {
    /// Run `cmd` for at most `limit`. Questions take turns, so however many
    /// callers ask while the driver hangs, only one process is lost to it.
    fn ask(&self, mut cmd: Command, limit: Duration, reap: Duration) -> Asked {
        let mut stuck = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(c) = stuck.as_mut() {
            if !matches!(c.try_wait(), Ok(Some(_))) {
                return Asked::Stuck;
            }
            *stuck = None;
        }
        cmd.stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        let Ok(mut child) = cmd.spawn() else {
            return Asked::NoAnswer;
        };
        // Read on a thread: a full pipe must not look like a hang, and a hang
        // must not hold this caller.
        let (tx, rx) = std::sync::mpsc::channel();
        if let Some(mut out) = child.stdout.take() {
            std::thread::spawn(move || {
                let mut s = Vec::new();
                let _ = out.read_to_end(&mut s);
                let _ = tx.send(s);
            });
        }
        if let Some(status) = wait_until(&mut child, limit) {
            let body = rx.recv_timeout(reap).unwrap_or_default();
            return if status.success() {
                Asked::Answer(String::from_utf8_lossy(&body).into_owned())
            } else {
                Asked::NoAnswer
            };
        }
        let _ = child.kill();
        if wait_until(&mut child, reap).is_some() {
            return Asked::NoAnswer;
        }
        *stuck = Some(child);
        Asked::Stuck
    }

    fn is_stuck(&self) -> bool {
        // A question in progress is not a verdict; do not wait for it.
        self.0.try_lock().is_ok_and(|mut s| {
            s.as_mut()
                .is_some_and(|c| !matches!(c.try_wait(), Ok(Some(_))))
        })
    }
}

fn wait_until(child: &mut Child, limit: Duration) -> Option<std::process::ExitStatus> {
    let deadline = Instant::now() + limit;
    loop {
        if let Ok(Some(s)) = child.try_wait() {
            return Some(s);
        }
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

static SMI: Gate = Gate(Mutex::new(None));
/// A fault this program saw itself; kept until it ends.
static SEEN: Mutex<Option<String>> = Mutex::new(None);

/// `nvidia-smi <args>`: its output, or `None` when there is none to have
/// (no card, an error, or a driver that does not answer).
pub(crate) fn smi(args: &[&str]) -> Option<String> {
    let mut cmd = Command::new("nvidia-smi");
    cmd.args(args);
    match SMI.ask(cmd, LIMIT, REAP) {
        Asked::Answer(s) => Some(s),
        Asked::NoAnswer => None,
        Asked::Stuck => {
            tracing::warn!("nvidia-smi does not answer and cannot be stopped; not asked again");
            None
        }
    }
}

/// Remember a fault, here and for the other tillandsias processes: each forge
/// opened in a terminal has its own, and all of them use the one card.
#[cfg_attr(not(feature = "host-services"), allow(dead_code))]
pub(crate) fn remember(why: &str) {
    let mut s = SEEN.lock().unwrap_or_else(|e| e.into_inner());
    if s.is_none() {
        *s = Some(why.to_string());
        if let Some(boot) = boot_id()
            && let Err(e) = std::fs::write(note(), format!("{boot}\n{why}"))
        {
            tracing::warn!(error = %e, "a GPU driver fault could not be shared with other forges");
        }
    }
}

fn note() -> std::path::PathBuf {
    crate::resource_lock::note_path("gpu-driver-fault")
}

fn boot_id() -> Option<String> {
    let id = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").ok()?;
    Some(id.trim().to_string())
}

/// The fault in a note from this boot; one from an earlier boot is over.
fn noted(body: &str, boot: &str) -> Option<String> {
    let (at, why) = body.split_once('\n')?;
    (at == boot && !boot.is_empty() && !why.is_empty()).then(|| why.to_string())
}

/// Why no GPU job may start now, or `None`. Reads this boot's kernel log
/// (milliseconds); a host without the NVIDIA driver is never asked. Tests never
/// read the machine they run on.
#[cfg_attr(not(feature = "host-services"), allow(dead_code))]
pub(crate) fn fault() -> Option<String> {
    if cfg!(test) || !driver_loaded() {
        return None;
    }
    if let Some(s) = SEEN.lock().unwrap_or_else(|e| e.into_inner()).clone() {
        return Some(s);
    }
    if let Some(why) = std::fs::read_to_string(note())
        .ok()
        .and_then(|b| noted(&b, &boot_id()?))
    {
        return Some(why);
    }
    if SMI.is_stuck() {
        return Some(format!(
            "gpu_driver_fault: the NVIDIA driver has stopped answering. {REBOOT}"
        ));
    }
    if logged_this_boot() {
        remember(&logged_message());
        return Some(logged_message());
    }
    None
}

fn driver_loaded() -> bool {
    std::path::Path::new("/proc/driver/nvidia/version").exists()
}

fn logged_message() -> String {
    format!(
        "gpu_driver_fault: the NVIDIA driver reported damaged memory tables since this computer started \
         (a known driver bug, NVIDIA/open-gpu-kernel-modules issue 1540). {REBOOT}"
    )
}

/// `journalctl` over this boot's kernel log; exit 0 only when a line matches.
/// A host without it, or a user who may not read it, reports nothing.
fn logged_this_boot() -> bool {
    static LOG: Gate = Gate(Mutex::new(None));
    let mut cmd = Command::new("journalctl");
    cmd.args(["-k", "-b", "-q", "--no-pager", "-o", "cat", "-n", "1"])
        .arg(format!("--grep={FAULT_LINE}"));
    matches!(LOG.ask(cmd, LIMIT, REAP), Asked::Answer(s) if has_fault_line(&s))
}

fn has_fault_line(log: &str) -> bool {
    log.lines()
        .any(|l| l.contains("NVRM") && l.contains(FAULT_LINE))
}

/// The resident watch: one `journalctl --follow` asleep until the kernel logs
/// the fault, whichever program caused it. Then `warn` runs once, with the
/// message for the operator. No timer and no polling.
#[cfg(all(target_os = "linux", feature = "tray"))]
pub(crate) fn spawn_watch(warn: Box<dyn Fn(String) + Send>) {
    if !driver_loaded() {
        return;
    }
    let started = std::thread::Builder::new()
        .name("nvidia-fault-watch".into())
        .spawn(move || {
            use std::os::unix::process::CommandExt;
            let mut cmd = Command::new("journalctl");
            // From the start of this boot: a tray that starts after the fault
            // still says so.
            cmd.args([
                "-k",
                "-b",
                "-q",
                "--no-pager",
                "-o",
                "cat",
                "-n",
                "all",
                "--follow",
            ])
            .arg(format!("--grep={FAULT_LINE}"))
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
            // It ends with this thread, which lives as long as the tray.
            // SAFETY: prctl is async-signal-safe.
            unsafe {
                cmd.pre_exec(|| {
                    if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM) == -1 {
                        return Err(std::io::Error::last_os_error());
                    }
                    Ok(())
                });
            }
            let Ok(mut child) = cmd.spawn() else {
                eprintln!("warn:gpu-driver-watch: journalctl could not start; not watching");
                return;
            };
            let hit = child
                .stdout
                .take()
                .is_some_and(|out| first_fault(std::io::BufReader::new(out)));
            let _ = child.kill();
            let _ = child.wait();
            if hit {
                let msg = logged_message();
                remember(&msg);
                eprintln!("warn:gpu-driver-fault: {msg}");
                warn(msg);
            } else {
                eprintln!("warn:gpu-driver-watch: the kernel log ended; not watching");
            }
        });
    if let Err(e) = started {
        eprintln!("warn:gpu-driver-watch: {e}");
    }
}

/// Block until a fault line arrives; false when the log ends without one.
#[cfg_attr(not(feature = "tray"), allow(dead_code))]
fn first_fault(log: impl std::io::BufRead) -> bool {
    log.lines()
        .map_while(Result::ok)
        .any(|l| has_fault_line(&l))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sh(script: &str) -> Command {
        let mut c = Command::new("sh");
        c.args(["-c", script]);
        c
    }
    const MS: Duration = Duration::from_millis(1);

    #[test]
    fn an_answer_a_failure_and_a_missing_program_are_told_apart() {
        let g = Gate::default();
        let ask = |c| g.ask(c, 5000 * MS, 1000 * MS);
        assert_eq!(ask(sh("echo 24564")), Asked::Answer("24564\n".into()));
        assert_eq!(ask(sh("echo x; exit 9")), Asked::NoAnswer);
        assert_eq!(ask(Command::new("/no/such/program")), Asked::NoAnswer);
        // More than a pipe holds is an answer, not a hang.
        let big = ask(sh("head -c 300000 /dev/zero"));
        assert!(matches!(big, Asked::Answer(s) if s.len() == 300_000));
    }

    /// Slow but killable is not a stuck driver: the next question is asked.
    #[test]
    fn a_slow_program_is_killed_and_asked_again() {
        let g = Gate::default();
        let t = Instant::now();
        assert_eq!(
            g.ask(sh("exec sleep 30"), 100 * MS, 5000 * MS),
            Asked::NoAnswer
        );
        assert!(t.elapsed() < Duration::from_secs(10));
        assert!(!g.is_stuck());
        assert_eq!(
            g.ask(sh("echo ok"), 5000 * MS, 1000 * MS),
            Asked::Answer("ok\n".into())
        );
    }

    /// A process that will not leave stands in for one waiting in the driver:
    /// nothing more is started until it is gone.
    #[test]
    fn a_stuck_driver_costs_one_process() {
        let g = Gate::default();
        *g.0.lock().unwrap() = Some(sh("exec sleep 30").spawn().unwrap());
        let dir = tempfile::tempdir().unwrap();
        let mark = dir.path().join("asked");
        let touch = || sh(&format!("touch {}", mark.display()));
        assert_eq!(g.ask(touch(), 5000 * MS, 1000 * MS), Asked::Stuck);
        assert!(g.is_stuck() && !mark.exists());
        g.0.lock().unwrap().as_mut().unwrap().kill().unwrap();
        let end = Instant::now() + Duration::from_secs(10);
        while g.is_stuck() && Instant::now() < end {
            std::thread::sleep(10 * MS);
        }
        assert!(matches!(
            g.ask(touch(), 5000 * MS, 1000 * MS),
            Asked::Answer(_)
        ));
        assert!(mark.exists());
    }

    #[test]
    fn a_noted_fault_ends_with_the_boot_it_was_seen_in() {
        let body = "boot-a\ngpu_driver_fault: x";
        assert_eq!(noted(body, "boot-a").unwrap(), "gpu_driver_fault: x");
        assert_eq!(noted(body, "boot-b"), None);
        assert_eq!(noted("", ""), None);
        assert_eq!(noted("boot-a\n", "boot-a"), None);
    }

    /// The lines macuahuitl logged on 2026-12-29, and its ordinary ones.
    #[test]
    fn only_the_mapping_fault_is_a_fault() {
        let hit = "NVRM: intermapRegisterDmaMapping: Failed to insert new mapping node for range 0xDEFBFA0000-0xDEFBFAFFFF!";
        let ordinary = "NVRM: loading NVIDIA UNIX Open Kernel Module for x86_64  620.85.02\n\
                        nvidia 0000:02:00.0: vgaarb: deactivate vga console";
        assert!(has_fault_line(hit));
        assert!(!has_fault_line(ordinary) && !has_fault_line(""));
        assert!(!has_fault_line(&hit.replace("NVRM", "someone typed")));
        assert!(first_fault(format!("{ordinary}\n{hit}\n").as_bytes()));
        assert!(!first_fault(ordinary.as_bytes()));
        assert!(logged_message().starts_with("gpu_driver_fault: "));
    }
}
