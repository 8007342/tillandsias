// @trace spec:fleet-vpn, order:3009-tau8
//! Mesh node state as JSON lines on `msg-events.sock`.
//!
//! The fleet-vpn spec: `--mesh-login` SHALL send `up`, `down` and
//! `address-changed` events on the host message socket, and the current state
//! once to each reader when it connects, opening no listener of its own. The
//! host message service (`msg-serve`) is the long-lived process, so it serves
//! them, on a socket of their own beside the wake socket:
//!
//! * `msg.sock` (the mover's `WakeHub`) is untouched: one 0x01 byte per
//!   delivery, read by `msg recv --wait`. This module has its own hub type and
//!   never writes there (doris's review of the design, 2026-12-21).
//! * `msg-events.sock` carries one JSON object per line, every line with
//!   `"v":1` and an RFC 3339 UTC `ts` from the system clock:
//!   - `{"v":1,"mesh":"state","up":true,"ip":"100.96.0.7","ts":…}` once, to a
//!     reader as it connects ("this is now"), also when no node exists
//!     (`"up":false,"why":"no-container"`);
//!   - `{"v":1,"mesh":"up","ip":…}`, `{"v":1,"mesh":"down","why":…}` and
//!     `{"v":1,"mesh":"address-changed","ip":…,"was":…}` when it changes.
//!
//! EVENTS, NOT POLLING (coordinator ruling 2026-12-21; no new polling timer
//! without the operator). Two sources, each a long-lived process:
//! `podman events --filter container=tillandsias-warp` (start / died) and
//! `podman exec tillandsias-warp ip -o monitor address`. On any line from
//! either, the state is read once (`podman exec … ip -o -4 addr show`). A
//! source that ends is subscribed again: `podman events` at once (after a
//! short pause so a broken podman cannot spin), the address monitor when the
//! next `start` arrives. There is no timer.
//!
//! A reader whose buffer is full, or who has gone, is dropped: a half-written
//! line would corrupt the stream, and a reader that reconnects gets the state.

// The hub, its socket and its sources are Unix-only, as the wake socket is;
// the line format stays testable everywhere.
#![cfg_attr(not(unix), allow(dead_code))]

use serde_json::{Value, json};
#[cfg(unix)]
use std::io::Write;
#[cfg(unix)]
use std::path::Path;
use std::sync::{Arc, Mutex};

/// The Mesh node's container (`mesh_login` starts it).
pub(crate) const MESH_CONTAINER: &str = "tillandsias-warp";

/// 3091-u2in: how long one source stream runs before it ends and is
/// subscribed again. A tray that dies cannot stop its podman child: rootless
/// podman drops the parent-death signal it was spawned with. Measured on yoga
/// 2026-12-25 with `setpriv --pdeathsig KILL podman events`: the process
/// outlived its parent, reparented to `systemd --user`, while `sleep` under the
/// same probe died. And a filtered stream for a container that rarely changes
/// never writes, so it never meets the closed pipe either: macuahuitl had 70
/// of them, up to 14 days old. So each stream bounds its own life:
/// `podman events --until` (measured: it ends after max(window, ~10 s)) and
/// `timeout` inside the container for `ip monitor`.
pub(crate) const STREAM_WINDOW: &str = "10m";

/// The container's start/stop events, bounded by [`STREAM_WINDOW`].
fn events_argv(filter: &str) -> [&str; 7] {
    [
        "events",
        "--filter",
        filter,
        "--format",
        "{{.Status}}",
        "--until",
        STREAM_WINDOW,
    ]
}

/// The node's address changes, bounded by [`STREAM_WINDOW`] inside the
/// container (Debian's coreutils `timeout`; images/warp/Containerfile).
const ADDR_MONITOR_ARGV: [&str; 8] = [
    "exec",
    MESH_CONTAINER,
    "timeout",
    STREAM_WINDOW,
    "ip",
    "-o",
    "monitor",
    "address",
];
/// The Mesh address range, 100.96.0.0/12.
pub(crate) const MESH_V4: (u32, u32) = (0x6460_0000, 0xfff0_0000);
/// The line format's version.
const LINE_VERSION: u64 = 1;
/// The most readers served at once (doris's review of #2720).
const MAX_READERS: usize = 32;

