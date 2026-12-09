//! Linux host end of the forge -> host Lemonade relay (order 2609-kncz,
//! `linux-host-lemonade-relay` task 2.2).
//!
//! The Windows lane with the hop across the VM removed. In host mode (the
//! opt-in plus a loopback `/health` answer, [`crate::lemonade_host`]) the
//! long-lived headless service:
//!
//! 1. resolves the upstream ONCE as `localhost:13305`, keeping only a loopback
//!    answer ([`host_relay_config`]);
//! 2. on every forge `start` event mints a lane credential IN THIS PROCESS
//!    (memory only, never written, never sent) and binds that forge's unix
//!    socket under `$XDG_RUNTIME_DIR/tillandsias/lemonade/<forge>/` (0700);
//! 3. starts the same socat forwarder the VM guest uses
//!    ([`crate::lemonade_lane::build_forwarder_args`]) in the forge's own netns;
//! 4. on each accepted connection writes the `LRLY1 <lane> <hex>` preamble
//!    in-process and hands the stream to the shared core
//!    ([`tillandsias_lemonade_relay::Relay`]), which checks it in constant time
//!    and applies every route, model, header and cap rule (ruling (b) routes
//!    are a named 403 before any upstream byte).
//!
//! @trace order:2609-kncz, order:2456-lrly

// The pure half is exercised by tests on every build; only the Linux
// host-services runtime calls it in production.
#![cfg_attr(
    not(all(
        target_os = "linux",
        feature = "host-services",
        not(feature = "listen-vsock")
    )),
    allow(dead_code)
)]

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tillandsias_lemonade_relay::{
    ChatGuard, ChatPolicy, LaneRegistry, Relay, RelayConfig, UpstreamCatalog, embed,
    resolve_loopback_upstream,
};
use tokio::io::{AsyncRead, AsyncWrite};

/// The host Lemonade, by name. Never a numeric address (pretty-addresses rule).
pub(crate) const UPSTREAM_SPEC: &str = "localhost:13305";

/// The relay config for `spec`: the first loopback answer, or a refusal.
pub(crate) fn config_for(spec: &str) -> Result<RelayConfig, String> {
    RelayConfig::with_upstream(resolve_loopback_upstream(spec)?)
}

/// The Linux host relay config: `localhost:13305`, loopback-only.
pub(crate) fn host_relay_config() -> Result<RelayConfig, String> {
    config_for(UPSTREAM_SPEC)
}

/// The shared core over `lanes`, with Lemonade's own model list as catalog,
/// the embed guard (2560-erpl) and the chat guard (2683-g4e6) on the same
/// resolved loopback upstream. The chat policy is this host's role-map profile.
pub(crate) fn build_relay(config: RelayConfig, lanes: Arc<LaneRegistry>) -> Result<Relay, String> {
    let profile = crate::host_profile::host_side_profile();
    let (policy, why) = chat_policy_from(ROLE_MAP_JSON, &profile);
    tracing::info!(%profile, roles = policy.roles.len(), ctx = ?policy.ctx_size, fat = ?policy.fat, %why, "lemonade host relay: chat policy");
    build_relay_with(config, lanes, policy)
}

/// [`build_relay`] with an explicit chat policy (tests pass a fixture one).
pub(crate) fn build_relay_with(
    config: RelayConfig,
    lanes: Arc<LaneRegistry>,
    policy: ChatPolicy,
) -> Result<Relay, String> {
    let up = config.upstream;
    let embed = Arc::new(embed::HttpEmbedAdmin::at(up)?);
    let catalog = Arc::new(UpstreamCatalog {
        upstream: up,
        connect_timeout: config.connect_timeout,
        read_timeout: Duration::from_secs(30),
    });
    let chat = Arc::new(ChatGuard::new(
        Arc::new(embed::HttpEmbedAdmin::at(up)?),
        policy,
    ));
    let relay = Relay::new(config, lanes, catalog)
        .with_embed_guard(embed.clone())
        .with_chat_guard(chat);
    #[cfg(feature = "host-services")]
    let relay = relay.with_load_admission(Arc::new(admission::HostAdmission {
        admin: embed,
        state: crate::load_admission::host(),
    }));
    Ok(relay)
}

/// The role map, embedded as data (the same file the role preload reads).
pub(crate) const ROLE_MAP_JSON: &str =
    include_str!("../../../images/default/local-models-roles.json");

