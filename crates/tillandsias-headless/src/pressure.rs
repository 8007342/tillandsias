//! Order 2094-mzap: memory pressure reaches the queue as a kernel event.
//!
//! @trace order:2094-mzap, order:2094-65yz
//! (spec: openspec/changes/job-admission-and-host-watch, design 3.1 and 3.2)
//!
//! The tray holds pressure-stall trigger descriptors open on
//! `/proc/pressure/memory` and on `tillandsias.slice`'s `memory.pressure`, and
//! sleeps in `poll`. The kernel wakes it at most once per 10 s window and only
//! while a threshold is exceeded; while the level is `calm` the poll has no
//! timeout, so a calm host costs zero wakeups ([`Babysitter::wakeups`]).
//!
//! - [`Ladder`]: `tight` when a `some` trigger fires; `critical` when the
//!   `full` trigger fired in 3 consecutive windows or free swap is under 10%;
//!   `calm` once nothing has fired for `calm_after_seconds`.
//! - [`Babysitter::on_wake`]: a level change is an admission event (nothing is
//!   admitted while not calm; running jobs continue). At `critical` it asks
//!   [`JobQueue::on_critical`] for ONE job the queue started and returns a
//!   [`Action::Stop`] for it. When no queue-started job is running it returns
//!   ONE [`Action::Notify`] per critical episode naming the scope holding the
//!   most memory, and nothing else: it never signals a forge, a harness or a
//!   job it did not start. (The last-resort freeze is 2095-wq8z's.)
//!
//! Forges carry no fixed memory cap (operator ruling 2026-11-17): a job that
//! goes through the queue may use every free resource, and this ladder is what
//! balances them once the kernel measures pressure.

use std::collections::HashMap;

use crate::job_queue::{JobQueue, Pressure, Snapshot, Stopped};

/// The trigger window, seconds (approved cadence, ruling 1).
pub(crate) const WINDOW_SECONDS: u64 = 10;
/// `tight`: 1.5 s of `some` stall in a 10 s window (microseconds).
pub(crate) const SOME_TRIGGER: &str = "some 1500000 10000000";
/// `critical` input: 1 s of `full` stall in a 10 s window.
pub(crate) const FULL_TRIGGER: &str = "full 1000000 10000000";
/// `full` must fire in this many consecutive windows for `critical`.
pub(crate) const FULL_STREAK: u32 = 3;
/// `critical` when free swap is under this percent of total swap.
pub(crate) const SWAP_LOW_PERCENT: u64 = 10;

/// Which trigger the kernel fired.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Signal {
    Some,
    Full,
}

/// The level machine. Pure over (signal, time, swap) so fixtures drive it.
#[derive(Debug, Clone)]
pub(crate) struct Ladder {
    level: Pressure,
    calm_after: u64,
    last_fire: Option<u64>,
    last_full: Option<u64>,
    full_streak: u32,
}

impl Ladder {
    pub(crate) fn new(calm_after_seconds: u64) -> Self {
        Self {
            level: Pressure::Calm,
            calm_after: calm_after_seconds,
            last_fire: None,
            last_full: None,
            full_streak: 0,
        }
    }

    pub(crate) fn level(&self) -> Pressure {
        self.level
    }

    /// A trigger fired at `now`.
    pub(crate) fn fired(&mut self, sig: Signal, now: u64, swap_low: bool) -> Pressure {
        self.last_fire = Some(now);
        if sig == Signal::Full {
            let consecutive = self
                .last_full
                .is_some_and(|t| now.saturating_sub(t) <= 2 * WINDOW_SECONDS);
            self.full_streak = if consecutive { self.full_streak + 1 } else { 1 };
            self.last_full = Some(now);
        }
        self.recompute(now, swap_low)
    }

    /// The poll timed out at `now` with no trigger.
    pub(crate) fn tick(&mut self, now: u64, swap_low: bool) -> Pressure {
        self.recompute(now, swap_low)
    }

    fn recompute(&mut self, now: u64, swap_low: bool) -> Pressure {
        let quiet = self
            .last_fire
            .is_none_or(|t| now.saturating_sub(t) >= self.calm_after);
        let full_live = self
            .last_full
            .is_some_and(|t| now.saturating_sub(t) <= 2 * WINDOW_SECONDS);
        if !full_live {
            self.full_streak = 0;
        }
        self.level = if quiet {
            self.full_streak = 0;
            Pressure::Calm
        } else if swap_low || self.full_streak >= FULL_STREAK {
            Pressure::Critical
        } else {
            Pressure::Tight
        };
        self.level
    }