/// The first Mesh IPv4 address in `ip -o -4 addr show` output.
pub(crate) fn parse_mesh_ip(ip_addr_output: &str) -> Option<String> {
    ip_addr_output.split_whitespace().find_map(|w| {
        let addr = w.split('/').next()?;
        let v: std::net::Ipv4Addr = addr.parse().ok()?;
        (u32::from(v) & MESH_V4.1 == MESH_V4.0).then(|| addr.to_string())
    })
}

/// What the node is now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum MeshState {
    Up { ip: String },
    Down { why: &'static str },
}

/// Read the state once: no container, a container with no Mesh address, or
/// an address. `exists` and `addr` are the two podman questions.
pub(crate) fn observe(exists: bool, addr: Option<&str>) -> MeshState {
    if !exists {
        return MeshState::Down {
            why: "no-container",
        };
    }
    match addr.and_then(parse_mesh_ip) {
        Some(ip) => MeshState::Up { ip },
        None => MeshState::Down { why: "no-address" },
    }
}

fn stamp(mut v: Value, ts: &str) -> String {
    v["v"] = json!(LINE_VERSION);
    v["ts"] = json!(ts);
    format!("{v}\n")
}

/// The line a connecting reader gets first.
pub(crate) fn state_line(s: &MeshState, ts: &str) -> String {
    stamp(
        match s {
            MeshState::Up { ip } => json!({"mesh": "state", "up": true, "ip": ip}),
            MeshState::Down { why } => json!({"mesh": "state", "up": false, "why": why}),
        },
        ts,
    )
}

/// The event line for a change, `None` when nothing a reader cares about moved.
pub(crate) fn transition_line(prev: &MeshState, next: &MeshState, ts: &str) -> Option<String> {
    let v = match (prev, next) {
        (MeshState::Up { ip: a }, MeshState::Up { ip: b }) if a == b => return None,
        (MeshState::Up { ip: was }, MeshState::Up { ip }) => {
            json!({"mesh": "address-changed", "ip": ip, "was": was})
        }
        (MeshState::Down { .. }, MeshState::Up { ip }) => json!({"mesh": "up", "ip": ip}),
        (MeshState::Up { .. }, MeshState::Down { why }) => json!({"mesh": "down", "why": why}),
        (MeshState::Down { why: a }, MeshState::Down { why: b }) if a == b => return None,
        // Down for a new reason (the container went, or came back without an
        // address) is still down; a reader learns it as a down line.
        (MeshState::Down { .. }, MeshState::Down { why }) => json!({"mesh": "down", "why": why}),
    };
    Some(stamp(v, ts))
}

fn now_rfc3339() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

struct Inner {
    state: MeshState,
    #[cfg(unix)]
    readers: Vec<std::os::unix::net::UnixStream>,
}

/// The line channel. Separate from the mover's byte channel by type.
#[derive(Clone)]
pub(crate) struct EventHub {
    inner: Arc<Mutex<Inner>>,
}

impl EventHub {
    /// A hub with no socket, starting from `state` (tests and non-unix).
    pub(crate) fn detached(state: MeshState) -> Self {
        Self {
            inner: Arc::new(Mutex::new(Inner {
                state,
                #[cfg(unix)]
                readers: Vec::new(),
            })),
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// The state readers were last told.
    pub(crate) fn state(&self) -> MeshState {
        self.lock().state.clone()
    }

    /// Take `next` as the state and send its event line (if it is one) to
    /// every reader. Returns the line sent.
    pub(crate) fn publish(&self, next: MeshState) -> Option<String> {
        let mut g = self.lock();
        let line = transition_line(&g.state, &next, &now_rfc3339());
        g.state = next;
        #[cfg(unix)]
        if let Some(l) = &line {
            g.readers.retain_mut(|r| write_line(r, l));
        }
        line
    }

    /// Bind `path` and serve it on a thread: each reader that connects gets
    /// the state line, then every event. The socket file is removed when the
    /// returned guard drops.
    #[cfg(unix)]
    pub(crate) fn serve(&self, path: &Path) -> std::io::Result<SocketGuard> {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        use std::os::unix::net::{UnixListener, UnixStream};
        if let Some(parent) = path.parent() {
            // doris: a directory this creates is 0700, so the moment between
            // bind and the 0600 chmod below exposes nothing.
            if !parent.exists() {
                std::fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(parent)?;
            }
        }
        if path.exists() {
            if UnixStream::connect(path).is_ok() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::AddrInUse,
                    format!("{} is served by a live msg-serve", path.display()),
                ));
            }
            std::fs::remove_file(path)?;
        }
        let listener = UnixListener::bind(path)?;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
        let hub = self.clone();
        std::thread::Builder::new()
            .name("mesh-events-accept".into())
            .spawn(move || {
                for conn in listener.incoming() {
                    let Ok(mut s) = conn else { continue };
                    if s.set_nonblocking(true).is_err() {
                        continue;
                    }
                    let mut g = hub.lock();
                    let line = state_line(&g.state, &now_rfc3339());
                    if write_line(&mut s, &line) {
                        // doris: a client that connects in a loop and never
                        // reads must not grow the list; the oldest goes.
                        if g.readers.len() >= MAX_READERS {
                            g.readers.remove(0);
                        }
                        g.readers.push(s);
                    }
                }
            })?;
        Ok(SocketGuard(path.to_path_buf()))
    }
}

