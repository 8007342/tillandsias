//! Static and fixture arms of `linux-host-lemonade-relay` (design.md "Tests
//! and litmus"). Fake sockets and a fake upstream only: nothing here reaches
//! a real Lemonade or loads a model.
//!
//! @trace order:2609-kncz

use super::*;
use crate::lemonade_host::{HostMode, decide_host_mode};
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// A fake Lemonade on the loopback: counts connections, keeps the last
/// request head, answers one fixed `/health` body.
struct FakeUpstream {
    addr: std::net::SocketAddr,
    hits: Arc<AtomicUsize>,
    last: Arc<Mutex<String>>,
    /// Every request line, in order.
    seen: Arc<Mutex<Vec<String>>>,
}

const HEALTH: &str =
    r#"{"status":"ok","version":"9.9.9","max_models":{"llm":4},"all_models_loaded":[]}"#;

async fn fake_upstream() -> FakeUpstream {
    fake_upstream_with(HEALTH).await
}

async fn fake_upstream_with(health: &'static str) -> FakeUpstream {
    let listener = tokio::net::TcpListener::bind("localhost:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let hits = Arc::new(AtomicUsize::new(0));
    let last = Arc::new(Mutex::new(String::new()));
    let seen = Arc::new(Mutex::new(Vec::new()));
    let (h, l, sn) = (hits.clone(), last.clone(), seen.clone());
    tokio::spawn(async move {
        while let Ok((mut s, _)) = listener.accept().await {
            let (h, l, sn) = (h.clone(), l.clone(), sn.clone());
            tokio::spawn(async move {
                h.fetch_add(1, Ordering::SeqCst);
                let req = read_request(&mut s).await;
                let line = req.lines().next().unwrap_or("").to_string();
                sn.lock().unwrap().push(req.clone());
                *l.lock().unwrap() = req.clone();
                // A request body carrying "slow" stays in flight for a while.
                if req.contains("\"slow\"") {
                    tokio::time::sleep(Duration::from_millis(1500)).await;
                }
                let body = if line.starts_with("GET /api/v1/models") {
                    r#"{"data":[{"id":"emb-test"},{"id":"model-a"},{"id":"model-b"},{"id":"model-x"},{"id":"Qwen3.6-35B-A3B-GGUF"},{"id":"Qwen3-4B-Instruct-2507-GGUF"}]}"#
                } else if line.starts_with("POST /api/v1/embeddings") {
                    r#"{"data":[]}"#
                } else {
                    health
                };
                let reply = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\
                     Connection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = s.write_all(reply.as_bytes()).await;
                let _ = s.shutdown().await;
            });
        }
    });
    FakeUpstream {
        addr,
        hits,
        last,
        seen,
    }
}

/// Head plus a Content-Length body, however the peer split its writes.
async fn read_request(s: &mut tokio::net::TcpStream) -> String {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        if let Some(end) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&buf[..end]).to_ascii_lowercase();
            let len = head
                .lines()
                .find_map(|l| l.strip_prefix("content-length:"))
                .and_then(|v| v.trim().parse::<usize>().ok())
                .unwrap_or(0);
            if buf.len() >= end + 4 + len {
                break;
            }
        }
        match tokio::time::timeout(Duration::from_secs(5), s.read(&mut chunk)).await {
            Ok(Ok(n)) if n > 0 => buf.extend_from_slice(&chunk[..n]),
            _ => break,
        }
    }
    String::from_utf8_lossy(&buf).into_owned()
}

const LANE: &str = "tillandsias-demo-forge";

/// The fixture chat policy: model-a, model-b and the fat 35B are roles.
fn fixture_policy() -> ChatPolicy {
    let set = |v: &[&str]| v.iter().map(|s| s.to_string()).collect();
    ChatPolicy::from_profile(
        set(&["model-a", "model-b", "Qwen3.6-35B-A3B-GGUF"]),
        Some(32768),
        set(&["Qwen3.6-35B-A3B-GGUF"]),
    )
}

fn host_relay(up: &FakeUpstream) -> (Arc<Relay>, Arc<HostLanes>) {
    host_relay_with(up, fixture_policy())
}

fn host_relay_with(up: &FakeUpstream, policy: ChatPolicy) -> (Arc<Relay>, Arc<HostLanes>) {
    let lanes = Arc::new(HostLanes::default());
    let config = RelayConfig::with_upstream(up.addr).expect("fake upstream is loopback");
    (
        Arc::new(build_relay_with(config, lanes.registry(), policy).expect("loopback")),
        lanes,
    )
}