/// The chat guard's policy from one role-map profile (order 2683-g4e6):
/// roles = its `preload` plus every model its `roles` lists; ctx = its
/// `chat_ctx_size` (None if absent); fat = its `fat` list (empty if absent).
/// An unreadable map or a missing profile gives an empty role set, so the
/// guard loads nothing (resident models are still served). Returns the policy
/// and a note on where it came from.
pub(crate) fn chat_policy_from(role_map: &str, profile: &str) -> (ChatPolicy, String) {
    use std::collections::BTreeSet;
    let strings = |v: Option<&serde_json::Value>| -> BTreeSet<String> {
        v.and_then(|a| a.as_array())
            .into_iter()
            .flatten()
            .filter_map(|m| m.as_str().map(str::to_string))
            .collect()
    };
    let map = serde_json::from_str::<serde_json::Value>(role_map).ok();
    let Some(p) = map
        .as_ref()
        .and_then(|v| v.pointer(&format!("/profiles/{profile}")))
    else {
        return (
            ChatPolicy::from_profile(BTreeSet::new(), None, BTreeSet::new()),
            format!("no role map profile {profile}: no roles, nothing is loaded"),
        );
    };
    let mut roles = strings(p.get("preload"));
    if let Some(r) = p.get("roles").and_then(|r| r.as_object()) {
        for list in r.values() {
            roles.extend(strings(Some(list)));
        }
    }
    let ctx = p
        .get("chat_ctx_size")
        .and_then(|c| c.as_u64())
        .and_then(|n| u32::try_from(n).ok());
    let fat = strings(p.get("fat"));
    (
        ChatPolicy::from_profile(roles, ctx, fat),
        format!("role map profile {profile}"),
    )
}

/// Task 3.1: "busy, try again" for an unresident model, from
/// [`crate::load_admission`] and Lemonade's residents read now (no poll).
#[cfg(feature = "host-services")]
pub(crate) mod admission {
    use super::*;
    use crate::load_admission::{Admission, Advice, Slot};
    use tillandsias_lemonade_relay::embed::EmbedAdmin;
    use tillandsias_lemonade_relay::{BoxFuture, LoadAdmission, LoadBusy};

    pub(crate) struct HostAdmission {
        pub(crate) admin: Arc<embed::HttpEmbedAdmin>,
        pub(crate) state: &'static Mutex<Admission>,
    }

    /// The Lemonade pool type a route loads into; `None` is not admitted here.
    pub(crate) fn kind_for(route: &str) -> Option<&'static str> {
        match route {
            "/api/v1/chat/completions" | "/api/v1/completions" => Some("llm"),
            "/api/v1/embeddings" => Some("embedding"),
            "/api/v1/reranking" => Some("reranking"),
            _ => None,
        }
    }

    /// Pure: the admission answer for `model` given a `/health` body.
    pub(crate) fn advise_from_health(
        state: &mut Admission,
        lane: &str,
        model: &str,
        kind: &str,
        health: &str,
        now: std::time::Instant,
    ) -> Option<LoadBusy> {
        let resident = crate::gpu_queue::parse_lemonade_health(health)?;
        if resident.iter().any(|r| r.name == model) {
            return None;
        }
        let pool = resident
            .iter()
            .find(|r| r.kind == kind)
            .map(|r| r.slot_pool.clone())
            .unwrap_or_else(|| format!("standard/{kind}"));
        let max = crate::load_admission::pool_max(health, kind).unwrap_or(1);
        let slots: Vec<Slot> = resident
            .iter()
            .map(|r| Slot {
                name: r.name.clone(),
                pool: r.slot_pool.clone(),
                busy: r.busy,
            })
            .collect();
        match state.advise(lane, model, &pool, max, &slots, now) {
            Advice::Admit { .. } => None,
            Advice::Busy {
                reason,
                retry_after,
            } => Some(LoadBusy {
                reason: reason.to_string(),
                retry_after_secs: retry_after.as_secs().max(1),
            }),
        }
    }

    impl LoadAdmission for HostAdmission {
        fn check<'a>(
            &'a self,
            lane: &'a str,
            route: &'a str,
            model: &'a str,
        ) -> BoxFuture<'a, Option<LoadBusy>> {
            Box::pin(async move {
                let kind = kind_for(route)?;
                // Could not ask is not busy: forward, and Lemonade answers.
                let health = match self.admin.health_raw().await {
                    Ok(h) => h,
                    Err(e) => {
                        tracing::warn!(error = %e, "lemonade relay: /health unavailable; admitting");
                        return None;
                    }
                };
                let health = String::from_utf8_lossy(&health);
                let mut state = self.state.lock().unwrap_or_else(|p| p.into_inner());
                advise_from_health(
                    &mut state,
                    lane,
                    model,
                    kind,
                    &health,
                    std::time::Instant::now(),
                )
            })
        }
    }
}

