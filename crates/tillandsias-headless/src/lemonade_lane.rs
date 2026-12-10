//! Guest half of the forge -> host Lemonade relay (order 2456-lrly).
//!
//! THE GUEST LISTENS, THE TRAY DIALS. The Windows tray opens outbound
//! connections to vsock `LEMONADE_RELAY_VSOCK_PORT` exactly as it opens the
//! control channel (no host listener, no HKLM, no admin). Each one runs the
//! control wire's handshake (`serve_preview_relay`'s shape), then PARKS here
//! until a forge opens a connection on its own lane. The two are paired: the
//! guest writes the lane preamble `LRLY1 <lane> <hex>\n`, then splices the
//! forge's raw HTTP bytes. The tray reads the preamble, checks it, and parses
//! the request with its one HTTP implementation. Nothing here parses HTTP.
//!
//! ONE FORWARDER PER FORGE, reachable only from that forge. On every forge
//! container `start` event (podman's event stream, not a poll) the guest:
//!   1. mints a fresh lane credential (memory only; a relaunch rotates it);
//!   2. binds a unix socket under /run/tillandsias/lemonade/<forge>/ (tmpfs,
//!      0700), which only this process accepts on;
//!   3. starts `tillandsias-lemonade-fwd-<forge>` with `--network
//!      container:<forge>`: socat on localhost:13305 INSIDE the forge's own
//!      network namespace, relaying to that socket, which is mounted into this
//!      forwarder only.
//!
//! A sibling forge has its own loopback and never sees the socket, so it
//! cannot reach another forge's listener. The credential is held by neither
//! the forge nor the forwarder: this process attaches it at pairing time.
//! Forges address the relay as `http://localhost:13305` (already NO_PROXY).
//!
//! DORMANT until a tray has dialed: [`armed`] turns true on the first tray
//! connection that passes the handshake, which only a tray started with
//! the host opt-in flag makes (the guest never reads that flag). Linux and macOS never dial, so they
//! never mint, bind or start anything.
//!
//! @trace order:2456-lrly, spec:vsock-transport

// The pure rules are exercised by tests on every build; only the listen-vsock
// unix runtime half calls them in production.
#![cfg_attr(not(all(feature = "listen-vsock", unix)), allow(dead_code))]

use std::collections::HashMap;
use std::path::Path;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite};

/// Name prefix of the per-forge forwarder container.
pub(crate) const FORWARDER_PREFIX: &str = "tillandsias-lemonade-fwd-";
/// tmpfs root of the per-lane socket directories.
pub(crate) const LANE_ROOT: &str = "/run/tillandsias/lemonade";
/// Where a forwarder sees its lane directory.
const FORWARDER_MOUNT: &str = "/relay";
/// The port forges connect to, on their own loopback.
pub(crate) const FORGE_LOOPBACK_PORT: u16 = 13305;
/// The name forges use for the relay, and the name the forwarder binds. The
/// forwarder shares the forge's netns, so this is the forge's own loopback.
/// The listener is IPv4 (`TCP4-LISTEN`); a client that tries `::1` first is
/// refused and falls back to the IPv4 address. Names, never a numeric literal.
pub(crate) const FORGE_LOOPBACK_HOST: &str = "localhost";

static ARMED: AtomicBool = AtomicBool::new(false);

/// True once a tray has dialed the relay listener.
pub(crate) fn armed() -> bool {
    ARMED.load(Ordering::SeqCst) || marker_present(Path::new(STATE_DIR), ARMED_MARKER)
}

/// Mark armed; true when this call made the transition.
pub(crate) fn arm() -> bool {
    let made = !ARMED.swap(true, Ordering::SeqCst);
    if made {
        write_marker(Path::new(STATE_DIR), ARMED_MARKER);
    }
    made
}

/// ORDER 2628-pkhz: a lane launch runs in its OWN process (the tray spawns
/// `tillandsias-headless --local-models …` over wsl.exe), which inherits
/// neither this service's statics nor its env. Measured on doris: the
/// Local Models forge got `inference:13305` and the linux router profile while
/// the service had armed the relay 20 minutes earlier. The service records both
/// facts on the guest's tmpfs; a launch reads them.
pub(crate) const STATE_DIR: &str = "/run/tillandsias";
/// Present while a tray has armed the Lemonade relay this boot.
pub(crate) const ARMED_MARKER: &str = "lemonade-relay-armed";
/// Present on a VM guest (Windows/macOS), which never runs local inference.
pub(crate) const VM_GUEST_MARKER: &str = "vm-guest-no-local-inference";

/// Best effort: a guest that cannot write its tmpfs keeps the old behaviour.
pub(crate) fn write_marker(dir: &Path, name: &str) {
    let _ = std::fs::create_dir_all(dir);
    let _ = std::fs::write(dir.join(name), b"1\n");
}

pub(crate) fn clear_marker(dir: &Path, name: &str) {
    let _ = std::fs::remove_file(dir.join(name));
}

pub(crate) fn marker_present(dir: &Path, name: &str) -> bool {
    dir.join(name).is_file()
}

/// The enclave Lemonade the inference container serves (order 2555-xx2m).
/// A name on the private enclave network, never an IP: the inference container
/// publishes no host port.
pub(crate) const ENCLAVE_LEMONADE_URL: &str = "http://inference:13305/api/v1";

/// Where a forge launched NOW should find Lemonade, or `None` to leave the
/// forge's own default (its loopback relay) in place.
///
/// A tray that dialed or announced the relay serves the host's Lemonade (the
/// Windows NPU/GPU lanes), so the forge keeps the relay. Every other host —
/// Linux, which never dials, gets the inference container's Lemonade on the
/// enclave.
///
/// ORDER 2577-mhin: a VM guest (Windows or macOS, 2580-wnol) never starts the
/// inference container, so `inference:13305` does not exist there. Before the
/// tray arms or announces the relay, such a forge gets NO URL, never a dead
/// one: Local Experts then refuses with a named cause instead of probing it.
pub(crate) fn forge_lemonade_url() -> Option<&'static str> {
    forge_lemonade_url_for(
        armed() || relay_announced() || host_relay_live(),
        crate::local_inference_disabled(),
    )
}

