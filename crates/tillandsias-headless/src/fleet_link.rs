//! One fleet host's models, offered to another (order 3014-tgqs).
//!
//! DARK: nothing calls this yet, so no host listens or dials because of it.
//!
//! Two hosts speak HTTP inside a Noise XX stream whose two ends are pinned to
//! landed files in `plan/fleet/peers/` ([`crate::msg_identity`]). This module
//! is both ends of that stream, over any byte stream. The container that joins
//! the hosts' network only forwards bytes to this process, so it holds no key
//! and sees no prompt.
//!
//! The serving end gives a peer less than a local forge gets:
//!
//! 1. The peer's key is checked before one request byte is read. A host with a
//!    landed key but no [`Offer`] is closed without an answer.
//! 2. Three routes: the list of offered models, chat completions and raw
//!    completions. The list is built from the offer, never from the server.
//! 3. The request is rebuilt: only its content type and body go on.
//! 4. A peer may hold as many answers at once as its offer says. One more is
//!    told to come back later, not queued.
//! 5. [`Upstream::open`] may answer busy. That is where local work goes first.
//! 6. A peer that leaves ends its request, as in the relay (3010-7cev).
//!
//! What is logged is [`Served`]: who, which model, how much. Never the text.
//!
//! @trace order:3014-tgqs, order:3006-bqxi, spec:inference-policy-router

#![cfg_attr(not(test), allow(dead_code))]

use std::collections::{BTreeSet, HashMap};
use std::future::Future;
use std::io;
use std::sync::Arc;
use std::time::Duration;

use serde::Deserialize;
use tillandsias_secure_channel::secure_stream::{
    EncryptedStream, StaticKeypair, client_handshake_xx, server_handshake_xx,
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::Semaphore;

use crate::msg_identity::PeerDirectory;

/// From the first byte to a whole request: the handshake, then head and body.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);
/// The longest one answer may take, as in the local relay.
const TOTAL_TIMEOUT: Duration = Duration::from_secs(30 * 60);
const MAX_HEAD: usize = 16 * 1024;
const MAX_BODY: usize = 1024 * 1024;
const MAX_HEADERS: usize = 32;
/// What a peer that must wait is told to wait, in seconds.
const RETRY_AFTER_S: u32 = 30;

/// What this host lets one peer use.
pub(crate) struct Offer {
    models: BTreeSet<String>,
    answers: Arc<Semaphore>,
}

impl Offer {
    /// `at_once`: how many answers the peer may hold at the same time.
    pub(crate) fn new(models: impl IntoIterator<Item = String>, at_once: usize) -> Self {
        Self {
            models: models.into_iter().collect(),
            answers: Arc::new(Semaphore::new(at_once)),
        }
    }
}

/// This host's key, the hosts it trusts and what it offers each by name.
pub(crate) struct Serving {
    pub key: StaticKeypair,
    pub peers: PeerDirectory,
    pub offers: HashMap<String, Offer>,
}

/// Why the model server takes no request now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Unavailable {
    /// Local work needs the GPU, or the model is not loaded. A peer loads nothing.
    Busy,
    /// The model server does not answer.
    Down,
}

/// Opens one connection to this host's model server, for one model.
pub(crate) trait Upstream: Send + Sync {
    type Stream: AsyncRead + AsyncWrite + Unpin + Send;
    fn open(&self, model: &str) -> impl Future<Output = Result<Self::Stream, Unavailable>> + Send;
}