/// Lane credentials minted and kept in this process. The core's registry is
/// refreshed from this table on every change; nothing here is ever written
/// to disk or sent anywhere.
#[derive(Default)]
pub(crate) struct HostLanes {
    registry: Arc<LaneRegistry>,
    tokens: Mutex<HashMap<String, [u8; 32]>>,
}

impl HostLanes {
    pub(crate) fn registry(&self) -> Arc<LaneRegistry> {
        self.registry.clone()
    }

    /// Mint (or rotate, on a relaunch) the forge's credential.
    pub(crate) fn arm(&self, lane: &str) -> [u8; 32] {
        let mut token = [0u8; 32];
        getrandom::fill(&mut token).expect("lemonade lane: the OS random source is available");
        let mut tokens = self.tokens.lock().unwrap_or_else(|p| p.into_inner());
        tokens.insert(lane.to_string(), token);
        self.registry
            .replace_all(tokens.iter().map(|(l, t)| (l.clone(), *t)).collect());
        token
    }

    /// Forget a lane (forge stopped): it stops verifying at once.
    pub(crate) fn disarm(&self, lane: &str) {
        let mut tokens = self.tokens.lock().unwrap_or_else(|p| p.into_inner());
        tokens.remove(lane);
        self.registry
            .replace_all(tokens.iter().map(|(l, t)| (l.clone(), *t)).collect());
    }

    pub(crate) fn token(&self, lane: &str) -> Option<[u8; 32]> {
        self.tokens
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .get(lane)
            .copied()
    }
}

/// Serve one forge connection: attach the lane's CURRENT credential in-process,
/// then the core does the rest. A revoked lane's connection is dropped unread.
pub(crate) async fn serve_forge_stream<S>(relay: &Relay, lanes: &HostLanes, lane: &str, stream: S)
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let Some(token) = lanes.token(lane) else {
        return;
    };
    let preamble = crate::lemonade_lane::preamble(lane, &token);
    relay
        .serve_connection(crate::lemonade_lane::with_preamble(preamble, stream))
        .await;
}

/// Accept on one forge's lane socket until the listener is dropped or aborted.
#[cfg(unix)]
pub(crate) async fn accept_lane(
    relay: Arc<Relay>,
    lanes: Arc<HostLanes>,
    lane: String,
    listener: tokio::net::UnixListener,
) {
    while let Ok((stream, _)) = listener.accept().await {
        let (relay, lanes, lane) = (relay.clone(), lanes.clone(), lane.clone());
        tokio::spawn(async move {
            serve_forge_stream(&relay, &lanes, &lane, stream).await;
        });
    }
}

/// Where host lane sockets live: the user's runtime dir, never a system path
/// the tray cannot write. `None` without a runtime dir (refused, logged).
pub(crate) fn host_lane_root(xdg_runtime_dir: Option<String>) -> Option<PathBuf> {
    crate::nonempty_runtime_dir(xdg_runtime_dir).map(|d| d.join("tillandsias/lemonade"))
}

/// 2713-injn: one host-mode observation for an armed relay. True exactly when
/// the relay must disarm now (it is armed and host mode is off); it then
/// clears `armed` and calls `refresh` (a CAP rewrite request) once. Off again
/// while already disarmed, or on, does nothing.
#[cfg_attr(
    any(
        not(target_os = "linux"),
        not(feature = "host-services"),
        feature = "listen-vsock"
    ),
    allow(dead_code)
)]
pub(crate) fn disarm_on_host_mode_off(
    armed: &mut bool,
    mode: &crate::lemonade_host::HostMode,
    refresh: impl FnOnce(),
) -> bool {
    if *armed && matches!(mode, crate::lemonade_host::HostMode::Off(_)) {
        *armed = false;
        refresh();
        true
    } else {
        false
    }
}