/// Removes the events socket file when msg-serve stops.
pub(crate) struct SocketGuard(std::path::PathBuf);

impl Drop for SocketGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// Write one whole line; false drops the reader (gone, or its buffer is full,
/// where a partial write would leave half a line in the stream).
#[cfg(unix)]
fn write_line(s: &mut std::os::unix::net::UnixStream, line: &str) -> bool {
    matches!(s.write(line.as_bytes()), Ok(n) if n == line.len())
}

// ── the sources (real podman; msg-serve starts them) ─────────────────────────

/// Read the node's state once through podman.
#[cfg(unix)]
fn read_state() -> MeshState {
    let budget = std::time::Duration::from_secs(15);
    let exists = crate::podman_command()
        .args(["container", "exists", MESH_CONTAINER])
        .output_bounded(budget)
        .is_ok_and(|o| o.status.success());
    let addr = exists
        .then(|| {
            crate::podman_command()
                .args(["exec", MESH_CONTAINER, "ip", "-o", "-4", "addr", "show"])
                .output_bounded(budget)
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        })
        .flatten();
    observe(exists, addr.as_deref())
}

/// One long-lived podman process whose stdout is read line by line until it
/// ends (the caller-owned stream of check-podman-sync-budgets, 3009-tau8).
#[cfg(unix)]
fn stream_lines(args: &[&str], mut each: impl FnMut(&str)) -> StreamEnd {
    use std::io::BufRead;
    let started = std::time::Instant::now();
    let mut child = match crate::podman_command()
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn_caller_owned_lifetime()
    {
        Ok(c) => c,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return StreamEnd::NoPodman,
        Err(_) => return StreamEnd::Ran(std::time::Duration::ZERO),
    };
    if let Some(out) = child.stdout.take() {
        for line in std::io::BufReader::new(out).lines() {
            let Ok(line) = line else { break };
            each(&line);
        }
    }
    let _ = child.kill();
    let _ = child.wait();
    StreamEnd::Ran(started.elapsed())
}

/// How a source stream ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum StreamEnd {
    /// podman is not installed: the source stops for good.
    NoPodman,
    /// It ran this long, then ended.
    Ran(std::time::Duration),
}

/// doris's review of #2720: the pause before subscribing again. A stream that
/// ends at once (podman broken, no podman machine) doubles the pause, up to
/// five minutes, so a dead podman is not asked every five seconds; a stream
/// that lived past a minute was healthy, and the pause starts over.
pub(crate) fn next_pause(
    prev: std::time::Duration,
    ran: std::time::Duration,
) -> std::time::Duration {
    const FIRST: std::time::Duration = std::time::Duration::from_secs(5);
    const CAP: std::time::Duration = std::time::Duration::from_secs(300);
    if ran >= std::time::Duration::from_secs(60) {
        FIRST
    } else {
        (prev * 2).clamp(FIRST, CAP)
    }
}

/// There is no node whose address could be watched.
fn no_node(s: &MeshState) -> bool {
    matches!(s, MeshState::Down { why } if *why != "no-address")
}

