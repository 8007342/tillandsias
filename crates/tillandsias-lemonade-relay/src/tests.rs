//! Tests for the Lemonade relay policy (order 2456-lrly).
//!
//! Every test drives [`Relay::serve_connection`] over an in-memory duplex
//! stream, with a STUB upstream on 127.0.0.1 that counts the connections it
//! accepts. "Refused" therefore means two things at once: the guest got the
//! named 403 (or a silent drop, for a bad credential) AND the stub saw zero
//! connections, so no byte reached Lemonade.
//!
//! @trace order:2456-lrly

use super::*;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const APPROVED: &str = "Qwen3-0.6B-GGUF";
const APPROVED_ASR: &str = "Whisper-Tiny";

struct Stub {
    addr: std::net::SocketAddr,
    accepts: Arc<AtomicUsize>,
    seen: Arc<std::sync::Mutex<Vec<Vec<u8>>>>,
}

/// A stub Lemonade: counts accepts, records each request (head + declared
/// body), answers a fixed 200.
async fn stub_upstream() -> Stub {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let accepts = Arc::new(AtomicUsize::new(0));
    let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
    let (a, s) = (accepts.clone(), seen.clone());
    tokio::spawn(async move {
        loop {
            let Ok((mut sock, _)) = listener.accept().await else {
                return;
            };
            a.fetch_add(1, Ordering::SeqCst);
            let s = s.clone();
            tokio::spawn(async move {
                let mut buf = Vec::new();
                let mut chunk = [0u8; 8192];
                loop {
                    let n = match tokio::time::timeout(
                        std::time::Duration::from_millis(500),
                        sock.read(&mut chunk),
                    )
                    .await
                    {
                        Ok(Ok(n)) => n,
                        _ => break,
                    };
                    if n == 0 {
                        break;
                    }
                    buf.extend_from_slice(&chunk[..n]);
                    if let Some(end) = find(&buf, b"\r\n\r\n") {
                        let head = String::from_utf8_lossy(&buf[..end]).to_ascii_lowercase();
                        let cl = head
                            .lines()
                            .find_map(|l| l.strip_prefix("content-length:"))
                            .and_then(|v| v.trim().parse::<usize>().ok())
                            .unwrap_or(0);
                        if buf.len() >= end + 4 + cl {
                            break;
                        }
                    }
                }
                s.lock().unwrap().push(buf);
                let _ = sock
                    .write_all(
                        b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\
                          Content-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}",
                    )
                    .await;
                let _ = sock.shutdown().await;
            });
        }
    });
    Stub {
        addr,
        accepts,
        seen,
    }
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

struct Fixture {
    relay: Arc<Relay>,
    stub: Stub,
    cred: LaneCredential,
}

async fn fixture() -> Fixture {
    let stub = stub_upstream().await;
    let mut config = RelayConfig::tray_default();
    config.upstream = stub.addr;
    let lanes = Arc::new(LaneRegistry::default());
    let cred = lanes.mint("forge-doris-1");
    let catalog = Arc::new(StaticCatalog(vec![
        APPROVED.to_string(),
        APPROVED_ASR.to_string(),
    ]));
    let relay = Arc::new(Relay::new(config, lanes, catalog));
    Fixture { relay, stub, cred }
}

/// Send `raw` (already carrying any preamble) and read the whole reply.
async fn exchange(relay: &Arc<Relay>, raw: Vec<u8>) -> Vec<u8> {
    let (mut client, server) = tokio::io::duplex(64 * 1024 * 1024);
    let relay = relay.clone();
    let task = tokio::spawn(async move { relay.serve_connection(server).await });
    let _ = client.write_all(&raw).await;
    let mut out = Vec::new();
    let _ = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        client.read_to_end(&mut out),
    )
    .await;
    drop(client);
    let _ = task.await;
    out
}

fn with_preamble(cred: &LaneCredential, http: &[u8]) -> Vec<u8> {
    let mut raw = cred.preamble().into_bytes();
    raw.extend_from_slice(http);
    raw
}

fn post_json(path: &str, body: &str, extra_headers: &str) -> Vec<u8> {
    format!(
        "POST {path} HTTP/1.1\r\nHost: lemonade:13305\r\nContent-Type: application/json\r\n\
         {extra_headers}Content-Length: {}\r\n\r\n{body}",
        body.len()
    )
    .into_bytes()
}

fn status(reply: &[u8]) -> u16 {
    std::str::from_utf8(reply)
        .ok()
        .and_then(|s| s.split(' ').nth(1))
        .and_then(|c| c.parse().ok())
        .unwrap_or(0)
}

fn text(reply: &[u8]) -> String {
    String::from_utf8_lossy(reply).into_owned()
}

#[tokio::test]
async fn every_refused_route_is_a_named_403_and_opens_no_upstream_connection() {
    let f = fixture().await;
    let model_body = format!("{{\"model\":\"{APPROVED}\"}}");
    let cases: Vec<(String, String)> = [
        "POST /api/v1/pull",
        "POST /api/v1/load",
        "POST /api/v1/unload",
        "POST /api/v1/delete",
        "POST /api/v1/install",
        "POST /api/v1/params",
        "GET /api/v1/system-info",
        "GET /api/v1/stats",
        "GET /api/v1/logs",
        "GET /api/v1/downloads",
        "GET /internal/shutdown",
        "POST /api/v1/admin/settings",
        "GET /api/v1/logs/stream",
        "POST /api/v0/chat/completions",
        "POST /v1/chat/completions",
        "GET /",
        // allowlisted path, wrong method
        "GET /api/v1/chat/completions",
        "POST /api/v1/models",
        "DELETE /api/v1/models",
        // traversal and encoding tricks that normalise onto a refused route
        "POST /api/v1/chat/../pull",
        "POST /api/v1/./pull",
        "POST /api/v1%2Fpull",
        "POST /api/v1/chat%2fcompletions",
        "POST /api/v1/chat/completions/../../pull",
        "POST /api/v1/%2e%2e/pull",
        "POST http://127.0.0.1:13306/api/v1/chat/completions",
    ]
    .iter()
    .map(|l| {
        let (m, p) = l.split_once(' ').unwrap();
        (m.to_string(), p.to_string())
    })
    .collect();
    for (method, path) in &cases {
        let http = format!(
            "{method} {path} HTTP/1.1\r\nHost: lemonade:13305\r\nContent-Type: application/json\r\n\
             Content-Length: {}\r\n\r\n{model_body}",
            model_body.len()
        );
        let reply = exchange(&f.relay, with_preamble(&f.cred, http.as_bytes())).await;
        assert_eq!(
            status(&reply),
            403,
            "{method} {path} must be 403; got {}",
            text(&reply)
        );
        assert!(
            text(&reply).contains("refused:lemonade-relay:"),
            "{method} {path}: refusal must be named; got {}",
            text(&reply)
        );
    }
    // Plain route refusals carry the route-not-allowed name and the path.
    let reply = exchange(
        &f.relay,
        with_preamble(&f.cred, &post_json("/api/v1/pull", &model_body, "")),
    )
    .await;
    assert!(
        text(&reply).contains("refused:lemonade-relay:route-not-allowed:/api/v1/pull"),
        "got {}",
        text(&reply)
    );
    // A query string on a body route.
    let reply = exchange(
        &f.relay,
        with_preamble(
            &f.cred,
            &post_json("/api/v1/chat/completions?stream=true", &model_body, ""),
        ),
    )
    .await;
    assert_eq!(
        status(&reply),
        403,
        "query on a body route: {}",
        text(&reply)
    );
    // A websocket upgrade on an allowlisted path.
    let reply = exchange(
        &f.relay,
        with_preamble(
            &f.cred,
            &post_json(
                "/api/v1/chat/completions",
                &model_body,
                "Connection: Upgrade\r\nUpgrade: websocket\r\n",
            ),
        ),
    )
    .await;
    assert_eq!(status(&reply), 403, "websocket upgrade: {}", text(&reply));
    assert_eq!(
        f.stub.accepts.load(Ordering::SeqCst),
        0,
        "no refused route may open an upstream connection"
    );
}

#[tokio::test]
async fn an_allowlisted_request_reaches_upstream_with_rebuilt_headers() {
    let f = fixture().await;
    let body = format!("{{\"model\":\"{APPROVED}\",\"messages\":[]}}");
    let reply = exchange(
        &f.relay,
        with_preamble(
            &f.cred,
            &post_json(
                "/api/v1/chat/completions",
                &body,
                "Authorization: Bearer guest-secret\r\nCookie: a=b\r\n\
                 X-Forwarded-For: 10.0.42.9\r\nX-Forwarded-Host: evil\r\n",
            ),
        ),
    )
    .await;
    assert_eq!(status(&reply), 200, "got {}", text(&reply));
    assert!(text(&reply).ends_with("{\"ok\":true}"));
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 1);
    let seen = f.stub.seen.lock().unwrap();
    let req = String::from_utf8_lossy(&seen[0]).into_owned();
    let lower = req.to_ascii_lowercase();
    assert!(
        req.starts_with("POST /api/v1/chat/completions HTTP/1.1\r\n"),
        "{req}"
    );
    // 2609-kncz 1.2: Host names the configured upstream (here the stub), never the guest.
    assert!(lower.contains("\r\nhost: 127.0.0.1:"), "{req}");
    assert!(
        !lower.contains("lemonade:13305"),
        "guest Host must not pass: {req}"
    );
    assert!(
        lower.contains("\r\ncontent-type: application/json\r\n"),
        "{req}"
    );
    assert!(!lower.contains("authorization"), "{req}");
    assert!(!lower.contains("cookie"), "{req}");
    assert!(!lower.contains("x-forwarded"), "{req}");
    assert!(lower.contains("\r\nconnection: close\r\n"), "{req}");
    assert!(req.ends_with(&body), "{req}");
}

#[tokio::test]
async fn an_unapproved_model_is_refused_in_json_and_in_multipart() {
    let f = fixture().await;
    for body in [
        "{\"model\":\"Evil-Model\"}".to_string(),
        "{\"messages\":[]}".to_string(),
        // duplicate key: a parser that keeps the first would see the evil one
        format!("{{\"model\":\"Evil-Model\",\"model\":\"{APPROVED}\"}}"),
        "[1,2]".to_string(),
        "not json".to_string(),
    ] {
        let reply = exchange(
            &f.relay,
            with_preamble(&f.cred, &post_json("/api/v1/chat/completions", &body, "")),
        )
        .await;
        assert!(
            matches!(status(&reply), 400 | 403),
            "{body}: must be refused, got {}",
            text(&reply)
        );
        assert!(
            text(&reply).contains("refused:lemonade-relay:"),
            "{}",
            text(&reply)
        );
    }
    let reply = exchange(
        &f.relay,
        with_preamble(
            &f.cred,
            &post_json("/api/v1/chat/completions", "{\"model\":\"Evil-Model\"}", ""),
        ),
    )
    .await;
    assert!(
        text(&reply).contains("refused:lemonade-relay:model-not-approved:Evil-Model"),
        "{}",
        text(&reply)
    );

    for parts in [
        vec![("model", "Evil-Model")],
        vec![("model", APPROVED_ASR), ("model", "Evil-Model")],
        vec![("language", "en")],
    ] {
        let reply = exchange(
            &f.relay,
            with_preamble(&f.cred, &multipart("/api/v1/audio/transcriptions", &parts)),
        )
        .await;
        assert_eq!(status(&reply), 403, "{parts:?}: {}", text(&reply));
        assert!(
            text(&reply).contains("refused:lemonade-relay:model-"),
            "{}",
            text(&reply)
        );
    }
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);

    // The approved multipart model passes.
    let reply = exchange(
        &f.relay,
        with_preamble(
            &f.cred,
            &multipart("/api/v1/audio/transcriptions", &[("model", APPROVED_ASR)]),
        ),
    )
    .await;
    assert_eq!(status(&reply), 200, "{}", text(&reply));
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 1);
}