/// ORDER 2609-kncz (task 2.3): the Linux host relay serves this host's
/// Lemonade (host mode: the opt-in plus a loopback `/health` answer). Always
/// false off Linux and on a VM guest, which use the tray's relay instead.
pub(crate) fn host_relay_live() -> bool {
    // 2697-2ysz: a test drives the real forge-arg builders in host mode (or
    // out of it) on this thread without a live Lemonade.
    #[cfg(test)]
    if let Some(on) = TEST_HOST_RELAY.with(std::cell::Cell::get) {
        return on;
    }
    #[cfg(all(
        target_os = "linux",
        feature = "host-services",
        not(feature = "listen-vsock")
    ))]
    {
        matches!(
            crate::lemonade_host::cached_host_mode(),
            crate::lemonade_host::HostMode::On(_)
        )
    }
    #[cfg(not(all(
        target_os = "linux",
        feature = "host-services",
        not(feature = "listen-vsock")
    )))]
    {
        false
    }
}

#[cfg(test)]
thread_local! {
    static TEST_HOST_RELAY: std::cell::Cell<Option<bool>> = const { std::cell::Cell::new(None) };
}

/// 2697-2ysz: forces [`host_relay_live`] on this thread until the guard drops.
#[cfg(test)]
pub(crate) struct HostRelayForTest(Option<bool>);

#[cfg(test)]
pub(crate) fn force_host_relay_for_test(on: bool) -> HostRelayForTest {
    HostRelayForTest(TEST_HOST_RELAY.with(|c| c.replace(Some(on))))
}

#[cfg(test)]
impl Drop for HostRelayForTest {
    fn drop(&mut self) {
        TEST_HOST_RELAY.with(|c| c.set(self.0));
    }
}

/// Whether a forge launched now gets the relay env: a tray armed the guest's
/// relay, or this Linux host is in host mode (2609-kncz 2.3).
pub(crate) fn relay_env_live() -> bool {
    armed() || host_relay_live()
}

pub(crate) fn forge_lemonade_url_for(
    relay_live: bool,
    no_inference_container: bool,
) -> Option<&'static str> {
    (!relay_live && !no_inference_container).then_some(ENCLAVE_LEMONADE_URL)
}

/// ORDER 2562-lxwr: the env a forge needs to use the relay. Nothing else tells
/// it: the launcher sets no TILLANDSIAS_HOST_OS, so without this the forge's
/// Local Experts resolved to ollama at `inference:11434` on Windows and refused
/// with "no embedding endpoint". Empty unless `armed` (a tray armed the relay;
/// a Linux host never does), so a Linux forge's env is unchanged.
/// Read by images/default/lib-embed-endpoint.sh.
pub(crate) fn lemonade_relay_forge_env(armed: bool) -> Vec<(&'static str, String)> {
    if !armed {
        return Vec::new();
    }
    vec![
        (
            "TILLANDSIAS_LEMONADE_URL",
            format!("http://{FORGE_LOOPBACK_HOST}:{FORGE_LOOPBACK_PORT}/api/v1"),
        ),
        ("TILLANDSIAS_LEMONADE_TRANSPORT", "relay".to_string()),
    ]
}

/// ORDER 2764-kezp: the variable that tells a forge WHY it has no Lemonade,
/// read by images/default/lib-embed-endpoint.sh. Typed, for agents.
pub(crate) const LEMONADE_UNAVAILABLE_ENV: &str = "TILLANDSIAS_LEMONADE_UNAVAILABLE";

/// ORDER 2764-kezp: the whole Lemonade env a forge gets. With the relay live,
/// the relay env (2562-lxwr). Without it, on a VM guest (macOS, Windows), the
/// typed reason `relay-off`: the guest has no local inference of its own, so
/// an un-armed relay is the whole story, and the forge's embed refusal must
/// say so instead of naming an ollama service that does not exist there. A
/// Linux host (no guest marker) gets nothing new.
pub(crate) fn forge_lemonade_env_for(
    relay_live: bool,
    vm_guest: bool,
    host_reason: Option<&str>,
) -> Vec<(&'static str, String)> {
    if relay_live {
        return lemonade_relay_forge_env(true);
    }
    if vm_guest {
        // The tray's word on its host (LemonadeHostState), else relay-off:
        // with no relay armed, that much is known without asking.
        let reason = host_reason.unwrap_or("relay-off");
        return vec![(LEMONADE_UNAVAILABLE_ENV, reason.to_string())];
    }
    Vec::new()
}

/// The reasons a tray may report (2764-kezp); lib-embed-endpoint.sh maps each
/// to a remedy. Anything else is ignored, so a forge never carries free text
/// from the wire.
pub(crate) const HOST_REASONS: [&str; 3] = [
    "relay-off",
    "lemonade-not-running",
    "lemonade-not-installed",
];

static HOST_REASON: std::sync::Mutex<Option<&'static str>> = std::sync::Mutex::new(None);

/// Record the tray's `LemonadeHostState` reason; an unknown value is ignored.
pub(crate) fn note_host_reason(reason: &str) {
    if let Some(known) = HOST_REASONS.iter().find(|r| **r == reason) {
        *HOST_REASON.lock().unwrap_or_else(|e| e.into_inner()) = Some(known);
    } else {
        eprintln!("[tillandsias] lemonade host state: ignored unknown reason {reason:?}");
    }
}

