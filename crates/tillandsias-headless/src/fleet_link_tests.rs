use super::*;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use tillandsias_secure_channel::secure_stream::static_fingerprint;
use tokio::io::{DuplexStream, duplex};
use tokio::sync::oneshot;

use crate::msg_identity::Peer;

const OFFERED: &str = "Qwen4-35B-A3B-GGUF";
const SOON: Duration = Duration::from_secs(5);

fn peer(host: &str, key: &StaticKeypair) -> Peer {
    Peer {
        host: host.into(),
        noise_pub: *key.public(),
        noise_fp: static_fingerprint(key.public()),
    }
}

fn trusts(peers: &[(&str, &StaticKeypair)]) -> PeerDirectory {
    PeerDirectory {
        peers: peers.iter().map(|(h, k)| peer(h, k)).collect(),
        refusals: Vec::new(),
    }
}

/// A model server: hands out one duplex per open, or refuses.
struct Server {
    opened: AtomicUsize,
    conns: Mutex<Vec<DuplexStream>>,
    refuse: Option<Unavailable>,
}

impl Upstream for Server {
    type Stream = DuplexStream;
    async fn open(&self, _model: &str) -> Result<DuplexStream, Unavailable> {
        if let Some(why) = self.refuse {
            return Err(why);
        }
        self.opened.fetch_add(1, Ordering::SeqCst);
        let (ours, theirs) = duplex(64 * 1024);
        self.conns.lock().unwrap().push(theirs);
        Ok(ours)
    }
}

struct Pair {
    serving: Arc<Serving>,
    server: Arc<Server>,
    caller: StaticKeypair,
    caller_trusts: PeerDirectory,
}

/// doris serves one model to macuahuitl.
fn pair(refuse: Option<Unavailable>) -> Pair {
    let doris = StaticKeypair::generate().unwrap();
    let caller = StaticKeypair::generate().unwrap();
    let caller_trusts = trusts(&[("doris", &doris)]);
    let offers = HashMap::from([(
        "macuahuitl".to_string(),
        Offer::new([OFFERED.to_string()], 1),
    )]);
    Pair {
        serving: Arc::new(Serving {
            peers: trusts(&[("macuahuitl", &caller)]),
            key: doris,
            offers,
        }),
        server: Arc::new(Server {
            opened: AtomicUsize::new(0),
            conns: Mutex::new(Vec::new()),
            refuse,
        }),
        caller,
        caller_trusts,
    }
}

type Task = tokio::task::JoinHandle<Result<Served, String>>;

impl Pair {
    fn serve(&self) -> (DuplexStream, Task) {
        let (near, far) = duplex(64 * 1024);
        let (serving, server) = (self.serving.clone(), self.server.clone());
        let task = tokio::spawn(async move { serve_peer(far, &serving, &*server).await });
        (near, task)
    }

    async fn link(&self) -> (EncryptedStream<DuplexStream>, Task) {
        let (near, task) = self.serve();
        let link = dial_peer(near, &self.caller, &self.caller_trusts, "doris")
            .await
            .unwrap();
        (link, task)
    }

    /// Send `raw` and read the whole reply.
    async fn exchange(&self, raw: &str) -> (String, Served) {
        let (mut link, task) = self.link().await;
        link.write_all(raw.as_bytes()).await.unwrap();
        link.flush().await.unwrap();
        let mut out = Vec::new();
        let _ = link.read_to_end(&mut out).await;
        (
            String::from_utf8(out).unwrap(),
            task.await.unwrap().unwrap(),
        )
    }

    /// The model server's end of the latest connection.
    async fn conn(&self) -> DuplexStream {
        let found = async {
            loop {
                if let Some(c) = self.server.conns.lock().unwrap().pop() {
                    return c;
                }
                tokio::task::yield_now().await;
            }
        };
        tokio::time::timeout(SOON, found).await.expect("opened")
    }
}