/// 2713-injn: wait, on host-mode change EVENTS only, until an armed relay
/// must disarm. Event-driven by rule (2026-10-28: no polling faster than
/// minutes): there is no timer here. The events come from
/// lemonade_host::decide_host_mode_cached, which publishes every state change
/// (the same change that calls capability::request_refresh); the decision is
/// re-made whenever the gpu queue asks and on the CAP watcher's
/// capability::REFRESH_TICK (300 s). Returns why host mode went off, or
/// `None` when the event source is gone.
#[cfg_attr(
    any(
        not(target_os = "linux"),
        not(feature = "host-services"),
        feature = "listen-vsock"
    ),
    allow(dead_code)
)]
pub(crate) async fn wait_for_disarm(
    events: &mut tokio::sync::watch::Receiver<Option<crate::lemonade_host::HostMode>>,
    armed: &mut bool,
    refresh: impl Fn(),
) -> Option<String> {
    loop {
        events.changed().await.ok()?;
        let mode = events.borrow_and_update().clone();
        if let Some(mode) = mode
            && disarm_on_host_mode_off(armed, &mode, &refresh)
        {
            return Some(match mode {
                crate::lemonade_host::HostMode::Off(why) => why,
                crate::lemonade_host::HostMode::On(_) => String::new(),
            });
        }
    }
}

/// 2713-injn: wait, on events only, until host mode is on again (re-arm).
/// False when the event source is gone.
#[cfg_attr(
    any(
        not(target_os = "linux"),
        not(feature = "host-services"),
        feature = "listen-vsock"
    ),
    allow(dead_code)
)]
pub(crate) async fn wait_for_host_mode_on(
    events: &mut tokio::sync::watch::Receiver<Option<crate::lemonade_host::HostMode>>,
) -> bool {
    loop {
        if events.changed().await.is_err() {
            return false;
        }
        if matches!(
            *events.borrow_and_update(),
            Some(crate::lemonade_host::HostMode::On(_))
        ) {
            return true;
        }
    }
}

#[cfg(all(
    target_os = "linux",
    feature = "host-services",
    not(feature = "listen-vsock")
))]
pub(crate) use runtime::run_if_host_mode;

#[cfg(all(
    target_os = "linux",
    feature = "host-services",
    not(feature = "listen-vsock")
))]
mod runtime {
    use super::*;
    use crate::lemonade_lane::{
        LaneEvent, build_forwarder_args, classify_event, event_action_and_name, forwarder_name,
    };
    use tokio::io::AsyncBufReadExt;

    struct HostRelay {
        relay: Arc<Relay>,
        lanes: Arc<HostLanes>,
        root: PathBuf,
        tasks: Mutex<HashMap<String, tokio::task::JoinHandle<()>>>,
    }

    /// Run the host relay for this service's life, when host mode is on.
    pub(crate) async fn run_if_host_mode() {
        let mode = tokio::task::spawn_blocking(crate::lemonade_host::current_host_mode)
            .await
            .unwrap_or_else(|e| crate::lemonade_host::HostMode::Off(e.to_string()));
        if let crate::lemonade_host::HostMode::Off(why) = mode {
            tracing::debug!(%why, "lemonade host relay: not in host mode");
            return;
        }
        let config = match host_relay_config() {
            Ok(c) => c,
            Err(e) => {
                eprintln!("[tillandsias] lemonade host relay NOT started: {e}");
                return;
            }
        };
        let Some(root) = host_lane_root(std::env::var("XDG_RUNTIME_DIR").ok()) else {
            eprintln!(
                "[tillandsias] lemonade host relay NOT started: refused:lemonade-relay:no-runtime-dir"
            );
            return;
        };
        let lanes = Arc::new(HostLanes::default());
        let relay = match build_relay(config, lanes.registry()) {
            Ok(r) => r,
            Err(e) => {
                eprintln!("[tillandsias] lemonade host relay NOT started: {e}");
                return;
            }
        };
        let host = Arc::new(HostRelay {
            relay: Arc::new(relay),
            lanes,
            root,
            tasks: Mutex::new(HashMap::new()),
        });
        // 2713-injn: host-mode change events, subscribed before arming so a
        // change during arming is not missed.
        let mut events = crate::lemonade_host::host_mode_events();
        loop {
            eprintln!("[tillandsias] lemonade host relay armed: upstream {UPSTREAM_SPEC}");
            // 2694-wkz5: the relay arming is a CAP-relevant change.
            crate::capability::request_refresh();
            let Some(why) = host.serve_until_host_mode_off(&mut events).await else {
                return;
            };
            // 2713-injn: host mode went off. Tear every lane down; the
            // disarm already asked for a CAP rewrite (once).
            host.disarm_all().await;
            eprintln!(
                "[tillandsias] lemonade host relay disarmed: host mode off ({why}); \
                 it re-arms when Lemonade answers again"
            );
            if !wait_for_host_mode_on(&mut events).await {
                return;
            }
        }
    }