    /// The poll timeout in milliseconds: `-1` (none) while calm, so the kernel
    /// is the only waker; one window otherwise, to notice the return to calm.
    pub(crate) fn poll_timeout_ms(&self) -> i32 {
        match self.level {
            Pressure::Calm => -1,
            _ => (WINDOW_SECONDS * 1000) as i32,
        }
    }
}

/// `SwapFree` under [`SWAP_LOW_PERCENT`] of `SwapTotal`. No swap is not low.
pub(crate) fn swap_low(swap_total: u64, swap_free: u64) -> bool {
    swap_total > 0 && (swap_free as u128) * 100 < (swap_total as u128) * SWAP_LOW_PERCENT as u128
}

/// What the host looks like when a wakeup is handled.
#[derive(Debug, Clone, Default)]
pub(crate) struct Room {
    pub mem_available: u64,
    pub swap_total: u64,
    pub swap_free: u64,
    /// Lane -> its forge scope's `memory.current`.
    pub lane_memory: HashMap<String, u64>,
    /// The `tillandsias-*` scope holding the most memory, by name.
    pub heaviest_scope: Option<(String, u64)>,
}

/// What the caller must do after a wakeup.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Action {
    /// Stop this queue-started job's process (SIGTERM, 30 s, SIGKILL).
    Stop { id: String },
    /// One desktop notification, through `notify_memory_stall`'s notifier.
    Notify(String),
}

/// The ladder plus the once-per-episode notification state.
#[derive(Debug, Clone)]
pub(crate) struct Babysitter {
    pub ladder: Ladder,
    notified: bool,
    wakeups: u64,
}

impl Babysitter {
    pub(crate) fn new(calm_after_seconds: u64) -> Self {
        Self {
            ladder: Ladder::new(calm_after_seconds),
            notified: false,
            wakeups: 0,
        }
    }

    /// How many times the poll returned. Zero on a calm host.
    pub(crate) fn wakeups(&self) -> u64 {
        self.wakeups
    }

    /// One poll return: `sig` is the trigger that fired, `None` a timeout.
    /// Returns the job ids admitted (to start) and the actions to deliver.
    pub(crate) fn on_wake(
        &mut self,
        q: &mut JobQueue,
        now: u64,
        sig: Option<Signal>,
        room: &Room,
    ) -> (Vec<String>, Vec<Action>) {
        self.wakeups += 1;
        let low = swap_low(room.swap_total, room.swap_free);
        let before = self.ladder.level();
        let level = match sig {
            Some(s) => self.ladder.fired(s, now, low),
            None => self.ladder.tick(now, low),
        };
        let snap = Snapshot {
            mem_available: room.mem_available,
            swap_free: room.swap_free,
            pressure: level,
        };
        let admitted = if level != before {
            q.on_event(now, snap)
        } else {
            Vec::new()
        };
        let mut actions = Vec::new();
        match level {
            Pressure::Calm => self.notified = false,
            Pressure::Tight => {}
            Pressure::Critical => {
                if q.running_ids().is_empty() {
                    if !self.notified {
                        self.notified = true;
                        actions.push(Action::Notify(nothing_left_message(room)));
                    }
                } else if let Some(stopped) = q.on_critical(now, &room.lane_memory) {
                    let id = match stopped {
                        Stopped::Requeued { id, .. }
                        | Stopped::Escalated { id }
                        | Stopped::FailedRunOnce { id } => id,
                    };
                    actions.push(Action::Stop { id });
                }
            }
        }
        (admitted, actions)
    }
}

fn nothing_left_message(room: &Room) -> String {
    match &room.heaviest_scope {
        Some((name, bytes)) => format!(
            "This computer is critically short of memory and the job queue has nothing of its own left to stop. {name} holds the most memory ({:.1} GiB). Nothing was stopped.",
            *bytes as f64 / (1u64 << 30) as f64
        ),
        None => "This computer is critically short of memory and the job queue has nothing of its own left to stop. Nothing was stopped.".to_string(),
    }
}

/// The kernel side: trigger descriptors and the resident listener.
#[cfg(target_os = "linux")]
pub(crate) mod live {
    use super::*;
    use std::fs::{File, OpenOptions};
    use std::io::Write;
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::OpenOptionsExt;
    use std::path::{Path, PathBuf};