fn host_reason() -> Option<&'static str> {
    *HOST_REASON.lock().unwrap_or_else(|e| e.into_inner())
}

/// [`forge_lemonade_env_for`] over this process's state.
pub(crate) fn forge_lemonade_env() -> Vec<(&'static str, String)> {
    forge_lemonade_env_for(
        relay_env_live(),
        marker_present(std::path::Path::new(STATE_DIR), VM_GUEST_MARKER),
        host_reason(),
    )
}

static ANNOUNCED: AtomicBool = AtomicBool::new(false);

/// True once a tray has announced the relay (sent `LemonadeLanesRequest`).
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn relay_announced() -> bool {
    ANNOUNCED.load(Ordering::SeqCst)
}

fn table() -> &'static Mutex<HashMap<String, [u8; 32]>> {
    static T: std::sync::OnceLock<Mutex<HashMap<String, [u8; 32]>>> = std::sync::OnceLock::new();
    T.get_or_init(|| Mutex::new(HashMap::new()))
}

fn random_token() -> [u8; 32] {
    let mut out = [0u8; 32];
    getrandom::fill(&mut out).expect("lemonade lane: the OS random source is available");
    out
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Mint (or rotate) the lane's credential. Called on every forge start.
pub(crate) fn mint(lane: &str) -> [u8; 32] {
    let token = random_token();
    table()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .insert(lane.to_string(), token);
    token
}

/// Forget a lane (forge stopped or removed).
pub(crate) fn revoke(lane: &str) {
    table()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .remove(lane);
}

pub(crate) fn current_token(lane: &str) -> Option<[u8; 32]> {
    table()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .get(lane)
        .copied()
}

/// The live lanes, for `LemonadeLanesReply`.
pub(crate) fn snapshot() -> Vec<tillandsias_control_wire::LemonadeLane> {
    let mut v: Vec<_> = table()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .iter()
        .map(|(lane, t)| tillandsias_control_wire::LemonadeLane {
            lane: lane.clone(),
            token_hex: hex(t),
        })
        .collect();
    v.sort_by(|a, b| a.lane.cmp(&b.lane));
    v
}

/// The line written to the tray before a forge's bytes.
pub(crate) fn preamble(lane: &str, token: &[u8; 32]) -> String {
    format!("LRLY1 {lane} {}\n", hex(token))
}

/// Whether a container name is a forge that gets a lane. Forwarders (whose
/// names also contain "-forge") are excluded, or each would get a lane.
/// The longest lane name the tray accepts in a preamble. A longer forge name is
/// REFUSED by name, never truncated (a truncated name could collide).
pub(crate) const MAX_LANE_NAME: usize = 64;

fn forge_shaped(name: &str) -> bool {
    name.starts_with("tillandsias-")
        && name.contains("-forge")
        && !name.starts_with(FORWARDER_PREFIX)
}

/// The named refusal for a forge whose name cannot be a lane.
pub(crate) fn lane_name_refusal(name: &str) -> Option<String> {
    (forge_shaped(name) && name.len() > MAX_LANE_NAME)
        .then(|| format!("refused:lemonade-relay:lane-name-too-long:{name}"))
}

pub(crate) fn is_forge_container(name: &str) -> bool {
    forge_shaped(name)
        && name.len() <= MAX_LANE_NAME
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

pub(crate) fn forwarder_name(forge: &str) -> String {
    format!("{FORWARDER_PREFIX}{forge}")
}

pub(crate) fn lane_dir(forge: &str) -> std::path::PathBuf {
    std::path::Path::new(LANE_ROOT).join(forge)
}

/// `podman run` args for one forge's forwarder.
///
/// `--network container:<forge>` puts the listener in the forge's own netns,
/// bound to its loopback by name ([`FORGE_LOOPBACK_HOST`]), so no other container can reach it. No alias, no
/// published port, no vsock (so no custom seccomp: the default profile and
/// the full hardening envelope apply).
pub(crate) fn build_forwarder_args(image: &str, forge: &str, dir: &std::path::Path) -> Vec<String> {
    vec![
        "--detach".into(),
        "--replace".into(),
        "--rm".into(),
        "--name".into(),
        forwarder_name(forge),
        "--network".into(),
        format!("container:{forge}"),
        "--cap-drop=ALL".into(),
        "--security-opt=no-new-privileges".into(),
        "--security-opt=label=disable".into(),
        "--userns=keep-id".into(),
        "--mount".into(),
        format!(
            "type=bind,source={},target={FORWARDER_MOUNT}",
            dir.display()
        ),
        "--entrypoint".into(),
        "socat".into(),
        image.into(),
        format!("TCP4-LISTEN:{FORGE_LOOPBACK_PORT},bind={FORGE_LOOPBACK_HOST},fork,reuseaddr"),
        format!("UNIX-CONNECT:{FORWARDER_MOUNT}/relay.sock"),
    ]
}

/// A stream that yields `preamble` and then `inner`'s bytes; writes go to
/// `inner`. What the tray reads is preamble + the forge's own bytes, untouched.
pub(crate) fn with_preamble<S>(
    preamble: String,
    inner: S,
) -> impl AsyncRead + AsyncWrite + Unpin + Send + 'static
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (r, w) = tokio::io::split(inner);
    tokio::io::join(std::io::Cursor::new(preamble.into_bytes()).chain(r), w)
}

/// What a container event means for the lane table.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum LaneEvent {
    Arm,
    Disarm,
    Ignore,
    /// A forge that cannot get a lane; the refusal is logged, no forwarder.
    Refuse(String),
}