    impl HostRelay {
        /// Arm lanes for running forges and follow podman events until host
        /// mode turns off (2713-injn), on host-mode change events with no
        /// timer. Returns why it went off (None: event source gone). Without
        /// a podman event stream it still watches host mode.
        async fn serve_until_host_mode_off(
            &self,
            events: &mut tokio::sync::watch::Receiver<Option<crate::lemonade_host::HostMode>>,
        ) -> Option<String> {
            let mut ps = tillandsias_podman::podman_cmd();
            ps.args(["ps", "--format", "{{.Names}}"]);
            if let Ok(out) = ps.output().await {
                for name in String::from_utf8_lossy(&out.stdout).lines() {
                    self.on_event("start", name.trim()).await;
                }
            }
            let mut ev = tillandsias_podman::podman_cmd();
            ev.args(["events", "--format", "json", "--filter", "type=container"]);
            ev.stdout(std::process::Stdio::piped());
            ev.kill_on_drop(true);
            let mut child = ev.spawn().ok();
            if child.is_none() {
                eprintln!("[tillandsias] lemonade host relay: podman events unavailable");
            }
            let mut lines = child
                .as_mut()
                .and_then(|c| c.stdout.take())
                .map(|out| tokio::io::BufReader::new(out).lines());
            let mut armed = true;
            loop {
                tokio::select! {
                    line = async {
                        match lines.as_mut() {
                            Some(l) => l.next_line().await,
                            None => std::future::pending().await,
                        }
                    } => {
                        match line {
                            Ok(Some(line)) => {
                                let Ok(v) = serde_json::from_str::<serde_json::Value>(&line) else {
                                    continue;
                                };
                                if let Some((action, name)) = event_action_and_name(&v) {
                                    self.on_event(action, name).await;
                                }
                            }
                            _ => lines = None,
                        }
                    }
                    why = wait_for_disarm(events, &mut armed, crate::capability::request_refresh) => {
                        return why;
                    }
                }
            }
        }

        /// Disarm every lane this relay armed.
        async fn disarm_all(&self) {
            let forges: Vec<String> = self
                .tasks
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .keys()
                .cloned()
                .collect();
            for forge in forges {
                self.disarm(&forge).await;
            }
        }

        async fn on_event(&self, action: &str, name: &str) {
            match classify_event(action, name, true) {
                LaneEvent::Arm => self.arm(name).await,
                LaneEvent::Disarm => self.disarm(name).await,
                LaneEvent::Ignore => {}
                LaneEvent::Refuse(why) => {
                    eprintln!("[tillandsias] lemonade lane NOT armed for forge {name}: {why}")
                }
            }
        }

        async fn arm(&self, forge: &str) {
            use std::os::unix::fs::PermissionsExt;
            self.lanes.arm(forge);
            if let Some(old) = self
                .tasks
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .remove(forge)
            {
                old.abort();
            }
            let dir = self.root.join(forge);
            let sock = dir.join("relay.sock");
            let bound = std::fs::create_dir_all(&dir)
                .and_then(|()| {
                    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))
                })
                .and_then(|()| {
                    let _ = std::fs::remove_file(&sock);
                    tokio::net::UnixListener::bind(&sock)
                });
            let listener = match bound {
                Ok(l) => l,
                Err(e) => {
                    eprintln!("[tillandsias] lemonade lane {forge}: cannot bind its socket: {e}");
                    self.lanes.disarm(forge);
                    return;
                }
            };
            let task = tokio::spawn(accept_lane(
                self.relay.clone(),
                self.lanes.clone(),
                forge.to_string(),
                listener,
            ));
            self.tasks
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
                    "[tillandsias] lemonade host lane armed for {forge}: its own loopback, \
                     credential minted in-process"
                ),
                Err(e) => eprintln!("[tillandsias] lemonade forwarder for {forge} failed: {e}"),
            }
        }

        async fn disarm(&self, forge: &str) {
            self.lanes.disarm(forge);
            if let Some(t) = self
                .tasks
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .remove(forge)
            {
                t.abort();
            }
            let _ = std::fs::remove_dir_all(self.root.join(forge));
            let _ = tillandsias_podman::PodmanClient::new()
                .remove_container(&forwarder_name(forge))
                .await;
        }
    }
}

#[cfg(test)]
#[path = "linux_relay_tests.rs"]
mod tests;
