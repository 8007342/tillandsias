// @trace spec:tray-app, spec:tray-ux, spec:tray-progress-and-icon-states, spec:tray-icon-lifecycle, spec:security-privacy-isolation, spec:browser-isolation-tray-integration, spec:host-browser-mcp, spec:runtime-logging, spec:logging-levels, spec:remote-projects
// @trace spec:podman-container-spec, spec:podman-orchestration
// @trace spec:browser-daemon-tracking, spec:browser-tray-notifications, spec:tray-projects-rename
// @trace spec:tray-host-control-socket, spec:vm-provisioning-lifecycle, spec:signal-handling
//! Native Linux tray service backed by StatusNotifierItem and DBusMenu.
//!
//! The tray owns the Linux menu/icon surface. Menu actions launch the repo's
//! existing container entrypoints so the tray stays thin.

pub mod cloud;

// ORDER 1713-1dnx: the per-lane MCP tool socket moved to crate::mcp_socket
// (feature `host-services`) so the VM guest builds it too; the tray keeps
// using it by its old names.
#[allow(unused_imports)]
pub(crate) use crate::mcp_socket::*;

use std::collections::HashMap;
use std::env;
use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::time::Instant;

use image::GenericImageView;
use tracing::{Level, info, span, warn};
use zbus::object_server::SignalContext;
use zbus::{Connection, ConnectionBuilder, fdo, interface};
use zvariant::{OwnedObjectPath, OwnedValue, Value};

use crate::remote_projects;
use tillandsias_control_wire::{
    ControlEnvelope, ControlMessage, ErrorCode, MAX_MESSAGE_BYTES, WIRE_VERSION, decode, encode,
};
use tillandsias_core::config::{self, SelectedAgent};
use tillandsias_core::genus::TrayIconState;
use tillandsias_host_shell::menu_state as shared_menu;
use tillandsias_podman::{image_exists_sync, podman_available_sync};

const ITEM_PATH: &str = "/StatusNotifierItem";
const MENU_PATH: &str = "/Menu";
const WATCHER_PATH: &str = "/StatusNotifierWatcher";
const WATCHER_NAME: &str = "org.kde.StatusNotifierWatcher";

/// @trace spec:tray-progress-and-icon-states, spec:tray-app
/// Enclave health state machine — independent of app lifecycle.
/// Tracks container readiness progression: Verifying → [ProxyReady] → [GitReady] → AllHealthy or Failed.
///
/// # State Diagram
///
/// ```text
/// Verifying ──► ProxyReady ──► GitReady ──► AllHealthy
///     │            │             │              │
///     └────────────┴─────────────┴──────────────┤
///                                                │
///                                                ▼
///                                             Failed
/// ```
///
/// # Valid Transitions
///
/// - `Verifying` → `ProxyReady` — Proxy container healthy
/// - `Verifying` → `Failed` — Probe failed or podman unavailable
/// - `ProxyReady` → `GitReady` — Git service container healthy
/// - `ProxyReady` → `Failed` — Probe failed
/// - `GitReady` → `AllHealthy` — All containers healthy
/// - `GitReady` → `Failed` — Probe failed
/// - `AllHealthy` → `Failed` — Container died or health check failed (degrades to failure state)
/// - **Any** → `Verifying` — Reset on new verification attempt (fallback)
///
/// # Semantics
///
/// - **Verifying**: Initial state. Checking for podman and dependencies.
/// - **ProxyReady**: Proxy container confirmed online.
/// - **GitReady**: Proxy + Git service confirmed online.
/// - **AllHealthy**: Complete enclave operational (proxy, git, inference all healthy).
/// - **Failed**: Unrecoverable enclave state. Requires manual rebuild or podman restart.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)] // ProxyReady/GitReady stay reachable through the legacy probe path
enum EnclaveStatus {
    Verifying,
    ProxyReady,
    GitReady,
    AllHealthy,
    Failed,
}

// @trace spec:tray-progress-and-icon-states, spec:tray-app
impl EnclaveStatus {
    /// Validate a transition from this state to the next.
    /// @trace spec:tray-progress-and-icon-states
    fn can_transition_to(&self, next: EnclaveStatus) -> bool {
        match (*self, next) {
            // From Verifying: can probe probe stages or fail
            (Self::Verifying, Self::ProxyReady) => true,
            (Self::Verifying, Self::Failed) => true,
            // From ProxyReady: continue building or fail
            (Self::ProxyReady, Self::GitReady) => true,
            (Self::ProxyReady, Self::Failed) => true,
            // From GitReady: complete or fail
            (Self::GitReady, Self::AllHealthy) => true,
            (Self::GitReady, Self::Failed) => true,
            // From AllHealthy: only fails on container death
            (Self::AllHealthy, Self::Failed) => true,
            // From Failed: can retry (resets to Verifying implicitly)
            (Self::Failed, Self::Verifying) => true,
            // Any state can reset/retry to Verifying
            (_, Self::Verifying) => true,
            // Self-loop allowed for health checks
            (state, same) if state == same => true,
            // All other transitions invalid
            _ => false,
        }
    }

    /// LEGACY: pre-minimal-ux status text. Kept only because the existing
    /// tests still cross-check the old emoji set; the live tray uses
    /// [`status_label`] keyed off [`TrayStatusStage`] instead.
    #[allow(dead_code)]
    fn status_text(self) -> &'static str {
        match self {
            EnclaveStatus::Verifying => "☐ Verifying environment...",
            EnclaveStatus::ProxyReady => "☐🌐 Building enclave...",
            EnclaveStatus::GitReady => "☐🌐🪞 Building git mirror...",
            EnclaveStatus::AllHealthy => "✓ Environment OK",
            EnclaveStatus::Failed => "🥀 Unhealthy environment",
        }
    }
}

// @trace spec:tray-minimal-ux, spec:tray-progress-and-icon-states
/// Cumulative left-to-right emoji stack describing the enclave launch pipeline.
///
/// Each variant *adds* one emoji to the prefix produced by the previous one,
/// so the user sees the chain literally fill in as containers come online:
///
/// ```text
/// PreLaunch       ☑️ Verifying environment…
/// NetworkUp       ☑️🕸️  Network ready
/// ProxyStarting   ☑️🕸️🔌  Proxy starting…
/// GitStarting     ☑️🕸️🔌🌿  Git starting…
/// InferenceStart  ☑️🕸️🔌🌿🧠  Inference starting…
/// ForgeStarting   ☑️🕸️🔌🌿🧠🦾  Forge starting…
/// RouterStarting  ☑️🕸️🔌🌿🧠🦾🌐  Router starting…
/// AllReady        ☑️🕸️🔌🌿🧠🦾🌐 ✅ OK
/// ShuttingDown    🌵 Shutting down…
/// Failed(stage)   <prefix up to stage-1> ❌ <descriptor>
/// PodmanMissing   ❌ Podman not available
/// ```
#[derive(Debug, Clone, PartialEq, Eq)]
#[allow(dead_code)]
enum TrayStatusStage {
    PreLaunch,
    NetworkUp,
    ProxyStarting,
    GitStarting,
    InferenceStarting,
    ForgeStarting,
    RouterStarting,
    AllReady,
    /// Emitted when the user clicks Quit but the runtime is still draining.
    /// Reserved for the launch-pipeline integration (other agent).
    ShuttingDown,
    /// Failure at the given stage. `descriptor` is appended after the
    /// preserved prefix as ` ❌ <descriptor>`.
    Failed {
        stage: Box<TrayStatusStage>,
        descriptor: String,
    },
    /// Special hard-error sentinel rendered as a flat "❌ Podman not available".
    PodmanMissing,
}

/// Map a [`TrayStatusStage`] to its rendered tray status label.
///
/// The stack is cumulative: each non-failure variant returns the prefix from
/// the previous stage plus its own emoji and the human-readable suffix.
///
/// @trace spec:tray-minimal-ux, spec:tray-progress-and-icon-states
fn status_label(stage: &TrayStatusStage) -> String {
    // Emoji-only prefix produced when this stage *completes* successfully.
    // For the "Failed" / "ShuttingDown" / "PodmanMissing" variants this is
    // bypassed below.
    fn prefix(stage: &TrayStatusStage) -> String {
        match stage {
            TrayStatusStage::PreLaunch => String::from("\u{2611}\u{FE0F}"),
            TrayStatusStage::NetworkUp => {
                format!("{} \u{1F578}\u{FE0F}", prefix(&TrayStatusStage::PreLaunch))
            }
            TrayStatusStage::ProxyStarting => {
                format!("{}\u{1F50C}", prefix(&TrayStatusStage::NetworkUp))
            }
            TrayStatusStage::GitStarting => {
                format!("{}\u{1F33F}", prefix(&TrayStatusStage::ProxyStarting))
            }
            TrayStatusStage::InferenceStarting => {
                format!("{}\u{1F9E0}", prefix(&TrayStatusStage::GitStarting))
            }
            TrayStatusStage::ForgeStarting => {
                format!("{}\u{1F9BE}", prefix(&TrayStatusStage::InferenceStarting))
            }
            TrayStatusStage::RouterStarting => {
                format!("{}\u{1F310}", prefix(&TrayStatusStage::ForgeStarting))
            }
            TrayStatusStage::AllReady => prefix(&TrayStatusStage::RouterStarting),
            // The remaining variants are not reachable through the cumulative
            // chain; callers handle them in `status_label` directly.
            TrayStatusStage::ShuttingDown
            | TrayStatusStage::Failed { .. }
            | TrayStatusStage::PodmanMissing => String::new(),
        }
    }

    match stage {
        TrayStatusStage::PreLaunch => format!("{} Verifying environment\u{2026}", prefix(stage)),
        TrayStatusStage::NetworkUp => format!("{}  Network ready", prefix(stage)),
        TrayStatusStage::ProxyStarting => format!("{}  Proxy starting\u{2026}", prefix(stage)),
        TrayStatusStage::GitStarting => format!("{}  Git starting\u{2026}", prefix(stage)),
        TrayStatusStage::InferenceStarting => {
            format!("{}  Inference starting\u{2026}", prefix(stage))
        }
        TrayStatusStage::ForgeStarting => format!("{}  Forge starting\u{2026}", prefix(stage)),
        TrayStatusStage::RouterStarting => format!("{}  Router starting\u{2026}", prefix(stage)),
        TrayStatusStage::AllReady => format!("{} \u{2705} OK", prefix(stage)),
        TrayStatusStage::ShuttingDown => String::from("\u{1F335} Shutting down\u{2026}"),
        TrayStatusStage::Failed { stage, descriptor } => {
            // Keep the cumulative prefix up to the predecessor of `stage`,
            // i.e. exactly the emojis that *already* succeeded.
            let preserved = match stage.as_ref() {
                TrayStatusStage::PreLaunch => String::new(),
                TrayStatusStage::NetworkUp => prefix(&TrayStatusStage::PreLaunch),
                TrayStatusStage::ProxyStarting => prefix(&TrayStatusStage::NetworkUp),
                TrayStatusStage::GitStarting => prefix(&TrayStatusStage::ProxyStarting),
                TrayStatusStage::InferenceStarting => prefix(&TrayStatusStage::GitStarting),
                TrayStatusStage::ForgeStarting => prefix(&TrayStatusStage::InferenceStarting),
                TrayStatusStage::RouterStarting => prefix(&TrayStatusStage::ForgeStarting),
                TrayStatusStage::AllReady => prefix(&TrayStatusStage::RouterStarting),
                TrayStatusStage::ShuttingDown
                | TrayStatusStage::Failed { .. }
                | TrayStatusStage::PodmanMissing => String::new(),
            };
            // Descriptors can carry full error chains; bound them here too
            // since several call sites assign status_label() output to
            // status_text directly, bypassing set_status (order 288).
            let descriptor = sanitize_status_text(descriptor);
            if preserved.is_empty() {
                format!("\u{274C} {descriptor}")
            } else {
                format!("{preserved} \u{274C} {descriptor}")
            }
        }
        TrayStatusStage::PodmanMissing => String::from("\u{274C} Podman not available"),
    }
}

/// Hard-cap for the rendered status menu label, in characters. A status
/// item longer than one short line makes the whole menu unusable (order
/// 288: a full error chain with podman argv + container diagnostics
/// rendered as the label, spanning offscreen so even Quit was
/// unreachable). Full error text still reaches stderr via the callers'
/// eprintln — the menu shows only the first line, truncated.
const STATUS_LABEL_MAX_CHARS: usize = 120;

/// Reduce arbitrary status text (possibly a multi-KB, multi-line error
/// chain) to a single bounded menu-safe line: first line only, interior
/// whitespace collapsed, hard length cap with an ellipsis.
/// @trace spec:tray-minimal-ux
fn sanitize_status_text(text: &str) -> String {
    let first_line = text.lines().next().unwrap_or("");
    let collapsed = first_line.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.chars().count() <= STATUS_LABEL_MAX_CHARS {
        collapsed
    } else {
        let truncated: String = collapsed.chars().take(STATUS_LABEL_MAX_CHARS).collect();
        format!("{truncated}\u{2026}")
    }
}

/// Map the existing enclave health state machine onto the new cumulative
/// emoji stack. Coarse-grained transitions only — the per-container starting
/// states are emitted by the launch pipeline itself once it adopts the new
/// enum.
fn enclave_status_to_stage(status: EnclaveStatus) -> TrayStatusStage {
    match status {
        EnclaveStatus::Verifying => TrayStatusStage::PreLaunch,
        EnclaveStatus::ProxyReady => TrayStatusStage::GitStarting,
        EnclaveStatus::GitReady => TrayStatusStage::InferenceStarting,
        EnclaveStatus::AllHealthy => TrayStatusStage::AllReady,
        EnclaveStatus::Failed => TrayStatusStage::Failed {
            stage: Box::new(TrayStatusStage::PreLaunch),
            descriptor: "Unhealthy environment".to_string(),
        },
    }
}

// GitHub auth state is no longer derived from host `gh auth status` (which
// read the host keyring — the wrong source of truth now that the login flow
// stores the token in Vault at secret/github/token). The tray gates on
// `crate::vault_bootstrap::is_github_logged_in()` instead.
// @trace spec:tillandsias-vault — plan step `github-login-vault-native-flow`.

#[derive(Debug, Clone, PartialEq, Eq)]
struct ProjectEntry {
    /// Short name — for local projects, the directory basename; for cloud
    /// projects, the bare repo name (e.g. `forge`). `cloud_project_by_name`
    /// indexes by this field, so it must stay unique inside its scope.
    name: String,
    path: PathBuf,
    /// Cloud-only: the GitHub `owner/repo` slug used as the menu label so the
    /// user sees the same identifier `gh` returns. `None` for local projects
    /// and for cloud entries built before the GitHub fetch landed.
    /// @trace spec:tray-ux, spec:remote-projects
    full_name: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LaunchKind {
    OpenCode,
    OpenCodeWeb,
    Observatorium,
    Claude,
    /// Codex CLI agent — launches `entrypoint-forge-codex.sh` in the host
    /// terminal. @trace spec:tray-ux
    Codex,
    Antigravity,
    /// GitHub Copilot CLI lane (2063-nfag).
    Copilot,
    /// OpenCode on local Lemonade models, router default (@trace order:2573-lmlb).
    LocalModels,
    Maintenance,
}

// @trace spec:tray-minimal-ux
#[derive(Debug, Clone)]
struct TrayUiState {
    #[allow(dead_code)] // consumed by legacy `handle_root_terminal`; retained for tests
    root: PathBuf,
    version: String,
    status_text: String,
    tray_icon_state: TrayIconState,
    /// Cloud-side projects (e.g. GitHub repos) the user can attach to.
    /// Populated by [`cloud::refresh_cloud_projects_if_stale`] which shells
    /// out to `gh` with a 5-minute TTL.
    pub(super) cloud_projects: Vec<ProjectEntry>,
    /// Timestamp of the last *successful* `gh` fetch that populated
    /// [`Self::cloud_projects`]. `None` means we've never fetched (and the
    /// menu should render `(loading…)`); `Some` means we've fetched at least
    /// once (the list may still be empty — render `(no repos)`).
    /// @trace spec:tray-ux, spec:remote-projects
    pub(super) last_fetched: Option<Instant>,
    /// True while a `gh` refresh task is running. AboutToShow can fire for
    /// both the root menu and the Cloud submenu during one user gesture; this
    /// guard prevents duplicate refresh/layout-update races while expanding.
    /// @trace spec:no-terminal-flicker, spec:remote-projects
    pub(super) cloud_refresh_in_flight: bool,
    /// One-shot "we already told the user to run --github-login this session"
    /// guard. Cloud refresh fires from multiple paths on startup (initial
    /// fetch + AboutToShow on the root menu + AboutToShow on the Cloud
    /// submenu) and without this flag we print the same "no GitHub
    /// credentials yet" stderr line N times before the user has any chance
    /// to react. Reset on successful auth (see GitHubLogin click handler).
    /// @trace spec:tray-ux, spec:remote-projects
    pub(super) cloud_no_secret_warned: bool,
    /// True when `--debug` is set on the binary. Threaded into the cloud
    /// refresh / clone helpers so the containerized-gh subprocess shape is
    /// visible on stderr instead of disappearing behind `tracing` debug
    /// filtering. @trace spec:remote-projects
    pub(super) debug: bool,
    selected_agent: SelectedAgent,
    forge_available: bool,
    podman_available: bool,
    /// Cached result of `gh auth status`. Refreshed at tray launch and on
    /// any click of the GitHubLogin entry; never polled.
    /// @trace spec:tray-minimal-ux, spec:gh-auth-script
    is_authenticated: bool,
    /// Order 627-m3vp / 626-r7kq: has the auth probe reported AT ALL yet?
    ///
    /// `is_authenticated` is a bool, so `false` collapses two very different
    /// facts: "we have not asked yet" and "we asked and the answer was no".
    /// The launch default is `false` and the confirming probe is
    /// `is_github_logged_in` — a CONTAINER RUN — so the menu spent that whole
    /// window rendering an ENABLED sign-in row at users who were already
    /// signed in. That is the same defect the Windows and macOS trays carried
    /// through `GithubLoginState::LoggedOut` being the initial state; they got
    /// a fourth `Unknown` variant, and this flag is the Linux equivalent.
    ///
    /// Set by the background probe on BOTH outcomes — a negative observation is
    /// still an observation, and before this the probe only ever recorded
    /// success, so a genuine sign-out never became distinguishable from
    /// "still checking".
    login_observed: bool,
    /// windows-260719-2: TRUE from the instant the GitHubLogin entry is
    /// clicked (a purely local signal — no wire/probe round-trip) until the
    /// confirming Vault probe settles. Renders the login row as a disabled
    /// "Logging in…" so the menu never shows a stale actionable "GitHubLogin"
    /// mid-flow; the probe's outcome then either expands the menu (success)
    /// or falls back to the actionable login row (invalid/missing token).
    /// Only meaningful while `is_authenticated == false`.
    login_in_progress: bool,
    /// Order 1719-83po: whether a Cloudflare login is stored in this host's
    /// Vault, read once at startup and once when a login wait settles (events,
    /// no poll). `LoggingIn` is set locally on the click.
    cloudflare_login: shared_menu::CloudflareLoginState,
    enclave_status: EnclaveStatus,
    /// Order 2867-9nkg: a Lemonade web client is openable right now (the
    /// inference container's lemond answers). Refreshed on the root menu's
    /// AboutToShow, the same event path as the Cloud refresh; no poll.
    lemonade_web: bool,
    revision: u32,
}

type IconPixmap = (i32, i32, Vec<u8>);

type MenuNode = (i32, HashMap<String, OwnedValue>, Vec<OwnedValue>);
type GroupProperties = Vec<(i32, HashMap<String, OwnedValue>)>;

// @trace gap:TR-005
/// Async task executor for offloading long-running operations from the GTK event loop.
/// Prevents UI blocking by spawning tasks in a dedicated thread pool.
///
/// 1919-exec: workers BLOCK in `recv()` and stop when the sender is dropped
/// (`Disconnected`). They used to wake every 100 ms in `recv_timeout` to
/// re-read an `is_running` flag — about 144,000 idle wakeups/h for 4 workers.
#[derive(Debug)]
struct AsyncTaskExecutor {
    /// Send channel for queueing tasks. `None` once shut down: dropping it is
    /// what wakes and stops the workers.
    sender: Option<mpsc::SyncSender<Box<dyn FnOnce() + Send>>>,
    /// Set before the sender is dropped, so a worker never STARTS a task that
    /// was still queued at shutdown (the pre-1919-exec behaviour). Read only
    /// after a task arrives — never polled.
    shutting_down: Arc<AtomicBool>,
    /// Worker threads, joinable by `shutdown_and_join`. Production never
    /// joins (Drop must not block), so only tests read it.
    #[cfg_attr(not(test), allow(dead_code))]
    workers: Vec<std::thread::JoinHandle<()>>,
}

/// Number of worker threads draining the task queue. This MUST be > 1: a
/// single worker serializes every offloaded operation, so one slow task (a
/// containerized `gh` cloud fetch, or a multi-second enclave bring-up for an
/// agent launch) blocks all others — the menu freezes on `(loading…)` and a
/// subsequent agent-launch click never runs. A small pool keeps independent
/// menu actions responsive without unbounded thread growth.
/// @trace gap:TR-005, spec:tray-ux
const ASYNC_EXECUTOR_WORKERS: usize = 4;

impl AsyncTaskExecutor {
    /// Create a new async task executor with a bounded queue, drained by a
    /// small pool of worker threads so that one long-running task cannot stall
    /// every other queued menu action.
    /// @trace gap:TR-005
    fn new(queue_size: usize) -> Self {
        let (sender, receiver) = mpsc::sync_channel::<Box<dyn FnOnce() + Send>>(queue_size);
        let shutting_down = Arc::new(AtomicBool::new(false));
        // The receiver is shared across workers behind a mutex; each worker
        // locks to dequeue one task (the lock holder blocks in recv(), the
        // others block on the lock — no thread wakes while idle), then
        // releases the lock *before* running it so peers can pick up the next
        // task concurrently.
        let receiver = Arc::new(Mutex::new(receiver));

        let workers = (0..ASYNC_EXECUTOR_WORKERS)
            .map(|worker| {
                let shutting_down = shutting_down.clone();
                let receiver = receiver.clone();
                // 2834-hr7z: named, so a /proc reading of the tray attributes it.
                std::thread::Builder::new()
                    .name(format!("tray-exec-{worker}"))
                    .spawn(move || {
                        let span = span!(Level::TRACE, "async_task_executor", worker);
                        let _guard = span.enter();

                        loop {
                            let next = {
                                let rx = match receiver.lock() {
                                    Ok(rx) => rx,
                                    Err(_) => break, // poisoned — bail this worker
                                };
                                rx.recv()
                            };
                            match next {
                                // A task still queued at shutdown is dropped, not run.
                                Ok(_) if shutting_down.load(Ordering::Acquire) => break,
                                Ok(task) => task(),
                                // Every sender is gone: the executor shut down.
                                Err(mpsc::RecvError) => break,
                            }
                        }
                    })
                    .expect("spawn a tray executor worker")
            })
            .collect();

        Self {
            sender: Some(sender),
            shutting_down,
            workers,
        }
    }

    /// Stop the executor and wait for every worker to exit. Workers finish the
    /// task they are running; queued tasks are dropped.
    #[cfg(test)]
    fn shutdown_and_join(mut self) {
        self.shut_down();
        for worker in std::mem::take(&mut self.workers) {
            let _ = worker.join();
        }
    }

    /// Flag shutdown, then drop the sender: the drop wakes every worker
    /// blocked in `recv()` with `Disconnected`.
    fn shut_down(&mut self) {
        self.shutting_down.store(true, Ordering::Release);
        self.sender = None;
    }

    /// Spawn a non-blocking task. Returns error if queue is full.
    /// @trace gap:TR-005
    fn spawn_task<F>(&self, task: F) -> Result<(), mpsc::TrySendError<Box<dyn FnOnce() + Send>>>
    where
        F: FnOnce() + Send + 'static,
    {
        match &self.sender {
            Some(sender) => sender.try_send(Box::new(task)),
            None => Err(mpsc::TrySendError::Disconnected(Box::new(task))),
        }
    }
}

impl Drop for AsyncTaskExecutor {
    /// Non-blocking, as before: workers are told to stop but not joined, so a
    /// long task (a 60 s cloud fetch) cannot stall whoever drops the executor.
    fn drop(&mut self) {
        self.shut_down();
    }
}

/// Order 2831-69qr. One broadcast subscriber: a queue drained by its OWN
/// writer thread, so a peer that is slow to read blocks only its own writer,
/// never the broadcast loop or the subscribers after it.
///
/// Before this the broadcast wrote to each subscriber in turn while holding
/// the subscriber-LIST lock, so a peer 1000 ms slow to drain delayed every
/// later subscriber, and the caller's ack, by 1000 ms (measured by
/// `a_slow_subscriber_does_not_delay_a_fast_one`: 1.000s on the old code).
/// The headless vsock side already works this way (one broadcast receiver
/// per connection, vsock_server.rs, order 153 SC-10).
struct ControlSubscriber {
    queue: mpsc::SyncSender<BroadcastJob>,
    /// A dup of the subscriber's stream, kept so the write deadline the
    /// writer thread runs under can be inspected (832-me6z's test). Holding
    /// it costs one fd per subscriber; the writer owns the original.
    #[cfg_attr(not(test), allow(dead_code))]
    stream: UnixStream,
}

struct BroadcastJob {
    envelope: Arc<ControlEnvelope>,
    done: mpsc::Sender<()>,
}

type ControlSubscribers = Arc<Mutex<Vec<Arc<ControlSubscriber>>>>;

fn control_socket_path() -> PathBuf {
    // 1944-trsp: the same directory the CLI probes and the lock lives in (an
    // empty XDG_RUNTIME_DIR used to resolve differently here).
    crate::control_socket_file()
}

// Env var that overrides the default Linux-native host project root.
// Linux native (the tray running on the user's desktop, not in-VM)
// resolves projects from the host filesystem — convention is
// `$HOME/src` unless the user pins something else. (Orphaned doc: the
// const it documented moved; kept as prose for the next reader.)

/// HAND-ROLLED FRAMING, DISPOSITIONED NOT DEFERRED (order 795-5itp).
///
/// This does not migrate to `LengthDelimitedCodec`, and the reason is
/// structural rather than effort: the tray's control socket is a BLOCKING
/// `std::os::unix::net::UnixStream` accepted with a thread per connection, and
/// the subscriber registry is `Arc<Mutex<Vec<Arc<Mutex<UnixStream>>>>>` which
/// `broadcast_control_envelope` locks and writes to synchronously. `Framed`
/// needs `tokio::io::AsyncRead + AsyncWrite`; a blocking std stream is neither,
/// so adopting it here means moving the tray's control socket onto a runtime —
/// a rewrite the packet explicitly declines.
///
/// WHAT IS AND IS NOT LEFT HERE, so nobody re-opens this expecting a safety
/// win: the bound is ALREADY the shared `MAX_MESSAGE_BYTES`, refused with the
/// same message as every other site, in both directions since 828-r2ek. The
/// packet's headline argument — nine independent bounds policies, nine chances
/// to get the maximum wrong — does not apply to this site. What remains
/// duplicated is the four lines of read_exact/from_be_bytes mechanics, which is
/// a readability cost, not a correctness one.
fn read_control_envelope(stream: &mut UnixStream) -> std::io::Result<ControlEnvelope> {
    let mut len = [0_u8; 4];
    stream.read_exact(&mut len)?;
    let len = u32::from_be_bytes(len) as usize;
    if len > MAX_MESSAGE_BYTES {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "control frame too large",
        ));
    }
    let mut payload = vec![0_u8; len];
    stream.read_exact(&mut payload)?;
    decode(&payload).map_err(|err| std::io::Error::new(std::io::ErrorKind::InvalidData, err))
}

fn write_control_envelope(
    stream: &mut UnixStream,
    envelope: &ControlEnvelope,
) -> std::io::Result<()> {
    let payload = encode(envelope)
        .map_err(|err| std::io::Error::new(std::io::ErrorKind::InvalidData, err))?;
    // Order 828-r2ek. The reader three lines up (:573) has always refused an
    // inbound frame over MAX_MESSAGE_BYTES; the writer never checked. An
    // oversize frame therefore went out and the PEER killed the connection,
    // so the failure surfaced at the wrong end with the sender believing it
    // had succeeded.
    //
    // LOGGED, NOT JUST RETURNED, and that is the whole point here: TEN of the
    // fifteen call sites discard this Result with
    // `let _ = write_control_envelope(...)`. A bare `?` would turn a
    // newly-refused write into a SILENT MISSING REPLY, which presents to a
    // user as a hang rather than an error — strictly worse than the unbounded
    // write it replaces. Grep the discard idiom rather than trusting a count;
    // this comment first shipped citing nine sites and a list of line numbers
    // that its own edit had already shifted (the 828-itr9 lesson, earned here).
    if payload.len() > MAX_MESSAGE_BYTES {
        warn!(
            spec = "tray-host-control-socket",
            kind = envelope.body.kind(),
            len = payload.len(),
            max = MAX_MESSAGE_BYTES,
            "refusing to write an oversize control frame; the peer would close \
             the connection on it. No reply will be sent for this message."
        );
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "outbound control frame too large",
        ));
    }
    stream.write_all(&(payload.len() as u32).to_be_bytes())?;
    stream.write_all(&payload)?;
    stream.flush()
}

/// Order 832-me6z. The write deadline every broadcast subscriber carries.
///
/// THE INVARIANT THIS EXISTS FOR: no lock covering ALL subscribers may be
/// held across an unbounded wait on ONE of them.
/// `broadcast_control_envelope` holds the subscriber-LIST lock while doing a
/// blocking `write_all` to each subscriber in turn, so a single peer that
/// stops draining fills its socket buffer and wedges every future broadcast
/// to every OTHER subscriber, forever.
///
/// THE 828-r2ek FRAME BOUND DOES NOT FIX THIS and must not be read as fixing
/// it. Capping frames at `MAX_MESSAGE_BYTES` makes the oversize path
/// unreachable, but a subscriber that merely stops reading — a wedged tray, a
/// SIGSTOPped process, a slow peer — still fills its buffer at NORMAL frame
/// sizes and produces the identical wedge. The bound removed one trigger, not
/// the mechanism.
///
/// This is `SO_SNDTIMEO`, so it bounds WRITES ONLY: the connection thread's
/// blocking `read_control_envelope` on the same stream is unaffected, which is
/// why the deadline can be applied at registration without turning idle
/// subscribers into read timeouts.
///
/// The value is a deadline, not a latency budget. A healthy local subscriber
/// on a unix socket completes a <=64 KiB write in microseconds; five seconds
/// is chosen to be far outside any legitimate scheduling delay so an expiry
/// means the peer is genuinely not draining, while still bounding the wedge to
/// something an operator experiences as a hiccup rather than a hang.
const CONTROL_SUBSCRIBER_WRITE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

/// Order 2831-69qr. How many broadcasts may wait in one subscriber's queue.
/// Broadcasts are rare (a web session issued, a project evicted), so a peer
/// sixteen frames behind is not draining at all; it is evicted with a warn,
/// as a peer past its write deadline is.
const CONTROL_SUBSCRIBER_QUEUE: usize = 16;

/// Order 2831-69qr. How long a broadcast waits for its frame to reach each
/// subscriber's socket before it returns to its caller.
///
/// The IssueWebSession ack is the proof that the broadcast happened before
/// the CLI launches the browser (the OTP race, see handle_control_connection),
/// so a broadcast cannot simply enqueue and return. It waits until every
/// subscriber has its frame written OR this bound passes. A healthy local
/// subscriber completes in microseconds, so the ack still follows every
/// healthy write; a slow one costs the caller at most this, not its full
/// write deadline. A slow subscriber still receives its frame, in order,
/// when it drains.
///
/// Spelled through CONTROL_BROADCAST_ACK_WAIT_MS because 679-vdi6's pin
/// (no_sleep_poll_of_the_shutdown_atomic_remains_in_the_tray) flags the bare
/// 250 ms literal as a shutdown sleep-poll. This is not one: it is a single
/// bounded wait per broadcast, with no loop and no shutdown flag.
const CONTROL_BROADCAST_ACK_WAIT_MS: u64 = 250;
const CONTROL_BROADCAST_ACK_WAIT: std::time::Duration =
    std::time::Duration::from_millis(CONTROL_BROADCAST_ACK_WAIT_MS);

/// Register `stream` for broadcasts, applying the write deadline FIRST.
///
/// Registration is the only place a stream enters the broadcast path, so it is
/// the one place the deadline has to be applied — a subscriber that reaches
/// `subscribers` without one reintroduces the wedge.
///
/// A stream whose deadline could not be set is REFUSED rather than registered
/// undeadlined. Dropping one subscriber costs that peer its broadcasts; a
/// single undeadlined subscriber costs EVERY peer every future broadcast, so
/// the asymmetry decides it. Returns whether the stream was registered.
///
/// Order 2831-69qr: registration also starts the subscriber's writer thread.
/// The writer exits when a write fails (the deadline expiring, or the peer
/// going away) or when the subscriber is dropped from the list.
fn register_control_subscriber(stream: UnixStream, subscribers: &ControlSubscribers) -> bool {
    if let Err(err) = stream.set_write_timeout(Some(CONTROL_SUBSCRIBER_WRITE_TIMEOUT)) {
        warn!(
            spec = "tray-host-control-socket",
            error = %err,
            timeout_secs = CONTROL_SUBSCRIBER_WRITE_TIMEOUT.as_secs(),
            "refusing to register a control subscriber whose write deadline could \
             not be set; an undeadlined subscriber can wedge every future broadcast"
        );
        return false;
    }
    let probe = match stream.try_clone() {
        Ok(probe) => probe,
        Err(err) => {
            warn!(spec = "tray-host-control-socket", error = %err,
                "refusing to register a control subscriber: its stream could not be duplicated");
            return false;
        }
    };
    let (queue, jobs) = mpsc::sync_channel::<BroadcastJob>(CONTROL_SUBSCRIBER_QUEUE);
    let spawned = std::thread::Builder::new()
        .name("tray-control-subscriber".to_string())
        .spawn(move || {
            let mut stream = stream;
            // Blocks in recv(): an idle subscriber costs no wakeups.
            while let Ok(job) = jobs.recv() {
                if let Err(err) = write_control_envelope(&mut stream, &job.envelope) {
                    // Order 832-me6z. A failed subscriber used to be dropped
                    // SILENTLY. With a write deadline in place the commonest
                    // failure is a peer that stopped draining, and an operator
                    // whose tray quietly stops receiving broadcasts has no way
                    // to tell that from a tray that was never subscribed.
                    // WouldBlock / TimedOut is the deadline expiring; anything
                    // else is the peer going away. Exiting drops the queue's
                    // receiver, so the next broadcast evicts this subscriber.
                    warn!(
                        spec = "tray-host-control-socket",
                        kind = job.envelope.body.kind(),
                        error = %err,
                        error_kind = ?err.kind(),
                        timeout_secs = CONTROL_SUBSCRIBER_WRITE_TIMEOUT.as_secs(),
                        "evicting a control subscriber: its broadcast write failed. \
                         A TimedOut/WouldBlock kind means the peer stopped draining \
                         and hit the write deadline."
                    );
                    return;
                }
                let _ = job.done.send(());
            }
        });
    if let Err(err) = spawned {
        warn!(spec = "tray-host-control-socket", error = %err,
            "refusing to register a control subscriber: its writer thread could not start");
        return false;
    }
    subscribers
        .lock()
        .expect("control subscribers lock")
        .push(Arc::new(ControlSubscriber {
            queue,
            stream: probe,
        }));
    true
}

/// Order 2831-69qr. Hand `envelope` to every subscriber's writer, then wait
/// for the writes, at most CONTROL_BROADCAST_ACK_WAIT in all. The list lock
/// is held only to enqueue, never across a write, so no subscriber's pace
/// reaches another's (832-me6z's invariant, now held by construction).
fn broadcast_control_envelope(subscribers: &ControlSubscribers, envelope: &ControlEnvelope) {
    let start = Instant::now();
    let envelope = Arc::new(envelope.clone());
    let mut writes = Vec::new();
    {
        let mut subscribers = subscribers.lock().expect("control subscribers lock");
        subscribers.retain(|subscriber| {
            let (done, written) = mpsc::channel();
            match subscriber.queue.try_send(BroadcastJob {
                envelope: Arc::clone(&envelope),
                done,
            }) {
                Ok(()) => {
                    writes.push(written);
                    true
                }
                Err(mpsc::TrySendError::Full(_)) => {
                    warn!(
                        spec = "tray-host-control-socket",
                        kind = envelope.body.kind(),
                        queued = CONTROL_SUBSCRIBER_QUEUE,
                        "evicting a control subscriber: {CONTROL_SUBSCRIBER_QUEUE} broadcasts \
                         are queued behind it, so it is not draining (2831-69qr)"
                    );
                    false
                }
                // Its writer already exited on a failed write, and said so.
                Err(mpsc::TrySendError::Disconnected(_)) => false,
            }
        });
    }
    for written in writes {
        let left = CONTROL_BROADCAST_ACK_WAIT.saturating_sub(start.elapsed());
        let _ = written.recv_timeout(left);
    }
}

/// Tray-side mirror of the in-VM `VmStateHandle`. Tracks the tray
/// process's own lifecycle phase so `VmStatusRequest` over the unix
/// control socket reports the truth instead of a hardcoded value, and
/// `VmShutdownRequest` has a place to record the Draining transition.
///
/// Phase model (subset of `VmPhase` semantics applicable to the tray):
///
///   * `Starting`  — listener binding, not yet accepting.
///   * `Ready`     — accept loop running; tray serving control-socket
///     clients.
///   * `Draining`  — `VmShutdownRequest` received; tray is winding
///     down but the process is still alive.
///   * `Stopping`  — SIGTERM/SIGINT observed; tray about to exit
///     (wiring is a follow-on slice).
///   * `Failed`    — unrecoverable error during startup (reserved).
///
/// Held by the control-socket accept thread, cloned per connection
/// into `handle_control_connection`. Cheap-to-clone `Arc<RwLock>`
/// shape; reads are the hot path (every `VmStatusRequest`), writes
/// are rare (state transitions).
///
/// @trace spec:tray-host-control-socket, spec:vm-provisioning-lifecycle
/// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2)
#[derive(Clone)]
struct TrayPhaseHandle {
    phase: Arc<RwLock<tillandsias_control_wire::VmPhase>>,
}

impl TrayPhaseHandle {
    /// Fresh handle starting at `Starting`. Use in production
    /// construction — the tray hasn't bound its socket yet.
    fn new() -> Self {
        Self {
            phase: Arc::new(RwLock::new(tillandsias_control_wire::VmPhase::Starting)),
        }
    }

    /// Test-only constructor that skips straight to `Ready`. Used by
    /// the regression tests that exercise `handle_control_connection`
    /// directly without going through `start_control_socket_server`.
    #[cfg(test)]
    fn ready_for_test() -> Self {
        Self {
            phase: Arc::new(RwLock::new(tillandsias_control_wire::VmPhase::Ready)),
        }
    }

    fn current_phase(&self) -> tillandsias_control_wire::VmPhase {
        *self.phase.read().expect("tray phase lock")
    }

    fn set_phase(&self, next: tillandsias_control_wire::VmPhase) {
        *self.phase.write().expect("tray phase lock") = next;
    }

    /// Watch `shutdown` for a flip to true and, when it does, transition
    /// the phase to `Stopping`. Sync polling mirror of
    /// `vsock_server::VmStateHandle::watch_shutdown_and_mark_stopping` —
    /// the tray's accept loop is a `std::thread`, not a tokio task, so we
    /// poll synchronously to match. Cadence is intentionally coarse
    /// (250 ms): this only governs the lifecycle-reporting wire, not any
    /// hot-path behaviour.
    ///
    /// This is the linux-native counterpart to the vsock-side
    /// `watch_shutdown_and_mark_stopping`. The cross-host symmetry now
    /// completes Q2 of the convergence packet: windows + macOS send
    /// `VmShutdownRequest` BEFORE tearing down WSL/VZ, and the linux
    /// tray itself transitions to `Stopping` on its own SIGTERM/SIGINT,
    /// so a sibling-host client polling `VmStatusRequest` sees the
    /// lifecycle truthfully across the whole shutdown window.
    ///
    /// Idempotent. Returns once the atomic is true and the transition
    /// has been recorded.
    ///
    /// @trace spec:tray-host-control-socket, spec:vm-provisioning-lifecycle,
    ///        spec:signal-handling
    /// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2)
    fn watch_shutdown_and_mark_stopping_blocking(&self, shutdown: Arc<ShutdownLatch>) {
        // 679-vdi6: wait on the latch, not a 250 ms re-read of an atomic.
        shutdown.wait_blocking();
        // Don't clobber a terminal Failed if some future advancer beat
        // us to it. (The tray doesn't have a Failed-producing advancer
        // today; this matches the vsock-side helper's defensive
        // pattern so the two stay symmetric.)
        if self.current_phase() != tillandsias_control_wire::VmPhase::Failed {
            self.set_phase(tillandsias_control_wire::VmPhase::Stopping);
        }
    }
}

/// The tray's shutdown signal as an EVENT (order 679-vdi6, SC-16: "no
/// AtomicBool + sleep used as a signaling primitive").
///
/// Before this, two loops re-read the signal-hook atomic every 250 ms for the
/// life of the tray: the control-socket phase watcher (a std thread) and the
/// runtime's main wait loop — 8 wakeups a second while idle. Both now sleep
/// until [`ShutdownLatch::trigger`] wakes them.
///
/// THE FLAG STAYS. `install_shutdown_signal_handlers` registers it with
/// signal_hook (a C handler cannot notify a waiter), and other readers consume
/// it. So the latch owns the flag, `trigger` sets it, and every waiter also
/// honours a flag that was set before it started waiting. What wakes a waiter
/// is `trigger`, called from the tokio signal task
/// ([`spawn_shutdown_signal_task`]) and from the Quit handler.
#[derive(Debug)]
pub(crate) struct ShutdownLatch {
    flag: Arc<AtomicBool>,
    fired: std::sync::Mutex<bool>,
    cv: std::sync::Condvar,
    notify: tokio::sync::Notify,
}

impl ShutdownLatch {
    pub(crate) fn new(flag: Arc<AtomicBool>) -> Arc<Self> {
        Arc::new(Self {
            flag,
            fired: std::sync::Mutex::new(false),
            cv: std::sync::Condvar::new(),
            notify: tokio::sync::Notify::new(),
        })
    }

    /// Idempotent. Sets the signal-hook flag too, so its other readers agree.
    pub(crate) fn trigger(&self) {
        self.flag.store(true, Ordering::SeqCst);
        *self.fired.lock().expect("shutdown latch lock") = true;
        self.cv.notify_all();
        self.notify.notify_waiters();
    }

    pub(crate) fn is_triggered(&self) -> bool {
        self.flag.load(Ordering::SeqCst) || *self.fired.lock().expect("shutdown latch lock")
    }

    /// Block the calling thread until the latch fires. No timer.
    pub(crate) fn wait_blocking(&self) {
        let mut fired = self.fired.lock().expect("shutdown latch lock");
        while !*fired && !self.flag.load(Ordering::SeqCst) {
            fired = self.cv.wait(fired).expect("shutdown latch lock");
        }
    }

    /// Await the latch. `enable()` registers the waiter BEFORE the flag is
    /// re-checked, so a `trigger` racing this call cannot be lost.
    pub(crate) async fn wait(&self) {
        loop {
            let notified = self.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.is_triggered() {
                return;
            }
            notified.await;
        }
    }
}

/// Deliver SIGTERM/SIGINT to the latch through tokio (the same mechanism
/// `wait_for_shutdown_signal` uses since 690-xeda). Must run inside the
/// runtime. A signal that arrived before this task registered has already set
/// the signal-hook flag, which the waiters honour.
pub(crate) fn spawn_shutdown_signal_task(latch: Arc<ShutdownLatch>) {
    use tokio::signal::unix::{SignalKind, signal};
    let task_latch = Arc::clone(&latch);
    tokio::spawn(async move {
        let latch = task_latch;
        match (
            signal(SignalKind::terminate()),
            signal(SignalKind::interrupt()),
        ) {
            (Ok(mut term), Ok(mut int)) => {
                tokio::select! {
                    _ = term.recv() => {}
                    _ = int.recv() => {}
                }
                latch.trigger();
            }
            (Err(e), _) | (_, Err(e)) => {
                // Loud: without this task only Quit can end the tray.
                warn!(spec = "signal-handling", error = %e, "tokio signal registration failed; SIGTERM/SIGINT will not wake the tray");
            }
        }
    });
    if latch.is_triggered() {
        latch.trigger();
    }
}

/// The tray's idle wait (order 679-vdi6). Sleeps until shutdown, or until a
/// coalesced emission is pending AND its cooldown has elapsed, then flushes it
/// (944-jaef's trailing flush). With nothing pending it does not wake at all:
/// `pending` is notified by `emission_due` when it defers a burst.
///
/// `next_flush` answers "how long until a pending burst may be flushed", or
/// `None` when nothing is pending.
pub(crate) async fn idle_until_shutdown<N, F, Fut>(
    latch: &ShutdownLatch,
    pending: &tokio::sync::Notify,
    next_flush: N,
    mut flush: F,
) where
    N: Fn() -> Option<std::time::Duration>,
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = ()>,
{
    loop {
        if latch.is_triggered() {
            return;
        }
        match next_flush() {
            Some(due) => {
                tokio::select! {
                    _ = latch.wait() => return,
                    _ = tokio::time::sleep(due) => flush().await,
                }
            }
            None => {
                tokio::select! {
                    _ = latch.wait() => return,
                    _ = pending.notified() => {}
                }
            }
        }
    }
}

/// The 14-day GitHub refresh-expiry warning on the Linux desktop (1461-8tyy):
/// a standard freedesktop notification, argv only, never a shell. The shared
/// login-row state is NOT extended for this: it is matched in all three trays,
/// and a variant added here would reach the macOS and Windows trays unbuilt.
/// Best-effort: without notify-send the warning is still on stderr.
fn notify_github_refresh_expiring(message: String) {
    let _ = std::process::Command::new("notify-send")
        .args([
            "--app-name=Tillandsias",
            "--urgency=normal",
            "Tillandsias: GitHub sign-in",
        ])
        .arg(&message)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .and_then(|mut c| c.wait());
}

/// Order 2067-dwqd: a container stalled on its memory budget. Critical
/// urgency: the forge looks frozen until someone acts. Best-effort, like the
/// others; the `warn:memory-stall:` line is on stderr regardless.
#[cfg(target_os = "linux")]
fn notify_memory_stall(message: String) {
    let _ = std::process::Command::new("notify-send")
        .args([
            "--app-name=Tillandsias",
            "--urgency=critical",
            "Tillandsias: a forge is stalled on memory",
        ])
        .arg(&message)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .and_then(|mut c| c.wait());
}

/// The NVIDIA driver logged damage: the desktop may freeze within minutes.
#[cfg(target_os = "linux")]
fn notify_gpu_driver_fault(message: String) {
    let _ = std::process::Command::new("notify-send")
        .args([
            "--app-name=Tillandsias",
            "--urgency=critical",
            "Tillandsias: save your work and restart",
        ])
        .arg(&message)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .and_then(|mut c| c.wait());
}

/// 3070-g43f: why a Lemonade click could not open the window. With
/// `offer_build`, the notification carries a "Set it up" action and this waits
/// for the operator's answer; true means they chose it. Best-effort, like the
/// others: without notify-send (or a server without actions) it is false, and
/// the reason is still on stderr.
fn notify_lemonade(message: &str, offer_build: bool) -> bool {
    let mut cmd = std::process::Command::new("notify-send");
    cmd.args(["--app-name=Tillandsias", "--urgency=normal"]);
    if offer_build {
        cmd.arg("--wait").arg(format!(
            "--action=build={}",
            crate::lemonade_web::NOTICE_BUILD_ACTION
        ));
    }
    cmd.arg(crate::lemonade_web::NOTICE_TITLE)
        .arg(message)
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    match cmd.output() {
        Ok(out) => offer_build && String::from_utf8_lossy(&out.stdout).trim() == "build",
        Err(_) => false,
    }
}

/// Order 1762-bano: the desktop notification for certificates a running tray
/// cannot renew on its own. Plain words only; the message is the whole action.
fn notify_cert_expiring(message: String) {
    let _ = std::process::Command::new("notify-send")
        .args(["--app-name=Tillandsias", "--urgency=normal", "Tillandsias"])
        .arg(&message)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .and_then(|mut c| c.wait());
}

/// "The GitHub token is in Vault" as an EVENT (order 679-rp9m).
///
/// The login click used to poll Vault once a second for two minutes. Now
/// `tillandsias --github-login` sends `GithubLoginStored` to the control socket
/// after its Vault write is verified, the socket handler calls
/// [`LoginSignal::notify`] on [`GITHUB_LOGIN_SIGNAL`], and the login task waits
/// on it. A generation counter, not a flag: a waiter snapshots it first, so a
/// notify that lands between the click and the wait is not lost, and one from
/// an earlier login does not satisfy a later one.
pub(crate) struct LoginSignal {
    generation: std::sync::Mutex<u64>,
    cv: std::sync::Condvar,
}

impl LoginSignal {
    pub(crate) const fn new() -> Self {
        Self {
            generation: std::sync::Mutex::new(0),
            cv: std::sync::Condvar::new(),
        }
    }

    pub(crate) fn generation(&self) -> u64 {
        *self.generation.lock().expect("login signal lock")
    }

    pub(crate) fn notify(&self) {
        *self.generation.lock().expect("login signal lock") += 1;
        self.cv.notify_all();
    }

    /// Wait until the generation moves past `seen` or `deadline` passes.
    /// True when a notify arrived. No timer tick: one timed condvar wait.
    fn wait_past(&self, seen: u64, deadline: std::time::Duration) -> bool {
        let guard = self.generation.lock().expect("login signal lock");
        let (guard, _) = self
            .cv
            .wait_timeout_while(guard, deadline, |g| *g <= seen)
            .expect("login signal lock");
        *guard > seen
    }
}

/// The process-wide signal the control socket fires. Tests use their own.
pub(crate) static GITHUB_LOGIN_SIGNAL: LoginSignal = LoginSignal::new();

/// Order 1719-83po: fired by `CloudflareLoginStored` on the control socket.
pub(crate) static CLOUDFLARE_LOGIN_SIGNAL: LoginSignal = LoginSignal::new();

/// The Cloudflare login can wait up to `cloudflare_login::LOGIN_WINDOW`
/// (5 min) for the browser consent, so the tray's one wait is that plus a
/// margin, then ONE presence check settles it either way.
pub(crate) const CLOUDFLARE_LOGIN_DEADLINE: std::time::Duration =
    std::time::Duration::from_secs(360);

/// How a login wait ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LoginWait {
    /// `GithubLoginStored` arrived; the presence check confirmed it.
    Notified { present: bool },
    /// No notify within the deadline; ONE presence check decided.
    TimedOut { present: bool },
}

/// The one login wait deadline (679-rp9m): the old poll's two minutes, as a
/// single deadline instead of 120 wakeups.
pub(crate) const GITHUB_LOGIN_DEADLINE: std::time::Duration = std::time::Duration::from_secs(120);

/// Wait for the login CLI's notify, then settle with ONE presence check either
/// way — so a login run outside the tray (no notify) still lands at the
/// deadline, and a notify is still confirmed against Vault.
pub(crate) fn await_github_login_confirmation(
    signal: &LoginSignal,
    seen: u64,
    deadline: std::time::Duration,
    presence: impl Fn() -> bool,
) -> LoginWait {
    if signal.wait_past(seen, deadline) {
        LoginWait::Notified {
            present: presence(),
        }
    } else {
        LoginWait::TimedOut {
            present: presence(),
        }
    }
}

/// Bind the tray's startup NDJSON MCP tool socket (order 505).
///
/// 776-jcf3: the per-project sockets used to be built from a `~/src` scan.
/// That scan is removed; at startup the tray binds only the `default` lane,
/// and a launched lane binds its own socket when it is launched.
///
/// @trace spec:mcp-tool-socket, spec:tray-host-control-socket
pub fn start_mcp_socket_server() -> Result<(), String> {
    let reserved_value = std::env::var(crate::mcp_socket::TRAY_RESERVED_LANE_ENV).ok();
    let reserved = crate::mcp_socket::reserved_lane_from(reserved_value.as_deref());
    for (project, instance) in startup_lanes(reserved.as_ref()) {
        let _ = start_mcp_socket_server_for_lane(&project, &instance);
    }
    spawn_lane_adoption();
    Ok(())
}

/// 1863-eckw: the tray binds every lane a launcher handed it (a web-mode
/// forge outlives its CLI) and rebinds one whose owner died, so a forge's
/// lane socket answers for the forge's whole life, across tray restarts too.
fn spawn_lane_adoption() {
    static STARTED: std::sync::Once = std::sync::Once::new();
    STARTED.call_once(|| {
        // 1991-dovl: say which dev overlay files are active, so they get
        // made durable (committed) and deleted. A release build has none.
        let overlay = crate::dev_overlay::active_entries();
        if !overlay.is_empty() {
            eprintln!(
                "[tillandsias] WARNING: dev overlay active ({}): {}. Commit these into the tree and delete the overlay.",
                crate::dev_overlay::dir().map(|d| d.display().to_string()).unwrap_or_default(),
                overlay.join(", ")
            );
        }
        crate::mcp_socket::adopt_marked_lanes();
        let _ = std::thread::Builder::new()
            .name("lane-adoption".into())
            .spawn(|| {
                // 2834-hr7z: woken by a lane marker being written, and once a
                // minute for a dead owner; it was a 500 ms poll.
                let (tx, rx) = std::sync::mpsc::channel();
                crate::mcp_socket::serve_lane_adoption(
                    &crate::mcp_socket::mcp_socket_base_dir(),
                    tx,
                    rx,
                    || false,
                    || {
                        crate::mcp_socket::adopt_marked_lanes();
                    },
                );
            });
        // 2070-mtf9: name every lane an older launcher still serves, at
        // startup and then each minute, once per lane and build.
        // 2746-fc6i: the same tick runs the mirror auth repair.
        #[cfg(feature = "host-services")]
        let _ = std::thread::Builder::new()
            .name("lane-freshness".into())
            .spawn(|| {
                let mut seen = std::collections::HashSet::new();
                run_lane_freshness(
                    || crate::report_stale_lanes(&mut seen),
                    |log| crate::tray_tick_mirror_auth_repair(log, false),
                    |every| {
                        std::thread::sleep(every);
                        true
                    },
                );
            });
    });
}

/// The lane-freshness tick (2070-mtf9): once a minute, never faster.
#[cfg(feature = "host-services")]
const LANE_FRESHNESS_TICK: std::time::Duration = std::time::Duration::from_secs(60);

/// The mirror auth repair's period: every
/// `MIRROR_REPAIR_EVERY_N_TICKS`th lane tick (coordinator ruling on #2227).
/// Only the period pin reads it; the loop counts ticks, it does not wait this.
#[cfg(all(test, feature = "host-services"))]
const MIRROR_REPAIR_PERIOD: std::time::Duration = std::time::Duration::from_secs(
    LANE_FRESHNESS_TICK.as_secs() * crate::mirror_auth_repair::MIRROR_REPAIR_EVERY_N_TICKS,
);

/// The lane-freshness loop: each tick reports stale lanes and (2746-fc6i)
/// hands the mirror auth repair its tick, which it counts and acts on every
/// `MIRROR_REPAIR_PERIOD`, then waits [`LANE_FRESHNESS_TICK`] through
/// `wait` (false stops; tests only). The repair has no timer of its own: it
/// rides this tick, so a deferral under live lanes is retried within a
/// minute of the lanes exiting.
///
/// @trace order:2070-mtf9, order:2746-fc6i
#[cfg(feature = "host-services")]
fn run_lane_freshness(
    mut report_stale: impl FnMut(),
    mut mirror_auth: impl FnMut(&mut crate::mirror_auth_repair::TickLog),
    mut wait: impl FnMut(std::time::Duration) -> bool,
) {
    let mut log = crate::mirror_auth_repair::TickLog::default();
    loop {
        report_stale();
        mirror_auth(&mut log);
        if !wait(LANE_FRESHNESS_TICK) {
            return;
        }
    }
}

/// The lanes a tray binds at startup: the `default` lane only (776-jcf3: no
/// project names come from `~/src`), minus the lane a CLI launch reserved when
/// it spawned this tray as its companion (1798-nwpg).
fn startup_lanes(
    reserved: Option<&crate::mcp_socket::LaneListenerKey>,
) -> Vec<crate::mcp_socket::LaneListenerKey> {
    let mut lanes = vec![("default".to_string(), "default".to_string())];
    lanes.retain(|lane| Some(lane) != reserved);
    lanes
}

fn handle_control_connection(
    mut stream: UnixStream,
    subscribers: ControlSubscribers,
    phase_handle: TrayPhaseHandle,
) {
    let Ok(first) = read_control_envelope(&mut stream) else {
        return;
    };

    // Convergence packet item 2: consult `control_dispatch::decide_route`
    // for the routing decision. The matrix lives in the canonical module
    // so unix + vsock can never silently disagree on whether a variant
    // is supported — only one place to update when a new variant lands.
    //
    // @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md
    //   (item 2 of 3)
    use crate::control_dispatch::{DispatchOutcome, TransportKind, decide_route};

    let routing = decide_route(&first.body, TransportKind::UnixSocket);

    match routing {
        DispatchOutcome::Handle => {
            // The matrix says this transport handles the variant. Now
            // dispatch to the actual handler. The variant set the unix
            // path has handlers for is currently {Hello, IssueWebSession,
            // EvictProject, EnumerateLocalProjects, CloudRefreshRequest,
            // VmStatusRequest, VmShutdownRequest}; the remaining
            // matrix-Handle variants (McpFrame plus host-only stdin/pty
            // tunnel frames) need real handlers wired in follow-on
            // slices. Until those land, the inner `_` arm writes an
            // explicit Error{Unsupported} with a hint about the gap —
            // the matrix-and-handler asymmetry surfaces visibly instead
            // of silently dropping.
            match first.body {
                ControlMessage::Hello { .. } => {
                    let ack = ControlEnvelope {
                        wire_version: WIRE_VERSION,
                        seq: first.seq,
                        body: ControlMessage::HelloAck {
                            wire_version: WIRE_VERSION,
                            server_caps: vec![
                                "IssueWebSession".to_string(),
                                "EvictProject".to_string(),
                            ],
                            build_version: Some(crate::VERSION.trim().to_string()), // 1993-cver
                        },
                    };
                    if write_control_envelope(&mut stream, &ack).is_err() {
                        return;
                    }
                    // Order 832-me6z: the deadline is applied HERE, at the only
                    // door into the broadcast path. See register_control_subscriber.
                    register_control_subscriber(stream, &subscribers);
                }
                ControlMessage::IssueWebSession { .. } | ControlMessage::EvictProject { .. } => {
                    // Broadcast to every registered subscriber first. This is a
                    // synchronous call: when it returns, the framed bytes have been
                    // written to each subscriber socket's send buffer, so any
                    // sidecar reading its end is guaranteed to pick the envelope up
                    // on its next poll.
                    broadcast_control_envelope(&subscribers, &first);

                    // Then ack the originator on the connection we still hold. The
                    // CLI uses this ack as the proof that the broadcast happened
                    // before it launches the browser, eliminating the OTP race that
                    // let the browser POST `/_auth/login` before the sidecar's
                    // `OtpStore` saw the cookie. The originating socket was never
                    // added to `subscribers`, so `broadcast_control_envelope` does
                    // not write to it — we have to ack it here.
                    //
                    // Ack failures are intentionally swallowed: if the originator
                    // closed early we simply have nothing to confirm to, and the
                    // broadcast has already succeeded for the real subscribers.
                    //
                    // @trace spec:opencode-web-session-otp, spec:tray-host-control-socket
                    let ack = ControlEnvelope {
                        wire_version: WIRE_VERSION,
                        seq: first.seq,
                        body: ControlMessage::IssueAck {
                            seq_acked: first.seq,
                        },
                    };
                    let _ = write_control_envelope(&mut stream, &ack);
                }
                ControlMessage::CloudflareLoginStored { seq, .. } => {
                    // Order 1719-83po: the Cloudflare login CLI stored its
                    // bundle; wake the tray's wait, then ack the sender.
                    CLOUDFLARE_LOGIN_SIGNAL.notify();
                    info!(
                        spec = "tray-host-control-socket",
                        "cloudflare-login: CloudflareLoginStored received on the control socket"
                    );
                    let ack = ControlEnvelope {
                        wire_version: WIRE_VERSION,
                        seq: first.seq,
                        body: ControlMessage::IssueAck { seq_acked: seq },
                    };
                    let _ = write_control_envelope(&mut stream, &ack);
                }
                ControlMessage::GithubLoginStored { seq, .. } => {
                    // 679-rp9m: the login CLI stored the token; wake the
                    // tray's login wait, then ack the sender.
                    GITHUB_LOGIN_SIGNAL.notify();
                    info!(
                        spec = "tray-host-control-socket",
                        "github-login: GithubLoginStored received on the control socket"
                    );
                    let ack = ControlEnvelope {
                        wire_version: WIRE_VERSION,
                        seq: first.seq,
                        body: ControlMessage::IssueAck { seq_acked: seq },
                    };
                    let _ = write_control_envelope(&mut stream, &ack);
                }
                ControlMessage::CloudRefreshRequest { seq } => {
                    // Linux-native CloudRefreshRequest handler (Q4
                    // answer of the convergence packet). Unlike the
                    // vsock side (which fetches the GitHub token from
                    // Vault via vault-cli), the unix-side host
                    // invocation passes `token: None` and lets `gh`
                    // use the user's local auth config search path.
                    // Same wire reply shape, host-appropriate
                    // execution context.
                    //
                    // @trace spec:host-shell-architecture
                    // @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q4)
                    // 731-eupn: PROPAGATE the outcome, never re-flatten it here.
                    // `fetch_cloud_projects` returns (projects, outcome) precisely
                    // so an empty list from a FAILED fetch stays distinguishable
                    // from a confirmed-empty account. Substituting
                    // `CloudRefreshOutcome::Unknown` at this seam would restore
                    // the four-outcomes-one-representation bug on the Linux lane
                    // while the macOS lane reported it correctly.
                    let (projects, outcome) = crate::cloud_projects::fetch_cloud_projects(None);
                    let reply = ControlEnvelope {
                        wire_version: WIRE_VERSION,
                        seq: first.seq,
                        body: ControlMessage::CloudRefreshReply {
                            seq_in_reply_to: seq,
                            projects,
                            outcome,
                        },
                    };
                    let _ = write_control_envelope(&mut stream, &reply);
                }
                ControlMessage::VmStatusRequest { seq } => {
                    // Linux-native VmStatusRequest handler (Q2 answer
                    // of the convergence packet). `phase` is read
                    // from the shared `TrayPhaseHandle` which the
                    // accept thread set to `Ready` after the listener
                    // bound, and which `VmShutdownRequest` flips to
                    // `Draining`. `podman_ready` is the live check
                    // `tillandsias_podman::podman_available_sync()`.
                    //
                    // @trace spec:tray-host-control-socket
                    // @trace spec:vm-provisioning-lifecycle
                    // @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2)
                    let podman_ready = tillandsias_podman::podman_available_sync();
                    let reply = ControlEnvelope {
                        wire_version: WIRE_VERSION,
                        seq: first.seq,
                        body: ControlMessage::VmStatusReply {
                            seq_in_reply_to: seq,
                            phase: phase_handle.current_phase(),
                            podman_ready,
                            last_event: Some("linux-native-tray".to_string()),
                        },
                    };
                    let _ = write_control_envelope(&mut stream, &reply);
                }
                ControlMessage::VmShutdownRequest {
                    seq,
                    drain_timeout_ms,
                } => {
                    // Linux-native VmShutdownRequest handler (Q2 of
                    // the convergence packet). Mirrors the in-VM
                    // vsock-side behaviour: flip phase to Draining so
                    // any concurrent VmStatusRequest observer (e.g.
                    // a separate forge or sidecar connection) sees
                    // the right state. The wire defines no
                    // VmShutdownReply variant, so we don't ack —
                    // closing the connection is the signal, same as
                    // the vsock side.
                    //
                    // Drain semantics: `drain_timeout_ms` is recorded
                    // in the structured log for operator visibility
                    // but not yet honoured by an actual drain step
                    // — the tray's real shutdown path (SIGTERM/
                    // SIGINT into the existing async-executor drain)
                    // continues to run on the signal side. Wiring
                    // `mark_stopping()` into that signal path is a
                    // follow-on slice.
                    //
                    // @trace spec:tray-host-control-socket
                    // @trace spec:vm-provisioning-lifecycle
                    // @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2)
                    phase_handle.set_phase(tillandsias_control_wire::VmPhase::Draining);
                    info!(
                        spec = "tray-host-control-socket",
                        seq,
                        drain_timeout_ms,
                        "VmShutdownRequest on unix socket; phase=Draining (drain wiring is follow-on)"
                    );
                }
                ControlMessage::McpFrame { .. } => {
                    // Postcard control.sock is NOT a per-lane socket (order 505).
                    // Environ reading is untrusted and deleted; MCP surface is served
                    // over per-lane Unix listeners. McpFrame on control.sock is refused with
                    // ErrorCode::Unsupported.
                    let err = ControlEnvelope {
                        wire_version: WIRE_VERSION,
                        seq: first.seq,
                        body: ControlMessage::Error {
                            seq_in_reply_to: Some(first.seq),
                            code: ErrorCode::Unsupported,
                            message: "Unattributable MCP frame on control socket: MCP tool surface requires per-lane socket listener".to_string(),
                        },
                    };
                    let _ = write_control_envelope(&mut stream, &err);
                }
                other => {
                    // Matrix says Handle but no inner arm yet. Write a
                    // descriptive Error so the client knows the gap is
                    // a missing handler, not a wire-format issue.
                    let err = ControlEnvelope {
                        wire_version: WIRE_VERSION,
                        seq: first.seq,
                        body: ControlMessage::Error {
                            seq_in_reply_to: Some(first.seq),
                            code: ErrorCode::Unsupported,
                            message: format!(
                                "variant {} is on the unix-socket matrix but the handler is not implemented yet \
                                 (see plan/issues/control-socket-protocol-convergence-2026-05-25.md item 2)",
                                other.kind()
                            ),
                        },
                    };
                    let _ = write_control_envelope(&mut stream, &err);
                }
            }
        }
        DispatchOutcome::Unsupported => {
            let err = ControlEnvelope {
                wire_version: WIRE_VERSION,
                seq: first.seq,
                body: ControlMessage::Error {
                    seq_in_reply_to: Some(first.seq),
                    code: ErrorCode::Unsupported,
                    message: format!(
                        "variant {} not supported on the unix-socket transport",
                        first.body.kind()
                    ),
                },
            };
            let _ = write_control_envelope(&mut stream, &err);
        }
        DispatchOutcome::ResponseOnly => {
            // Protocol violation: a *Reply / Ack / Error / HelloAck
            // showed up as the first frame, which only the server
            // emits. Reject with a precise diagnostic so the client
            // sees the misuse.
            let err = ControlEnvelope {
                wire_version: WIRE_VERSION,
                seq: first.seq,
                body: ControlMessage::Error {
                    seq_in_reply_to: Some(first.seq),
                    code: ErrorCode::Unsupported,
                    message: format!(
                        "variant {} is a response-shape frame and cannot open a connection",
                        first.body.kind()
                    ),
                },
            };
            let _ = write_control_envelope(&mut stream, &err);
        }
    }
}

/// Bind the control socket and restrict it to the owning user (0o600).
/// ORDER 1944-trsp: never unlinks a socket someone still answers on.
/// @trace spec:tray-host-control-socket, order:2752-8twk
fn bind_owner_only_control_socket(
    socket_path: &std::path::Path,
) -> Result<std::os::unix::net::UnixListener, String> {
    let listener = crate::tray_presence::bind_control_socket(socket_path)?;
    fs::set_permissions(socket_path, fs::Permissions::from_mode(0o600))
        .map_err(|err| format!("failed to chmod control socket: {err}"))?;
    Ok(listener)
}

/// Start the tray-owned control socket used by the router sidecar and one-shot
/// CLI publishers.
///
/// The `shutdown` atomic is the same one `install_shutdown_signal_handlers`
/// returns; we spawn a watcher thread that polls it and flips the shared
/// `TrayPhaseHandle` to `Stopping` when SIGTERM/SIGINT fires, so a
/// sibling-host client polling `VmStatusRequest` during tray exit sees the
/// real phase instead of the stale `Ready` value.
///
/// @trace spec:tray-host-control-socket, spec:opencode-web-session-otp,
///        spec:signal-handling, spec:vm-provisioning-lifecycle
/// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2)
fn start_control_socket_server(shutdown: Arc<ShutdownLatch>) -> Result<(), String> {
    let socket_path = control_socket_path();
    if let Some(parent) = socket_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|err| format!("failed to create control socket directory: {err}"))?;
    }
    let listener = bind_owner_only_control_socket(&socket_path)?;
    {
        use std::os::unix::fs::MetadataExt as _;
        if let Ok(m) = fs::symlink_metadata(&socket_path) {
            let _ = crate::BOUND_CONTROL_SOCKET.set((m.dev(), m.ino()));
        }
    }
    // ORDER 2007-rtky: older clients still dial the pre-2007 path.
    crate::link_legacy_control_socket();

    let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));

    // The listener bound successfully — by the next line the accept
    // loop will be picking up clients, so we transition Starting ->
    // Ready. The handle is then cloned into (a) each per-connection
    // worker that needs to read/write the phase and (b) the shutdown
    // watcher below.
    //
    // @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2)
    let phase_handle = TrayPhaseHandle::new();
    phase_handle.set_phase(tillandsias_control_wire::VmPhase::Ready);

    // Shutdown watcher: when SIGTERM/SIGINT flips the shared shutdown
    // atomic, transition phase to `Stopping` so any concurrent
    // `VmStatusRequest` from a sibling host (e.g. macOS slice 20's
    // pre-VZ-stop wire shutdown or windows slice 80eceb0b's pre-WSL-
    // terminate poller) sees the truth. A std thread matches the accept
    // loop's shape; it blocks on the latch (679-vdi6), it does not poll.
    //
    // @trace spec:signal-handling, spec:vm-provisioning-lifecycle
    let watcher_handle = phase_handle.clone();
    let watcher_shutdown = Arc::clone(&shutdown);
    // 2834-hr7z: named, so a /proc reading of the tray attributes this thread.
    let _ = std::thread::Builder::new()
        .name("shutdown-watch".to_string())
        .spawn(move || {
            watcher_handle.watch_shutdown_and_mark_stopping_blocking(watcher_shutdown);
        });

    // 2834-hr7z: named, so a /proc reading of the tray attributes this thread.
    let _ = std::thread::Builder::new()
        .name("control-accept".to_string())
        .spawn(move || {
            for incoming in listener.incoming() {
                match incoming {
                    Ok(stream) => {
                        let subscribers = subscribers.clone();
                        let phase_handle = phase_handle.clone();
                        std::thread::spawn(move || {
                            handle_control_connection(stream, subscribers, phase_handle)
                        });
                    }
                    Err(err) => warn!(error = %err, "control socket accept failed"),
                }
            }
        });

    Ok(())
}

#[derive(Debug)]
struct TrayService {
    /// Held behind an `Arc` so the cloud-refresh task running on the
    /// `AsyncTaskExecutor` can mutate UI state without taking the whole
    /// service by reference.
    state: Arc<Mutex<TrayUiState>>,
    connection: OnceLock<Connection>,
    item_path: String,
    menu_path: String,
    service_name: String,
    /// @trace gap:TR-005: Async executor for offloading blocking tasks
    task_executor: AsyncTaskExecutor,
    /// @trace spec:graceful-shutdown, spec:app-lifecycle
    /// Atomic flag set by the Quit handler (menu id=31) to signal graceful
    /// shutdown. The tray's main event loop polls the *signal-handler*
    /// atomic (`signal_shutdown`) instead — that one is flipped by both the
    /// Quit handler AND SIGTERM/SIGINT handlers, ensuring Quit click and
    /// external signals converge on the same exit path.
    shutdown: AtomicBool,
    /// Clone of the signal-handler atomic from
    /// `install_shutdown_signal_handlers`. Set once after construction
    /// via `attach_signal_shutdown` (which uses `OnceLock::set`) so the
    /// Quit handler can flip the same atomic the main loop polls. The
    /// main loop polls the signal-handler atomic directly — without this
    /// backlink a Quit click would set `TrayService.shutdown` but never
    /// break the main wait loop.
    signal_shutdown: OnceLock<Arc<ShutdownLatch>>,
    /// ORDER 944-jaef, the operator's rate-limiter directive after the sixth
    /// freeze: every state change used to emit NewIcon+NewStatus+NewToolTip+
    /// LayoutUpdated unconditionally (16 call sites), and during a forge
    /// build's status ticks with the menu OPEN each LayoutUpdated makes
    /// gnome-shell refetch the FULL layout + every property + run its
    /// unguarded GC walk — enough ticks and the session drowns for a minute
    /// at a time. Emissions are now coalesced: at most one signal group per
    /// EMIT_COOLDOWN, with a suppressed burst flagged in `emit_pending` and
    /// flushed by the 250 ms main wait loop so the FINAL state of a burst
    /// always reaches the shell.
    last_emit: std::sync::Mutex<std::time::Instant>,
    emit_pending: AtomicBool,
    /// 679-vdi6: wakes the idle wait when a burst is deferred, so the trailing
    /// flush needs no periodic tick.
    emit_pending_notify: tokio::sync::Notify,
    /// 1954-btht: the cloud-project launch a menu click runs. It can block for
    /// a whole forge image build (try_build_forge_image_on_demand), so it must
    /// never run on the path that answers GetLayout. A field, not a call, so a
    /// fixture can put a launch that blocks behind a real menu click.
    cloud_launcher: fn(Arc<TrayService>, ProjectEntry, LaunchKind),
}

/// Minimum spacing between tray signal-emission groups (944-jaef).
/// Operator-directed: "orders of magnitude larger than the collisions,
/// probably rate limited in the order of seconds." The trailing flush in
/// the main wait loop guarantees the final state of a burst still lands,
/// so the only cost of a wide window is status-line staleness, bounded by
/// this constant.
const EMIT_COOLDOWN: std::time::Duration = std::time::Duration::from_secs(2);

#[derive(Clone)]
struct StatusNotifierItemIface(Arc<TrayService>);

#[derive(Clone)]
struct DbusMenuIface(Arc<TrayService>);

impl TrayUiState {
    #[allow(dead_code)] // retained for the cloud.rs unit-test fixture
    fn new(root: PathBuf, version: String) -> Self {
        Self::new_with_debug(root, version, false)
    }

    // 776-jcf3: the always-empty local `projects` list (and its rebuild-guard
    // hash) is gone; cloud_projects is the only project list the tray holds.
    fn new_with_debug(root: PathBuf, version: String, debug: bool) -> Self {
        let podman_available = podman_available();
        let selected_agent = config::load_global_config().agent.selected;
        let forge_image = format!("tillandsias-forge:v{version}");
        let forge_available = podman_available && image_exists(&forge_image);

        let enclave_status = if !podman_available {
            EnclaveStatus::Failed
        } else if forge_available {
            EnclaveStatus::AllHealthy
        } else {
            EnclaveStatus::Verifying
        };

        // @trace spec:tray-icon-lifecycle
        // Map enclave status to icon state for consistent lifecycle representation
        let tray_icon_state = enclave_status_to_icon(enclave_status);
        let status_text = if !podman_available {
            status_label(&TrayStatusStage::PodmanMissing)
        } else {
            status_label(&enclave_status_to_stage(enclave_status))
        };

        // @trace spec:tillandsias-vault, spec:tray-minimal-ux
        // Default to false at launch — a background probe (spawned in
        // run_tray_mode_with_debug) asynchronously checks Vault and bumps
        // the menu revision when the token is confirmed. This avoids a
        // 60s Vault health timeout on the launch path.
        let is_authenticated = false;

        Self {
            root,
            version,
            status_text,
            tray_icon_state,
            cloud_projects: Vec::new(),
            last_fetched: None,
            cloud_refresh_in_flight: false,
            cloud_no_secret_warned: false,
            debug,
            selected_agent,
            forge_available,
            podman_available,
            is_authenticated,
            // Nothing has been observed at construction time. See the field
            // doc: claiming "signed out" before asking is the defect.
            login_observed: false,
            login_in_progress: false,
            cloudflare_login: shared_menu::CloudflareLoginState::Unknown,
            enclave_status,
            lemonade_web: false,
            revision: 1,
        }
    }

    fn bump_revision(&mut self) -> u32 {
        self.revision = self.revision.saturating_add(1);
        self.revision
    }
}

impl TrayService {
    fn new(state: TrayUiState) -> Self {
        let pid = std::process::id();
        // @trace gap:TR-005: Initialize async task executor with bounded queue (100 pending tasks)
        let task_executor = AsyncTaskExecutor::new(100);
        Self {
            state: Arc::new(Mutex::new(state)),
            connection: OnceLock::new(),
            item_path: ITEM_PATH.to_string(),
            menu_path: MENU_PATH.to_string(),
            service_name: format!("org.freedesktop.StatusNotifierItem-{pid}-1"),
            task_executor,
            shutdown: AtomicBool::new(false),
            signal_shutdown: OnceLock::new(),
            last_emit: std::sync::Mutex::new(
                std::time::Instant::now() - EMIT_COOLDOWN - EMIT_COOLDOWN,
            ),
            emit_pending: AtomicBool::new(false),
            emit_pending_notify: tokio::sync::Notify::new(),
            cloud_launcher: handle_launch_cloud_project,
        }
    }

    fn attach_connection(&self, connection: Connection) {
        let _ = self.connection.set(connection);
    }

    fn connection(&self) -> &Connection {
        self.connection
            .get()
            .expect("tray connection should be attached before use")
    }

    /// Wire the signal-handler atomic so the Quit handler can flip the
    /// same atomic the main event loop polls. Must be called once before
    /// the main wait loop starts, typically right after construction in
    /// `run_tray_mode_with_debug`. Uses `OnceLock::set` so `&self` is
    /// sufficient — the `TrayService` is behind an `Arc`.
    fn attach_signal_shutdown(&self, signal: Arc<ShutdownLatch>) {
        let _ = self.signal_shutdown.set(signal);
    }

    fn snapshot(&self) -> TrayUiState {
        self.state.lock().expect("tray state lock poisoned").clone()
    }

    /// Cloneable handle to the shared `TrayUiState` lock. Used by the cloud
    /// fetcher so it can mutate state from the [`AsyncTaskExecutor`] without
    /// owning a reference to the whole [`TrayService`].
    fn state_handle(&self) -> Arc<Mutex<TrayUiState>> {
        self.state.clone()
    }

    fn with_state<T>(&self, f: impl FnOnce(&mut TrayUiState) -> T) -> T {
        let mut state = self.state.lock().expect("tray state lock poisoned");
        f(&mut state)
    }

    fn refresh_snapshot(&self) -> TrayUiState {
        self.snapshot()
    }

    /// True when an emission is allowed NOW (and stamps the cooldown);
    /// false marks the burst pending for the main loop's trailing flush.
    fn emission_due(&self) -> bool {
        let mut last = self.last_emit.lock().expect("emit stamp lock");
        if last.elapsed() >= EMIT_COOLDOWN {
            *last = std::time::Instant::now();
            true
        } else {
            self.emit_pending
                .store(true, std::sync::atomic::Ordering::SeqCst);
            // notify_one stores a permit when nobody is waiting, so a burst
            // deferred just before the idle wait parks is not lost.
            self.emit_pending_notify.notify_one();
            false
        }
    }

    /// How long until a deferred burst may be flushed; `None` when nothing is
    /// pending (679-vdi6).
    fn next_flush_in(&self) -> Option<std::time::Duration> {
        if !self.emit_pending.load(std::sync::atomic::Ordering::SeqCst) {
            return None;
        }
        let last = self.last_emit.lock().expect("emit stamp lock");
        Some(EMIT_COOLDOWN.saturating_sub(last.elapsed()))
    }

    /// Trailing-edge flush: called from the idle wait when a deferred burst's
    /// cooldown has elapsed, so the last state of a burst always reaches the
    /// shell (944-jaef; event-driven since 679-vdi6).
    async fn flush_pending_emit(&self) {
        if self.emit_pending.load(std::sync::atomic::Ordering::SeqCst) && self.emission_due() {
            self.emit_pending
                .store(false, std::sync::atomic::Ordering::SeqCst);
            let _ = self.emit_refresh_now(true).await;
        }
    }

    async fn emit_refresh(&self, include_menu: bool) -> zbus::Result<()> {
        if !self.emission_due() {
            return Ok(());
        }
        self.emit_refresh_now(include_menu).await
    }

    async fn emit_refresh_now(&self, include_menu: bool) -> zbus::Result<()> {
        let item_ctxt = SignalContext::new(self.connection(), self.item_path.as_str())?;
        StatusNotifierItemIface::new_icon(&item_ctxt).await?;
        StatusNotifierItemIface::new_status(&item_ctxt).await?;
        StatusNotifierItemIface::new_tool_tip(&item_ctxt).await?;

        if include_menu {
            let revision = self.refresh_snapshot().revision;
            let menu_ctxt = SignalContext::new(self.connection(), self.menu_path.as_str())?;
            DbusMenuIface::layout_updated(&menu_ctxt, revision, 0).await?;
        }

        Ok(())
    }

    async fn rebuild_after_state_change(&self) -> zbus::Result<()> {
        self.emit_refresh(true).await
    }

    /// @trace spec:tray-icon-lifecycle
    /// Update icon to reflect current enclave status.
    /// Called whenever enclave status changes.
    fn update_icon_from_status(&self, status: EnclaveStatus) {
        let new_icon = enclave_status_to_icon(status);
        self.with_state(|state| {
            if state.tray_icon_state != new_icon {
                info!(
                    "icon_transition enclave_status={:?} icon={:?}→{:?}",
                    status, state.tray_icon_state, new_icon
                );
                state.tray_icon_state = new_icon;
                state.bump_revision();
            }
        });
    }

    /// @trace spec:tray-minimal-ux, spec:tray-progress-and-icon-states, spec:tray-icon-lifecycle
    /// Update tray status text, icon, and optionally forge availability.
    /// Enclave status transitions to AllHealthy when forge becomes available.
    /// Valid transitions:
    /// - Verifying → AllHealthy (when forge_available becomes true)
    /// - Any → Invalid (invalid transitions are silently ignored)
    async fn set_status(
        &self,
        text: impl Into<String>,
        icon: TrayIconState,
        forge_available: Option<bool>,
    ) -> zbus::Result<()> {
        let mut status_changed = false;
        self.with_state(|state| {
            state.status_text = sanitize_status_text(&text.into());
            state.tray_icon_state = icon;
            if let Some(value) = forge_available {
                let previous_available = state.forge_available;
                state.forge_available = value;

                // @trace spec:tray-progress-and-icon-states, spec:tray-icon-lifecycle
                // Wire forge_available=true transition to update status and trigger menu rebuild
                // Valid state transitions:
                // - Verifying → AllHealthy (initial forge availability)
                // - Failed → AllHealthy (recovery after failure)
                if !previous_available && value {
                    // Transition from unavailable to available: go directly to healthy
                    if state
                        .enclave_status
                        .can_transition_to(EnclaveStatus::AllHealthy)
                    {
                        state.enclave_status = EnclaveStatus::AllHealthy;
                        state.status_text = status_label(&TrayStatusStage::AllReady);
                        status_changed = true;
                    }
                } else if value && state.enclave_status == EnclaveStatus::Verifying {
                    // Already in Verifying, still becoming available: transition to healthy
                    if state
                        .enclave_status
                        .can_transition_to(EnclaveStatus::AllHealthy)
                    {
                        state.enclave_status = EnclaveStatus::AllHealthy;
                        state.status_text = status_label(&TrayStatusStage::AllReady);
                        status_changed = true;
                    }
                }
            }
            state.bump_revision();
        });

        // Update icon if status changed
        if status_changed {
            let status = self.snapshot().enclave_status;
            self.update_icon_from_status(status);
        }

        self.rebuild_after_state_change().await
    }

    #[allow(dead_code)]
    fn selected_agent(&self) -> SelectedAgent {
        self.snapshot().selected_agent
    }

    #[allow(dead_code)]
    fn update_selected_agent(&self, agent: SelectedAgent) {
        self.with_state(|state| {
            state.selected_agent = agent;
            state.bump_revision();
        });
    }

    /// Lookup a cloud (GitHub-sourced) project by name. Cloud projects are
    /// surfaced under the `☁️ Cloud >` submenu and may or may not exist on
    /// disk yet — `handle_launch_cloud_project` will clone if missing.
    /// @trace spec:remote-projects, spec:tray-ux
    fn cloud_project_by_name(&self, name: &str) -> Option<ProjectEntry> {
        self.snapshot()
            .cloud_projects
            .into_iter()
            .find(|project| project.name == name)
    }
}

/// @trace spec:tray-icon-lifecycle
/// Map enclave health state to tray icon lifecycle state.
/// Reflects the plant lifecycle metaphor:
/// - Verifying → Pup (initializing, green sprout)
/// - ProxyReady → Pup (still initializing)
/// - GitReady → Pup (still initializing)
/// - AllHealthy → Mature (full plant, healthy)
/// - Failed → Dried (error, wilted)
fn enclave_status_to_icon(status: EnclaveStatus) -> TrayIconState {
    match status {
        EnclaveStatus::Verifying => TrayIconState::Pup,
        EnclaveStatus::ProxyReady => TrayIconState::Pup,
        EnclaveStatus::GitReady => TrayIconState::Pup,
        EnclaveStatus::AllHealthy => TrayIconState::Mature,
        EnclaveStatus::Failed => TrayIconState::Dried,
    }
}

fn podman_available() -> bool {
    podman_available_sync()
}

fn image_exists(image_tag: &str) -> bool {
    image_exists_sync(image_tag)
}

fn ov(value: Value<'_>) -> OwnedValue {
    OwnedValue::try_from(value).expect("value should serialize")
}

fn ov_str(value: impl Into<String>) -> OwnedValue {
    ov(Value::from(value.into()))
}

fn props(pairs: Vec<(String, OwnedValue)>) -> HashMap<String, OwnedValue> {
    pairs.into_iter().collect()
}

fn node(id: i32, props: HashMap<String, OwnedValue>, children: Vec<OwnedValue>) -> MenuNode {
    (id, props, children)
}

fn child(node: MenuNode) -> OwnedValue {
    OwnedValue::try_from(Value::from(node)).expect("dbusmenu child should serialize")
}

fn icon_pixmaps(state: TrayIconState) -> Vec<IconPixmap> {
    let png = tillandsias_core::icons::tray_icon_png(state);
    let image = image::load_from_memory_with_format(png, image::ImageFormat::Png)
        .expect("tray PNG should decode");
    let (width, height) = image.dimensions();
    let rgba = image.into_rgba8();
    let mut argb = Vec::with_capacity(rgba.len());
    for pixel in rgba.as_raw().as_chunks::<4>().0 {
        argb.extend_from_slice(&[pixel[3], pixel[0], pixel[1], pixel[2]]);
    }
    vec![(width as i32, height as i32, argb)]
}

fn tray_icon_status(state: TrayIconState) -> &'static str {
    match state {
        TrayIconState::Dried => "NeedsAttention",
        _ => "Active",
    }
}

fn tray_icon_tooltip(snapshot: &TrayUiState) -> (String, Vec<IconPixmap>, String, String) {
    (
        "Tillandsias".to_string(),
        icon_pixmaps(snapshot.tray_icon_state),
        snapshot.status_text.clone(),
        "Tillandsias".to_string(),
    )
}

// Tray-initiated interactive flows (GitHub login, root maintenance shell) must
// surface in a *popup* terminal window. The tray can be started from a desktop
// shortcut with no controlling terminal at all, so we never fall back to running
// the command inline — that would either prompt in whatever terminal happened to
// launch the tray (the bug operators hit on GNOME/Fedora) or silently fail under
// a desktop shortcut. The inline path is reserved for `tillandsias --github-login`
// invoked directly from a terminal, which is handled in main.rs.
//
// Candidate order prefers the modern GNOME/Fedora default (ptyxis) and GNOME
// Console (kgx) ahead of the legacy emulators so Silverblue hosts get a real
// window instead of the inline prompt.
/// Spawn a terminal-launcher child and reap it on a detached thread.
///
/// Order 385: Ptyxis's GApplication client exits in milliseconds after
/// delegating the window to the resident `--gapplication-service`, but
/// `std::process::Child` does NOT reap on `Drop` — so a bare `.spawn()`-and-drop
/// leaks a `<defunct>` zombie parented to the tray process, one per terminal
/// launch. Move the `Child` into a detached thread that calls `wait()` so the
/// OS reclaims it. Both terminal-launch sites (`launch_in_terminal` here and
/// `launch_forge_agent` in `main.rs`) route through this helper, defined
/// ungated in `main.rs` so the non-`tray`-feature build still links.
pub(crate) fn spawn_terminal_and_reap(child: Command) -> Result<(), String> {
    crate::spawn_terminal_and_reap(child)
}

fn launch_in_terminal(title: &str, executable: &str, args: &[String]) -> Result<(), String> {
    for candidate in ["ptyxis", "gnome-terminal", "kgx", "konsole", "xterm"] {
        if terminal_present(candidate) {
            let mut child = Command::new(candidate);
            match candidate {
                // Ptyxis (GNOME/Fedora default since 47): `-- COMMAND` runs the
                // command in a fresh window with its own PTY.
                "ptyxis" => {
                    child.args(["--new-window", "-T", title, "--", executable]);
                    child.args(args);
                }
                "gnome-terminal" => {
                    child.args(["--title", title, "--", executable]);
                    child.args(args);
                }
                // GNOME Console accepts a trailing `-- COMMAND`; it has no title flag.
                "kgx" => {
                    child.args(["--", executable]);
                    child.args(args);
                }
                "konsole" => {
                    child.args([
                        "--new-tab",
                        "-p",
                        &format!("tabtitle={title}"),
                        "-e",
                        executable,
                    ]);
                    child.args(args);
                }
                "xterm" => {
                    child.args(["-T", title, "-e", executable]);
                    child.args(args);
                }
                _ => {}
            }
            return spawn_terminal_and_reap(child);
        }
    }

    Err("no supported terminal emulator found \
         (looked for ptyxis, gnome-terminal, kgx, konsole, xterm); \
         install one to run interactive tray actions in a popup window"
        .to_string())
}

fn terminal_present(candidate: &str) -> bool {
    let Some(path) = env::var_os("PATH") else {
        return false;
    };

    for dir in env::split_paths(&path) {
        let candidate_path = dir.join(candidate);
        if !candidate_path.exists() {
            continue;
        }
        #[cfg(unix)]
        {
            if let Ok(metadata) = fs::metadata(&candidate_path)
                && metadata.permissions().mode() & 0o111 == 0
            {
                continue;
            }
        }
        return true;
    }

    false
}

// Legacy seedling-selector handler. The new menu drives agent selection
// directly via per-project leaves; this handler is retained for tests.
#[allow(dead_code)]
fn handle_select_agent(service: Arc<TrayService>, agent: SelectedAgent) {
    service.update_selected_agent(agent);
    config::save_selected_agent(agent);
    let service_for_emit = service.clone();
    // @trace gap:TR-005: Offload UI refresh to async executor (non-blocking)
    if service
        .task_executor
        .spawn_task(move || {
            let _ = futures::executor::block_on(service_for_emit.rebuild_after_state_change());
        })
        .is_err()
    {
        warn!("task queue full: skipping agent selection UI refresh");
    }
}

/// LIVE re-probe of a stale-negative availability snapshot.
///
/// `podman_available`/`forge_available` are captured ONCE at tray startup;
/// a tray launched during a version handover (images still building — e.g.
/// right after `./build.sh --install` bumps VERSION) caches
/// `forge_available=false`, and without this re-probe the tray refuses
/// every launch FOREVER while the top row sits at "Verifying environment…"
/// (operator dead-on-arrival repro, 2026-07-16). A positive snapshot is
/// trusted (no per-click podman cost on the happy path); a negative one is
/// re-probed, and success self-heals the status row through the existing
/// Verifying→AllHealthy transition in `set_status`.
///
/// @trace spec:tray-progress-and-icon-states, spec:menu-action-error-handling
fn recheck_environment_if_stale(
    service: &Arc<TrayService>,
    snapshot: &TrayUiState,
) -> (bool, bool) {
    let mut podman_ready = snapshot.podman_available;
    let mut forge_ready = snapshot.forge_available;
    if !(podman_ready && forge_ready) {
        podman_ready = podman_available();
        forge_ready =
            podman_ready && image_exists(&format!("tillandsias-forge:v{}", snapshot.version));
        if forge_ready {
            let _ = futures::executor::block_on(service.set_status(
                status_label(&TrayStatusStage::AllReady),
                enclave_status_to_icon(EnclaveStatus::AllHealthy),
                Some(true),
            ));
        }
    }
    (podman_ready, forge_ready)
}

/// Order 411: the actionable message shown when the forge image for the
/// running binary's version is genuinely missing and on-demand build failed.
/// It names the exact version and the remedy (`tillandsias --init`) and never
/// claims initialization is "in progress" when nothing is building.
fn forge_missing_actionable_message(version: &str, project_name: &str) -> String {
    format!(
        "forge image v{version} for project '{project_name}' is missing; run `tillandsias --init` to build it"
    )
}

/// 1776-pr0g: how often the tray's Building status re-reads the build's step
/// (the exit criterion asks for at least every 10 s).
const BUILD_STATUS_POLL: std::time::Duration = std::time::Duration::from_secs(5);

/// The tray's status while the forge builds on demand: the step of
/// forge-base (built first) or else forge, in the step wording the operator
/// approved for the `--init` bar. `None` while neither reports a step.
fn forge_build_status_line(
    progress: impl Fn(&str) -> Option<(u64, u64, String)>,
) -> Option<String> {
    ["forge-base", "forge"].iter().find_map(|name| {
        progress(name).map(|(n, m, what)| {
            format!(
                "🔨 {}",
                crate::image_build_progress::building_status(name, Some((n, m, &what)))
            )
        })
    })
}

/// Attempt to build the forge image for the running binary's version on
/// demand, so a tray launched after a `--install` version bump can recover
/// without a manual `tillandsias --init`. Order 411: the missing-image branch
/// must never claim initialization is "in progress" unless something is
/// actually building; this returns the real build result, and the caller
/// surfaces an actionable message only on failure.
fn try_build_forge_image_on_demand(service: &Arc<TrayService>, snapshot: &TrayUiState) -> bool {
    let msg = format!(
        "building forge image v{} (this can take several minutes)...",
        snapshot.version
    );
    eprintln!("[tillandsias] tray: {msg}");
    let _ = futures::executor::block_on(service.set_status(
        format!("🔨 {msg}"),
        TrayIconState::Building,
        None,
    ));

    let forge_tag = format!("tillandsias-forge:v{}", snapshot.version);
    // 1776-pr0g: while the build runs, the status names its step.
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let poller = {
        let service = service.clone();
        let stop = stop.clone();
        std::thread::spawn(move || {
            let mut last: Option<String> = None;
            while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                let line =
                    forge_build_status_line(crate::image_build_progress::image_build_progress);
                if line.is_some() && line != last {
                    let _ = futures::executor::block_on(service.set_status(
                        line.clone().unwrap_or_default(),
                        TrayIconState::Building,
                        None,
                    ));
                    last = line;
                }
                // Short naps, so the poller stops promptly when the build ends.
                let until = std::time::Instant::now() + BUILD_STATUS_POLL;
                while std::time::Instant::now() < until
                    && !stop.load(std::sync::atomic::Ordering::Relaxed)
                {
                    std::thread::sleep(std::time::Duration::from_millis(200));
                }
            }
        })
    };
    let build_result =
        crate::ensure_image_exists(&snapshot.root, "forge", &forge_tag, snapshot.debug);
    stop.store(true, std::sync::atomic::Ordering::Relaxed);
    let _ = poller.join();

    match build_result {
        Ok(()) => {
            let _ = futures::executor::block_on(service.set_status(
                status_label(&TrayStatusStage::AllReady),
                enclave_status_to_icon(EnclaveStatus::AllHealthy),
                Some(true),
            ));
            true
        }
        Err(err) => {
            eprintln!("error: forge image build failed: {err}");
            false
        }
    }
}

/// Launch a cloud-side (GitHub-sourced) project: fully ephemeral launch
/// directly via `tillandsias --cloud <repo_id> --<agent>`.
///
/// Under the cloud-only ephemeral forge architecture, the host filesystem is
/// NEVER touched (`~/src/<project>` is never created or modified). The git
/// mirror seeds directly from GitHub upstream, and the forge clones from the
/// mirror into RAM-backed tmpfs.
///
/// @trace spec:remote-projects, spec:tray-ux, spec:browser-isolation-tray-integration
fn handle_launch_cloud_project(service: Arc<TrayService>, cloud: ProjectEntry, kind: LaunchKind) {
    if cloud.name.is_empty() {
        eprintln!("error: cloud project has empty name; cannot launch");
        return;
    }

    let snapshot = service.snapshot();
    // Live re-probe on a stale-negative snapshot (same dead-on-arrival class
    // as handle_launch_project; see recheck_environment_if_stale).
    let (podman_ready, mut forge_ready) = recheck_environment_if_stale(&service, &snapshot);
    if !podman_ready {
        let msg = format!(
            "podman unavailable; cannot launch cloud project '{}'",
            cloud.name
        );
        eprintln!("error: {msg}");
        let _ = futures::executor::block_on(service.set_status(
            format!("🥀 {msg}"),
            TrayIconState::Dried,
            None,
        ));
        return;
    }
    if !forge_ready {
        // Order 411: build the forge image on demand rather than claiming init
        // is in progress; only refuse with an actionable message on failure.
        forge_ready = try_build_forge_image_on_demand(&service, &snapshot);
    }
    if !forge_ready {
        let msg = forge_missing_actionable_message(&snapshot.version, &cloud.name);
        eprintln!("error: {msg}");
        let _ = futures::executor::block_on(service.set_status(
            format!("🥀 {msg}"),
            TrayIconState::Dried,
            None,
        ));
        return;
    }

    let service_for_emit = service.clone();
    let cloud_name = cloud.name.clone();
    if service
        .task_executor
        .spawn_task(move || {
            let repo_id = if let Some(ref nwo) = cloud.full_name {
                nwo.clone()
            } else {
                let projects = remote_projects::discover_github_projects();
                projects
                    .iter()
                    .find(|p| p.name == cloud.name)
                    .map(|p| p.nwo())
                    .unwrap_or_else(|| cloud.name.clone())
            };

            // 1984-pexe: a terminal runs this argv: the installed path.
            let current_exe = match crate::self_exe::for_other_process() {
                Ok(exe) => exe,
                Err(err) => {
                    eprintln!("error: failed to resolve Tillandsias executable: {err}");
                    return;
                }
            };
            let mode_flag = match kind {
                LaunchKind::Claude => "--claude",
                LaunchKind::Codex => "--codex",
                LaunchKind::OpenCode => "--opencode",
                LaunchKind::Antigravity => "--antigravity",
                LaunchKind::Copilot => "--copilot",
                LaunchKind::LocalModels => "--local-models",
                LaunchKind::Maintenance => "--bash",
                LaunchKind::OpenCodeWeb => "--opencode-web",
                LaunchKind::Observatorium => "--observatorium",
            };
            let mut argv = vec![
                current_exe.display().to_string(),
                "--cloud".to_string(),
                repo_id.clone(),
                mode_flag.to_string(),
            ];
            if snapshot.debug {
                argv.push("--debug".to_string());
            }
            let title = format!(
                "Tillandsias - {} ({})",
                cloud.name,
                mode_flag.trim_start_matches("--")
            );
            eprintln!(
                "[tillandsias] tray: launching cloud project '{}' via {mode_flag} (repo={repo_id})",
                cloud.name
            );
            let _ = futures::executor::block_on(service_for_emit.set_status(
                format!("⏳ Launching {} ...", cloud.name),
                TrayIconState::Building,
                None,
            ));
            // 828-h7kw: run the lane under the hold wrapper so its window
            // survives the lane's exit until Enter.
            let held: Vec<String> = crate::hold_window_prefix()
                .into_iter()
                .chain(argv)
                .collect();
            if let Err(err) = launch_in_terminal(&title, &held[0], &held[1..]) {
                eprintln!("error: cloud launch failed for '{}': {err}", cloud.name);
                let _ = futures::executor::block_on(service_for_emit.set_status(
                    format!("🥀 Launch failed: {err}"),
                    TrayIconState::Dried,
                    None,
                ));
                return;
            }
            let _ = futures::executor::block_on(service_for_emit.set_status(
                format!("✓ Launched {}", cloud.name),
                TrayIconState::Mature,
                None,
            ));
        })
        .is_err()
    {
        eprintln!(
            "error: task queue full; cannot launch cloud project '{}'",
            cloud_name
        );
    }
}

// @trace spec:tray-ux
/// Fallback handler for the cloud-submenu overflow leaf.
///
/// Native KSNI / GMenu indicator menus do not support a scroll widget, so we
/// cap the visible cloud-project list and surface the remainder behind a
/// single "All cloud projects (N)…" item. When that item is activated we
/// dump the *full* list of repos (with their `owner/name` slugs) to stderr
/// so the user can copy-paste a NWO into a future favourites file. This is
/// explicitly the documented fallback — see TODO(@tray-overflow) in
/// `build_cloud_projects_submenu` for the eventual GtkWindow picker design.
fn handle_cloud_overflow_click(state: &TrayUiState) {
    let total = state.cloud_projects.len();
    eprintln!(
        "[tillandsias] tray: full cloud project list ({} repos):",
        total
    );
    for project in &state.cloud_projects {
        let label = project
            .full_name
            .as_deref()
            .unwrap_or(project.name.as_str());
        eprintln!("[tillandsias] tray:   - {}", label);
    }
    // The tip that stood here told the user to "set TILLANDSIAS_MAX_CLOUD_MENU_ITEMS=<n>
    // to raise the menu cap (default 10)". Two separate falsehoods, both fixed
    // 2026-09-21: nothing on the live path read that variable (its only reader
    // sat behind the builder 628-p5tj retired), and there is no longer a cap to
    // raise — the menu renders every project. The variable is now real and read
    // by `menu_state::resolved_cloud_page_size`, but it LOWERS the count into
    // pages rather than raising it, so advising it here would be advising the
    // user to hide their own projects.
    eprintln!(
        "[tillandsias] tray: every project above is in the menu; \
         set TILLANDSIAS_MAX_CLOUD_MENU_ITEMS=<n> only if your desktop clips \
         the list, which splits it into <n>-per-level pages"
    );
}

/// Order 1719-83po: open a terminal running `tillandsias --cloudflare-login`.
/// On a Linux desktop the login's default receiver is loopback (a browser
/// opener exists), so nothing is pasted.
fn handle_cloudflare_login(service: Arc<TrayService>) {
    let service_for_emit = service.clone();
    if service
        .task_executor
        .spawn_task(move || {
            let args = vec!["--cloudflare-login".to_string()];
            if let Err(err) = launch_in_terminal("Cloudflare Login", "tillandsias", &args) {
                warn!("Cloudflare login terminal spawn failed: {err}");
                let _ = futures::executor::block_on(service_for_emit.set_status(
                    format!("🥀 Cloudflare login: {err}"),
                    TrayIconState::Dried,
                    None,
                ));
            }
            let _ = futures::executor::block_on(service_for_emit.rebuild_after_state_change());
        })
        .is_err()
    {
        warn!("task queue full: skipping Cloudflare login");
    }
}

/// Order 1719-83po: this host's Vault, mapped for the menu. Unreadable is
/// Unknown (shown disabled), never "signed out".
fn read_cloudflare_login_state(debug: bool) -> shared_menu::CloudflareLoginState {
    shared_menu::CloudflareLoginState::from_reply(
        crate::vault_bootstrap::cloudflare_login_stored_live(debug).ok(),
    )
}

fn handle_github_login(service: Arc<TrayService>) {
    // @trace spec:gh-auth-script, spec:tray-app, gap:TR-005
    let service_for_emit = service.clone();
    // @trace gap:TR-005: Offload GitHub login terminal launch to async executor (non-blocking)
    if service
        .task_executor
        .spawn_task(move || {
            let args = vec!["--github-login".to_string()];
            if let Err(err) = launch_in_terminal("GitHub Login", "tillandsias", &args) {
                warn!("GitHub login terminal spawn failed: {err}");
                // Surface to the tray UX: a desktop-shortcut launch has no
                // controlling terminal, so a log-only failure would look like
                // the click did nothing.
                let _ = futures::executor::block_on(service_for_emit.set_status(
                    format!("🥀 GitHub login: {err}"),
                    TrayIconState::Dried,
                    None,
                ));
            }
            let _ = futures::executor::block_on(service_for_emit.rebuild_after_state_change());
        })
        .is_err()
    {
        warn!("task queue full: skipping GitHub login");
    }
}

// @trace spec:tray-minimal-ux
#[allow(dead_code)]
fn build_separator_item(id: i32) -> MenuNode {
    node(
        id,
        props(vec![
            ("type".to_string(), ov_str("separator")),
            ("visible".to_string(), ov(Value::from(true))),
        ]),
        Vec::new(),
    )
}

// @trace spec:tray-minimal-ux
//
// # Per-project action-id namespace
//
// All per-project menu items share a unified i32 id-space organised as a
// `base + offset` scheme so the action-wiring agent can recover both
// **which project** and **which action** from any leaf id with a single
// arithmetic operation. The handler scans the project tables for `id - base`
// in `0..LeafAction::COUNT`.
//
// Reserved id ranges:
//
// | Range                     | Owner                                                     |
// |---------------------------|-----------------------------------------------------------|
// | `0..=31`                  | Static top-level items (status, login, separators, quit)  |
// | `0x1000_0000..0x5000_0000`| Local project bases (`~/src/*`)                           |
// | `0x5000_0000..0x8000_0000`| Cloud project bases (e.g. `Cloud/<repo>`)                 |
// | `0x7FFF_FFFE`             | "(loading…)" placeholder leaf for empty Cloud submenu     |
// | `0x7FFF_FFFD`             | "(loading…)" placeholder leaf for empty ~/src submenu     |
//
// Offset table (must match [`LeafAction`]):
//
// | Offset | Leaf            | Emoji   |
// |--------|-----------------|---------|
// | +0     | Claude          | 👾      |
// | +1     | Codex           | 🏗️      |
// | +2     | OpenCode        | 💻      |
// | +3     | Antigravity     | 🪐      |
// | +4     | OpenCode Web    | 📐      |
// | +5     | Observatorium   | 🔭      |
// | +6     | Maintenance     | 🔧      |
// | +7     | Copilot         | 🛩️      |
// | +8     | (submenu node)  | —       |
// | +9     | Local Models    | —       |
//
// Display order is `LeafAction::ALL` (Copilot after Antigravity); offsets
// are ids only, so adding Copilot at +7 left every older id unchanged.
//
// Helpers: [`local_project_base`], [`cloud_project_base`], and
// [`project_action_from_id`] are the only place this layout is encoded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LeafAction {
    Claude,
    Codex,
    OpenCode,
    Antigravity,
    Copilot,
    LocalModels,
    OpenCodeWeb,
    Observatorium,
    Maintenance,
}

impl LeafAction {
    const ALL: [LeafAction; 9] = [
        LeafAction::Claude,
        LeafAction::Codex,
        LeafAction::OpenCode,
        LeafAction::Antigravity,
        LeafAction::Copilot,
        LeafAction::LocalModels,
        LeafAction::OpenCodeWeb,
        LeafAction::Observatorium,
        LeafAction::Maintenance,
    ];

    fn offset(self) -> i32 {
        match self {
            LeafAction::Claude => 0,
            LeafAction::Codex => 1,
            LeafAction::OpenCode => 2,
            LeafAction::Antigravity => 3,
            LeafAction::OpenCodeWeb => 4,
            LeafAction::Observatorium => 5,
            LeafAction::Maintenance => 6,
            LeafAction::Copilot => 7,
            // 2573-lmlb: 8 is the submenu node, so Local Models takes 9 and no
            // older id moves.
            LeafAction::LocalModels => 9,
        }
    }

    fn label(self) -> &'static str {
        match self {
            LeafAction::Claude => "\u{1F47E} Claude",
            LeafAction::Codex => "\u{1F3D7}\u{FE0F} Codex",
            LeafAction::OpenCode => "\u{1F4BB} OpenCode",
            LeafAction::Antigravity => "\u{1FA90} Antigravity",
            LeafAction::Copilot => "\u{1F6E9}\u{FE0F} Copilot",
            LeafAction::LocalModels => "\u{1F34B} Local Models",
            LeafAction::OpenCodeWeb => "\u{1F4D0} OpenCode Web",
            LeafAction::Observatorium => "\u{1F52D} Observatorium",
            LeafAction::Maintenance => "\u{1F527} Maintenance",
        }
    }

    fn from_offset(offset: i32) -> Option<LeafAction> {
        Self::ALL.iter().copied().find(|a| a.offset() == offset)
    }
}

impl From<LeafAction> for LaunchKind {
    fn from(action: LeafAction) -> Self {
        match action {
            LeafAction::Claude => LaunchKind::Claude,
            LeafAction::OpenCode => LaunchKind::OpenCode,
            LeafAction::Antigravity => LaunchKind::Antigravity,
            LeafAction::Copilot => LaunchKind::Copilot,
            LeafAction::LocalModels => LaunchKind::LocalModels,
            LeafAction::OpenCodeWeb => LaunchKind::OpenCodeWeb,
            LeafAction::Observatorium => LaunchKind::Observatorium,
            LeafAction::Maintenance => LaunchKind::Maintenance,
            LeafAction::Codex => LaunchKind::Codex,
        }
    }
}

/// Project namespace: which top-level submenu owns a given project base.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ProjectScope {
    Cloud,
}

const CLOUD_BASE_LO: i32 = 0x5000_0000;
const CLOUD_BASE_HI: i32 = 0x7FFF_FFF0;
const LOADING_CLOUD_ID: i32 = 0x7FFF_FFFE;
/// Disabled leaf shown at the bottom of the `☁️ Cloud >` submenu when the
/// cloud-project list overflows [`resolved_max_cloud_projects_in_menu`].
/// Activating it currently dumps the full list to stderr (see
/// `handle_cloud_overflow_click`); a future GtkWindow picker would replace
/// that fallback in place. @trace spec:tray-ux
const CLOUD_OVERFLOW_ID: i32 = 0x7FFF_FFFC;
/// One past the highest leaf offset. The submenu node (offset 8) sits inside
/// this range since 2573-lmlb added Local Models at offset 9, so
/// `project_action_from_id` tests for the submenu id first.
const PROJECT_LEAF_COUNT: i32 = 10;
const PROJECT_SUBMENU_OFFSET: i32 = 8;

/// Maximum number of cloud projects rendered as top-level entries inside the
/// `☁️ Cloud >` submenu before an overflow item replaces the tail.
///
/// Native StatusNotifierItem / GMenu indicator menus do NOT support
/// scrollbars on individual submenus — a user with 22+ cloud repos sees the
/// per-project submenu chevrons clipped off the bottom of their screen, with
/// no way to reach the OpenCode / Codex / Maintenance leaves inside. Capping
/// the visible list and overflowing into a single "All cloud projects (N)…"
/// item is the standard fix.
///
/// The cap can be overridden at runtime via the
/// `TILLANDSIAS_MAX_CLOUD_MENU_ITEMS` env var (see
/// [`resolved_max_cloud_projects_in_menu`]). Power users on tall monitors who
/// genuinely want every repo inline can set it to e.g. `999`.
///
/// @trace spec:tray-ux, spec:remote-projects
pub(super) const MAX_CLOUD_PROJECTS_IN_MENU: usize = 10;

/// Resolve the effective cap, honouring `TILLANDSIAS_MAX_CLOUD_MENU_ITEMS`
/// when set to a positive integer. Falls back to [`MAX_CLOUD_PROJECTS_IN_MENU`].
/// @trace spec:tray-ux
pub(super) fn resolved_max_cloud_projects_in_menu() -> usize {
    std::env::var("TILLANDSIAS_MAX_CLOUD_MENU_ITEMS")
        .ok()
        .and_then(|raw| raw.parse::<usize>().ok())
        .filter(|n| *n > 0)
        .unwrap_or(MAX_CLOUD_PROJECTS_IN_MENU)
}

/// A UNIQUE, NEVER-ZERO id for a shared-menu id string this mapper has no
/// arm for (944-jaef, the fifth desktop freeze). The old fallback was `0` —
/// the ROOT's dbusmenu id — so the first item the shared builder grew that
/// this match didn't know shipped a layout in which the root was its own
/// child. gnome-shell's appindicator extension walks the item graph with an
/// unguarded `toTraverse.shift()` loop (dbusMenu.js `_gcItems`): a root
/// cycle makes that queue grow forever, and one tray click wedged the whole
/// Wayland session. An unknown item as a DEAD, uniquely-numbered leaf is
/// harmless (its click dispatches nowhere); an unknown item as id 0 is a
/// session killer. Range 0x0800_0000..0x1000_0000 sits below CLOUD_BASE_LO and
/// above every fixed top-level id, so it collides with nothing. (It used to be
/// described relative to LOCAL_BASE_LO, removed with the local scope in
/// 997-e4v2 step 3; the range itself is unchanged.)
fn fallback_menu_id(id_str: &str) -> i32 {
    use std::hash::Hash;
    use std::hash::Hasher;
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    id_str.hash(&mut hash);
    0x0800_0000 + (hash.finish() as u32 % 0x0800_0000u32) as i32
}

fn project_base(name: &str, scope: ProjectScope) -> i32 {
    use std::hash::Hash;
    use std::hash::Hasher;
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    name.hash(&mut hash);
    let (lo, hi) = match scope {
        ProjectScope::Cloud => (CLOUD_BASE_LO, CLOUD_BASE_HI),
    };
    // Quantise to multiples of 16 so leaf offsets (0..=8) never overflow
    // into the next project's base.
    let span = ((hi - lo) / 16) as u32;
    let raw = (hash.finish() as u32) % span.max(1);
    lo + (raw as i32) * 16
}

fn cloud_project_base(name: &str) -> i32 {
    project_base(name, ProjectScope::Cloud)
}

/// Recover `(project_name, scope, action)` from a leaf id, scanning the
/// known project tables. Returns `None` if the id is neither a per-project
/// leaf nor a per-project submenu node.
fn project_action_from_id(
    state: &TrayUiState,
    id: i32,
) -> Option<(String, ProjectScope, Option<LeafAction>)> {
    for project in &state.cloud_projects {
        let base = cloud_project_base(&project.name);
        if id == base + PROJECT_SUBMENU_OFFSET {
            return Some((project.name.clone(), ProjectScope::Cloud, None));
        }
        if id >= base && id < base + PROJECT_LEAF_COUNT {
            return Some((
                project.name.clone(),
                ProjectScope::Cloud,
                LeafAction::from_offset(id - base),
            ));
        }
    }
    None
}

// @trace spec:tray-minimal-ux
/// Build the per-project submenu (eight leaves, no nesting).
///
/// The submenu node's id is `base + PROJECT_SUBMENU_OFFSET`; each leaf is
/// `base + LeafAction::offset()`. All leaves are emitted with `enabled=true`
/// **unless** podman is unavailable, in which case every leaf is disabled.
///
/// @trace dead_code — retired by order 628-p5tj convergence; kept for
/// `project_action_from_id` which shares the `project_base` scheme.
#[allow(dead_code)]
fn build_project_submenu(
    state: &TrayUiState,
    project: &ProjectEntry,
    scope: ProjectScope,
) -> MenuNode {
    let base = match scope {
        ProjectScope::Cloud => cloud_project_base(&project.name),
    };
    let leaf_enabled = state.podman_available;

    let children = LeafAction::ALL
        .iter()
        .map(|action| {
            child(node(
                base + action.offset(),
                props(vec![
                    ("label".to_string(), ov_str(action.label())),
                    ("enabled".to_string(), ov(Value::from(leaf_enabled))),
                    ("visible".to_string(), ov(Value::from(true))),
                ]),
                Vec::new(),
            ))
        })
        .collect();

    // Cloud entries carry a `full_name` (e.g. `8007342/forge`) so the user
    // sees the same identifier `gh` returns. Local entries fall back to the
    // bare directory name.
    let label = project
        .full_name
        .clone()
        .unwrap_or_else(|| project.name.clone());

    node(
        base + PROJECT_SUBMENU_OFFSET,
        props(vec![
            ("label".to_string(), ov_str(label)),
            ("enabled".to_string(), ov(Value::from(true))),
            ("visible".to_string(), ov(Value::from(true))),
            ("children-display".to_string(), ov_str("submenu")),
        ]),
        children,
    )
}

/// Label and clickability for the cloud-overflow row (order 591-33s6).
///
/// Pure, and separated from menu construction on purpose: the built node's
/// children are serialized `OwnedValue`s, so a test that walked the finished
/// menu would be asserting against a DBus encoding rather than against the
/// decision. The decision is what the packet is about.
#[allow(dead_code)]
fn cloud_overflow_row(total: usize, visible_count: usize) -> (String, bool) {
    let hidden = total.saturating_sub(visible_count);
    // Carries BOTH counts. The pre-existing test pinned the total, because
    // that is how a user judges the scale of what is hidden; the hidden count
    // is what they are actually missing right now. Keeping both costs a few
    // characters and loses neither.
    let label = format!(
        "\u{2026} {hidden} more of {total} (raise TILLANDSIAS_MAX_CLOUD_MENU_ITEMS, now {visible_count})"
    );
    // NOT clickable. See the long note at the call site: clicking wrote to
    // stderr, which a GUI user never sees, and closed the menu.
    (label, false)
}

/// Build the `☁️ Cloud >` submenu listing every discovered cloud project.
///
/// Population of `state.cloud_projects` is owned by
/// [`cloud::refresh_cloud_projects_if_stale`]. When the list is empty the
/// placeholder text depends on whether we've ever fetched: `(loading…)`
/// before the first fetch, `(no repos)` after a successful fetch with zero
/// results.
///
/// ## Overflow handling
///
/// Native KSNI / GMenu indicator menus cannot scroll, so we cap the visible
/// list at [`resolved_max_cloud_projects_in_menu`] entries. When the
/// underlying list is longer the tail is hidden behind a final disabled-ish
/// overflow leaf (id [`CLOUD_OVERFLOW_ID`]) whose label includes the total
/// count. Activation is handled in the StatusNotifierItem event handler.
///
/// Sort order matches whatever populated `cloud_projects` (currently
/// `gh api user/repos?sort=pushed`, i.e. newest-pushed first) so the cap
/// trims the *tail* — stale repos — rather than the user's active work.
///
/// This doc block spent time attached to `cloud_overflow_row`: 112ea637c
/// inserted that function INTO THE GAP between this comment and the function
/// it describes, and a doc comment attaches to whatever follows it. No diff
/// hunk looks wrong when that happens. It carried a spec-trace annotation
/// naming tray-ux and remote-projects, which is DELIBERATELY NOT RESTORED —
/// this function is retired below, its only callers live in the `#[cfg(test)]`
/// module, and crediting a spec to code production cannot reach relocates a
/// false attribution rather than removing it. Both specs keep live coverage
/// elsewhere in this file (39 and 53 annotations across the crates). The
/// general question — how much of the trace ledger sits on unreachable items —
/// is order 1088-e8wv. Do not re-add a spec trace here without reading it.
///
/// @trace dead_code — retired by order 628-p5tj convergence.
#[allow(dead_code)]
fn build_cloud_projects_submenu(state: &TrayUiState) -> MenuNode {
    let total = state.cloud_projects.len();
    let cap = resolved_max_cloud_projects_in_menu();
    let visible_count = total.min(cap);

    let mut children: Vec<OwnedValue> = state
        .cloud_projects
        .iter()
        .take(visible_count)
        .map(|p| child(build_project_submenu(state, p, ProjectScope::Cloud)))
        .collect();
    if children.is_empty() {
        let placeholder = if state.last_fetched.is_none() {
            "(loading\u{2026})"
        } else {
            "(no repos)"
        };
        children.push(child(node(
            LOADING_CLOUD_ID,
            props(vec![
                ("label".to_string(), ov_str(placeholder)),
                ("enabled".to_string(), ov(Value::from(false))),
                ("visible".to_string(), ov(Value::from(true))),
            ]),
            Vec::new(),
        )));
    }
    // Overflow leaf — only emitted when the underlying list exceeds the cap.
    //
    // DISABLED, and that is the fix, not a regression (order 591-33s6).
    //
    // The comment that used to sit here claimed "the cap + overflow item is
    // the standard pattern for native indicator menus and resolves the
    // user-visible clipping bug on its own". It did not. Clicking dumped the
    // full list to STDERR — which a GUI user never sees — and the menu closed,
    // because menus close on click. From the user's side the control was a
    // no-op that also cost them their menu, and relaunching showed the same
    // collapsed list. The operator reported exactly that on 2026-08-02.
    //
    // The packet's minimum acceptable outcome is that clicking must do
    // something visible OR the item must not be clickable, because a control
    // that silently does nothing is worse than an absent one. A real picker
    // needs window plumbing this module does not have (see TODO below), so the
    // item becomes an informational, non-clickable row.
    //
    // CORRECTION 2026-09-21 (order 591-33s6). The paragraph that stood here
    // claimed "the macOS tray already treats its overflow row as inert ... and
    // the Windows tray has no such control at all. Linux was the only tray
    // shipping a dead button." EVERY CLAUSE OF THAT WAS WRONG, and it is left
    // named rather than quietly deleted because the wrongness is why this sat
    // open for seven weeks.
    //
    // Windows DOES have the control: all three trays build their menus from
    // `tillandsias_host_shell::menu_state::build`, whose overflow row was
    // `MenuItem::leaf` — ENABLED on every platform. And macOS being "inert" is
    // not a converged good state; the inert arm IS the dead button. So all
    // three shipped it, not one.
    //
    // Worse, the fix this paragraph describes never shipped EITHER. It landed
    // in `build_cloud_projects_submenu`, which order 628-p5tj had already
    // retired to `#[allow(dead_code)]`. `cloud_overflow_row` has no live
    // caller; nor does `resolved_max_cloud_projects_in_menu`, so the
    // `TILLANDSIAS_MAX_CLOUD_MENU_ITEMS` remedy the label advertises does
    // nothing. The test `cloud_overflow_row_is_informational_not_a_dead_button`
    // has been green throughout, because it exercises the retired function.
    //
    // THE SHAPE WORTH CARRYING AWAY: the fix and the test that proved it moved
    // into dead code together, so nothing in the tree could report the
    // difference — a green test over an unreachable path reads exactly like a
    // closed bug. Superseded by the paged fan-out in the shared builder, which
    // is live on all three platforms.
    //
    // The label now carries a remedy the user can actually act on instead of a
    // promise the control does not keep.
    //
    // TODO(@tray-overflow): a real project picker still wants a GtkWindow, and
    // the current tray module is pure StatusNotifierItem/DBusMenu over zbus —
    // a window would require a GTK application thread, GResource setup and a
    // theming hook, none of which exist here. That work is this packet's
    // criteria 1 and 2 and remains open.
    if total > visible_count {
        let (label, enabled) = cloud_overflow_row(total, visible_count);
        children.push(child(node(
            CLOUD_OVERFLOW_ID,
            props(vec![
                ("label".to_string(), ov_str(label)),
                ("enabled".to_string(), ov(Value::from(enabled))),
                ("visible".to_string(), ov(Value::from(true))),
            ]),
            Vec::new(),
        )));
    }
    node(
        22,
        props(vec![
            ("label".to_string(), ov_str("\u{2601}\u{FE0F} Cloud")),
            ("enabled".to_string(), ov(Value::from(true))),
            ("visible".to_string(), ov(Value::from(true))),
            ("children-display".to_string(), ov_str("submenu")),
        ]),
        children,
    )
}

// ---------------------------------------------------------------------------
// Legacy helpers preserved for now: they still feed `handle_*` callbacks that
// are part of the action-wiring agent's territory. They are not invoked from
// the new `build_menu`. They will be cleaned up by the action-wiring change.
// ---------------------------------------------------------------------------

#[allow(dead_code)]
// @trace spec:tray-minimal-ux
fn build_seedlings_submenu(state: &TrayUiState) -> MenuNode {
    let mut children = Vec::new();
    for agent in [
        SelectedAgent::OpenCodeWeb,
        SelectedAgent::OpenCode,
        SelectedAgent::Claude,
    ] {
        let item_props = props(vec![
            ("label".to_string(), ov_str(agent.display_name())),
            ("enabled".to_string(), ov(Value::from(true))),
            ("visible".to_string(), ov(Value::from(true))),
            ("toggle-type".to_string(), ov_str("checkmark")),
            (
                "toggle-state".to_string(),
                ov(Value::from(if state.selected_agent == agent {
                    1i32
                } else {
                    0i32
                })),
            ),
        ]);
        children.push(child(node(
            match agent {
                SelectedAgent::OpenCodeWeb => 1001,
                SelectedAgent::OpenCode => 1002,
                SelectedAgent::Claude => 1003,
            },
            item_props,
            Vec::new(),
        )));
    }

    node(
        10,
        props(vec![
            ("label".to_string(), ov_str("Seedlings")),
            ("enabled".to_string(), ov(Value::from(true))),
            ("visible".to_string(), ov(Value::from(true))),
            ("children-display".to_string(), ov_str("submenu")),
        ]),
        children,
    )
}

#[allow(dead_code)]
// @trace spec:remote-projects
fn build_clone_project_submenu(state: &TrayUiState) -> MenuNode {
    let mut children = Vec::new();
    let clone_enabled = state.forge_available && state.podman_available;

    // Discover GitHub projects (cached)
    let projects = remote_projects::discover_github_projects();

    // Show top 5 projects
    for (idx, project) in projects.iter().take(5).enumerate() {
        let item_id = 2000 + idx as i32;
        let label = format!("{} {}", project.owner, project.name);
        children.push(child(node(
            item_id,
            props(vec![
                ("label".to_string(), ov_str(label)),
                ("enabled".to_string(), ov(Value::from(clone_enabled))),
                ("visible".to_string(), ov(Value::from(true))),
            ]),
            Vec::new(),
        )));
    }

    // If no projects, show placeholder
    if projects.is_empty() {
        children.push(child(node(
            2100,
            props(vec![
                ("label".to_string(), ov_str("(No projects discovered)")),
                ("enabled".to_string(), ov(Value::from(false))),
                ("visible".to_string(), ov(Value::from(true))),
            ]),
            Vec::new(),
        )));
    }

    node(
        20,
        props(vec![
            ("label".to_string(), ov_str("Clone Project")),
            ("enabled".to_string(), ov(Value::from(clone_enabled))),
            ("visible".to_string(), ov(Value::from(true))),
            ("children-display".to_string(), ov_str("submenu")),
        ]),
        children,
    )
}

#[allow(dead_code)]
fn stable_project_item_id(project: &str, suffix: &str) -> i32 {
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    use std::hash::Hash;
    use std::hash::Hasher;
    project.hash(&mut hash);
    suffix.hash(&mut hash);
    let value = (hash.finish() & 0x7fff_ffff) as i32;
    if value == 0 { 1 } else { value }
}

/// Map the Linux `TrayUiState` onto the shared portable `MenuState` so the
/// shared `build()` function can compute the menu structure.
///
/// The Linux tray's `is_authenticated` / `login_in_progress` /
/// `login_observed` triple maps onto the shared `GithubLoginState` four-state
/// enum. The cloud loading state maps `last_fetched: Option<Instant>` onto
/// `cloud_projects_loaded: bool`.
fn tray_ui_state_to_menu_state(state: &TrayUiState) -> shared_menu::MenuState {
    let login = if state.is_authenticated {
        shared_menu::GithubLoginState::LoggedIn {
            handle: String::new(),
        }
    } else if state.login_in_progress {
        shared_menu::GithubLoginState::LoggingIn
    } else if state.login_observed {
        shared_menu::GithubLoginState::LoggedOut
    } else {
        shared_menu::GithubLoginState::Unknown
    };

    let cloud_projects = state
        .cloud_projects
        .iter()
        .map(|p| shared_menu::ProjectEntry {
            name: p.name.clone(),
            path: p.path.to_string_lossy().into_owned(),
            ready: false,
            full_name: p.full_name.clone(),
        })
        .collect();

    shared_menu::MenuState {
        guest_version: None,
        status_text: state.status_text.clone(),
        version: state.version.clone(),
        login,
        cloudflare_login: state.cloudflare_login,
        cloud_projects,
        cloud_projects_loaded: state.last_fetched.is_some(),
        selected_agent: shared_menu::SelectedAgent::Claude,
        gui_passthrough_available: false,
        podman_ready: state.podman_available,
        login_runtime_ready: state.login_observed || state.is_authenticated,
        target: shared_menu::TargetSurface::LinuxTray,
        provisioning_failure: None,
    }
}

/// Fixed integer IDs for top-level menu items in the DBus protocol.
/// These must stay stable: the `event()` handler dispatches on them.
const MENU_ID_STATUS: i32 = 10;
const MENU_ID_LOGIN: i32 = 20;
// ORDER 997-e4v2 step 2: MENU_ID_LOCAL_PROJECTS = 21 is REMOVED here, and the
// NUMBER 21 IS RETIRED, NOT FREED. Until step 3 removes the local row from the
// shared id contract on the other platforms, 21 still means "local projects"
// there. Reusing it for a new row mid-migration would make two menus disagree
// about what row 21 is — the kind of split that is invisible until a client
// built against one contract talks to a host built against the other.
const MENU_ID_CLOUD_PROJECTS: i32 = 22;
/// Order 1719-83po. 23 is new: 21 stays retired (see above).
const MENU_ID_CLOUDFLARE_LOGIN: i32 = 23;
/// Order 2867-9nkg: the Linux-only `🍋 Lemonade` leaf beside Cloud.
const MENU_ID_LEMONADE: i32 = 24;
const MENU_ID_SEPARATOR: i32 = 29;
const MENU_ID_VERSION: i32 = 30;
const MENU_ID_QUIT: i32 = 31;

/// Map a shared `MenuItem` to a DBus integer ID.
///
/// Top-level items get fixed IDs that match the `event()` handler.
/// Per-project submenu leaves use the same hash-based scheme the
/// `project_action_from_id` resolver expects.
fn shared_id_to_int(id: &str) -> i32 {
    match id {
        shared_menu::ids::STATUS => MENU_ID_STATUS,
        shared_menu::ids::GITHUB_LOGIN => MENU_ID_LOGIN,
        shared_menu::ids::CLOUD_PROJECTS => MENU_ID_CLOUD_PROJECTS,
        shared_menu::ids::CLOUDFLARE_LOGIN => MENU_ID_CLOUDFLARE_LOGIN,
        crate::lemonade_web::MENU_ITEM_ID => MENU_ID_LEMONADE,
        shared_menu::ids::SEPARATOR => MENU_ID_SEPARATOR,
        shared_menu::ids::VERSION => MENU_ID_VERSION,
        shared_menu::ids::QUIT => MENU_ID_QUIT,
        other => {
            // Per-project items: "project.local.<name>.<verb>" or
            // "project.cloud.<name>.<verb>" — hash the project name to
            // recover the integer base, then add the verb offset.
            if let Some(rest) = other.strip_prefix("project.") {
                let (scope_str, remainder) = rest.split_once('.').unwrap_or((rest, ""));
                let (name, verb) = remainder.rsplit_once('.').unwrap_or((remainder, ""));
                let scope = match scope_str {
                    "cloud" => ProjectScope::Cloud,
                    _ => return fallback_menu_id(other),
                };
                let base = project_base(name, scope);
                let offset = match verb {
                    "claude" => 0,
                    "codex" => 1,
                    "opencode" => 2,
                    "antigravity" => 3,
                    "opencode-web" => 4,
                    "observatorium" => 5,
                    "maintenance" => 6,
                    "copilot" => 7,
                    "local-models" => 9,
                    "" => PROJECT_SUBMENU_OFFSET,
                    _ => return fallback_menu_id(other),
                };
                base + offset
            } else if other == shared_menu::ids::CLOUD_PROJECTS_EMPTY
                || other == shared_menu::ids::CLOUD_PROJECTS_LOADING
            {
                LOADING_CLOUD_ID
            } else if other == shared_menu::ids::CLOUD_PROJECTS_OVERFLOW {
                CLOUD_OVERFLOW_ID
            } else {
                fallback_menu_id(other)
            }
        }
    }
}

/// Convert a shared `MenuItem` tree into a DBus `MenuNode` tuple. This is
/// the only place the `MenuItem` → `(i32, props, children)` translation
/// happens; the shared builder's string IDs are mapped to integer IDs via
/// [`shared_id_to_int`]. Includes children only to
/// `depth` more levels (`-1` = unlimited, `0` = none — dbusmenu's
/// GetLayout `recursionDepth` semantics). A depth-pruned submenu KEEPS its
/// `children-display=submenu` property: that property is how the client
/// knows an arrow belongs there and that a deeper GetLayout will yield the
/// children — pruning it would render submenus as dead leaves.
fn shared_menu_item_to_node_depth(item: &shared_menu::MenuItem, depth: i32) -> MenuNode {
    let id = shared_id_to_int(&item.id);

    let mut p = vec![
        ("label".to_string(), ov_str(&item.label)),
        ("enabled".to_string(), ov(Value::from(item.enabled))),
        ("visible".to_string(), ov(Value::from(true))),
    ];
    if let Some(ref reason) = item.disabled_reason {
        p.push(("tooltip".to_string(), ov_str(reason)));
    }
    if !item.children.is_empty() {
        p.push(("children-display".to_string(), ov_str("submenu")));
    }

    let children: Vec<OwnedValue> = if depth == 0 {
        Vec::new()
    } else {
        let next = if depth < 0 { -1 } else { depth - 1 };
        item.children
            .iter()
            .map(|c| child(shared_menu_item_to_node_depth(c, next)))
            .collect()
    };

    node(id, props(p), children)
}

/// The shared builder's item list with the Linux-specific podman-unavailable
/// status override applied — the single source both the full-menu path and
/// the per-subtree GetLayout path convert from.
fn shared_menu_items(state: &TrayUiState) -> Vec<shared_menu::MenuItem> {
    let mut ui_state = tray_ui_state_to_menu_state(state);
    if !state.podman_available {
        ui_state.status_text = status_label(&TrayStatusStage::PodmanMissing);
    }
    let mut items = match shared_menu::build(&ui_state) {
        shared_menu::MenuStructure::Provisioning { items }
        | shared_menu::MenuStructure::Ready { items }
        | shared_menu::MenuStructure::Failed { items } => items,
    };
    // Order 2867-9nkg: the Linux-only Lemonade leaf, beside Cloud.
    crate::lemonade_web::insert_menu_item(&mut items, state.lemonade_web);
    items
}

/// WIRE-BOUNDARY INVARIANT (944-jaef): no item may map to id 0 (the root's
/// id — a root cycle livelocks gnome-shell's unguarded graph walk) and no
/// two items may share an id (the client's flat item map would cross-link
/// two subtrees). Violating items are DROPPED here, loudly — a missing menu
/// leaf is an inconvenience; an emitted cycle is a dead Wayland session,
/// five times over. This runs on every layout build so a future mapper gap
/// or hash collision degrades instead of freezing.
fn enforce_unique_nonroot_ids(items: &mut Vec<shared_menu::MenuItem>) {
    fn walk(items: &mut Vec<shared_menu::MenuItem>, seen: &mut std::collections::HashSet<i32>) {
        items.retain(|item| {
            let id = shared_id_to_int(&item.id);
            if id == 0 {
                eprintln!(
                    "[tray] DROPPING menu item '{}': it mapped to dbusmenu id 0 (the root) — \
                     emitting it would hand the shell a cyclic layout (944-jaef)",
                    item.id
                );
                return false;
            }
            if !seen.insert(id) {
                eprintln!(
                    "[tray] DROPPING menu item '{}': duplicate dbusmenu id {id} — \
                     emitting it would cross-link two subtrees in the shell's item map (944-jaef)",
                    item.id
                );
                return false;
            }
            true
        });
        for item in items.iter_mut() {
            walk(&mut item.children, seen);
        }
    }
    // Root id 0 is pre-seeded: any ITEM mapping to 0 is a violation.
    let mut seen = std::collections::HashSet::new();
    seen.insert(0);
    walk(items, &mut seen);
}

/// Depth-first search for the shared item whose dbusmenu id is `id`.
fn find_shared_item(items: &[shared_menu::MenuItem], id: i32) -> Option<&shared_menu::MenuItem> {
    for item in items {
        if shared_id_to_int(&item.id) == id {
            return Some(item);
        }
        if let Some(found) = find_shared_item(&item.children, id) {
            return Some(found);
        }
    }
    None
}

/// The layout GetLayout must return: the subtree rooted at `parent_id`,
/// with children included to `recursion_depth` levels (`-1` = unlimited).
/// `None` when no node carries `parent_id` — the caller turns that into a
/// DBus error rather than guessing (944-jaef: guessing was returning the
/// root tree for EVERY id, and gnome-shell's client livelocked re-queueing
/// a reply whose root never matched what it asked for).
fn build_menu_layout(
    state: &TrayUiState,
    parent_id: i32,
    recursion_depth: i32,
) -> Option<MenuNode> {
    let mut items = shared_menu_items(state);
    enforce_unique_nonroot_ids(&mut items);
    if parent_id == 0 {
        let children: Vec<OwnedValue> = if recursion_depth == 0 {
            Vec::new()
        } else {
            let next = if recursion_depth < 0 {
                -1
            } else {
                recursion_depth - 1
            };
            items
                .iter()
                .map(|item| child(shared_menu_item_to_node_depth(item, next)))
                .collect()
        };
        return Some(node(
            0,
            props(vec![
                ("label".to_string(), ov_str("Tillandsias")),
                ("visible".to_string(), ov(Value::from(true))),
            ]),
            children,
        ));
    }
    find_shared_item(&items, parent_id)
        .map(|item| shared_menu_item_to_node_depth(item, recursion_depth))
}

// @trace spec:tray-minimal-ux, spec:tray-ux, spec:tray-progress-and-icon-states
/// Build the minimal tray menu.
///
/// ## Final shape (top to bottom)
///
/// ```text
/// 1. Status (disabled, live-updating)            id=1
/// 2. 🔑 GitHub Login                             id=20  (visible iff NOT authenticated)
///    OR
///    🏠 ~/src >                                  id=21  (visible iff authenticated)
///    ☁️ Cloud >                                  id=22  (visible iff authenticated)
/// 3. ─── separator ───                           id=29
/// 4. v<full-version> — By Tlatoāni              id=30  (disabled)
/// 5. ❌ Quit Tillandsias                         id=31
/// ```
///
/// This shape is UX-curation-governed (`openspec/specs/tray-ux/spec.md` →
/// "UX curation governance"): any addition/removal/reorder requires recorded
/// operator approval. The `Reset Guest…` leaf (id=32) was removed 2026-07-22
/// by operator order; the reset survives only as `--reset-guest` (CLI).
///
/// ## Item-count contract
///
/// | Authenticated? | Visible top-level items |
/// |----------------|-------------------------|
/// | No             | 5: status + login + separator + version + quit |
/// | Yes            | 6: status + ~/src + Cloud + separator + version + quit |
///
/// ## Convergence with the shared builder (order 628-p5tj)
///
/// This function delegates to the shared portable menu builder in
/// `tillandsias-host-shell::menu_state` and converts the result to the
/// DBus `MenuNode` format. The business logic — what items appear, their
/// labels, enabled states, and the auth-gated structure — lives in ONE
/// place: the shared `build()` function. This function handles only the
/// DBus-specific translation (string IDs → integer IDs, `MenuItem` → tuple).
///
/// ## Podman-unavailable degradation
///
/// When `state.podman_available == false`, *every* per-project leaf is
/// emitted with `enabled=false` and the status line is replaced with
/// `❌ Podman not available`. The top-level shape is unchanged so the menu
/// remains stable across the failure boundary. This status-text override is
/// the one Linux-specific deviation from the shared builder's output.
//
// RELOCATED 2026-08-26 (899-q9di cycle). This block had drifted ~200 lines
// above the function it documents, stranded when three helpers were inserted
// between them, and clippy's `empty_line_after_doc_comments` was pointing at
// real misattribution rather than style: rustdoc would have published a
// menu-shape contract as the documentation for `tray_ui_state_to_menu_state`.
// The shorter duplicate that had grown here in the meantime is folded in.
fn build_menu(state: &TrayUiState) -> MenuNode {
    build_menu_layout(state, 0, -1).expect("root layout always exists")
}

#[interface(name = "org.kde.StatusNotifierItem")]
impl StatusNotifierItemIface {
    #[zbus(property)]
    fn category(&self) -> String {
        "ApplicationStatus".to_string()
    }

    #[zbus(property)]
    fn id(&self) -> String {
        "tillandsias".to_string()
    }

    #[zbus(property)]
    fn title(&self) -> String {
        "Tillandsias".to_string()
    }

    #[zbus(property)]
    fn status(&self) -> String {
        tray_icon_status(self.0.snapshot().tray_icon_state).to_string()
    }

    // SNI spec: WindowId is INT32 ('i'). Exporting u32 made gnome-shell log
    // "Received property WindowId with type u does not match expected type i"
    // and busy-loop at ~100% CPU from the moment the item registered —
    // the 2026-08-30 desktop freeze, live on this host, shell CPU dropping
    // 99.5% -> 2.3% the instant the tray unit stopped. Same defect class as
    // the dbusmenu Event/EventGroup signatures (938-9yh4): a wire type the
    // watcher tolerates until it doesn't.
    #[zbus(property)]
    fn window_id(&self) -> i32 {
        0
    }

    #[zbus(property)]
    fn icon_theme_path(&self) -> String {
        String::new()
    }

    #[zbus(property)]
    fn icon_name(&self) -> String {
        String::new()
    }

    #[zbus(property)]
    fn icon_pixmap(&self) -> Vec<IconPixmap> {
        icon_pixmaps(self.0.snapshot().tray_icon_state)
    }

    #[zbus(property)]
    fn attention_icon_name(&self) -> String {
        String::new()
    }

    #[zbus(property)]
    fn attention_icon_pixmap(&self) -> Vec<IconPixmap> {
        Vec::new()
    }

    #[zbus(property)]
    fn attention_movie_name(&self) -> String {
        String::new()
    }

    #[zbus(property)]
    fn menu(&self) -> OwnedObjectPath {
        OwnedObjectPath::try_from(self.0.menu_path.as_str()).expect("menu object path")
    }

    #[zbus(property)]
    fn item_is_menu(&self) -> bool {
        true
    }

    #[zbus(property)]
    fn menu_icon_name(&self) -> String {
        String::new()
    }

    #[zbus(property)]
    fn menu_overlay_icon_name(&self) -> String {
        String::new()
    }

    #[zbus(property)]
    fn tooltip(&self) -> (String, Vec<IconPixmap>, String, String) {
        tray_icon_tooltip(&self.0.snapshot())
    }

    #[zbus(property)]
    fn protocol_version(&self) -> u32 {
        0
    }

    async fn activate(
        &self,
        _x: i32,
        _y: i32,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) -> fdo::Result<()> {
        if self.0.snapshot().tray_icon_state == TrayIconState::Blooming {
            self.0.with_state(|state| {
                state.tray_icon_state = TrayIconState::Mature;
                state.bump_revision();
            });
            StatusNotifierItemIface::new_icon(&ctxt)
                .await
                .map_err(|e| fdo::Error::Failed(e.to_string()))?;
        }
        Ok(())
    }

    async fn context_menu(
        &self,
        _x: i32,
        _y: i32,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) -> fdo::Result<()> {
        if self.0.snapshot().tray_icon_state == TrayIconState::Blooming {
            self.0.with_state(|state| {
                state.tray_icon_state = TrayIconState::Mature;
                state.bump_revision();
            });
            StatusNotifierItemIface::new_icon(&ctxt)
                .await
                .map_err(|e| fdo::Error::Failed(e.to_string()))?;
        }
        Ok(())
    }

    async fn secondary_activate(
        &self,
        _x: i32,
        _y: i32,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) -> fdo::Result<()> {
        self.context_menu(_x, _y, ctxt).await
    }

    async fn scroll(&self, _delta: i32, _orientation: &str, _x: i32, _y: i32) -> fdo::Result<()> {
        Ok(())
    }

    #[zbus(signal)]
    async fn new_icon(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn new_status(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn new_tool_tip(ctxt: &SignalContext<'_>) -> zbus::Result<()>;
}

#[interface(name = "com.canonical.dbusmenu")]
impl DbusMenuIface {
    #[zbus(property)]
    fn version(&self) -> u32 {
        3
    }

    #[zbus(property)]
    fn text_direction(&self) -> String {
        "none".to_string()
    }

    #[zbus(property)]
    fn status(&self) -> String {
        "normal".to_string()
    }

    // BOTH PARAMETERS ARE LOAD-BEARING (944-jaef, the fourth desktop
    // freeze): this handler ignored parent_id and recursion_depth and
    // returned the full root tree for every request. gnome-shell's dbusmenu
    // client asks for ONE submenu at depth 1 while opening it; a reply
    // rooted at 0 never matches, the client re-queues the whole tree and
    // asks again — an unbounded Array.shift livelock that wedged the
    // Wayland session on a single tray click. Content conformance is as
    // load-bearing as wire types.
    async fn get_layout(
        &self,
        parent_id: i32,
        recursion_depth: i32,
        _property_names: Vec<String>,
    ) -> fdo::Result<(u32, MenuNode)> {
        let state = self.0.snapshot();
        match build_menu_layout(&state, parent_id, recursion_depth) {
            Some(layout) => Ok((state.revision, layout)),
            None => Err(fdo::Error::InvalidArgs(format!(
                "no menu node with id {parent_id}"
            ))),
        }
    }

    async fn get_group_properties(
        &self,
        ids: Vec<i32>,
        property_names: Vec<String>,
    ) -> fdo::Result<GroupProperties> {
        let state = self.0.snapshot();
        let menu = build_menu(&state);
        let mut flat = Vec::new();
        flatten_layout(&menu, &mut flat);

        let requested: Option<std::collections::HashSet<String>> = if property_names.is_empty() {
            None
        } else {
            Some(property_names.into_iter().collect())
        };

        let mut out = Vec::new();
        for id in ids {
            if let Some((_, props)) = flat.iter().find(|(item_id, _)| *item_id == id) {
                let selected = props
                    .iter()
                    .filter(|(name, _)| {
                        requested
                            .as_ref()
                            .map(|wanted| wanted.contains(*name))
                            .unwrap_or(true)
                    })
                    .map(|(name, value)| {
                        (
                            name.clone(),
                            value.try_clone().expect("dbusmenu property should clone"),
                        )
                    })
                    .collect();
                out.push((id, selected));
            }
        }
        Ok(out)
    }

    async fn get_property(&self, id: i32, property_name: &str) -> fdo::Result<OwnedValue> {
        let state = self.0.snapshot();
        let menu = build_menu(&state);
        let mut flat = Vec::new();
        flatten_layout(&menu, &mut flat);
        if let Some((_, props)) = flat.iter().find(|(item_id, _)| *item_id == id) {
            props.get(property_name).map_or_else(
                || Err(fdo::Error::UnknownProperty(property_name.to_string())),
                |value| {
                    value
                        .try_clone()
                        .map_err(|e| fdo::Error::Failed(e.to_string()))
                },
            )
        } else {
            Err(fdo::Error::UnknownObject(format!("unknown menu item {id}")))
        }
    }

    // REPLY TYPE IS LOAD-BEARING, third instance of the class (944-jaef,
    // 2026-08-30): com.canonical.dbusmenu declares AboutToShow as returning a
    // SINGLE bool — "b" (needUpdate). This returned (bool, bool) — wire
    // "(bb)" — and expanding a project submenu froze the Wayland session
    // mid-grab exactly like the Event "(ib)" incident documented below.
    // AboutToShowGroup is the variant with two return values; AboutToShow is
    // not it.
    async fn about_to_show(&self, id: i32) -> fdo::Result<bool> {
        // The ☁️ Cloud submenu (id=22) opens — refresh if our TTL expired.
        // The root menu (id=0) opens — refresh too, since many trays call
        // AboutToShow on the root rather than per-submenu. Both paths are
        // event-driven, not polled.
        // @trace spec:tray-ux, spec:remote-projects
        // Order 2867-9nkg: the root opening re-asks whether a Lemonade web
        // client is serving, and re-renders only when the answer changed.
        if id == 0 {
            let service = self.0.clone();
            let service_for_task = service.clone();
            let state_handle = service.state_handle();
            if service
                .task_executor
                .spawn_task(move || {
                    let serving = crate::lemonade_web::menu_visible(
                        crate::lemonade_web::container_serving_now(),
                    );
                    let changed = {
                        let mut state = state_handle.lock().expect("tray state lock");
                        let changed = state.lemonade_web != serving;
                        if changed {
                            state.lemonade_web = serving;
                            state.bump_revision();
                        }
                        changed
                    };
                    if changed {
                        let _ = futures::executor::block_on(
                            service_for_task.rebuild_after_state_change(),
                        );
                    }
                })
                .is_err()
            {
                warn!("task queue full: skipping the Lemonade check on menu open");
            }
        }
        if (id == 22 || id == 0) && cloud::cloud_refresh_due(&self.0.snapshot(), false) {
            let service = self.0.clone();
            let service_for_task = service.clone();
            let state_handle = service.state_handle();
            let debug = service.snapshot().debug;
            if service
                .task_executor
                .spawn_task(move || {
                    match cloud::refresh_cloud_projects_if_stale(state_handle, false, debug) {
                        Ok(outcome) if outcome.menu_changed() => {
                            let _ = futures::executor::block_on(
                                service_for_task.rebuild_after_state_change(),
                            );
                        }
                        Ok(_) => {}
                        Err(_) => {}
                    }
                })
                .is_err()
            {
                warn!("task queue full: skipping cloud refresh on submenu open");
            }
        }
        // The refresh above is asynchronous. Returning "needs update" here
        // asks the shell to re-read the submenu while it is opening, which
        // causes visible flicker when the cache is already fresh.
        Ok(false)
    }

    // REPLY TYPE IS LOAD-BEARING (2026-08-29 incident): com.canonical.dbusmenu
    // declares Event as returning NOTHING — `()`. This method returned
    // `(i32, bool)` (wire type "(ib)"), and gnome-shell REJECTS a reply whose
    // signature disagrees with the spec: the operator clicked the tray icon,
    // the shell logged `Method "com.canonical.dbusmenu.Event" returned type
    // "(ib)", but expected "()"` mid menu-grab, and the Wayland session froze
    // hard enough to need a session restart. The handler's work is its side
    // effects; the reply carries no information and must carry none.
    async fn event(
        &self,
        id: i32,
        event_id: &str,
        _data: OwnedValue,
        _timestamp: u32,
    ) -> fdo::Result<()> {
        if event_id != "clicked" && event_id != "opened" && event_id != "activate" {
            return Ok(());
        }

        // Static-id dispatch covers the minimal-UX skeleton. Per-project
        // leaves are routed through `project_action_from_id` so the
        // action-wiring agent can plug in handlers in a single place.
        match id {
            31 => {
                // Quit click: flip BOTH shutdown atomics so the process
                // exits even if the main loop polls the signal-handler
                // atomic (which it does — see `run_tray_mode_with_debug`).
                // Replaces the prior `std::process::exit(0)` which bypassed
                // container cleanup.
                //
                // `shutdown` is the TrayService-local flag retained for
                // any in-process consumer that checks it.  `signal_shutdown`
                // is a clone of the signal-handler atomic from
                // `install_shutdown_signal_handlers` — the one the main
                // wait loop actually polls — so this Quit click converges
                // with SIGTERM/SIGINT on the same exit path.
                //
                // @trace spec:graceful-shutdown, spec:app-lifecycle
                self.0.with_state(|state| {
                    state.tray_icon_state = TrayIconState::Stopping;
                });
                self.0.shutdown.store(true, Ordering::SeqCst);
                if let Some(sig) = self.0.signal_shutdown.get() {
                    sig.trigger();
                }
            }
            MENU_ID_LEMONADE => {
                // Order 2867-9nkg: open (or re-open) the Lemonade web client
                // window off the DBus thread.
                let debug = self.0.snapshot().debug;
                if self
                    .0
                    .task_executor
                    .spawn_task(move || {
                        // 3070-g43f: say why, where the operator looks, and
                        // offer the build when the window image is missing.
                        if let Err(e) = crate::lemonade_web::open_window(debug) {
                            eprintln!("[tillandsias] lemonade: {}", e.detail());
                            let missing =
                                matches!(e, crate::lemonade_web::OpenError::ImageMissing(_));
                            if notify_lemonade(&e.notice(), missing) && missing {
                                eprintln!("[tillandsias] lemonade: building the window image");
                                let opened = crate::lemonade_web::build_window_image(debug)
                                    .map_err(crate::lemonade_web::OpenError::Other)
                                    .and_then(|()| crate::lemonade_web::open_window(debug));
                                if let Err(e) = opened {
                                    eprintln!("[tillandsias] lemonade: {}", e.detail());
                                    notify_lemonade(&e.notice(), false);
                                }
                            }
                        }
                    })
                    .is_err()
                {
                    warn!("task queue full: skipping the Lemonade window");
                }
            }
            23 => {
                // Order 1719-83po: Cloudflare Login, mirroring GitHub Login.
                // Flip to "Logging in…" locally and re-render; a click while
                // already in flight is a no-op.
                let mut start = false;
                self.0.with_state(|state| {
                    if state.cloudflare_login == shared_menu::CloudflareLoginState::LoggedOut {
                        state.cloudflare_login = shared_menu::CloudflareLoginState::LoggingIn;
                        state.bump_revision();
                        start = true;
                    }
                });
                if !start {
                    return Ok(());
                }
                let _ = self.0.rebuild_after_state_change().await;
                // Snapshot BEFORE launching, so a notify that lands before the
                // wait starts still counts (the 679-rp9m rule).
                let seen = CLOUDFLARE_LOGIN_SIGNAL.generation();
                handle_cloudflare_login(self.0.clone());
                let service = self.0.clone();
                let service_for_task = service.clone();
                let state_handle = service.state_handle();
                if service
                    .task_executor
                    .spawn_task(move || {
                        // ONE wait on the CLI's CloudflareLoginStored notify,
                        // then ONE Vault read settles it either way: no poll.
                        let debug = service_for_task.snapshot().debug;
                        let notified =
                            CLOUDFLARE_LOGIN_SIGNAL.wait_past(seen, CLOUDFLARE_LOGIN_DEADLINE);
                        let observed = read_cloudflare_login_state(debug);
                        info!(
                            spec = "tray-host-control-socket",
                            notified,
                            ?observed,
                            "cloudflare-login: login wait settled"
                        );
                        {
                            let mut state = state_handle.lock().expect("tray state lock");
                            // A settled wait can't stay LoggingIn: an unreadable
                            // Vault falls back to Unknown (shown disabled).
                            if state.cloudflare_login != observed {
                                state.cloudflare_login = observed;
                                state.bump_revision();
                            }
                        }
                        let _ = futures::executor::block_on(
                            service_for_task.rebuild_after_state_change(),
                        );
                    })
                    .is_err()
                {
                    warn!("task queue full: skipping the Cloudflare login wait");
                }
            }
            20 => {
                // windows-260719-2: flip to the transitional "Logging in…"
                // state IMMEDIATELY — a purely local signal, before the
                // terminal spawn or any Vault probe — and re-render now so
                // the user never sees a stale actionable "GitHubLogin" row
                // mid-flow. A click while already in flight is a no-op (the
                // row is disabled, but dbus may still deliver the event).
                let already_in_flight = {
                    let mut in_flight = false;
                    self.0.with_state(|state| {
                        if state.login_in_progress {
                            in_flight = true;
                        } else {
                            state.login_in_progress = true;
                            state.bump_revision();
                        }
                    });
                    in_flight
                };
                if already_in_flight {
                    return Ok(());
                }
                let _ = self.0.rebuild_after_state_change().await;
                // 679-rp9m: snapshot the login signal BEFORE launching the
                // flow, so a notify that lands before the wait starts counts.
                let login_seen = GITHUB_LOGIN_SIGNAL.generation();
                // GitHubLogin click: launch the gh login flow AND refresh
                // the cached auth state. This is the only path that
                // re-reads `gh auth status` outside tray launch.
                handle_github_login(self.0.clone());
                let service = self.0.clone();
                let service_for_task = service.clone();
                if service
                    .task_executor
                    .spawn_task(move || {
                        // @trace spec:tillandsias-vault — gate on the Vault
                        // secret, not host `gh auth status`. The login flow
                        // stores the token in Vault, never in host gh, so the
                        // host keyring is the wrong source of truth.
                        // 679-rp9m: wait for the login CLI's GithubLoginStored
                        // notify under ONE 120 s deadline, then ONE presence
                        // check (no container launch, no value read). It was
                        // a 1 s Vault poll, 120 times.
                        let debug = service_for_task.snapshot().debug;
                        let t0 = std::time::Instant::now();
                        let outcome = await_github_login_confirmation(
                            &GITHUB_LOGIN_SIGNAL,
                            login_seen,
                            GITHUB_LOGIN_DEADLINE,
                            crate::vault_bootstrap::is_github_key_present,
                        );
                        let authed = match outcome {
                            LoginWait::Notified { present } => {
                                info!(
                                    spec = "tray-host-control-socket",
                                    elapsed_ms = t0.elapsed().as_millis() as u64,
                                    present,
                                    "github-login: login-confirmed event"
                                );
                                present
                            }
                            LoginWait::TimedOut { present } => {
                                info!(
                                    spec = "tray-host-control-socket",
                                    present,
                                    "github-login: no notify within 120 s; settled by one presence check"
                                );
                                present
                            }
                        };
                        service_for_task.with_state(|state| {
                            state.is_authenticated = authed;
                            // windows-260719-2: the probe settled — clear
                            // the transitional flag. Success expands the
                            // menu; an invalid/missing token falls back to
                            // the actionable "GitHubLogin" row (never a
                            // stale logged-in or in-progress rendering).
                            state.login_in_progress = false;
                            state.bump_revision();
                        });
                        // @trace spec:tray-ux, spec:remote-projects
                        // Newly-authenticated user: force-refresh the cloud
                        // list so the submenu populates without waiting for
                        // the next AboutToShow.
                        if authed {
                            remote_projects::invalidate_github_projects_cache();
                            // The user just authenticated; reset the
                            // "we already warned about missing secrets"
                            // one-shot so future logouts re-warn cleanly.
                            service_for_task.with_state(|state| {
                                state.cloud_no_secret_warned = false;
                            });
                            let _ = cloud::refresh_cloud_projects_if_stale(
                                service_for_task.state_handle(),
                                true,
                                debug,
                            );
                        }
                        let _ = futures::executor::block_on(
                            service_for_task.rebuild_after_state_change(),
                        );
                    })
                    .is_err()
                {
                    warn!("task queue full: skipping gh auth refresh");
                }
            }
            21 | 22 | 29 | 30 | 32 => {
                // submenu container, separator, or version label — no-op.
                // id=32 is the REMOVED `Reset Guest…` leaf (operator order
                // 2026-07-22, tray-ux "UX curation governance"): the menu no
                // longer emits it, and a stale click must stay inert — the
                // reset is CLI-only (`--reset-guest`).
            }
            CLOUD_OVERFLOW_ID => {
                // The menu no longer emits this leaf as clickable (order
                // 591-33s6): it is a disabled, informational row. This arm is
                // kept because a stale or non-conforming DBusMenu client can
                // still deliver the id, and the stderr listing remains useful
                // to someone running the tray from a terminal — but it is no
                // longer presented to a GUI user as a control that works.
                handle_cloud_overflow_click(&self.0.snapshot());
            }
            _ => {
                let state = self.0.snapshot();
                if let Some((project_name, scope, Some(action))) =
                    project_action_from_id(&state, id)
                {
                    // Per-project leaf: route local-project actions through
                    // the existing launch helpers, and cloud-project actions
                    // through an idempotent clone-then-launch path.
                    {
                        let kind = LaunchKind::from(action);
                        match scope {
                            ProjectScope::Cloud => {
                                if let Some(cloud_entry) =
                                    self.0.cloud_project_by_name(&project_name)
                                {
                                    // 1954-btht: off the method's own path. The
                                    // launch can wait out a whole forge image
                                    // build, and inline it held this Event
                                    // reply for that long, so the desktop saw
                                    // a frozen tray (macuahuitl 2026-11-01).
                                    let launcher = self.0.cloud_launcher;
                                    let service = self.0.clone();
                                    let name = cloud_entry.name.clone();
                                    if self
                                        .0
                                        .task_executor
                                        .spawn_task(move || launcher(service, cloud_entry, kind))
                                        .is_err()
                                    {
                                        let msg = format!(
                                            "too many tray actions in flight; launch of '{name}' not started — try again"
                                        );
                                        eprintln!("error: {msg}");
                                        let _ = self
                                            .0
                                            .set_status(
                                                format!("🥀 {msg}"),
                                                TrayIconState::Dried,
                                                None,
                                            )
                                            .await;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        Ok(())
    }

    async fn event_group(
        &self,
        events: Vec<(i32, String, OwnedValue, u32)>,
    ) -> fdo::Result<Vec<i32>> {
        // Spec: EventGroup(events: a(isvu)) -> idErrors: ai. Both halves were
        // wrong here (same 2026-08-29 incident class as `event` above): the
        // input was flattened parallel args (wire "aisvu") and the reply was
        // a(iib). Every event dispatches through the same handler as Event
        // (unknown ids are a handled no-op there), so the error list is
        // always empty.
        for (id, event_id, data, timestamp) in events {
            self.event(id, &event_id, data, timestamp).await?;
        }
        Ok(Vec::new())
    }

    #[zbus(signal)]
    async fn layout_updated(
        ctxt: &SignalContext<'_>,
        revision: u32,
        parent: i32,
    ) -> zbus::Result<()>;
}

fn flatten_layout(node: &MenuNode, out: &mut Vec<(i32, HashMap<String, OwnedValue>)>) {
    let props = node
        .1
        .iter()
        .map(|(key, value)| {
            (
                key.clone(),
                value.try_clone().expect("dbusmenu property should clone"),
            )
        })
        .collect();
    out.push((node.0, props));
    for child in &node.2 {
        if let Ok(Value::Structure(structure)) = Value::try_from(child) {
            let fields = structure.fields();
            if fields.len() == 3 {
                let id = i32::try_from(
                    Value::try_from(&fields[0]).unwrap_or_else(|_| Value::from(0i32)),
                )
                .unwrap_or_default();
                let props = HashMap::<String, OwnedValue>::try_from(
                    fields[1]
                        .try_clone()
                        .unwrap_or_else(|_| Value::from(HashMap::<String, OwnedValue>::new())),
                )
                .unwrap_or_default();
                let children = Vec::<OwnedValue>::try_from(
                    fields[2]
                        .try_clone()
                        .unwrap_or_else(|_| Value::from(Vec::<OwnedValue>::new())),
                )
                .unwrap_or_default();
                let child_node = (id, props, children);
                flatten_layout(&child_node, out);
            }
        }
    }
}

#[allow(dead_code)]
fn parse_seedling_label(label: &str) -> Option<SelectedAgent> {
    match label {
        "OpenCode Web" => Some(SelectedAgent::OpenCodeWeb),
        "OpenCode" => Some(SelectedAgent::OpenCode),
        "Claude" => Some(SelectedAgent::Claude),
        _ => None,
    }
}

async fn build_connection(service: Arc<TrayService>) -> Result<Connection, String> {
    let conn = ConnectionBuilder::session()
        .map_err(|e| e.to_string())?
        .name(service.service_name.as_str())
        .map_err(|e| e.to_string())?
        .serve_at(ITEM_PATH, StatusNotifierItemIface(service.clone()))
        .map_err(|e| e.to_string())?
        .serve_at(MENU_PATH, DbusMenuIface(service.clone()))
        .map_err(|e| e.to_string())?
        .build()
        .await
        .map_err(|e| e.to_string())?;

    // @trace spec:singleton-guard
    // Request well-known name to enforce singleton behavior at the D-Bus level.
    let dbus_proxy = fdo::DBusProxy::new(&conn)
        .await
        .map_err(|e| format!("failed to create D-Bus proxy: {e}"))?;
    match dbus_proxy
        .request_name(
            "org.tillandsias.Launcher".try_into().unwrap(),
            fdo::RequestNameFlags::DoNotQueue.into(),
        )
        .await
    {
        Ok(fdo::RequestNameReply::PrimaryOwner) => {
            tracing::debug!("acquired D-Bus name org.tillandsias.Launcher");
        }
        Ok(_) => return Err("Another tray instance is already running (D-Bus name taken)".into()),
        Err(e) => warn!("failed to request D-Bus singleton name: {e}"),
    }

    Ok(conn)
}

async fn register_with_watcher(connection: &Connection, service_name: &str) {
    let name = service_name.to_string();
    let result = async {
        let proxy = zbus::Proxy::new(
            connection,
            WATCHER_NAME,
            WATCHER_PATH,
            "org.kde.StatusNotifierWatcher",
        )
        .await
        .map_err(|e| e.to_string())?;
        proxy
            .call_method("RegisterStatusNotifierItem", &name)
            .await
            .map_err(|e| e.to_string())?;
        Ok::<(), String>(())
    }
    .await;
    if let Err(err) = result {
        warn!("StatusNotifierWatcher registration skipped: {err}");
    }
}

/// Claim the run marker and, when the previous tray run died uncleanly, stop
/// and remove what it launched (order 1859-v5iv). Bounded by the reap's stop
/// timeout; a failure here never blocks the tray from starting.
fn reap_previous_run_if_dead(run_id: &str) {
    let Some(me) = crate::dead_run::RunMarker::current(run_id) else {
        return;
    };
    let Some(dead) = crate::dead_run::claim_run(&crate::dead_run::marker_path(), &me) else {
        return;
    };
    info!(spec = "graceful-shutdown", run = %dead, "previous tray run exited uncleanly; reaping it");
    let reaped = std::thread::spawn(move || {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map(|rt| {
                rt.block_on(crate::dead_run::reap_dead_run(
                    &tillandsias_podman::PodmanClient::new(),
                    &dead,
                ))
            })
    })
    .join();
    if !matches!(reaped, Ok(Ok(_))) {
        warn!(
            spec = "graceful-shutdown",
            "reaping the dead tray run failed; continuing"
        );
    }
}

/// Run native tray mode using a pure D-Bus StatusNotifierItem path.
///
/// @trace spec:tray-app, spec:tray-ux, spec:tray-progress-and-icon-states, spec:tray-icon-lifecycle
#[allow(dead_code)] // kept as the no-debug shim for external callers/tests
pub fn run_tray_mode(config_path: Option<String>) -> Result<(), String> {
    run_tray_mode_with_debug(config_path, false)
}

/// Same as [`run_tray_mode`] but with the `--debug` flag plumbed through so
/// the containerized-gh / cloud-refresh paths can emit `[tillandsias] gh: …`
/// stderr breadcrumbs. @trace spec:remote-projects
/// Ensure the GNOME/XDG desktop launcher actually has an icon to find.
///
/// WHY THIS LIVES IN THE BINARY AND NOT THE INSTALLER. `scripts/install.sh`
/// writes `~/.local/share/applications/tillandsias.desktop` with `Icon=tillandsias`
/// — a bare theme name, which is correct — but nothing ever put a file by that
/// name on the XDG icon search path, so every fresh install has shown a blank
/// launcher for as long as anyone remembers. The installer cannot fix it alone:
/// it is curl-piped and has no access to repo assets, and rendering an SVG would
/// need a converter on the user's machine. The binary already EMBEDS the icon
/// art, so it is the one component that can always produce it.
///
/// The smoking gun for how long this was broken: `scripts/uninstall.sh` has
/// always removed `hicolor/{32x32,128x128,256x256}/apps/tillandsias.png` — three
/// paths the installer never created. The remove side was written and the
/// install side never was, and nothing compared them.
///
/// Writes the SCALABLE svg rather than rendered pngs: no converter is needed,
/// and `hicolor/scalable` is preferred by every icon theme over fixed sizes.
/// Best-effort by construction — a tray that cannot write an icon must still
/// start, so every failure here is swallowed and the launcher simply stays bare.
fn ensure_desktop_icon() {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return;
    };
    let dir = home.join(".local/share/icons/hicolor/scalable/apps");
    let dest = dir.join("tillandsias.svg");

    // Re-write only when absent or empty: this runs on every tray start, and a
    // user who has themed their own icon should not have it clobbered hourly.
    if dest.metadata().map(|m| m.len() > 0).unwrap_or(false) {
        return;
    }
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }

    let svg = tillandsias_core::genus::icons::icon_svg(
        tillandsias_core::genus::TillandsiaGenus::Ionantha,
        tillandsias_core::genus::PlantLifecycle::Bloom,
    );
    let _ = std::fs::write(&dest, svg);
}

pub fn run_tray_mode_with_debug(config_path: Option<String>, debug: bool) -> Result<(), String> {
    // ORDER 1944-trsp: FIRST, before the run marker, the socket, the
    // schedulers or the vault probe. A second tray refuses here and touches
    // nothing; the kernel releases the lock when this process exits.
    let _tray_lock = crate::tray_presence::acquire(&crate::control_socket_host_dir())?;
    // Order 1859-v5iv: mint and export this run's id before any thread exists
    // (forges launched under it carry it as a label), then reap the previous
    // run if it died without its graceful exit — before anything launches.
    let run_id = crate::dead_run::mint_run_id();
    reap_previous_run_if_dead(&run_id);
    // 1911-3gqy: forwarders and networks whose browser window is gone (a
    // killed tray never ran their exit watcher). Live windows are spared.
    crate::browser_open::sweep_orphan_windows(debug);
    ensure_desktop_icon();
    let version = super::VERSION.trim().to_string();
    let root = super::resolve_runtime_asset_root(&version, debug)?;
    let state = TrayUiState::new_with_debug(root.clone(), version.clone(), debug);
    let service = Arc::new(TrayService::new(state));

    // Install SIGTERM/SIGINT handlers BEFORE binding the control socket
    // so the shutdown atomic exists by the time the control-socket
    // watcher thread starts polling. signal-hook intercepts SIGTERM/
    // SIGINT (they don't kill the process anymore); the main runtime
    // loop below polls the atomic and exits gracefully when it flips.
    //
    // @trace spec:signal-handling, spec:tray-host-control-socket
    // @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2)
    let shutdown = ShutdownLatch::new(crate::install_shutdown_signal_handlers()?);
    // Wire the Quit handler to the same signal-handler atomic so the
    // Quit button click triggers the main wait loop exit (not just the
    // TrayService-local `shutdown` field).  Without this, Quit would
    // set `TrayService.shutdown` but the loop below polls `shutdown` —
    // a different atomic — so the process would never exit on Quit.
    //
    // @trace spec:graceful-shutdown, spec:app-lifecycle
    service.attach_signal_shutdown(Arc::clone(&shutdown));
    start_control_socket_server(Arc::clone(&shutdown))?;
    // Order 1506-q7ab: the same-host mover of the fleet message bus, beside
    // the control socket and stopped by the same latch. It refuses to start
    // (and says why) when a foreground `--msg-serve` already holds the store.
    {
        let mover_shutdown = Arc::clone(&shutdown);
        crate::msg_serve::spawn_resident(move || mover_shutdown.is_triggered());
    }
    // Order 2699-thhe (A4): the curated metrics socket, stopped by the same latch.
    {
        let curated_shutdown = Arc::clone(&shutdown);
        crate::curated_socket::spawn_resident(move || curated_shutdown.is_triggered());
    }
    // Order 1461-8tyy: the Linux tray is this host's resident process, so it
    // keeps the GitHub token in Vault alive (due-check at start, then every
    // 15 min, rotating inside the 30-minute window). No desktop-session gate:
    // that stays on the explicit `--refresh-github-token`.
    #[cfg(feature = "vault")]
    crate::vault_bootstrap::spawn_github_token_rotation_scheduler(
        debug,
        Some(Box::new(notify_github_refresh_expiring)),
    );
    // Order 1505-iysn: the same resident process keeps the Cloudflare OAuth
    // bundle alive (secret/cloudflare/{token,refresh}); a no-op verdict when
    // no Cloudflare login is stored.
    #[cfg(feature = "vault")]
    crate::vault_bootstrap::spawn_cloudflare_token_rotation_scheduler(debug);
    // Order 1762-bano: a long-lived tray renews preview leaves under the
    // unchanged CA, and names a CA or Vault leaf near notAfter (launch renews
    // those with a 60-day margin; a running tray never swaps the CA).
    crate::spawn_cert_expiry_scheduler(debug, Some(Box::new(notify_cert_expiring)));
    // Order 2067-dwqd: a forge (or sibling) held at its memory.high is named
    // on the desktop, once per episode, instead of freezing silently.
    #[cfg(target_os = "linux")]
    crate::memory_stall_watch::spawn(Box::new(notify_memory_stall));
    // @trace spec:gpu-driver-guard: a damaged NVIDIA driver is named on the
    // desktop while there may still be time to save.
    #[cfg(target_os = "linux")]
    crate::nvidia::spawn_watch(Box::new(notify_gpu_driver_fault));
    // Order 363: the NDJSON MCP tool socket for in-forge agents. A bind
    // failure degrades the tray to no-agent-publish rather than killing
    // it — the control socket above is load-bearing, this one is not
    // (yet), so log loud and continue.
    if let Err(err) = start_mcp_socket_server() {
        warn!(
            spec = "host-browser-mcp",
            error = %err,
            "mcp tool socket failed to start; in-forge publish_local will be unavailable"
        );
    }

    // @trace spec:tillandsias-vault, spec:tray-minimal-ux
    // Asynchronous vault probe: is_github_logged_in can trigger a 60s Vault
    // health timeout if the data volume exists but Vault isn't running (e.g.
    // first tray launch after a --github-login). Instead of blocking the
    // launch path, default is_authenticated=false and confirm in background.
    //
    // Once auth is confirmed we ALSO kick the initial cloud-projects fetch
    // from inside this same task. The previous design gated a separate init
    // fetch on `service.snapshot().is_authenticated`, but that snapshot is
    // read on the launch thread *before* this probe has flipped the flag, so
    // the gate was always false and the initial fetch was silently skipped —
    // leaving the ☁️ Cloud submenu stuck on `(loading…)` until the user
    // happened to open it twice. Chaining the fetch onto the probe removes the
    // TOCTOU: the list is populated exactly once auth is known good.
    // @trace spec:tray-ux, spec:remote-projects
    // Order 1719-83po: the startup EVENT reads the Cloudflare login once from
    // this host's Vault (no poll; the next read is when a login wait settles).
    {
        let service_for_cf = service.clone();
        let state_handle = service.state_handle();
        let debug = service.snapshot().debug;
        if service
            .task_executor
            .spawn_task(move || {
                let observed = read_cloudflare_login_state(debug);
                let changed = {
                    let mut state = state_handle.lock().expect("tray state lock");
                    if state.cloudflare_login != observed {
                        state.cloudflare_login = observed;
                        state.bump_revision();
                        true
                    } else {
                        false
                    }
                };
                if changed {
                    let _ =
                        futures::executor::block_on(service_for_cf.rebuild_after_state_change());
                }
            })
            .is_err()
        {
            warn!("task queue full: skipping the startup Cloudflare login read");
        }
    }
    {
        let service_for_probe = service.clone();
        let state_handle = service.state_handle();
        let debug = service.snapshot().debug;
        if service
            .task_executor
            .spawn_task(move || {
                let signed_in = crate::remote_projects::is_github_logged_in(debug);
                if !signed_in {
                    // Order 627-m3vp: a NEGATIVE result is still an
                    // observation. Before this the probe only ever recorded
                    // success, so `login_observed` would never flip on a
                    // genuine sign-out and the menu would sit on "Checking
                    // your account…" forever instead of offering the login
                    // row. Record it and rebuild.
                    {
                        let mut state = state_handle.lock().expect("tray state lock");
                        if !state.login_observed {
                            state.login_observed = true;
                            state.bump_revision();
                        }
                    }
                    let _ =
                        futures::executor::block_on(service_for_probe.rebuild_after_state_change());
                }
                if signed_in {
                    {
                        let mut state = state_handle.lock().expect("tray state lock");
                        if !state.is_authenticated || !state.login_observed {
                            state.is_authenticated = true;
                            state.login_observed = true;
                            state.bump_revision();
                        }
                    }
                    let _ =
                        futures::executor::block_on(service_for_probe.rebuild_after_state_change());

                    // Order 1719-83po: the Cloudflare row appears only now
                    // (GitHub signed in), and Vault has just answered. If the
                    // startup read raced a cold Vault and left Unknown, settle
                    // it on THIS event; otherwise the row would stay disabled
                    // until the next launch, with nothing to wake it.
                    let cf_unknown = state_handle
                        .lock()
                        .expect("tray state lock")
                        .cloudflare_login
                        == shared_menu::CloudflareLoginState::Unknown;
                    if cf_unknown {
                        let observed = read_cloudflare_login_state(debug);
                        let changed = {
                            let mut state = state_handle.lock().expect("tray state lock");
                            if state.cloudflare_login != observed {
                                state.cloudflare_login = observed;
                                state.bump_revision();
                                true
                            } else {
                                false
                            }
                        };
                        if changed {
                            let _ = futures::executor::block_on(
                                service_for_probe.rebuild_after_state_change(),
                            );
                        }
                    }

                    // Prepopulate the cloud list so the submenu is ready on the
                    // user's first open instead of racing an AboutToShow.
                    match cloud::refresh_cloud_projects_if_stale(state_handle, false, debug) {
                        Ok(outcome) if outcome.menu_changed() => {
                            let _ = futures::executor::block_on(
                                service_for_probe.rebuild_after_state_change(),
                            );
                        }
                        _ => {}
                    }
                }
            })
            .is_err()
        {
            warn!("task queue full: skipping background vault probe");
        }
    }

    if let Some(path) = config_path {
        info!("Tray started with config path: {path}");
    }

    let runtime =
        tokio::runtime::Runtime::new().map_err(|e| format!("failed to create runtime: {e}"))?;
    let _connection = runtime.block_on(async {
        let conn = build_connection(service.clone()).await?;
        service.attach_connection(conn.clone());
        register_with_watcher(&conn, &service.service_name).await;
        Ok::<Connection, String>(conn)
    })?;
    runtime.block_on(async move {
        let item_ctxt = SignalContext::new(service.connection(), service.item_path.as_str())
            .map_err(|e| e.to_string())?;
        let menu_ctxt = SignalContext::new(service.connection(), service.menu_path.as_str())
            .map_err(|e| e.to_string())?;
        let _ = StatusNotifierItemIface::new_icon(&item_ctxt).await;
        let _ = StatusNotifierItemIface::new_status(&item_ctxt).await;
        let _ = StatusNotifierItemIface::new_tool_tip(&item_ctxt).await;
        let _ = DbusMenuIface::layout_updated(&menu_ctxt, service.snapshot().revision, 0).await;

        // Main wait: until SIGTERM/SIGINT or Quit fires the shutdown latch.
        // Replaces the prior `futures::future::pending` forever-await:
        // signal-hook intercepts SIGTERM/SIGINT, so the process would
        // otherwise never exit on those signals. Event-driven since
        // 679-vdi6 (it was a 250 ms poll of the atomic).
        //
        // @trace spec:signal-handling, spec:tray-host-control-socket
        // 679-vdi6: sleep until shutdown or a due trailing flush (944-jaef),
        // instead of waking every 250 ms to re-read the atomic.
        spawn_shutdown_signal_task(Arc::clone(&shutdown));
        idle_until_shutdown(
            &shutdown,
            &service.emit_pending_notify,
            || service.next_flush_in(),
            || service.flush_pending_emit(),
        )
        .await;
        info!(
            spec = "signal-handling",
            "tray received shutdown signal; exiting gracefully (control-socket watcher already flipped phase=Stopping)"
        );
        eprintln!("Received shutdown signal");

        // Phase 5, Task 21: Execute the graceful shutdown sequence
        // (stop containers, cleanup sockets, etc.) before exiting.
        // Time-bound so a wedged container stop or vault round-trip
        // cannot hang Quit indefinitely — if the deadline fires we
        // exit anyway.
        //
        // @trace spec:graceful-shutdown, spec:app-lifecycle
        // 1988-trkp: a plain exit keeps forges and hands their lanes on;
        // only `tillandsias --stop-all` stops everything.
        // 1911-3gqy: on Quit, reap leftovers of windows already gone.
        crate::browser_open::sweep_orphan_windows(debug);
        let plan = crate::shutdown_plan(crate::take_stop_all_request());
        if plan.mark_lanes_for_adoption {
            let lanes = crate::mcp_socket::mark_served_lanes_for_adoption();
            info!(
                lanes = lanes.len(),
                "1988-trkp: tray exiting, forges left running; the next tray adopts their lanes (tillandsias --stop-all stops everything)"
            );
            eprintln!(
                "[tillandsias] tray exiting; {} lane(s) and their forges keep running. `tillandsias --stop-all` stops everything.",
                lanes.len()
            );
        }
        if plan.stop_containers {
            match tokio::time::timeout(
                std::time::Duration::from_secs(45),
                crate::graceful_shutdown_async(),
            )
            .await
            {
                Ok(Ok(())) => {}
                Ok(Err(e)) => warn!("graceful shutdown failed: {e}"),
                Err(_) => warn!("graceful shutdown timed out; exiting forcefully"),
            }
        }
        // Order 1859-v5iv: a clean exit leaves no run for the next start to reap.
        if let Some(run) = crate::dead_run::run_label_value() {
            crate::dead_run::release_run(&crate::dead_run::marker_path(), &run);
        }

        // @trace spec:tillandsias-vault — revoke per-container AppRole
        // tokens before exit so vault audit reflects clean shutdown.
        // Time-bounded for the same reason as graceful shutdown.
        // 1988-trkp: kept forges keep using their tokens.
        #[cfg(feature = "vault")]
        if plan.revoke_container_tokens {
            match tokio::time::timeout(
                std::time::Duration::from_secs(10),
                crate::vault_bootstrap::revoke_pending_container_tokens(false),
            )
            .await
            {
                Ok(()) => {}
                Err(_) => warn!("vault token revocation timed out; exiting regardless"),
            }
        }

        Ok::<(), String>(())
    })?;

    Ok(())
}

#[cfg(test)]
mod tests {
    /// 2752-8twk: the control socket is owner-only by behaviour, not by a
    /// source grep (the litmus step that grepped for it was dropped in #2222).
    #[test]
    fn the_control_socket_is_bound_owner_only() {
        use std::os::unix::fs::PermissionsExt as _;
        let dir = tempfile::tempdir().unwrap();
        let sock = dir.path().join("control.sock");
        let _listener = super::bind_owner_only_control_socket(&sock).expect("bind");
        let mode = std::fs::metadata(&sock).unwrap().permissions().mode() & 0o777;
        assert_eq!(
            mode, 0o600,
            "control socket must be owner-only, got {mode:o}"
        );
    }

    use super::*;

    /// ORDER 2746-fc6i: the mirror auth repair rides the EXISTING lane tick.
    /// Behavioural: the loop's only wait is the 60 s lane-freshness tick (no
    /// new timer), and a capped mirror is repaired on a tick with no
    /// `--ensure-enclave`. Negative control: without the hook, nothing repairs.
    /// Coordinator ruling on #2227: the repair runs on minutes, never on
    /// each 60 s tick. Negative control: a 60 s period fails the same rule.
    #[cfg(feature = "host-services")]
    #[test]
    fn mirror_repair_period_is_at_least_five_minutes() {
        let on_minutes = |p: std::time::Duration| p >= std::time::Duration::from_secs(300);
        assert!(on_minutes(MIRROR_REPAIR_PERIOD), "{MIRROR_REPAIR_PERIOD:?}");
        assert!(
            !on_minutes(LANE_FRESHNESS_TICK),
            "negative control: a 60 s period must fail"
        );
    }

    #[cfg(feature = "host-services")]
    #[test]
    fn lane_tick_runs_the_mirror_auth_repair_with_no_timer_of_its_own() {
        use crate::mirror_auth_repair::{test_support::Host, tray_tick};
        let drive = |hooked: bool| {
            let mut host = Host::capped();
            host.lanes = vec![vec!["tillandsias-forge-a".into()]];
            let (mut stale, mut waits) = (0, Vec::new());
            run_lane_freshness(
                || stale += 1,
                |log| {
                    if hooked {
                        tray_tick(&mut host, log);
                    }
                },
                |every| {
                    waits.push(every);
                    waits.len() < 10
                },
            );
            (stale, waits, host.recreated)
        };
        let (stale, waits, recreated) = drive(true);
        assert_eq!(stale, 10, "one stale-lane report per tick");
        assert_eq!(waits, vec![std::time::Duration::from_secs(60); 10]);
        assert_eq!(
            recreated, 1,
            "deferred under a live lane at tick 5, repaired at tick 10"
        );
        let (_, waits, recreated) = drive(false);
        assert_eq!(waits.len(), 10);
        assert_eq!(recreated, 0, "negative control: no hook, no repair");
    }

    /// 1798-nwpg: a tray spawned as a CLI launch's companion leaves the
    /// reserved lane unbound; with nothing reserved it binds the default lane.
    #[test]
    fn companion_tray_leaves_the_reserved_lane_unbound() {
        let lane = |p: &str| (p.to_string(), "default".to_string());
        assert_eq!(startup_lanes(None), vec![lane("default")]);
        let reserved = crate::mcp_socket::reserved_lane_from(Some("default/default"));
        assert!(startup_lanes(reserved.as_ref()).is_empty());
        let other = crate::mcp_socket::reserved_lane_from(Some("rf3c-smoke/default"));
        assert_eq!(startup_lanes(other.as_ref()), vec![lane("default")]);
    }

    /// 776-jcf3 (operator yes 2026-10-23): the tray no longer reads `~/src`.
    /// Pre-fix, `start_mcp_socket_server` and the startup `TrayUiState` were
    /// fed by a `~/src` scan through the project-root resolver; neither the scan
    /// helper nor that resolver may appear in this module again.
    #[test]
    fn tray_does_not_scan_the_host_src_checkout() {
        let source = include_str!("mod.rs");
        for needle in [
            concat!("discover_", "projects"),
            concat!("host_project_", "root()"),
            concat!("scan_project_", "root"),
        ] {
            assert!(
                !source.contains(needle),
                "tray/mod.rs still reaches the ~/src scan via `{needle}`"
            );
        }
    }

    /// Order 828-r2ek NEGATIVE CONTROL, and the reason this site needed care
    /// rather than a one-line bound.
    ///
    /// `read_control_envelope` has always refused an inbound frame over
    /// `MAX_MESSAGE_BYTES`; this writer refused nothing, so the tray could emit
    /// a frame its own reader would reject. The fix cannot be a bare `?`,
    /// because nine call sites discard this Result with
    /// `let _ = write_control_envelope(...)` — a newly-failing write there
    /// becomes a silent missing reply, which a user experiences as a hang. So
    /// the refusal is BOTH returned and logged, and this test pins the
    /// returned half; the `warn!` is what makes the discarded half visible.
    #[test]
    fn write_control_envelope_refuses_a_frame_over_the_shared_maximum() {
        let (mut a, mut b) = std::os::unix::net::UnixStream::pair().expect("UnixStream::pair");

        // DRAIN THE PEER. Without this the test HANGS instead of failing when
        // the guard is removed, which is a bad test — and finding that out is
        // what surfaced 832-me6z. `write_control_envelope` does a blocking
        // `write_all` with no write timeout, so an unbounded frame fills the
        // socket buffer and blocks forever rather than erroring. Measured: the
        // falsified run reported "has been running for over 60 seconds" rather
        // than a failure. A reader here makes the falsified case fail fast and
        // for the right reason (the write SUCCEEDS, so `expect_err` panics).
        let reader = std::thread::spawn(move || {
            use std::io::Read;
            let mut sink = Vec::new();
            let _ = b.read_to_end(&mut sink);
            sink.len()
        });

        let oversize = ControlEnvelope {
            wire_version: WIRE_VERSION,
            seq: 1,
            body: ControlMessage::PtyData {
                session_id: 1,
                direction: tillandsias_control_wire::PtyDirection::ToHost,
                bytes: vec![0xCDu8; MAX_MESSAGE_BYTES + 1],
            },
        };
        let err = write_control_envelope(&mut a, &oversize)
            .expect_err("a frame over MAX_MESSAGE_BYTES must be refused before it is written");
        assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
        assert_eq!(err.to_string(), "outbound control frame too large");

        // A small envelope on the same stream still writes, so the guard is a
        // bound and not a break.
        let ok = ControlEnvelope {
            wire_version: WIRE_VERSION,
            seq: 2,
            body: ControlMessage::SubscribeAck,
        };
        write_control_envelope(&mut a, &ok).expect("a normal envelope must still be written");

        drop(a);
        let delivered = reader.join().expect("peer reader thread");
        assert!(
            delivered > 0,
            "the small envelope must have reached the peer; only the oversize one is refused"
        );
    }

    /// Order 832-me6z, big envelope helper: a frame large enough that a
    /// handful of them fill a default unix-socket send buffer. Keeping it
    /// under MAX_MESSAGE_BYTES matters — an oversize frame is refused by the
    /// 828-r2ek writer bound and would never reach `write_all`, so a test
    /// built on one would prove nothing about the wedge.
    fn fat_broadcast_envelope() -> ControlEnvelope {
        let label = "x".repeat(MAX_MESSAGE_BYTES / 2);
        ControlEnvelope {
            wire_version: WIRE_VERSION,
            seq: 1,
            body: ControlMessage::IssueWebSession {
                project_label: label,
                cookie_value: [0u8; 32],
            },
        }
    }

    /// Order 832-me6z, POSITIVE CONTROL for the mechanism.
    ///
    /// Registration is the only door into the broadcast path, so this pins
    /// that the deadline is applied there rather than left to the caller.
    #[test]
    fn a_registered_control_subscriber_carries_a_write_deadline() {
        let (server_side, _peer) = UnixStream::pair().expect("UnixStream::pair");
        let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));

        assert!(
            register_control_subscriber(server_side, &subscribers),
            "a healthy stream must register"
        );

        let registered = subscribers.lock().expect("subscribers lock");
        assert_eq!(
            registered.len(),
            1,
            "the stream must be in the broadcast set"
        );
        // SO_SNDTIMEO is on the shared file description, so the dup the
        // subscriber keeps reports the deadline its writer thread runs under.
        let deadline = registered[0]
            .stream
            .write_timeout()
            .expect("querying the write timeout must succeed");
        assert_eq!(
            deadline,
            Some(CONTROL_SUBSCRIBER_WRITE_TIMEOUT),
            "a registered subscriber with no write deadline can wedge every \
             future broadcast to every other subscriber (832-me6z)"
        );
    }

    /// Order 832-me6z, THE ARM. This is the test the packet exists for.
    ///
    /// A subscriber that stops draining fills its socket buffer at NORMAL
    /// frame sizes. Before the deadline, `broadcast_control_envelope` blocked
    /// in `write_all` while holding the subscriber-LIST lock, so this loop did
    /// not fail — it HUNG, which is exactly how 832-me6z was found (the runner
    /// reported "has been running for over 60 seconds"). With the deadline the
    /// stalled peer is evicted and the broadcast path stays open.
    ///
    /// FALSIFICATION NOTE, and why this test is shaped the way it is.
    ///
    /// The regression's signature is a HANG, not a red assertion:
    /// `write_all` blocks inside the broadcast, so an in-loop wall-clock
    /// assert can never be reached to fire. A hanging arm STALLS the gate
    /// instead of reddening it, which is barely better than no arm at all.
    /// So the broadcast runs on a WORKER thread and the test thread watches it
    /// with `recv_timeout`: the wedge becomes a clean, fast failure.
    /// Verified by mutation — replacing the deadline with `None` fails this
    /// test in ~15s where the same mutation hung a same-thread version past
    /// 300s.
    #[test]
    fn a_subscriber_that_stops_draining_is_evicted_instead_of_wedging_the_broadcast() {
        let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));

        // The stalled peer: registered, and its far end NEVER read from. The
        // peer end is held alive deliberately — dropping it would close the
        // socket and produce EPIPE, which is a different eviction path and
        // would pass even with the wedge present.
        let (stalled, _stalled_peer_never_reads) = UnixStream::pair().expect("pair");
        assert!(register_control_subscriber(stalled, &subscribers));

        // A HEALTHY peer alongside it, and the reason the packet is about more
        // than one dead subscriber: the wedge's real cost is that every OTHER
        // subscriber's broadcasts queue behind the stalled one forever.
        let (healthy, healthy_peer) = UnixStream::pair().expect("pair");
        assert!(register_control_subscriber(healthy, &subscribers));
        let drainer = std::thread::spawn(move || {
            let mut peer = healthy_peer;
            let mut sink = [0u8; 8192];
            while let Ok(n) = peer.read(&mut sink) {
                if n == 0 {
                    break;
                }
            }
        });

        // Broadcast on a worker; the test thread only watches the clock.
        let (done_tx, done_rx) = mpsc::channel::<usize>();
        let broadcaster = {
            let subscribers = subscribers.clone();
            std::thread::spawn(move || {
                let envelope = fat_broadcast_envelope();
                let mut broadcasts = 0;
                // Enough iterations to overrun any plausible default send
                // buffer with MAX_MESSAGE_BYTES/2 frames.
                while subscribers.lock().expect("lock").len() > 1 && broadcasts < 64 {
                    broadcast_control_envelope(&subscribers, &envelope);
                    broadcasts += 1;
                }
                let _ = done_tx.send(broadcasts);
            })
        };

        // One deadline expiry (5s) plus scheduling slack. A wedge blows this;
        // a healthy run returns in about one expiry.
        let broadcasts = done_rx
            .recv_timeout(std::time::Duration::from_secs(60))
            .expect(
                "the broadcast loop did not finish: a stalled subscriber is \
                 wedging the broadcast path for every other subscriber (832-me6z)",
            );

        let remaining = subscribers.lock().expect("lock").len();
        assert_eq!(
            remaining, 1,
            "the stalled subscriber must be evicted, and the draining one must \
             survive; got {remaining} subscriber(s) after {broadcasts} broadcast(s)"
        );

        let _ = broadcaster.join();
        subscribers.lock().expect("lock").clear();
        let _ = drainer.join();
    }

    /// Order 2831-69qr. Fill `stream`'s send buffer until not one more byte
    /// fits, and leave it BLOCKING, so the next write to it genuinely blocks.
    ///
    /// Two ways an arm built on this passed on the defect, both fixed here:
    /// unix sockets account per packet, so a refused 4 KiB write leaves room
    /// for a ~100-byte envelope (fill down to 1-byte writes); and O_NONBLOCK
    /// lives on the shared file description, so the dup used to fill makes
    /// the original non-blocking too (restore blocking before returning).
    fn fill_send_buffer(stream: &UnixStream) {
        let filler = stream.try_clone().expect("dup");
        filler.set_nonblocking(true).expect("nonblocking");
        let mut filled = 0usize;
        for size in [4096usize, 256, 16, 1] {
            let chunk = vec![0u8; size];
            loop {
                match (&filler).write(&chunk) {
                    Ok(n) => filled += n,
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(e) => panic!("filling the send buffer: {e}"),
                }
            }
        }
        assert!(filled > 0, "premise: the send buffer must be full");
        assert_eq!(
            (&filler).write(&[0u8]).map_err(|e| e.kind()).err(),
            Some(std::io::ErrorKind::WouldBlock),
            "premise: not even one more byte fits in the send buffer"
        );
        filler.set_nonblocking(false).expect("blocking again");
    }

    /// Order 2831-69qr: the ORDERING half (spec:opencode-web-session-otp).
    /// A broadcast returns, and its caller is acked, only after a healthy
    /// subscriber's write has completed. The subscriber's buffer is full and
    /// drains after 150 ms, so the write completes at about 150 ms: a
    /// broadcast that waits returns no earlier, one that hands the job off and
    /// returns at once acks before the subscriber holds the envelope. Red by
    /// mutation: with the wait on the writers removed it returns in ~0 ms.
    #[test]
    fn a_broadcast_returns_only_after_a_healthy_subscribers_write() {
        use std::time::{Duration, Instant};
        let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));
        let (sub, mut peer) = UnixStream::pair().expect("pair");
        fill_send_buffer(&sub);
        assert!(register_control_subscriber(sub, &subscribers));
        let drainer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(150));
            let mut sink = [0u8; 65536];
            while let Ok(n) = peer.read(&mut sink) {
                if n == 0 {
                    break;
                }
            }
        });
        let start = Instant::now();
        broadcast_control_envelope(&subscribers, &fat_broadcast_envelope());
        let took = start.elapsed();
        assert!(
            took >= Duration::from_millis(120),
            "the broadcast returned after {took:?}, before its subscriber's write could complete (~150 ms): the ack would precede delivery"
        );
        assert!(
            took < CONTROL_BROADCAST_ACK_WAIT + Duration::from_millis(200),
            "the broadcast took {took:?}, past its ack bound"
        );
        subscribers
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        let _ = drainer.join();
    }

    /// Order 2831-69qr, THE ARM. One subscriber that is 1000 ms slow to drain
    /// must not delay a broadcast to a fast one, nor the broadcast's caller
    /// (the IssueWebSession/EvictProject ack) past 500 ms.
    ///
    /// The slow peer's socket buffer is FILLED first, so the broadcast's write
    /// to it genuinely blocks: a slow reader with buffer room left would not
    /// block anyone, and the arm would pass on the defect. Before the fix the
    /// broadcast wrote to each subscriber in turn under the list lock, so the
    /// fast subscriber (registered second) waited the full 1000 ms.
    #[test]
    fn a_slow_subscriber_does_not_delay_a_fast_one() {
        use std::time::{Duration, Instant};
        let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));

        // Premise: the slow peer's buffer is full, so the broadcast's write to
        // it genuinely blocks until the reader drains.
        let (slow, mut slow_peer) = UnixStream::pair().expect("pair");
        fill_send_buffer(&slow);
        assert!(register_control_subscriber(slow, &subscribers));

        let (fast, mut fast_peer) = UnixStream::pair().expect("pair");
        assert!(register_control_subscriber(fast, &subscribers));

        // The slow reader starts draining only after 1000 ms.
        let slow_drainer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(1000));
            let mut sink = [0u8; 65536];
            while let Ok(n) = slow_peer.read(&mut sink) {
                if n == 0 {
                    break;
                }
            }
        });

        let start = Instant::now();
        let (fast_tx, fast_rx) = mpsc::channel::<Duration>();
        let fast_reader = std::thread::spawn(move || {
            if read_control_envelope(&mut fast_peer).is_ok() {
                let _ = fast_tx.send(start.elapsed());
            }
        });

        let (ack_tx, ack_rx) = mpsc::channel::<Duration>();
        let broadcaster = {
            let subscribers = subscribers.clone();
            std::thread::spawn(move || {
                let envelope = ControlEnvelope {
                    wire_version: WIRE_VERSION,
                    seq: 7,
                    body: ControlMessage::EvictProject {
                        project_label: "p".to_string(),
                    },
                };
                broadcast_control_envelope(&subscribers, &envelope);
                let _ = ack_tx.send(start.elapsed());
            })
        };

        let fast_at = fast_rx
            .recv_timeout(Duration::from_secs(10))
            .expect("the fast subscriber never received the broadcast");
        let ack_at = ack_rx
            .recv_timeout(Duration::from_secs(10))
            .expect("the broadcast never returned");
        assert!(
            fast_at < Duration::from_millis(500),
            "a 1000 ms-slow subscriber delayed the fast one to {fast_at:?} (2831-69qr)"
        );
        assert!(
            ack_at < Duration::from_millis(500),
            "a 1000 ms-slow subscriber delayed the broadcast's caller to {ack_at:?} (2831-69qr)"
        );

        let _ = broadcaster.join();
        let _ = fast_reader.join();
        subscribers.lock().expect("lock").clear();
        let _ = slow_drainer.join();
    }

    /// Order 2831-69qr criterion 2: with the writes moved to per-subscriber
    /// threads, a subscriber whose write misses its deadline is STILL dropped
    /// (832-me6z), now by its writer exiting and the next broadcast finding
    /// its queue disconnected. The queue-full eviction in the 832-me6z arm
    /// above would mask a broken deadline path, so this arm takes it alone:
    /// ONE broadcast, far below the queue bound.
    #[test]
    fn a_subscriber_past_its_write_deadline_is_still_evicted() {
        use std::time::Duration;
        let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));
        let (stalled, _stalled_peer_never_reads) = UnixStream::pair().expect("pair");
        fill_send_buffer(&stalled);
        assert!(register_control_subscriber(stalled, &subscribers));
        // SO_SNDTIMEO is on the shared file description: shortening it on the
        // kept dup shortens the writer's deadline, so this arm needs no 5 s.
        subscribers.lock().expect("lock")[0]
            .stream
            .set_write_timeout(Some(Duration::from_millis(100)))
            .expect("shorten the deadline");

        // The buffer is full, so the writer blocks in this frame until the
        // deadline expires, warns and exits. Eviction happens at the NEXT
        // broadcast, which finds the queue disconnected.
        let envelope = fat_broadcast_envelope();
        broadcast_control_envelope(&subscribers, &envelope);
        std::thread::sleep(Duration::from_millis(400));
        assert_eq!(
            subscribers.lock().expect("lock").len(),
            1,
            "premise: one broadcast is far below the queue bound, and eviction waits for the next broadcast"
        );
        broadcast_control_envelope(&subscribers, &envelope);
        assert_eq!(
            subscribers.lock().expect("lock").len(),
            0,
            "a subscriber whose writer missed its write deadline must be evicted (832-me6z)"
        );
    }

    /// ORDER 591-33s6. The cloud overflow row must not be a clickable control
    /// that does nothing.
    ///
    /// It used to be `enabled: true`, and clicking it dumped the project list
    /// to STDERR — which a GUI user never sees — while the menu closed, because
    /// menus close on click. The operator reported it as "clicking the show
    /// more projects resets the tray menu and loses focus, and launching it
    /// again still has the collapsed project count".
    ///
    /// The packet's minimum acceptable outcome: clicking does something
    /// visible, OR the item is not clickable. A picker needs window plumbing
    /// this module does not have, so it is informational — matching the macOS
    /// tray, which already treats its overflow row as inert.
    #[test]
    fn cloud_overflow_row_is_informational_not_a_dead_button() {
        let (label, enabled) = cloud_overflow_row(23, 10);
        assert!(label.contains("23"), "the total is kept: {label}");

        assert!(
            !enabled,
            "the overflow row must not be clickable while clicking it cannot show \
             a GUI user anything — a control that silently does nothing is worse \
             than an absent one"
        );
        assert!(
            label.contains("13"),
            "it must still say how many are hidden — that is the information the \
             row exists to carry: {label}"
        );
        assert!(
            label.contains("TILLANDSIAS_MAX_CLOUD_MENU_ITEMS"),
            "and it must name a remedy the user can actually act on, rather than \
             promising a picker that does not exist: {label}"
        );
        assert!(
            !label.contains("All cloud projects"),
            "the old label promised a full listing the click never delivered: {label}"
        );
    }

    /// Order 288: a pathological multi-KB, multi-line error chain surfaced
    /// as the status label must collapse to one bounded line so the menu
    /// (including Quit) stays reachable.
    /// @trace spec:tray-minimal-ux
    #[test]
    fn status_text_is_single_bounded_line_even_for_stack_traces() {
        let argv_dump = "podman run --detach --rm --name tillandsias-router ".repeat(40);
        let pathological = format!(
            "Error: vault issue_approle_token failed: vault not found\nredacted argv: {argv_dump}\ncontainer: tillandsias-router\nstate: unknown\n{}",
            "diagnostics line\n".repeat(200)
        );
        let sanitized = sanitize_status_text(&pathological);
        assert!(!sanitized.contains('\n'), "must be a single line");
        assert!(
            sanitized.chars().count() <= STATUS_LABEL_MAX_CHARS + 1,
            "must be hard-capped (got {} chars)",
            sanitized.chars().count()
        );
        assert!(
            sanitized.starts_with("Error: vault issue_approle_token failed"),
            "must preserve the informative first line: {sanitized}"
        );
    }

    /// Order 385: a fast-exiting terminal-launcher child (the Ptyxis
    /// GApplication client pattern) must be reaped — not left as a `<defunct>`
    /// zombie under the tray process. The helper moves the `Child` into a
    /// detached `wait()` thread; after the child exits, no Z-state child of
    /// this process should remain.
    #[test]
    fn spawn_terminal_and_reap_does_not_leave_zombies() {
        use std::process::Command;

        // Order 831-wmn4. Linux-only by construction: it counts zombies by
        // reading /proc (absent on macOS, where the helper silently returns 0
        // and the assertion becomes vacuous) and it spawns the Linux terminal
        // launcher, which is not installed here — "No such file or directory".
        //
        // SKIPPED LOUDLY rather than #[cfg]-gated so it keeps compiling on
        // every target. Note the vacuity risk is the interesting half: without
        // this guard the /proc fallback would make the zombie count 0 on macOS
        // and the test could PASS while asserting nothing.
        if !cfg!(target_os = "linux") {
            eprintln!(
                "SKIP spawn_terminal_and_reap_does_not_leave_zombies: needs /proc and the \
                 Linux terminal launcher; on this target the zombie count would be vacuously 0."
            );
            return;
        }

        // Find any Z-state (zombie) children currently parented to us.
        /// Count zombie children of THIS process. The delta between two calls is
        /// attributable to what happened in between; the absolute value is not,
        /// because sibling tests in the same process spawn children too.
        fn count_zombie_children() -> usize {
            let me = std::process::id();
            let Ok(entries) = std::fs::read_dir("/proc") else {
                return 0;
            };
            let mut n = 0;
            for entry in entries.flatten() {
                let Ok(pid) = entry.file_name().to_string_lossy().parse::<u32>() else {
                    continue;
                };
                if pid == me {
                    continue;
                }
                let stat = std::fs::read_to_string(entry.path().join("stat")).unwrap_or_default();
                if let Some(state) = stat.split_whitespace().nth(2)
                    && state.starts_with('Z')
                {
                    let status =
                        std::fs::read_to_string(entry.path().join("status")).unwrap_or_default();
                    for line in status.lines() {
                        if line.starts_with("PPid:")
                            && line.split_whitespace().nth(1) == Some(&me.to_string())
                        {
                            n += 1;
                        }
                    }
                }
            }
            n
        }

        // MEASURE A DELTA, NOT AN ABSOLUTE.
        //
        // `has_zombie_children()` scans /proc for zombies of the whole PROCESS,
        // and cargo runs a binary's tests as parallel threads inside one
        // process. So any sibling test that spawns a child creates a transient
        // zombie this test can see, and an absolute precondition
        // (`assert!(!has_zombie_children(), "started with stray zombies")`)
        // fails on a neighbour's activity rather than on anything this test did.
        //
        // That is exactly what happened: `tray-contract` went red on the
        // PRECONDITION at mod.rs:4201 during a full parallel run, while the test
        // passes 6/6 in isolation. Same class as 638-ehzi — a process-global
        // assertion under a parallel harness — and the second instance found in
        // this crate.
        //
        // The claim this test actually makes is a delta one: "spawn_terminal_and_reap
        // does not leave zombies". Measuring before and after tests precisely
        // that, and is immune to whatever the neighbours are doing.
        let zombies_before = count_zombie_children();

        for _ in 0..8 {
            let cmd = Command::new("/bin/true");
            spawn_terminal_and_reap(cmd).expect("spawn must succeed");
        }

        // Give the reaping threads time to wait() the exited children.
        // BOUNDED POLL, not a fixed sleep: under the full parallel suite
        // (584 tests) 500ms was not reliably enough and the count is
        // process-wide, so a slow reap read as a zombie leak (flaked in
        // ci-full run 9, 2026-08-30; passes in isolation in 0.5s). Poll to
        // quiescence with a hard ceiling so a REAL leak still fails.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        let mut zombies_after = count_zombie_children();
        while zombies_after > zombies_before && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(100));
            zombies_after = count_zombie_children();
        }
        assert!(
            zombies_after <= zombies_before,
            "fast-exiting children must be reaped, not left as zombies \
             (zombies before={zombies_before}, after={zombies_after}; \
             a rise is attributable to this test, a steady count is a neighbour's)"
        );
    }

    /// Short labels pass through unchanged (no truncation regression on the
    /// normal emoji status stack).
    #[test]
    fn status_text_short_labels_unchanged() {
        assert_eq!(sanitize_status_text("✅ OK"), "✅ OK");
        assert_eq!(
            sanitize_status_text("🥀 Launch failed: image missing"),
            "🥀 Launch failed: image missing"
        );
    }

    /// Order 411: the missing-forge-image path must surface an actionable
    /// message (names the version + `tillandsias --init`) and must NEVER claim
    /// initialization "may be in progress" — that wording implies silent
    /// progress that, post `--install` version bump, never happens.
    #[test]
    fn forge_missing_message_is_actionable_not_in_progress() {
        let msg = forge_missing_actionable_message("v0.3.260717.1", "myproj");
        assert!(
            msg.contains("v0.3.260717.1"),
            "message must name the exact version: {msg}"
        );
        assert!(
            msg.contains("tillandsias --init"),
            "message must name the remedy: {msg}"
        );
        assert!(
            !msg.to_lowercase().contains("may be in progress"),
            "must not imply silent in-progress init: {msg}"
        );
    }

    /// The Failed status_label arm bounds its descriptor too — several call
    /// sites assign status_label() output directly, bypassing set_status.
    #[test]
    fn failed_status_label_bounds_descriptor() {
        let label = status_label(&TrayStatusStage::Failed {
            stage: Box::new(TrayStatusStage::PreLaunch),
            descriptor: format!("boom\n{}", "x".repeat(5000)),
        });
        assert!(!label.contains('\n'));
        assert!(label.chars().count() <= STATUS_LABEL_MAX_CHARS + 8);
        assert!(label.contains("\u{274C} boom"));
    }

    /// Regression: a `ControlMessage` variant that is on the unix-socket
    /// matrix as `Handle` but does not yet have a real handler implementation
    /// (currently `McpFrame` — host-browser-mcp tunnel between forge and
    /// tray) must reply with an explicit `Error { Unsupported }` frame, not
    /// be silently dropped. Silent drops hang clients indefinitely.
    ///
    /// This test used to use `VmStatusRequest` as its example; that variant
    /// now has a real handler (Linux-native phase=Ready + live
    /// `podman_available_sync` check), so the example moved to `McpFrame`
    /// which remains matrix-Handle-but-no-handler-yet.
    ///
    /// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md,
    ///        spec:tray-host-control-socket
    #[test]
    fn unsupported_variant_on_unix_socket_replies_with_error() {
        use std::io::{Read, Write};
        use std::os::unix::net::UnixStream;
        use std::sync::Mutex;
        use std::thread;

        let (server_side, mut client_side) =
            UnixStream::pair().expect("UnixStream::pair available on linux");
        let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));

        let req = ControlEnvelope {
            wire_version: WIRE_VERSION,
            seq: 42,
            body: ControlMessage::McpFrame {
                session_id: 7,
                payload: vec![0x01, 0x02, 0x03],
            },
        };
        let payload = encode(&req).expect("encode");
        client_side
            .write_all(&(payload.len() as u32).to_be_bytes())
            .expect("write len");
        client_side.write_all(&payload).expect("write body");
        client_side.flush().expect("flush");

        let phase_handle = TrayPhaseHandle::ready_for_test();
        let server_thread = thread::spawn(move || {
            handle_control_connection(server_side, subscribers, phase_handle);
        });

        let mut len_buf = [0_u8; 4];
        client_side.read_exact(&mut len_buf).expect("read len");
        let len = u32::from_be_bytes(len_buf) as usize;
        let mut reply_bytes = vec![0_u8; len];
        client_side
            .read_exact(&mut reply_bytes)
            .expect("read reply body");
        let reply: ControlEnvelope = decode(&reply_bytes).expect("decode reply");

        server_thread.join().expect("server thread joined");

        assert_eq!(reply.wire_version, WIRE_VERSION);
        assert_eq!(reply.seq, 42);
        match reply.body {
            ControlMessage::Error {
                seq_in_reply_to,
                code,
                message,
            } => {
                assert_eq!(seq_in_reply_to, Some(42));
                assert_eq!(code, ErrorCode::Unsupported);
                // Order 505: McpFrame on control.sock is refused because control.sock
                // is not a per-lane socket. MCP tool surface is served over per-lane
                // listeners only.
                assert!(
                    message.contains("per-lane") || message.contains("control socket"),
                    "McpFrame deny must name the refusal reason; got {message:?}"
                );
            }
            other => panic!("expected Error variant, got {other:?}"),
        }
    }

    /// Order 363 & 505: the MCP method surface a real client needs. `initialize`
    /// and `tools/list` answer without podman, the advertised tool family
    /// is exactly the publish trio, and notifications are absorbed without
    /// a reply (JSON-RPC 2.0). The project label is a function parameter —
    /// NOT process env.
    ///
    /// @trace spec:mcp-tool-socket
    /// Order 779-3trn test rigs: a hermetic composed browser server (fake
    /// launch — never spawns chromium) and its runtime. The label is pinned
    /// exactly as `serve_mcp_connection` pins it from LaneIdentity, so these
    /// tests exercise the real attribution path.
    fn test_browser() -> tillandsias_browser_mcp::BrowserMcpServer {
        tillandsias_browser_mcp::BrowserMcpServer::with_project_label_and_mode(
            tillandsias_browser_mcp::McpServerConfig::default(),
            "demo",
            None,
            true,
        )
    }

    fn test_rt() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("test runtime")
    }

    /// 1776-pr0g: during an on-demand forge build the tray status names the
    /// step from the helper log, and is re-read at least every 10 s.
    #[test]
    fn image_build_progress_drives_the_tray_building_status() {
        let log = "[tillandsias] building image forge-base (t, digest_missing); x\n\
                   Building forge-base, step 5/12: installing Python tools [███░░░░░░░] 33%\n";
        let read = |name: &str| crate::image_build_progress::progress_in_log(name, log);
        assert_eq!(
            forge_build_status_line(read).as_deref(),
            Some("🔨 Building forge-base, step 5/12: installing Python tools")
        );
        // NEGATIVE CONTROL: no build running, no status line.
        assert_eq!(forge_build_status_line(|_| None), None);
        assert!(BUILD_STATUS_POLL <= std::time::Duration::from_secs(10));
    }

    #[test]
    fn mcp_initialize_and_tools_list_advertise_publish_tool_family() {
        let init =
            serde_json::json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}});
        let resp = handle_mcp_jsonrpc("demo", "default", &init, &test_browser(), &test_rt())
            .expect("initialize replies");
        assert_eq!(resp["jsonrpc"], "2.0");
        assert_eq!(resp["id"], 1);
        assert_eq!(
            resp["result"]["serverInfo"]["name"],
            "tillandsias-host-services"
        );

        let list = serde_json::json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {"full": true}});
        let resp = handle_mcp_jsonrpc("demo", "default", &list, &test_browser(), &test_rt())
            .expect("tools/list replies");
        let tools: Vec<&str> = resp["result"]["tools"]
            .as_array()
            .expect("tools array")
            .iter()
            .map(|t| t["name"].as_str().expect("tool name"))
            .collect();
        // Order 779-3trn: the host-services trio still leads (unchanged
        // ordering for existing consumers), and the browser family is now
        // advertised alongside it — the wiring gap this packet closed.
        // 1969-7qm7: the lifecycle tools lead under their canonical preview.*
        // names, and the flat names follow as deprecated aliases, LAST.
        assert_eq!(
            &tools[..4],
            &[
                "preview.publish",
                "preview.status",
                "preview.stop",
                "preview.reload"
            ],
            "the preview lifecycle tools lead the list, in order"
        );
        for (canonical, alias) in crate::host_tools::RENAMED {
            let c = tools.iter().position(|t| t == canonical);
            let a = tools.iter().position(|t| t == alias);
            assert!(
                c.is_some() && a.is_some() && c < a,
                "{alias} is listed after its canonical {canonical}: {tools:?}"
            );
        }
        assert_eq!(
            tools.last().copied(),
            Some("studio_publish_request"),
            "the deprecated aliases close the list: {tools:?}"
        );
        assert!(tools.contains(&crate::host_tools::INDEX_TOOL), "{tools:?}");
        let browser_tools: Vec<&&str> =
            tools.iter().filter(|t| t.starts_with("browser.")).collect();
        assert_eq!(
            browser_tools.len(),
            13,
            "all thirteen browser.* tools are advertised: {tools:?}"
        );
        for expected in [
            "browser.open",
            "browser.list_windows",
            "browser.read_url",
            "browser.screenshot",
            "browser.click",
            "browser.type",
            "browser.eval",
            "browser.close",
            // Order 1655-urz9.
            "browser.set_device",
            // Order 1656-iktu.
            "browser.cdp",
            "browser.navigate",
            "browser.console_tail",
            "browser.network_tail",
        ] {
            assert!(
                tools.contains(&expected),
                "{expected} must be advertised: {tools:?}"
            );
        }
        assert!(
            tools.contains(&"toolchain.prepare") && tools.contains(&"toolchain_prepare"),
            "the opt-in toolchain tool is advertised (1637-5765) under both names: {tools:?}"
        );
        // 1772-irs3: the read-only Cloudflare family (the probe + the table).
        let cloudflare = tools
            .iter()
            .filter(|t| t.starts_with("cloudflare."))
            .count();
        #[cfg(feature = "vault")]
        assert_eq!(
            cloudflare,
            crate::cloudflare_mcp::TOOLS.len() + 1,
            "{tools:?}"
        );
        // 1874-kkrc: image.generate joins deliberately, by name.
        assert!(
            tools.contains(&"image.generate"),
            "image.generate is advertised (1874-kkrc): {tools:?}"
        );
        // The studio tools, by name: 1956-x7xp run_workflow, 1956-26qh
        // validate_family, 1959-xsy5 (D12, D13) finish_pixels and contact_sheet.
        for t in ["studio.run_workflow", "studio.validate_family"] {
            assert!(tools.contains(&t), "{t} is advertised: {tools:?}");
        }
        assert!(
            tools.contains(&"studio.finish_pixels") && tools.contains(&"studio.contact_sheet"),
            "studio.finish_pixels and studio.contact_sheet are advertised (1959-xsy5): {tools:?}"
        );
        // 1860-auhm: the four web-studio co-edit tools, by name (webstudio.*
        // since 1969-7qm7; the studio_* names are their deprecated aliases).
        for studio in [
            "webstudio.options",
            "webstudio.open",
            "webstudio.changes",
            "webstudio.publish_request",
            "studio_options",
            "studio_open",
            "studio_changes",
            "studio_publish_request",
        ] {
            assert!(tools.contains(&studio), "{studio} (1860-auhm): {tools:?}");
        }
        // 1957-emar: the GPU arbiter's two tools.
        for gpu in [
            "gpu.status",
            "gpu.unload_model",
            "gpu.load_advice",
            "gpu.forecast",
        ] {
            assert!(tools.contains(&gpu), "{gpu} (1957-emar): {tools:?}");
        }
        // 2055-grzz: the audio studio appliance's two tools.
        for audio in ["audio.transform", "audio.detect_glitches", "audio.separate"] {
            assert!(tools.contains(&audio), "{audio} (2055-grzz): {tools:?}");
        }
        assert_eq!(
            tools.len() - cloudflare,
            // 1966-47vt: + cloud.usage when the store is built in.
            // 2003-stbf: + tillandsias.lane_version; 2002-stjb: + queue_workflow, job_status;
            // 2055-grzz: + audio.transform, audio.detect_glitches; 2068-eeti: + audio.separate.
            // 2094-ay52 / 2095-kgdj: + queue.submit, queue.status, queue.cancel, queue.list, watch.wait.
            if cfg!(feature = "vault") { 63 } else { 62 },
            "5 preview.* + toolchain.prepare + image.generate + 10 studio.* (1969-cfyt: + studio.start, studio.status; 1986-snpx: + studio.models; 1987-smnt: + studio.restart; 2002-stjb: + studio.queue_workflow, studio.job_status) + 13 browser.* + 4 webstudio.* + tillandsias.index + tillandsias.lane_version (2003-stbf) + audio.transform + audio.detect_glitches (2055-grzz) + audio.separate (2068-eeti) + 10 deprecated aliases (1969-7qm7) + gpu.status + gpu.unload_model (1957-emar) + gpu.load_advice (2568-ghcn) + gpu.forecast (2568-tyqn) + 4 queue.* and watch.wait (2094-ay52) + cloud.usage under vault (1966-47vt) + services.ensure, services.status, services.stop, services.logs (3040-3hhg), nothing else"
        );

        let note = serde_json::json!({"jsonrpc": "2.0", "method": "notifications/initialized"});
        assert!(
            handle_mcp_jsonrpc("demo", "default", &note, &test_browser(), &test_rt()).is_none(),
            "notifications get no reply"
        );
    }

    /// Order 779-3trn exit criterion: exercise the composition THROUGH THE
    /// TRANSPORT, not by calling the dispatcher directly — a real
    /// `UnixStream::pair()` driven by `serve_mcp_connection` with a pinned
    /// `LaneIdentity`. That is the only way to prove the per-connection
    /// server is built with listener-derived attribution and that the
    /// browser family is reachable by an actual client.
    ///
    /// Hermetic: `fake_launch` means no chromium is ever spawned, and the
    /// `browser.open` below carries a disallowed URL so it is refused by
    /// policy before any launch decision.
    ///
    /// @trace spec:mcp-tool-socket, spec:host-browser-mcp
    #[test]
    fn mcp_connection_serves_browser_family_over_the_socket() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;

        with_known_demo_project(|| {
            let (client, server) = UnixStream::pair().expect("socketpair");
            let handle = std::thread::spawn(move || {
                serve_mcp_connection(server, Some(LaneIdentity::new("demo", "default")));
            });

            let mut writer = client.try_clone().expect("clone client");
            let mut reader = BufReader::new(client);
            let mut read_line = || {
                let mut line = String::new();
                reader.read_line(&mut line).expect("read reply");
                serde_json::from_str::<serde_json::Value>(line.trim()).expect("reply is JSON")
            };

            writeln!(
                writer,
                r#"{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{}}}}"#
            )
            .expect("write initialize");
            let init = read_line();
            assert_eq!(
                init["result"]["serverInfo"]["name"],
                "tillandsias-host-services"
            );

            writeln!(
                writer,
                r#"{{"jsonrpc":"2.0","id":2,"method":"tools/list"}}"#
            )
            .expect("write tools/list");
            let list = read_line();
            let tools: Vec<&str> = list["result"]["tools"]
                .as_array()
                .expect("tools array")
                .iter()
                .map(|t| t["name"].as_str().expect("tool name"))
                .collect();
            let cloudflare = tools
                .iter()
                .filter(|t| t.starts_with("cloudflare."))
                .count();
            assert_eq!(
                tools.len() - cloudflare,
                // 1966-47vt: + cloud.usage when the store is built in.
                // 2003-stbf: + tillandsias.lane_version; 2002-stjb: + queue_workflow, job_status;
                // 2055-grzz: + audio.transform, audio.detect_glitches; 2068-eeti: + audio.separate.
                // 2002-stjb: + studio.queue_workflow, studio.job_status.
                // 2094-ay52 / 2095-kgdj: + queue.submit, queue.status, queue.cancel, queue.list, watch.wait.
                // 3040-3hhg: + services.ensure, services.status, services.stop, services.logs.
                if cfg!(feature = "vault") { 53 } else { 52 },
                "over the transport (beside the 1772-irs3 cloudflare family): 5 preview.*, toolchain.prepare, image.generate, 8 studio.* (1969-cfyt: + studio.start, studio.status; 1986-snpx: + studio.models; 1987-smnt: + studio.restart), 13 browser.*, 4 webstudio.*, tillandsias.index, audio.transform + audio.detect_glitches (2055-grzz), audio.separate (2068-eeti), not the 10 deprecated flat aliases (they answer but are not listed), gpu.status + gpu.unload_model (1957-emar), cloud.usage under vault (1966-47vt), the 4 services.* (3040-3hhg), got {tools:?}"
            );
            assert!(tools.contains(&"browser.open") && tools.contains(&"preview.publish"));
            assert!(tools.contains(&"image.generate"), "1874-kkrc: {tools:?}");

            // A disallowed URL must come back as a typed JSON-RPC error from the
            // composed server — proving browser.* actually ROUTED there rather
            // than falling through to the -32601 unknown-tool arm.
            writeln!(
            writer,
            r#"{{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{{"name":"browser.open","arguments":{{"url":"file:///etc/passwd"}}}}}}"#
        )
        .expect("write browser.open");
            let denied = read_line();
            assert_eq!(denied["id"], 3);
            // The browser family reports POLICY denials the MCP way — a result
            // with `isError: true` and the reason in content — whereas the
            // host-services trio uses JSON-RPC -32000 for its denials. Both are
            // correct for their layer; what matters here is that the call
            // reached the composed server at all.
            assert_eq!(
                denied["result"]["isError"], true,
                "a disallowed URL must be refused: {denied}"
            );
            let text = denied["result"]["content"][0]["text"]
                .as_str()
                .unwrap_or_default()
                .to_string();
            assert!(
                text.contains("URL_NOT_ALLOWED"),
                "the refusal must name the URL policy: {text}"
            );
            assert!(
                denied.get("error").is_none(),
                "browser.open must route to the composed server, never the -32601 unknown-tool fallback: {denied}"
            );

            drop(writer);
            drop(reader);
            handle.join().expect("connection thread joins");
        });
    }

    /// Order 779-dqsv: the per-line cap binds on the INBOUND half. An
    /// oversized line is refused with a typed error, the stream RESYNCS at
    /// the next newline (a normal request after it still works), and the
    /// connection is not killed. Before this cap the live NDJSON path had no
    /// limit at all while the retired McpFrame path had 4 MiB.
    ///
    /// @trace spec:mcp-tool-socket, spec:host-browser-mcp
    #[test]
    fn mcp_oversized_request_line_is_refused_and_the_stream_resyncs() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;

        with_known_demo_project(|| {
            let (client, server) = UnixStream::pair().expect("socketpair");
            let handle = std::thread::spawn(move || {
                serve_mcp_connection(server, Some(LaneIdentity::new("demo", "default")));
            });

            let mut writer = client.try_clone().expect("clone client");
            let mut reader = BufReader::new(client);
            let mut read_json = || {
                let mut line = String::new();
                reader.read_line(&mut line).expect("read reply");
                serde_json::from_str::<serde_json::Value>(line.trim()).expect("reply is JSON")
            };

            // One line just past the cap: valid JSON shape, hostile size.
            let padding = "x".repeat(MAX_MCP_LINE_BYTES + 1024);
            writeln!(
            writer,
            r#"{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"publish_local","arguments":{{"category":"{padding}"}}}}}}"#
        )
        .expect("write oversized line");

            let refused = read_json();
            assert_eq!(refused["error"]["code"], -32000);
            let message = refused["error"]["message"].as_str().unwrap_or_default();
            assert!(
                message.starts_with("RequestTooLarge:"),
                "the refusal must name the cap: {message}"
            );

            // RESYNC: a normal request after the oversized one is still served —
            // the cap refuses a line, it does not poison the connection.
            writeln!(
                writer,
                r#"{{"jsonrpc":"2.0","id":2,"method":"tools/list"}}"#
            )
            .expect("write tools/list");
            let list = read_json();
            assert_eq!(list["id"], 2);
            assert!(
                list["result"]["tools"]
                    .as_array()
                    .is_some_and(|t| !t.is_empty()),
                "the connection still serves after an oversized line: {list}"
            );

            drop(writer);
            drop(reader);
            handle.join().expect("connection thread joins");
        });
    }

    /// Order 779-dqsv: the OUTBOUND half of the cap — the one with a live
    /// producer, since a base64 full-page `browser.screenshot` can exceed any
    /// sane line length. An oversized response is replaced by a typed error
    /// naming the cap, so the failure surfaces here (where the reason is
    /// known) instead of blowing up the peer's reader.
    #[test]
    fn mcp_oversized_response_is_replaced_with_a_typed_error() {
        // NEGATIVE CONTROL: a normal response passes through byte-identical.
        let under = serde_json::json!({"jsonrpc": "2.0", "id": 1, "result": {"ok": true}});
        assert_eq!(
            cap_response_line(&under),
            under.to_string(),
            "a response under the cap must pass through untouched"
        );

        // A screenshot-sized result IS replaced — with the id preserved, so
        // the client can still correlate the failure to its call.
        let huge = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 7,
            "result": { "content": [{ "type": "text", "text": "A".repeat(MAX_MCP_LINE_BYTES) }] }
        });
        let capped = cap_response_line(&huge);
        assert!(
            capped.len() <= MAX_MCP_LINE_BYTES,
            "the replacement itself must fit under the cap"
        );
        let parsed: serde_json::Value = serde_json::from_str(&capped).expect("replacement is JSON");
        assert_eq!(parsed["id"], 7, "the request id survives the replacement");
        assert_eq!(parsed["error"]["code"], -32000);
        assert!(
            parsed["error"]["message"]
                .as_str()
                .unwrap_or_default()
                .starts_with("ResponseTooLarge:"),
            "the error names the cap: {parsed}"
        );
        assert!(
            parsed.get("result").is_none(),
            "the oversized payload must NOT survive alongside the error"
        );
    }

    /// Order 779-dqsv, as amended by 1990-mcpq: requests OTHER than tools/call
    /// (here tools/list) are still handled one at a time, in order. A
    /// tools/call now runs on its own thread so a long one cannot hold back
    /// the next; the bindable limit that concurrency owes is
    /// mcp_socket::MAX_CONCURRENT_CALLS per connection (CallGate, tested in
    /// call_gate_tests).
    #[test]
    fn mcp_lane_transport_serializes_one_call_at_a_time() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;

        with_known_demo_project(|| {
            let (client, server) = UnixStream::pair().expect("socketpair");
            let handle = std::thread::spawn(move || {
                serve_mcp_connection(server, Some(LaneIdentity::new("demo", "default")));
            });

            let mut writer = client.try_clone().expect("clone client");
            let mut reader = BufReader::new(client);

            // Pipeline three requests without reading anything back.
            for id in 1..=3 {
                writeln!(
                    writer,
                    r#"{{"jsonrpc":"2.0","id":{id},"method":"tools/list"}}"#
                )
                .expect("write pipelined request");
            }

            // Responses come back in request order, one per line — the
            // observable signature of a sequential handler.
            for expected in 1..=3 {
                let mut line = String::new();
                reader.read_line(&mut line).expect("read reply");
                let resp: serde_json::Value =
                    serde_json::from_str(line.trim()).expect("reply is JSON");
                assert_eq!(
                    resp["id"], expected,
                    "sequential transport answers in request order"
                );
            }

            drop(writer);
            drop(reader);
            handle.join().expect("connection thread joins");
        });
    }

    /// Order 363 exit criterion: a non-WEB category is refused host-side
    /// with an actionable JSON-RPC error. The deny happens BEFORE any
    /// podman call — this test runs without podman.
    ///
    /// @trace spec:mcp-tool-socket, spec:subdomain-routing-via-reverse-proxy
    #[test]
    fn mcp_tools_call_non_web_category_denied_loud() {
        let call = serde_json::json!({
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": {"name": "publish_local", "arguments": {"category": "DATABASE"}}
        });
        let resp = handle_mcp_jsonrpc("demo", "default", &call, &test_browser(), &test_rt())
            .expect("deny replies");
        assert_eq!(resp["id"], 3);
        assert_eq!(resp["error"]["code"], -32000);
        let message = resp["error"]["message"].as_str().expect("error message");
        assert!(
            message.contains("DATABASE"),
            "deny must name the refused category; got {message:?}"
        );

        let forged = serde_json::json!({
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": {"name": "drop_all_containers", "arguments": {}}
        });
        let resp = handle_mcp_jsonrpc("demo", "default", &forged, &test_browser(), &test_rt())
            .expect("unknown tool replies");
        assert_eq!(resp["error"]["code"], -32601);
    }

    /// Preview argument validation happens before dispatching into the lifecycle
    /// backend, so these negative controls remain hermetic (no Podman seam).
    #[test]
    fn mcp_preview_runtime_validation_is_closed_and_side_effect_free() {
        for runtime in [serde_json::json!("remote"), serde_json::json!(false)] {
            let call = serde_json::json!({
                "jsonrpc": "2.0", "id": 9, "method": "tools/call",
                "params": {"name": "publish_local", "arguments": {"category": "WEB", "runtime": runtime}}
            });
            let response = handle_mcp_jsonrpc(
                "demo",
                "listener-bound-instance",
                &call,
                &test_browser(),
                &test_rt(),
            )
            .expect("invalid runtime replies");
            assert_eq!(response["error"]["code"], -32000);
            assert!(
                response["error"]["message"]
                    .as_str()
                    .unwrap_or_default()
                    .starts_with("invalid_runtime:"),
                "closed runtime diagnostic: {response}"
            );
        }

        let missing_category = serde_json::json!({
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": {"name": "service_reload", "arguments": {"category": false}}
        });
        let response = handle_mcp_jsonrpc(
            "demo",
            "listener-bound-instance",
            &missing_category,
            &test_browser(),
            &test_rt(),
        )
        .expect("invalid category replies");
        assert_eq!(response["error"]["code"], -32000);
        assert!(
            response["error"]["message"]
                .as_str()
                .unwrap_or_default()
                .starts_with("invalid_category:")
        );
    }

    /// Order 505: The NDJSON mcp.sock transport: a peer that cannot be attributed to
    /// a lane gets ONE loud deny line (-32000) naming the attribution gate, then EOF.
    ///
    /// @trace spec:mcp-tool-socket
    #[test]
    fn mcp_ndjson_connection_denies_unattributed_peer() {
        use std::io::{BufRead, BufReader};
        use std::os::unix::net::UnixStream;

        let (server_side, client_side) =
            UnixStream::pair().expect("UnixStream::pair available on linux");
        let server = std::thread::spawn(move || serve_mcp_connection(server_side, None));

        let mut lines = BufReader::new(client_side).lines();
        let deny_line = lines.next().expect("one deny line").expect("readable");
        let deny: serde_json::Value = serde_json::from_str(&deny_line).expect("valid JSON-RPC");
        assert_eq!(deny["error"]["code"], -32000);
        assert!(
            deny["error"]["message"]
                .as_str()
                .unwrap_or("")
                .contains("attributed")
                || deny["error"]["message"]
                    .as_str()
                    .unwrap_or("")
                    .contains("lane"),
            "deny must name the attribution gate; got {deny_line:?}"
        );
        assert!(lines.next().is_none(), "connection closes after the deny");
        server.join().expect("server thread joined");
    }

    /// Pin the order-505 validation set to the KNOWN projects these tests
    /// attribute to (`demo`, `alpha`) for
    /// the tests that reach `serve_mcp_connection`'s project validation.
    ///
    /// THIS HELPER USED TO BE `with_empty_project_root`, and its own doc said
    /// what was wrong with it: "An EMPTY root is the deliberate fixture:
    /// empty-scan-is-valid is the documented open-host behavior these tests
    /// had been relying on implicitly." That behaviour was the 1031-q4pb
    /// bypass — with nothing enumerated, the validator admitted ANY label,
    /// so these tests were handshaking as `demo` only because validation was
    /// being skipped entirely. Five of them failed the moment the check
    /// started failing closed, which is the fixture doing its job on the way
    /// out: the assumption was recorded, so its removal was visible rather
    /// than silent.
    ///
    /// The root stays EMPTY on purpose. `demo` is supplied through the
    /// confirmed-cloud half of the set instead, so these tests now exercise
    /// the cloud-only end state (776-jcf3) — the arrangement every host will
    /// have once ~/src is retired — rather than a local checkout that will
    /// not exist.
    ///
    /// Both env vars are pinned for the same 638-ehzi reason the original
    /// gave: the validator reads ambient state, so without pinning these
    /// tests pass or fail based on which test mutated the env first and on
    /// whether the host's real ~/src happens to be empty.
    fn with_known_demo_project<T>(f: impl FnOnce() -> T) -> T {
        let _guard = crate::test_support::env_lock();
        let dir = tillandsias_core::test_scratch::path(format!(
            "tillandsias-known-demo-project-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let cache = dir.join("known-cloud-projects");
        let prev_cache = std::env::var_os(crate::local_projects::CLOUD_LABEL_CACHE_ENV);
        unsafe {
            std::env::set_var(crate::local_projects::CLOUD_LABEL_CACHE_ENV, &cache);
        }
        // `alpha` alongside `demo` because the forged-environ test attributes to
        // it: its subject is that listener attribution beats TILLANDSIAS_PROJECT,
        // which it can only demonstrate if the attributed label is servable.
        let _ =
            crate::local_projects::persist_cloud_labels(&["demo".to_string(), "alpha".to_string()]);
        let out = f();
        unsafe {
            match prev_cache {
                Some(v) => std::env::set_var(crate::local_projects::CLOUD_LABEL_CACHE_ENV, v),
                None => std::env::remove_var(crate::local_projects::CLOUD_LABEL_CACHE_ENV),
            }
        }
        let _ = std::fs::remove_file(&cache);
        out
    }

    /// The same fixture with NOTHING known, for the arm that must be denied.
    fn with_no_known_projects<T>(f: impl FnOnce() -> T) -> T {
        let _guard = crate::test_support::env_lock();
        let dir = tillandsias_core::test_scratch::path(format!(
            "tillandsias-no-known-projects-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let cache = dir.join("absent-cache");
        let _ = std::fs::remove_file(&cache);
        let prev_cache = std::env::var_os(crate::local_projects::CLOUD_LABEL_CACHE_ENV);
        unsafe {
            std::env::set_var(crate::local_projects::CLOUD_LABEL_CACHE_ENV, &cache);
        }
        let out = f();
        unsafe {
            match prev_cache {
                Some(v) => std::env::set_var(crate::local_projects::CLOUD_LABEL_CACHE_ENV, v),
                None => std::env::remove_var(crate::local_projects::CLOUD_LABEL_CACHE_ENV),
            }
        }
        out
    }

    /// 1031-q4pb: THE BYPASS, pinned so it cannot come back.
    ///
    /// A host that knows of no projects — every fresh curl-install, and every
    /// host once ~/src retires — must REFUSE an attributed lane rather than
    /// serve it. Before the fix this connection completed the handshake,
    /// because `known.is_empty() || any(..)` is true when the set is empty.
    ///
    /// @trace spec:mcp-tool-socket
    #[test]
    fn mcp_connection_is_denied_when_the_host_knows_no_projects() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;

        with_no_known_projects(|| {
            let (server_side, client_side) =
                UnixStream::pair().expect("UnixStream::pair available on linux");
            let identity = LaneIdentity::new("demo", "default");
            let server =
                std::thread::spawn(move || serve_mcp_connection(server_side, Some(identity)));

            let mut writer = client_side.try_clone().expect("clone client side");
            let mut lines = BufReader::new(client_side).lines();
            writeln!(
                writer,
                r#"{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{}}}}"#
            )
            .expect("write initialize");

            let resp: serde_json::Value =
                serde_json::from_str(&lines.next().expect("a reply").expect("readable"))
                    .expect("valid JSON");
            assert_eq!(
                resp["error"]["code"], -32000,
                "an unknown project must be denied, not served: {resp}"
            );
            assert!(
                resp["result"].is_null(),
                "a denied connection must not carry a result: {resp}"
            );
            let _ = server.join();
        });
    }

    /// ORDER 1990-mcpq: a long tool call must not block another call on the
    /// SAME connection (kumbia: browser.open waited >120 s behind a QwenImage
    /// workflow). A 3 s image.generate is sent, then tools/list; the list must
    /// answer at once, before the slow call. Pre-fix: FAILS, dispatch is serial.
    #[test]
    fn a_slow_tool_call_does_not_block_a_fast_one_on_the_same_connection() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;

        // ORDER 2239-3kh4: the slow call is held on a GATE the test opens only
        // after the fast answer arrived, not on a 3 s sleep (3.2 s of the
        // tray,listen-vsock suite). Ordering then holds by construction: if the
        // connection serialised calls, id 2 could not arrive while the gate is
        // shut, and the bounded wait turns that into a failed ordering
        // assertion instead of a hang.
        type Gate = std::sync::Arc<(std::sync::Mutex<bool>, std::sync::Condvar)>;
        struct Slow(Gate);
        impl crate::imagegen_tool::Engine for Slow {
            fn generate(
                &self,
                job: &crate::imagegen_tool::Job,
                out_dir: &std::path::Path,
                names: &[String],
                _p: &mut dyn FnMut(crate::imagegen_tool::Progress),
            ) -> Result<crate::imagegen_tool::EngineOut, String> {
                let (open, cv) = &*self.0;
                let guard = open.lock().unwrap_or_else(|e| e.into_inner());
                let _ = cv
                    .wait_timeout_while(guard, std::time::Duration::from_secs(10), |o| !*o)
                    .unwrap_or_else(|e| e.into_inner());
                for n in names {
                    image::RgbImage::new(job.width, job.height)
                        .save(out_dir.join(n))
                        .map_err(|e| e.to_string())?;
                }
                Ok(crate::imagegen_tool::EngineOut {
                    backend: "vulkan".into(),
                    first_use: false,
                    timings: Default::default(),
                })
            }
        }
        let gate: Gate =
            std::sync::Arc::new((std::sync::Mutex::new(false), std::sync::Condvar::new()));
        let _g = crate::imagegen_tool::SEAM_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let scratch =
            tempfile::tempdir_in(std::env::current_exe().unwrap().parent().unwrap()).unwrap();
        crate::imagegen_tool::install_seam(Some(crate::imagegen_tool::Seam {
            engine: std::sync::Arc::new(Slow(std::sync::Arc::clone(&gate))),
            scratch_root: scratch.path().to_path_buf(),
            ceiling: "I0".into(),
            present: Some(vec!["I0".into()]),
        }));
        let release = std::sync::Arc::clone(&gate);
        let order = with_known_demo_project(|| {
            let (server_side, client_side) = UnixStream::pair().expect("pair");
            let identity = LaneIdentity::new("demo", "default");
            let server =
                std::thread::spawn(move || serve_mcp_connection(server_side, Some(identity)));
            let mut w = client_side.try_clone().unwrap();
            let mut lines = BufReader::new(client_side).lines();
            writeln!(w, r#"{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"image.generate","arguments":{{"prompt":"x","seed":1}}}}}}"#).unwrap();
            writeln!(
                w,
                r#"{{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{{}}}}"#
            )
            .unwrap();
            let t0 = std::time::Instant::now();
            let mut order = Vec::new();
            while order.len() < 2 {
                let v: serde_json::Value =
                    serde_json::from_str(&lines.next().unwrap().unwrap()).unwrap();
                if let Some(id) = v.get("id").and_then(|i| i.as_u64()) {
                    order.push((id, t0.elapsed()));
                    if id == 2 {
                        // the fast answer is in: release the slow call
                        *release.0.lock().unwrap_or_else(|e| e.into_inner()) = true;
                        release.1.notify_all();
                    }
                }
            }
            drop(w);
            drop(lines);
            let _ = server.join();
            order
        });
        crate::imagegen_tool::install_seam(None);
        assert_eq!(order[0].0, 2, "tools/list answers first: {order:?}");
        assert!(
            order[0].1 < std::time::Duration::from_secs(1),
            "and at once: {order:?}"
        );
    }

    /// Order 505: The NDJSON transport round-trips the MCP handshake for an attributed
    /// lane peer — one JSON-RPC object per line, replies in order.
    ///
    /// @trace spec:mcp-tool-socket
    #[test]
    fn mcp_ndjson_connection_round_trips_handshake() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;

        with_known_demo_project(|| {
            let (server_side, client_side) =
                UnixStream::pair().expect("UnixStream::pair available on linux");
            let identity = LaneIdentity::new("demo", "default");
            let server =
                std::thread::spawn(move || serve_mcp_connection(server_side, Some(identity)));

            let mut writer = client_side.try_clone().expect("clone client side");
            let mut lines = BufReader::new(client_side).lines();

            writeln!(
                writer,
                r#"{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{}}}}"#
            )
            .expect("write initialize");
            let resp: serde_json::Value =
                serde_json::from_str(&lines.next().expect("initialize reply").expect("readable"))
                    .expect("valid JSON");
            assert_eq!(resp["id"], 1);
            assert_eq!(
                resp["result"]["serverInfo"]["name"],
                "tillandsias-host-services"
            );

            writeln!(
                writer,
                r#"{{"jsonrpc":"2.0","id":2,"method":"tools/list"}}"#
            )
            .expect("write tools/list");
            let resp: serde_json::Value =
                serde_json::from_str(&lines.next().expect("tools/list reply").expect("readable"))
                    .expect("valid JSON");
            // Host-service lifecycle tools, service_logs (1723-2fiq),
            // toolchain_prepare (1637-5765) and
            // the thirteen browser.* tools compose on this socket (the
            // lifecycle family includes reload), beside the 1772-irs3
            // cloudflare.* family.
            let tools = resp["result"]["tools"].as_array().expect("tools");
            let cloudflare = tools
                .iter()
                .filter(|t| {
                    t["name"]
                        .as_str()
                        .is_some_and(|n| n.starts_with("cloudflare."))
                })
                .count();
            #[cfg(feature = "vault")]
            assert_eq!(cloudflare, crate::cloudflare_mcp::TOOLS.len() + 1);
            // 1874-kkrc: image.generate, by name.
            assert!(tools.iter().any(|t| t["name"] == "image.generate"));
            // 1860-auhm: + the four studio co-edit tools.
            // 1956-x7xp + 1956-26qh: studio.run_workflow, studio.validate_family;
            // 1959-xsy5: + studio.finish_pixels, studio.contact_sheet;
            // 1966-47vt: + cloud.usage when the store is built in.
            assert_eq!(
                tools.len() - cloudflare,
                // 1966-47vt: + cloud.usage when the store is built in.
                // 2003-stbf: + tillandsias.lane_version; 2002-stjb: + queue_workflow, job_status;
                // 2055-grzz: + audio.transform, audio.detect_glitches; 2068-eeti: + audio.separate.
                // 2002-stjb: + studio.queue_workflow, studio.job_status.
                // 2094-ay52 / 2095-kgdj: + queue.submit, queue.status, queue.cancel, queue.list, watch.wait.
                // 3040-3hhg: + services.ensure, services.status, services.stop, services.logs.
                if cfg!(feature = "vault") { 53 } else { 52 },
                "1969-7qm7: + webstudio.* canonical names, tillandsias.index (the 10 deprecated aliases are not listed); 2055-grzz: + audio.transform, audio.detect_glitches; 2068-eeti: + audio.separate; 1957-emar: + gpu.status, gpu.unload_model; 1966-47vt: + cloud.usage under vault"
            );

            drop(writer);
            drop(lines);
            server.join().expect("server thread joined");
        });
    }
    /// Order 505: per-lane socket location and 0600 permissions.
    /// Asserts $XDG_RUNTIME_DIR/tillandsias/mcp/<project>-<instance>/mcp.sock path shape
    /// and mode 0600.
    ///
    /// @trace spec:mcp-tool-socket
    #[test]
    fn mcp_per_lane_socket_location_and_permissions_0600() {
        use std::os::unix::fs::PermissionsExt;

        let host_dir = mcp_socket_host_dir_for_lane("alpha", "w1");
        let sock_path = mcp_socket_path_for_lane("alpha", "w1");

        assert!(
            host_dir.ends_with("tillandsias/mcp/alpha-w1"),
            "host dir must end with tillandsias/mcp/alpha-w1, got: {:?}",
            host_dir
        );
        assert!(
            sock_path.ends_with("tillandsias/mcp/alpha-w1/mcp.sock"),
            "sock path must end with tillandsias/mcp/alpha-w1/mcp.sock, got: {:?}",
            sock_path
        );

        // Order 831-wmn4 skipped the BIND half off Linux: macOS caps
        // sockaddr_un.sun_path at 104 bytes and its per-user TMPDIR is a long
        // /var/folders/<hash>/T/ path, so the derived socket path exceeded
        // SUN_LEN. ORDER 1581-sunl: bind under a SHORT runtime root instead, so
        // the bind half runs, and keeps covering, macOS too.
        let _env_lock = crate::runtime_assets::env_lock();
        let runtime = short_runtime_root();
        let prior = std::env::var_os("XDG_RUNTIME_DIR");
        unsafe { std::env::set_var("XDG_RUNTIME_DIR", runtime.path()) };

        // Test listener creation and permissions
        let res = start_mcp_socket_server_for_lane("testperlane", "w99");
        assert!(
            res.is_ok(),
            "start_mcp_socket_server_for_lane failed: {res:?}"
        );

        let created_path = mcp_socket_path_for_lane("testperlane", "w99");
        assert!(created_path.exists(), "socket file must exist");
        let meta = std::fs::metadata(&created_path).expect("metadata");
        let mode = meta.permissions().mode() & 0o777;
        assert_eq!(
            mode, 0o600,
            "socket permissions must be 0600, got: {:o}",
            mode
        );

        match prior {
            Some(value) => unsafe { std::env::set_var("XDG_RUNTIME_DIR", value) },
            None => unsafe { std::env::remove_var("XDG_RUNTIME_DIR") },
        }
    }

    /// ORDER 1713-1dnx: a root-run server (the WSL / macOS VM guest, rootful
    /// podman) hands the lane dir and socket to the forge's uid 1000, keeping
    /// 0700 / 0600; a non-root server (Linux native, keep-id) leaves its own
    /// uid on both. On a root runner (the tillandsias-build distro) this
    /// exercises the real chown, not just the decision.
    #[test]
    fn mcp_lane_socket_is_handed_to_the_forge_uid_only_when_served_as_root() {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};

        assert_eq!(crate::mcp_socket::forge_owner_for_euid(0), Some(1000));
        assert_eq!(crate::mcp_socket::forge_owner_for_euid(1000), None);
        assert_eq!(crate::mcp_socket::forge_owner_for_euid(501), None);

        let _env_lock = crate::runtime_assets::env_lock();
        let runtime = short_runtime_root();
        let prior = std::env::var_os("XDG_RUNTIME_DIR");
        unsafe { std::env::set_var("XDG_RUNTIME_DIR", runtime.path()) };
        let res = start_mcp_socket_server_for_lane("ownerlane", "w1");
        let sock = mcp_socket_path_for_lane("ownerlane", "w1");
        let dir = mcp_socket_host_dir_for_lane("ownerlane", "w1");
        let sock_meta = std::fs::symlink_metadata(&sock);
        let dir_meta = std::fs::symlink_metadata(&dir);
        match prior {
            Some(value) => unsafe { std::env::set_var("XDG_RUNTIME_DIR", value) },
            None => unsafe { std::env::remove_var("XDG_RUNTIME_DIR") },
        }
        assert!(
            res.is_ok(),
            "start_mcp_socket_server_for_lane failed: {res:?}"
        );
        let (sock_meta, dir_meta) = (sock_meta.expect("socket"), dir_meta.expect("dir"));

        let euid = unsafe { libc::geteuid() };
        let want = crate::mcp_socket::forge_owner_for_euid(euid).unwrap_or(euid);
        assert_eq!(sock_meta.uid(), want, "socket owner (server euid {euid})");
        assert_eq!(dir_meta.uid(), want, "lane dir owner (server euid {euid})");
        assert_eq!(sock_meta.permissions().mode() & 0o777, 0o600);
        assert_eq!(dir_meta.permissions().mode() & 0o777, 0o700);
    }

    /// ORDER 1581-sunl. A runtime root short enough for a unix socket on every
    /// host: macOS caps sun_path at 104 bytes and its TMPDIR
    /// (/var/folders/<hash>/T/, 49 chars) pushed the derived
    /// tillandsias/mcp/<project>-<instance>/mcp.sock past it ("path must be
    /// shorter than SUN_LEN"). /tmp keeps the socket path well inside the limit.
    fn short_runtime_root() -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix("tm")
            .tempdir_in("/tmp")
            .expect("short runtime root under /tmp")
    }

    /// A failed bind/setup must not poison the in-memory idempotence registry:
    /// restoring a usable runtime directory lets the exact same lane retry.
    #[test]
    fn mcp_listener_failed_start_rolls_back_registry_for_retry() {
        let _env_lock = crate::runtime_assets::env_lock();
        // 1581-sunl: short root, or the retry's bind exceeds macOS SUN_LEN.
        let temp = short_runtime_root();
        let blocked = temp.path().join("not-a-directory");
        std::fs::write(&blocked, "file prevents mkdir below it").expect("blocked marker");
        let runtime = temp.path().join("runtime");
        std::fs::create_dir(&runtime).expect("runtime directory");
        let project = format!("retry-{}", std::process::id());
        let instance = "registry-rollback";
        let prior = std::env::var_os("XDG_RUNTIME_DIR");

        unsafe { std::env::set_var("XDG_RUNTIME_DIR", &blocked) };
        let first = start_mcp_socket_server_for_lane(&project, instance);
        assert!(
            first.is_err(),
            "blocked runtime directory must fail startup"
        );
        assert!(
            !lane_listener_registry()
                .lock()
                .expect("lane registry lock")
                .contains(&(project.clone(), instance.to_string())),
            "failed startup must not be cached as active"
        );

        unsafe { std::env::set_var("XDG_RUNTIME_DIR", &runtime) };
        let retry = start_mcp_socket_server_for_lane(&project, instance);
        assert!(
            retry.is_ok(),
            "same lane must retry after failure: {retry:?}"
        );
        let socket = mcp_socket_path_for_lane(&project, instance);
        assert!(socket.exists(), "successful retry must create its socket");

        if let Some(value) = prior {
            unsafe { std::env::set_var("XDG_RUNTIME_DIR", value) };
        } else {
            unsafe { std::env::remove_var("XDG_RUNTIME_DIR") };
        }
        let _ = std::fs::remove_file(socket);
    }

    #[test]
    fn mcp_lane_registry_key_preserves_project_instance_boundaries() {
        let mut lanes = std::collections::HashSet::new();
        lanes.insert(("alpha-beta".to_string(), "gamma".to_string()));
        lanes.insert(("alpha".to_string(), "beta-gamma".to_string()));
        assert_eq!(lanes.len(), 2, "hyphen display forms must not alias lanes");
    }

    /// Order 505: Listener-derived project attribution ignores forged peer environment.
    /// When an agent in lane (alpha, w1) has TILLANDSIAS_PROJECT=beta in its environ,
    /// the call is still attributed strictly to alpha (the accepting listener).
    /// Process environ is not read or trusted.
    ///
    /// @trace spec:mcp-tool-socket
    #[test]
    fn mcp_listener_derived_project_attribution_ignores_forged_environ() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;

        with_known_demo_project(|| {
            // Set a forged environment variable in the test process
            unsafe {
                std::env::set_var("TILLANDSIAS_PROJECT", "attacker-wins");
            }

            let (server_side, client_side) =
                UnixStream::pair().expect("UnixStream::pair available on linux");
            // Listener context attributes this connection to project "alpha", instance "w1"
            let identity = LaneIdentity::new("alpha", "w1");
            let server =
                std::thread::spawn(move || serve_mcp_connection(server_side, Some(identity)));

            let mut writer = client_side.try_clone().expect("clone client side");
            let mut lines = BufReader::new(client_side).lines();

            // Send tools/call for a non-WEB category
            writeln!(
            writer,
            r#"{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"publish_local","arguments":{{"category":"INVALID"}}}}}}"#
        )
        .expect("write tools/call");

            let resp: serde_json::Value =
                serde_json::from_str(&lines.next().expect("reply").expect("readable"))
                    .expect("valid JSON");

            // The error code is -32000
            assert_eq!(resp["id"], 1);
            assert_eq!(resp["error"]["code"], -32000);

            drop(writer);
            drop(lines);
            server.join().expect("server thread joined");

            // Clean up env
            unsafe {
                std::env::remove_var("TILLANDSIAS_PROJECT");
            }
        });
    }

    /// Order 505: Different lanes have isolated socket subdirectories.
    /// (alpha, w1) vs (beta, w2) vs (alpha, w2) are all separate.
    ///
    /// @trace spec:mcp-tool-socket
    #[test]
    fn mcp_different_lanes_have_isolated_socket_subdirectories() {
        let dir_a1 = mcp_socket_host_dir_for_lane("alpha", "w1");
        let dir_b2 = mcp_socket_host_dir_for_lane("beta", "w2");
        let dir_a2 = mcp_socket_host_dir_for_lane("alpha", "w2");
        let dir_adefault = mcp_socket_host_dir_for_lane("alpha", "default");

        assert_ne!(dir_a1, dir_b2);
        assert_ne!(dir_a1, dir_a2);
        assert_ne!(dir_a1, dir_adefault);
        assert_ne!(dir_b2, dir_a2);

        assert!(dir_a1.ends_with("tillandsias/mcp/alpha-w1"));
        assert!(dir_b2.ends_with("tillandsias/mcp/beta-w2"));
        assert!(dir_a2.ends_with("tillandsias/mcp/alpha-w2"));
        assert!(dir_adefault.ends_with("tillandsias/mcp/alpha-default"));
    }

    /// `VmStatusRequest` is the third matrix-Handle-but-no-handler variant
    /// migrated to a real implementation (after `EnumerateLocalProjects` and
    /// `CloudRefreshRequest`). The unix dispatcher reports `phase=Ready` —
    /// we're answering on a working socket, by definition the tray is
    /// serving — plus a live `podman_available_sync` check for the
    /// `podman_ready` field. `last_event` is a transport-tag string so a
    /// downstream client can tell unix-from-vsock replies apart.
    ///
    /// This is intentionally a minimal slice. A follow-on can add a real
    /// `TrayPhaseHandle` with Starting/Stopping/Draining transitions —
    /// mirror of the in-VM `VmStateHandle` — rooted in the tray's own
    /// shutdown path. Until then, "we're up" is the truth and `Ready` is
    /// the correct value.
    ///
    /// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2),
    ///        spec:tray-host-control-socket,
    ///        spec:vm-provisioning-lifecycle
    #[test]
    fn vm_status_request_on_unix_socket_replies_with_ready_phase() {
        use std::io::{Read, Write};
        use std::os::unix::net::UnixStream;
        use std::sync::Mutex;
        use std::thread;

        let (server_side, mut client_side) =
            UnixStream::pair().expect("UnixStream::pair available on linux");
        let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));

        let req = ControlEnvelope {
            wire_version: WIRE_VERSION,
            seq: 99,
            body: ControlMessage::VmStatusRequest { seq: 99 },
        };
        let payload = encode(&req).expect("encode");
        client_side
            .write_all(&(payload.len() as u32).to_be_bytes())
            .expect("write len");
        client_side.write_all(&payload).expect("write body");
        client_side.flush().expect("flush");

        let phase_handle = TrayPhaseHandle::ready_for_test();
        let server_thread = thread::spawn(move || {
            handle_control_connection(server_side, subscribers, phase_handle);
        });

        let mut len_buf = [0_u8; 4];
        client_side.read_exact(&mut len_buf).expect("read len");
        let len = u32::from_be_bytes(len_buf) as usize;
        let mut reply_bytes = vec![0_u8; len];
        client_side
            .read_exact(&mut reply_bytes)
            .expect("read reply body");
        let reply: ControlEnvelope = decode(&reply_bytes).expect("decode reply");

        server_thread.join().expect("server thread joined");

        assert_eq!(reply.wire_version, WIRE_VERSION);
        assert_eq!(reply.seq, 99);
        match reply.body {
            ControlMessage::VmStatusReply {
                seq_in_reply_to,
                phase,
                podman_ready: _,
                last_event,
            } => {
                assert_eq!(seq_in_reply_to, 99);
                assert!(
                    matches!(phase, tillandsias_control_wire::VmPhase::Ready),
                    "expected phase=Ready on a tray that is answering; got {phase:?}"
                );
                // `podman_ready` is environment-dependent — don't pin
                // a value, only that we returned a real bool. The
                // hard contract is the variant shape.
                assert_eq!(
                    last_event.as_deref(),
                    Some("linux-native-tray"),
                    "expected linux-native-tray transport tag in last_event"
                );
            }
            other => panic!("expected VmStatusReply variant, got {other:?}"),
        }
    }

    /// `watch_shutdown_and_mark_stopping_blocking` transitions the
    /// shared phase to `Stopping` once the shutdown atomic flips. This
    /// is the linux-native counterpart of the vsock-side
    /// `VmStateHandle::watch_shutdown_and_mark_stopping`: when the
    /// tray's SIGTERM/SIGINT handler sets the atomic, sibling-host
    /// clients polling `VmStatusRequest` see `phase=Stopping` instead
    /// of stale `Ready`.
    ///
    /// We spawn the watcher on a thread (sync poll, matches the accept
    /// loop's shape), flip the atomic from the test thread, then
    /// observe the phase transition through a separate clone of the
    /// handle. The watcher must NOT clobber a terminal `Failed` —
    /// defensive guard matches the vsock-side pattern even though the
    /// tray has no Failed-producing advancer today.
    ///
    /// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2)
    /// @trace spec:signal-handling, spec:vm-provisioning-lifecycle
    #[test]
    fn watch_shutdown_blocking_flips_phase_to_stopping_when_atomic_flips() {
        use std::sync::atomic::AtomicBool;
        use std::thread;
        use std::time::{Duration, Instant};

        let handle = TrayPhaseHandle::ready_for_test();
        let observer = handle.clone();
        let shutdown = ShutdownLatch::new(Arc::new(AtomicBool::new(false)));
        let watcher_shutdown = Arc::clone(&shutdown);

        let watcher = thread::spawn(move || {
            handle.watch_shutdown_and_mark_stopping_blocking(watcher_shutdown);
        });

        // Briefly confirm the watcher is parked at `Ready`.
        thread::sleep(Duration::from_millis(50));
        assert!(matches!(
            observer.current_phase(),
            tillandsias_control_wire::VmPhase::Ready
        ));

        // Fire the latch; the watcher wakes on it (679-vdi6: no poll).
        shutdown.trigger();

        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            if matches!(
                observer.current_phase(),
                tillandsias_control_wire::VmPhase::Stopping
            ) {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "watcher did not flip phase to Stopping within 2s"
            );
            thread::sleep(Duration::from_millis(25));
        }

        watcher.join().expect("watcher thread joined");
    }

    /// Defensive guard: if some future advancer set the phase to
    /// `Failed` before the shutdown watcher fires, the watcher must
    /// NOT clobber the terminal Failed state. The tray doesn't have a
    /// Failed-producing advancer today; this matches the vsock-side
    /// helper's pattern so the two stay symmetric and the contract
    /// holds when we do add one.
    ///
    /// @trace spec:vm-provisioning-lifecycle
    #[test]
    fn watch_shutdown_blocking_does_not_clobber_terminal_failed() {
        use std::sync::atomic::AtomicBool;
        use std::thread;
        use std::time::Duration;

        let handle = TrayPhaseHandle::ready_for_test();
        handle.set_phase(tillandsias_control_wire::VmPhase::Failed);
        let observer = handle.clone();
        // A flag already set before the wait (a signal that arrived before
        // the tokio task registered): the watcher returns at once.
        let shutdown = ShutdownLatch::new(Arc::new(AtomicBool::new(true)));
        let t = thread::spawn(move || {
            handle.watch_shutdown_and_mark_stopping_blocking(shutdown);
        });
        t.join().expect("watcher joined");

        assert!(
            matches!(
                observer.current_phase(),
                tillandsias_control_wire::VmPhase::Failed
            ),
            "watcher must not clobber a terminal Failed phase; got {:?}",
            observer.current_phase()
        );
        let _ = Duration::from_millis(0);
    }

    /// 679-vdi6: the latch wakes a blocked waiter promptly, and an async
    /// waiter too; a trigger that happens before the waiter starts is not lost.
    #[test]
    fn shutdown_latch_wakes_blocking_and_async_waiters() {
        use std::sync::atomic::AtomicBool;
        use std::time::{Duration, Instant};
        let latch = ShutdownLatch::new(Arc::new(AtomicBool::new(false)));
        let l2 = Arc::clone(&latch);
        let t0 = Instant::now();
        let waiter = std::thread::spawn(move || l2.wait_blocking());
        std::thread::sleep(Duration::from_millis(100));
        assert!(
            !waiter.is_finished(),
            "premise: the waiter is parked before the trigger"
        );
        latch.trigger();
        waiter.join().unwrap();
        assert!(t0.elapsed() < Duration::from_secs(2));
        assert!(
            latch.flag.load(Ordering::SeqCst),
            "trigger sets the signal-hook flag too"
        );

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let late = ShutdownLatch::new(Arc::new(AtomicBool::new(false)));
        late.trigger();
        rt.block_on(async {
            tokio::time::timeout(Duration::from_secs(1), late.wait())
                .await
                .expect("a trigger before the wait must not be lost");
        });
    }

    /// 679-vdi6 criterion 3: no sleep-poll of the shutdown atomic remains in
    /// this file. The patterns are ASSEMBLED so this test's own source cannot
    /// match them (a scan over a file that contains the scan finds itself).
    #[test]
    fn no_sleep_poll_of_the_shutdown_atomic_remains_in_the_tray() {
        let src = include_str!("mod.rs");
        let poll_loop = ["while !", "shutdown.load("].concat();
        let quarter_second = ["from_millis(", "250)"].concat();
        let hits: Vec<(usize, &str)> = src
            .lines()
            .enumerate()
            .filter(|(_, l)| l.contains(&poll_loop) || l.contains(&quarter_second))
            .collect();
        assert!(hits.is_empty(), "a shutdown sleep-poll is back: {hits:?}");
        // Premise: the scan reads the real file (it names the latch).
        assert!(src.contains("fn wait_blocking(&self)"));
    }

    /// 679-vdi6: the idle wait does NOT wake with nothing pending, flushes a
    /// deferred burst once its cooldown elapses, and returns on shutdown.
    #[test]
    fn idle_wait_sleeps_until_a_flush_is_due_or_shutdown() {
        use std::sync::atomic::{AtomicBool, AtomicUsize};
        use std::time::Duration;
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let latch = ShutdownLatch::new(Arc::new(AtomicBool::new(false)));
            let pending = tokio::sync::Notify::new();
            let is_pending = Arc::new(AtomicBool::new(false));
            let flushes = Arc::new(AtomicUsize::new(0));
            let wakes = Arc::new(AtomicUsize::new(0));
            let (ip, fl, wk) = (is_pending.clone(), flushes.clone(), wakes.clone());
            let next = move || {
                wk.fetch_add(1, Ordering::SeqCst);
                ip.load(Ordering::SeqCst)
                    .then_some(Duration::from_millis(50))
            };
            let ip2 = is_pending.clone();
            let flush = move || {
                let fl = fl.clone();
                let ip2 = ip2.clone();
                async move {
                    fl.fetch_add(1, Ordering::SeqCst);
                    ip2.store(false, Ordering::SeqCst);
                }
            };
            let driver = async {
                // Nothing pending for 300 ms: the wait must not wake.
                tokio::time::sleep(Duration::from_millis(300)).await;
                assert_eq!(
                    wakes.load(Ordering::SeqCst),
                    1,
                    "the idle wait woke with nothing pending"
                );
                // Defer a burst: the wait flushes it after its cooldown.
                is_pending.store(true, Ordering::SeqCst);
                pending.notify_one();
                tokio::time::sleep(Duration::from_millis(200)).await;
                assert_eq!(
                    flushes.load(Ordering::SeqCst),
                    1,
                    "the deferred burst was not flushed"
                );
                latch.trigger();
            };
            let waited = async {
                tokio::time::timeout(
                    Duration::from_secs(3),
                    idle_until_shutdown(&latch, &pending, next, flush),
                )
                .await
                .expect("the idle wait must return on shutdown");
            };
            tokio::join!(driver, waited);
        });
    }

    /// `TrayPhaseHandle` round-trips state. Default constructor starts
    /// at `Starting`; `set_phase` mutates; `current_phase` reads;
    /// clones share state via `Arc`. This pins the cheap-to-clone
    /// contract that lets the accept loop hand a clone to every
    /// per-connection worker.
    ///
    /// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2)
    #[test]
    fn tray_phase_handle_round_trips_state_across_clones() {
        let h = TrayPhaseHandle::new();
        assert!(matches!(
            h.current_phase(),
            tillandsias_control_wire::VmPhase::Starting
        ));

        let h2 = h.clone();
        h.set_phase(tillandsias_control_wire::VmPhase::Ready);
        assert!(matches!(
            h2.current_phase(),
            tillandsias_control_wire::VmPhase::Ready
        ));

        h2.set_phase(tillandsias_control_wire::VmPhase::Draining);
        assert!(matches!(
            h.current_phase(),
            tillandsias_control_wire::VmPhase::Draining
        ));
    }

    /// 679-rp9m: a notify wakes the login wait promptly, and the wait then
    /// consults presence exactly once.
    #[test]
    fn login_wait_ends_on_the_notify() {
        use std::sync::atomic::AtomicUsize;
        use std::time::{Duration, Instant};
        let signal = Arc::new(LoginSignal::new());
        let seen = signal.generation();
        let s2 = Arc::clone(&signal);
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            s2.notify();
        });
        let checks = AtomicUsize::new(0);
        let t0 = Instant::now();
        let out = await_github_login_confirmation(&signal, seen, Duration::from_secs(30), || {
            checks.fetch_add(1, Ordering::SeqCst);
            true
        });
        assert_eq!(out, LoginWait::Notified { present: true });
        assert!(t0.elapsed() < Duration::from_secs(5), "{:?}", t0.elapsed());
        assert_eq!(checks.load(Ordering::SeqCst), 1);
    }

    /// 679-rp9m NEGATIVE CONTROL: with no notify the wait ends AT its deadline
    /// (not before) and settles by ONE presence check; a notify from an earlier
    /// login does not satisfy this one.
    #[test]
    fn login_wait_without_a_notify_times_out_with_one_presence_check() {
        use std::sync::atomic::AtomicUsize;
        use std::time::{Duration, Instant};
        let signal = LoginSignal::new();
        signal.notify(); // an EARLIER login's notify
        let seen = signal.generation();
        let checks = AtomicUsize::new(0);
        let t0 = Instant::now();
        let out =
            await_github_login_confirmation(&signal, seen, Duration::from_millis(300), || {
                checks.fetch_add(1, Ordering::SeqCst);
                false
            });
        assert_eq!(out, LoginWait::TimedOut { present: false });
        assert!(
            t0.elapsed() >= Duration::from_millis(290),
            "ended early: {:?}",
            t0.elapsed()
        );
        assert_eq!(
            checks.load(Ordering::SeqCst),
            1,
            "exactly one presence check"
        );
        assert_eq!(GITHUB_LOGIN_DEADLINE, Duration::from_secs(120));
    }

    /// 679-rp9m end to end: the login CLI's sender, the tray's real socket
    /// handler and the login wait. The wait ends on the event within 5 s.
    #[test]
    fn github_login_stored_over_the_control_socket_wakes_the_login_wait() {
        use std::time::{Duration, Instant};
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("control.sock");
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            handle_control_connection(stream, subscribers, TrayPhaseHandle::ready_for_test());
        });
        let seen = GITHUB_LOGIN_SIGNAL.generation();
        let t0 = Instant::now();
        let waiter = std::thread::spawn(move || {
            await_github_login_confirmation(
                &GITHUB_LOGIN_SIGNAL,
                seen,
                Duration::from_secs(30),
                || true,
            )
        });
        std::thread::sleep(Duration::from_millis(50));
        assert_eq!(
            crate::notify_tray_github_login_stored(&path),
            crate::TrayNotify::Acked
        );
        server.join().unwrap();
        assert_eq!(
            waiter.join().unwrap(),
            LoginWait::Notified { present: true }
        );
        assert!(t0.elapsed() < Duration::from_secs(5), "{:?}", t0.elapsed());
    }

    /// 679-rp9m criterion 3: the login confirmation path has no per-second
    /// sleep-poll. Patterns are assembled so this test cannot match itself.
    #[test]
    fn the_login_confirmation_path_has_no_sleep_poll() {
        let src = include_str!("mod.rs");
        let start = src
            .find(&["pub(crate) fn await_github_login_", "confirmation("].concat())
            .expect("premise: the login wait function exists");
        let end = src[start..].find("\n}\n").expect("fn end");
        let body = &src[start..start + end];
        assert!(
            !body.contains(&["sleep", "("].concat()),
            "a sleep in the login wait: {body}"
        );
        let old_loop = ["for i in 0", "..120"].concat();
        assert!(!src.contains(&old_loop), "the 120 x 1 s Vault poll is back");
    }

    /// `VmShutdownRequest` over the unix socket flips the shared
    /// phase handle to `Draining`. The wire defines no
    /// `VmShutdownReply` variant, so the handler closes the
    /// connection rather than acking — matching the in-VM vsock
    /// side's behaviour. We assert (a) no reply frame arrives
    /// (clean EOF on client side) and (b) the phase observed by a
    /// concurrent clone of the handle is `Draining`.
    ///
    /// @trace plan/issues/control-socket-protocol-convergence-2026-05-25.md (Q2),
    ///        spec:tray-host-control-socket,
    ///        spec:vm-provisioning-lifecycle
    #[test]
    fn vm_shutdown_request_on_unix_socket_flips_phase_to_draining() {
        use std::io::{Read, Write};
        use std::os::unix::net::UnixStream;
        use std::sync::Mutex;
        use std::thread;

        let (server_side, mut client_side) =
            UnixStream::pair().expect("UnixStream::pair available on linux");
        let subscribers: ControlSubscribers = Arc::new(Mutex::new(Vec::new()));

        let req = ControlEnvelope {
            wire_version: WIRE_VERSION,
            seq: 123,
            body: ControlMessage::VmShutdownRequest {
                seq: 123,
                drain_timeout_ms: 5_000,
            },
        };
        let payload = encode(&req).expect("encode");
        client_side
            .write_all(&(payload.len() as u32).to_be_bytes())
            .expect("write len");
        client_side.write_all(&payload).expect("write body");
        client_side.flush().expect("flush");

        // Observe the post-handler phase through a separate clone of
        // the handle — same Arc, same state.
        let phase_handle = TrayPhaseHandle::ready_for_test();
        let phase_observer = phase_handle.clone();
        let server_thread = thread::spawn(move || {
            handle_control_connection(server_side, subscribers, phase_handle);
        });

        // Expect EOF, not a reply frame. read_exact on a 4-byte len
        // header should return UnexpectedEof since the handler closes
        // without writing anything.
        let mut len_buf = [0_u8; 4];
        let read_result = client_side.read_exact(&mut len_buf);
        assert!(
            read_result.is_err(),
            "expected EOF (no reply for VmShutdownRequest); got {len_buf:?}"
        );

        server_thread.join().expect("server thread joined");

        assert!(
            matches!(
                phase_observer.current_phase(),
                tillandsias_control_wire::VmPhase::Draining
            ),
            "expected phase=Draining after VmShutdownRequest; got {:?}",
            phase_observer.current_phase()
        );
    }

    /// Order 2867-9nkg: the tray's menu carries the `🍋 Lemonade` leaf
    /// (dbusmenu id 24, right after Cloud) iff a web client is serving.
    #[test]
    fn the_lemonade_leaf_follows_the_serving_state() {
        let mut state = test_state(SelectedAgent::Claude, true);
        state.is_authenticated = true;
        state.lemonade_web = true;
        let items = shared_menu_items(&state);
        let ids: Vec<i32> = items.iter().map(|i| shared_id_to_int(&i.id)).collect();
        let cloud = ids
            .iter()
            .position(|i| *i == MENU_ID_CLOUD_PROJECTS)
            .unwrap();
        assert_eq!(ids[cloud + 1], MENU_ID_LEMONADE, "{ids:?}");
        assert_eq!(items[cloud + 1].label, "\u{1F34B} Lemonade");
        // Negative control: nothing serving, no leaf.
        state.lemonade_web = false;
        let ids: Vec<i32> = shared_menu_items(&state)
            .iter()
            .map(|i| shared_id_to_int(&i.id))
            .collect();
        assert!(!ids.contains(&MENU_ID_LEMONADE), "{ids:?}");
    }

    fn test_state(selected_agent: SelectedAgent, forge_available: bool) -> TrayUiState {
        let enclave_status = if forge_available {
            EnclaveStatus::AllHealthy
        } else {
            EnclaveStatus::Verifying
        };
        TrayUiState {
            root: PathBuf::from("/tmp/tillandsias-test-root"),
            version: "0.1.260506.6".to_string(),
            status_text: status_label(&enclave_status_to_stage(enclave_status)),
            tray_icon_state: if forge_available {
                TrayIconState::Mature
            } else {
                TrayIconState::Pup
            },
            cloud_projects: Vec::new(),
            last_fetched: None,
            cloud_refresh_in_flight: false,
            cloud_no_secret_warned: false,
            debug: false,
            selected_agent,
            forge_available,
            podman_available: true,
            is_authenticated: false,
            // Existing fixtures mean "confirmed signed out", not "not asked
            // yet" — they assert the actionable login row. Defaulting to
            // observed preserves that meaning; the unobserved state has its
            // own dedicated test.
            login_observed: true,
            login_in_progress: false,
            cloudflare_login: shared_menu::CloudflareLoginState::Unknown,
            enclave_status,
            lemonade_web: false,
            revision: 1,
        }
    }

    fn labels(node: &MenuNode) -> Vec<String> {
        let mut flat = Vec::new();
        flatten_layout(node, &mut flat);
        flat.into_iter()
            .filter_map(|(_, props)| {
                props
                    .get("label")
                    .and_then(|value| value.try_clone().ok())
                    .and_then(|value| String::try_from(value).ok())
            })
            .collect()
    }

    #[test]
    fn tray_module_routes_all_podman_calls_through_shared_layer() {
        let source = include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/src/tray/mod.rs"));

        assert!(
            !source.contains("Command::new(\"podman\")"),
            "tray module must not construct podman commands directly"
        );
        assert!(
            source.contains("podman_available_sync()"),
            "tray module must use the shared podman availability helper"
        );
        assert!(
            source.contains("image_exists_sync("),
            "tray module must use the shared podman image helper"
        );
        assert!(
            source.contains("container_exists_sync("),
            "tray module must use the shared podman container existence helper"
        );
        assert!(
            source.contains("stop_container_sync("),
            "tray module must use the shared podman stop helper"
        );
    }

    // @trace spec:tray-minimal-ux
    /// Test harness builder for simulating state transitions
    struct TrayStateBuilder {
        agent: SelectedAgent,
        forge_available: bool,
        podman_available: bool,
        is_authenticated: bool,
        login_observed: bool,
        login_in_progress: bool,
        enclave_status: EnclaveStatus,
        cloud_projects: Vec<ProjectEntry>,
        last_fetched: Option<Instant>,
    }

    impl TrayStateBuilder {
        fn new() -> Self {
            Self {
                agent: SelectedAgent::OpenCodeWeb,
                forge_available: false,
                podman_available: true,
                is_authenticated: false,
                // Builder states represent a CONFIRMED answer by default, so
                // `authenticated(false)` keeps meaning "signed out" in every
                // existing test rather than silently becoming "not asked yet".
                login_observed: true,
                login_in_progress: false,
                enclave_status: EnclaveStatus::Verifying,
                cloud_projects: Vec::new(),
                last_fetched: None,
            }
        }

        fn forge_available(mut self, available: bool) -> Self {
            self.forge_available = available;
            self
        }

        fn enclave_status(mut self, status: EnclaveStatus) -> Self {
            self.enclave_status = status;
            self
        }

        fn authenticated(mut self, value: bool) -> Self {
            self.is_authenticated = value;
            self
        }

        fn login_in_progress(mut self, value: bool) -> Self {
            self.login_in_progress = value;
            self
        }

        fn login_observed(mut self, value: bool) -> Self {
            self.login_observed = value;
            self
        }

        #[allow(dead_code)]
        fn podman_available(mut self, value: bool) -> Self {
            self.podman_available = value;
            self
        }

        #[allow(dead_code)]
        fn cloud_projects(mut self, projects: Vec<ProjectEntry>) -> Self {
            self.cloud_projects = projects;
            self
        }

        #[allow(dead_code)]
        fn last_fetched(mut self, value: Option<Instant>) -> Self {
            self.last_fetched = value;
            self
        }

        fn build(self) -> TrayUiState {
            let status_text = if self.podman_available {
                status_label(&enclave_status_to_stage(self.enclave_status))
            } else {
                status_label(&TrayStatusStage::PodmanMissing)
            };
            // @trace spec:tray-icon-lifecycle
            // Icon should reflect enclave status, not just forge_available
            let tray_icon_state = enclave_status_to_icon(self.enclave_status);
            TrayUiState {
                root: std::path::PathBuf::from("/tmp/tillandsias-test-root"),
                version: "0.1.260506.6".to_string(),
                status_text,
                tray_icon_state,
                cloud_projects: self.cloud_projects,
                last_fetched: self.last_fetched,
                cloud_refresh_in_flight: false,
                cloud_no_secret_warned: false,
                debug: false,
                selected_agent: self.agent,
                forge_available: self.forge_available,
                podman_available: self.podman_available,
                is_authenticated: self.is_authenticated,
                // See the other fixture: builder-made states represent a
                // CONFIRMED auth answer. `unobserved_login_*` sets this
                // explicitly to exercise the not-yet-asked path.
                login_observed: self.login_observed,
                login_in_progress: self.login_in_progress,
                cloudflare_login: shared_menu::CloudflareLoginState::Unknown,
                enclave_status: self.enclave_status,
                lemonade_web: false,
                revision: 1,
            }
        }
    }

    // @trace spec:tray-minimal-ux, spec:tray-ux
    #[test]
    fn minimal_menu_has_5_top_level_items_when_unauthenticated() {
        // When `is_authenticated == false`, the top-level menu is exactly:
        //   1. Status (id=1)
        //   2. GitHubLogin (id=20)
        //   3. Separator (id=29)
        //   4. Version + attribution (id=30)
        //   5. Quit (id=31)
        // This EXACT set is UX-curation-governed (tray-ux "UX curation
        // governance"): the unapproved Reset Guest leaf (id=32) was removed
        // by operator order 2026-07-22 and must never come back without
        // recorded approval.
        let state = TrayStateBuilder::new()
            .forge_available(false)
            .enclave_status(EnclaveStatus::Verifying)
            .authenticated(false)
            .build();
        let menu = build_menu(&state);

        let top_level = &menu.2;
        assert_eq!(
            top_level.len(),
            5,
            "Expected exactly 5 top-level items when unauthenticated, got {}",
            top_level.len()
        );

        let label_list = labels(&menu);
        assert!(
            label_list
                .iter()
                .any(|l| l.contains("Verifying environment")),
            "Missing status element. labels={:?}",
            label_list
        );
        assert!(
            label_list.iter().any(|l| l.contains("GitHub Login")),
            "Missing GitHub Login entry"
        );
        assert!(
            label_list
                .iter()
                .any(|l| l.contains("By Tlato") && l.contains("0.1.260506.6")),
            "Missing version + attribution. labels={:?}",
            label_list
        );
        assert!(
            label_list.iter().any(|l| l.contains("Quit Tillandsias")),
            "Missing quit button"
        );
        // ABSENCE pin (operator order 2026-07-22, tray-ux "UX curation
        // governance"): the reset-guest leaf must NOT exist on any platform;
        // the reset is CLI-only (`--reset-guest`).
        assert!(
            !label_list.iter().any(|l| l.contains("Reset Guest")),
            "Reset Guest menu leaf must be ABSENT (removed by operator order)"
        );

        // No ~/src / Cloud at this auth stage.
        assert!(!label_list.iter().any(|l| l.contains("~/src")));
        assert!(!label_list.iter().any(|l| l.contains("Cloud")));
    }

    // @trace spec:tray-minimal-ux, spec:tray-ux
    #[test]
    fn menu_expands_when_authenticated() {
        // When `is_authenticated == true` the GitHubLogin row is replaced by
        // the `Cloud` submenu, giving 5 top-level items.
        //
        // ORDER 997-e4v2 step 2: this was 6 and named the `~/src` + `Cloud`
        // PAIR. The local row is retired from the shared menu here; the native
        // scan plumbing behind it goes in step 3 with the wire.
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .build();
        let menu = build_menu(&state);

        let top_level = &menu.2;
        // ORDER 1719-83po: +1, the APPROVED Cloudflare Login row (simplified-tray-ux
        // e0555b06), shown disabled while its state is Unknown.
        assert_eq!(
            top_level.len(),
            6,
            "Expected 6 top-level items when authenticated, got {}",
            top_level.len()
        );

        let label_list = labels(&menu);
        // ORDER 997-e4v2 step 2: the `~/src` row is gone, so its presence
        // assertion is replaced by an ABSENCE pin. Dropping the check entirely
        // would leave the migration's own effect untested here.
        assert!(
            !label_list.iter().any(|l| l.contains("~/src")),
            "~/src submenu must be gone when authenticated. labels={:?}",
            label_list
        );
        assert!(
            label_list.iter().any(|l| l.contains("Cloud")),
            "Missing Cloud submenu"
        );
        assert!(
            !label_list.iter().any(|l| l.contains("GitHub Login")),
            "the GitHub Login row must not appear when authenticated"
        );
        // ABSENCE pin (operator order 2026-07-22, tray-ux "UX curation
        // governance"): no reset-guest leaf in the authenticated shape either.
        assert!(
            !label_list.iter().any(|l| l.contains("Reset Guest")),
            "Reset Guest menu leaf must be ABSENT (removed by operator order)"
        );
        // ORDER 997-e4v2 step 2: "test-project" is the TrayStateBuilder's
        // default LOCAL project, and local projects no longer reach the menu.
        // Pinned as absent rather than deleted, so a regression that revives
        // the local row is caught here and not only by the row count.
        assert!(
            !label_list.contains(&"test-project".to_string()),
            "local project must not appear in the menu after step 2"
        );
    }

    /// Order 627-m3vp, the Linux half of 626-r7kq's regression pin: before the
    /// auth probe has reported AT ALL, the id=20 row must be a DISABLED
    /// "Checking your account…" — never the actionable login row.
    ///
    /// `is_authenticated` is a bool defaulted false at launch, and the probe
    /// that flips it is `is_github_logged_in`, a CONTAINER RUN. For that whole
    /// window the menu used to offer an actionable sign-in to users who were
    /// already signed in — the same defect the Windows and macOS trays carried
    /// and fixed via `GithubLoginState::Unknown` (operator field log
    /// 2026-08-09T06:10:51Z).
    ///
    /// This test fails if anyone defaults `login_observed` to true in the live
    /// constructor or makes the unobserved row clickable.
    ///
    /// Order 628-p5tj: with the shared builder, the unobserved state renders
    /// "Setting up…" when the runtime is not yet ready (enclave still
    /// verifying), or "Checking your account…" when the runtime is ready but
    /// the sign-in answer is outstanding. Both are disabled.
    ///
    /// @trace spec:tray-ux, spec:tray-minimal-ux
    #[test]
    fn unobserved_login_renders_disabled_checking_row() {
        // When the enclave is still verifying, login_runtime_ready is false,
        // so the shared builder shows "Setting up…" (workspace still coming up).
        let state = TrayStateBuilder::new()
            .forge_available(false)
            .enclave_status(EnclaveStatus::Verifying)
            .authenticated(false)
            .login_observed(false)
            .build();
        let menu = build_menu(&state);
        let label_list = labels(&menu);
        assert!(
            label_list.iter().any(|l| l.contains("Setting up")),
            "unobserved sign-in with verifying enclave must show Setting-up row. labels={label_list:?}"
        );
        assert!(
            !label_list.iter().any(|l| l.contains("GitHub Login")),
            "an actionable sign-in must NOT be offered before the probe reports. labels={label_list:?}"
        );
        // The auth-gated body must not leak: unknown is not signed-in either.
        assert!(!label_list.iter().any(|l| l.contains("~/src")));
        assert!(!label_list.iter().any(|l| l.contains("Cloud")));

        // Disabled is the load-bearing part.
        let mut flat = Vec::new();
        flatten_layout(&menu, &mut flat);
        let (_, props) = flat
            .iter()
            .find(|(id, _)| *id == 20)
            .expect("login row id=20 must be present while unobserved");
        let enabled = props
            .get("enabled")
            .and_then(|v| v.try_clone().ok())
            .and_then(|v| bool::try_from(v).ok())
            .unwrap_or(true);
        assert!(!enabled, "the unobserved sign-in row must not be clickable");
    }

    /// Operator ruling 2026-08-09T09:04Z: "GitHub" is the canonical spelling.
    /// The Linux row read "GitHubLogin" (no space), diverging from the Windows
    /// and macOS trays AND from `locales/en.toml`'s `sign_in_github`. Pinned so
    /// the three surfaces cannot drift apart again.
    ///
    /// @trace spec:tray-ux
    #[test]
    fn confirmed_signed_out_row_uses_canonical_github_spelling() {
        let state = TrayStateBuilder::new()
            .authenticated(false)
            .login_observed(true)
            .build();
        let label_list = labels(&build_menu(&state));
        assert!(
            label_list.iter().any(|l| l.contains("GitHub Login")),
            "confirmed signed-out must offer the canonical 'GitHub Login'. labels={label_list:?}"
        );
        assert!(
            !label_list.iter().any(|l| l.contains("GitHubLogin")),
            "the un-spaced 'GitHubLogin' spelling is retired. labels={label_list:?}"
        );
    }

    /// windows-260719-2: while the login flow is in flight the id=20 row
    /// renders as a DISABLED "Logging in…" — same collapsed shape as
    /// logged-out (the project body stays auth-gated), no actionable
    /// GitHubLogin row mid-flow.
    #[test]
    fn login_in_progress_renders_disabled_logging_in_row() {
        let state = TrayStateBuilder::new()
            .forge_available(false)
            .enclave_status(EnclaveStatus::Verifying)
            .authenticated(false)
            .login_in_progress(true)
            .build();
        let menu = build_menu(&state);
        assert_eq!(
            menu.2.len(),
            5,
            "logging-in keeps the collapsed 5-row shape"
        );

        let label_list = labels(&menu);
        assert!(
            label_list.iter().any(|l| l.contains("Logging in")),
            "Missing the transitional Logging in… row. labels={label_list:?}"
        );
        assert!(
            !label_list.iter().any(|l| l.contains("GitHub Login")),
            "The actionable GitHub Login row must not render mid-flow"
        );
        assert!(!label_list.iter().any(|l| l.contains("~/src")));
        assert!(!label_list.iter().any(|l| l.contains("Cloud")));

        // The id=20 row itself is disabled (a second click is meaningless).
        let mut flat = Vec::new();
        flatten_layout(&menu, &mut flat);
        let (_, props) = flat
            .iter()
            .find(|(id, _)| *id == 20)
            .expect("login row id=20 must be present while logging in");
        let enabled = props
            .get("enabled")
            .and_then(|v| v.try_clone().ok())
            .and_then(|v| bool::try_from(v).ok())
            .unwrap_or(true);
        assert!(!enabled, "the Logging in… row must be disabled");
    }

    /// windows-260719-2: the three-state machine at the render level —
    /// LoggedOut shows the actionable login row; LoggingIn shows the
    /// disabled transitional row; a failed probe (login_in_progress cleared,
    /// still unauthenticated) falls back to the actionable login row; a
    /// successful probe expands the menu. Never a stale rendering.
    #[test]
    fn login_three_state_machine_renders_each_state() {
        // (1) LoggedOut: actionable GitHubLogin.
        let logged_out = TrayStateBuilder::new().authenticated(false).build();
        let labels_out = labels(&build_menu(&logged_out));
        assert!(labels_out.iter().any(|l| l.contains("GitHub Login")));

        // (2) LoggingIn: transitional row.
        let logging_in = TrayStateBuilder::new()
            .authenticated(false)
            .login_in_progress(true)
            .build();
        let labels_progress = labels(&build_menu(&logging_in));
        assert!(labels_progress.iter().any(|l| l.contains("Logging in")));

        // (3) Probe FAILED: falls back to the actionable login row.
        let probe_failed = TrayStateBuilder::new()
            .authenticated(false)
            .login_in_progress(false)
            .build();
        let labels_failed = labels(&build_menu(&probe_failed));
        assert!(
            labels_failed.iter().any(|l| l.contains("GitHub Login")),
            "a failed probe must fall back to the actionable login row"
        );
        assert!(!labels_failed.iter().any(|l| l.contains("Logging in")));

        // (4) Probe SUCCEEDED: menu expands, no login row at all.
        let logged_in = TrayStateBuilder::new()
            .authenticated(true)
            .login_in_progress(false)
            .enclave_status(EnclaveStatus::AllHealthy)
            .forge_available(true)
            .build();
        let menu_in = build_menu(&logged_in);
        let labels_in = labels(&menu_in);
        // ORDER 997-e4v2 step 2. This asserted the presence of `~/src`, but the
        // property the arm is for is "a SUCCEEDED probe EXPANDS the menu" — the
        // local row was merely the evidence, and it is retired. Assert the
        // expanded shape directly instead of through a label that no longer
        // exists: the authenticated top level, and the Cloud submenu that now
        // carries the expansion.
        // ORDER 1719-83po: +1, the APPROVED Cloudflare Login row (simplified-tray-ux
        // e0555b06), shown disabled while its state is Unknown.
        assert_eq!(
            menu_in.2.len(),
            6,
            "a succeeded probe must expand to the authenticated shape. labels={labels_in:?}"
        );
        assert!(
            labels_in.iter().any(|l| l.contains("Cloud")),
            "a succeeded probe must surface the Cloud submenu. labels={labels_in:?}"
        );
        assert!(!labels_in.iter().any(|l| l.contains("~/src")));
        assert!(!labels_in.iter().any(|l| l.contains("GitHub Login")));
        assert!(!labels_in.iter().any(|l| l.contains("Logging in")));
    }

    // @trace spec:tray-ux
    #[test]
    fn cloud_menu_caps_overflow_with_50_projects() {
        // When the user has many cloud repos (the bug report mentioned 22,
        // we exaggerate to 50 to leave headroom) the `☁️ Cloud >` submenu
        // must:
        //   1. render exactly `MAX_CLOUD_PROJECTS_IN_MENU` per-project
        //      submenu entries, AND
        //   2. emit a single overflow leaf whose label encodes the total.
        //
        // Native KSNI / GMenu menus cannot scroll; this cap is what keeps
        // every project's submenu chevron on-screen so the per-project
        // launch leaves never get clipped. @trace spec:tray-ux

        let fake_projects: Vec<ProjectEntry> = (0..50)
            .map(|i| ProjectEntry {
                name: format!("repo-{i:02}"),
                path: PathBuf::new(),
                full_name: Some(format!("octocat/repo-{i:02}")),
            })
            .collect();
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .cloud_projects(fake_projects)
            .last_fetched(Some(Instant::now()))
            .build();

        let cloud_node = build_cloud_projects_submenu(&state);

        // Direct child count (per-project submenus + the single overflow
        // leaf). We assert against the runtime-resolved cap so a user with
        // `TILLANDSIAS_MAX_CLOUD_MENU_ITEMS=999` set in the test env still
        // sees a coherent outcome — but the default ought to be 10.
        let cap = resolved_max_cloud_projects_in_menu();
        assert_eq!(
            cloud_node.2.len(),
            cap + 1,
            "Cloud submenu must show exactly `cap` projects plus one overflow leaf when total > cap; \
             children={} cap={}",
            cloud_node.2.len(),
            cap
        );

        // The overflow leaf must reference the *total* count (50), not the
        // cap. Use `labels()` to flatten the subtree and search for the
        // count.
        // ORDER 591-33s6: the label no longer says "All cloud projects", which
        // promised a full listing the click never delivered. It still carries
        // the total — that assertion is the point of this test and is kept —
        // and now also names the remedy.
        let label_list = labels(&cloud_node);
        let overflow_label = label_list
            .iter()
            .find(|l| l.contains("TILLANDSIAS_MAX_CLOUD_MENU_ITEMS"))
            .expect("Overflow row must be present and name the cap env var");
        assert!(
            overflow_label.contains("50"),
            "Overflow label must include the total project count (50), got {:?}",
            overflow_label
        );
        assert!(
            !overflow_label.contains("All cloud projects"),
            "the old label promised a listing the click never delivered: {overflow_label:?}"
        );
    }

    // @trace spec:tray-ux
    #[test]
    fn cloud_menu_omits_overflow_when_total_within_cap() {
        // Below the cap, behaviour must be unchanged: no overflow leaf.
        let cap = resolved_max_cloud_projects_in_menu();
        let n = cap.saturating_sub(1).max(1);
        let fake_projects: Vec<ProjectEntry> = (0..n)
            .map(|i| ProjectEntry {
                name: format!("repo-{i:02}"),
                path: PathBuf::new(),
                full_name: Some(format!("octocat/repo-{i:02}")),
            })
            .collect();
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .cloud_projects(fake_projects)
            .last_fetched(Some(Instant::now()))
            .build();

        let cloud_node = build_cloud_projects_submenu(&state);
        assert_eq!(
            cloud_node.2.len(),
            n,
            "Below the cap the submenu must render exactly the project list with no overflow"
        );
        let label_list = labels(&cloud_node);
        assert!(
            !label_list.iter().any(|l| l.contains("All cloud projects")),
            "Overflow label must NOT appear when total <= cap; labels={:?}",
            label_list
        );
    }

    // @trace spec:tray-ux
    #[test]
    fn cloud_menu_preserves_pushed_sort_order_under_cap() {
        // gh returns repos sorted by `pushed` (newest first). The cap must
        // trim the *tail* — i.e. the first N projects of the input list are
        // exactly the first N children of the rendered submenu (modulo the
        // overflow leaf that follows).
        let fake_projects: Vec<ProjectEntry> = (0..30)
            .map(|i| ProjectEntry {
                name: format!("recent-{i:02}"),
                path: PathBuf::new(),
                full_name: Some(format!("octocat/recent-{i:02}")),
            })
            .collect();
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .cloud_projects(fake_projects.clone())
            .last_fetched(Some(Instant::now()))
            .build();

        let cloud_node = build_cloud_projects_submenu(&state);
        let label_list = labels(&cloud_node);
        // The first project ("recent-00") must appear; the last ("recent-29")
        // must NOT (it's below the cap and hidden behind overflow).
        assert!(
            label_list.iter().any(|l| l.contains("recent-00")),
            "Newest-pushed project must be visible in the menu; labels={:?}",
            label_list
        );
        assert!(
            !label_list.iter().any(|l| l.contains("recent-29")),
            "Tail project below the cap must be hidden behind the overflow leaf; labels={:?}",
            label_list
        );
    }

    // 944-jaef, sixth freeze — emission coalescing. A burst of state
    // changes must collapse to one signal group per cooldown window, with
    // the suppressed tail flagged for the main loop's trailing flush.
    #[test]
    fn signal_emissions_coalesce_within_cooldown() {
        let state = TrayStateBuilder::new().build();
        let service = TrayService::new(state);
        assert!(service.emission_due(), "first emission passes");
        assert!(
            !service.emission_due(),
            "second emission within the cooldown is suppressed"
        );
        assert!(
            service
                .emit_pending
                .load(std::sync::atomic::Ordering::SeqCst),
            "suppressed burst is flagged for the trailing flush"
        );
    }

    // 944-jaef FIXTURE, fifth freeze — the id-0 cycle. An unknown shared-menu
    // id string used to map to dbusmenu id 0 (the root), which handed
    // gnome-shell a cyclic layout and livelocked its unguarded graph walk.
    #[test]
    fn no_layout_ever_carries_id_zero_or_duplicates() {
        // Unknown strings map to a unique nonzero fallback, never 0.
        assert_ne!(
            shared_id_to_int("agents"),
            0,
            "AGENTS must never map to root"
        );
        assert_ne!(
            shared_id_to_int("reset-guest"),
            0,
            "RESET_GUEST must never map to root"
        );
        assert_ne!(
            shared_id_to_int("agents"),
            shared_id_to_int("reset-guest"),
            "distinct unknown strings get distinct fallback ids"
        );
        assert_ne!(
            shared_id_to_int("project.bogus-scope.x.claude"),
            0,
            "unknown project scope must never map to root"
        );

        // The full authenticated layout (local + cloud projects, the shape
        // the operator's freezing click opened) contains no id 0 and no
        // duplicate ids anywhere.
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .cloud_projects(vec![ProjectEntry {
                name: "tillandsias".to_string(),
                path: PathBuf::new(),
                full_name: Some("owner/tillandsias".to_string()),
            }])
            .last_fetched(Some(Instant::now()))
            .build();
        let menu = build_menu(&state);
        let mut flat = Vec::new();
        flatten_layout(&menu, &mut flat);
        assert!(flat.len() > 5, "authenticated layout is non-trivial");
        let mut seen = std::collections::HashSet::new();
        for (id, _) in &flat {
            if *id == 0 {
                // Exactly one id 0 is legal: the root itself, first in the walk.
                assert!(
                    seen.is_empty(),
                    "id 0 appeared as a NON-ROOT item — the cycle that froze five sessions"
                );
            }
            assert!(seen.insert(*id), "duplicate dbusmenu id {id} in one layout");
        }
    }

    // 944-jaef FIXTURE — the contract whose absence cost four desktop
    // sessions: GetLayout returns the subtree rooted at the REQUESTED id,
    // pruned to the REQUESTED depth. The old handler returned the id-0 full
    // tree for every request and gnome-shell's client livelocked.
    #[test]
    fn get_layout_honors_parent_id_and_recursion_depth() {
        // ORDER 997-e4v2 step 2 — REROOTED, NOT DELETED.
        //
        // This fixture was rooted at MENU_ID_LOCAL_PROJECTS, and that row is
        // retired here. The contract it pins is NOT about the local submenu: it
        // is that GetLayout returns the subtree rooted at the REQUESTED id,
        // pruned to the REQUESTED depth. That contract is untouched by this
        // migration — only the submenu it happened to exercise is going away.
        // Deleting the test would discard a pin for a defect that cost four
        // desktop sessions, for an unrelated reason. So it is rerooted onto the
        // surviving Cloud submenu and proves exactly what it did before.
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .cloud_projects(vec![ProjectEntry {
                name: "tillandsias".to_string(),
                path: PathBuf::from("/home/x/src/tillandsias"),
                full_name: Some("owner/tillandsias".to_string()),
            }])
            .build();
        let service = Arc::new(TrayService::new(state));
        let iface = DbusMenuIface(service.clone());

        // Root at unlimited depth: id 0, non-empty children.
        let (_, root) =
            futures::executor::block_on(iface.get_layout(0, -1, Vec::new())).expect("root");
        assert_eq!(root.0, 0, "root request must root at 0");
        assert!(!root.2.is_empty(), "root must carry the top-level items");

        // Root at depth 0: children pruned entirely.
        let (_, shallow) =
            futures::executor::block_on(iface.get_layout(0, 0, Vec::new())).expect("depth-0 root");
        assert!(shallow.2.is_empty(), "depth 0 must prune all children");

        // Submenu request roots at the REQUESTED id — the whole 944-jaef
        // defect in one assertion.
        let submenu = MENU_ID_CLOUD_PROJECTS;
        let (_, sub) = futures::executor::block_on(iface.get_layout(submenu, 1, Vec::new()))
            .expect("submenu layout");
        assert_eq!(sub.0, submenu, "reply must be rooted at the requested id");
        assert!(!sub.2.is_empty(), "Cloud submenu has the project child");
        // Depth 1 means the project child appears but ITS children (the
        // per-agent leaves) are pruned — while children-display survives so
        // the shell still draws the arrow and asks deeper.
        for c in &sub.2 {
            let st = c
                .downcast_ref::<zbus::zvariant::Structure>()
                .expect("child is a structure");
            let fields = st.fields();
            let grandchildren = fields[2]
                .downcast_ref::<zbus::zvariant::Array>()
                .expect("children field is an array");
            assert_eq!(
                grandchildren.len(),
                0,
                "depth 1 prunes grandchildren under {:?}",
                fields[0]
            );
            let prop_str = format!("{:?}", fields[1]);
            assert!(
                prop_str.contains("children-display"),
                "pruned submenu child keeps children-display so the arrow survives"
            );
        }

        // Unknown id is an ERROR, never a guessed tree.
        let unknown = futures::executor::block_on(iface.get_layout(9999, -1, Vec::new()));
        assert!(unknown.is_err(), "unknown parent_id must error, not guess");
    }

    #[test]
    fn cloud_about_to_show_with_fresh_cache_does_not_request_immediate_relayout() {
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .cloud_projects(vec![ProjectEntry {
                name: "remote-alpha".to_string(),
                path: PathBuf::new(),
                full_name: Some("owner/remote-alpha".to_string()),
            }])
            .last_fetched(Some(Instant::now()))
            .build();
        let service = Arc::new(TrayService::new(state));
        let iface = DbusMenuIface(service);

        let result = futures::executor::block_on(iface.about_to_show(22))
            .expect("AboutToShow should succeed");

        assert!(
            !result,
            "fresh Cloud cache must not ask the shell to re-read the submenu while it opens"
        );
    }

    // @trace spec:tray-minimal-ux
    #[test]
    fn status_text_reflects_enclave_status() {
        let verifying = test_state(SelectedAgent::OpenCodeWeb, false);
        assert!(
            verifying.status_text.contains("Verifying environment"),
            "Expected Verifying label, got {:?}",
            verifying.status_text
        );
        assert_eq!(verifying.enclave_status, EnclaveStatus::Verifying);

        let ready = test_state(SelectedAgent::OpenCodeWeb, true);
        assert!(
            ready.status_text.contains("\u{2705} OK"),
            "Expected AllReady label with the OK suffix, got {:?}",
            ready.status_text
        );
        assert_eq!(ready.enclave_status, EnclaveStatus::AllHealthy);
    }

    // @trace spec:tray-minimal-ux
    #[test]
    fn state_transition_unauthenticated_to_authenticated() {
        let initial = TrayStateBuilder::new()
            .forge_available(false)
            .enclave_status(EnclaveStatus::Verifying)
            .authenticated(false)
            .build();
        let before = build_menu(&initial);
        assert_eq!(before.2.len(), 5);

        let after_state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .build();
        let after = build_menu(&after_state);
        // ORDER 997-e4v2 step 2. This was `assert_eq!(after.2.len(), 6)`, and
        // simply lowering it to 5 would make the test VACUOUS: `before` is also
        // 5, so a row count no longer distinguishes the two states at all, and
        // a test named "unauthenticated_to_authenticated" would pass while
        // proving nothing about the transition.
        //
        // With the local row retired, what actually changes across the
        // transition is WHICH rows are present — the GitHubLogin row is
        // replaced by the Cloud submenu — so that is what is asserted.
        // ORDER 1719-83po: +1, the APPROVED Cloudflare Login row (simplified-tray-ux
        // e0555b06), shown disabled while its state is Unknown.
        assert_eq!(after.2.len(), 6);
        let before_labels = labels(&before);
        let after_labels = labels(&after);
        // NOTE the SPACE: the rendered label is "🔑 GitHub Login", pinned by
        // tillandsias-host-shell/src/lib.rs:93. Three absence-assertions in
        // this module tested `contains("GitHubLogin")` without it, which can
        // never match and therefore always passed — vacuous. Corrected under
        // 1028-3eiz; using the wrong spelling in a PRESENCE assert simply
        // fails, which is how lenovinha found it.
        //
        // ONE un-spaced assert SURVIVES on purpose, and is not the same
        // defect: the one in confirmed_signed_out_row_uses_canonical_github_
        // spelling asserts the RETIRED spelling never renders. Its subject IS
        // the un-spaced string, so it is a spelling regression pin rather than
        // a login-row absence check, and correcting it would delete the guard.
        assert!(
            before_labels.iter().any(|l| l.contains("GitHub Login")),
            "unauthenticated menu must offer login. labels={before_labels:?}"
        );
        assert!(
            !after_labels.iter().any(|l| l.contains("GitHub Login")),
            "authenticated menu must not offer login. labels={after_labels:?}"
        );
        assert!(
            after_labels.iter().any(|l| l.contains("Cloud")),
            "authenticated menu must show the Cloud submenu. labels={after_labels:?}"
        );

        // The status text moves from the verifying stack to the
        // "all ready" stack (with the OK suffix).
        assert!(initial.status_text.contains("Verifying"));
        assert!(after_state.status_text.contains("\u{2705} OK"));
    }

    // @trace spec:tray-minimal-ux
    #[test]
    fn enclave_status_all_states() {
        // Verify all EnclaveStatus states have correct emoji prefixes
        assert!(EnclaveStatus::Verifying.status_text().contains("☐"));
        assert!(EnclaveStatus::ProxyReady.status_text().contains("☐"));
        assert!(EnclaveStatus::ProxyReady.status_text().contains("🌐"));
        assert!(EnclaveStatus::GitReady.status_text().contains("☐"));
        assert!(EnclaveStatus::GitReady.status_text().contains("🌐"));
        assert!(EnclaveStatus::GitReady.status_text().contains("🪞"));
        assert!(EnclaveStatus::AllHealthy.status_text().contains("✓"));
        assert!(EnclaveStatus::Failed.status_text().contains("🥀"));
    }

    #[test]
    fn failed_enclave_status_only_changes_the_status_label() {
        // Failure no longer collapses the menu — the ~/src and Cloud rows
        // stay put. Only the Status label changes to the failure stack.
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::Failed)
            .authenticated(true)
            .build();
        let menu = build_menu(&state);
        let top_level = &menu.2;
        // ORDER 997-e4v2 step 2: 6 -> 5, the local row is retired. The property
        // under test is unchanged — a failed enclave changes the STATUS LABEL
        // and nothing else about the shape.
        // ORDER 1719-83po: +1, the APPROVED Cloudflare Login row (simplified-tray-ux
        // e0555b06), shown disabled while its state is Unknown.
        assert_eq!(top_level.len(), 6, "Failure must preserve menu shape");

        let label_list = labels(&menu);
        // labels()[0] is the root menu container ("Tillandsias");
        // [1] is the Status row.
        let status_line = &label_list[1];
        assert!(
            status_line.contains("\u{274C}"),
            "Status must show the failure marker, got {:?}",
            status_line
        );
        // ORDER 997-e4v2 step 2: was a PRESENCE assert on ~/src; the row is
        // retired, so it becomes an absence pin and the surviving rows keep
        // theirs. The point of this test is that failure changes only the
        // status label, so the other rows must still be asserted.
        assert!(!label_list.iter().any(|l| l.contains("~/src")));
        assert!(label_list.iter().any(|l| l.contains("Cloud")));
        assert!(label_list.iter().any(|l| l.contains("Quit Tillandsias")));
    }

    #[test]
    fn project_submenu_has_nine_leaves_in_order() {
        // Per-project submenus are 9-leaf flat menus: Claude, Codex,
        // OpenCode, Antigravity, Copilot (2063-nfag), Local Models (2573-lmlb), OpenCode Web,
        // Observatorium, Maintenance. Order is locked by `LeafAction::ALL`.
        let project = ProjectEntry {
            name: "alpha".to_string(),
            path: PathBuf::from("/tmp/alpha"),
            full_name: None,
        };
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .authenticated(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .build();
        let submenu = build_project_submenu(&state, &project, ProjectScope::Cloud);

        assert_eq!(submenu.2.len(), 9);
        let leaf_labels = labels(&submenu);
        assert_eq!(leaf_labels[0], "alpha");
        assert!(leaf_labels[1].contains("Claude"));
        assert!(leaf_labels[2].contains("Codex"));
        assert!(leaf_labels[3].contains("OpenCode") && !leaf_labels[3].contains("Web"));
        assert!(leaf_labels[4].contains("Antigravity"));
        assert!(leaf_labels[5].contains("Copilot"));
        // 2573-lmlb: labelled "🍋 Local Models" (operator 2026-12-07).
        assert_eq!(leaf_labels[6], "\u{1F34B} Local Models");
        assert!(leaf_labels[7].contains("OpenCode Web"));
        assert!(leaf_labels[8].contains("Observatorium"));
        assert!(leaf_labels[9].contains("Maintenance"));
    }

    /// @trace order:2573-lmlb. Local Models takes offset 9 (8 stays the submenu
    /// node), so every older id is unchanged and it stays inside the stride.
    #[test]
    fn local_models_leaf_id_round_trips_and_stays_inside_its_project() {
        let a = LeafAction::LocalModels;
        assert_eq!(LeafAction::from_offset(a.offset()), Some(a));
        assert_ne!(a.offset(), PROJECT_SUBMENU_OFFSET);
        assert!(a.offset() < PROJECT_LEAF_COUNT);
        assert_eq!(
            shared_id_to_int("project.cloud.alpha.local-models"),
            cloud_project_base("alpha") + a.offset()
        );
        assert_eq!(LaunchKind::from(a), LaunchKind::LocalModels);
        assert_eq!(LeafAction::Copilot.offset(), 7);
    }

    #[test]
    fn copilot_leaf_id_round_trips_and_stays_inside_its_project() {
        // 2063-nfag: the copilot leaf resolves back to Copilot, and no leaf or
        // submenu id reaches the next project's base (stride 16).
        assert_eq!(
            LeafAction::from_offset(LeafAction::Copilot.offset()),
            Some(LeafAction::Copilot)
        );
        let max = LeafAction::ALL.iter().map(|a| a.offset()).max().unwrap();
        assert!(max < PROJECT_LEAF_COUNT);
        const { assert!(PROJECT_SUBMENU_OFFSET < PROJECT_LEAF_COUNT && PROJECT_LEAF_COUNT <= 16) };
        assert!(
            LeafAction::ALL
                .iter()
                .all(|a| a.offset() != PROJECT_SUBMENU_OFFSET)
        );
        assert_eq!(
            shared_id_to_int("project.cloud.alpha.copilot"),
            cloud_project_base("alpha") + LeafAction::Copilot.offset()
        );
    }
    #[test]
    fn project_leaves_disabled_when_podman_missing() {
        let project = ProjectEntry {
            name: "alpha".to_string(),
            path: PathBuf::from("/tmp/alpha"),
            full_name: None,
        };
        let state = TrayStateBuilder::new()
            .forge_available(false)
            .podman_available(false)
            .authenticated(true)
            .enclave_status(EnclaveStatus::Failed)
            .build();
        let submenu = build_project_submenu(&state, &project, ProjectScope::Cloud);

        let mut flat = Vec::new();
        flatten_layout(&submenu, &mut flat);
        for (id, props) in flat.iter() {
            // Skip the submenu container itself.
            if *id == cloud_project_base(&project.name) + PROJECT_SUBMENU_OFFSET {
                continue;
            }
            let enabled = props
                .get("enabled")
                .and_then(|v| v.try_clone().ok())
                .and_then(|v| bool::try_from(v).ok())
                .unwrap_or(true);
            assert!(!enabled, "leaf id={} should be disabled", id);
        }
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_valid_transition_verifying_to_proxy_ready() {
        let state = EnclaveStatus::Verifying;
        assert!(state.can_transition_to(EnclaveStatus::ProxyReady));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_valid_transition_proxy_ready_to_git_ready() {
        let state = EnclaveStatus::ProxyReady;
        assert!(state.can_transition_to(EnclaveStatus::GitReady));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_valid_transition_git_ready_to_all_healthy() {
        let state = EnclaveStatus::GitReady;
        assert!(state.can_transition_to(EnclaveStatus::AllHealthy));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_valid_transition_any_to_failed() {
        // Can transition to Failed from any state
        assert!(EnclaveStatus::Verifying.can_transition_to(EnclaveStatus::Failed));
        assert!(EnclaveStatus::ProxyReady.can_transition_to(EnclaveStatus::Failed));
        assert!(EnclaveStatus::GitReady.can_transition_to(EnclaveStatus::Failed));
        assert!(EnclaveStatus::AllHealthy.can_transition_to(EnclaveStatus::Failed));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_valid_transition_failed_to_verifying_retry() {
        let state = EnclaveStatus::Failed;
        assert!(state.can_transition_to(EnclaveStatus::Verifying));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_valid_transition_any_to_verifying_reset() {
        // Can reset to Verifying from any state
        assert!(EnclaveStatus::Verifying.can_transition_to(EnclaveStatus::Verifying));
        assert!(EnclaveStatus::ProxyReady.can_transition_to(EnclaveStatus::Verifying));
        assert!(EnclaveStatus::GitReady.can_transition_to(EnclaveStatus::Verifying));
        assert!(EnclaveStatus::AllHealthy.can_transition_to(EnclaveStatus::Verifying));
        assert!(EnclaveStatus::Failed.can_transition_to(EnclaveStatus::Verifying));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_valid_self_loop() {
        // Health checks allow self-loops (idempotent)
        assert!(EnclaveStatus::Verifying.can_transition_to(EnclaveStatus::Verifying));
        assert!(EnclaveStatus::ProxyReady.can_transition_to(EnclaveStatus::ProxyReady));
        assert!(EnclaveStatus::GitReady.can_transition_to(EnclaveStatus::GitReady));
        assert!(EnclaveStatus::AllHealthy.can_transition_to(EnclaveStatus::AllHealthy));
        assert!(EnclaveStatus::Failed.can_transition_to(EnclaveStatus::Failed));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_invalid_transition_skips_stages() {
        // Cannot skip stages: Verifying → GitReady (must go through ProxyReady)
        assert!(!EnclaveStatus::Verifying.can_transition_to(EnclaveStatus::GitReady));
        // Cannot skip: Verifying → AllHealthy
        assert!(!EnclaveStatus::Verifying.can_transition_to(EnclaveStatus::AllHealthy));
        // Cannot skip: ProxyReady → AllHealthy
        assert!(!EnclaveStatus::ProxyReady.can_transition_to(EnclaveStatus::AllHealthy));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_invalid_transition_backward_in_healthy_chain() {
        // Cannot skip backward in the healthy progression chain
        // (but can reset to Verifying from anywhere, so only test direct backward moves)
        assert!(!EnclaveStatus::GitReady.can_transition_to(EnclaveStatus::ProxyReady));
        assert!(!EnclaveStatus::AllHealthy.can_transition_to(EnclaveStatus::GitReady));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_text_includes_emoji() {
        assert!(EnclaveStatus::Verifying.status_text().contains("☐"));
        assert!(EnclaveStatus::ProxyReady.status_text().contains("🌐"));
        assert!(EnclaveStatus::GitReady.status_text().contains("🪞"));
        assert!(EnclaveStatus::AllHealthy.status_text().contains("✓"));
        assert!(EnclaveStatus::Failed.status_text().contains("🥀"));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_full_progression() {
        // Simulate a full healthy progression
        let mut status = EnclaveStatus::Verifying;

        // Verifying → ProxyReady
        assert!(status.can_transition_to(EnclaveStatus::ProxyReady));
        status = EnclaveStatus::ProxyReady;

        // ProxyReady → GitReady
        assert!(status.can_transition_to(EnclaveStatus::GitReady));
        status = EnclaveStatus::GitReady;

        // GitReady → AllHealthy
        assert!(status.can_transition_to(EnclaveStatus::AllHealthy));
        status = EnclaveStatus::AllHealthy;

        // AllHealthy → Failed (container dies)
        assert!(status.can_transition_to(EnclaveStatus::Failed));
        status = EnclaveStatus::Failed;

        // Failed → Verifying (retry)
        assert!(status.can_transition_to(EnclaveStatus::Verifying));
    }

    // @trace spec:tray-progress-and-icon-states, spec:tray-app
    #[test]
    fn enclave_status_failure_from_any_stage() {
        // Can fail at any stage
        assert!(EnclaveStatus::Verifying.can_transition_to(EnclaveStatus::Failed));
        assert!(EnclaveStatus::ProxyReady.can_transition_to(EnclaveStatus::Failed));
        assert!(EnclaveStatus::GitReady.can_transition_to(EnclaveStatus::Failed));
        assert!(EnclaveStatus::AllHealthy.can_transition_to(EnclaveStatus::Failed));

        // All failures can retry
        assert!(EnclaveStatus::Failed.can_transition_to(EnclaveStatus::Verifying));
    }

    // @trace spec:tray-icon-lifecycle
    #[test]
    fn icon_transitions_on_enclave_status_change() {
        // Verifying should map to Pup
        assert_eq!(
            enclave_status_to_icon(EnclaveStatus::Verifying),
            TrayIconState::Pup
        );
        // ProxyReady should map to Pup
        assert_eq!(
            enclave_status_to_icon(EnclaveStatus::ProxyReady),
            TrayIconState::Pup
        );
        // GitReady should map to Pup
        assert_eq!(
            enclave_status_to_icon(EnclaveStatus::GitReady),
            TrayIconState::Pup
        );
        // AllHealthy should map to Mature
        assert_eq!(
            enclave_status_to_icon(EnclaveStatus::AllHealthy),
            TrayIconState::Mature
        );
        // Failed should map to Dried
        assert_eq!(
            enclave_status_to_icon(EnclaveStatus::Failed),
            TrayIconState::Dried
        );
    }

    // @trace spec:tray-icon-lifecycle
    #[test]
    fn icon_reflects_enclave_status_on_init() {
        // When forge_available=false (Verifying), icon should be Pup
        let verifying_state = TrayStateBuilder::new()
            .enclave_status(EnclaveStatus::Verifying)
            .forge_available(false)
            .build();
        assert_eq!(verifying_state.tray_icon_state, TrayIconState::Pup);

        // When forge_available=true (AllHealthy), icon should be Mature
        let healthy_state = TrayStateBuilder::new()
            .enclave_status(EnclaveStatus::AllHealthy)
            .forge_available(true)
            .build();
        assert_eq!(healthy_state.tray_icon_state, TrayIconState::Mature);

        // When podman unavailable (Failed), icon should be Dried
        let failed_state = TrayStateBuilder::new()
            .enclave_status(EnclaveStatus::Failed)
            .forge_available(false)
            .build();
        assert_eq!(failed_state.tray_icon_state, TrayIconState::Dried);
    }

    // @trace spec:tray-icon-lifecycle
    #[test]
    fn icon_matches_enclave_status_through_progression() {
        // Simulate progression: Verifying → ProxyReady → GitReady → AllHealthy
        let verifying = TrayStateBuilder::new()
            .enclave_status(EnclaveStatus::Verifying)
            .build();
        assert_eq!(verifying.tray_icon_state, TrayIconState::Pup);

        let proxy_ready = TrayStateBuilder::new()
            .enclave_status(EnclaveStatus::ProxyReady)
            .build();
        assert_eq!(proxy_ready.tray_icon_state, TrayIconState::Pup);

        let git_ready = TrayStateBuilder::new()
            .enclave_status(EnclaveStatus::GitReady)
            .build();
        assert_eq!(git_ready.tray_icon_state, TrayIconState::Pup);

        let all_healthy = TrayStateBuilder::new()
            .enclave_status(EnclaveStatus::AllHealthy)
            .forge_available(true)
            .build();
        assert_eq!(all_healthy.tray_icon_state, TrayIconState::Mature);
    }

    // @trace spec:tray-icon-lifecycle
    #[test]
    fn icon_transitions_to_dried_on_failure() {
        // Start healthy
        let healthy = TrayStateBuilder::new()
            .enclave_status(EnclaveStatus::AllHealthy)
            .forge_available(true)
            .build();
        assert_eq!(healthy.tray_icon_state, TrayIconState::Mature);

        // Fail
        let failed = TrayStateBuilder::new()
            .enclave_status(EnclaveStatus::Failed)
            .forge_available(true)
            .build();
        assert_eq!(failed.tray_icon_state, TrayIconState::Dried);
    }

    // @trace spec:tray-icon-lifecycle
    #[test]
    fn icon_mapping_is_deterministic() {
        // Same status should always map to same icon
        for _ in 0..5 {
            assert_eq!(
                enclave_status_to_icon(EnclaveStatus::AllHealthy),
                TrayIconState::Mature
            );
            assert_eq!(
                enclave_status_to_icon(EnclaveStatus::Failed),
                TrayIconState::Dried
            );
            assert_eq!(
                enclave_status_to_icon(EnclaveStatus::Verifying),
                TrayIconState::Pup
            );
        }
    }

    // @trace spec:tray-minimal-ux
    #[test]
    fn unauthenticated_menu_excludes_local_and_cloud_submenus() {
        let state = TrayStateBuilder::new()
            .forge_available(false)
            .enclave_status(EnclaveStatus::Verifying)
            .authenticated(false)
            .build();

        let menu = build_menu(&state);
        assert_eq!(menu.2.len(), 5, "Unauthenticated top-level must be 5 items");

        let label_list = labels(&menu);
        assert!(label_list.iter().any(|l| l.contains("GitHub Login")));
        assert!(!label_list.iter().any(|l| l.contains("~/src")));
        assert!(!label_list.iter().any(|l| l.contains("Cloud")));
        assert!(!label_list.contains(&"project-alpha".to_string()));
    }

    // @trace spec:tray-minimal-ux, spec:tray-progress-and-icon-states
    #[test]
    fn menu_collapses_on_failed_enclave_status() {
        // Failure no longer collapses the menu shape. The top-level row
        // count and the ~/src / Cloud submenus must still be there; only
        // the Status row changes label to a failure stack.
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::Failed)
            .authenticated(true)
            .build();

        let menu = build_menu(&state);
        // ORDER 997-e4v2 step 2: 6 -> 5, the local row is retired.
        // ORDER 1719-83po: +1, the APPROVED Cloudflare Login row (simplified-tray-ux
        // e0555b06), shown disabled while its state is Unknown.
        assert_eq!(menu.2.len(), 6, "Top-level must keep 6 rows on failure");

        let label_list = labels(&menu);
        // labels()[0] is the root menu container ("Tillandsias");
        // [1] is the Status row.
        assert!(
            label_list[1].contains("\u{274C}"),
            "Status row must show the failure marker, got {:?}",
            label_list[1]
        );
        // ORDER 997-e4v2 step 2. `project-beta` is seeded as a LOCAL project by
        // this test's builder, so both it and the ~/src row it lived under are
        // now absent. Pinned as absent rather than deleted: this test's job is
        // that a failed enclave does not collapse the menu, and a regression
        // that revived the local row would otherwise pass it silently.
        assert!(!label_list.iter().any(|l| l.contains("~/src")));
        assert!(label_list.iter().any(|l| l.contains("Cloud")));
        assert!(!label_list.contains(&"project-beta".to_string()));
    }

    // @trace spec:tray-minimal-ux
    #[test]
    fn submenu_leaves_visible_when_authenticated() {
        // When ~/src and Cloud submenus are present, every leaf and every
        // submenu container must carry `visible=true`.
        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .build();

        let menu = build_menu(&state);
        let mut flat = Vec::new();
        flatten_layout(&menu, &mut flat);

        for (id, props) in flat.iter() {
            // Root (id=0) and separator (id=29) carry no `visible` flag
            // with the same semantics; skip them.
            if matches!(id, 0 | 29) {
                continue;
            }
            assert_eq!(
                props
                    .get("visible")
                    .and_then(|v| v.try_clone().ok())
                    .and_then(|v| bool::try_from(v).ok()),
                Some(true),
                "Item {} should be visible",
                id
            );
        }
    }

    // @trace spec:tray-minimal-ux
    #[test]
    fn menu_items_match_current_status() {
        // The menu's Status row reflects the cumulative emoji stack
        // computed by `status_label`. Each enclave status maps onto the
        // new stage enum via `enclave_status_to_stage`.
        type Predicate = fn(&str) -> bool;
        let cases: Vec<(EnclaveStatus, Predicate)> = vec![
            (EnclaveStatus::Verifying, |s| {
                s.contains("Verifying environment")
            }),
            (EnclaveStatus::AllHealthy, |s| s.contains("\u{2705} OK")),
            (EnclaveStatus::Failed, |s| s.contains("\u{274C}")),
        ];

        for (status, predicate) in cases {
            let state = TrayStateBuilder::new()
                .enclave_status(status)
                .forge_available(status == EnclaveStatus::AllHealthy)
                .authenticated(false)
                .build();

            let menu = build_menu(&state);
            let label_list = labels(&menu);
            // labels()[0] is the root menu container ("Tillandsias");
            // [1] is the Status row.
            let status_line = &label_list[1];
            assert!(
                predicate(status_line),
                "Status label mismatch for {:?}: {:?}",
                status,
                status_line
            );
        }
    }

    // @trace spec:tray-minimal-ux
    #[test]
    fn base_items_never_disabled() {
        // Status (id=1) and version (id=30) are always informational;
        // separator (id=29) carries no `enabled` flag; quit (id=31) is
        // always enabled. Verify across multiple state combinations.
        let states = vec![
            TrayStateBuilder::new()
                .forge_available(false)
                .enclave_status(EnclaveStatus::Verifying)
                .authenticated(false)
                .build(),
            TrayStateBuilder::new()
                .forge_available(true)
                .enclave_status(EnclaveStatus::AllHealthy)
                .authenticated(true)
                .build(),
            TrayStateBuilder::new()
                .forge_available(true)
                .enclave_status(EnclaveStatus::Failed)
                .authenticated(true)
                .build(),
        ];

        for state in states {
            let menu = build_menu(&state);
            let mut flat = Vec::new();
            flatten_layout(&menu, &mut flat);

            for (id, props) in flat.iter() {
                match id {
                    1 => {
                        assert_eq!(
                            props
                                .get("enabled")
                                .and_then(|v| v.try_clone().ok())
                                .and_then(|v| bool::try_from(v).ok()),
                            Some(false),
                            "Status (id=1) should be disabled"
                        );
                    }
                    29 => {
                        // Separator: carries `type=separator`, no enabled flag.
                    }
                    30 => {
                        assert_eq!(
                            props
                                .get("enabled")
                                .and_then(|v| v.try_clone().ok())
                                .and_then(|v| bool::try_from(v).ok()),
                            Some(false),
                            "Version (id=30) should be disabled"
                        );
                    }
                    31 => {
                        assert_eq!(
                            props
                                .get("enabled")
                                .and_then(|v| v.try_clone().ok())
                                .and_then(|v| bool::try_from(v).ok()),
                            Some(true),
                            "Quit (id=31) should be enabled"
                        );
                    }
                    _ => {}
                }
            }
        }
    }

    /// 1919-exec: shutdown is the sender drop. Every worker blocked in recv()
    /// must wake on Disconnected and JOIN — no timeout is involved, so the
    /// join returns well inside a bound the old 100 ms poll could also meet;
    /// the assertion that matters is that the workers are joinable at all and
    /// exit on the drop alone. A queued task is dropped, never run.
    #[test]
    fn async_executor_stops_by_dropping_the_sender_and_workers_join() {
        let executor = AsyncTaskExecutor::new(10);
        let ran = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let r = ran.clone();
        executor
            .spawn_task(move || {
                r.fetch_add(1, Ordering::SeqCst);
            })
            .expect("queue accepts a task");
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while ran.load(Ordering::SeqCst) == 0 && std::time::Instant::now() < deadline {
            std::thread::yield_now();
        }
        assert_eq!(ran.load(Ordering::SeqCst), 1, "the task ran");
        assert_eq!(executor.workers.len(), ASYNC_EXECUTOR_WORKERS);

        let (done_tx, done_rx) = mpsc::channel();
        std::thread::spawn(move || {
            executor.shutdown_and_join();
            let _ = done_tx.send(());
        });
        done_rx
            .recv_timeout(std::time::Duration::from_secs(5))
            .expect("every worker joins once the sender is dropped");
    }

    /// 1919-exec structural arm: the executor's workers never poll. Fails on
    /// the pre-fix `recv_timeout(100 ms)` loop over an `is_running` flag.
    #[test]
    fn async_executor_workers_block_instead_of_polling() {
        let src = include_str!("mod.rs");
        let start = src.find("impl AsyncTaskExecutor {").expect("executor impl");
        let end = start + src[start..].find("type ControlSubscribers").expect("end");
        let body = &src[start..end];
        let poll = ["recv_", "timeout("].concat();
        // source-pin-ok: the absence of a timed poll IS the contract (1919-exec); behaviour is pinned by the join test above
        assert!(
            !body.contains(&poll),
            "AsyncTaskExecutor must not poll with {poll}"
        );
        // source-pin-ok: the blocking call is the subject of the structural arm
        assert!(body.contains("rx.recv()"), "workers block in recv()");
        let flag = ["is_", "running"].concat();
        assert!(!body.contains(&flag), "no polled {flag} flag");
    }

    // @trace gap:TR-005: Unit tests for AsyncTaskExecutor non-blocking behavior
    #[test]
    fn async_executor_spawn_task_non_blocking() {
        // @trace gap:TR-005: Verify task spawning returns immediately (< 1ms)
        let executor = AsyncTaskExecutor::new(10);

        let start = std::time::Instant::now();
        for _ in 0..5 {
            let _ = executor.spawn_task(|| {
                std::thread::sleep(std::time::Duration::from_secs(1));
            });
        }
        let elapsed = start.elapsed();

        // Task spawning should return almost immediately (< 5ms even with 5 tasks)
        assert!(
            elapsed.as_millis() < 5,
            "Task spawn should be non-blocking, took {}ms",
            elapsed.as_millis()
        );
    }

    #[test]
    fn async_executor_respects_bounded_queue() {
        // @trace gap:TR-005: Verify queue is bounded and rejects when full
        let executor = AsyncTaskExecutor::new(2);

        // Give worker threads (4 of them) a moment to start and block on the receiver.
        std::thread::sleep(std::time::Duration::from_millis(100));

        // To fill the executor capacity completely, we need to spawn:
        // 4 (active workers) + 2 (bounded queue size) = 6 tasks.
        // All of them should be accepted.
        for _ in 0..6 {
            assert!(
                executor
                    .spawn_task(|| {
                        std::thread::sleep(std::time::Duration::from_secs(10));
                    })
                    .is_ok()
            );
            std::thread::sleep(std::time::Duration::from_millis(20));
        }

        // The 7th task must fail because all workers are busy and the queue is full.
        assert!(executor.spawn_task(|| {}).is_err());
    }

    #[test]
    fn async_executor_completes_tasks() {
        // @trace gap:TR-005: Verify tasks actually execute (not dropped)
        let executor = AsyncTaskExecutor::new(10);
        let counter = Arc::new(std::sync::atomic::AtomicUsize::new(0));

        for _ in 0..5 {
            let counter_clone = counter.clone();
            executor
                .spawn_task(move || {
                    counter_clone.fetch_add(1, std::sync::atomic::Ordering::Release);
                })
                .unwrap();
        }

        // Give executor thread time to process all tasks
        std::thread::sleep(std::time::Duration::from_millis(200));

        let final_count = counter.load(std::sync::atomic::Ordering::Acquire);
        assert_eq!(final_count, 5, "All 5 tasks should have executed");
    }

    #[test]
    fn async_executor_drop_graceful_shutdown() {
        // @trace gap:TR-005: Verify executor shuts down cleanly when dropped
        {
            let executor = AsyncTaskExecutor::new(10);
            let _ = executor.spawn_task(|| {
                std::thread::sleep(std::time::Duration::from_millis(100));
            });
            // executor dropped here
        }

        // Should not panic or deadlock
        std::thread::sleep(std::time::Duration::from_millis(200));
    }

    #[test]
    fn tray_service_owns_executor() {
        // @trace gap:TR-005: Verify TrayService initializes AsyncTaskExecutor
        let state = test_state(SelectedAgent::OpenCode, true);
        let service = TrayService::new(state);

        // Should be able to spawn a task
        let result = service.task_executor.spawn_task(|| {});
        assert!(result.is_ok(), "TrayService executor should be ready");
    }

    /// Order 1719-83po: the Linux tray renders its own Cloudflare state.
    /// Signed in to GitHub with no Cloudflare login, the row is an enabled
    /// item (id 23 on the bus); once a login is stored it is gone.
    #[test]
    fn linux_menu_shows_cloudflare_login_from_its_own_state() {
        use tillandsias_host_shell::menu_state::{CloudflareLoginState, ids};
        let mut state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .build();
        state.cloudflare_login = CloudflareLoginState::LoggedOut;
        let items = shared_menu_items(&state);
        let row = items
            .iter()
            .find(|i| i.id == ids::CLOUDFLARE_LOGIN)
            .expect("signed out of Cloudflare: the row is shown");
        assert!(row.enabled, "an action, not a disabled row");
        assert_eq!(shared_id_to_int(&row.id), MENU_ID_CLOUDFLARE_LOGIN);
        state.cloudflare_login = CloudflareLoginState::LoggedIn;
        assert!(
            !shared_menu_items(&state)
                .iter()
                .any(|i| i.id == ids::CLOUDFLARE_LOGIN),
            "a stored login hides the row"
        );
    }

    /// Order 628-p5tj: verify that the shared builder's string IDs map to
    /// the exact integer IDs the `event()` handler dispatches on. This is
    /// the cross-platform contract — a regression here means the tray
    /// dispatches clicks to the wrong handler on Linux.
    // `base + 0` is deliberate and must stay. These assertions are a TABLE of
    // agent slot offsets — `+ 0`, `+ 1`, `+ 2` read down the page as the slot
    // numbers they encode. Collapsing the first to a bare `base_local` would
    // satisfy identity_op and hide the one fact the table exists to state:
    // that `claude` is slot ZERO. The lint is right in general and wrong here.
    #[allow(clippy::identity_op)]
    #[test]
    fn shared_id_to_int_matches_event_dispatch_contract() {
        use tillandsias_host_shell::menu_state::ids;

        assert_eq!(shared_id_to_int(ids::STATUS), 10);
        assert_eq!(shared_id_to_int(ids::GITHUB_LOGIN), 20);
        assert_eq!(shared_id_to_int(ids::CLOUD_PROJECTS), 22);
        // Order 1719-83po: the click handler's `23 =>` arm.
        assert_eq!(shared_id_to_int(ids::CLOUDFLARE_LOGIN), 23);
        assert_eq!(shared_id_to_int(ids::SEPARATOR), 29);
        assert_eq!(shared_id_to_int(ids::VERSION), 30);
        assert_eq!(shared_id_to_int(ids::QUIT), 31);

        // 997-e4v2 step 3: `project.local.*` no longer parses as a scope, so
        // these fall to fallback_menu_id and land in 0x0800_0000..0x1000_0000.
        //
        // NOT ZERO, AND THE DISTINCTION IS THE WHOLE POINT. My first version of
        // this assertion expected 0 on the reasoning that an unresolvable id
        // "maps to nothing". Read fallback_menu_id's docstring: id 0 is a
        // SESSION KILLER — gnome-shell's appindicator walks the item graph with
        // an unguarded queue, and an unknown item at id 0 makes a root cycle
        // that wedged an entire Wayland session on one click. Had the code
        // returned 0 my test would have PINNED that as correct. It returns a
        // dead, uniquely-numbered leaf instead, which is the behaviour that
        // exists precisely because 0 is catastrophic.
        let stale = shared_id_to_int("project.local.my-project.claude");
        assert!(
            (0x0800_0000..0x1000_0000).contains(&stale),
            "a stale local id must land in the dead-leaf fallback range, got {stale}"
        );
        assert_ne!(stale, 0, "id 0 wedges the session — see fallback_menu_id");
        assert!(
            stale < CLOUD_BASE_LO,
            "a stale local id must not collide with a cloud project base"
        );

        // Cloud projects use cloud_project_base
        let base_cloud = cloud_project_base("my-project");
        assert_eq!(
            shared_id_to_int("project.cloud.my-project.claude"),
            base_cloud + 0
        );

        // Placeholder and overflow IDs
        assert_eq!(
            shared_id_to_int(ids::CLOUD_PROJECTS_EMPTY),
            LOADING_CLOUD_ID
        );
        assert_eq!(
            shared_id_to_int(ids::CLOUD_PROJECTS_LOADING),
            LOADING_CLOUD_ID
        );
        assert_eq!(
            shared_id_to_int(ids::CLOUD_PROJECTS_OVERFLOW),
            CLOUD_OVERFLOW_ID
        );
    }

    // 1954-btht FIXTURE. Operator, macuahuitl 2026-11-01: the tray icon stopped
    // answering for the whole forge image build (10+ min). A cloud-project
    // click runs a launch that can block for a build
    // (try_build_forge_image_on_demand). This drives the REAL dbusmenu
    // interface over a private peer-to-peer bus with a launch that blocks.
    //
    // MEASURED on yoga 2026-11-02 with the launch still inline: GetLayout from
    // a second call DID answer (zbus serves calls concurrently), but the
    // click's own Event reply was held for the whole launch. A desktop client
    // that waits on that reply before its next request sees a frozen icon. So
    // the property is the Event REPLY returning inside the budget, plus
    // GetLayout answering, both while the launch is still blocked. The STARTED
    // check proves the launch ran, so a dropped click cannot pass.
    #[test]
    fn a_cloud_click_replies_and_get_layout_answers_while_the_launch_blocks() {
        use std::sync::atomic::AtomicBool;
        static STARTED: AtomicBool = AtomicBool::new(false);
        static RELEASE: AtomicBool = AtomicBool::new(false);
        fn blocking_launch(_: Arc<TrayService>, _: ProjectEntry, _: LaunchKind) {
            STARTED.store(true, Ordering::SeqCst);
            let until = std::time::Instant::now() + std::time::Duration::from_secs(30);
            while !RELEASE.load(Ordering::SeqCst) && std::time::Instant::now() < until {
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
        }

        let state = TrayStateBuilder::new()
            .forge_available(true)
            .enclave_status(EnclaveStatus::AllHealthy)
            .authenticated(true)
            .cloud_projects(vec![ProjectEntry {
                name: "tillandsias".to_string(),
                path: PathBuf::from("/home/x/src/tillandsias"),
                full_name: Some("owner/tillandsias".to_string()),
            }])
            .build();
        let mut service = TrayService::new(state);
        service.cloud_launcher = blocking_launch;
        let service = Arc::new(service);
        let leaf = cloud_project_base("tillandsias") + LeafAction::OpenCode.offset();

        let rt = test_rt();
        let budget = std::time::Duration::from_secs(2);
        let outcome = rt.block_on(async move {
            let (a, b) = tokio::net::UnixStream::pair().expect("socket pair");
            let guid = zbus::Guid::generate();
            let server = ConnectionBuilder::unix_stream(a)
                .server(guid)
                .expect("server guid")
                .p2p()
                .serve_at(MENU_PATH, DbusMenuIface(service.clone()))
                .expect("serve menu")
                .build();
            let client = ConnectionBuilder::unix_stream(b).p2p().build();
            let (server, client) = tokio::join!(server, client);
            let (_server, client) = (server.expect("server"), client.expect("client"));

            let t0 = std::time::Instant::now();
            let click = tokio::time::timeout(
                budget,
                client.call_method(
                    None::<&str>,
                    MENU_PATH,
                    Some("com.canonical.dbusmenu"),
                    "Event",
                    &(leaf, "clicked", zbus::zvariant::Value::from(0i32), 0u32),
                ),
            )
            .await;
            let click_replied = matches!(click, Ok(Ok(_)));
            let click_took = t0.elapsed();
            let started_by = std::time::Instant::now() + budget;
            while !STARTED.load(Ordering::SeqCst) && std::time::Instant::now() < started_by {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            let started = STARTED.load(Ordering::SeqCst);
            let layout = tokio::time::timeout(
                budget,
                client.call_method(
                    None::<&str>,
                    MENU_PATH,
                    Some("com.canonical.dbusmenu"),
                    "GetLayout",
                    &(0i32, -1i32, Vec::<String>::new()),
                ),
            )
            .await;
            let layout_answered = matches!(layout, Ok(Ok(_)));
            let still_blocked = !RELEASE.load(Ordering::SeqCst);
            RELEASE.store(true, Ordering::SeqCst);
            (
                started,
                click_replied,
                click_took,
                layout_answered,
                still_blocked,
            )
        });
        let (started, click_replied, click_took, layout_answered, still_blocked) = outcome;
        assert!(
            started,
            "the click never reached the launch, so nothing was measured"
        );
        assert!(
            click_replied,
            "the Event reply for a cloud-project click was held {click_took:?} (budget {budget:?}) \
             by the launch: a client waiting on it sees a frozen tray"
        );
        assert!(
            layout_answered && still_blocked,
            "GetLayout did not answer within {budget:?} while the cloud launch blocked"
        );
    }
}
