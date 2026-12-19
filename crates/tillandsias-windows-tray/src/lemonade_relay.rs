//! The forge -> host Lemonade relay (order 2456-lrly). The platform-neutral
//! core lives in `tillandsias-lemonade-relay` (order 2609-kncz task 1.1), shared
//! with the Linux host relay; this module keeps only the Windows hvsocket half.

pub use tillandsias_lemonade_relay::*;

#[cfg(target_os = "windows")]
use std::{io, sync::Arc, time::Duration};

#[cfg(target_os = "windows")]
pub mod hv {
    use super::*;
    use tillandsias_control_wire::transport::{
        CONTROL_WIRE_VSOCK_PORT, LEMONADE_RELAY_VSOCK_PORT, Transport,
    };
    use tillandsias_control_wire::{ControlEnvelope, ControlMessage, WIRE_VERSION};

    use tillandsias_host_shell::vsock_client::Client;

    /// The guest's lanes, asked over one authenticated control-wire connection
    /// that is kept open between requests (2956-4v9z).
    pub struct ControlWireLanes;

    static LANES_WIRE: Kept<Client> = Kept::new();

    async fn dial_control_wire() -> io::Result<Client> {
        let stream =
            crate::hvsocket::open_and_wrap_hvsocket_stream(CONTROL_WIRE_VSOCK_PORT).await?;
        let mut client = Client::from_stream(
            stream,
            Transport::Vsock {
                cid: 0,
                port: CONTROL_WIRE_VSOCK_PORT,
            },
        );
        client
            .handshake()
            .await
            .map_err(|e| io::Error::other(format!("handshake: {e}")))?;
        Ok(client)
    }