fn multipart(path: &str, fields: &[(&str, &str)]) -> Vec<u8> {
    let b = "XbOuNdArYx";
    let mut body = String::new();
    for (name, value) in fields {
        body.push_str(&format!(
            "--{b}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n"
        ));
    }
    body.push_str(&format!(
        "--{b}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n\
         Content-Type: audio/wav\r\n\r\nRIFF....\r\n--{b}--\r\n"
    ));
    format!(
        "POST {path} HTTP/1.1\r\nHost: lemonade\r\nContent-Type: multipart/form-data; boundary={b}\r\n\
         Content-Length: {}\r\n\r\n{body}",
        body.len()
    )
    .into_bytes()
}

#[tokio::test]
async fn content_length_with_transfer_encoding_is_refused() {
    let f = fixture().await;
    let body = format!("{{\"model\":\"{APPROVED}\"}}");
    let reply = exchange(
        &f.relay,
        with_preamble(
            &f.cred,
            &post_json(
                "/api/v1/chat/completions",
                &body,
                "Transfer-Encoding: chunked\r\n",
            ),
        ),
    )
    .await;
    assert_eq!(status(&reply), 400, "{}", text(&reply));
    assert!(
        text(&reply).contains("refused:lemonade-relay:content-length-with-transfer-encoding"),
        "{}",
        text(&reply)
    );
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn an_oversized_body_is_refused_before_it_is_read() {
    let f = fixture().await;
    for (path, cl) in [
        ("/api/v1/chat/completions", JSON_BODY_CAP + 1),
        ("/api/v1/embeddings", JSON_BODY_CAP + 1),
        ("/api/v1/audio/transcriptions", MEDIA_BODY_CAP + 1),
        ("/api/v1/images/edits", MEDIA_BODY_CAP + 1),
    ] {
        let http = format!(
            "POST {path} HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n\
             Content-Length: {cl}\r\n\r\n{{\"model\":\"{APPROVED}\"}}"
        );
        let reply = exchange(&f.relay, with_preamble(&f.cred, http.as_bytes())).await;
        assert_eq!(status(&reply), 413, "{path}: {}", text(&reply));
        assert!(text(&reply).contains("refused:lemonade-relay:body-too-large"));
    }
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn a_bad_credential_is_dropped_silently_with_no_upstream_connection() {
    let f = fixture().await;
    let body = format!("{{\"model\":\"{APPROVED}\"}}");
    let http = post_json("/api/v1/chat/completions", &body, "");
    let forged = LaneCredential::for_test("forge-doris-1", &"00".repeat(32));
    let unknown = LaneCredential::for_test("forge-nobody", &f.cred.token_hex_for_test());
    let mut cases: Vec<Vec<u8>> = vec![
        http.clone(), // no preamble at all
        with_preamble(&forged, &http),
        with_preamble(&unknown, &http),
        b"LRLY1 forge-doris-1\n".to_vec(),
    ];
    // A rotated (relaunched) lane: the old token stops working.
    let old = f.cred.clone();
    let _new = f.relay.lanes().mint("forge-doris-1");
    cases.push(with_preamble(&old, &http));
    for raw in cases {
        let reply = exchange(&f.relay, raw).await;
        assert!(
            reply.is_empty(),
            "a bad credential must get no bytes; got {}",
            text(&reply)
        );
    }
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn get_models_is_built_from_the_approved_set_without_upstream() {
    let f = fixture().await;
    let reply = exchange(
        &f.relay,
        with_preamble(
            &f.cred,
            b"GET /api/v1/models HTTP/1.1\r\nHost: lemonade:13305\r\n\r\n",
        ),
    )
    .await;
    assert_eq!(status(&reply), 200, "{}", text(&reply));
    let t = text(&reply);
    let body = &t[t.find("\r\n\r\n").unwrap() + 4..];
    let v: serde_json::Value = serde_json::from_str(body).unwrap();
    let ids: Vec<&str> = v["data"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["id"].as_str().unwrap())
        .collect();
    assert_eq!(ids, vec![APPROVED, APPROVED_ASR]);
    assert_eq!(v["object"], "list");
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);
}

/// 2587-rbsy: GET /health is BUILT from upstream's: residency fields only,
/// never backend_url; a body or another method is still refused.
const UPSTREAM_HEALTH: &str = r#"{"status":"ok","version":"2026.48.3","max_models":{"llm":-1,"embedding":3},"all_models_loaded":[{"model_name":"Qwen3-Embedding-0.6B-GGUF","type":"embedding","slot_pool":"standard/embedding","is_busy":false,"is_streaming":false,"pinned":false,"status":"ready","backend_url":"http://127.0.0.1:8001/v1","checkpoint":"C:/Users/x/model.gguf"}]}"#;

#[tokio::test]
async fn get_health_is_forwarded_read_only() {
    let upstream = stub_catalog(UPSTREAM_HEALTH).await;
    let mut config = RelayConfig::tray_default();
    config.upstream = upstream;
    let lanes = Arc::new(LaneRegistry::default());
    let cred = lanes.mint("forge-doris-health");
    let relay = Arc::new(Relay::new(
        config,
        lanes,
        Arc::new(StaticCatalog(vec![APPROVED.to_string()])),
    ));
    let get = b"GET /api/v1/health?x=1 HTTP/1.1\r\nHost: lemonade:13305\r\nAuthorization: Bearer s\r\n\r\n";
    let reply = exchange(&relay, with_preamble(&cred, get)).await;
    assert_eq!(status(&reply), 200, "{}", text(&reply));
    let t = text(&reply);
    let v: serde_json::Value = serde_json::from_str(&t[t.find("\r\n\r\n").unwrap() + 4..]).unwrap();
    assert_eq!(v["max_models"]["llm"], -1);
    assert_eq!(v["max_models"]["embedding"], 3);
    let m = &v["all_models_loaded"][0];
    assert_eq!(m["model_name"], "Qwen3-Embedding-0.6B-GGUF");
    assert_eq!(m["type"], "embedding");
    assert_eq!(m["is_busy"], false);
    assert_eq!(m["status"], "ready");
    assert!(
        !t.contains("backend_url") && !t.contains("8001") && !t.contains("checkpoint"),
        "{t}"
    );
    // Refused shapes open no upstream connection (the counting stub).
    let f = fixture().await;
    let refused: [&[u8]; 2] = [
        b"POST /api/v1/health HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n",
        b"GET /api/v1/health HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}",
    ];
    for raw in refused {
        let reply = exchange(&f.relay, with_preamble(&f.cred, raw)).await;
        assert!(matches!(status(&reply), 403 | 413), "{}", text(&reply));
    }
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn a_lane_at_its_concurrency_cap_is_refused() {
    let f = fixture().await;
    let gate = f
        .relay
        .lanes()
        .verify(f.cred.lane(), &f.cred.token_hex_for_test())
        .expect("minted lane verifies");
    let _held = gate
        .inflight
        .clone()
        .try_acquire_many_owned(PER_LANE_CONCURRENCY)
        .unwrap();
    let body = format!("{{\"model\":\"{APPROVED}\"}}");
    let reply = exchange(
        &f.relay,
        with_preamble(&f.cred, &post_json("/api/v1/chat/completions", &body, "")),
    )
    .await;
    assert_eq!(status(&reply), 429, "{}", text(&reply));
    assert!(text(&reply).contains("refused:lemonade-relay:lane-concurrency-cap"));
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);
}

fn slots_policy(model: &str, args: &str) -> ChatPolicy {
    let mut p = chat_policy();
    p.llamacpp_args.insert(model.into(), args.into());
    p
}

async fn slots_fixture(args: &str) -> Fixture {
    let stub = stub_upstream().await;
    let mut config = RelayConfig::tray_default();
    config.upstream = stub.addr;
    let lanes = Arc::new(LaneRegistry::default());
    let cred = lanes.mint("forge-doris-1");
    let catalog = Arc::new(StaticCatalog(vec![ROLE.to_string(), FAT.to_string()]));
    let admin = FakeChatAdmin::new(&[ROLE, FAT], true);
    let guard = Arc::new(ChatGuard::new(admin, slots_policy(ROLE, args)));
    let relay = Arc::new(Relay::new(config, lanes, catalog).with_chat_guard(guard));
    Fixture { relay, stub, cred }
}

/// 2753-q6mt: a model's slots come from its role-map args; two without any,
/// one for a fat model whatever its args, and never past the bound.
#[test]
fn a_models_slots_are_its_declared_np_within_the_bound() {
    for (args, want) in [
        ("--parallel 4 --kv-unified", 4),
        ("-np 3", 3),
        ("--parallel=4", 4),
        ("--parallel 64", MAX_LANE_SLOTS),
        ("--parallel 1", PER_LANE_CONCURRENCY),
        ("--parallel x", PER_LANE_CONCURRENCY),
        ("-b 2048 -ub 4", PER_LANE_CONCURRENCY),
    ] {
        assert_eq!(slots_policy(ROLE, args).slots(ROLE), want, "{args}");
    }
    assert_eq!(chat_policy().slots(ROLE), PER_LANE_CONCURRENCY, "no entry");
    assert_eq!(slots_policy(FAT, "--parallel 4").slots(FAT), 1, "fat");
}

/// 2753-q6mt: with the two general permits taken, a model that declares four
/// slots is still served, up to four; one that declares none is refused.
#[tokio::test]
async fn a_declared_model_passes_the_general_cap_and_no_other_does() {
    let chat = |cred: &LaneCredential, model: &str| delegated_chat(cred, model, false);
    for (args, want) in [("--parallel 4", 200), ("", 429)] {
        let f = slots_fixture(args).await;
        let gates = f
            .relay
            .lanes()
            .verify(f.cred.lane(), &f.cred.token_hex_for_test())
            .unwrap();
        let _general = gates
            .inflight
            .clone()
            .try_acquire_many_owned(PER_LANE_CONCURRENCY)
            .unwrap();
        let r = exchange(&f.relay, chat(&f.cred, ROLE)).await;
        assert_eq!(status(&r), want, "{args}: {}", text(&r));
        let r = exchange(&f.relay, chat(&f.cred, FAT)).await;
        assert_eq!(status(&r), 429, "{args}: {}", text(&r));
    }
}

/// 2753-q6mt: the declared model's own count is enforced (three here), and the
/// lane as a whole never passes [`MAX_LANE_SLOTS`] bodies.
#[tokio::test]
async fn a_declared_model_is_capped_at_its_np_and_the_lane_at_the_bound() {
    let f = slots_fixture("-np 3").await;
    let gates = f
        .relay
        .lanes()
        .verify(f.cred.lane(), &f.cred.token_hex_for_test())
        .unwrap();
    let held: Vec<_> = (0..3).map(|_| gates.model(ROLE, 3).unwrap()).collect();
    let r = exchange(&f.relay, delegated_chat(&f.cred, ROLE, false)).await;
    assert_eq!(status(&r), 429, "a fourth on an np 3 model: {}", text(&r));
    drop(held);
    let r = exchange(&f.relay, delegated_chat(&f.cred, ROLE, false)).await;
    assert_eq!(status(&r), 200, "{}", text(&r));
    let _all = gates
        .bodies
        .clone()
        .try_acquire_many_owned(MAX_LANE_SLOTS)
        .unwrap();
    let r = exchange(&f.relay, delegated_chat(&f.cred, ROLE, false)).await;
    assert_eq!(status(&r), 429, "past the lane bound: {}", text(&r));
}

/// 2753-q6mt: the slots are for chat. A media body still takes a general
/// permit before any of its bytes are read.
#[tokio::test]
async fn a_media_body_never_uses_a_models_slots() {
    let f = slots_fixture("--parallel 4").await;
    let gates = f
        .relay
        .lanes()
        .verify(f.cred.lane(), &f.cred.token_hex_for_test())
        .unwrap();
    let _general = gates
        .inflight
        .clone()
        .try_acquire_many_owned(PER_LANE_CONCURRENCY)
        .unwrap();
    let raw = b"POST /api/v1/audio/transcriptions HTTP/1.1\r\nHost: x\r\n\
        Content-Type: multipart/form-data; boundary=b\r\nContent-Length: 900000\r\n\r\n";
    let r = exchange(&f.relay, with_preamble(&f.cred, raw)).await;
    assert_eq!(status(&r), 429, "refused before its body: {}", text(&r));
    let body = format!("{{\"model\":\"{ROLE}\",\"input\":\"x\"}}");
    let r = exchange(
        &f.relay,
        with_preamble(&f.cred, &post_json("/api/v1/embeddings", &body, "")),
    )
    .await;
    assert_eq!(status(&r), 429, "embeddings too: {}", text(&r));
}

/// 2753-ndx6: the reads' own gate is bounded, and it is no way round the
/// answers' cap: reads never lend a permit to a request with a body.
#[tokio::test]
async fn a_lanes_reads_are_bounded_and_never_lend_a_slot() {
    let f = fixture().await;
    let gate = f
        .relay
        .lanes()
        .verify(f.cred.lane(), &f.cred.token_hex_for_test())
        .expect("minted lane verifies");
    let _reads = gate
        .reads
        .clone()
        .try_acquire_many_owned(PER_LANE_READS)
        .unwrap();
    let get = b"GET /api/v1/models HTTP/1.1\r\nHost: x\r\n\r\n";
    let reply = exchange(&f.relay, with_preamble(&f.cred, get)).await;
    assert_eq!(status(&reply), 429, "{}", text(&reply));
    // Full reads do not take an answer's slot either.
    let body = format!("{{\"model\":\"{APPROVED}\"}}");
    let post = post_json("/api/v1/chat/completions", &body, "");
    let reply = exchange(&f.relay, with_preamble(&f.cred, &post)).await;
    assert_eq!(status(&reply), 200, "{}", text(&reply));
    // A permit is returned when the reply ends, not kept.
    drop(_reads);
    for _ in 0..PER_LANE_READS + 1 {
        let reply = exchange(&f.relay, with_preamble(&f.cred, get)).await;
        assert_eq!(status(&reply), 200, "{}", text(&reply));
    }
    assert_eq!(
        gate.connections.available_permits(),
        (MAX_LANE_SLOTS + PER_LANE_READS) as usize
    );
}

/// 2753-ndx6: the router's own reads run no model, so a lane whose answers
/// fill its cap can still be asked what is loaded. Refusing that read hid
/// residency from the router exactly when the pool was busiest.
#[tokio::test]
async fn a_lane_at_its_cap_can_still_read_models_and_health() {
    let f = fixture().await;
    let gate = f
        .relay
        .lanes()
        .verify(f.cred.lane(), &f.cred.token_hex_for_test())
        .expect("minted lane verifies");
    let _held = gate
        .inflight
        .clone()
        .try_acquire_many_owned(PER_LANE_CONCURRENCY)
        .unwrap();
    for route in ["/api/v1/models", "/api/v1/health"] {
        let raw = format!("GET {route} HTTP/1.1\r\nHost: x\r\n\r\n");
        let reply = exchange(&f.relay, with_preamble(&f.cred, raw.as_bytes())).await;
        assert!(
            !text(&reply).contains("lane-concurrency-cap"),
            "{route}: {}",
            text(&reply)
        );
    }
}

#[test]
fn approved_models_is_the_downloaded_set_for_now() {
    let got = approved_models(&["b".to_string(), "a".to_string(), "a".to_string()]);
    assert_eq!(got.into_iter().collect::<Vec<_>>(), vec!["a", "b"]);
}

#[test]
fn withheld_embed_models_leave_the_approved_set() {
    // 2557-qemb ruling (b): a failed host-side preload withholds the embedding
    // models, so GET /models omits them and a request naming one is refused
    // as unapproved (a named 403), never forwarded to an auto-load that 500s.
    let all = vec!["Chat".to_string(), "Emb".to_string()];
    let got = approved_models_except(&all, &["Emb".to_string()]);
    assert_eq!(got.into_iter().collect::<Vec<_>>(), vec!["Chat"]);
}

#[test]
fn the_tray_default_upstream_is_fixed_loopback_13305() {
    assert_eq!(
        RelayConfig::tray_default().upstream,
        "127.0.0.1:13305".parse::<std::net::SocketAddr>().unwrap()
    );
}

#[test]
fn a_credential_never_prints_its_token() {
    let f = LaneRegistry::default().mint("lane-x");
    let shown = format!("{f:?}");
    assert!(!shown.contains(&f.token_hex_for_test()), "{shown}");
}

#[test]
fn downloaded_models_are_read_from_a_lemonade_listing() {
    let body =
        r#"{"data":[{"id":"A","downloaded":true},{"id":"B","downloaded":false},{"id":"C"}]}"#;
    assert_eq!(
        parse_downloaded_models(body.as_bytes()).unwrap(),
        vec!["A", "C"]
    );
}

// ─── Transport flip: the tray dials, the guest pairs (2456-lrly round 2) ─────

type DialFuture = std::pin::Pin<
    Box<dyn std::future::Future<Output = std::io::Result<tokio::io::DuplexStream>> + Send>,
>;

/// A fake guest relay listener: every dial hands the TEST the guest end.
fn fake_guest_dial() -> (
    impl Fn() -> DialFuture + Clone + Send + Sync + 'static,
    tokio::sync::mpsc::UnboundedReceiver<tokio::io::DuplexStream>,
) {
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
    let dial = move || {
        let tx = tx.clone();
        Box::pin(async move {
            let (tray_end, guest_end) = tokio::io::duplex(1 << 20);
            tx.send(guest_end)
                .map_err(|_| std::io::Error::other("test gone"))?;
            Ok(tray_end)
        }) as DialFuture
    };
    (dial, rx)
}

#[tokio::test]
async fn a_vm_restart_rearms_the_dialer_and_the_old_workers_exit() {
    let f = fixture().await;
    let dialer = Dialer::default();
    let (dial, mut guests) = fake_guest_dial();
    let old = dialer
        .arm("boot-a", f.relay.clone(), 2, dial.clone())
        .expect("first arm starts workers");
    // Both old workers dial and PARK (the guest ends stay open).
    let _parked = (guests.recv().await.unwrap(), guests.recv().await.unwrap());
    assert!(
        dialer
            .arm("boot-a", f.relay.clone(), 2, dial.clone())
            .is_none(),
        "same boot: no new workers"
    );
    let new = dialer
        .arm("boot-b", f.relay.clone(), 2, dial.clone())
        .expect("a new boot id re-arms");
    for h in old {
        tokio::time::timeout(std::time::Duration::from_secs(2), h)
            .await
            .expect("an old-generation worker must exit after the VM restart, even while parked")
            .unwrap();
    }
    // The new pool is alive and dialing.
    let _new_parked = (guests.recv().await.unwrap(), guests.recv().await.unwrap());
    assert!(new.iter().all(|h| !h.is_finished()));
    for h in new {
        h.abort();
    }
}

#[tokio::test]
async fn a_dialed_connection_parks_past_the_preamble_timeout_then_obeys_every_rule() {
    let stub = stub_upstream().await;
    let mut config = RelayConfig::tray_default();
    config.upstream = stub.addr;
    config.preamble_timeout = std::time::Duration::from_millis(50);
    let lanes = Arc::new(LaneRegistry::default());
    let cred = lanes.mint("tillandsias-p-forge");
    let relay = Arc::new(Relay::new(
        config,
        lanes,
        Arc::new(StaticCatalog(vec![APPROVED.to_string()])),
    ));
    let dialer = Dialer::default();
    let (dial, mut guests) = fake_guest_dial();
    let workers = dialer.arm("boot-a", relay, 2, dial).unwrap();

    // A parked connection idles well past the preamble timeout, then the
    // guest pairs it with a forge request.
    let mut g = guests.recv().await.unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    let body = format!("{{\"model\":\"{APPROVED}\"}}");
    g.write_all(&with_preamble(
        &cred,
        &post_json("/api/v1/chat/completions", &body, ""),
    ))
    .await
    .unwrap();
    let mut reply = Vec::new();
    tokio::time::timeout(std::time::Duration::from_secs(5), g.read_to_end(&mut reply))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(status(&reply), 200, "{}", text(&reply));
    assert_eq!(stub.accepts.load(Ordering::SeqCst), 1);

    // A refused route over the dialed path: named 403, no upstream connection.
    let mut g = guests.recv().await.unwrap();
    g.write_all(&with_preamble(&cred, &post_json("/api/v1/pull", &body, "")))
        .await
        .unwrap();
    let mut reply = Vec::new();
    g.read_to_end(&mut reply).await.unwrap();
    assert_eq!(status(&reply), 403, "{}", text(&reply));
    assert!(text(&reply).contains("refused:lemonade-relay:route-not-allowed:/api/v1/pull"));
    // A bad credential over the dialed path: silent drop, no upstream.
    let mut g = guests.recv().await.unwrap();
    let forged = LaneCredential::for_test("tillandsias-p-forge", &"00".repeat(32));
    g.write_all(&with_preamble(
        &forged,
        &post_json("/api/v1/chat/completions", &body, ""),
    ))
    .await
    .unwrap();
    let mut reply = Vec::new();
    g.read_to_end(&mut reply).await.unwrap();
    assert!(reply.is_empty(), "{}", text(&reply));
    assert_eq!(stub.accepts.load(Ordering::SeqCst), 1);
    for w in workers {
        w.abort();
    }
}

struct FakeLanes {
    lanes: std::sync::Mutex<Vec<(String, [u8; 32])>>,
    fetches: AtomicUsize,
}

impl LaneSource for FakeLanes {
    fn fetch(&self) -> BoxFuture<'_, std::io::Result<LaneSnapshot>> {
        self.fetches.fetch_add(1, Ordering::SeqCst);
        let lanes = self.lanes.lock().unwrap().clone();
        Box::pin(async move {
            Ok(LaneSnapshot {
                boot_id: "boot-a".into(),
                lanes,
            })
        })
    }
}

#[tokio::test]
async fn a_kept_connection_is_reused_and_replaced_only_when_it_fails() {
    let kept = Kept::new();
    let dials = AtomicUsize::new(0);
    let dial = || async { Ok(dials.fetch_add(1, Ordering::SeqCst)) };
    for _ in 0..3 {
        let got = kept.ask(dial, |c| async move { Ok((c, c)) }).await;
        assert_eq!(got.unwrap(), 0, "one dial serves every ask");
    }
    // The guest restarted: the kept connection fails, a new one answers.
    let gone = |c| async move {
        match c {
            0 => Err(std::io::Error::other("closed")),
            c => Ok((c, c)),
        }
    };
    assert_eq!(kept.ask(dial, gone).await.unwrap(), 1);
    assert_eq!(kept.ask(dial, gone).await.unwrap(), 1);
    // One that does not answer is given up, not waited for.
    let silent = |c| async move {
        if c == 1 {
            std::future::pending::<()>().await;
        }
        Ok((c, c))
    };
    assert_eq!(kept.ask(dial, silent).await.unwrap(), 2);
    assert_eq!(dials.load(Ordering::SeqCst), 3);
}

/// 2956-4v9z: while the guest answers no refresh the last known lanes serve,
/// but only for LANES_MAX_STALE, and the first answer ends the refusals.
#[tokio::test]
async fn lanes_the_guest_no_longer_confirms_stop_serving() {
    let stub = stub_upstream().await;
    let mut config = RelayConfig::tray_default();
    config.upstream = stub.addr;
    let source = Arc::new(HangingLanes {
        fetches: AtomicUsize::new(1), // the next fetch hangs
        release: tokio::sync::Notify::new(),
    });
    let registry = Arc::new(LaneRegistry::default());
    let lane = "tillandsias-p-forge";
    registry.replace_all(vec![(lane.into(), [0x42; 32])]);
    let relay = Arc::new(
        Relay::new(
            config,
            registry.clone(),
            Arc::new(StaticCatalog(vec![APPROVED.to_string()])),
        )
        .with_lane_source(source.clone()),
    );
    let body = format!("{{\"model\":\"{APPROVED}\"}}");
    let ask = |token: &str| {
        let cred = LaneCredential::for_test(lane, &token.repeat(32));
        let raw = with_preamble(&cred, &post_json("/api/v1/chat/completions", &body, ""));
        let relay = relay.clone();
        async move { exchange(&relay, raw).await }
    };
    assert_eq!(status(&ask("42").await), 200, "one hang refuses nobody");
    assert!(registry.unconfirmed().is_some());
    // Hanging for longer than the bound: refused before any upstream byte.
    let long_ago = std::time::Instant::now()
        .checked_sub(LANES_MAX_STALE + std::time::Duration::from_secs(1))
        .expect("the machine has been up for a minute");
    *registry.unconfirmed() = Some(long_ago);
    let served = stub.accepts.load(Ordering::SeqCst);
    assert!(ask("42").await.is_empty(), "a stale credential was served");
    assert_eq!(stub.accepts.load(Ordering::SeqCst), served);
    // A refresh that never ends is given up, and the new one is answered.
    relay.lane_refresh.lock().await.hanging.as_mut().unwrap().0 = long_ago;
    tokio::time::sleep(LANE_REFRESH_MIN_INTERVAL * 2).await;
    assert_eq!(status(&ask("02").await), 200, "the guest answered again");
    assert!(registry.unconfirmed().is_none());
    assert_eq!(source.fetches.load(Ordering::SeqCst), 3);
}

/// Answers at once, except the second fetch, which hangs until released.
struct HangingLanes {
    fetches: AtomicUsize,
    release: tokio::sync::Notify,
}

impl LaneSource for HangingLanes {
    fn fetch(&self) -> BoxFuture<'_, std::io::Result<LaneSnapshot>> {
        let n = self.fetches.fetch_add(1, Ordering::SeqCst) as u8;
        Box::pin(async move {
            if n == 1 {
                self.release.notified().await;
            }
            Ok(LaneSnapshot {
                boot_id: "boot-a".into(),
                lanes: vec![("tillandsias-p-forge".into(), [n; 32])],
            })
        })
    }
}