/// The (action, container name) of one `podman events --format json` line
/// (order 2482-pevt). Podman writes `Status` and a top-level `Name`; the
/// Docker shape (`Action`, `Actor.Attributes.name`) is still read.
pub(crate) fn event_action_and_name(v: &serde_json::Value) -> Option<(&str, &str)> {
    let action = v
        .get("Status")
        .or_else(|| v.get("Action"))
        .and_then(|a| a.as_str())?;
    let name = v.get("Name").and_then(|n| n.as_str()).or_else(|| {
        v.get("Actor")
            .and_then(|a| a.get("Attributes"))
            .and_then(|a| a.get("name"))
            .and_then(|n| n.as_str())
    })?;
    Some((action, name))
}

pub(crate) fn classify_event(action: &str, name: &str, armed: bool) -> LaneEvent {
    if action == "start"
        && armed
        && let Some(refusal) = lane_name_refusal(name)
    {
        return LaneEvent::Refuse(refusal);
    }
    if !is_forge_container(name) {
        return LaneEvent::Ignore;
    }
    match action {
        "start" if armed => LaneEvent::Arm,
        "died" | "die" | "stop" | "remove" | "cleanup" => LaneEvent::Disarm,
        _ => LaneEvent::Ignore,
    }
}

/// How long a forge request may wait for a parked tray connection before it
/// is answered with a named 503 (order 2456-lrly): never an unbounded wait.
pub(crate) const QUEUE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(60);

/// The body a queue-timed-out forge request receives.
pub(crate) const QUEUE_TIMEOUT_REFUSAL: &str = "refused:lemonade-relay:queue-timeout";

/// A queued forge connection, claimed EXACTLY once: by the pairing (a tray
/// connection took it) or by its queue timer (it waited too long).
pub(crate) struct Claim<S>(std::sync::Arc<tokio::sync::Mutex<Option<S>>>);

impl<S> Clone for Claim<S> {
    fn clone(&self) -> Self {
        Self(self.0.clone())
    }
}

impl<S> Claim<S> {
    pub(crate) fn new(stream: S) -> Self {
        Self(std::sync::Arc::new(tokio::sync::Mutex::new(Some(stream))))
    }

    pub(crate) async fn take(&self) -> Option<S> {
        self.0.lock().await.take()
    }
}

/// Consecutive queue timeouts on one lane (2760-ehdr): each one advises a
/// longer wait (10, 20, 40, then 60 s); a paired request resets it.
pub(crate) type Strikes = std::sync::Arc<std::sync::atomic::AtomicU32>;