    async fn ask_lanes(mut client: Client) -> io::Result<(Client, LaneSnapshot)> {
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
            ControlMessage::LemonadeLanesReply {
                seq: answered,
                boot_id,
                lanes,
            } if answered == seq => Ok((
                client,
                LaneSnapshot {
                    boot_id,
                    lanes: lanes
                        .into_iter()
                        .filter_map(|l| lane_token(&l.token_hex).map(|t| (l.lane, t)))
                        .collect(),
                },
            )),
            other => Err(io::Error::other(format!(
                "expected LemonadeLanesReply, got {}",
                other.kind()
            ))),
        }
    }

    impl LaneSource for ControlWireLanes {
        fn fetch(&self) -> BoxFuture<'_, io::Result<LaneSnapshot>> {
            Box::pin(LANES_WIRE.ask(dial_control_wire, ask_lanes))
        }
    }

    static RELAY: std::sync::OnceLock<Arc<Relay>> = std::sync::OnceLock::new();
    static DIALER: std::sync::OnceLock<Dialer> = std::sync::OnceLock::new();

    fn relay() -> Arc<Relay> {
        RELAY
            .get_or_init(|| {
                let config = RelayConfig::tray_default();
                let catalog = Arc::new(UpstreamCatalog {
                    upstream: config.upstream,
                    connect_timeout: config.connect_timeout,
                    read_timeout: Duration::from_secs(30),
                });
                let mut admin = crate::lemonade_models::HttpAdmin::tray_default();
                admin.timeout = Duration::from_secs(180);
                // The windows profile of the embedded role map. Unreadable: no
                // role may be loaded (empty set), so nothing is forge-loaded.
                let profile = crate::role_preload::tray_profile();
                tracing::info!(%profile, "lemonade relay: role-map profile");
                let chat_policy = crate::role_preload::chat_policy(
                    crate::role_preload::ROLE_MAP_JSON,
                    &profile,
                )
                .unwrap_or_else(|e| {
                    tracing::warn!(%e, "lemonade relay: role map unreadable; chat guard loads nothing");
                    ChatPolicy::from_profile(Default::default(), None, Default::default())
                });
                let mut chat_admin = crate::lemonade_models::HttpAdmin::tray_default();
                // A 35B load takes about a minute; the guard bounds the wait itself.
                chat_admin.timeout = Duration::from_secs(180);
                Arc::new(
                    Relay::new(config, Arc::new(LaneRegistry::default()), catalog)
                        .with_lane_source(Arc::new(ControlWireLanes))
                        .with_embed_guard(Arc::new(admin))
                        // 2918-gnyp: a forge cannot read the host's free memory itself.
                        .with_host_ram(Arc::new(crate::residency::TrayRam))
                        // 2683-g4e6: bounded host-side chat loads, fat models one at a time.
                        .with_chat_guard(Arc::new({
                            let g = ChatGuard::new(Arc::new(chat_admin), chat_policy)
                                // 2918-ciqi: a small chat model stands in during a GPU job.
                                .with_gpu_jobs(crate::role_preload::gpu_job_stand_ins(
                                    crate::role_preload::ROLE_MAP_JSON,
                                    &profile,
                                    std::env::var("TILLANDSIAS_GPU_JOB_CHAT").ok().as_deref(),
                                ));
                            // 2848-iybw: the small profile refuses a swap-in that does not fit.
                            if profile == "windows-small" {
                                g.with_room_check(Arc::new(crate::residency::TrayRoom))
                            } else {
                                g
                            }
                        })),
                )
            })
            .clone()
    }

    /// Fetch the guest's lanes and boot id, then (re)arm the dialer for that
    /// boot. Called on every control-subscription (re)establishment, which is
    /// how a VM restart reaches the tray.
    pub async fn announce() -> io::Result<()> {
        let snap = ControlWireLanes.fetch().await?;
        let relay = relay();
        relay.lanes().replace_all(snap.lanes);
        let rearmed =
            DIALER
                .get_or_init(Dialer::default)
                .arm(&snap.boot_id, relay, PARKED_DIALS, || {
                    crate::hvsocket::open_and_wrap_hvsocket_stream(LEMONADE_RELAY_VSOCK_PORT)
                });
        if rearmed.is_some() {
            tracing::info!(boot_id = %snap.boot_id, "lemonade relay dialing the guest");
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // ─── #1747 lands dark ────────────────────────────────────────────────────────

    /// With TILLANDSIAS_LEMONADE_RELAY unset the tray never announces and never
    /// dials: the opt-in gate is the first statement of the only announce path,
    /// and that path is the only place the dialer is armed. Without an
    /// announcement the guest binds nothing (headless'
    /// `the_guest_is_dark_until_the_tray_announces`).
    #[test]
    fn the_tray_is_dark_when_the_flag_is_unset() {
        for off in [
            None,
            Some(""),
            Some("0"),
            Some("off"),
            Some("false"),
            Some("yes please"),
        ] {
            assert!(!opted_in_from(off), "{off:?} must leave the relay dark");
        }
        for on in [Some("1"), Some("on"), Some("TRUE"), Some(" true ")] {
            assert!(opted_in_from(on), "{on:?} opts in");
        }
        let src = std::path::PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("src");
        let code = |f: &str| -> String {
            std::fs::read_to_string(src.join(f))
                .unwrap()
                .lines()
                .filter(|l| !l.trim_start().starts_with("//"))
                .collect::<Vec<_>>()
                .join("\n")
        };
        let icon = code("notify_icon.rs");
        let at = icon
            .find("async fn announce_lemonade_relay()")
            .expect("announce path");
        let body = &icon[at..at + 400];
        let gate = body.find("relay_opted_in()").expect("the opt-in gate");
        let announce = body
            .find("lemonade_relay::hv::announce()")
            .expect("the announce call");
        assert!(gate < announce, "the gate precedes the announcement");
        assert_eq!(icon.matches("lemonade_relay::hv::announce()").count(), 1);
        let relay = code("lemonade_relay.rs");
        let arm_calls = relay.matches(".arm(").count();
        let in_announce = relay[relay.find("pub async fn announce()").unwrap()..]
            .matches(".arm(")
            .count();
        assert_eq!(
            arm_calls, in_announce,
            "the dialer is armed only from hv::announce"
        );
    }
}