/// 2956-4v9z: a guest connection that hangs (28 s on doris, 2026-12-19) must
/// not hold the lane's other requests, nor may each of them start another one.
#[tokio::test]
async fn a_hanging_lane_refresh_holds_no_request_for_long() {
    let source = Arc::new(HangingLanes {
        fetches: AtomicUsize::new(0),
        release: tokio::sync::Notify::new(),
    });
    let relay = Relay::new(
        RelayConfig::tray_default(),
        Arc::new(LaneRegistry::default()),
        Arc::new(StaticCatalog(vec![])),
    )
    .with_lane_source(source.clone());
    let known = |n: u8| {
        relay
            .lanes()
            .verify("tillandsias-p-forge", &format!("{n:02x}").repeat(32))
            .is_some()
    };
    let wait = std::time::Duration::from_millis(600);
    relay.refresh_lanes().await;
    assert!(known(0));
    tokio::time::sleep(wait).await;
    // Four requests meet the hang; the known lanes keep serving them.
    let four = async {
        tokio::join!(
            relay.refresh_lanes(),
            relay.refresh_lanes(),
            relay.refresh_lanes(),
            relay.refresh_lanes()
        )
    };
    tokio::time::timeout(std::time::Duration::from_secs(4), four)
        .await
        .expect("the requests were held behind the hanging refresh");
    tokio::time::sleep(wait).await;
    relay.refresh_lanes().await;
    assert_eq!(source.fetches.load(Ordering::SeqCst), 2, "one at a time");
    assert!(known(0));
    // Released: its late answer is dropped, and the next request asks afresh.
    source.release.notify_one();
    tokio::time::sleep(wait).await;
    relay.refresh_lanes().await;
    assert!(known(2) && !known(0) && !known(1));
}