/// Start both sources for `hub`. They live as long as msg-serve.
#[cfg(unix)]
pub(crate) fn spawn_sources(hub: &EventHub) {
    let (restart_tx, restart_rx) = std::sync::mpsc::channel::<()>();
    let h = hub.clone();
    let _ = std::thread::Builder::new()
        .name("mesh-events-podman".into())
        .spawn(move || {
            let filter = format!("container={MESH_CONTAINER}");
            let mut pause = std::time::Duration::ZERO;
            loop {
                let end = stream_lines(&events_argv(&filter), |status| {
                    if matches!(status.trim(), "start" | "died" | "remove" | "stop") {
                        h.publish(read_state());
                        if status.trim() == "start" {
                            let _ = restart_tx.send(());
                        }
                    }
                });
                // The event stream ended (podman restarted, or was killed):
                // subscribe again after a pause that doubles while podman
                // keeps failing at once (doris's review), and stop for good
                // when there is no podman at all. Dropping restart_tx then
                // ends the address source too.
                match end {
                    StreamEnd::NoPodman => {
                        h.publish(MeshState::Down { why: "no-podman" });
                        return;
                    }
                    StreamEnd::Ran(ran) => {
                        pause = next_pause(pause, ran);
                        std::thread::sleep(pause);
                        h.publish(read_state());
                    }
                }
            }
        });
    let h = hub.clone();
    let _ = std::thread::Builder::new()
        .name("mesh-events-addr".into())
        .spawn(move || {
            let mut pause = std::time::Duration::ZERO;
            loop {
                // No node to watch (no container, or no podman): wait for the
                // next start event. The events source ending drops the sender.
                if no_node(&h.state()) && restart_rx.recv().is_err() {
                    return;
                }
                let end = stream_lines(&ADDR_MONITOR_ARGV, |_| {
                    h.publish(read_state());
                });
                if end == StreamEnd::NoPodman {
                    return;
                }
                // The monitor ended. Usually its container went: the state
                // then reads no-container and the loop waits for the next
                // start. If the container is still there, subscribe again
                // after the same doubling pause as the events stream.
                h.publish(read_state());
                if let StreamEnd::Ran(ran) = end
                    && !no_node(&h.state())
                {
                    pause = next_pause(pause, ran);
                    std::thread::sleep(pause);
                }
            }
        });
    hub.publish(read_state());
}

#[cfg(test)]
mod tests {
    use super::*;

    const TS: &str = "2026-12-21T17:00:00.000Z";

    /// 3091-u2in: each source stream ends on its own, because a dead tray
    /// cannot end it (rootless podman drops the parent-death signal).
    #[test]
    fn each_source_stream_bounds_its_own_life() {
        let ev = events_argv("container=tillandsias-warp");
        let at = ev.iter().position(|a| *a == "--until");
        assert_eq!(at.map(|i| ev[i + 1]), Some(STREAM_WINDOW), "{ev:?}");
        assert_eq!(
            &ADDR_MONITOR_ARGV[..4],
            &["exec", MESH_CONTAINER, "timeout", STREAM_WINDOW],
            "the monitor runs under timeout inside the container"
        );
    }

    fn parse(line: &str) -> Value {
        assert!(line.ends_with('\n'), "one line: {line:?}");
        serde_json::from_str(line.trim_end()).unwrap()
    }

    /// doris (1): every line is versioned, and a connecting reader's line is
    /// its own kind, `state`, also when no node exists (not silence).
    #[test]
    fn a_connecting_reader_gets_a_versioned_state_line() {
        let up = parse(&state_line(
            &MeshState::Up {
                ip: "100.96.0.7".into(),
            },
            TS,
        ));
        assert_eq!(
            up,
            json!({"v": 1, "mesh": "state", "up": true, "ip": "100.96.0.7", "ts": TS})
        );
        let none = parse(&state_line(&observe(false, None), TS));
        assert_eq!(
            none,
            json!({"v": 1, "mesh": "state", "up": false, "why": "no-container", "ts": TS})
        );
    }

    #[test]
    fn up_down_and_address_changed_are_the_only_events() {
        let up = |ip: &str| MeshState::Up { ip: ip.into() };
        let down = MeshState::Down { why: "no-address" };
        let line = |a: &MeshState, b: &MeshState| transition_line(a, b, TS).map(|l| parse(&l));
        assert_eq!(line(&down, &up("100.96.0.7")).unwrap()["mesh"], "up");
        assert_eq!(line(&up("100.96.0.7"), &down).unwrap()["mesh"], "down");
        let moved = line(&up("100.96.0.7"), &up("100.96.0.9")).unwrap();
        assert_eq!(moved["mesh"], "address-changed");
        assert_eq!(
            (moved["ip"].as_str(), moved["was"].as_str()),
            (Some("100.96.0.9"), Some("100.96.0.7"))
        );
        assert!(line(&up("100.96.0.7"), &up("100.96.0.7")).is_none());
        assert!(line(&down, &down).is_none());
        for l in [line(&down, &up("100.96.0.7")).unwrap(), moved] {
            assert_eq!(l["v"], 1);
        }
    }