/// How one peer connection ended. Counts and names only.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Served {
    pub peer: String,
    pub model: String,
    pub outcome: Outcome,
    pub answer_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Outcome {
    /// The model server finished its answer, or the list was sent.
    Answered,
    /// The peer closed its connection first.
    PeerLeft,
    /// The model server's connection broke, or the answer took too long.
    Broken,
    /// Refused, with the token the peer was given.
    Refused(&'static str),
}

struct Refusal {
    status: &'static str,
    token: &'static str,
    retry: bool,
}

const fn no(status: &'static str, token: &'static str) -> Refusal {
    Refusal {
        status,
        token,
        retry: false,
    }
}

const BUSY: Refusal = Refusal {
    status: "503 Service Unavailable",
    token: "refused:fleet:busy",
    retry: true,
};

enum Request {
    Models,
    Answer {
        path: &'static str,
        model: String,
        body: Vec<u8>,
    },
}

/// Only the field the link needs. serde refuses a second `model` key, which
/// two JSON readers could otherwise resolve differently.
#[derive(Deserialize)]
struct Named {
    model: String,
}

/// Serve one connection from another host. `Err` is a connection that ended
/// before a request was read: the peer got no answer, and nothing was opened.
pub(crate) async fn serve_peer<S, U>(
    stream: S,
    serving: &Serving,
    upstream: &U,
) -> Result<Served, String>
where
    S: AsyncRead + AsyncWrite + Unpin,
    U: Upstream,
{
    let mut admitted = None;
    let handshake = server_handshake_xx(stream, &serving.key, |k: &[u8; 32]| {
        let peer = serving.peers.admit(k)?;
        let offer = serving
            .offers
            .get(&peer.host)
            .ok_or_else(|| format!("refused:fleet:nothing-offered:{}", peer.host))?;
        admitted = Some((peer.host, offer));
        Ok(())
    });
    let mut link = tokio::time::timeout(HANDSHAKE_TIMEOUT, handshake)
        .await
        .map_err(|_| "refused:fleet:handshake-timeout".to_string())?
        .map_err(|e| e.to_string())?;
    let (peer, offer) = admitted.ok_or("refused:fleet:not-admitted")?;
    let done = |model: &str, outcome: Outcome, answer_bytes: u64| {
        Ok(Served {
            peer: peer.clone(),
            model: model.to_string(),
            outcome,
            answer_bytes,
        })
    };

    let request = match tokio::time::timeout(REQUEST_TIMEOUT, read_request(&mut link)).await {
        Ok(Ok(Ok(r))) => r,
        Ok(Ok(Err(refusal))) => {
            refuse(&mut link, &refusal).await;
            return done("-", Outcome::Refused(refusal.token), 0);
        }
        Ok(Err(_)) | Err(_) => return done("-", Outcome::PeerLeft, 0),
    };
    let (path, model, body) = match request {
        Request::Models => {
            let data: Vec<_> = offer
                .models
                .iter()
                .map(|id| serde_json::json!({ "id": id, "object": "model" }))
                .collect();
            let list = serde_json::json!({ "object": "list", "data": data }).to_string();
            let sent = send(&mut link, "200 OK", "", &list).await;
            return match sent {
                Ok(()) => done("-", Outcome::Answered, list.len() as u64),
                Err(_) => done("-", Outcome::PeerLeft, 0),
            };
        }
        Request::Answer { path, model, body } => (path, model, body),
    };
    if !offer.models.contains(&model) {
        let refusal = no("404 Not Found", "refused:fleet:model-not-offered");
        refuse(&mut link, &refusal).await;
        // The name is the peer's own text, so it is not logged.
        return done("-", Outcome::Refused(refusal.token), 0);
    }
    let Ok(_held) = offer.answers.clone().try_acquire_owned() else {
        refuse(&mut link, &BUSY).await;
        return done(&model, Outcome::Refused(BUSY.token), 0);
    };

    let mut server = match upstream.open(&model).await {
        Ok(s) => s,
        Err(why) => {
            let refusal = match why {
                Unavailable::Busy => BUSY,
                Unavailable::Down => no("502 Bad Gateway", "refused:fleet:model-server-down"),
            };
            refuse(&mut link, &refusal).await;
            return done(&model, Outcome::Refused(refusal.token), 0);
        }
    };
    let head = format!(
        "POST {path} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    if server.write_all(head.as_bytes()).await.is_err()
        || server.write_all(&body).await.is_err()
        || server.flush().await.is_err()
    {
        let refusal = no("502 Bad Gateway", "refused:fleet:model-server-down");
        refuse(&mut link, &refusal).await;
        return done(&model, Outcome::Refused(refusal.token), 0);
    }
    let mut bytes = 0u64;
    let outcome = tokio::time::timeout(
        TOTAL_TIMEOUT,
        pass_answer(&mut server, &mut link, &mut bytes),
    )
    .await
    .unwrap_or(Outcome::Broken);
    // Closing the server's connection is what stops a generation.
    drop(server);
    let _ = link.shutdown().await;
    done(&model, outcome, bytes)
}

/// The answer, byte for byte, until either end closes. The peer's side is
/// watched too: a server reading a long prompt writes nothing, so a peer that
/// left would otherwise go unseen.
async fn pass_answer<A, B>(server: &mut A, link: &mut B, bytes: &mut u64) -> Outcome
where
    A: AsyncRead + Unpin,
    B: AsyncRead + AsyncWrite + Unpin,
{
    let mut chunk = vec![0u8; 16 * 1024];
    let mut extra = [0u8; 256];
    loop {
        tokio::select! {
            biased;
            got = server.read(&mut chunk) => match got {
                Ok(0) => return Outcome::Answered,
                Ok(n) => {
                    if link.write_all(&chunk[..n]).await.is_err() || link.flush().await.is_err() {
                        return Outcome::PeerLeft;
                    }
                    *bytes += n as u64;
                }
                Err(_) => return Outcome::Broken,
            },
            more = link.read(&mut extra) => {
                if !matches!(more, Ok(n) if n > 0) {
                    return Outcome::PeerLeft;
                }
            }
        }
    }
}

/// Read one request. The outer error is a closed connection, the inner one a
/// request this link does not carry.
async fn read_request<S: AsyncRead + Unpin>(link: &mut S) -> io::Result<Result<Request, Refusal>> {
    let mut buf = Vec::with_capacity(4096);
    let mut chunk = [0u8; 4096];
    let (path, need, at) = loop {
        let n = link.read(&mut chunk).await?;
        if n == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        buf.extend_from_slice(&chunk[..n]);
        let mut headers = [httparse::EMPTY_HEADER; MAX_HEADERS];
        let mut req = httparse::Request::new(&mut headers);
        match req.parse(&buf) {
            Ok(httparse::Status::Complete(at)) => {
                let path = match (req.method, req.path) {
                    (Some("GET"), Some("/v1/models" | "/api/v1/models")) => {
                        return Ok(Ok(Request::Models));
                    }
                    (Some("POST"), Some("/v1/chat/completions" | "/api/v1/chat/completions")) => {
                        "/api/v1/chat/completions"
                    }
                    (Some("POST"), Some("/v1/completions" | "/api/v1/completions")) => {
                        "/api/v1/completions"
                    }
                    _ => return Ok(Err(no("403 Forbidden", "refused:fleet:route"))),
                };
                match body_length(req.headers) {
                    Ok(need) => break (path, need, at),
                    Err(refusal) => return Ok(Err(refusal)),
                }
            }
            Ok(httparse::Status::Partial) if buf.len() <= MAX_HEAD => {}
            _ => return Ok(Err(no("400 Bad Request", "refused:fleet:head"))),
        }
    };
    let mut body = buf.split_off(at);
    while body.len() < need {
        let n = link.read(&mut chunk).await?;
        if n == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        body.extend_from_slice(&chunk[..n]);
    }
    if body.len() > need {
        return Ok(Err(no("400 Bad Request", "refused:fleet:one-request")));
    }
    Ok(match serde_json::from_slice::<Named>(&body) {
        Ok(named) => Ok(Request::Answer {
            path,
            model: named.model,
            body,
        }),
        Err(_) => Err(no("400 Bad Request", "refused:fleet:body")),
    })
}

/// The one stated body length. Two lengths, or a transfer encoding, could be
/// read differently by the model server, so both are refused.
fn body_length(headers: &[httparse::Header<'_>]) -> Result<usize, Refusal> {
    let mut length = None;
    for h in headers {
        if h.name.eq_ignore_ascii_case("transfer-encoding")
            || h.name.eq_ignore_ascii_case("upgrade")
        {
            return Err(no("400 Bad Request", "refused:fleet:head"));
        }
        if h.name.eq_ignore_ascii_case("content-length") {
            let digits = std::str::from_utf8(h.value).unwrap_or("");
            let stated = digits.bytes().all(|b| b.is_ascii_digit());
            match digits.parse::<usize>() {
                Ok(n) if stated && length.is_none() => length = Some(n),
                _ => return Err(no("400 Bad Request", "refused:fleet:head")),
            }
        }
    }
    match length {
        Some(n) if n <= MAX_BODY => Ok(n),
        Some(_) => Err(no("413 Content Too Large", "refused:fleet:too-large")),
        None => Err(no("411 Length Required", "refused:fleet:head")),
    }
}

/// What to do instead, for each refusal a caller can read. The operator's rule
/// (2026-12-20): a refusal names the way that works, not only the failure.
fn remedy(token: &str) -> &'static str {
    match token {
        "refused:fleet:busy" => {
            "this host is using that model for its own work. Try again after the Retry-After seconds, or run the turn on your own host"
        }
        "refused:fleet:peer-away" => {
            "the other host cannot be reached now. Run the turn on this host"
        }
        "refused:fleet:model-not-offered" => {
            "this host does not offer that model to you. Pick one from GET /v1/models"
        }
        "refused:fleet:model-server-down" => {
            "this host's model server is not answering. Try another host, or run the turn on your own"
        }
        "refused:fleet:route" => {
            "this link carries only GET /v1/models, POST /v1/chat/completions and POST /v1/completions. Load and unload models on your own host"
        }
        "refused:fleet:too-large" => "the body is over 1 MiB. Send a shorter prompt",
        "refused:fleet:one-request" => {
            "send one request per connection, and open a new connection for the next"
        }
        "refused:fleet:body" => {
            "send a JSON body with one \"model\" field naming a model from GET /v1/models"
        }
        _ => "send one HTTP/1.1 request with a single Content-Length and no Transfer-Encoding",
    }
}

async fn refuse<S: AsyncWrite + Unpin>(link: &mut S, r: &Refusal) {
    let extra = if r.retry {
        format!("Retry-After: {RETRY_AFTER_S}\r\n")
    } else {
        String::new()
    };
    let message = format!("{}: {}", r.token, remedy(r.token));
    let body = serde_json::json!({ "error": { "type": r.token, "message": message } }).to_string();
    let _ = send(link, r.status, &extra, &body).await;
}

async fn send<S: AsyncWrite + Unpin>(
    link: &mut S,
    status: &str,
    extra: &str,
    body: &str,
) -> io::Result<()> {
    let reply = format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\
         {extra}Connection: close\r\n\r\n{body}",
        body.len()
    );
    link.write_all(reply.as_bytes()).await?;
    link.flush().await?;
    link.shutdown().await
}

/// The using end: prove this host's key and accept only the key of `want`. A
/// key that belongs to another trusted host is refused too, so one peer cannot
/// answer for another.
pub(crate) async fn dial_peer<S>(
    stream: S,
    key: &StaticKeypair,
    peers: &PeerDirectory,
    want: &str,
) -> Result<EncryptedStream<S>, String>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let handshake = client_handshake_xx(stream, key, |k: &[u8; 32]| {
        let got = peers.admit(k)?;
        if got.host == want {
            Ok(())
        } else {
            Err(format!("refused:fleet:wrong-peer:{}", got.host))
        }
    });
    tokio::time::timeout(HANDSHAKE_TIMEOUT, handshake)
        .await
        .map_err(|_| "refused:fleet:handshake-timeout".to_string())?
        .map_err(|e| e.to_string())
}

/// Carry one request of the local router to `want` and its answer back. With
/// no link the router gets a 503 at once, and runs the turn on this host.
pub(crate) async fn carry<L, S>(
    mut local: L,
    dialed: io::Result<S>,
    key: &StaticKeypair,
    peers: &PeerDirectory,
    want: &str,
) -> Result<(), String>
where
    L: AsyncRead + AsyncWrite + Unpin,
    S: AsyncRead + AsyncWrite + Unpin,
{
    let linked = match dialed {
        Ok(stream) => dial_peer(stream, key, peers, want).await,
        Err(e) => Err(format!("refused:fleet:unreachable:{}", e.kind())),
    };
    let mut link = match linked {
        Ok(link) => link,
        Err(why) => {
            let away = no("503 Service Unavailable", "refused:fleet:peer-away");
            refuse(&mut local, &away).await;
            return Err(why);
        }
    };
    tokio::io::copy_bidirectional(&mut local, &mut link)
        .await
        .map(|_| ())
        .map_err(|e| format!("broken:fleet:{}", e.kind()))
}

#[cfg(test)]
#[path = "fleet_link_tests.rs"]
mod tests;