#[tokio::test]
async fn a_lane_learned_from_the_guest_verifies_and_a_rotated_one_does_not() {
    let stub = stub_upstream().await;
    let mut config = RelayConfig::tray_default();
    config.upstream = stub.addr;
    let source = Arc::new(FakeLanes {
        lanes: std::sync::Mutex::new(vec![("tillandsias-p-forge".into(), [0x42u8; 32])]),
        fetches: AtomicUsize::new(0),
    });
    // The tray mints nothing: its registry starts EMPTY.
    let relay = Arc::new(
        Relay::new(
            config,
            Arc::new(LaneRegistry::default()),
            Arc::new(StaticCatalog(vec![APPROVED.to_string()])),
        )
        .with_lane_source(source.clone()),
    );
    let cred = LaneCredential::for_test("tillandsias-p-forge", &"42".repeat(32));
    let body = format!("{{\"model\":\"{APPROVED}\"}}");
    let reply = exchange(
        &relay,
        with_preamble(&cred, &post_json("/api/v1/chat/completions", &body, "")),
    )
    .await;
    assert_eq!(
        status(&reply),
        200,
        "learned from the guest: {}",
        text(&reply)
    );
    assert_eq!(source.fetches.load(Ordering::SeqCst), 1);
    // The forge relaunched: the guest rotated the credential.
    *source.lanes.lock().unwrap() = vec![("tillandsias-p-forge".into(), [0x43u8; 32])];
    tokio::time::sleep(std::time::Duration::from_millis(600)).await;
    let reply = exchange(
        &relay,
        with_preamble(&cred, &post_json("/api/v1/chat/completions", &body, "")),
    )
    .await;
    assert!(
        reply.is_empty(),
        "the old credential is dropped: {}",
        text(&reply)
    );
    assert_eq!(
        stub.accepts.load(Ordering::SeqCst),
        1,
        "no upstream connection for the stale credential"
    );
}

// ─── Round 3: capped dial backoff ────────────────────────────────────────────

#[test]
fn dial_backoff_doubles_to_its_30_s_cap_and_resets() {
    let mut b = DialBackoff::default();
    let secs: Vec<u64> = (0..7).map(|_| b.next_delay().as_secs()).collect();
    assert_eq!(secs, vec![1, 2, 4, 8, 16, 30, 30]);
    b.reset();
    assert_eq!(b.next_delay().as_secs(), 1);
}

/// The worker itself waits 1, 2, 4, 8 s between failed dials, and 1 s again
/// after a successful one (tokio's paused clock, so no real waiting).
#[tokio::test(start_paused = true)]
async fn the_dial_worker_backs_off_and_resets_after_a_successful_dial() {
    let f = fixture().await;
    let attempts = Arc::new(std::sync::Mutex::new(Vec::<tokio::time::Instant>::new()));
    let a = attempts.clone();
    let dial = move || {
        let a = a.clone();
        Box::pin(async move {
            let n = {
                let mut v = a.lock().unwrap();
                v.push(tokio::time::Instant::now());
                v.len()
            };
            if n == 5 {
                // One success: the guest end closes at once, so the parked
                // connection ends and the worker dials again.
                let (tray_end, _guest_end) = tokio::io::duplex(64);
                Ok(tray_end)
            } else {
                Err(std::io::Error::other("guest not up"))
            }
        }) as DialFuture
    };
    let dialer = Dialer::default();
    let workers = dialer.arm("boot-a", f.relay.clone(), 1, dial).unwrap();
    while attempts.lock().unwrap().len() < 7 {
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
    for w in workers {
        w.abort();
    }
    let t = attempts.lock().unwrap().clone();
    let gaps: Vec<u64> = t.windows(2).map(|w| (w[1] - w[0]).as_secs()).collect();
    // attempts 1-4 fail (waits 1,2,4,8), 5 succeeds (no wait, reset), 6 fails (wait 1)
    assert_eq!(gaps, vec![1, 2, 4, 8, 0, 1], "{gaps:?}");
}

/// 2512-rups: /images/upscale is in the 2490-dalc contract (spec
/// inference-policy-router), JSON `{model, image: base64}`. The relay must pass
/// it like the other image routes instead of refusing route-not-allowed.
#[tokio::test]
async fn images_upscale_is_relayed_with_a_media_sized_json_body() {
    let f = fixture().await;
    let body = format!(
        "{{\"model\":\"{APPROVED}\",\"image\":\"{}\"}}",
        "A".repeat(JSON_BODY_CAP + 16)
    );
    let reply = exchange(
        &f.relay,
        with_preamble(&f.cred, &post_json("/api/v1/images/upscale", &body, "")),
    )
    .await;
    assert_eq!(status(&reply), 200, "{}", text(&reply));
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 1);
}

/// 2514-ridl: a warm 512² Klein edit is ~123 s of upstream silence before the
/// response head. The serialised media routes wait up to Lemonade's own 600 s
/// cap (2490-dalc); JSON routes keep the 120 s idle cap.
#[test]
fn serialised_media_routes_wait_out_lemonades_600_s_cap() {
    let cfg = RelayConfig::tray_default();
    for r in ROUTES {
        let idle = read_idle_for(r, &cfg);
        if r.serialised {
            assert!(
                idle >= std::time::Duration::from_secs(600),
                "{}: {idle:?}",
                r.path
            );
        } else {
            assert_eq!(idle, std::time::Duration::from_secs(120), "{}", r.path);
        }
    }
}

// ─── Re-preload after eviction (order 2560-erpl) ─────────────────────────────

const EMBED: &str = "Qwen3-Embedding-0.6B-GGUF";

/// A fake host Lemonade admin: reports `loaded` from /health, records loads.
struct FakeEmbedAdmin {
    loaded: std::sync::Mutex<Vec<String>>,
    load_ok: bool,
    health_calls: AtomicUsize,
    loads: std::sync::Mutex<Vec<String>>,
}