    #[test]
    fn the_state_is_read_from_the_container_and_its_address() {
        assert_eq!(
            observe(false, Some("inet 100.96.0.7/32")),
            MeshState::Down {
                why: "no-container"
            }
        );
        assert_eq!(
            observe(true, Some("inet 10.0.0.5/24")),
            MeshState::Down { why: "no-address" }
        );
        assert_eq!(
            observe(
                true,
                Some("3: CloudflareWARP inet 100.96.0.7/32 scope global")
            ),
            MeshState::Up {
                ip: "100.96.0.7".into()
            }
        );
    }

    /// doris (2): ts is RFC 3339 UTC from the system clock.
    #[test]
    fn ts_is_rfc3339_utc_from_the_clock() {
        let hub = EventHub::detached(MeshState::Down {
            why: "no-container",
        });
        let line = parse(
            &hub.publish(MeshState::Up {
                ip: "100.96.0.7".into(),
            })
            .unwrap(),
        );
        let ts = line["ts"].as_str().unwrap();
        let t = chrono::DateTime::parse_from_rfc3339(ts).unwrap();
        assert_eq!(t.offset().local_minus_utc(), 0, "{ts}");
        assert!(ts.ends_with('Z'), "{ts}");
        let age = chrono::Utc::now().signed_duration_since(t);
        assert!(age.num_seconds().abs() < 60, "{ts} is not now");
    }

    #[cfg(unix)]
    #[test]
    fn a_reader_gets_the_state_then_each_event() {
        use std::io::BufRead;
        let dir = tempfile::tempdir().unwrap();
        let sock = dir.path().join("msg-events.sock");
        let hub = EventHub::detached(MeshState::Down {
            why: "no-container",
        });
        let _guard = hub.serve(&sock).unwrap();
        let s = std::os::unix::net::UnixStream::connect(&sock).unwrap();
        s.set_read_timeout(Some(std::time::Duration::from_secs(5)))
            .unwrap();
        let mut r = std::io::BufReader::new(s);
        let mut first = String::new();
        r.read_line(&mut first).unwrap();
        assert_eq!(parse(&first)["mesh"], "state");
        hub.publish(MeshState::Up {
            ip: "100.96.0.7".into(),
        });
        let mut next = String::new();
        r.read_line(&mut next).unwrap();
        assert_eq!(parse(&next)["mesh"], "up");
    }

    /// doris's review (1): a source that keeps failing at once is asked again
    /// less and less often, up to five minutes; a healthy stream resets it.
    #[test]
    fn a_failing_source_backs_off_and_a_healthy_one_resets() {
        use std::time::Duration as D;
        let quick = D::from_millis(10);
        let mut p = D::ZERO;
        let mut seen = Vec::new();
        for _ in 0..10 {
            p = next_pause(p, quick);
            seen.push(p.as_secs());
        }
        assert_eq!(seen, vec![5, 10, 20, 40, 80, 160, 300, 300, 300, 300]);
        assert_eq!(
            next_pause(D::from_secs(300), D::from_secs(61)),
            D::from_secs(5)
        );
        assert!(no_node(&MeshState::Down { why: "no-podman" }));
        assert!(no_node(&MeshState::Down {
            why: "no-container"
        }));
        assert!(!no_node(&MeshState::Down { why: "no-address" }));
    }

    /// doris's review (2, 3): a directory the hub creates is 0700, and a
    /// client that connects again and again never grows the list past 32.
    #[cfg(unix)]
    #[test]
    fn the_socket_dir_is_private_and_readers_are_capped() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let sock = dir.path().join("run/tillandsias/msg-events.sock");
        let hub = EventHub::detached(MeshState::Down {
            why: "no-container",
        });
        let _guard = hub.serve(&sock).unwrap();
        let mode = std::fs::metadata(sock.parent().unwrap())
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o700);
        let mut held = Vec::new();
        for _ in 0..40 {
            let mut s = std::os::unix::net::UnixStream::connect(&sock).unwrap();
            s.set_read_timeout(Some(std::time::Duration::from_secs(5)))
                .unwrap();
            let mut b = [0u8; 1];
            std::io::Read::read(&mut s, &mut b).unwrap(); // its state line arrived
            held.push(s);
        }
        assert!(hub.lock().readers.len() <= MAX_READERS);
    }
}