/// The 503 a queue-timed-out forge request receives. The token stays the
/// body's first line (lib-local-models.sh globs it); the wait advice and a
/// `Retry-After` follow it (2755-8jmx), so an agent backs off instead of
/// retrying every few seconds.
pub(crate) fn queue_timeout_response(asked: u32) -> String {
    let wait_s = tillandsias_browser_mcp::server::preparing_retry_after_s(asked);
    let advice = tillandsias_browser_mcp::server::wait_advice(wait_s, "the local model");
    let body = format!("{QUEUE_TIMEOUT_REFUSAL}\n{advice}\n");
    format!(
        "HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\n\
         Retry-After: {wait_s}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
}

/// Answer `claim` with the named 503 if nobody has taken it after `after`.
pub(crate) fn arm_queue_timeout<S>(
    claim: Claim<S>,
    after: std::time::Duration,
    lane: String,
    strikes: Strikes,
) -> tokio::task::JoinHandle<()>
where
    S: AsyncWrite + Unpin + Send + 'static,
{
    use std::sync::atomic::Ordering;
    tokio::spawn(async move {
        tokio::time::sleep(after).await;
        let Some(mut stream) = claim.take().await else {
            strikes.store(0, Ordering::Relaxed);
            return;
        };
        use tokio::io::AsyncWriteExt;
        let asked = strikes.fetch_add(1, Ordering::Relaxed);
        eprintln!(
            "[tillandsias] lemonade lane {lane}: {QUEUE_TIMEOUT_REFUSAL} after {after:?} (timeout {})",
            asked + 1
        );
        let resp = queue_timeout_response(asked);
        let _ = stream.write_all(resp.as_bytes()).await;
        let _ = stream.shutdown().await;
    })
}

#[cfg(all(feature = "listen-vsock", unix))]
pub(crate) use runtime::*;

/// The IO half: socket binding, pairing, and the forwarder container.
#[cfg(all(feature = "listen-vsock", unix))]
mod runtime {
    use super::*;
    use std::io;
    use tokio::sync::mpsc;

    pub(crate) struct Pending {
        lane: String,
        claim: Claim<tokio::net::UnixStream>,
    }

    fn queue() -> &'static (
        mpsc::Sender<Pending>,
        tokio::sync::Mutex<mpsc::Receiver<Pending>>,
    ) {
        static Q: std::sync::OnceLock<(
            mpsc::Sender<Pending>,
            tokio::sync::Mutex<mpsc::Receiver<Pending>>,
        )> = std::sync::OnceLock::new();
        Q.get_or_init(|| {
            let (tx, rx) = mpsc::channel(64);
            (tx, tokio::sync::Mutex::new(rx))
        })
    }

    static SHUTDOWN: std::sync::OnceLock<std::sync::Arc<AtomicBool>> = std::sync::OnceLock::new();

    /// The service's shutdown flag, handed over at startup (no bind there).
    pub(crate) fn set_shutdown(flag: std::sync::Arc<AtomicBool>) {
        let _ = SHUTDOWN.set(flag);
    }

    /// The tray announced the relay: bind the listener, ONCE. This is the only
    /// place the guest starts it, so a guest whose tray never announces (no
    /// host opt-in) binds nothing, is never dialed and never arms a lane.
    pub(crate) fn start_relay_listener_once() {
        if ANNOUNCED.swap(true, Ordering::SeqCst) {
            return;
        }
        let shutdown = SHUTDOWN
            .get()
            .cloned()
            .unwrap_or_else(|| std::sync::Arc::new(AtomicBool::new(false)));
        tokio::spawn(async move {
            let port = tillandsias_control_wire::transport::LEMONADE_RELAY_VSOCK_PORT;
            eprintln!("[tillandsias] lemonade relay announced by the tray; binding port {port}");
            if let Err(err) = crate::vsock_server::run_lemonade_relay_listener(port, shutdown).await
            {
                eprintln!("[tillandsias] lemonade relay on port {port} failed: {err}");
            }
        });
    }

    fn accept_tasks() -> &'static Mutex<HashMap<String, tokio::task::JoinHandle<()>>> {
        static A: std::sync::OnceLock<Mutex<HashMap<String, tokio::task::JoinHandle<()>>>> =
            std::sync::OnceLock::new();
        A.get_or_init(|| Mutex::new(HashMap::new()))
    }

    /// The relay listener's "upstream": the next forge connection on any live
    /// lane, carrying that lane's CURRENT preamble. Called once per tray
    /// connection after its handshake passed; the first call arms the guest.
    pub(crate) async fn next_forge_connection()
    -> io::Result<impl AsyncRead + AsyncWrite + Unpin + Send + 'static> {
        if arm() {
            eprintln!("[tillandsias] lemonade relay armed: a tray dialed; arming running forges");
            tokio::spawn(arm_running_forges());
        }
        loop {
            let next = queue().1.lock().await.recv().await;
            let Some(Pending { lane, claim }) = next else {
                return Err(io::Error::other("lemonade relay queue closed"));
            };
            // Timed out in the queue (already answered 503): skip it.
            let Some(stream) = claim.take().await else {
                continue;
            };
            // Rotated or revoked since the forge connected: drop, do not relay.
            let Some(token) = current_token(&lane) else {
                continue;
            };
            return Ok(with_preamble(preamble(&lane, &token), stream));
        }
    }

    async fn arm_running_forges() {
        let mut cmd = tillandsias_podman::podman_cmd();
        cmd.args(["ps", "--format", "{{.Names}}"]);
        let Ok(out) = cmd.output().await else {
            return;
        };
        for name in String::from_utf8_lossy(&out.stdout).lines() {
            let name = name.trim();
            if let Some(why) = lane_name_refusal(name) {
                eprintln!("[tillandsias] lemonade lane NOT armed for forge {name}: {why}");
            } else if is_forge_container(name) {
                arm_lane(name).await;
            }
        }
    }

    /// Route one podman event (called from the events monitor).
    pub(crate) async fn on_container_event(action: &str, name: &str) {
        match classify_event(action, name, armed()) {
            LaneEvent::Arm => arm_lane(name).await,
            LaneEvent::Disarm => disarm_lane(name).await,
            LaneEvent::Ignore => {}
            LaneEvent::Refuse(why) => {
                eprintln!("[tillandsias] lemonade lane NOT armed for forge {name}: {why}")
            }
        }
    }

    async fn arm_lane(forge: &str) {
        use std::os::unix::fs::PermissionsExt;
        mint(forge);
        let dir = lane_dir(forge);
        if let Some(old) = accept_tasks()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(forge)
        {
            old.abort();
        }
        let sock = dir.join("relay.sock");
        let bound = std::fs::create_dir_all(&dir)
            .and_then(|()| std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)))
            .and_then(|()| {
                let _ = std::fs::remove_file(&sock);
                tokio::net::UnixListener::bind(&sock)
            });
        let listener = match bound {
            Ok(l) => l,
            Err(e) => {
                eprintln!("[tillandsias] lemonade lane {forge}: cannot bind its socket: {e}");
                revoke(forge);
                return;
            }
        };
        let lane = forge.to_string();
        let strikes = Strikes::default();
        let task = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let claim = Claim::new(stream);
                arm_queue_timeout(claim.clone(), QUEUE_TIMEOUT, lane.clone(), strikes.clone());
                let _ = queue()
                    .0
                    .send(Pending {
                        lane: lane.clone(),
                        claim,
                    })
                    .await;
            }
        });
        accept_tasks()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .insert(forge.to_string(), task);
        // launch-images-ok: a lane arms only for a forge already running, and the forge image is built FROM this forge-base, so it is present
        let image = crate::versioned_image_tag("forge-base", crate::VERSION.trim());
        let args = build_forwarder_args(&image, forge, &dir);
        match tillandsias_podman::PodmanClient::new()
            .run_container_observed("lemonade-forwarder", &forwarder_name(forge), &args, false)
            .await
        {
            Ok(_) => eprintln!(
                "[tillandsias] lemonade lane armed for {forge}: {FORGE_LOOPBACK_HOST}:{FORGE_LOOPBACK_PORT} \
                 in its own netns, credential minted"
            ),
            Err(e) => eprintln!("[tillandsias] lemonade forwarder for {forge} failed: {e}"),
        }
    }

    async fn disarm_lane(forge: &str) {
        revoke(forge);
        if let Some(t) = accept_tasks()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(forge)
        {
            t.abort();
        }
        let _ = std::fs::remove_dir_all(lane_dir(forge));
        let _ = tillandsias_podman::PodmanClient::new()
            .remove_container(&forwarder_name(forge))
            .await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 2555-xx2m: no live relay -> the enclave Lemonade, by name; a live relay
    /// -> leave the forge's relay default alone.
    #[test]
    fn forge_lemonade_url_is_the_enclave_name_unless_a_relay_is_live() {
        assert_eq!(
            forge_lemonade_url_for(false, false),
            Some("http://inference:13305/api/v1")
        );
        assert_eq!(forge_lemonade_url_for(true, false), None);
        assert!(!ENCLAVE_LEMONADE_URL.contains("127.0.0.1"));
        // 2577-mhin: a VM guest (macOS or Windows) runs no inference container,
        // so it never gets the enclave name, relay or not.
        assert_eq!(forge_lemonade_url_for(false, true), None);
        assert_eq!(forge_lemonade_url_for(true, true), None);
    }

    /// 2482-pevt: a line exactly as podman v5 writes it on the guest. The
    /// events loop read only the Docker shape, so no forge start ever armed a
    /// lane and the liveness probe never got a nudge.
    #[test]
    fn a_podman_shaped_event_yields_its_action_and_name() {
        let line = r#"{"ID":"2d1e","Image":"localhost/tillandsias-forge:v56.11.29.1","Name":"tillandsias-tlatoani.net-forge-pi","Status":"start","time":1796012341,"Type":"container","Attributes":{"io.buildah.version":"1.43.5"}}"#;
        let v: serde_json::Value = serde_json::from_str(line).unwrap();
        assert_eq!(
            event_action_and_name(&v),
            Some(("start", "tillandsias-tlatoani.net-forge-pi"))
        );
        assert_eq!(
            classify_event("start", "tillandsias-tlatoani.net-forge-pi", true),
            LaneEvent::Arm
        );
    }

    #[test]
    fn a_docker_shaped_event_still_yields_its_action_and_name() {
        let line = r#"{"Actor":{"Attributes":{"name":"tillandsias-x-forge"}},"Action":"die"}"#;
        let v: serde_json::Value = serde_json::from_str(line).unwrap();
        assert_eq!(
            event_action_and_name(&v),
            Some(("die", "tillandsias-x-forge"))
        );
    }
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[test]
    fn forges_get_lanes_and_forwarders_do_not() {
        assert!(is_forge_container("tillandsias-doris-forge"));
        assert!(is_forge_container("tillandsias-doris-forge-w1"));
        assert!(!is_forge_container(&forwarder_name(
            "tillandsias-doris-forge"
        )));
        assert!(!is_forge_container("tillandsias-git-doris"));
        assert!(!is_forge_container("tillandsias-inference"));
        assert!(!is_forge_container("tillandsias-x-forge;rm"));
    }

    #[test]
    fn a_relaunch_rotates_the_credential_and_a_stop_revokes_it() {
        let lane = "tillandsias-rot-forge";
        let first = mint(lane);
        let second = mint(lane);
        assert_ne!(first, second, "every launch mints a fresh credential");
        assert_eq!(current_token(lane), Some(second));
        assert!(
            snapshot()
                .iter()
                .any(|l| l.lane == lane && l.token_hex == hex(&second))
        );
        revoke(lane);
        assert_eq!(current_token(lane), None);
        assert!(!snapshot().iter().any(|l| l.lane == lane));
    }

    #[test]
    fn the_forwarder_listens_only_on_the_forges_own_loopback() {
        let args = build_forwarder_args(
            "img:v1",
            "tillandsias-p-forge",
            std::path::Path::new("/run/tillandsias/lemonade/tillandsias-p-forge"),
        );
        let net = args.iter().position(|a| a == "--network").unwrap();
        assert_eq!(args[net + 1], "container:tillandsias-p-forge");
        assert!(!args.iter().any(|a| a == "--network-alias"), "{args:?}");
        assert!(!args.iter().any(|a| a.starts_with("-p") || a == "--publish"));
        assert!(args.contains(&"TCP4-LISTEN:13305,bind=localhost,fork,reuseaddr".to_string()));
        assert!(args.contains(&"UNIX-CONNECT:/relay/relay.sock".to_string()));
        // No credential anywhere in the forwarder's argv or env.
        assert!(
            !args
                .iter()
                .any(|a| a.contains("LRLY1") || a.starts_with("--env"))
        );
        let mut argv = vec!["run".to_string()];
        argv.extend(args);
        tillandsias_podman::policy::validate_launch_argv(&argv)
            .expect("the forwarder carries the full hardening envelope");
    }

    #[test]
    fn container_events_arm_only_when_a_tray_has_dialed() {
        assert_eq!(
            classify_event("start", "tillandsias-p-forge", false),
            LaneEvent::Ignore
        );
        assert_eq!(
            classify_event("start", "tillandsias-p-forge", true),
            LaneEvent::Arm
        );
        assert_eq!(
            classify_event("died", "tillandsias-p-forge", false),
            LaneEvent::Disarm
        );
        assert_eq!(
            classify_event("start", "tillandsias-proxy", true),
            LaneEvent::Ignore
        );
        assert_eq!(
            classify_event("start", &forwarder_name("tillandsias-p-forge"), true),
            LaneEvent::Ignore
        );
    }

    #[tokio::test]
    async fn the_tray_reads_the_preamble_then_the_forges_bytes_untouched() {
        let (forge_side, relay_side) = tokio::io::duplex(4096);
        let token = [7u8; 32];
        let mut paired = with_preamble(preamble("tillandsias-p-forge", &token), relay_side);
        let mut forge = forge_side;
        forge
            .write_all(b"GET /api/v1/models HTTP/1.1\r\n\r\n")
            .await
            .unwrap();
        drop(forge);
        let mut got = Vec::new();
        paired.read_to_end(&mut got).await.unwrap();
        let text = String::from_utf8(got).unwrap();
        assert_eq!(
            text,
            format!(
                "LRLY1 tillandsias-p-forge {}\nGET /api/v1/models HTTP/1.1\r\n\r\n",
                "07".repeat(32)
            )
        );
    }

    /// 2456-lrly round 3: a forge name too long to be a lane is refused BY
    /// NAME on start (never truncated, never silently ignored), and the
    /// refusal carries the forge.
    #[test]
    fn a_lane_name_over_64_chars_is_refused_by_name_not_truncated() {
        let long = format!("tillandsias-{}-forge", "p".repeat(60));
        assert!(long.len() > MAX_LANE_NAME);
        match classify_event("start", &long, true) {
            LaneEvent::Refuse(why) => {
                assert_eq!(
                    why,
                    format!("refused:lemonade-relay:lane-name-too-long:{long}")
                )
            }
            other => panic!("a long forge name must be refused by name; got {other:?}"),
        }
        assert!(
            !is_forge_container(&long),
            "never armed under a truncated name"
        );
        let exact = format!("tillandsias-{}-forge", "p".repeat(64 - 18));
        assert_eq!(exact.len(), 64);
        assert_eq!(classify_event("start", &exact, true), LaneEvent::Arm);
    }

    /// 2764-kezp: a VM guest with no armed relay tells its forge why; a live
    /// relay gives the relay env and no reason; a Linux host is unchanged.
    #[test]
    fn a_vm_guest_without_the_relay_tells_its_forge_relay_off() {
        assert_eq!(
            forge_lemonade_env_for(false, true, None),
            vec![(LEMONADE_UNAVAILABLE_ENV, "relay-off".to_string())]
        );
        let live = forge_lemonade_env_for(true, true, Some("lemonade-not-running"));
        assert_eq!(live, lemonade_relay_forge_env(true));
        assert!(live.iter().all(|(k, _)| *k != LEMONADE_UNAVAILABLE_ENV));
        assert!(
            forge_lemonade_env_for(false, false, Some("lemonade-not-running")).is_empty(),
            "a Linux host's forge env is unchanged"
        );
    }

    /// 2764-kezp: the tray's reported reason reaches the forge; an unknown
    /// value from the wire is ignored and never reaches a forge's env.
    #[test]
    fn the_trays_host_reason_reaches_the_forge_and_free_text_does_not() {
        for r in HOST_REASONS {
            assert_eq!(
                forge_lemonade_env_for(false, true, Some(r)),
                vec![(LEMONADE_UNAVAILABLE_ENV, r.to_string())]
            );
        }
        note_host_reason("lemonade-not-installed");
        assert_eq!(host_reason(), Some("lemonade-not-installed"));
        note_host_reason("$(rm -rf /)");
        assert_eq!(
            host_reason(),
            Some("lemonade-not-installed"),
            "an unknown value changes nothing"
        );
    }

    /// 2456-lrly round 3: a forge request nobody pairs within the queue
    /// timeout gets a named 503, never an unbounded wait.
    #[tokio::test]
    async fn a_queued_request_times_out_with_a_named_503() {
        assert_eq!(QUEUE_TIMEOUT, std::time::Duration::from_secs(60));
        let (mut forge, relay_side) = tokio::io::duplex(4096);
        let claim = Claim::new(relay_side);
        let timer = arm_queue_timeout(
            claim.clone(),
            std::time::Duration::from_millis(50),
            "tillandsias-p-forge".into(),
            Strikes::default(),
        );
        let mut got = Vec::new();
        tokio::time::timeout(
            std::time::Duration::from_secs(2),
            forge.read_to_end(&mut got),
        )
        .await
        .expect("the forge is answered, not left waiting")
        .unwrap();
        let text = String::from_utf8(got).unwrap();
        assert!(text.starts_with("HTTP/1.1 503 "), "{text}");
        let body = text.split("\r\n\r\n").nth(1).unwrap();
        assert!(
            body.starts_with("refused:lemonade-relay:queue-timeout\n"),
            "the token stays the first line: {text}"
        );
        assert!(text.contains("\r\nRetry-After: 10\r\n"), "{text}");
        assert!(body.contains("wait at least 10 s"), "{text}");
        timer.await.unwrap();
        assert!(
            claim.take().await.is_none(),
            "a timed-out request is never paired"
        );
    }

    /// 2760-ehdr: repeated timeouts on one lane advise a growing wait,
    /// capped at 60 s, and a paired request resets it. An agent that obeys
    /// the advice through a 10-minute cold start makes at most 13 calls; one
    /// that retried every 2 s would make 300.
    #[tokio::test]
    async fn repeated_queue_timeouts_advise_a_growing_wait_and_pairing_resets_it() {
        let strikes = Strikes::default();
        let mut waits = Vec::new();
        for _ in 0..5 {
            let (mut forge, relay_side) = tokio::io::duplex(4096);
            let claim = Claim::new(relay_side);
            arm_queue_timeout(
                claim,
                std::time::Duration::from_millis(1),
                "l".into(),
                strikes.clone(),
            )
            .await
            .unwrap();
            let mut got = Vec::new();
            forge.read_to_end(&mut got).await.unwrap();
            let text = String::from_utf8(got).unwrap();
            let w: u64 = text
                .split("Retry-After: ")
                .nth(1)
                .unwrap()
                .split('\r')
                .next()
                .unwrap()
                .parse()
                .unwrap();
            assert!(text.contains(&format!("wait at least {w} s")), "{text}");
            waits.push(w);
        }
        assert_eq!(waits, vec![10, 20, 40, 60, 60]);
        let (mut calls, mut t, mut asked) = (0u32, 0u64, 0u32);
        while t < 600 {
            calls += 1;
            t += 60 + tillandsias_browser_mcp::server::preparing_retry_after_s(asked);
            asked += 1;
        }
        assert!(calls <= 13, "{calls} calls in a 10-minute cold start");
        let (_forge, relay_side) = tokio::io::duplex(4096);
        let claim = Claim::new(relay_side);
        let timer = arm_queue_timeout(
            claim.clone(),
            std::time::Duration::from_millis(50),
            "l".into(),
            strikes.clone(),
        );
        let _paired = claim.take().await.unwrap();
        timer.await.unwrap();
        assert_eq!(
            strikes.load(std::sync::atomic::Ordering::Relaxed),
            0,
            "pairing resets the wait"
        );
        assert!(queue_timeout_response(0).contains("Retry-After: 10\r\n"));
    }

    /// The pairing claims first: the timer then writes nothing.
    #[tokio::test]
    async fn a_paired_request_is_not_answered_by_the_queue_timer() {
        let (mut forge, relay_side) = tokio::io::duplex(4096);
        let claim = Claim::new(relay_side);
        let timer = arm_queue_timeout(
            claim.clone(),
            std::time::Duration::from_millis(50),
            "tillandsias-p-forge".into(),
            Strikes::default(),
        );
        let paired = claim.take().await.expect("pairing takes it first");
        timer.await.unwrap();
        drop(paired);
        let mut got = Vec::new();
        forge.read_to_end(&mut got).await.unwrap();
        assert!(got.is_empty(), "{}", String::from_utf8_lossy(&got));
    }

    /// 2456-lrly: #1747 lands DARK. Until a tray announces (it sends
    /// `LemonadeLanesRequest` only when ITS host has the opt-in flag), the
    /// guest binds no relay listener, so nothing can dial it, nothing arms,
    /// and no `tillandsias-lemonade-fwd-*` container starts. The guest never
    /// reads the flag itself: it acts on the tray's announcement only.
    #[test]
    fn the_guest_is_dark_until_the_tray_announces() {
        assert!(!relay_announced(), "no announcement: the relay is dark");
        assert!(!armed(), "no listener, so no tray dial, so not armed");
        assert_eq!(
            classify_event("start", "tillandsias-p-forge", armed()),
            LaneEvent::Ignore,
            "not armed: a forge start starts no forwarder"
        );

        let src = std::path::PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("src");
        let read = |f: &str| std::fs::read_to_string(src.join(f)).unwrap();
        let code_lines = |text: String| -> Vec<String> {
            text.lines()
                .filter(|l| !l.trim_start().starts_with("//"))
                .map(str::to_string)
                .collect()
        };
        // The listener is started ONLY from the announcement path, never at
        // service start.
        let needle = ["run_lemonade_", "relay_listener("].concat();
        assert!(
            !code_lines(read("main.rs"))
                .iter()
                .any(|l| l.contains(&needle)),
            "main.rs must not bind the lemonade relay listener at startup"
        );
        let lane = code_lines(read("lemonade_lane.rs")).join("\n");
        assert_eq!(lane.matches(&needle).count(), 1, "one call site");
        let at = lane.find(&needle).unwrap();
        let fn_start = lane[..at].rfind("fn ").unwrap();
        assert!(
            lane[fn_start..at].starts_with("fn start_relay_listener_once("),
            "the only bind is inside start_relay_listener_once"
        );
        let vsock = code_lines(read("vsock_server.rs")).join("\n");
        let req = vsock
            .find("ControlMessage::LemonadeLanesRequest { seq } =>")
            .expect("handler");
        assert!(
            vsock[req..req + 400].contains("start_relay_listener_once()"),
            "the tray's announcement is what starts the listener"
        );
        // The opt-in flag is the HOST's; no guest source reads it.
        let flag = ["TILLANDSIAS_", "LEMONADE_RELAY"].concat();
        for entry in std::fs::read_dir(&src).unwrap() {
            let path = entry.unwrap().path();
            if path.extension().is_some_and(|e| e == "rs") {
                let text = std::fs::read_to_string(&path).unwrap();
                assert!(
                    !code_lines(text).iter().any(|l| l.contains(&flag)),
                    "{} reads the host opt-in flag; the guest must act only on the tray's announcement",
                    path.display()
                );
            }
        }
    }

    #[test]
    fn relay_forge_env_is_empty_unless_armed_2562() {
        assert!(lemonade_relay_forge_env(false).is_empty());
        // 2628-pkhz: a separate launch process sees what the service wrote.
        let dir = std::env::temp_dir().join(format!("lemonade-marker-{}", std::process::id()));
        assert!(!marker_present(&dir, ARMED_MARKER), "absent until written");
        write_marker(&dir, ARMED_MARKER);
        assert!(
            marker_present(&dir, ARMED_MARKER),
            "a launch reads the service's marker"
        );
        clear_marker(&dir, ARMED_MARKER);
        assert!(
            !marker_present(&dir, ARMED_MARKER),
            "a fresh service clears it"
        );
        let _ = std::fs::remove_dir_all(&dir);
        let env = lemonade_relay_forge_env(true);
        assert!(env.contains(&(
            "TILLANDSIAS_LEMONADE_URL",
            "http://localhost:13305/api/v1".to_string()
        )));
        assert!(env.contains(&("TILLANDSIAS_LEMONADE_TRANSPORT", "relay".to_string())));
    }

    /// 2718-nexe: the forge env names its relay host and never carries a
    /// numeric loopback literal, and that name is the one the forwarder binds
    /// (the forwarder shares the forge's netns, so the forge's `localhost` is
    /// the forwarder's listener).
    #[test]
    fn forge_relay_url_names_the_host_the_forwarder_binds() {
        let env = lemonade_relay_forge_env(true);
        let url = &env
            .iter()
            .find(|(k, _)| *k == "TILLANDSIAS_LEMONADE_URL")
            .expect("armed env carries the relay URL")
            .1;
        assert!(
            !url.contains("127.0.0.1") && !url.contains("[::1]"),
            "{url}"
        );
        let host = url
            .strip_prefix("http://")
            .and_then(|r| r.split(':').next())
            .expect("http://<host>:<port>");
        assert_eq!(host, FORGE_LOOPBACK_HOST);
        let args = build_forwarder_args("img:v1", "f", std::path::Path::new("/x"));
        let listen = args
            .iter()
            .find(|a| a.contains("-LISTEN:"))
            .expect("socat listen address");
        assert!(listen.contains(&format!("bind={host},")), "{listen}");
        assert!(!listen.contains("127.0.0.1"), "{listen}");
    }
}