impl FakeEmbedAdmin {
    fn new(loaded: &[&str], load_ok: bool) -> Arc<Self> {
        Arc::new(Self {
            loaded: std::sync::Mutex::new(loaded.iter().map(|s| s.to_string()).collect()),
            load_ok,
            health_calls: AtomicUsize::new(0),
            loads: std::sync::Mutex::new(Vec::new()),
        })
    }
}

impl crate::embed::EmbedAdmin for FakeEmbedAdmin {
    fn models_raw(&self) -> BoxFuture<'_, std::io::Result<Vec<u8>>> {
        Box::pin(async { Err(std::io::Error::other("not used")) })
    }
    fn load(&self, body: String) -> BoxFuture<'_, std::io::Result<()>> {
        Box::pin(async move {
            // A load takes a moment: concurrent embeds must not double-load.
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            self.loads.lock().unwrap().push(body);
            if self.load_ok {
                self.loaded.lock().unwrap().push(EMBED.to_string());
                Ok(())
            } else {
                Err(std::io::Error::other("load 500"))
            }
        })
    }
    fn loaded_models(&self) -> BoxFuture<'_, std::io::Result<Vec<String>>> {
        Box::pin(async move {
            self.health_calls.fetch_add(1, Ordering::SeqCst);
            Ok(self.loaded.lock().unwrap().clone())
        })
    }
}

async fn embed_fixture(admin: Arc<FakeEmbedAdmin>) -> Fixture {
    let stub = stub_upstream().await;
    let mut config = RelayConfig::tray_default();
    config.upstream = stub.addr;
    let lanes = Arc::new(LaneRegistry::default());
    let cred = lanes.mint("forge-doris-1");
    let catalog = Arc::new(StaticCatalog(vec![APPROVED.to_string(), EMBED.to_string()]));
    let relay = Arc::new(Relay::new(config, lanes, catalog).with_embed_guard(admin));
    Fixture { relay, stub, cred }
}

fn embed_request(cred: &LaneCredential) -> Vec<u8> {
    let body = format!("{{\"model\":\"{EMBED}\",\"input\":\"a long chunk\"}}");
    with_preamble(cred, &post_json("/api/v1/embeddings", &body, ""))
}

#[tokio::test]
async fn embed_model_is_repreloaded_after_eviction() {
    let admin = FakeEmbedAdmin::new(&[APPROVED], true); // evicted: only chat loaded
    let f = embed_fixture(admin.clone()).await;
    let (a, b) = tokio::join!(
        exchange(&f.relay, embed_request(&f.cred)),
        exchange(&f.relay, embed_request(&f.cred))
    );
    assert_eq!(status(&a), 200, "{}", text(&a));
    assert_eq!(status(&b), 200, "{}", text(&b));
    let loads = admin.loads.lock().unwrap().clone();
    assert_eq!(loads.len(), 1, "serialised: one load, not two: {loads:?}");
    assert!(loads[0].contains(EMBED) && loads[0].contains("--parallel 1 -b 2048 -ub 2048"));
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 2);
    // Cached: a third embed inside the window asks /health no more.
    let before = admin.health_calls.load(Ordering::SeqCst);
    let c = exchange(&f.relay, embed_request(&f.cred)).await;
    assert_eq!(status(&c), 200);
    assert_eq!(admin.health_calls.load(Ordering::SeqCst), before);
    assert_eq!(admin.loads.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn a_loaded_embed_model_is_not_reloaded() {
    let admin = FakeEmbedAdmin::new(&[EMBED], true);
    let f = embed_fixture(admin.clone()).await;
    let r = exchange(&f.relay, embed_request(&f.cred)).await;
    assert_eq!(status(&r), 200, "{}", text(&r));
    assert!(admin.loads.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_failed_repreload_is_the_named_403_and_nothing_is_forwarded() {
    let admin = FakeEmbedAdmin::new(&[], false);
    let f = embed_fixture(admin.clone()).await;
    let r = exchange(&f.relay, embed_request(&f.cred)).await;
    assert_eq!(status(&r), 403, "{}", text(&r));
    assert!(text(&r).contains("refused:lemonade-relay:model-not-approved"));
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn non_embed_routes_skip_the_residency_check() {
    let admin = FakeEmbedAdmin::new(&[], true);
    let f = embed_fixture(admin.clone()).await;
    let body = format!("{{\"model\":\"{APPROVED}\"}}");
    let r = exchange(
        &f.relay,
        with_preamble(&f.cred, &post_json("/api/v1/chat/completions", &body, "")),
    )
    .await;
    assert_eq!(status(&r), 200, "{}", text(&r));
    assert_eq!(admin.health_calls.load(Ordering::SeqCst), 0);
}

// ─── GET /models carries upstream metadata (order RMETA) ─────────────────────

/// A stub Lemonade that answers every request with a fixed catalog listing.
async fn stub_catalog(listing: &'static str) -> std::net::SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut sock, _)) = listener.accept().await {
            tokio::spawn(async move {
                let mut buf = [0u8; 4096];
                let _ = sock.read(&mut buf).await;
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\
                     Content-Length: {}\r\nConnection: close\r\n\r\n{listing}",
                    listing.len()
                );
                let _ = sock.write_all(resp.as_bytes()).await;
                let _ = sock.shutdown().await;
            });
        }
    });
    addr
}

const UPSTREAM_LISTING: &str = r#"{"object":"list","data":[
 {"id":"Qwen3-4B-GGUF","object":"model","owned_by":"lemonade","downloaded":true,"labels":["chat","tool-calling"],"recipe":"llamacpp","size":2.5,"max_context_length":32768},
 {"id":"Qwen3-Embedding-4B-GGUF","object":"model","downloaded":true,"labels":["embeddings"],"recipe":"llamacpp","size":2.3},
 {"id":"Not-Downloaded-GGUF","object":"model","downloaded":false,"labels":["chat"],"recipe":"llamacpp"}
]}"#;

/// The forge router's filter (images/default/opencode-router.mjs `inventory`).
fn forge_chat_models(v: &serde_json::Value) -> Vec<String> {
    v["data"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| {
            let labels: Vec<&str> = m["labels"]
                .as_array()
                .map(|a| a.iter().filter_map(|l| l.as_str()).collect())
                .unwrap_or_default();
            let recipe = m["recipe"].as_str();
            m["downloaded"].as_bool() == Some(true)
                && labels.contains(&"chat")
                && !recipe.is_some_and(|r| r.starts_with("collection."))
                && recipe != Some("cloud")
                && !labels.contains(&"single-turn")
        })
        .map(|m| m["id"].as_str().unwrap().to_string())
        .collect()
}

async fn relay_models_from_upstream_catalog() -> serde_json::Value {
    let upstream = stub_catalog(UPSTREAM_LISTING).await;
    let mut config = RelayConfig::tray_default();
    config.upstream = upstream;
    let lanes = Arc::new(LaneRegistry::default());
    let cred = lanes.mint("forge-doris-meta");
    let catalog = Arc::new(UpstreamCatalog {
        upstream,
        connect_timeout: std::time::Duration::from_secs(2),
        read_timeout: std::time::Duration::from_secs(2),
    });
    let relay = Arc::new(Relay::new(config, lanes, catalog));
    let reply = exchange(
        &relay,
        with_preamble(
            &cred,
            b"GET /api/v1/models HTTP/1.1\r\nHost: lemonade:13305\r\n\r\n",
        ),
    )
    .await;
    assert_eq!(status(&reply), 200, "{}", text(&reply));
    let t = text(&reply);
    serde_json::from_str(&t[t.find("\r\n\r\n").unwrap() + 4..]).unwrap()
}

#[tokio::test]
async fn get_models_passes_upstream_metadata_so_the_forge_router_finds_chat_models() {
    let v = relay_models_from_upstream_catalog().await;
    assert_eq!(
        forge_chat_models(&v),
        vec!["Qwen3-4B-GGUF"],
        "forge-shaped filter must find the approved chat model: {v}"
    );
    let qwen = v["data"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["id"] == "Qwen3-4B-GGUF")
        .unwrap();
    assert_eq!(qwen["recipe"], "llamacpp");
    assert_eq!(qwen["max_context_length"], 32768);
    assert_eq!(qwen["size"], 2.5);
}

#[tokio::test]
async fn get_models_metadata_stays_restricted_to_the_approved_set() {
    let v = relay_models_from_upstream_catalog().await;
    let ids: Vec<&str> = v["data"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["id"].as_str().unwrap())
        .collect();
    // Sorted like the approved BTreeSet; the not-downloaded entry is absent.
    assert_eq!(ids, vec!["Qwen3-4B-GGUF", "Qwen3-Embedding-4B-GGUF"]);
    let emb = &v["data"][1];
    assert!(
        emb["labels"]
            .as_array()
            .unwrap()
            .iter()
            .any(|l| l == "embeddings"),
        "{v}"
    );
}

// ─── 2609-kncz 1.2: the upstream is a constructor argument, loopback only ───

#[test]
fn upstream_is_a_constructor_argument_and_must_be_loopback() {
    let v4: SocketAddr = "127.0.0.1:13305".parse().unwrap();
    assert_eq!(RelayConfig::with_upstream(v4).unwrap().upstream, v4);
    let v6: SocketAddr = "[::1]:13305".parse().unwrap();
    assert_eq!(RelayConfig::with_upstream(v6).unwrap().upstream, v6);
    let lan: SocketAddr = "192.168.1.20:13305".parse().unwrap();
    let err = RelayConfig::with_upstream(lan).unwrap_err();
    assert!(
        err.starts_with("refused:lemonade-relay:non-loopback-upstream:"),
        "{err}"
    );
    assert_eq!(
        RelayConfig::tray_default().upstream,
        v4,
        "the Windows tray is unchanged"
    );
}

#[test]
fn linux_resolves_localhost_and_refuses_a_non_loopback_resolution() {
    let up = resolve_loopback_upstream("localhost:13305").unwrap();
    assert!(up.ip().is_loopback() && up.port() == 13305, "{up}");
    let err = resolve_loopback_upstream("192.168.1.20:13305").unwrap_err();
    assert!(
        err.starts_with("refused:lemonade-relay:non-loopback-upstream:"),
        "{err}"
    );
    assert!(resolve_loopback_upstream("no-port").is_err());
}

/// memo's request: a NAME whose only answers are non-loopback is refused (the
/// refusal the Linux relay relies on), hermetically via the pure picker.
#[test]
fn a_name_resolving_only_off_host_is_refused() {
    let off: Vec<SocketAddr> = vec![
        "192.168.1.20:13305".parse().unwrap(),
        "[2001:db8::7]:13305".parse().unwrap(),
    ];
    let err = pick_loopback("localhost:13305", &off).unwrap_err();
    assert!(
        err.starts_with("refused:lemonade-relay:non-loopback-upstream:localhost:13305"),
        "{err}"
    );
    assert!(
        pick_loopback("localhost:13305", &[]).is_err(),
        "no answers is refused"
    );
    let mixed = vec![off[0], "[::1]:13305".parse().unwrap()];
    assert_eq!(
        pick_loopback("localhost:13305", &mixed).unwrap(),
        "[::1]:13305".parse::<SocketAddr>().unwrap(),
        "the loopback answer wins, never the off-host one"
    );
}

#[test]
fn host_header_names_the_configured_upstream() {
    let v6: SocketAddr = "[::1]:13305".parse().unwrap();
    assert_eq!(upstream_host_header(v6), "[::1]:13305");
    assert_eq!(
        upstream_host_header("127.0.0.1:13305".parse().unwrap()),
        "127.0.0.1:13305"
    );
}