/// One forge request over a fake lane socket (an in-memory duplex): the relay
/// attaches the credential itself; the forge side sends only HTTP.
async fn forge_request(relay: &Arc<Relay>, lanes: &Arc<HostLanes>, http: String) -> String {
    let (mut forge, lane_end) = tokio::io::duplex(64 * 1024);
    let (relay, lanes) = (relay.clone(), lanes.clone());
    let served = tokio::spawn(async move {
        serve_forge_stream(&relay, &lanes, LANE, lane_end).await;
    });
    forge.write_all(http.as_bytes()).await.unwrap();
    let mut reply = Vec::new();
    let _ = tokio::time::timeout(Duration::from_secs(10), forge.read_to_end(&mut reply)).await;
    let _ = served.await;
    String::from_utf8_lossy(&reply).into_owned()
}

fn post(path: &str) -> String {
    let body = r#"{"model":"Qwen3-4B-Instruct-2507-GGUF"}"#;
    format!(
        "POST {path} HTTP/1.1\r\nHost: localhost:13305\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\n\r\n{body}",
        body.len()
    )
}

// ── host mode needs both the opt-in and a loopback health answer ─────────────

#[test]
fn host_mode_needs_the_opt_in_and_a_loopback_health_answer() {
    let healthy = || Ok((200, r#"{"status":"ok","version":"9.9.9"}"#.to_string()));
    assert!(matches!(decide_host_mode(None, healthy), HostMode::Off(_)));
    assert!(matches!(
        decide_host_mode(Some("0"), healthy),
        HostMode::Off(_)
    ));
    assert!(matches!(
        decide_host_mode(Some("1"), || Err("connection refused".into())),
        HostMode::Off(_)
    ));
    assert!(matches!(
        decide_host_mode(Some("1"), || Ok((200, r#"{"status":"down"}"#.into()))),
        HostMode::Off(_)
    ));
    assert_eq!(
        decide_host_mode(Some("1"), healthy),
        HostMode::On("9.9.9".into())
    );
    // The probe and the upstream are the loopback by name.
    assert!(crate::lemonade_host::LEMONADE_HOST_HEALTH_URL.starts_with("http://localhost:13305/"));
    assert_eq!(UPSTREAM_SPEC, "localhost:13305");
    let cfg = config_for(UPSTREAM_SPEC).expect("localhost resolves to a loopback answer");
    assert!(cfg.upstream.ip().is_loopback());
}

#[test]
fn a_non_loopback_upstream_is_refused() {
    let off_host: std::net::SocketAddr = (std::net::Ipv4Addr::new(192, 0, 2, 1), 13305).into();
    let err = RelayConfig::with_upstream(off_host).unwrap_err();
    assert!(
        err.contains("refused:lemonade-relay:non-loopback-upstream"),
        "{err}"
    );
}

// ── in host mode the inference container is not in the launch plan ──────────

#[test]
fn host_mode_drops_the_inference_container_from_the_launch_plan() {
    let host = crate::inference_container_skipped(false, || true);
    assert!(host);
    let plan = crate::lane_images_to_ensure(&["forge", "git", "inference", "proxy"], host);
    assert!(!plan.contains(&"inference"), "{plan:?}");
    assert!(!crate::init_images(crate::INIT_IMAGES, host).contains(&"inference"));
    // Off host mode, Linux keeps the inference container.
    let enclave = crate::inference_container_skipped(false, || false);
    assert!(crate::lane_images_to_ensure(&["inference"], enclave).contains(&"inference"));
    // Disabled already: host mode is not even asked (no probe).
    assert!(crate::inference_container_skipped(true, || panic!(
        "probed"
    )));
}

#[test]
fn every_inference_start_is_behind_the_host_mode_aware_switch() {
    // Host mode alone disables local inference (the gate every start asks).
    assert!(crate::local_inference_disabled_for(None, false, || true));
    assert!(!crate::local_inference_disabled_for(None, false, || false));
    assert!(!crate::local_inference_disabled_for(
        Some("0"),
        false,
        || false
    ));
    // The env switch or the VM guest marker disable it without probing.
    assert!(crate::local_inference_disabled_for(
        Some("1"),
        false,
        || panic!("probed")
    ));
    assert!(crate::local_inference_disabled_for(None, true, || panic!(
        "probed"
    )));
}

// ── forges get the relay env, never localhost:13305 or a host address ───────

#[test]
fn host_mode_forges_get_the_relay_pair_and_no_host_address() {
    use crate::lemonade_lane::{forge_lemonade_url_for, lemonade_relay_forge_env};
    // Host mode: no enclave URL, the relay pair instead.
    assert_eq!(forge_lemonade_url_for(true, true), None);
    assert_eq!(forge_lemonade_url_for(true, false), None);
    let env = lemonade_relay_forge_env(true);
    let get = |k: &str| env.iter().find(|(n, _)| *n == k).map(|(_, v)| v.clone());
    assert_eq!(
        get("TILLANDSIAS_LEMONADE_TRANSPORT").as_deref(),
        Some("relay")
    );
    let url = get("TILLANDSIAS_LEMONADE_URL").expect("relay url");
    // 2718-nexe: the URL is exactly the forwarder's address. The forwarder
    // shares the forge's netns, so the forge's `localhost` is the forwarder,
    // never the host; the host's UPSTREAM_SPEC is textually the same name and
    // port, so the leak guard is "the URL is the forwarder's address and no
    // other value names a host", not a substring ban on `localhost`.
    let port = crate::lemonade_lane::FORGE_LOOPBACK_PORT;
    let host = crate::lemonade_lane::FORGE_LOOPBACK_HOST;
    assert_eq!(url, format!("http://{host}:{port}/api/v1"));
    for (k, v) in &env {
        assert!(!v.contains("127.0.0.1"), "a numeric loopback leaked: {v}");
        assert!(!v.contains("inference:"), "{v}");
        if *k != "TILLANDSIAS_LEMONADE_URL" {
            assert!(!v.contains("localhost"), "the host's name leaked: {v}");
            assert!(!v.contains(UPSTREAM_SPEC), "the upstream leaked: {v}");
        }
    }
    // 2697-2ysz: both real forge-arg builders, in host mode, carry the relay
    // pair and name no host; out of host mode (the negative control) they
    // carry neither. Asserted on the argv podman receives, not on main.rs.
    let want_url = format!("TILLANDSIAS_LEMONADE_URL={url}");
    let relay = "TILLANDSIAS_LEMONADE_TRANSPORT=relay";
    assert!(
        !crate::lemonade_lane::armed(),
        "why: the relay-armed marker is present on this host, so the control arm cannot \
         switch host mode off; remedy: run on a host whose tray has not armed the relay"
    );
    for on in [true, false] {
        let _host = crate::lemonade_lane::force_host_relay_for_test(on);
        for (name, argv) in forge_argvs() {
            let has = |a: &str| argv.iter().any(|x| x == a);
            assert_eq!(has(relay), on, "{name} host_mode={on}: {argv:?}");
            assert_eq!(has(&want_url), on, "{name} host_mode={on}: {argv:?}");
            if on {
                // Every Lemonade value the forge gets is exactly the relay pair:
                // no enclave URL, no numeric loopback, no host upstream.
                let lemonade: Vec<&String> = argv
                    .iter()
                    .filter(|a| a.starts_with("TILLANDSIAS_LEMONADE_"))
                    .collect();
                assert_eq!(lemonade.len(), 2, "{name}: {lemonade:?}");
                for a in lemonade {
                    assert!(!a.contains("127.0.0.1"), "{name}: numeric loopback: {a}");
                    assert!(!a.contains("inference:"), "{name}: enclave url: {a}");
                    // The forge URL is textually the upstream's name and port
                    // (2718-nexe); any OTHER value naming it is a leak.
                    if *a != want_url {
                        assert!(!a.contains(UPSTREAM_SPEC), "{name}: upstream leaked: {a}");
                    }
                }
            }
        }
    }
}

/// Both forge-arg builders that carry the Lemonade env, as podman gets them.
fn forge_argvs() -> Vec<(&'static str, Vec<String>)> {
    let _env = crate::test_support::env_lock();
    let p = std::path::PathBuf::from("/tmp/project");
    let ca = std::path::PathBuf::from("/tmp/ca");
    vec![
        (
            "opencode",
            crate::build_opencode_forge_args(
                &p,
                Some(&p),
                None,
                "proj",
                None,
                None,
                &ca,
                "1.2.3",
                crate::ForgeMode::Cli,
                None,
                false,
                false,
            ),
        ),
        (
            "agent",
            crate::build_forge_agent_run_args_with_vault(
                &p,
                Some(&p),
                None,
                "proj",
                None,
                &ca,
                "1.2.3",
                crate::ForgeAgentMode::Claude,
                false,
                None,
                None,
                false,
                &crate::test_cache_root(),
            ),
        ),
    ]
}

#[test]
fn linux_relay_names_no_numeric_address() {
    // The upstream is a NAME: it does not parse as a socket address.
    assert_eq!(UPSTREAM_SPEC, "localhost:13305");
    assert!(UPSTREAM_SPEC.parse::<std::net::SocketAddr>().is_err());
    // and it resolves to a loopback address on Lemonade's port.
    let up = host_relay_config().expect("localhost resolves").upstream;
    assert!(up.ip().is_loopback(), "{up}");
    assert_eq!(up.port(), 13305);
}

// ── linux_relay refuses the ruling-(b) routes ────────────────────────────────

#[tokio::test]
async fn linux_relay_refuses_the_ruling_b_routes_before_any_upstream_byte() {
    let up = fake_upstream().await;
    let (relay, lanes) = host_relay(&up);
    lanes.arm(LANE);
    for route in [
        "load",
        "unload",
        "pull",
        "delete",
        "install",
        "params",
        "system-info",
        "stats",
        "logs",
        "downloads",
    ] {
        let path = format!("/api/v1/{route}");
        let reply = forge_request(&relay, &lanes, post(&path)).await;
        assert!(reply.starts_with("HTTP/1.1 403"), "{path}: {reply}");
        assert!(
            reply.contains("refused:lemonade-relay:"),
            "{path}: refusal must be named: {reply}"
        );
    }
    assert_eq!(up.hits.load(Ordering::SeqCst), 0, "no upstream connection");
}

#[tokio::test]
async fn an_allowed_route_reaches_the_loopback_upstream_with_a_rebuilt_host() {
    let up = fake_upstream().await;
    let (relay, lanes) = host_relay(&up);
    lanes.arm(LANE);
    let reply = forge_request(
        &relay,
        &lanes,
        "GET /api/v1/health HTTP/1.1\r\nHost: evil.example:80\r\nAuthorization: x\r\n\r\n".into(),
    )
    .await;
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    assert_eq!(up.hits.load(Ordering::SeqCst), 1);
    let head = up.last.lock().unwrap().clone();
    let host = tillandsias_lemonade_relay::upstream_host_header(up.addr);
    assert!(head.contains(&format!("Host: {host}")), "{head}");
    assert!(!head.contains("evil.example"), "{head}");
    assert!(
        !head.contains("LRLY1"),
        "the credential never goes upstream: {head}"
    );
    assert!(!head.contains("Authorization"), "{head}");
}

#[tokio::test]
async fn a_revoked_or_rotated_lane_is_dropped_silently() {
    let up = fake_upstream().await;
    let (relay, lanes) = host_relay(&up);
    let first = lanes.arm(LANE);
    let second = lanes.arm(LANE);
    assert_ne!(first, second, "a relaunch rotates the credential");
    lanes.disarm(LANE);
    let reply = forge_request(&relay, &lanes, post("/api/v1/chat/completions")).await;
    assert!(reply.is_empty(), "no status, no reason: {reply}");
    assert_eq!(up.hits.load(Ordering::SeqCst), 0);
}

#[cfg(unix)]
#[tokio::test]
async fn the_lane_socket_serves_the_core_with_the_in_process_credential() {
    let up = fake_upstream().await;
    let (relay, lanes) = host_relay(&up);
    lanes.arm(LANE);
    let dir = tempfile::tempdir().unwrap();
    let sock = dir.path().join("relay.sock");
    let listener = tokio::net::UnixListener::bind(&sock).unwrap();
    let task = tokio::spawn(accept_lane(relay, lanes, LANE.into(), listener));
    let mut forge = tokio::net::UnixStream::connect(&sock).await.unwrap();
    forge
        .write_all(post("/api/v1/load").as_bytes())
        .await
        .unwrap();
    let mut reply = Vec::new();
    let _ = tokio::time::timeout(Duration::from_secs(10), forge.read_to_end(&mut reply)).await;
    let reply = String::from_utf8_lossy(&reply);
    assert!(reply.starts_with("HTTP/1.1 403"), "{reply}");
    assert!(reply.contains("route-not-allowed:/api/v1/load"), "{reply}");
    assert_eq!(up.hits.load(Ordering::SeqCst), 0);
    task.abort();
}

#[test]
fn host_lane_sockets_live_under_the_user_runtime_dir() {
    assert_eq!(
        host_lane_root(Some("/run/user/1000".into())),
        Some(PathBuf::from("/run/user/1000/tillandsias/lemonade"))
    );
    assert_eq!(host_lane_root(None), None);
    assert_eq!(host_lane_root(Some(String::new())), None);
}

// ── the embed guard is attached, on the loopback upstream only ──────────────

#[tokio::test]
async fn the_embed_guard_is_attached_and_preloads_before_an_embedding() {
    let up = fake_upstream().await;
    let (relay, lanes) = host_relay(&up);
    lanes.arm(LANE);
    let body = r#"{"model":"emb-test","input":"hi"}"#;
    let http = format!(
        "POST /api/v1/embeddings HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\n\r\n{body}",
        body.len()
    );
    let _ = forge_request(&relay, &lanes, http).await;
    let seen = up.seen.lock().unwrap().clone();
    let load = seen.iter().position(|l| l.starts_with("POST /api/v1/load"));
    let emb = seen
        .iter()
        .position(|l| l.starts_with("POST /api/v1/embeddings"));
    assert!(
        load.is_some(),
        "the guard re-preloads the unresident embed model: {seen:?}"
    );
    assert!(
        load < emb || emb.is_none(),
        "preload before the embedding: {seen:?}"
    );
}

#[test]
fn the_embed_guard_refuses_an_off_host_upstream() {
    let off_host: std::net::SocketAddr = (std::net::Ipv4Addr::new(192, 0, 2, 1), 13305).into();
    assert!(tillandsias_lemonade_relay::embed::HttpEmbedAdmin::at(off_host).is_err());
    // build_relay never gets that far either: the config refuses first, and
    // build_relay checks the guard's upstream itself.
    let mut cfg = RelayConfig::with_upstream(config_for(UPSTREAM_SPEC).expect("loopback").upstream)
        .expect("loopback");
    cfg.upstream = off_host;
    let err = build_relay_with(cfg, Arc::new(LaneRegistry::default()), fixture_policy())
        .err()
        .expect("off-host refused");
    assert!(err.contains("non-loopback"), "{err}");
}

#[test]
fn host_mode_logs_its_own_reason_for_skipping_inference() {
    assert!(crate::inference_skip_reason_for(false).contains("host mode"));
    assert_eq!(
        crate::inference_skip_reason_for(true),
        "TILLANDSIAS_NO_LOCAL_INFERENCE"
    );
    let main = include_str!("main.rs");
    assert!(!main.contains("local inference disabled (TILLANDSIAS_NO_LOCAL_INFERENCE)"));
}

// ── task 3.1: an unresident model under churn gets 503 + Retry-After ────────

#[cfg(feature = "host-services")]
#[tokio::test]
async fn an_unresident_model_under_churn_is_busy_503_and_never_loaded() {
    use crate::load_admission::{Admission, Policy, Slot};
    const ONE_RESIDENT: &str = r#"{"status":"ok","max_models":{"llm":1},"all_models_loaded":[{"model_name":"model-a","type":"llm","slot_pool":"standard/llm"}]}"#;
    let up = fake_upstream_with(ONE_RESIDENT).await;
    let lanes = Arc::new(HostLanes::default());
    let config = RelayConfig::with_upstream(up.addr).unwrap();
    // A fresh admission state, already at the churn limit: one evicting
    // load just admitted with churn_evictions = 1.
    let state: &'static Mutex<Admission> =
        Box::leak(Box::new(Mutex::new(Admission::new(Policy {
            churn_evictions: 1,
            ..Policy::default()
        }))));
    let resident = [Slot {
        name: "model-a".into(),
        pool: "standard/llm".into(),
        busy: false,
    }];
    let _ = state.lock().unwrap().advise(
        "other-lane",
        "model-c",
        "standard/llm",
        1,
        &resident,
        std::time::Instant::now(),
    );
    let relay = Arc::new(
        build_relay_with(config, lanes.registry(), fixture_policy())
            .unwrap()
            .with_load_admission(Arc::new(admission::HostAdmission {
                admin: Arc::new(embed::HttpEmbedAdmin::at(up.addr).unwrap()),
                state,
            })),
    );
    lanes.arm(LANE);
    let body = r#"{"model":"model-b","messages":[]}"#;
    let http = format!(
        "POST /api/v1/chat/completions HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\n\r\n{body}",
        body.len()
    );
    let reply = forge_request(&relay, &lanes, http).await;
    assert!(reply.starts_with("HTTP/1.1 503"), "{reply}");
    let retry = reply
        .lines()
        .find_map(|l| l.strip_prefix("Retry-After: "))
        .expect("Retry-After header");
    let secs: u64 = retry.trim().parse().unwrap();
    assert!(secs >= 1);
    let json: serde_json::Value =
        serde_json::from_str(reply.split("\r\n\r\n").nth(1).unwrap()).unwrap();
    assert_eq!(json["error"], "busy");
    assert!(
        json["reason"].as_str().unwrap().starts_with("churn"),
        "{json}"
    );
    assert_eq!(json["retry_after_seconds"], secs);
    let seen = up.seen.lock().unwrap().clone();
    assert!(
        !seen.iter().any(|l| l.contains("/load")),
        "no /load: {seen:?}"
    );
    assert!(
        !seen.iter().any(|l| l.contains("/chat/completions")),
        "nothing forwarded: {seen:?}"
    );
}

#[cfg(feature = "host-services")]
#[test]
fn a_resident_model_is_always_forwarded() {
    use crate::load_admission::{Admission, Policy};
    let mut state = Admission::new(Policy {
        churn_evictions: 0,
        ..Policy::default()
    });
    let health = r#"{"max_models":{"llm":1},"all_models_loaded":[{"model_name":"model-a","type":"llm","slot_pool":"standard/llm"}]}"#;
    assert_eq!(
        admission::advise_from_health(
            &mut state,
            "l",
            "model-a",
            "llm",
            health,
            std::time::Instant::now()
        ),
        None
    );
    assert_eq!(admission::kind_for("/api/v1/audio/speech"), None);
}

// ── 2683-g4e6: the chat guard (bounded host-side load, fat in-flight cap) ───

fn chat(model: &str, slow: bool) -> String {
    let body = format!(r#"{{"model":"{model}","messages":[],"slow":{slow}}}"#);
    format!(
        "POST /api/v1/chat/completions HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\n\r\n{body}",
        body.len()
    )
}

#[test]
fn the_chat_policy_is_the_profiles_roles_ctx_and_fat() {
    let (p, _) = chat_policy_from(ROLE_MAP_JSON, "linux-cuda");
    assert_eq!(p.ctx_size, Some(262_144));
    assert!(p.roles.contains("Qwen3-4B-Instruct-2507-GGUF"), "preload");
    assert!(
        p.roles.contains("Qwen3.6-35B-A3B-MTP-GGUF"),
        "a CODE role fallback"
    );
    assert!(p.fat.is_empty(), "linux-cuda has no fat list");
    let (p, _) = chat_policy_from(ROLE_MAP_JSON, "windows");
    assert!(p.fat.contains("Qwen3.6-35B-A3B-MTP-GGUF"));
    let (p, _) = chat_policy_from(r#"{"profiles":{"x":{"preload":["m"]}}}"#, "x");
    assert_eq!(p.ctx_size, None);
    assert!(p.roles.contains("m"));
    let (p, why) = chat_policy_from("not json", "linux");
    assert!(p.roles.is_empty() && p.ctx_size.is_none(), "{why}");
    let src = include_str!("linux_relay.rs");
    assert!(!src.contains("TODO(2683-g4e6)"));
}

/// Send one chat request on a fresh relay; return the reply and what the
/// fake upstream saw.
async fn one_chat(health: &'static str, policy: ChatPolicy, model: &str) -> (String, Vec<String>) {
    let up = fake_upstream_with(health).await;
    let (relay, lanes) = host_relay_with(&up, policy);
    lanes.arm(LANE);
    let reply = forge_request(&relay, &lanes, chat(model, false)).await;
    let seen = up.seen.lock().unwrap().clone();
    (reply, seen)
}

fn load_of<'a>(seen: &'a [String], model: &str) -> &'a String {
    seen.iter()
        .find(|r| r.starts_with("POST /api/v1/load") && r.contains(model))
        .unwrap_or_else(|| panic!("a host-side load of {model}: {seen:?}"))
}

// (a)
#[tokio::test]
async fn a_downloaded_non_role_model_is_not_a_role_and_never_loaded() {
    let (reply, seen) = one_chat(HEALTH, fixture_policy(), "model-x").await;
    assert!(reply.starts_with("HTTP/1.1 403"), "{reply}");
    assert!(reply.contains("not-a-role"), "{reply}");
    assert!(
        !seen.iter().any(|r| r.starts_with("POST /api/v1/load")),
        "{seen:?}"
    );
    assert!(
        !seen
            .iter()
            .any(|r| r.starts_with("POST /api/v1/chat/completions")),
        "{seen:?}"
    );
}

// (b)
#[tokio::test]
async fn a_resident_non_role_model_is_served() {
    const X_RESIDENT: &str = r#"{"status":"ok","max_models":{"llm":4},"all_models_loaded":[{"model_name":"model-x","type":"llm","slot_pool":"standard/llm"}]}"#;
    let (reply, seen) = one_chat(X_RESIDENT, fixture_policy(), "model-x").await;
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    assert!(
        !seen.iter().any(|r| r.starts_with("POST /api/v1/load")),
        "{seen:?}"
    );
    assert!(
        seen.iter()
            .any(|r| r.starts_with("POST /api/v1/chat/completions"))
    );
}

// (c)
#[tokio::test]
async fn linux_cuda_from_the_real_role_map_loads_the_4b_at_its_own_ctx_32768() {
    // 2875-3w9v: the 4B's param_set ctx_size (32768), not the profile's
    // chat_ctx_size (262144, the main model's).
    let (policy, _) = chat_policy_from(ROLE_MAP_JSON, "linux-cuda");
    let (_, seen) = one_chat(HEALTH, policy, "Qwen3-4B-Instruct-2507-GGUF").await;
    let load = load_of(&seen, "Qwen3-4B-Instruct-2507-GGUF");
    assert!(load.contains("\"ctx_size\":32768"), "{load}");
}

// 2875-3w9v: the main chat model loads at chat_ctx_size 262144 (2917-tgbj; was 131072).
#[test]
fn linux_cuda_from_the_real_role_map_loads_qwen4_at_ctx_262144() {
    let (policy, _) = chat_policy_from(ROLE_MAP_JSON, "linux-cuda");
    assert_eq!(policy.ctx_for("Qwen4-35B-A3B-GGUF"), Some(262_144));
    assert_eq!(policy.ctx_for("Qwen3-4B-Instruct-2507-GGUF"), Some(32_768));
    // A role model with no param_set falls back to the profile's chat_ctx_size.
    assert_eq!(policy.ctx_for("Qwen3.6-35B-A3B-MTP-GGUF"), Some(262_144));
}

// (d)
#[tokio::test]
async fn a_profile_with_no_ctx_loads_without_ctx_size() {
    let (policy, _) = chat_policy_from(r#"{"profiles":{"bare":{"preload":["model-b"]}}}"#, "bare");
    let (_, seen) = one_chat(HEALTH, policy, "model-b").await;
    let load = load_of(&seen, "model-b");
    assert!(!load.contains("ctx_size"), "{load}");
}

#[tokio::test]
async fn an_unresident_chat_model_is_loaded_bounded_before_it_is_forwarded() {
    let up = fake_upstream().await;
    let (relay, lanes) = host_relay(&up);
    lanes.arm(LANE);
    let _ = forge_request(&relay, &lanes, chat("model-b", false)).await;
    let seen = up.seen.lock().unwrap().clone();
    let load = seen
        .iter()
        .position(|r| r.starts_with("POST /api/v1/load"))
        .unwrap_or_else(|| panic!("a host-side load: {seen:?}"));
    assert!(seen[load].contains("\"ctx_size\":32768"), "{}", seen[load]);
    assert!(seen[load].contains("model-b"), "{}", seen[load]);
    let fwd = seen
        .iter()
        .position(|r| r.starts_with("POST /api/v1/chat/completions"));
    assert!(
        fwd.is_none_or(|f| f > load),
        "never forwarded before the bounded load: {seen:?}"
    );
}

/// Two requests on one lane, the second sent once the first is in flight.
async fn two_in_flight(model: &str) -> (String, String) {
    const RESIDENT: &str = r#"{"status":"ok","max_models":{"llm":4},"all_models_loaded":[{"model_name":"Qwen3.6-35B-A3B-GGUF","type":"llm","slot_pool":"standard/llm"},{"model_name":"model-a","type":"llm","slot_pool":"standard/llm"}]}"#;
    let up = fake_upstream_with(RESIDENT).await;
    let (relay, lanes) = host_relay(&up);
    lanes.arm(LANE);
    let (r1, l1) = (relay.clone(), lanes.clone());
    let m = model.to_string();
    let first = tokio::spawn(async move { forge_request(&r1, &l1, chat(&m, true)).await });
    for _ in 0..100 {
        if up
            .seen
            .lock()
            .unwrap()
            .iter()
            .any(|r| r.starts_with("POST /api/v1/chat/completions"))
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let second = forge_request(&relay, &lanes, chat(model, false)).await;
    (first.await.unwrap(), second)
}

#[tokio::test]
async fn a_second_in_flight_request_to_a_fat_model_is_busy() {
    let (first, second) = two_in_flight("Qwen3.6-35B-A3B-GGUF").await;
    assert!(first.starts_with("HTTP/1.1 200"), "{first}");
    assert!(second.starts_with("HTTP/1.1 503"), "{second}");
    assert!(second.contains("Retry-After: "), "{second}");
    assert!(
        second.contains("pool_busy:inflight:Qwen3.6-35B-A3B-GGUF"),
        "{second}"
    );
}

#[tokio::test]
async fn a_non_fat_model_is_not_capped() {
    let (first, second) = two_in_flight("model-a").await;
    assert!(first.starts_with("HTTP/1.1 200"), "{first}");
    assert!(second.starts_with("HTTP/1.1 200"), "{second}");
}

// ---- 2713-injn: the disarm is event-driven, with no timer.

#[tokio::test]
async fn disarm_fires_from_the_host_mode_event_alone_and_requests_one_refresh() {
    let (tx, mut rx) = tokio::sync::watch::channel(None::<HostMode>);
    let refreshes = Arc::new(AtomicUsize::new(0));
    let r = refreshes.clone();
    let waiter = tokio::spawn(async move {
        let mut armed = true;
        let why = wait_for_disarm(&mut rx, &mut armed, || {
            r.fetch_add(1, Ordering::SeqCst);
        })
        .await;
        (why, armed, rx)
    });
    // No event yet: nothing fires, however long it waits (no timer re-reads).
    tokio::task::yield_now().await;
    assert!(!waiter.is_finished());
    tx.send_replace(Some(HostMode::On("10.0.0".into())));
    tokio::task::yield_now().await;
    assert!(!waiter.is_finished(), "host mode on does not disarm");
    tx.send_replace(Some(HostMode::Off("lemond stopped".into())));
    let (why, armed, mut rx) = tokio::time::timeout(Duration::from_secs(5), waiter)
        .await
        .expect("the Off event alone disarms")
        .unwrap();
    assert_eq!(why.as_deref(), Some("lemond stopped"));
    assert!(!armed);
    assert_eq!(
        refreshes.load(Ordering::SeqCst),
        1,
        "one CAP rewrite request"
    );

    // Re-arm also waits on the event: On brings it back.
    tx.send_replace(Some(HostMode::Off("still down".into())));
    let rearm = tokio::spawn(async move { wait_for_host_mode_on(&mut rx).await });
    tokio::task::yield_now().await;
    assert!(!rearm.is_finished(), "Off again does not re-arm");
    tx.send_replace(Some(HostMode::On("10.0.1".into())));
    assert!(
        tokio::time::timeout(Duration::from_secs(5), rearm)
            .await
            .unwrap()
            .unwrap()
    );
}

#[tokio::test]
async fn a_closed_event_source_ends_the_wait_without_disarming() {
    let (tx, mut rx) = tokio::sync::watch::channel(None::<HostMode>);
    drop(tx);
    let mut armed = true;
    assert_eq!(
        wait_for_disarm(&mut rx, &mut armed, || panic!("no refresh")).await,
        None
    );
    assert!(armed);
}

/// Rule 2026-10-28: nothing on the host-mode path polls faster than minutes.
/// The relay has no timer (the arms above fire on the event alone); the only
/// periodic re-decision is the CAP watcher's tick.
#[test]
#[cfg(target_os = "linux")]
fn the_only_host_mode_recheck_period_is_minutes() {
    assert!(crate::capability::REFRESH_TICK >= Duration::from_secs(60));
}
