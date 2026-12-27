//! The forge -> host Lemonade relay on macOS (order 2714-v64k, under 391 beside
//! 2709-rphq). Same design as the Windows tray (2456-lrly) and the Linux host
//! relay (2609-kncz): the platform-neutral core is `tillandsias-lemonade-relay`;
//! this module keeps only the macOS half, which is the VZ vsock in place of
//! hvsocket.
//!
//! - ON WHEN LEMONADE ANSWERS (operator, 2026-12-20): with
//!   `TILLANDSIAS_LEMONADE_RELAY` unset the relay runs when this Mac's Lemonade
//!   answers on loopback. `TILLANDSIAS_LEMONADE_RELAY=0` always turns it off:
//!   the tray then never dials, so the guest never arms a lane.
//! - On every guest Ready the tray asks the guest for its lanes and boot id
//!   (`LemonadeLanesRequest` over a fresh authenticated control-wire stream),
//!   then (re)arms the dialer, which keeps parked connections to the guest's
//!   relay port (`LEMONADE_RELAY_VSOCK_PORT`) and serves each one against host
//!   Lemonade on loopback.
//! - The forge never sees the host: it talks to the guest's per-forge
//!   forwarder, and every connection carries a lane credential the core checks
//!   (routes, models, caps; /load and /unload are a named refusal).
//! - Guards: the embed guard (2560-erpl) and the chat guard (2683-g4e6, fat
//!   models one at a time) over host Lemonade, with the chat policy taken from
//!   this host's role-map profile (`macos`, or `macos-large` at 48 GB and up,
//!   or an explicit `OPENCODE_ROUTER_HOST_PROFILE`).
//!
//! @trace order:2714-v64k, order:2709-rphq, order:2456-lrly, order:2609-kncz, order:2683-g4e6

use std::io;
use std::sync::Arc;
use std::time::Duration;

pub use tillandsias_lemonade_relay::*;

/// The role map, embedded as data (the same file the guest's router reads).
pub(crate) const ROLE_MAP_JSON: &str =
    include_str!("../../../images/default/local-models-roles.json");

/// Unified memory (GiB) from which a Mac takes `macos-large`; the same bound
/// as the headless selector (`host_profile::MACOS_LARGE_MIN_GB`).
pub(crate) const MACOS_LARGE_MIN_GB: f64 = 48.0;

/// The role-map profile for this Mac: an explicit, non-blank
/// `OPENCODE_ROUTER_HOST_PROFILE` wins; else by unified memory, the small
/// profile when the size is unknown (the one that cannot over-commit).
pub(crate) fn profile_for(explicit: Option<&str>, ram_gb: Option<f64>) -> String {
    if let Some(p) = explicit.map(str::trim).filter(|p| !p.is_empty()) {
        return p.to_string();
    }
    if ram_gb.is_some_and(|g| g >= MACOS_LARGE_MIN_GB) {
        "macos-large".to_string()
    } else {
        "macos".to_string()
    }
}

/// 2764-kezp (a), operator-approved 2026-12-20: whether the relay runs. An
/// explicit off (`0`, `off`, `false`, `no`) ALWAYS wins; an explicit on runs
/// it; otherwise (unset, empty, anything else) it runs exactly when this
/// Mac's Lemonade answers on its loopback port. Replaces the #1747 dark
/// default on macOS only; `opted_in_from` (Windows, Linux host) is unchanged.
pub(crate) fn mac_relay_enabled(flag: Option<&str>, lemonade_answers: bool) -> bool {
    match flag.map(|v| v.trim().to_ascii_lowercase()).as_deref() {
        Some("0" | "off" | "false" | "no") => false,
        Some("1" | "on" | "true" | "yes") => true,
        _ => lemonade_answers,
    }
}