// ─── 2677-abfu: a generic HTTP EmbedAdmin for the Linux relay (memo's ask) ───

#[test]
fn http_embed_admin_takes_a_loopback_upstream_only() {
    let up: SocketAddr = "127.0.0.1:13305".parse().unwrap();
    assert_eq!(embed::HttpEmbedAdmin::at(up).unwrap().upstream, up);
    let err = embed::HttpEmbedAdmin::at("10.0.0.5:13305".parse().unwrap())
        .err()
        .expect("off-host refused");
    assert!(
        err.starts_with("refused:lemonade-relay:non-loopback-upstream:"),
        "{err}"
    );
}

#[test]
fn parse_loaded_models_reads_all_models_loaded() {
    let body = br#"{"all_models_loaded":[{"model_name":"A"},{"model_name":"B"}]}"#;
    assert_eq!(embed::parse_loaded_models(body).unwrap(), vec!["A", "B"]);
    assert!(embed::parse_loaded_models(b"{}").is_err());
}

#[tokio::test]
async fn http_embed_admin_speaks_to_the_upstream() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let up = l.local_addr().unwrap();
    tokio::spawn(async move {
        let (mut s, _) = l.accept().await.unwrap();
        let mut b = [0u8; 4096];
        let n = s.read(&mut b).await.unwrap();
        assert!(String::from_utf8_lossy(&b[..n]).starts_with("GET /api/v1/health HTTP/1.1\r\n"));
        let body = r#"{"all_models_loaded":[{"model_name":"Qwen3-Embedding-0.6B-GGUF"}]}"#;
        let r = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        s.write_all(r.as_bytes()).await.unwrap();
    });
    let admin = embed::HttpEmbedAdmin::at(up).unwrap();
    use embed::EmbedAdmin;
    assert_eq!(
        admin.loaded_models().await.unwrap(),
        vec!["Qwen3-Embedding-0.6B-GGUF"]
    );
}

/// 2685-jycj: a model load is waited for longer than an ordinary call. A 16 GB
/// Mac took more than the 10 s call timeout to load its chat model, so the relay
/// answered `preload-failed` while Lemonade was still loading it.
#[tokio::test]
async fn a_slow_load_outlives_the_ordinary_call_timeout() {
    use embed::EmbedAdmin;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let up = l.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let (mut s, _) = l.accept().await.unwrap();
            tokio::spawn(async move {
                let mut b = [0u8; 4096];
                let _ = s.read(&mut b).await;
                tokio::time::sleep(std::time::Duration::from_millis(400)).await;
                let _ = s
                    .write_all(
                        b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
                    )
                    .await;
            });
        }
    });
    let mut admin = embed::HttpEmbedAdmin::at(up).unwrap();
    assert!(
        admin.load_timeout >= std::time::Duration::from_secs(110),
        "the chat guard's 110 s load_wait is the bound, not this call"
    );
    admin.timeout = std::time::Duration::from_millis(100);
    admin.load("{}".into()).await.expect("a slow load succeeds");
    let err = admin.health_raw().await.unwrap_err();
    assert_eq!(err.kind(), std::io::ErrorKind::TimedOut, "control: {err}");
}

/// 2609-kncz 3.1/3.2: the busy shape opencode-router.mjs retries on.
#[test]
fn busy_response_is_a_503_whose_retry_after_header_equals_the_field() {
    let r = String::from_utf8(busy_response(&LoadBusy {
        reason: "pool_busy:llm".into(),
        retry_after_secs: 0,
    }))
    .unwrap();
    assert!(r.starts_with("HTTP/1.1 503 "), "{r}");
    assert!(
        r.contains("\r\nRetry-After: 1\r\n"),
        "secs is at least 1: {r}"
    );
    let body: serde_json::Value =
        serde_json::from_str(r.split("\r\n\r\n").nth(1).unwrap()).unwrap();
    assert_eq!(body["error"], "busy");
    assert_eq!(body["reason"], "pool_busy:llm");
    assert_eq!(body["retry_after_seconds"], 1);
}

// ─── 2683-g4e6: chat models are preloaded bounded, fat models one at a time ──

struct FakeChatAdmin {
    loaded: std::sync::Mutex<Vec<String>>,
    loads: std::sync::Mutex<Vec<String>>,
    health_ok: bool,
}

impl FakeChatAdmin {
    fn new(loaded: &[&str], health_ok: bool) -> Arc<Self> {
        Arc::new(Self {
            loaded: std::sync::Mutex::new(loaded.iter().map(|s| s.to_string()).collect()),
            loads: std::sync::Mutex::new(Vec::new()),
            health_ok,
        })
    }
}

impl crate::embed::EmbedAdmin for FakeChatAdmin {
    fn models_raw(&self) -> BoxFuture<'_, std::io::Result<Vec<u8>>> {
        Box::pin(async { Err(std::io::Error::other("not used")) })
    }
    fn load(&self, body: String) -> BoxFuture<'_, std::io::Result<()>> {
        Box::pin(async move {
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            let v: serde_json::Value = serde_json::from_str(&body).unwrap();
            self.loaded
                .lock()
                .unwrap()
                .push(v["model_name"].as_str().unwrap().to_string());
            self.loads.lock().unwrap().push(body);
            Ok(())
        })
    }
    fn loaded_models(&self) -> BoxFuture<'_, std::io::Result<Vec<String>>> {
        Box::pin(async move {
            if self.health_ok {
                Ok(self.loaded.lock().unwrap().clone())
            } else {
                Err(std::io::Error::other("health down"))
            }
        })
    }
}

fn chat_policy() -> ChatPolicy {
    let mut p = ChatPolicy::from_profile(
        ["Qwen3-4B-Instruct-2507-GGUF", "Qwen3.6-35B-A3B-MTP-GGUF"]
            .iter()
            .map(|s| s.to_string())
            .collect(),
        Some(32768),
        ["Qwen3.6-35B-A3B-MTP-GGUF".to_string()]
            .into_iter()
            .collect(),
    );
    p.load_wait = std::time::Duration::from_secs(5);
    p
}

fn busy_of(e: AdmitError) -> LoadBusy {
    match e {
        AdmitError::Busy(b) => b,
        other => panic!("expected busy, got {other:?}"),
    }
}

#[tokio::test]
async fn an_unresident_chat_model_is_preloaded_with_the_bounded_ctx_before_forwarding() {
    let admin = FakeChatAdmin::new(&[], true);
    let guard = ChatGuard::new(admin.clone(), chat_policy());
    let permit = guard.admit("Qwen3-4B-Instruct-2507-GGUF").await;
    assert!(permit.is_ok(), "{:?}", permit.err());
    let loads = admin.loads.lock().unwrap().clone();
    assert_eq!(loads.len(), 1, "{loads:?}");
    let body: serde_json::Value = serde_json::from_str(&loads[0]).unwrap();
    assert_eq!(body["model_name"], "Qwen3-4B-Instruct-2507-GGUF");
    assert_eq!(
        body["ctx_size"], 32768,
        "never Lemonade's unbounded default"
    );
}

#[tokio::test]
async fn a_resident_chat_model_is_not_reloaded() {
    let admin = FakeChatAdmin::new(&["Qwen3-4B-Instruct-2507-GGUF"], true);
    let guard = ChatGuard::new(admin.clone(), chat_policy());
    assert!(guard.admit("Qwen3-4B-Instruct-2507-GGUF").await.is_ok());
    assert!(admin.loads.lock().unwrap().is_empty());
}

#[tokio::test]
async fn concurrent_first_requests_load_the_model_once() {
    let admin = FakeChatAdmin::new(&[], true);
    let guard = Arc::new(ChatGuard::new(admin.clone(), chat_policy()));
    let (a, b) = tokio::join!(
        guard.admit("Qwen3-4B-Instruct-2507-GGUF"),
        guard.admit("Qwen3-4B-Instruct-2507-GGUF")
    );
    assert!(a.is_ok() && b.is_ok());
    assert_eq!(
        admin.loads.lock().unwrap().len(),
        1,
        "one load, the second waited for it"
    );
}

#[tokio::test]
async fn a_second_in_flight_request_to_a_fat_model_is_busy_until_the_first_ends() {
    let fat = "Qwen3.6-35B-A3B-MTP-GGUF";
    let admin = FakeChatAdmin::new(&[fat], true);
    let guard = ChatGuard::new(admin, chat_policy());
    let first = guard.admit(fat).await.expect("first is admitted");
    let busy = busy_of(guard.admit(fat).await.err().expect("second is busy"));
    assert!(busy.reason.starts_with("pool_busy:"), "{}", busy.reason);
    assert_eq!(busy.retry_after_secs, 5);
    drop(first);
    assert!(
        guard.admit(fat).await.is_ok(),
        "the cap frees when the first ends"
    );
}

#[tokio::test]
async fn a_small_model_takes_concurrent_requests() {
    let admin = FakeChatAdmin::new(&["Qwen3-4B-Instruct-2507-GGUF"], true);
    let guard = ChatGuard::new(admin, chat_policy());
    let _a = guard.admit("Qwen3-4B-Instruct-2507-GGUF").await.unwrap();
    assert!(guard.admit("Qwen3-4B-Instruct-2507-GGUF").await.is_ok());
}

#[tokio::test]
async fn unknown_residency_is_busy_never_an_unbounded_auto_load() {
    let admin = FakeChatAdmin::new(&[], false);
    let guard = ChatGuard::new(admin.clone(), chat_policy());
    let busy = busy_of(
        guard
            .admit("Qwen3-4B-Instruct-2507-GGUF")
            .await
            .err()
            .expect("busy"),
    );
    assert!(busy.reason.starts_with("load_floor:"), "{}", busy.reason);
    assert!(admin.loads.lock().unwrap().is_empty());
}

#[tokio::test]
async fn an_unresident_model_outside_the_role_set_is_refused_and_never_loaded() {
    let admin = FakeChatAdmin::new(&[], true);
    let guard = ChatGuard::new(admin.clone(), chat_policy());
    let err = guard
        .admit("Qwen3.8-27B-ThinkingCoder")
        .await
        .err()
        .expect("refused");
    assert_eq!(
        err,
        AdmitError::Refused {
            name: "not-a-role",
            model: "Qwen3.8-27B-ThinkingCoder".into()
        }
    );
    assert!(
        admin.loads.lock().unwrap().is_empty(),
        "ruling (b): no forge-triggered load"
    );
}

#[tokio::test]
async fn a_resident_model_outside_the_role_set_is_still_served() {
    let admin = FakeChatAdmin::new(&["Qwen3.8-27B-ThinkingCoder"], true);
    let guard = ChatGuard::new(admin.clone(), chat_policy());
    assert!(guard.admit("Qwen3.8-27B-ThinkingCoder").await.is_ok());
    assert!(admin.loads.lock().unwrap().is_empty());
}

#[test]
fn without_a_profile_ctx_the_load_names_the_model_only() {
    let v: serde_json::Value = serde_json::from_str(&chat_load_body("Qwen4", None)).unwrap();
    assert_eq!(
        v,
        serde_json::json!({"model_name": "Qwen4"}),
        "Lemonade's saved options apply"
    );
    let v: serde_json::Value = serde_json::from_str(&chat_load_body("Qwen4", Some(65536))).unwrap();
    assert_eq!(v["ctx_size"], 65536);
}