fn post(path: &str, body: &str) -> String {
    format!(
        "POST {path} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer secret\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )
}

async fn read_until(s: &mut DuplexStream, end: &str) -> String {
    let mut got = Vec::new();
    let mut b = [0u8; 1024];
    while !got.ends_with(end.as_bytes()) {
        let n = tokio::time::timeout(SOON, s.read(&mut b))
            .await
            .expect("in time")
            .unwrap();
        assert!(n > 0, "closed after {}", String::from_utf8_lossy(&got));
        got.extend_from_slice(&b[..n]);
    }
    String::from_utf8(got).unwrap()
}

#[tokio::test]
async fn an_offered_model_answers_both_kinds_of_prompt_unchanged() {
    for (path, want) in [
        ("/v1/completions", "/api/v1/completions"),
        ("/v1/chat/completions", "/api/v1/chat/completions"),
    ] {
        let p = pair(None);
        let body = format!("{{\"model\":\"{OFFERED}\",\"prompt\":\"  a = b :::\"}}");
        let (mut link, task) = p.link().await;
        link.write_all(post(path, &body).as_bytes()).await.unwrap();
        link.flush().await.unwrap();
        let mut server = p.conn().await;
        let seen = read_until(&mut server, &body).await;
        assert!(seen.starts_with(&format!("POST {want} HTTP/1.1\r\n")));
        assert!(!seen.contains("secret"), "only type and length go on");
        server
            .write_all(b"HTTP/1.1 200 OK\r\n\r\nexact")
            .await
            .unwrap();
        drop(server);
        let mut out = String::new();
        link.read_to_string(&mut out).await.unwrap();
        assert!(out.ends_with("exact"));
        let served = task.await.unwrap().unwrap();
        assert_eq!(served.peer, "macuahuitl");
        assert_eq!(served.model, OFFERED);
        assert_eq!(served.outcome, Outcome::Answered);
        assert_eq!(served.answer_bytes, out.len() as u64);
    }
}

#[tokio::test]
async fn a_host_with_no_landed_key_or_no_offer_gets_no_answer() {
    let p = pair(None);
    let stranger = StaticKeypair::generate().unwrap();
    let (near, task) = p.serve();
    let raw = post("/v1/completions", &format!("{{\"model\":\"{OFFERED}\"}}"));
    if let Ok(mut link) = dial_peer(near, &stranger, &p.caller_trusts, "doris").await {
        let _ = link.write_all(raw.as_bytes()).await;
        let mut out = Vec::new();
        let _ = link.read_to_end(&mut out).await;
        assert!(out.is_empty());
    }
    let why = task.await.unwrap().unwrap_err();
    assert!(why.starts_with("refused:msg:unknown-peer:"), "{why}");

    // A trusted host that this one offers nothing.
    let mut p = pair(None);
    Arc::get_mut(&mut p.serving).unwrap().offers.clear();
    let (near, task) = p.serve();
    let _link = dial_peer(near, &p.caller, &p.caller_trusts, "doris").await;
    let why = task.await.unwrap().unwrap_err();
    assert_eq!(why, "refused:fleet:nothing-offered:macuahuitl");
    assert_eq!(p.server.opened.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn what_is_not_offered_is_refused_and_the_model_server_sees_nothing() {
    let p = pair(None);
    let ok = format!("{{\"model\":\"{OFFERED}\"}}");
    let long = format!(
        "POST /v1/completions HTTP/1.1\r\nContent-Length: {}\r\n\r\n",
        MAX_BODY + 1
    );
    let two = format!(
        "POST /v1/completions HTTP/1.1\r\nContent-Length: 3\r\nContent-Length: {}\r\n\r\n{ok}",
        ok.len()
    );
    let chunked =
        "POST /v1/completions HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".to_string();
    let twice = format!("{{\"model\":\"{OFFERED}\",\"model\":\"Other\"}}");
    for (raw, status, token) in [
        (post("/api/v1/load", &ok), "403", "route"),
        (post("/v1/completions?x=1", &ok), "403", "route"),
        (post("/v1/embeddings", &ok), "403", "route"),
        ("GET /api/v1/health HTTP/1.1\r\n\r\n".into(), "403", "route"),
        (
            post("/v1/completions", "{\"model\":\"Other\"}"),
            "404",
            "model-not-offered",
        ),
        (post("/v1/completions", &twice), "400", "body"),
        (post("/v1/completions", "not json"), "400", "body"),
        (long, "413", "too-large"),
        (two, "400", "head"),
        (chunked, "400", "head"),
    ] {
        let (reply, served) = p.exchange(&raw).await;
        assert!(
            reply.starts_with(&format!("HTTP/1.1 {status} ")),
            "{raw}: {reply}"
        );
        assert!(
            reply.contains(&format!("refused:fleet:{token}\"")),
            "{raw}: {reply}"
        );
        let body: serde_json::Value =
            serde_json::from_str(reply.split("\r\n\r\n").nth(1).unwrap()).unwrap();
        let message = body["error"]["message"].as_str().unwrap();
        let remedy = message.split_once(": ").map(|(_, r)| r).unwrap_or("");
        assert!(
            ["GET /v1/models", "POST /v1/", "send ", "Send "]
                .iter()
                .any(|w| remedy.contains(w)),
            "{raw}: a refusal must name what to send instead: {message}"
        );
        assert!(matches!(served.outcome, Outcome::Refused(_)));
        assert_eq!(served.model, "-");
    }
    assert_eq!(p.server.opened.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn the_list_holds_only_what_is_offered() {
    let p = pair(None);
    let (reply, served) = p.exchange("GET /v1/models HTTP/1.1\r\n\r\n").await;
    let body: serde_json::Value =
        serde_json::from_str(reply.split("\r\n\r\n").nth(1).unwrap()).unwrap();
    assert_eq!(body["data"].as_array().unwrap().len(), 1);
    assert_eq!(body["data"][0]["id"], OFFERED);
    assert_eq!(served.outcome, Outcome::Answered);
    assert_eq!(p.server.opened.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn local_work_and_a_full_offer_answer_busy() {
    let raw = post("/v1/completions", &format!("{{\"model\":\"{OFFERED}\"}}"));
    let p = pair(Some(Unavailable::Busy));
    let (reply, _) = p.exchange(&raw).await;
    assert!(reply.starts_with("HTTP/1.1 503 ") && reply.contains("Retry-After: 30"));
    let p = pair(Some(Unavailable::Down));
    let (reply, _) = p.exchange(&raw).await;
    assert!(reply.starts_with("HTTP/1.1 502 "), "{reply}");

    let p = pair(None);
    let (mut first, task) = p.link().await;
    first.write_all(raw.as_bytes()).await.unwrap();
    first.flush().await.unwrap();
    let held = p.conn().await;
    let (reply, served) = p.exchange(&raw).await;
    assert!(reply.starts_with("HTTP/1.1 503 "), "{reply}");
    assert_eq!(served.outcome, Outcome::Refused("refused:fleet:busy"));
    assert_eq!(p.server.opened.load(Ordering::SeqCst), 1);
    // The place is free again once the first answer ends.
    drop(held);
    task.await.unwrap().unwrap();
    assert_eq!(
        p.serving.offers["macuahuitl"].answers.available_permits(),
        1
    );
}

#[tokio::test]
async fn a_peer_that_leaves_a_silent_model_ends_the_request() {
    let p = pair(None);
    let body = format!("{{\"model\":\"{OFFERED}\"}}");
    let (mut link, task) = p.link().await;
    link.write_all(post("/v1/chat/completions", &body).as_bytes())
        .await
        .unwrap();
    link.flush().await.unwrap();
    let mut server = p.conn().await;
    read_until(&mut server, &body).await;
    drop(link);
    let mut b = [0u8; 8];
    let closed = tokio::time::timeout(Duration::from_secs(1), server.read(&mut b)).await;
    assert_eq!(closed.expect("closed at once").unwrap(), 0);
    assert_eq!(task.await.unwrap().unwrap().outcome, Outcome::PeerLeft);
}

#[tokio::test]
async fn one_trusted_host_cannot_answer_for_another() {
    let p = pair(None);
    let mut both = trusts(&[("doris", &p.serving.key)]);
    both.peers
        .push(peer("lenovinha", &StaticKeypair::generate().unwrap()));
    let (near, _task) = p.serve();
    let why = dial_peer(near, &p.caller, &both, "lenovinha")
        .await
        .err()
        .unwrap();
    assert_eq!(why, "refused:fleet:wrong-peer:doris");
}

#[tokio::test]
async fn the_path_between_the_hosts_sees_no_text() {
    let p = pair(None);
    let (near, mut wire_a) = duplex(64 * 1024);
    let (mut wire_b, far) = duplex(64 * 1024);
    let (serving, server) = (p.serving.clone(), p.server.clone());
    tokio::spawn(async move { serve_peer(far, &serving, &*server).await });
    let (tx, rx) = oneshot::channel();
    tokio::spawn(async move {
        let mut seen = Vec::new();
        let (mut a, mut b) = ([0u8; 4096], [0u8; 4096]);
        loop {
            tokio::select! {
                n = wire_a.read(&mut a) => match n {
                    Ok(n) if n > 0 => { seen.extend_from_slice(&a[..n]); wire_b.write_all(&a[..n]).await.unwrap(); }
                    _ => break,
                },
                n = wire_b.read(&mut b) => match n {
                    Ok(n) if n > 0 => { seen.extend_from_slice(&b[..n]); wire_a.write_all(&b[..n]).await.unwrap(); }
                    _ => break,
                },
            }
        }
        let _ = tx.send(seen);
    });
    let mut link = dial_peer(near, &p.caller, &p.caller_trusts, "doris")
        .await
        .unwrap();
    let body = format!("{{\"model\":\"{OFFERED}\",\"prompt\":\"proof-state\"}}");
    link.write_all(post("/v1/completions", &body).as_bytes())
        .await
        .unwrap();
    link.flush().await.unwrap();
    let mut server = p.conn().await;
    read_until(&mut server, &body).await;
    server.write_all(b"tactic-text").await.unwrap();
    drop(server);
    let mut out = String::new();
    link.read_to_string(&mut out).await.unwrap();
    assert_eq!(out, "tactic-text");
    drop(link);
    let seen = tokio::time::timeout(SOON, rx).await.unwrap().unwrap();
    assert!(seen.len() > body.len());
    for text in ["proof-state", "tactic-text", OFFERED, "HTTP/1.1"] {
        assert!(
            !seen.windows(text.len()).any(|w| w == text.as_bytes()),
            "{text}"
        );
    }
}

#[tokio::test]
async fn the_using_end_carries_a_turn_and_says_so_when_the_peer_is_away() {
    let p = pair(None);
    let (near, _task) = p.serve();
    let (mut router, local) = duplex(64 * 1024);
    let caller = StaticKeypair::from_private(*p.caller.private_bytes());
    let peers = trusts(&[("doris", &p.serving.key)]);
    let carried =
        tokio::spawn(async move { carry(local, Ok(near), &caller, &peers, "doris").await });
    let body = format!("{{\"model\":\"{OFFERED}\"}}");
    router
        .write_all(post("/v1/completions", &body).as_bytes())
        .await
        .unwrap();
    let mut server = p.conn().await;
    read_until(&mut server, &body).await;
    server
        .write_all(b"HTTP/1.1 200 OK\r\n\r\nexact")
        .await
        .unwrap();
    drop(server);
    let mut out = String::new();
    router.read_to_string(&mut out).await.unwrap();
    assert!(out.ends_with("exact"));
    drop(router);
    carried.await.unwrap().unwrap();

    let (mut router, local) = duplex(4096);
    let gone: io::Result<DuplexStream> = Err(io::ErrorKind::ConnectionRefused.into());
    let why = carry(local, gone, &p.caller, &p.caller_trusts, "doris")
        .await
        .unwrap_err();
    assert!(why.starts_with("refused:fleet:unreachable:"));
    let mut out = String::new();
    router.read_to_string(&mut out).await.unwrap();
    assert!(out.starts_with("HTTP/1.1 503 ") && out.contains("refused:fleet:peer-away"));
}