/// ORDER 2764-kezp: why this Mac's Lemonade is not relayed, for the guest to
/// hand its forges as `TILLANDSIAS_LEMONADE_UNAVAILABLE`. Something answering
/// on Lemonade's loopback port means only the relay is off; otherwise an
/// installed-looking Lemonade is not running, and none found is not installed.
pub(crate) fn host_reason_for(answers: bool, installed: bool) -> &'static str {
    if answers {
        "relay-off"
    } else if installed {
        "lemonade-not-running"
    } else {
        "lemonade-not-installed"
    }
}

/// Whether Lemonade looks installed: a `lemonade-server` or `lemonade` binary
/// in a `PATH` directory, or an app bundle in `/Applications` whose name
/// starts with "Lemonade". A file-system look, nothing is spawned. It is a
/// heuristic: an install elsewhere reads as not installed, whose remedy
/// (install it) is then wrong only for an operator who already knows better.
pub(crate) fn lemonade_installed_in(
    path_var: Option<&str>,
    applications: &std::path::Path,
) -> bool {
    let on_path = path_var.is_some_and(|p| {
        std::env::split_paths(p).any(|d| {
            ["lemonade-server", "lemonade"]
                .iter()
                .any(|b| d.join(b).is_file())
        })
    });
    on_path
        || std::fs::read_dir(applications).is_ok_and(|entries| {
            entries.flatten().any(|e| {
                let n = e.file_name().to_string_lossy().to_ascii_lowercase();
                n.starts_with("lemonade") && n.ends_with(".app")
            })
        })
}

/// The chat guard's policy for `profile`, carrying the profile's name: the relay
/// reports it in the forge's `/health`, which is how a forge learns it is on a
/// Mac (2685-jycj). Without it the forge assumed `windows` and asked for models
/// this host refuses.
pub(crate) fn chat_policy_for(profile: &str) -> (ChatPolicy, String) {
    let (mut policy, why) = chat::chat_policy_from(ROLE_MAP_JSON, profile);
    policy.profile = Some(profile.to_string());
    (policy, why)
}