// ─── 2708-mmnv: a role model's profile llamacpp_args ride its guard load ──

#[tokio::test]
async fn a_guard_load_carries_the_models_profile_llamacpp_args_and_others_carry_none() {
    let mut p = chat_policy();
    p.llamacpp_args.insert(
        "Qwen3-4B-Instruct-2507-GGUF".into(),
        "--parallel 4 --kv-unified".into(),
    );
    let admin = FakeChatAdmin::new(&[], true);
    let guard = ChatGuard::new(admin.clone(), p);
    assert!(guard.admit("Qwen3-4B-Instruct-2507-GGUF").await.is_ok());
    let loads = admin.loads.lock().unwrap().clone();
    let v: serde_json::Value = serde_json::from_str(&loads[0]).unwrap();
    assert_eq!(v["llamacpp_args"], "--parallel 4 --kv-unified");
    assert_eq!(v["ctx_size"], 32768);
    assert!(v.get("save_options").is_none(), "never persisted");

    let admin = FakeChatAdmin::new(&[], true);
    let guard = ChatGuard::new(admin.clone(), chat_policy());
    assert!(guard.admit("Qwen3-4B-Instruct-2507-GGUF").await.is_ok());
    let v: serde_json::Value = serde_json::from_str(&admin.loads.lock().unwrap()[0]).unwrap();
    assert!(v.get("llamacpp_args").is_none(), "no entry, no args: {v}");
}

/// 2963-qydd: the policy every host but Windows builds reads the same arguments.
#[test]
fn the_shared_policy_reads_each_models_llamacpp_args() {
    let map = r#"{"profiles":{
        "with":{"preload":["a","b"],"llamacpp_args":{"a":"--parallel 3 --cache-ram 1024"}},
        "without":{"preload":["a"]}}}"#;
    let (p, _) = crate::chat::chat_policy_from(map, "with");
    assert_eq!(p.llamacpp_args["a"], "--parallel 3 --cache-ram 1024");
    assert_eq!((p.slots("a"), p.llamacpp_args.len()), (3, 1));
    let (p, _) = crate::chat::chat_policy_from(map, "without");
    assert!(p.llamacpp_args.is_empty());
}

// ─── 2700-jake (B-W2): a delegated call is resident-only, cap 1 per fat model ─

const FAT: &str = "Qwen3.6-35B-A3B-MTP-GGUF";
const ROLE: &str = "Qwen3-4B-Instruct-2507-GGUF";

#[tokio::test]
async fn a_delegated_call_to_an_unresident_role_model_is_not_resident_and_loads_nothing() {
    let admin = FakeChatAdmin::new(&[], true);
    let guard = ChatGuard::new(admin.clone(), chat_policy());
    let err = guard
        .admit_resident_only(ROLE)
        .await
        .err()
        .expect("refused");
    assert_eq!(
        err,
        AdmitError::Refused {
            name: "not-resident",
            model: ROLE.into()
        }
    );
    assert!(
        admin.loads.lock().unwrap().is_empty(),
        "a delegated call never loads, even a role model"
    );
    // The refusal released its slot: once resident, the model is admitted.
    admin.loaded.lock().unwrap().push(ROLE.into());
    assert!(guard.admit_resident_only(ROLE).await.is_ok());
}

#[tokio::test]
async fn a_second_delegated_call_to_a_fat_model_is_busy_while_the_first_runs() {
    let admin = FakeChatAdmin::new(&[FAT], true);
    let guard = ChatGuard::new(admin.clone(), chat_policy());
    let first = guard.admit_resident_only(FAT).await.expect("first");
    let busy = busy_of(guard.admit_resident_only(FAT).await.err().expect("busy"));
    assert_eq!(busy.reason, format!("pool_busy:inflight:{FAT}"));
    // The cap is shared with ordinary chat: one fat slot, whoever holds it.
    assert!(guard.admit(FAT).await.is_err(), "ordinary chat waits too");
    drop(first);
    assert!(guard.admit_resident_only(FAT).await.is_ok());
    assert!(admin.loads.lock().unwrap().is_empty());
}

async fn chat_fixture(admin: Arc<FakeChatAdmin>, guarded: bool) -> Fixture {
    let stub = stub_upstream().await;
    let mut config = RelayConfig::tray_default();
    config.upstream = stub.addr;
    let lanes = Arc::new(LaneRegistry::default());
    let cred = lanes.mint("forge-doris-1");
    let catalog = Arc::new(StaticCatalog(vec![ROLE.to_string(), FAT.to_string()]));
    let mut relay = Relay::new(config, lanes, catalog);
    if guarded {
        relay = relay.with_chat_guard(Arc::new(ChatGuard::new(admin, chat_policy())));
    }
    Fixture {
        relay: Arc::new(relay),
        stub,
        cred,
    }
}

fn delegated_chat(cred: &LaneCredential, model: &str, delegate: bool) -> Vec<u8> {
    let body = format!(
        "{{\"model\":\"{model}\",\"messages\":[{{\"role\":\"user\",\"content\":\"secret-task-text\"}}]}}"
    );
    let extra = if delegate {
        format!("{DELEGATE_HEADER}: CODE\r\n")
    } else {
        String::new()
    };
    with_preamble(cred, &post_json("/api/v1/chat/completions", &body, &extra))
}

#[tokio::test]
async fn the_relay_refuses_a_delegated_unresident_model_before_any_upstream_byte() {
    let admin = FakeChatAdmin::new(&[], true);
    let f = chat_fixture(admin.clone(), true).await;
    let r = exchange(&f.relay, delegated_chat(&f.cred, ROLE, true)).await;
    assert_eq!(status(&r), 403, "{}", text(&r));
    assert!(
        text(&r).contains(&format!("refused:lemonade-relay:not-resident:{ROLE}")),
        "{}",
        text(&r)
    );
    assert!(
        !text(&r).contains("secret-task-text"),
        "no prompt text echoed"
    );
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);
    assert!(admin.loads.lock().unwrap().is_empty(), "no load issued");
    // Control: the same call WITHOUT the marker is an ordinary chat and loads.
    let r = exchange(&f.relay, delegated_chat(&f.cred, ROLE, false)).await;
    assert_eq!(status(&r), 200, "{}", text(&r));
    assert_eq!(admin.loads.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn a_delegated_resident_call_is_forwarded_without_the_marker() {
    let admin = FakeChatAdmin::new(&[ROLE], true);
    let f = chat_fixture(admin, true).await;
    let r = exchange(&f.relay, delegated_chat(&f.cred, ROLE, true)).await;
    assert_eq!(status(&r), 200, "{}", text(&r));
    let seen = f.stub.seen.lock().unwrap().clone();
    assert_eq!(seen.len(), 1);
    let head = String::from_utf8_lossy(&seen[0]).to_ascii_lowercase();
    assert!(!head.contains(DELEGATE_HEADER), "{head}");
}

#[tokio::test]
async fn a_delegated_call_with_no_chat_guard_is_refused_unguarded() {
    let admin = FakeChatAdmin::new(&[ROLE], true);
    let f = chat_fixture(admin, false).await;
    let r = exchange(&f.relay, delegated_chat(&f.cred, ROLE, true)).await;
    assert_eq!(status(&r), 403, "{}", text(&r));
    assert!(text(&r).contains("refused:lemonade-relay:delegate-unguarded"));
    assert_eq!(f.stub.accepts.load(Ordering::SeqCst), 0);
}

/// 2764-kezp (a) red arm 5: the admin routes stay denied (ruling (b)):
/// load, unload, pull and delete never match the allowlist, on any method;
/// the embeddings route does (control).
#[test]
fn load_unload_pull_and_delete_stay_denied() {
    for p in ["load", "unload", "pull", "delete"] {
        for m in ["GET", "POST", "PUT", "DELETE"] {
            assert!(
                find_route(m, &format!("/api/v1/{p}")).is_none(),
                "{m} /api/v1/{p}"
            );
        }
    }
    assert!(find_route("POST", "/api/v1/embeddings").is_some());
}

/// The forge reads the host's role-map profile from /health, so guest and host
/// use one profile; no profile leaves the body untouched.
#[test]
fn health_carries_the_host_profile_only_when_one_is_set() {
    let body = r#"{"status":"ok","all_models_loaded":[]}"#.to_string();
    let with = crate::health_with_profile(body.clone(), Some("windows-small"));
    let v: serde_json::Value = serde_json::from_str(&with).unwrap();
    assert_eq!(v["tillandsias_profile"], "windows-small");
    assert_eq!(v["status"], "ok");
    assert_eq!(crate::health_with_profile(body.clone(), None), body);
    assert_eq!(crate::health_with_profile(body.clone(), Some("")), body);
    assert_eq!(
        crate::health_with_profile("not json".into(), Some("x")),
        "not json"
    );
}

/// Order 2778-47r5: the result observer sees each relayed embed answer (the
/// raw response, after the guest has it) with the model it named, and sees
/// nothing for a route it does not watch.
#[tokio::test]
async fn the_result_observer_sees_each_embed_answer_with_its_model() {
    struct Seen(std::sync::Mutex<Vec<(String, String, Vec<u8>)>>);
    impl crate::ResultObserver for Seen {
        fn observe(&self, route: &str, model: &str, raw: &[u8]) {
            self.0
                .lock()
                .unwrap()
                .push((route.into(), model.into(), raw.to_vec()));
        }
    }
    let seen = Arc::new(Seen(std::sync::Mutex::new(vec![])));
    let admin = FakeEmbedAdmin::new(&[EMBED], true);
    let mut f = embed_fixture(admin).await;
    f.relay = Arc::new(
        Arc::try_unwrap(f.relay)
            .ok()
            .unwrap()
            .with_result_observer(seen.clone()),
    );
    let r = exchange(&f.relay, embed_request(&f.cred)).await;
    assert_eq!(status(&r), 200, "{}", text(&r));
    let got = seen.0.lock().unwrap().clone();
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].0, "/api/v1/embeddings");
    assert_eq!(got[0].1, EMBED);
    assert_eq!(got[0].2, r, "the observer sees what the guest got");
    // GET /models is not watched
    let m = exchange(
        &f.relay,
        with_preamble(&f.cred, b"GET /api/v1/models HTTP/1.1\r\nHost: x\r\n\r\n"),
    )
    .await;
    assert_eq!(status(&m), 200);
    assert_eq!(seen.0.lock().unwrap().len(), 1);
}

/// Agents read refusals at runtime: the machine token stays the first line,
/// and a `hint:` line says what to do instead (here, the routes that exist).
#[test]
fn a_route_refusal_keeps_its_token_line_and_names_the_routes_that_exist() {
    let r = String::from_utf8(
        crate::Refusal::with(403, "route-not-allowed", "/api/v1/tokenize").response(),
    )
    .unwrap();
    let body = r.split("\r\n\r\n").nth(1).unwrap();
    let mut lines = body.lines();
    assert_eq!(
        lines.next(),
        Some("refused:lemonade-relay:route-not-allowed:/api/v1/tokenize")
    );
    let hint = lines.next().unwrap();
    assert!(hint.starts_with("hint: "), "{hint}");
    assert!(hint.contains("POST /api/v1/chat/completions"), "{hint}");
}

