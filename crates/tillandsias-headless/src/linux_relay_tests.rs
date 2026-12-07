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
            h.fetch_add(1, Ordering::SeqCst);
            let mut buf = vec![0u8; 16 * 1024];
            let n = s.read(&mut buf).await.unwrap_or(0);
            let head = String::from_utf8_lossy(&buf[..n]).into_owned();
            let line = head.lines().next().unwrap_or("").to_string();
            sn.lock().unwrap().push(line.clone());
            *l.lock().unwrap() = head;
            let body = if line.starts_with("GET /api/v1/models") {
                r#"{"data":[{"id":"emb-test"},{"id":"model-a"},{"id":"model-b"}]}"#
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
        }
    });
    FakeUpstream {
        addr,
        hits,
        last,
        seen,
    }
}

const LANE: &str = "tillandsias-demo-forge";

fn host_relay(up: &FakeUpstream) -> (Arc<Relay>, Arc<HostLanes>) {
    let lanes = Arc::new(HostLanes::default());
    let config = RelayConfig::with_upstream(up.addr).expect("fake upstream is loopback");
    (
        Arc::new(build_relay(config, lanes.registry()).expect("loopback")),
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
    let main = include_str!("main.rs");
    let at = main.find("fn local_inference_disabled()").unwrap();
    let body = &main[at..at + 800];
    assert!(body.contains("lemonade_lane::host_relay_live"), "{body}");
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
    for (_, v) in &env {
        assert!(!v.contains("localhost"), "the host's name leaked: {v}");
        assert!(!v.contains(UPSTREAM_SPEC), "the upstream leaked: {v}");
        assert!(!v.contains("inference:"), "{v}");
    }
    // The forge's own loopback port, the existing cross-platform contract.
    let port = crate::lemonade_lane::FORGE_LOOPBACK_PORT.to_string();
    assert!(url.contains(&format!(":{port}/api/v1")), "{url}");
    // Both launch paths ask the host-mode-aware switch.
    let main = include_str!("main.rs");
    assert_eq!(
        main.matches("lemonade_relay_forge_env(crate::lemonade_lane::relay_env_live())")
            .count(),
        2
    );
    assert!(!main.contains("lemonade_relay_forge_env(crate::lemonade_lane::armed())"));
}

#[test]
fn linux_relay_names_no_numeric_address() {
    let src = include_str!("linux_relay.rs");
    assert!(!src.contains(concat!("127", ".0.0.1")));
    assert!(src.contains("\"localhost:13305\""));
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
    let err = build_relay(cfg, Arc::new(LaneRegistry::default()))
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
        build_relay(config, lanes.registry())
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