#[cfg(target_os = "macos")]
fn host_ram_gb() -> Option<f64> {
    // Absolute stock path: the tray spawns only stock-macOS binaries by full
    // path (litmus:macos-stock-binaries-only), never through PATH.
    let out = std::process::Command::new("/usr/sbin/sysctl")
        .args(["-n", "hw.memsize"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    String::from_utf8_lossy(&out.stdout)
        .trim()
        .parse::<u64>()
        .ok()
        .filter(|b| *b > 0)
        .map(|b| b as f64 / (1024.0 * 1024.0 * 1024.0))
}

#[cfg(target_os = "macos")]
pub(crate) mod vz {
    use super::*;
    use tillandsias_control_wire::transport::{
        CONTROL_WIRE_VSOCK_PORT, LEMONADE_RELAY_VSOCK_PORT, Transport,
    };
    use tillandsias_control_wire::{ControlEnvelope, ControlMessage, WIRE_VERSION};
    use tillandsias_vm_layer::vz::VzRuntime;

    const DIAL_TIMEOUT: Duration = Duration::from_secs(5);

    /// The guest's lanes, asked over a fresh authenticated control-wire
    /// connection (the same open and handshake as every tray request).
    pub(crate) struct ControlWireLanes {
        pub(crate) vz: Arc<VzRuntime>,
    }

    impl LaneSource for ControlWireLanes {
        fn fetch(&self) -> BoxFuture<'_, io::Result<LaneSnapshot>> {
            Box::pin(async move {
                let stream = crate::action_host::open_control_wire_stream(
                    &self.vz,
                    CONTROL_WIRE_VSOCK_PORT,
                    DIAL_TIMEOUT,
                )
                .await
                .map_err(io::Error::other)?;
                let mut client = tillandsias_host_shell::vsock_client::Client::from_stream(
                    Box::new(stream),
                    Transport::Vsock {
                        cid: crate::action_host::TILLANDSIAS_GUEST_CID,
                        port: CONTROL_WIRE_VSOCK_PORT,
                    },
                );
                client
                    .handshake()
                    .await
                    .map_err(|e| io::Error::other(format!("handshake: {e}")))?;
                let seq = client.allocate_seq();
                let reply = client
                    .request(&ControlEnvelope {
                        wire_version: WIRE_VERSION,
                        seq,
                        body: ControlMessage::LemonadeLanesRequest { seq },
                    })
                    .await
                    .map_err(|e| io::Error::other(format!("LemonadeLanesRequest: {e}")))?;
                match reply.body {
                    ControlMessage::LemonadeLanesReply { boot_id, lanes, .. } => Ok(LaneSnapshot {
                        boot_id,
                        lanes: lanes
                            .into_iter()
                            .filter_map(|l| lane_token(&l.token_hex).map(|t| (l.lane, t)))
                            .collect(),
                    }),
                    other => Err(io::Error::other(format!(
                        "expected LemonadeLanesReply, got {}",
                        other.kind()
                    ))),
                }
            })
        }
    }

    static RELAY: std::sync::OnceLock<Arc<Relay>> = std::sync::OnceLock::new();
    static DIALER: std::sync::OnceLock<Dialer> = std::sync::OnceLock::new();

    /// The relay, built once: host Lemonade on loopback as upstream and
    /// catalog, the embed and chat guards on the same upstream, and the chat
    /// policy from this Mac's profile. An unusable upstream or role map is an
    /// error the caller logs; nothing is dialed then.
    fn relay(vz: &Arc<VzRuntime>) -> Result<Arc<Relay>, String> {
        if let Some(r) = RELAY.get() {
            return Ok(r.clone());
        }
        let config = RelayConfig::tray_default();
        let up = config.upstream;
        let profile = profile_for(
            std::env::var("OPENCODE_ROUTER_HOST_PROFILE")
                .ok()
                .as_deref(),
            host_ram_gb(),
        );
        let (policy, why) = super::chat_policy_for(&profile);
        tracing::info!(%profile, roles = policy.roles.len(), ctx = ?policy.ctx_size, %why, "lemonade relay: chat policy");
        let catalog = Arc::new(UpstreamCatalog {
            upstream: up,
            connect_timeout: config.connect_timeout,
            read_timeout: Duration::from_secs(30),
        });
        let built = Arc::new(
            Relay::new(config, Arc::new(LaneRegistry::default()), catalog)
                .with_lane_source(Arc::new(ControlWireLanes { vz: vz.clone() }))
                .with_embed_guard(Arc::new(embed::HttpEmbedAdmin::at(up)?))
                .with_chat_guard(Arc::new(ChatGuard::new(
                    Arc::new(embed::HttpEmbedAdmin::at(up)?),
                    policy,
                ))),
        );
        Ok(RELAY.get_or_init(|| built).clone())
    }

    /// ORDER 2764-kezp: probe this Mac's Lemonade (a loopback connect, no
    /// request sent) and send the guest `LemonadeHostState`.
    async fn lemonade_answers() -> bool {
        tokio::time::timeout(
            Duration::from_secs(1),
            tokio::net::TcpStream::connect(RelayConfig::tray_default().upstream),
        )
        .await
        .is_ok_and(|r| r.is_ok())
    }

    async fn report_host_state(vz: Arc<VzRuntime>, answers: bool) -> io::Result<()> {
        let installed = answers
            || super::lemonade_installed_in(
                std::env::var("PATH").ok().as_deref(),
                std::path::Path::new("/Applications"),
            );
        let reason = super::host_reason_for(answers, installed);
        let stream = crate::action_host::open_control_wire_stream(
            &vz,
            CONTROL_WIRE_VSOCK_PORT,
            DIAL_TIMEOUT,
        )
        .await
        .map_err(io::Error::other)?;
        let mut client = tillandsias_host_shell::vsock_client::Client::from_stream(
            Box::new(stream),
            Transport::Vsock {
                cid: crate::action_host::TILLANDSIAS_GUEST_CID,
                port: CONTROL_WIRE_VSOCK_PORT,
            },
        );
        client
            .handshake()
            .await
            .map_err(|e| io::Error::other(format!("handshake: {e}")))?;
        let seq = client.allocate_seq();
        client
            .request(&ControlEnvelope {
                wire_version: WIRE_VERSION,
                seq,
                body: ControlMessage::LemonadeHostState {
                    seq,
                    reason: reason.to_string(),
                },
            })
            .await
            .map_err(|e| io::Error::other(format!("LemonadeHostState: {e}")))?;
        tracing::info!(%reason, "lemonade relay off: told the guest why");
        Ok(())
    }

    /// Fetch the guest's lanes and boot id, then (re)arm the dialer for that
    /// boot. Called on every guest Ready transition, which is how a VM restart
    /// reaches the tray. The on/off gate precedes everything else.
    pub(crate) async fn announce(vz: Arc<VzRuntime>) -> io::Result<()> {
        let answers = lemonade_answers().await;
        let flag = std::env::var("TILLANDSIAS_LEMONADE_RELAY").ok();
        if !super::mac_relay_enabled(flag.as_deref(), answers) {
            // 2764-kezp: off, but never silent. Tell the guest why, so a
            // forge's embed refusal names this host's real state.
            return report_host_state(vz, answers).await;
        }
        let relay = relay(&vz).map_err(io::Error::other)?;
        let snap = ControlWireLanes { vz: vz.clone() }.fetch().await?;
        relay.lanes().replace_all(snap.lanes);
        let dial_vz = vz.clone();
        let rearmed = DIALER.get_or_init(Dialer::default).arm(
            &snap.boot_id,
            relay,
            PARKED_DIALS,
            move || {
                let vz = dial_vz.clone();
                async move {
                    crate::action_host::open_control_wire_stream(
                        &vz,
                        LEMONADE_RELAY_VSOCK_PORT,
                        DIAL_TIMEOUT,
                    )
                    .await
                    .map_err(io::Error::other)
                }
            },
        );
        if rearmed.is_some() {
            tracing::info!(boot_id = %snap.boot_id, "lemonade relay dialing the guest");
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 2764-kezp: the three host states, and the install look.
    #[test]
    fn the_host_reason_names_the_macs_lemonade_state() {
        assert_eq!(host_reason_for(true, false), "relay-off");
        assert_eq!(host_reason_for(false, true), "lemonade-not-running");
        assert_eq!(host_reason_for(false, false), "lemonade-not-installed");
        let root = tempfile::tempdir().unwrap();
        let (bin, apps) = (root.path().join("bin"), root.path().join("Applications"));
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::create_dir_all(&apps).unwrap();
        let path = bin.to_string_lossy().to_string();
        assert!(!lemonade_installed_in(Some(&path), &apps), "nothing there");
        assert!(!lemonade_installed_in(None, &root.path().join("missing")));
        std::fs::create_dir(apps.join("Lemonade Server.app")).unwrap();
        assert!(lemonade_installed_in(None, &apps), "an app bundle");
        std::fs::remove_dir(apps.join("Lemonade Server.app")).unwrap();
        std::fs::write(bin.join("lemonade-server"), b"").unwrap();
        assert!(
            lemonade_installed_in(Some(&path), &apps),
            "a binary on PATH"
        );
    }

    #[test]
    fn an_explicit_profile_wins_and_memory_picks_the_mac_tier() {
        assert_eq!(profile_for(Some("linux"), Some(64.0)), "linux");
        assert_eq!(profile_for(Some("  "), Some(16.0)), "macos");
        assert_eq!(profile_for(None, Some(16.0)), "macos");
        assert_eq!(profile_for(None, Some(47.9)), "macos");
        assert_eq!(profile_for(None, Some(48.0)), "macos-large");
        // Unknown memory must not over-commit: the small profile.
        assert_eq!(profile_for(None, None), "macos");
    }

    /// 2685-jycj: the forge learns its profile from the relay's policy, and the
    /// small Mac's chat model loads with the compressed cache it was measured
    /// with (a 16 GB Mac ran out of GPU memory without it).
    #[test]
    fn the_policy_names_the_mac_profile_and_compresses_the_small_macs_cache() {
        let (policy, _) = chat_policy_for("macos");
        assert_eq!(policy.profile.as_deref(), Some("macos"));
        let args = &policy.llamacpp_args["Bonsai-8B-gguf"];
        for a in [
            "--cache-type-k q8_0",
            "--cache-type-v q8_0",
            "--flash-attn on",
        ] {
            assert!(args.contains(a), "{a} missing from {args:?}");
        }
        let code = include_str!("lemonade_relay.rs");
        let code = &code[..code.find("#[cfg(test)]").expect("test module")];
        // source-pin-ok: the call site is the contract; `vz::relay` needs a live
        // VzRuntime, so no unit test can run it. The policy it gets is asserted above.
        assert!(code.contains("super::chat_policy_for(&profile)"));
    }

    /// Both Mac profiles give the chat guard a non-empty role set from the
    /// shipped map (an empty set means the guard loads nothing).
    #[test]
    fn both_mac_profiles_yield_a_chat_policy_from_the_shipped_map() {
        for p in ["macos", "macos-large"] {
            let (policy, why) = chat::chat_policy_from(ROLE_MAP_JSON, p);
            assert!(!policy.roles.is_empty(), "{p}: {why}");
        }
        let (none, why) = chat::chat_policy_from(ROLE_MAP_JSON, "no-such-profile");
        assert!(none.roles.is_empty(), "{why}");
    }

    /// 2764-kezp (a) red arm 1: an explicit off ALWAYS wins, even
    /// with Lemonade answering. Red arm 2: the default is on exactly when
    /// Lemonade answers; with nothing answering the relay stays off. An
    /// explicit on runs it. Announce's gate still precedes the only `.arm(`.
    #[test]
    fn an_explicit_off_always_wins_and_the_default_follows_lemonade() {
        for off in ["0", "off", "OFF", " false ", "no"] {
            assert!(
                !mac_relay_enabled(Some(off), true),
                "{off:?} must win over a live Lemonade"
            );
        }
        for unset in [None, Some(""), Some("yes please")] {
            assert!(
                !mac_relay_enabled(unset, false),
                "{unset:?}: nothing answers, stays off"
            );
            assert!(
                mac_relay_enabled(unset, true),
                "{unset:?}: Lemonade answers, the default runs it"
            );
        }
        for on in ["1", "on", "TRUE", "yes"] {
            assert!(mac_relay_enabled(Some(on), false), "{on:?} runs it");
        }
        // The other hosts' opt-in is unchanged: still dark by default.
        assert!(!opted_in_from(None) && !opted_in_from(Some("yes please")));
        let src = include_str!("lemonade_relay.rs");
        let src = &src[..src.find("#[cfg(test)]").expect("test module")];
        let code: String = src
            .lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .collect::<Vec<_>>()
            .join("\n");
        let at = code
            .find("pub(crate) async fn announce(")
            .expect("announce path");
        let body = &code[at..];
        let gate = body.find("mac_relay_enabled(").expect("the gate");
        let arm = body.find(".arm(").expect("the dialer is armed in announce");
        assert!(gate < arm, "the gate precedes arming the dialer");
        // Red arm 3: the Mac side never listens. The tray only dials out
        // (vsock to the guest, TCP to 127.0.0.1:13305); nothing on the host,
        // the LAN or the guest can connect to it.
        for listener in ["TcpListener", "UnixListener", "UdpSocket", ".bind("] {
            assert!(
                !code.contains(listener),
                "the macOS relay must not use {listener}"
            );
        }
        // Red arm 4: the upstream is fixed loopback 127.0.0.1:13305.
        let up = RelayConfig::tray_default().upstream;
        assert!(up.ip().is_loopback() && up.port() == 13305, "{up}");
        assert_eq!(
            code.matches(".arm(").count(),
            1,
            "the dialer is armed only from announce"
        );
    }
}