/// A failed load says not to retry the same model; a loading model says when.
#[test]
fn busy_answers_carry_a_next_step_hint_by_reason() {
    let r = String::from_utf8(busy_response(&LoadBusy {
        reason: "load_floor:preload-failed:Big: catalog answered Some(500)".into(),
        retry_after_secs: 5,
    }))
    .unwrap();
    let v: serde_json::Value = serde_json::from_str(r.split("\r\n\r\n").nth(1).unwrap()).unwrap();
    assert!(
        v["hint"]
            .as_str()
            .unwrap()
            .contains("rather than retrying the same model")
    );
    assert!(crate::busy_hint("load_floor:preloading:M", 7).contains("after 7s"));
    assert!(crate::busy_hint("pool_busy:inflight:M", 3).contains("smaller role model"));
}

/// The not-a-role refusal names the models the agent may use instead and the
/// router, so it can switch without asking anyone.
#[tokio::test]
async fn a_not_a_role_hint_lists_the_role_models_and_the_router() {
    let admin = FakeChatAdmin::new(&[], true);
    let guard = ChatGuard::new(admin.clone(), chat_policy());
    let hint = guard.refusal_hint("not-a-role", "Bonsai-8B-gguf").await;
    let roles = chat_policy().roles;
    assert!(!roles.is_empty());
    for m in &roles {
        assert!(hint.contains(m.as_str()), "{m} missing from {hint}");
    }
    assert!(hint.contains("model=auto"), "{hint}");
    assert!(
        !hint.contains("Bonsai-8B-gguf, "),
        "the refused model is not offered back: {hint}"
    );
}

/// 2809-qnbf: `/api/v1/tokenize` stays OFF the allowlist. The router does not
/// ask it over the relay (TILLANDSIAS_LEMONADE_TRANSPORT=relay: it counts
/// locally, typed as an estimate), so the relay need not open a route whose
/// model-binding and load semantics Lemonade does not document.
#[test]
fn tokenize_is_not_an_allowed_route() {
    for m in ["POST", "GET"] {
        assert!(
            find_route(m, "/api/v1/tokenize").is_none(),
            "{m} /api/v1/tokenize admitted"
        );
        assert!(
            find_route(m, "/api/v1/detokenize").is_none(),
            "{m} /api/v1/detokenize admitted"
        );
    }
    let (path, _) = normalise_target("/api/v1/tokenize").expect("a plain path normalises");
    assert!(find_route("POST", &path).is_none());
}

// ORDER 2848-iybw: a host room check refuses a swap-in that does not fit.
struct Room(Option<bool>);
impl crate::RoomCheck for Room {
    fn fits(&self, _model: &str) -> Option<bool> {
        self.0
    }
    fn report(&self) -> Option<(Option<String>, u64)> {
        Some((Some("Qwen3-1.7B-GGUF".into()), 4_200))
    }
}

#[tokio::test]
async fn a_swap_in_larger_than_the_budget_is_pool_busy_low_memory_with_retry_after() {
    let admin = FakeChatAdmin::new(&[], true);
    let guard =
        ChatGuard::new(admin.clone(), chat_policy()).with_room_check(Arc::new(Room(Some(false))));
    let b = busy_of(
        guard
            .admit("Qwen3-4B-Instruct-2507-GGUF")
            .await
            .err()
            .expect("refused"),
    );
    assert_eq!(b.reason, "pool_busy:low-memory:Qwen3-4B-Instruct-2507-GGUF");
    assert!(b.retry_after_secs >= 1);
    assert!(admin.loads.lock().unwrap().is_empty(), "no load was sent");
    // Negative control: with room (or no measurement) it loads.
    for room in [Some(true), None] {
        let admin = FakeChatAdmin::new(&[], true);
        let guard =
            ChatGuard::new(admin.clone(), chat_policy()).with_room_check(Arc::new(Room(room)));
        assert!(
            guard.admit("Qwen3-4B-Instruct-2507-GGUF").await.is_ok(),
            "{room:?}"
        );
        assert_eq!(admin.loads.lock().unwrap().len(), 1, "{room:?}");
    }
}

#[test]
fn health_carries_the_residency_pick_only_when_the_host_has_one() {
    let body = r#"{"status":"ok"}"#.to_string();
    let v: serde_json::Value = serde_json::from_str(&crate::health_with_residency(
        body.clone(),
        Some((Some("Qwen3-1.7B-GGUF".into()), 4_200)),
    ))
    .unwrap();
    assert_eq!(v["tillandsias_home_model"], "Qwen3-1.7B-GGUF");
    assert_eq!(v["tillandsias_budget_mib"], 4_200);
    let v: serde_json::Value = serde_json::from_str(&crate::health_with_residency(
        body.clone(),
        Some((None, 900)),
    ))
    .unwrap();
    assert!(v["tillandsias_home_model"].is_null(), "embedder only");
    assert_eq!(crate::health_with_residency(body.clone(), None), body);
}

struct FixedRam;
impl crate::memory::HostRamMeter for FixedRam {
    fn measure(&self) -> Option<crate::memory::HostRam> {
        Some(crate::memory::HostRam {
            total_mib: 63_097,
            available_mib: 8_816,
        })
    }
}

/// Order 2918-gnyp: a relay with a RAM meter adds the host's memory and each
/// resident's context to /health; one without adds neither block nor traffic.
#[tokio::test]
async fn get_health_carries_host_memory_and_ctx_when_a_meter_is_installed() {
    // One body answers both upstream reads: /health and /system-stats.
    const BOTH: &str = r#"{"status":"ok","all_models_loaded":[{"model_name":"M","device":"gpu","recipe_options":{"ctx_size":65536,"llamacpp_args":"--secret"}}],"gpus":[{"memory_type":"shared","memory_total_gb":47.4482421875,"memory_used_gb":27.45}]}"#;
    for metered in [true, false] {
        let mut config = RelayConfig::tray_default();
        config.upstream = stub_catalog(BOTH).await;
        let lanes = Arc::new(LaneRegistry::default());
        let cred = lanes.mint("forge-doris-memory");
        let mut relay = Relay::new(config, lanes, Arc::new(StaticCatalog(vec![])));
        if metered {
            relay = relay.with_host_ram(Arc::new(FixedRam));
        }
        let get = b"GET /api/v1/health HTTP/1.1\r\nHost: x\r\n\r\n";
        let reply = exchange(&Arc::new(relay), with_preamble(&cred, get)).await;
        let t = text(&reply);
        let v: serde_json::Value =
            serde_json::from_str(&t[t.find("\r\n\r\n").unwrap() + 4..]).unwrap();
        assert_eq!(v["all_models_loaded"][0]["ctx_size"], 65_536, "{t}");
        assert_eq!(v["all_models_loaded"][0]["device"], "gpu", "{t}");
        assert!(!t.contains("secret"), "{t}");
        if metered {
            assert_eq!(v["tillandsias_memory"]["gpus"][0]["free_mib"], 3_958);
        } else {
            assert!(v.get("tillandsias_memory").is_none(), "{t}");
        }
    }
}

/// 3010-7cev: an upstream that takes the request and stays silent, as Lemonade
/// does while it reads a long prompt, then reports when its caller hangs up.
#[tokio::test]
async fn a_caller_that_leaves_before_the_first_token_frees_the_upstream() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut config = RelayConfig::tray_default();
    config.upstream = listener.local_addr().unwrap();
    let (got_tx, got_rx) = tokio::sync::oneshot::channel();
    let (gone_tx, gone_rx) = tokio::sync::oneshot::channel();
    tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut buf = vec![0u8; 4096];
        assert!(sock.read(&mut buf).await.unwrap() > 0);
        let _ = got_tx.send(());
        while matches!(sock.read(&mut buf).await, Ok(n) if n > 0) {}
        let _ = gone_tx.send(());
    });
    let lanes = Arc::new(LaneRegistry::default());
    let cred = lanes.mint("forge-doris-1");
    let catalog = Arc::new(StaticCatalog(vec![APPROVED.to_string()]));
    let relay = Arc::new(Relay::new(config, lanes, catalog));
    let (mut client, server) = tokio::io::duplex(64 * 1024);
    let task = tokio::spawn(async move { relay.serve_connection(server).await });
    let body = format!("{{\"model\":\"{APPROVED}\",\"stream\":true}}");
    let raw = with_preamble(&cred, &post_json("/api/v1/chat/completions", &body, ""));
    client.write_all(&raw).await.unwrap();
    got_rx.await.unwrap();
    drop(client);
    let wait = std::time::Duration::from_secs(1);
    assert!(
        tokio::time::timeout(wait, gone_rx).await.is_ok(),
        "the upstream connection outlived the caller"
    );
    assert!(tokio::time::timeout(wait, task).await.is_ok());
}

/// Bytes that arrive while the caller waits do not end its turn (3010-7cev).
#[tokio::test]
async fn bytes_sent_while_waiting_do_not_end_the_turn() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut config = RelayConfig::tray_default();
    config.upstream = listener.local_addr().unwrap();
    let (got_tx, got_rx) = tokio::sync::oneshot::channel();
    let (go_tx, go_rx) = tokio::sync::oneshot::channel::<()>();
    tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut buf = vec![0u8; 4096];
        assert!(sock.read(&mut buf).await.unwrap() > 0);
        let _ = got_tx.send(());
        let _ = go_rx.await;
        let _ = sock
            .write_all(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\ndone")
            .await;
        let _ = sock.shutdown().await;
    });
    let lanes = Arc::new(LaneRegistry::default());
    let cred = lanes.mint("forge-doris-1");
    let catalog = Arc::new(StaticCatalog(vec![APPROVED.to_string()]));
    let relay = Arc::new(Relay::new(config, lanes, catalog));
    // Smaller than what is sent below, so the write ends only once it is read.
    let (mut client, server) = tokio::io::duplex(1024);
    let task = tokio::spawn(async move { relay.serve_connection(server).await });
    let body = format!("{{\"model\":\"{APPROVED}\"}}");
    let raw = with_preamble(&cred, &post_json("/api/v1/completions", &body, ""));
    client.write_all(&raw).await.unwrap();
    got_rx.await.unwrap();
    client.write_all(&[b'x'; 8 * 1024]).await.unwrap();
    go_tx.send(()).unwrap();
    let mut out = Vec::new();
    client.read_to_end(&mut out).await.unwrap();
    assert!(text(&out).ends_with("done"), "{}", text(&out));
    task.await.unwrap();
}

/// The relay outlives its reply until the caller closes: an hvsocket dropped
/// right after the last write loses what the guest has not read yet. A caller
/// that never closes is let go after the bounded wait.
#[tokio::test]
async fn a_served_connection_waits_for_the_caller_to_close_first() {
    for caller_closes in [true, false] {
        let fx = fixture().await;
        let relay = fx.relay.clone();
        let (mut client, server) = tokio::io::duplex(64 * 1024);
        let task = tokio::spawn(async move { relay.serve_connection(server).await });
        let body = format!("{{\"model\":\"{APPROVED}\",\"input\":\"x\"}}");
        let raw = with_preamble(&fx.cred, &post_json("/api/v1/embeddings", &body, ""));
        client.write_all(&raw).await.unwrap();
        let mut out = Vec::new();
        client.read_to_end(&mut out).await.unwrap();
        assert!(text(&out).starts_with("HTTP/1.1 200"), "{}", text(&out));
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert!(!task.is_finished(), "the relay closed before its caller");
        let within = if caller_closes {
            drop(client);
            std::time::Duration::from_secs(1)
        } else {
            CALLER_CLOSE_WAIT + std::time::Duration::from_secs(2)
        };
        assert!(tokio::time::timeout(within, task).await.is_ok());
    }
}