    /// Open `path` and register one trigger on it. The descriptor is the
    /// trigger: closing it removes it. Unprivileged on cgroup v2 with a window
    /// that is a multiple of 2 s (measured 2026-11-17).
    pub(crate) fn open_trigger(path: &Path, line: &str) -> std::io::Result<File> {
        let mut f = OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_NONBLOCK)
            .open(path)?;
        f.write_all(line.as_bytes())?;
        Ok(f)
    }

    /// `tillandsias.slice`'s `memory.pressure` for this user.
    pub(crate) fn slice_pressure_path() -> PathBuf {
        let uid = nix::unistd::getuid().as_raw();
        PathBuf::from(format!(
            "/sys/fs/cgroup/user.slice/user-{uid}.slice/user@{uid}.service/tillandsias.slice/memory.pressure"
        ))
    }

    /// Every trigger that could be registered, with its signal. A host
    /// without PSI or without the slice yields fewer, never an error.
    pub(crate) fn open_all() -> Vec<(File, Signal, String)> {
        let mut out = Vec::new();
        for path in [PathBuf::from("/proc/pressure/memory"), slice_pressure_path()] {
            for (line, sig) in [(SOME_TRIGGER, Signal::Some), (FULL_TRIGGER, Signal::Full)] {
                match open_trigger(&path, line) {
                    Ok(f) => out.push((f, sig, format!("{} {line}", path.display()))),
                    Err(e) => eprintln!(
                        "[tillandsias] warn:memory-pressure:trigger-refused: {} {line}: {e}",
                        path.display()
                    ),
                }
            }
        }
        out
    }

    /// Block until a trigger fires or `timeout_ms` passes (`-1`: forever).
    /// Returns the signals that fired; empty on a timeout.
    pub(crate) fn wait(triggers: &[(File, Signal, String)], timeout_ms: i32) -> Vec<Signal> {
        let mut fds: Vec<libc::pollfd> = triggers
            .iter()
            .map(|(f, _, _)| libc::pollfd {
                fd: f.as_raw_fd(),
                events: libc::POLLPRI,
                revents: 0,
            })
            .collect();
        // SAFETY: `fds` is a valid, exclusively borrowed array of pollfd.
        let n = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout_ms) };
        if n <= 0 {
            return Vec::new();
        }
        fds.iter()
            .zip(triggers)
            .filter(|(p, _)| p.revents & libc::POLLPRI != 0)
            .map(|(_, (_, s, _))| *s)
            .collect()
    }

    /// Read the room when a wakeup is handled: meminfo and the
    /// `tillandsias-*` scopes' `memory.current`, keyed by lane.
    fn room() -> Room {
        use crate::job_queue::read_meminfo;
        let mut r = Room {
            mem_available: read_meminfo("MemAvailable").unwrap_or(0),
            swap_total: read_meminfo("SwapTotal").unwrap_or(0),
            swap_free: read_meminfo("SwapFree").unwrap_or(0),
            ..Room::default()
        };
        let Ok(out) = tillandsias_podman::podman_cmd_sync()
            .args(["ps", "--format", "json"])
            .output_bounded(std::time::Duration::from_secs(15))
        else {
            return r;
        };
        let ps = String::from_utf8_lossy(&out.stdout);
        let samples = tillandsias_metrics::memory_stall::scan(
            &ps,
            Path::new("/sys/fs/cgroup"),
            "tillandsias-",
        );
        r.heaviest_scope = samples
            .iter()
            .filter_map(|s| Some((s.name.clone(), s.current_bytes?)))
            .max_by_key(|(_, b)| *b);
        let ids: Vec<(String, String)> = serde_json::from_str::<Vec<serde_json::Value>>(&ps)
            .unwrap_or_default()
            .iter()
            .filter_map(|row| {
                let id = row["Id"].as_str()?.to_string();
                let name = row["Names"][0].as_str()?.to_string();
                Some((id, name))
            })
            .collect();
        for lane in crate::job_queue::live::running_lanes() {
            let (project, instance) = lane.split_once('/').unwrap_or((&lane, "default"));
            let Ok(live) = crate::local_web_preview::resolve_live_source(project, instance) else {
                continue;
            };
            let name = ids
                .iter()
                .find(|(id, n)| *id == live.forge_id || *n == live.forge_id)
                .map(|(_, n)| n.clone());
            if let Some(bytes) = samples
                .iter()
                .find(|s| Some(&s.name) == name.as_ref())
                .and_then(|s| s.current_bytes)
            {
                r.lane_memory.insert(lane, bytes);
            }
        }
        r
    }

    /// Start the resident listener. `notify` is the tray's desktop notifier.
    /// With no trigger accepted it logs once and exits: no polling fallback.
    pub(crate) fn spawn(notify: Box<dyn Fn(String) + Send + 'static>) {
        let _ = std::thread::Builder::new()
            .name("memory-pressure".into())
            .spawn(move || {
                let triggers = open_all();
                if triggers.is_empty() {
                    eprintln!(
                        "[tillandsias] could-not-run:memory-pressure:no-trigger: no pressure-stall trigger was accepted"
                    );
                    return;
                }
                for (_, _, what) in &triggers {
                    eprintln!("[tillandsias] ok:memory-pressure:trigger: {what}");
                }
                let calm_after = crate::job_queue::Policy::shipped().calm_after_seconds;
                let mut b = Babysitter::new(calm_after);
                loop {
                    let fired = wait(&triggers, b.ladder.poll_timeout_ms());
                    let r = room();
                    let sig = if fired.contains(&Signal::Full) {
                        Some(Signal::Full)
                    } else {
                        fired.first().copied()
                    };
                    let before = b.ladder.level();
                    let actions = crate::job_queue::live::on_pressure(|q, now| {
                        let out = b.on_wake(q, now, sig, &r);
                        crate::job_queue::live::set_pressure(b.ladder.level());
                        out
                    });
                    if b.ladder.level() != before {
                        eprintln!(
                            "[tillandsias] memory-pressure:level: {:?} -> {:?} (wakeups {})",
                            before,
                            b.ladder.level(),
                            b.wakeups()
                        );
                    }
                    for a in actions {
                        match a {
                            Action::Stop { id } => crate::job_queue::live::stop(&id),
                            Action::Notify(m) => notify(m),
                        }
                    }
                }
            });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::job_queue::{HostFigures, Policy, State};
    use serde_json::json;

    const GIB: u64 = 1 << 30;
    const HOST16: HostFigures = HostFigures {
        mem_total: 16 * GIB,
        forge_slots: 4,
    };

    fn queue() -> JobQueue {
        JobQueue::new(Policy::shipped(), HOST16)
    }

    fn room() -> Room {
        Room {
            mem_available: 32 * GIB,
            ..Room::default()
        }
    }

    fn submit(q: &mut JobQueue, lane: &str, name: &str) -> String {
        q.submit(
            lane,
            &json!({"name": name, "command": ["cargo", "test", name], "class": "light", "idempotent": true}),
        )
        .unwrap()
    }

    fn calm(q: &mut JobQueue, now: u64) -> Vec<String> {
        q.on_event(
            now,
            Snapshot {
                mem_available: 32 * GIB,
                swap_free: 0,
                pressure: Pressure::Calm,
            },
        )
    }

    /// Drive `full` in three consecutive windows from `t0`.
    fn to_critical(b: &mut Babysitter, q: &mut JobQueue, t0: u64, r: &Room) -> Vec<Action> {
        let mut all = Vec::new();
        for i in 0..FULL_STREAK as u64 {
            all.extend(b.on_wake(q, t0 + i * WINDOW_SECONDS, Some(Signal::Full), r).1);
        }
        assert_eq!(b.ladder.level(), Pressure::Critical);
        all
    }

    /// Arm 1: at `tight` two waiting jobs are admitted only after calm; the
    /// two running ones continue.
    #[test]
    fn tight_admits_nothing_until_calm_and_running_jobs_continue() {
        let mut q = queue();
        let r1 = submit(&mut q, "a", "r1");
        let r2 = submit(&mut q, "b", "r2");
        assert_eq!(calm(&mut q, 0).len(), 2);
        let w1 = submit(&mut q, "a", "w1");
        let w2 = submit(&mut q, "b", "w2");
        let mut b = Babysitter::new(q.policy.calm_after_seconds);
        let (adm, act) = b.on_wake(&mut q, 100, Some(Signal::Some), &room());
        assert_eq!(b.ladder.level(), Pressure::Tight);
        assert!(adm.is_empty() && act.is_empty(), "{adm:?} {act:?}");
        // A submission while tight is an admission event too: still nothing.
        assert!(
            q.on_event(
                120,
                Snapshot {
                    mem_available: 32 * GIB,
                    swap_free: 0,
                    pressure: b.ladder.level()
                }
            )
            .is_empty()
        );
        let (adm, _) = b.on_wake(&mut q, 150, None, &room());
        assert!(adm.is_empty(), "50 s after the trigger is not yet calm");
        for id in [&r1, &r2] {
            assert_eq!(q.job(id).unwrap().state, State::Running);
        }
        let (mut adm, act) = b.on_wake(&mut q, 161, None, &room());
        assert_eq!(b.ladder.level(), Pressure::Calm);
        adm.sort();
        let mut want = vec![w1, w2];
        want.sort();
        assert_eq!(adm, want);
        assert!(act.is_empty());
    }

    /// Arm 2: at `critical` with two queue-started jobs, exactly one stops,
    /// returns to the head of its lane with one `requeued`/memory message,
    /// and no second stop within the next 2 minutes.
    #[test]
    fn critical_stops_exactly_one_and_not_another_within_two_minutes() {
        let mut q = queue();
        let a = submit(&mut q, "a", "ja");
        let bj = submit(&mut q, "b", "jb");
        calm(&mut q, 0);
        let behind = submit(&mut q, "b", "behind");
        let mut r = room();
        r.lane_memory = [("a".to_string(), GIB), ("b".to_string(), 6 * GIB)].into();
        let mut b = Babysitter::new(q.policy.calm_after_seconds);
        let before = q.messages("b").len();
        let mut stops = to_critical(&mut b, &mut q, 1000, &r);
        let t = 1000 + 2 * WINDOW_SECONDS;
        let mut s = t + WINDOW_SECONDS;
        while s < t + 120 {
            stops.extend(b.on_wake(&mut q, s, Some(Signal::Full), &r).1);
            s += WINDOW_SECONDS;
        }
        assert_eq!(stops, vec![Action::Stop { id: bj.clone() }]);
        assert_eq!(q.job(&a).unwrap().state, State::Running);
        assert_eq!(q.job(&bj).unwrap().state, State::Queued);
        let lane_b = q.list("b");
        assert_eq!(lane_b["tickets"][0]["ticket"], json!(bj), "head of its lane");
        let _ = behind;
        let msgs = &q.messages("b")[before..];
        let requeued: Vec<_> = msgs.iter().filter(|m| m["event"] == "requeued").collect();
        assert_eq!(requeued.len(), 1, "{msgs:?}");
        assert_eq!(requeued[0]["reason"], "memory");
    }

    /// Arm 3: critical, and the heaviest lane runs a job the queue did not
    /// start: no Stop at all, exactly one notification naming the scope.
    #[test]
    fn a_job_the_queue_did_not_start_gets_no_signal_and_one_notification() {
        let mut q = queue();
        let mut r = room();
        r.heaviest_scope = Some(("tillandsias-demon_attack-forge".into(), 9 * GIB));
        r.lane_memory = [("demon_attack/default".to_string(), 9 * GIB)].into();
        let mut b = Babysitter::new(q.policy.calm_after_seconds);
        let mut acts = to_critical(&mut b, &mut q, 0, &r);
        for i in 3..20 {
            acts.extend(
                b.on_wake(&mut q, i * WINDOW_SECONDS, Some(Signal::Full), &r)
                    .1,
            );
        }
        assert!(
            !acts.iter().any(|a| matches!(a, Action::Stop { .. })),
            "{acts:?}"
        );
        let notes: Vec<_> = acts
            .iter()
            .filter_map(|a| match a {
                Action::Notify(m) => Some(m),
                _ => None,
            })
            .collect();
        assert_eq!(notes.len(), 1, "{acts:?}");
        assert!(notes[0].contains("tillandsias-demon_attack-forge"));
    }

    /// Arm 5: a calm ladder asks poll for no timeout, so with no trigger the
    /// thread never wakes; the counter counts poll returns only.
    #[test]
    fn a_calm_host_has_no_poll_timeout_and_no_wakeups() {
        let b = Babysitter::new(60);
        assert_eq!(b.ladder.poll_timeout_ms(), -1);
        assert_eq!(b.wakeups(), 0);
        let mut l = Ladder::new(60);
        l.fired(Signal::Some, 0, false);
        assert_eq!(l.poll_timeout_ms(), 10_000, "only a raised level polls");
        l.tick(60, false);
        assert_eq!(l.poll_timeout_ms(), -1, "and calm drops the timeout again");
    }

    #[test]
    fn swap_under_ten_percent_is_critical_and_no_swap_is_not() {
        let mut l = Ladder::new(60);
        assert_eq!(l.fired(Signal::Some, 0, swap_low(100, 9)), Pressure::Critical);
        let mut l = Ladder::new(60);
        assert_eq!(l.fired(Signal::Some, 0, swap_low(0, 0)), Pressure::Tight);
    }

    #[test]
    fn full_in_non_consecutive_windows_is_not_critical() {
        let mut l = Ladder::new(60);
        l.fired(Signal::Full, 0, false);
        l.fired(Signal::Full, 25, false);
        assert_eq!(l.fired(Signal::Full, 50, false), Pressure::Tight);
    }
}
