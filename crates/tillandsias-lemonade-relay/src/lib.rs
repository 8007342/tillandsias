//! The forge -> host Lemonade relay (order 2456-lrly).
//!
//! Forges run in the WSL2 guest and must reach the Lemonade Server on the
//! Windows host's `127.0.0.1:13305` WITHOUT ever reaching host localhost
//! directly. The guest's `tillandsias-lemonade-forwarder` answers as the
//! enclave alias `lemonade:13305` and carries each connection over hvsocket to
//! this relay, which applies the policy below and only then opens a TCP
//! connection to Lemonade.
//!
//! # Relay policy (the approved security spec)
//!
//! 1. **Upstream** is fixed at `127.0.0.1:13305`, from tray config only
//!    ([`RelayConfig::tray_default`]). Nothing the guest sends names a host or
//!    a port: the request target must be origin-form, and `Host` is rebuilt.
//! 2. **Paths** are an exact allowlist ([`ROUTES`]), matched after
//!    normalisation. `..`/`.` segments, any percent-encoded `/`, `\` or `.`,
//!    backslashes, and a query string on a body route are refused. Every other
//!    route (`/pull`, `/load`, `/unload`, `/delete`, `/install`, `/params`,
//!    `/system-info`, `/stats`, `/logs`, `/downloads`, admin routes,
//!    websockets) is a 403 with `refused:lemonade-relay:route-not-allowed:<path>`.
//! 3. **Models**: `model` in the JSON body must be in the approved set
//!    ([`approved_models`]: today, every model Lemonade reports downloaded;
//!    narrowed in that one function when a catalog exists). A duplicate
//!    top-level `model` key is refused. Multipart bodies must carry exactly
//!    one `model` part, and it must be approved.
//! 4. **`GET /api/v1/models`** is BUILT from the approved set; Lemonade's JSON
//!    is never edited in place, and the request never reaches Lemonade.
//! 5. **Identity**: every connection starts with a per-lane preamble
//!    `LRLY1 <lane> <64 hex>\n`. The guest mints one credential per forge
//!    launch (rotated on relaunch, memory only) and attaches it itself, so
//!    neither the forge nor its forwarder ever holds it. The tray learns the
//!    live lanes over the authenticated control wire
//!    (`LemonadeLanesRequest`, via [`LaneSource`]) into memory only, and
//!    compares in constant time BEFORE any upstream byte flows. A mismatch
//!    is a silent drop: no status, no reason.
//! 6. **Headers** are rebuilt from scratch: `Host: 127.0.0.1:13305`,
//!    `Content-Type` and `Accept` passed through, `Content-Length` recomputed,
//!    `Connection: close`. Guest `Authorization`, `Cookie`, `X-Forwarded-*` and
//!    everything else are dropped; an `Upgrade` request is refused. Parsing is
//!    `httparse` only. Content-Length together with Transfer-Encoding is
//!    refused; Transfer-Encoding alone is refused too (bodies must be sized).
//!    No pipelining: one request per connection, one upstream connection each.
//! 7. **Caps**: body <= 1 MiB on JSON routes, <= 32 MiB on audio/image routes;
//!    connect timeout 10 s, idle 120 s, total 30 min; at most 2 concurrent
//!    requests per lane; image and audio-generation routes are serialised
//!    globally. Every refusal and cap hit is logged with the lane and route.
//!
//! # Transport: the guest listens, the tray dials
//!
//! There is NO host listener (no HKLM registration, no admin). The tray dials
//! out to the guest's vsock `LEMONADE_RELAY_VSOCK_PORT` through the same
//! privilege-routed, handshake-authenticated path as the control channel
//! (`open_and_wrap_hvsocket_stream`), so a connection the tray serves is one
//! whose guest end proved the control wire's key. Each dialed connection
//! PARKS until the guest pairs it with one forge request; the first bytes the
//! tray then reads are the lane preamble and the forge's own HTTP request,
//! which this module parses with httparse and nothing else. A small pool of
//! parked connections is kept per VM boot by [`Dialer`]; a new guest boot id
//! re-arms it and the previous pool's workers exit.
//!
//! The core is platform-neutral (any `AsyncRead + AsyncWrite` guest stream,
//! plain TCP upstream) so it is tested on every host. Only [`hv`], the
//! hvsocket dial and the control-wire lane fetch, is Windows-only.
//!
//! @trace order:2456-lrly

use std::collections::{BTreeSet, HashMap};
use std::future::Future;
use std::io;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::Semaphore;

/// Body cap on JSON-only routes.
pub const JSON_BODY_CAP: usize = 1024 * 1024;
/// Body cap on audio and image routes.
pub const MEDIA_BODY_CAP: usize = 32 * 1024 * 1024;
/// Concurrent requests one lane may have in flight, for every model that does
/// not declare more slots in the role map ([`chat::ChatPolicy::slots`]).
pub const PER_LANE_CONCURRENCY: u32 = 2;
/// The most answers one lane may have in flight, whatever any model declares
/// (2753-q6mt, amending 2456-lrly): chat only, on a declared model.
pub const MAX_LANE_SLOTS: u32 = 4;
/// Concurrent body-less reads (GET /models, GET /health) one lane may have in
/// flight, beside [`PER_LANE_CONCURRENCY`]. A read runs no model; counting it
/// against the answers' cap hid residency from the forge router exactly when
/// the pool was busiest (2753-ndx6). Bounded, so it is no way round the cap.
pub const PER_LANE_READS: u32 = 2;
/// The only upstream, as tray config. Never derived from guest input.
pub const LEMONADE_UPSTREAM: &str = "127.0.0.1:13305";
const PREAMBLE_MAGIC: &str = "LRLY1";
const MAX_PREAMBLE: usize = 160;
const MAX_HEAD: usize = 16 * 1024;
const MAX_HEADERS: usize = 64;

/// How a route's body is checked and capped.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BodyKind {
    /// No body; answered locally from the approved set.
    None,
    /// JSON only, `JSON_BODY_CAP`.
    Json,
    /// JSON or multipart, `MEDIA_BODY_CAP`.
    Media,
}

/// Longest wait for the host's memory counters inside one `/health` answer.
const STATS_TIMEOUT: Duration = Duration::from_secs(1);
/// How long a served connection waits for its caller to close first.
const CALLER_CLOSE_WAIT: Duration = Duration::from_secs(5);

/// One allowlisted route.
#[derive(Debug)]
struct Route {
    method: &'static str,
    path: &'static str,
    body: BodyKind,
    /// Serialised globally (image, audio-generation, 3D, video).
    serialised: bool,
}

/// The exact allowlist. Anything absent is refused.
const ROUTES: &[Route] = &[
    Route {
        method: "GET",
        path: "/api/v1/models",
        body: BodyKind::None,
        serialised: false,
    },
    // 2587-rbsy: read-only residency (all_models_loaded, max_models per pool)
    // so the forge router can answer busy before a request would make lemond
    // load and evict. BUILT by [`project_health`]: only the residency fields
    // pass (never backend_url); /load stays denied.
    Route {
        method: "GET",
        path: "/api/v1/health",
        body: BodyKind::None,
        serialised: false,
    },
    Route {
        method: "POST",
        path: "/api/v1/chat/completions",
        body: BodyKind::Json,
        serialised: false,
    },
    Route {
        method: "POST",
        path: "/api/v1/completions",
        body: BodyKind::Json,
        serialised: false,
    },
    Route {
        method: "POST",
        path: "/api/v1/embeddings",
        body: BodyKind::Json,
        serialised: false,
    },
    Route {
        method: "POST",
        path: "/api/v1/reranking",
        body: BodyKind::Json,
        serialised: false,
    },
    Route {
        method: "POST",
        path: "/api/v1/audio/transcriptions",
        body: BodyKind::Media,
        serialised: false,
    },
    Route {
        method: "POST",
        path: "/api/v1/audio/speech",
        body: BodyKind::Media,
        serialised: true,
    },
    Route {
        method: "POST",
        path: "/api/v1/images/generations",
        body: BodyKind::Media,
        serialised: true,
    },
    Route {
        method: "POST",
        path: "/api/v1/images/edits",
        body: BodyKind::Media,
        serialised: true,
    },
    // 2512-rups: in the 2490-dalc contract; JSON {model, image: base64}.
    Route {
        method: "POST",
        path: "/api/v1/images/upscale",
        body: BodyKind::Media,
        serialised: true,
    },
];

/// The response idle cap for one route: media generation runs silent for
/// minutes before its head arrives (2514-ridl).
fn read_idle_for(route: &Route, cfg: &RelayConfig) -> Duration {
    if route.serialised {
        cfg.media_idle_timeout
    } else {
        cfg.idle_timeout
    }
}

/// Relay limits and the fixed upstream. Built by [`RelayConfig::tray_default`];
/// tests point `upstream` at a stub, nothing else may.
#[derive(Debug, Clone)]
pub struct RelayConfig {
    pub upstream: SocketAddr,
    pub connect_timeout: Duration,
    pub idle_timeout: Duration,
    /// 2514-ridl: the serialised media routes' response wait, Lemonade's own cap.
    pub media_idle_timeout: Duration,
    pub total_timeout: Duration,
    pub preamble_timeout: Duration,
}

impl RelayConfig {
    /// ORDER 2609-kncz 1.2: the upstream is the caller's, but only ever a
    /// loopback address. The Windows tray passes `127.0.0.1:13305`; the Linux
    /// host relay passes what `localhost:13305` resolves to.
    pub fn with_upstream(upstream: SocketAddr) -> Result<Self, String> {
        if !upstream.ip().is_loopback() {
            return Err(format!(
                "refused:lemonade-relay:non-loopback-upstream:{upstream}"
            ));
        }
        Ok(Self {
            upstream,
            connect_timeout: Duration::from_secs(10),
            idle_timeout: Duration::from_secs(120),
            media_idle_timeout: Duration::from_secs(600),
            total_timeout: Duration::from_secs(30 * 60),
            preamble_timeout: Duration::from_secs(10),
        })
    }

    pub fn tray_default() -> Self {
        Self::with_upstream(
            LEMONADE_UPSTREAM
                .parse()
                .expect("constant loopback address"),
        )
        .expect("constant loopback address")
    }
}

/// Resolve `host:port` and keep only a loopback answer (2609-kncz 1.2). An
/// answer set with no loopback address is refused, so a `localhost` that
/// resolves off-host never becomes an upstream.
pub fn resolve_loopback_upstream(spec: &str) -> Result<SocketAddr, String> {
    use std::net::ToSocketAddrs;
    let addrs: Vec<SocketAddr> = spec
        .to_socket_addrs()
        .map_err(|e| format!("refused:lemonade-relay:upstream-unresolved:{spec}: {e}"))?
        .collect();
    pick_loopback(spec, &addrs)
}

/// The pure half of [`resolve_loopback_upstream`]: the first loopback answer,
/// or a refusal naming `spec` and every answer when none is loopback.
pub fn pick_loopback(spec: &str, addrs: &[SocketAddr]) -> Result<SocketAddr, String> {
    addrs
        .iter()
        .copied()
        .find(|a| a.ip().is_loopback())
        .ok_or_else(|| format!("refused:lemonade-relay:non-loopback-upstream:{spec} -> {addrs:?}"))
}

/// The `Host` header the relay rebuilds: the configured upstream, never the guest's.
pub fn upstream_host_header(upstream: SocketAddr) -> String {
    upstream.to_string()
}

// ─── Identity ────────────────────────────────────────────────────────────────

/// One lane's credential. `Debug` never prints the token.
#[derive(Clone)]
pub struct LaneCredential {
    lane: String,
    token: [u8; 32],
}

impl std::fmt::Debug for LaneCredential {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LaneCredential")
            .field("lane", &self.lane)
            .field("token", &"<redacted>")
            .finish()
    }
}

impl LaneCredential {
    pub fn lane(&self) -> &str {
        &self.lane
    }

    /// The line the guest forwarder writes first on every connection. The
    /// delivery of this line into one forge's forwarder is the follow-up.
    pub fn preamble(&self) -> String {
        format!("{PREAMBLE_MAGIC} {} {}\n", self.lane, hex(&self.token))
    }

    #[cfg(test)]
    pub fn for_test(lane: &str, token_hex: &str) -> Self {
        Self {
            lane: lane.to_string(),
            token: unhex32(token_hex).expect("64 hex chars"),
        }
    }

    #[cfg(test)]
    pub fn token_hex_for_test(&self) -> String {
        hex(&self.token)
    }
}

/// One lane's in-flight gates. Clones share the same permits.
#[derive(Clone)]
pub struct LaneGates {
    /// Every connection, from its preamble until its reply ends: the sum of the
    /// two below, so a head that is still being read is bounded too.
    connections: Arc<Semaphore>,
    /// Requests that carry a body, whatever the model ([`MAX_LANE_SLOTS`]).
    bodies: Arc<Semaphore>,
    /// Of those, the ones on no declared model ([`PER_LANE_CONCURRENCY`]).
    inflight: Arc<Semaphore>,
    /// Of those, the ones on each declared model (its slots). Bounded: only a
    /// model the host's role map declares ever gets an entry.
    models: Arc<Mutex<HashMap<String, Arc<Semaphore>>>>,
    /// Body-less reads ([`PER_LANE_READS`]).
    reads: Arc<Semaphore>,
}

impl Default for LaneGates {
    fn default() -> Self {
        let gate = |n: u32| Arc::new(Semaphore::new(n as usize));
        Self {
            connections: gate(MAX_LANE_SLOTS + PER_LANE_READS),
            bodies: gate(MAX_LANE_SLOTS),
            models: Arc::default(),
            inflight: gate(PER_LANE_CONCURRENCY),
            reads: gate(PER_LANE_READS),
        }
    }
}

impl LaneGates {
    /// One of the lane's `slots` permits on a declared `model`.
    fn model(&self, model: &str, slots: u32) -> Option<tokio::sync::OwnedSemaphorePermit> {
        let mut m = self.models.lock().unwrap_or_else(|p| p.into_inner());
        m.entry(model.to_string())
            .or_insert_with(|| Arc::new(Semaphore::new(slots as usize)))
            .clone()
            .try_acquire_owned()
            .ok()
    }
}

struct LaneEntry {
    token: [u8; 32],
    gates: LaneGates,
}

/// In-memory lane credentials. Nothing here is ever written to disk.
#[derive(Default)]
pub struct LaneRegistry {
    lanes: Mutex<HashMap<String, LaneEntry>>,
    /// Since when refreshes have not been answered; none while they are.
    unconfirmed_since: Mutex<Option<std::time::Instant>>,
}

impl LaneRegistry {
    /// Replace the lane table with what the guest reported. A lane that
    /// survives keeps its in-flight gate, so a rotation cannot reset the
    /// concurrency cap; a lane that vanished stops verifying at once.
    pub fn replace_all(&self, fresh: Vec<(String, [u8; 32])>) {
        let mut lanes = self.lanes.lock().unwrap_or_else(|p| p.into_inner());
        let mut next = HashMap::new();
        for (lane, token) in fresh {
            let gates = lanes
                .get(&lane)
                .map(|e| e.gates.clone())
                .unwrap_or_default();
            next.insert(lane, LaneEntry { token, gates });
        }
        *lanes = next;
        *self.unconfirmed() = None;
    }

    fn unconfirmed(&self) -> std::sync::MutexGuard<'_, Option<std::time::Instant>> {
        self.unconfirmed_since
            .lock()
            .unwrap_or_else(|p| p.into_inner())
    }

    /// How long the table has gone unconfirmed, once that is too long to trust.
    fn stale(&self) -> Option<Duration> {
        self.unconfirmed()
            .map(|t| t.elapsed())
            .filter(|age| *age > LANES_MAX_STALE)
    }

    /// Mint (or rotate) a credential locally. Production credentials come
    /// from the guest ([`LaneRegistry::replace_all`]); tests mint directly.
    #[cfg(test)]
    pub fn mint(&self, lane: &str) -> LaneCredential {
        let token = random_token();
        let mut lanes = self.lanes.lock().unwrap_or_else(|p| p.into_inner());
        let gates = lanes.get(lane).map(|e| e.gates.clone()).unwrap_or_default();
        lanes.insert(lane.to_string(), LaneEntry { token, gates });
        LaneCredential {
            lane: lane.to_string(),
            token,
        }
    }

    /// Forget a lane (forge stopped).
    #[allow(dead_code)]
    pub fn revoke(&self, lane: &str) {
        self.lanes
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(lane);
    }

    /// The lane's in-flight gates when `token_hex` is its current token.
    pub fn verify(&self, lane: &str, token_hex: &str) -> Option<LaneGates> {
        let presented = unhex32(token_hex)?;
        let lanes = self.lanes.lock().unwrap_or_else(|p| p.into_inner());
        let entry = lanes.get(lane)?;
        constant_time_eq(&entry.token, &presented).then(|| entry.gates.clone())
    }
}

#[cfg(test)]
fn random_token() -> [u8; 32] {
    // Two v4 UUIDs: 244 bits from the OS RNG (getrandom, via uuid).
    let mut out = [0u8; 32];
    out[..16].copy_from_slice(uuid::Uuid::new_v4().as_bytes());
    out[16..].copy_from_slice(uuid::Uuid::new_v4().as_bytes());
    out
}

fn constant_time_eq(a: &[u8; 32], b: &[u8; 32]) -> bool {
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn unhex32(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut out = [0u8; 32];
    for (i, b) in out.iter_mut().enumerate() {
        *b = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).ok()?;
    }
    Some(out)
}

// ─── Models ──────────────────────────────────────────────────────────────────

/// A boxed future, so the catalog trait stays object-safe without a new dep.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Where the downloaded-model list comes from.
pub trait ModelCatalog: Send + Sync {
    fn downloaded(&self) -> BoxFuture<'_, io::Result<Vec<String>>>;

    /// The downloaded models as catalog entry objects (id plus Lemonade's own
    /// metadata: labels, recipe, downloaded, size, context length). GET /models
    /// passes these through, filtered by the approved set, because the forge
    /// router and embed picker read those fields. The default is bare entries.
    fn entries(&self) -> BoxFuture<'_, io::Result<Vec<serde_json::Value>>> {
        Box::pin(async move {
            Ok(self
                .downloaded()
                .await?
                .into_iter()
                .map(|id| serde_json::json!({"id": id, "object": "model", "owned_by": "lemonade"}))
                .collect())
        })
    }
}

/// THE narrowing point: approved = downloaded ∩ approved list. Today the list
/// is "everything downloaded"; a catalog narrows it here and nowhere else.
pub fn approved_models(downloaded: &[String]) -> BTreeSet<String> {
    downloaded.iter().cloned().collect()
}

/// ORDER 2557-qemb ruling (b): models withheld from the approved set because
/// the tray's host-side embed preload failed (fail closed). Empty by default.
static WITHHELD: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());

/// Replace the withheld set (the tray's embed preload is the only writer).
pub fn set_withheld_models(ids: Vec<String>) {
    if let Ok(mut w) = WITHHELD.lock() {
        *w = ids;
    }
}

fn withheld_models() -> Vec<String> {
    WITHHELD.lock().map(|w| w.clone()).unwrap_or_default()
}

/// [`approved_models`] minus `withheld`: GET /models omits them and a request
/// naming one is refused as unapproved.
pub fn approved_models_except(downloaded: &[String], withheld: &[String]) -> BTreeSet<String> {
    let mut set = approved_models(downloaded);
    for id in withheld {
        set.remove(id);
    }
    set
}

/// A fixed list (tests, and a future pinned catalog).
pub struct StaticCatalog(pub Vec<String>);

impl ModelCatalog for StaticCatalog {
    fn downloaded(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        let v = self.0.clone();
        Box::pin(async move { Ok(v) })
    }
}

/// Asks Lemonade itself (`GET /api/v1/models` on the fixed upstream).
#[allow(dead_code)]
pub struct UpstreamCatalog {
    pub upstream: SocketAddr,
    pub connect_timeout: Duration,
    pub read_timeout: Duration,
}

impl UpstreamCatalog {
    /// `GET /api/v1/models` on the fixed upstream; the de-chunked 200 body.
    async fn fetch(&self) -> io::Result<Vec<u8>> {
        {
            let mut sock = tokio::time::timeout(
                self.connect_timeout,
                tokio::net::TcpStream::connect(self.upstream),
            )
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "catalog connect timeout"))??;
            sock.write_all(
                format!(
                    "GET /api/v1/models HTTP/1.1\r\nHost: {host}\r\n\
                     Accept: application/json\r\nConnection: close\r\n\r\n",
                    host = upstream_host_header(self.upstream)
                )
                .as_bytes(),
            )
            .await?;
            let mut raw = Vec::new();
            tokio::time::timeout(self.read_timeout, async {
                let mut chunk = [0u8; 16 * 1024];
                loop {
                    let n = sock.read(&mut chunk).await?;
                    if n == 0 {
                        return Ok::<(), io::Error>(());
                    }
                    raw.extend_from_slice(&chunk[..n]);
                    if raw.len() > 16 * 1024 * 1024 {
                        return Err(io::Error::other("catalog response too large"));
                    }
                }
            })
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "catalog read timeout"))??;
            response_body(&raw).map_err(io::Error::other)
        }
    }
}

impl ModelCatalog for UpstreamCatalog {
    fn downloaded(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        Box::pin(
            async move { parse_downloaded_models(&self.fetch().await?).map_err(io::Error::other) },
        )
    }

    fn entries(&self) -> BoxFuture<'_, io::Result<Vec<serde_json::Value>>> {
        Box::pin(
            async move { parse_downloaded_entries(&self.fetch().await?).map_err(io::Error::other) },
        )
    }
}

/// Split one HTTP response into its (de-chunked) body; 200 only.
/// Fields of one `all_models_loaded` entry that reach a forge (2587-rbsy).
/// Everything else (backend_url, checkpoint, recipe_options, ...) is dropped.
const HEALTH_MODEL_FIELDS: &[&str] = &[
    "model_name",
    "type",
    "slot_pool",
    "device",
    "is_busy",
    "is_streaming",
    "pinned",
    "status",
];

/// Lemonade's `/health` body, reduced to residency: `status`, `max_models`
/// (numbers per pool, -1 = unlimited) and `all_models_loaded` with
/// [`HEALTH_MODEL_FIELDS`] only. Built, never edited in place.
/// The projected `/health` plus the host's role-map profile as
/// `tillandsias_profile`, when the host set one. The forge's router reads it,
/// so guest and host use one profile. Without a profile, or with a body that is
/// not a JSON object, the body is returned unchanged.
pub fn health_with_profile(projected: String, profile: Option<&str>) -> String {
    let Some(p) = profile.filter(|p| !p.is_empty()) else {
        return projected;
    };
    match serde_json::from_str::<serde_json::Value>(&projected) {
        Ok(serde_json::Value::Object(mut m)) => {
            m.insert("tillandsias_profile".into(), p.into());
            serde_json::Value::Object(m).to_string()
        }
        _ => projected,
    }
}

/// The projected `/health` plus the GPU job state (2918-ciqi) as
/// `tillandsias_gpu_job`; unchanged when the host makes no room for jobs.
pub fn health_with_gpu_job(projected: String, job: Option<serde_json::Value>) -> String {
    let parsed = serde_json::from_str::<serde_json::Value>(&projected);
    match (job, parsed) {
        (Some(job), Ok(serde_json::Value::Object(mut m))) => {
            m.insert("tillandsias_gpu_job".into(), job);
            serde_json::Value::Object(m).to_string()
        }
        _ => projected,
    }
}

/// ORDER 2848-iybw: the host's residency pick as `tillandsias_home_model`
/// (null: embedder only) and `tillandsias_budget_mib`. None, or a body that
/// is not a JSON object: unchanged.
pub fn health_with_residency(projected: String, pick: Option<(Option<String>, u64)>) -> String {
    let Some((home, budget)) = pick else {
        return projected;
    };
    match serde_json::from_str::<serde_json::Value>(&projected) {
        Ok(serde_json::Value::Object(mut m)) => {
            m.insert("tillandsias_home_model".into(), home.into());
            m.insert("tillandsias_budget_mib".into(), budget.into());
            serde_json::Value::Object(m).to_string()
        }
        _ => projected,
    }
}

pub fn project_health(body: &[u8]) -> Result<String, String> {
    let v: serde_json::Value =
        serde_json::from_slice(body).map_err(|e| format!("bad /health json: {e}"))?;
    let loaded = v
        .get("all_models_loaded")
        .and_then(|a| a.as_array())
        .ok_or("no all_models_loaded array in /health")?;
    let models: Vec<serde_json::Value> = loaded
        .iter()
        .filter_map(|m| m.as_object())
        .map(|m| {
            HEALTH_MODEL_FIELDS
                .iter()
                .filter_map(|k| {
                    m.get(*k)
                        .filter(|x| x.is_string() || x.is_boolean())
                        .map(|x| ((*k).to_string(), x.clone()))
                })
                .chain(
                    // 2918-gnyp: the context it was loaded with, nothing else
                    // from recipe_options.
                    m.get("recipe_options")
                        .and_then(|o| o.get("ctx_size"))
                        .filter(|n| n.is_u64())
                        .map(|n| ("ctx_size".to_string(), n.clone())),
                )
                .collect::<serde_json::Map<_, _>>()
                .into()
        })
        .collect();
    let max_models: serde_json::Map<String, serde_json::Value> = v
        .get("max_models")
        .and_then(|m| m.as_object())
        .map(|m| {
            m.iter()
                .filter(|(_, n)| n.is_i64())
                .map(|(k, n)| (printable(k), n.clone()))
                .collect()
        })
        .unwrap_or_default();
    let status = v.get("status").and_then(|s| s.as_str()).map(printable);
    Ok(serde_json::json!({
        "status": status,
        "max_models": max_models,
        "all_models_loaded": models,
    })
    .to_string())
}

pub fn response_body(raw: &[u8]) -> Result<Vec<u8>, String> {
    let mut headers = [httparse::EMPTY_HEADER; MAX_HEADERS];
    let mut resp = httparse::Response::new(&mut headers);
    let head_len = match resp.parse(raw) {
        Ok(httparse::Status::Complete(n)) => n,
        Ok(httparse::Status::Partial) => return Err("truncated catalog response".into()),
        Err(e) => return Err(format!("bad catalog response: {e}")),
    };
    if resp.code != Some(200) {
        return Err(format!("catalog answered {:?}", resp.code));
    }
    let chunked = resp.headers.iter().any(|h| {
        h.name.eq_ignore_ascii_case("transfer-encoding")
            && String::from_utf8_lossy(h.value)
                .to_ascii_lowercase()
                .contains("chunked")
    });
    let body = &raw[head_len..];
    if !chunked {
        return Ok(body.to_vec());
    }
    let mut out = Vec::new();
    let mut rest = body;
    loop {
        match httparse::parse_chunk_size(rest) {
            Ok(httparse::Status::Complete((idx, 0))) => {
                let _ = idx;
                return Ok(out);
            }
            Ok(httparse::Status::Complete((idx, size))) => {
                let size = usize::try_from(size).map_err(|_| "chunk too large")?;
                let start = idx;
                let end = start + size;
                if rest.len() < end + 2 {
                    return Err("truncated chunk".into());
                }
                out.extend_from_slice(&rest[start..end]);
                rest = &rest[end + 2..];
            }
            _ => return Err("bad chunk".into()),
        }
    }
}

/// The ids Lemonade reports downloaded (`downloaded != false`).
pub fn parse_downloaded_models(body: &[u8]) -> Result<Vec<String>, String> {
    Ok(parse_downloaded_entries(body)?
        .iter()
        .filter_map(|m| m.get("id").and_then(|i| i.as_str()).map(str::to_string))
        .collect())
}

/// The downloaded entries of a Lemonade listing, as Lemonade wrote them
/// (entries with a string id and `downloaded` not false).
pub fn parse_downloaded_entries(body: &[u8]) -> Result<Vec<serde_json::Value>, String> {
    let v: serde_json::Value =
        serde_json::from_slice(body).map_err(|e| format!("catalog is not JSON: {e}"))?;
    let data = v
        .get("data")
        .and_then(|d| d.as_array())
        .ok_or("catalog has no data array")?;
    Ok(data
        .iter()
        .filter(|m| m.get("downloaded").and_then(|d| d.as_bool()) != Some(false))
        .filter(|m| m.get("id").and_then(|i| i.as_str()).is_some())
        .cloned()
        .collect())
}

// ─── Refusals ────────────────────────────────────────────────────────────────

/// A named refusal: status code + `refused:lemonade-relay:<name>[:<detail>]`.
#[derive(Debug)]
struct Refusal {
    status: u16,
    name: &'static str,
    detail: Option<String>,
    hint: Option<String>,
}

impl Refusal {
    fn new(status: u16, name: &'static str) -> Self {
        Self {
            status,
            name,
            detail: None,
            hint: None,
        }
    }

    fn with(status: u16, name: &'static str, detail: &str) -> Self {
        Self {
            status,
            name,
            detail: Some(printable(detail)),
            hint: None,
        }
    }

    /// Attach the next-step text an agent reads under the refusal line.
    fn hinted(mut self, hint: String) -> Self {
        self.hint = Some(hint);
        self
    }

    /// The default next step for a refusal with no specific hint.
    fn default_hint(&self) -> Option<String> {
        match self.name {
            "route-not-allowed" | "query-not-allowed" | "upgrade-not-allowed" => Some(format!(
                "the relay forwards only these Lemonade routes: {}; anything else (pull, load, delete, tokenize, websockets) is a host decision. Count tokens locally, and ask the operator for model changes.",
                ROUTES
                    .iter()
                    .map(|r| format!("{} {}", r.method, r.path))
                    .collect::<Vec<_>>()
                    .join(", ")
            )),
            _ => None,
        }
    }

    /// First line: the stable machine token scripts match on. Second line,
    /// when known: `hint: <what to do instead>` for an agent reading it.
    fn body(&self) -> String {
        let head = match &self.detail {
            Some(d) => format!("refused:lemonade-relay:{}:{d}", self.name),
            None => format!("refused:lemonade-relay:{}", self.name),
        };
        match self.hint.clone().or_else(|| self.default_hint()) {
            Some(h) => format!("{head}\nhint: {h}"),
            None => head,
        }
    }

    fn response(&self) -> Vec<u8> {
        let reason = match self.status {
            400 => "Bad Request",
            403 => "Forbidden",
            411 => "Length Required",
            413 => "Payload Too Large",
            415 => "Unsupported Media Type",
            429 => "Too Many Requests",
            502 => "Bad Gateway",
            504 => "Gateway Timeout",
            _ => "Error",
        };
        let body = format!("{}\n", self.body());
        format!(
            "HTTP/1.1 {} {reason}\r\nContent-Type: text/plain\r\nContent-Length: {}\r\n\
             Connection: close\r\n\r\n{body}",
            self.status,
            body.len()
        )
        .into_bytes()
    }
}

/// Guest-supplied text, safe to echo: printable ASCII, bounded.
fn printable(s: &str) -> String {
    s.chars()
        .filter(|c| c.is_ascii_graphic())
        .take(200)
        .collect()
}

// ─── Path normalisation ──────────────────────────────────────────────────────

/// Normalise an origin-form target into `(path, has_query)`, or refuse.
fn normalise_target(target: &str) -> Result<(String, bool), Refusal> {
    let refuse = || Refusal::with(403, "route-not-allowed", target);
    if !target.starts_with('/') {
        // absolute-form or authority-form would let the guest name a host
        return Err(refuse());
    }
    let (path, query) = match target.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (target, None),
    };
    if path.contains('#') || path.contains('\\') {
        return Err(refuse());
    }
    let lower = path.to_ascii_lowercase();
    // Any percent-encoded slash, backslash or dot is refused outright rather
    // than decoded, so no decoder downstream can see a different path.
    for bad in ["%2f", "%5c", "%2e", "%00"] {
        if lower.contains(bad) {
            return Err(refuse());
        }
    }
    let mut segments = Vec::new();
    for seg in path.split('/') {
        match seg {
            "" => {}
            "." | ".." => return Err(refuse()),
            s => segments.push(s),
        }
    }
    Ok((format!("/{}", segments.join("/")), query.is_some()))
}

fn find_route(method: &str, path: &str) -> Option<&'static Route> {
    ROUTES.iter().find(|r| r.method == method && r.path == path)
}

// ─── Model checks ────────────────────────────────────────────────────────────

/// The top-level `model` of a JSON object body, refusing a duplicate key.
fn json_model(body: &[u8]) -> Result<String, Refusal> {
    use serde::de::{Deserializer, IgnoredAny, MapAccess, Visitor};

    struct ModelOnly;
    impl<'de> Visitor<'de> for ModelOnly {
        type Value = Result<String, &'static str>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a JSON object")
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut model: Option<serde_json::Value> = None;
            let mut dup = false;
            while let Some(key) = map.next_key::<String>()? {
                if key == "model" {
                    let v: serde_json::Value = map.next_value()?;
                    if model.is_some() {
                        dup = true;
                    }
                    model = Some(v);
                } else {
                    map.next_value::<IgnoredAny>()?;
                }
            }
            Ok(match (dup, model) {
                (true, _) => Err("model-duplicate"),
                (false, None) => Err("model-missing"),
                (false, Some(serde_json::Value::String(s))) => Ok(s),
                (false, Some(_)) => Err("model-not-a-string"),
            })
        }
    }

    let mut de = serde_json::Deserializer::from_slice(body);
    let parsed = (&mut de)
        .deserialize_map(ModelOnly)
        .map_err(|_| Refusal::new(400, "malformed-json-body"))?;
    de.end()
        .map_err(|_| Refusal::new(400, "malformed-json-body"))?;
    parsed.map_err(|name| Refusal::new(403, name))
}

/// The single `model` part of a multipart/form-data body.
fn multipart_model(content_type: &str, body: &[u8]) -> Result<String, Refusal> {
    let malformed = || Refusal::new(400, "malformed-multipart-body");
    let boundary = content_type
        .split(';')
        .skip(1)
        .filter_map(|p| p.trim().split_once('='))
        .find(|(k, _)| k.trim().eq_ignore_ascii_case("boundary"))
        .map(|(_, v)| v.trim().trim_matches('"').to_string())
        .filter(|b| !b.is_empty() && b.len() <= 70)
        .ok_or_else(malformed)?;
    let delim = format!("--{boundary}").into_bytes();
    let mut positions = Vec::new();
    let mut i = 0;
    while let Some(p) = find_bytes(&body[i..], &delim) {
        positions.push(i + p);
        i += p + delim.len();
    }
    if positions.len() < 2 {
        return Err(malformed());
    }
    let mut models = Vec::new();
    let mut terminated = false;
    for w in positions.windows(2) {
        let seg = &body[w[0] + delim.len()..w[1]];
        let seg = seg.strip_prefix(b"\r\n").ok_or_else(malformed)?;
        let seg = seg.strip_suffix(b"\r\n").ok_or_else(malformed)?;
        let mut headers = [httparse::EMPTY_HEADER; 16];
        let (head_len, parsed) = match httparse::parse_headers(seg, &mut headers) {
            Ok(httparse::Status::Complete((n, h))) => (n, h),
            _ => return Err(malformed()),
        };
        let name = parsed
            .iter()
            .find(|h| h.name.eq_ignore_ascii_case("content-disposition"))
            .and_then(|h| std::str::from_utf8(h.value).ok())
            .and_then(disposition_name);
        if name.as_deref() == Some("model") {
            let value = std::str::from_utf8(&seg[head_len..]).map_err(|_| malformed())?;
            models.push(value.trim().to_string());
        }
    }
    if let Some(&last) = positions.last() {
        terminated = body[last + delim.len()..].starts_with(b"--");
    }
    if !terminated {
        return Err(malformed());
    }
    match models.len() {
        0 => Err(Refusal::new(403, "model-missing")),
        1 => Ok(models.remove(0)),
        _ => Err(Refusal::new(403, "model-duplicate")),
    }
}

fn disposition_name(value: &str) -> Option<String> {
    let mut parts = value.split(';');
    if !parts.next()?.trim().eq_ignore_ascii_case("form-data") {
        return None;
    }
    parts
        .filter_map(|p| p.trim().split_once('='))
        .find(|(k, _)| k.trim().eq_ignore_ascii_case("name"))
        .map(|(_, v)| v.trim().trim_matches('"').to_string())
}

fn find_bytes(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || hay.len() < needle.len() {
        return None;
    }
    hay.windows(needle.len()).position(|w| w == needle)
}

// ─── The relay ───────────────────────────────────────────────────────────────

/// A parsed, policy-checked request, ready to rebuild upstream.
struct Checked {
    route: &'static Route,
    model: Option<String>,
    content_type: Option<String>,
    accept: Option<String>,
    body: Vec<u8>,
    /// The forge router's /v1/delegate marked this call (order 2700-jake):
    /// resident-only, never a load. The header itself is never forwarded.
    delegate: bool,
    /// The lane permits this request holds until its reply ends.
    _permits: Vec<tokio::sync::OwnedSemaphorePermit>,
}

/// The header opencode-router.mjs sets on a /v1/delegate call (2700-jake).
pub const DELEGATE_HEADER: &str = "x-tillandsias-delegate";

/// The guest's live lanes, as the control wire reports them.
pub struct LaneSnapshot {
    pub boot_id: String,
    pub lanes: Vec<(String, [u8; 32])>,
}

/// Where the tray learns lane credentials (the guest, over the control wire).
pub trait LaneSource: Send + Sync {
    fn fetch(&self) -> BoxFuture<'_, io::Result<LaneSnapshot>>;
}

/// Parse one `LemonadeLane` token; a malformed one is dropped, never trusted.
pub fn lane_token(token_hex: &str) -> Option<[u8; 32]> {
    unhex32(token_hex)
}

/// A "busy, try again" answer from a [`LoadAdmission`] hook (order 2609-kncz 3.1).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoadBusy {
    pub reason: String,
    pub retry_after_secs: u64,
}

/// Asked before a request that names an approved model is forwarded. Lemonade
/// auto-loads (and evicts) on any request for an unresident model, so the
/// host decides here whether that load may happen now. `None` forwards.
pub trait LoadAdmission: Send + Sync {
    fn check<'a>(
        &'a self,
        lane: &'a str,
        route: &'a str,
        model: &'a str,
    ) -> BoxFuture<'a, Option<LoadBusy>>;
}

/// Sees the engine's raw answer to an embed or chat request that named a
/// model, after it was relayed (order 2778-47r5: runtime demotion of a device
/// that returns NaN or loses the device). Called once per request, off the
/// guest's path; it must not block.
pub trait ResultObserver: Send + Sync {
    fn observe(&self, route: &str, model: &str, raw: &[u8]);
}

/// The most of one response kept for the observer.
const OBSERVE_CAP: usize = 8 * 1024 * 1024;

/// The 503 for a busy answer: `Retry-After: <s>` and
/// `{"error":"busy","reason":..,"retry_after_seconds":..}` (design.md).
pub fn busy_response(busy: &LoadBusy) -> Vec<u8> {
    let secs = busy.retry_after_secs.max(1);
    let body = serde_json::json!({
        "error": "busy",
        "reason": busy.reason,
        "retry_after_seconds": secs,
        "hint": busy_hint(&busy.reason, secs),
    })
    .to_string();
    format!(
        "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\n\
         Retry-After: {secs}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
    .into_bytes()
}

/// The next step for an agent that got a busy answer, by its reason token.
pub fn busy_hint(reason: &str, secs: u64) -> String {
    if reason.starts_with("load_floor:preload-failed") {
        "the model failed to load on the host; see reason for the alternatives this host allows, and name one of them rather than retrying the same model".into()
    } else if reason.starts_with("load_floor:preloading") {
        format!(
            "the host is still loading this model; retry the same request after {secs}s, or name a model that is already resident (GET /api/v1/health lists all_models_loaded)"
        )
    } else if reason.starts_with("pool_busy") {
        format!(
            "this large model serves one request at a time and is busy; retry after {secs}s or use a smaller role model"
        )
    } else if reason.starts_with("load_floor:residency-unknown") {
        format!(
            "the relay could not ask Lemonade what is loaded (Lemonade may be restarting); retry after {secs}s"
        )
    } else {
        format!("retry after {secs}s")
    }
}

/// How often an unknown preamble may trigger a lane refresh.
const LANE_REFRESH_MIN_INTERVAL: Duration = Duration::from_millis(500);
/// How long a refresh may hold a request. Past it the last known lanes serve,
/// as they do when a refresh fails (2956-4v9z).
const LANE_REFRESH_TIMEOUT: Duration = Duration::from_secs(2);
/// How long the last known lanes serve while refreshes go unanswered. Past it
/// new requests are refused, so a stopped forge's credential cannot outlive an
/// unreachable guest. Long enough for a guest that recovers within several
/// refreshes; a Windows connect that hangs ends after 5 s (795-tb4a).
/// Counted from the first unanswered refresh, not from the last good one: an
/// idle lane asks for none, and one hang must not refuse it.
const LANES_MAX_STALE: Duration = Duration::from_secs(60);
/// How long a kept connection may take to answer before a new one is dialled.
const KEPT_ASK_TIMEOUT: Duration = Duration::from_secs(1);

#[derive(Default)]
struct LaneRefresh {
    /// When the last refresh ended, not when it began: one that hung must not
    /// let each request waiting behind it start another.
    ended: Option<std::time::Instant>,
    /// A refresh that outlived its timeout, and its start. One runs at a time.
    hanging: Option<(
        std::time::Instant,
        tokio::task::JoinHandle<io::Result<LaneSnapshot>>,
    )>,
}

/// One connection kept open between asks (2956-4v9z). Each new Windows-to-guest
/// connection needs 512 KiB of contiguous guest memory, and on a fragmented
/// guest that allocation fails and the dial hangs.
pub struct Kept<C> {
    slot: tokio::sync::Mutex<Option<C>>,
}

impl<C> Default for Kept<C> {
    fn default() -> Self {
        Self::new()
    }
}

impl<C> Kept<C> {
    pub const fn new() -> Self {
        Self {
            slot: tokio::sync::Mutex::const_new(None),
        }
    }

    /// Ask over the kept connection; when there is none, or it fails or is
    /// slow, dial a new one and keep that. `ask` hands the connection back
    /// only with a good answer, so a broken one is never kept.
    pub async fn ask<T, D, A>(
        &self,
        dial: impl FnOnce() -> D,
        ask: impl Fn(C) -> A,
    ) -> io::Result<T>
    where
        D: Future<Output = io::Result<C>>,
        A: Future<Output = io::Result<(C, T)>>,
    {
        let mut slot = self.slot.lock().await;
        if let Some(c) = slot.take()
            && let Ok(Ok((c, t))) = tokio::time::timeout(KEPT_ASK_TIMEOUT, ask(c)).await
        {
            *slot = Some(c);
            return Ok(t);
        }
        let (c, t) = ask(dial().await?).await?;
        *slot = Some(c);
        Ok(t)
    }
}

pub struct Relay {
    config: RelayConfig,
    lanes: Arc<LaneRegistry>,
    catalog: Arc<dyn ModelCatalog>,
    /// One at a time across all lanes for the serialised routes.
    media_gate: Arc<Semaphore>,
    lane_source: Option<Arc<dyn LaneSource>>,
    lane_refresh: tokio::sync::Mutex<LaneRefresh>,
    embed_guard: Option<EmbedGuard>,
    admission: Option<Arc<dyn LoadAdmission>>,
    chat_guard: Option<Arc<ChatGuard>>,
    host_ram: Option<Arc<dyn memory::HostRamMeter>>,
    observer: Option<Arc<dyn ResultObserver>>,
}

/// How long a "the embed model is resident" answer is trusted (2560-erpl).
pub const EMBED_RESIDENT_TTL: Duration = Duration::from_secs(30);

/// ORDER 2560-erpl: before an `/embeddings` request is relayed, make sure
/// Lemonade has the model resident, loaded with the pinned
/// [`crate::embed::EMBED_LLAMACPP_ARGS`]. Lemonade's own auto-reload
/// after an eviction uses n_ubatch 512, which answers HTTP 500 on long chunks.
/// The check and the load run under one lock, so concurrent embeds load once.
struct EmbedGuard {
    admin: Arc<dyn crate::embed::EmbedAdmin>,
    /// model id -> when it was last seen resident (or loaded by us).
    resident: tokio::sync::Mutex<std::collections::HashMap<String, std::time::Instant>>,
}

impl EmbedGuard {
    /// Ok when the model is resident (or was just loaded with the pinned
    /// args); Err with the reason when the load failed (fail closed).
    async fn ensure(&self, model: &str) -> Result<(), String> {
        let mut resident = self.resident.lock().await;
        if resident
            .get(model)
            .is_some_and(|t| t.elapsed() < EMBED_RESIDENT_TTL)
        {
            return Ok(());
        }
        let loaded = self.admin.loaded_models().await.unwrap_or_else(|e| {
            tracing::warn!(error = %e, "lemonade relay: /health unavailable; re-preloading embed model");
            Vec::new()
        });
        if !loaded.iter().any(|m| m == model) {
            tracing::info!(%model, "lemonade relay: embed model not resident; preloading with pinned args");
            self.admin
                .load(crate::embed::embed_load_body(model))
                .await
                .map_err(|e| e.to_string())?;
        }
        resident.insert(model.to_string(), std::time::Instant::now());
        Ok(())
    }

    /// Drop the cached answer (the upstream answered 500).
    async fn invalidate(&self, model: &str) {
        self.resident.lock().await.remove(model);
    }
}

impl Relay {
    pub fn new(
        config: RelayConfig,
        lanes: Arc<LaneRegistry>,
        catalog: Arc<dyn ModelCatalog>,
    ) -> Self {
        Self {
            config,
            lanes,
            catalog,
            media_gate: Arc::new(Semaphore::new(1)),
            lane_source: None,
            lane_refresh: Default::default(),
            embed_guard: None,
            admission: None,
            chat_guard: None,
            host_ram: None,
            observer: None,
        }
    }

    /// Hand each embed/chat answer to `observer` after it is relayed
    /// (order 2778-47r5).
    pub fn with_result_observer(mut self, observer: Arc<dyn ResultObserver>) -> Self {
        self.observer = Some(observer);
        self
    }

    /// Host-side bounded preload and the fat-model in-flight cap for chat
    /// routes (order 2683-g4e6).
    pub fn with_chat_guard(mut self, guard: Arc<ChatGuard>) -> Self {
        self.chat_guard = Some(guard);
        self
    }

    /// Add the host's free memory to `/health` (order 2918-gnyp), read on each
    /// call. Without a meter nothing extra is read or said.
    pub fn with_host_ram(mut self, meter: Arc<dyn memory::HostRamMeter>) -> Self {
        self.host_ram = Some(meter);
        self
    }

    /// Ask `admission` before forwarding a request that names a model
    /// (order 2609-kncz 3.1); a busy answer is a 503 with `Retry-After`.
    pub fn with_load_admission(mut self, admission: Arc<dyn LoadAdmission>) -> Self {
        self.admission = Some(admission);
        self
    }

    /// Re-preload an evicted embed model before relaying `/embeddings`
    /// (order 2560-erpl).
    pub fn with_embed_guard(mut self, admin: Arc<dyn crate::embed::EmbedAdmin>) -> Self {
        self.embed_guard = Some(EmbedGuard {
            admin,
            resident: tokio::sync::Mutex::new(std::collections::HashMap::new()),
        });
        self
    }

    /// Learn lanes from `source` when a preamble names an unknown or rotated
    /// credential (a forge launched since the last fetch).
    pub fn with_lane_source(mut self, source: Arc<dyn LaneSource>) -> Self {
        self.lane_source = Some(source);
        self
    }

    pub fn lanes(&self) -> &LaneRegistry {
        &self.lanes
    }

    /// Serve ONE guest connection: credential, one request, one response, close.
    pub async fn serve_connection<S>(&self, guest: S)
    where
        S: AsyncRead + AsyncWrite + Unpin + Send,
    {
        self.serve_timed(guest, Vec::new()).await;
    }

    /// Serve one tray-DIALED connection: it parks, with no timer, until the
    /// guest pairs it with a forge request (or closes it); from the first byte
    /// on, every rule and cap of [`Relay::serve_connection`] applies.
    pub async fn serve_parked<S>(&self, mut guest: S)
    where
        S: AsyncRead + AsyncWrite + Unpin + Send,
    {
        let mut first = vec![0u8; 256];
        let n = match guest.read(&mut first).await {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        first.truncate(n);
        self.serve_timed(guest, first).await;
    }

    async fn serve_timed<S>(&self, mut guest: S, initial: Vec<u8>)
    where
        S: AsyncRead + AsyncWrite + Unpin + Send,
    {
        let total = self.config.total_timeout;
        if tokio::time::timeout(total, self.serve_inner(&mut guest, initial))
            .await
            .is_err()
        {
            tracing::warn!(
                route = "-",
                "lemonade relay: total timeout (30 min cap) hit"
            );
            return;
        }
        // The caller closes first. Dropping an hvsocket throws away what the
        // guest has not read yet: 6 of 25 embedding replies of 348 KB lost
        // their last 16-100 KB (3093-s3zi, yolanda). `serve_inner` has
        // returned, so no lane or model permit is held while this waits.
        let mut rest = [0u8; 1024];
        let _ = tokio::time::timeout(CALLER_CLOSE_WAIT, async {
            while matches!(guest.read(&mut rest).await, Ok(n) if n > 0) {}
        })
        .await;
    }

    /// Re-read the guest's lanes, at most once per interval, and never holding
    /// a request longer than [`LANE_REFRESH_TIMEOUT`].
    async fn refresh_lanes(&self) {
        let Some(source) = &self.lane_source else {
            return;
        };
        let mut state = self.lane_refresh.lock().await;
        // A late answer is dropped: the lanes may have changed since.
        if let Some((began, fetch)) = state.hanging.take()
            && !fetch.is_finished()
        {
            if began.elapsed() <= LANES_MAX_STALE {
                self.lanes.unconfirmed().get_or_insert(began);
                state.hanging = Some((began, fetch));
                return;
            }
            // One that never ends must not block every later refresh.
            fetch.abort();
        }
        if state
            .ended
            .is_some_and(|t| t.elapsed() < LANE_REFRESH_MIN_INTERVAL)
        {
            return;
        }
        let source = source.clone();
        let began = std::time::Instant::now();
        let mut fetch = tokio::spawn(async move { source.fetch().await });
        let answer = tokio::time::timeout(LANE_REFRESH_TIMEOUT, &mut fetch).await;
        if !matches!(answer, Ok(Ok(Ok(_)))) {
            self.lanes.unconfirmed().get_or_insert(began);
        }
        match answer {
            Ok(Ok(Ok(snap))) => self.lanes.replace_all(snap.lanes),
            Ok(Ok(Err(e))) => tracing::warn!(error = %e, "lemonade relay: lane refresh failed"),
            Ok(Err(e)) => tracing::warn!(error = %e, "lemonade relay: lane refresh failed"),
            Err(_) => {
                tracing::warn!(
                    "lemonade relay: lane refresh still waiting for the guest; serving the last known lanes"
                );
                state.hanging = Some((began, fetch));
            }
        }
        state.ended = Some(std::time::Instant::now());
    }

    async fn serve_inner<S>(&self, mut guest: S, initial: Vec<u8>)
    where
        S: AsyncRead + AsyncWrite + Unpin + Send,
    {
        // 1. Identity, before anything else and before any upstream byte.
        let (lane, gates, mut buf) = match self.read_preamble(&mut guest, initial).await {
            Some(v) => v,
            None => {
                // Silent drop: no status, no reason.
                tracing::warn!(
                    "lemonade relay: connection dropped, bad or missing lane credential"
                );
                return;
            }
        };
        // 2. Per-lane concurrency: the connection here, the request's own gate
        // in read_and_check, once its route is known and before its body.
        let Ok(_connection) = gates.connections.clone().try_acquire_owned() else {
            self.refuse(
                &mut guest,
                &lane,
                "-",
                Refusal::new(429, "lane-concurrency-cap"),
            )
            .await;
            return;
        };
        // 3. Parse + policy.
        let checked = match self
            .read_and_check(&mut guest, &mut buf, &lane, &gates)
            .await
        {
            Ok(c) => c,
            Err((route, refusal)) => {
                self.refuse(&mut guest, &lane, &route, refusal).await;
                return;
            }
        };
        let route = checked.route.path;
        // 4. GET /models: the approved set, each with its upstream metadata.
        // 4b. GET /health (2587-rbsy): fetched here and projected.
        if checked.route.path == "/api/v1/health" {
            match self.upstream_health().await {
                Ok(body) => {
                    let body = health_with_profile(
                        body,
                        self.chat_guard.as_ref().and_then(|g| g.profile()),
                    );
                    let body = health_with_residency(
                        body,
                        self.chat_guard.as_ref().and_then(|g| g.residency()),
                    );
                    let body = match &self.host_ram {
                        Some(meter) => {
                            let stats = self.upstream_stats().await;
                            memory::health_with_memory(
                                body,
                                memory::host_memory(stats.as_deref(), meter.measure()),
                            )
                        }
                        None => body,
                    };
                    let body = health_with_gpu_job(
                        body,
                        self.chat_guard.as_ref().and_then(|g| g.gpu_job_state()),
                    );
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\
                         Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = guest.write_all(resp.as_bytes()).await;
                    let _ = guest.shutdown().await;
                }
                Err(e) => {
                    tracing::warn!(%lane, route, error = %e, "lemonade relay: /health unavailable");
                    self.refuse(
                        &mut guest,
                        &lane,
                        route,
                        Refusal::new(502, "health-unavailable"),
                    )
                    .await;
                }
            }
            return;
        }
        if checked.route.path == "/api/v1/models" {
            match self.approved_entries().await {
                Ok(data) => {
                    let body = serde_json::json!({"object": "list", "data": data}).to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\
                         Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = guest.write_all(resp.as_bytes()).await;
                    let _ = guest.shutdown().await;
                }
                Err(e) => {
                    tracing::warn!(%lane, route, error = %e, "lemonade relay: catalog unavailable");
                    self.refuse(
                        &mut guest,
                        &lane,
                        route,
                        Refusal::new(502, "catalog-unavailable"),
                    )
                    .await;
                }
            }
            return;
        }
        // 4b. Load admission (2609-kncz 3.1): before any byte reaches Lemonade,
        // and before the embed guard could load.
        if let (Some(admission), Some(model)) = (&self.admission, &checked.model)
            && let Some(busy) = admission.check(&lane, route, model).await
        {
            tracing::warn!(%lane, route, %model, reason = %busy.reason, "lemonade relay: busy, try again");
            let _ = guest.write_all(&busy_response(&busy)).await;
            let _ = guest.shutdown().await;
            return;
        }
        // 4c. Chat guard (2683-g4e6): the in-flight cap for fat models, and a
        // bounded host-side load for an unresident chat model, so Lemonade
        // never auto-loads it at its full context. Held until the reply ends.
        let _chat = match (&self.chat_guard, &checked.model) {
            (Some(guard), Some(model))
                if route == "/api/v1/chat/completions" || route == "/api/v1/completions" =>
            {
                let admitted = if checked.delegate {
                    guard.admit_resident_only(model).await
                } else {
                    guard.admit(model).await
                };
                match admitted {
                    Ok(p) => Some(p),
                    Err(AdmitError::Busy(busy)) => {
                        tracing::warn!(%lane, route, %model, reason = %busy.reason, "lemonade relay: busy, try again");
                        let _ = guest.write_all(&busy_response(&busy)).await;
                        let _ = guest.shutdown().await;
                        return;
                    }
                    Err(AdmitError::Refused { name, model }) => {
                        let hint = guard.refusal_hint(name, &model).await;
                        self.refuse(
                            &mut guest,
                            &lane,
                            route,
                            Refusal::with(403, name, &model).hinted(hint),
                        )
                        .await;
                        return;
                    }
                }
            }
            // A delegated call with no guard to hold the cap is refused: Lemonade
            // would otherwise auto-load an unresident model (2700-jake).
            _ if checked.delegate => {
                self.refuse(
                    &mut guest,
                    &lane,
                    route,
                    Refusal::new(403, "delegate-unguarded"),
                )
                .await;
                return;
            }
            _ => None,
        };
        // 5. Global serialisation for media generation.
        let _media = if checked.route.serialised {
            match self.media_gate.clone().acquire_owned().await {
                Ok(p) => Some(p),
                Err(_) => return,
            }
        } else {
            None
        };
        // 5a. Room for a GPU job (2918-ciqi), held until the reply ends.
        let _gpu_job = match (&self.chat_guard, &checked.model) {
            (Some(guard), Some(model)) if route.starts_with("/api/v1/images/") => {
                let free = match guard.gpu_job_state() {
                    Some(_) => self.free_gpu_mib().await,
                    None => None,
                };
                match guard.begin_gpu_job(model, free).await {
                    Ok(permit) => permit,
                    Err(busy) => {
                        tracing::warn!(%lane, route, %model, reason = %busy.reason, "lemonade relay: busy, try again");
                        let _ = guest.write_all(&busy_response(&busy)).await;
                        let _ = guest.shutdown().await;
                        return;
                    }
                }
            }
            _ => None,
        };
        // 5b. Embed residency (2560-erpl): fail closed with the same named 403
        // as a withheld model, before any byte reaches Lemonade.
        let embed_model = match (&self.embed_guard, &checked.model) {
            (Some(guard), Some(model)) if route == "/api/v1/embeddings" => {
                if let Err(e) = guard.ensure(model).await {
                    tracing::warn!(%lane, %model, error = %e, "lemonade relay: embed re-preload failed; refusing");
                    self.refuse(
                        &mut guest,
                        &lane,
                        route,
                        Refusal::with(403, "model-not-approved", model),
                    )
                    .await;
                    return;
                }
                Some((guard, model.clone()))
            }
            _ => None,
        };
        // 6. Upstream: fixed address, rebuilt head, exactly one request.
        let mut upstream = match tokio::time::timeout(
            self.config.connect_timeout,
            tokio::net::TcpStream::connect(self.config.upstream),
        )
        .await
        {
            Ok(Ok(s)) => s,
            Ok(Err(_)) => {
                self.refuse(
                    &mut guest,
                    &lane,
                    route,
                    Refusal::new(502, "upstream-unreachable"),
                )
                .await;
                return;
            }
            Err(_) => {
                self.refuse(
                    &mut guest,
                    &lane,
                    route,
                    Refusal::new(504, "upstream-connect-timeout"),
                )
                .await;
                return;
            }
        };
        let mut head = format!(
            "{} {} HTTP/1.1\r\nHost: {host}\r\n",
            checked.route.method,
            checked.route.path,
            host = upstream_host_header(self.config.upstream)
        );
        if let Some(ct) = &checked.content_type {
            head.push_str(&format!("Content-Type: {ct}\r\n"));
        }
        if let Some(acc) = &checked.accept {
            head.push_str(&format!("Accept: {acc}\r\n"));
        }
        head.push_str(&format!(
            "Content-Length: {}\r\nConnection: close\r\n\r\n",
            checked.body.len()
        ));
        if upstream.write_all(head.as_bytes()).await.is_err()
            || upstream.write_all(&checked.body).await.is_err()
        {
            self.refuse(
                &mut guest,
                &lane,
                route,
                Refusal::new(502, "upstream-write-failed"),
            )
            .await;
            return;
        }
        // 7. Response back, under the route's idle cap.
        let idle = read_idle_for(checked.route, &self.config);
        let mut chunk = vec![0u8; 64 * 1024];
        let mut first = true;
        let observed = match (&self.observer, &checked.model) {
            (Some(o), Some(model))
                if matches!(
                    route,
                    "/api/v1/embeddings" | "/api/v1/chat/completions" | "/api/v1/completions"
                ) =>
            {
                Some((o.clone(), model.clone()))
            }
            _ => None,
        };
        let mut seen: Vec<u8> = Vec::new();
        // 3010-7cev: Lemonade is silent while it reads a long prompt, so a
        // caller that left is seen on its own side, not at the next write. Its
        // end of stream counts as leaving; dropping `upstream` stops the turn.
        let mut extra = [0u8; 1024];
        loop {
            let read = async {
                loop {
                    tokio::select! {
                        biased;
                        got = upstream.read(&mut chunk) => return Some(got),
                        more = guest.read(&mut extra) => {
                            // Bytes after the request are ignored, as before.
                            if !matches!(more, Ok(n) if n > 0) {
                                return None;
                            }
                        }
                    }
                }
            };
            let got = match tokio::time::timeout(idle, read).await {
                Ok(None) => {
                    tracing::info!(%lane, route, "lemonade relay: caller left; request dropped");
                    break;
                }
                Ok(Some(got)) => Ok(got),
                Err(e) => Err(e),
            };
            match got {
                Ok(Ok(0)) => break,
                Ok(Ok(n)) => {
                    if std::mem::take(&mut first)
                        && let Some((guard, model)) = &embed_model
                        && chunk[..n].starts_with(b"HTTP/1.1 500")
                    {
                        guard.invalidate(model).await;
                    }
                    if observed.is_some() && seen.len() < OBSERVE_CAP {
                        let take = n.min(OBSERVE_CAP - seen.len());
                        seen.extend_from_slice(&chunk[..take]);
                    }
                    if guest.write_all(&chunk[..n]).await.is_err() {
                        break;
                    }
                }
                Ok(Err(_)) => break,
                Err(_) => {
                    tracing::warn!(%lane, route, "lemonade relay: idle timeout hit");
                    break;
                }
            }
        }
        let _ = guest.shutdown().await;
        if let Some((o, model)) = observed {
            o.observe(route, &model, &seen);
        }
    }

    /// One catalog entry per approved id, in approved (sorted) order, as the
    /// upstream catalog wrote it. Approval is decided on ids exactly as in
    /// [`Relay::approved`]; the entry only adds metadata.
    async fn approved_entries(&self) -> io::Result<Vec<serde_json::Value>> {
        let entries = self.catalog.entries().await?;
        let ids: Vec<String> = entries
            .iter()
            .filter_map(|m| m.get("id").and_then(|i| i.as_str()).map(str::to_string))
            .collect();
        let set = approved_models_except(&ids, &withheld_models());
        Ok(set
            .iter()
            .filter_map(|id| {
                entries
                    .iter()
                    .find(|m| m.get("id").and_then(|i| i.as_str()) == Some(id.as_str()))
                    .cloned()
            })
            .collect())
    }

    /// `GET /api/v1/health` from the fixed upstream, projected (2587-rbsy).
    async fn upstream_health(&self) -> io::Result<String> {
        let body = self.upstream_get("/api/v1/health").await?;
        project_health(&body).map_err(io::Error::other)
    }

    /// Lemonade's `/system-stats` body, or None. Bounded: the counters are an
    /// extra, so a slow answer never holds `/health` back (doris: 6-13 ms).
    async fn upstream_stats(&self) -> Option<Vec<u8>> {
        let read = self.upstream_get("/api/v1/system-stats");
        match tokio::time::timeout(STATS_TIMEOUT, read).await {
            Ok(Ok(body)) => Some(body),
            Ok(Err(e)) => {
                tracing::debug!(error = %e, "lemonade relay: /system-stats unavailable");
                None
            }
            Err(_) => {
                tracing::debug!("lemonade relay: /system-stats timed out");
                None
            }
        }
    }

    /// The most free memory on one GPU now, less the display reserve.
    async fn free_gpu_mib(&self) -> Option<u64> {
        let ram = self.host_ram.as_ref()?.measure();
        let stats = self.upstream_stats().await;
        memory::host_memory(stats.as_deref(), ram)["gpus"]
            .as_array()?
            .iter()
            .filter_map(|g| g["free_mib"].as_u64())
            .max()
    }

    /// One JSON GET from the fixed upstream; `path` is never a guest's.
    async fn upstream_get(&self, path: &'static str) -> io::Result<Vec<u8>> {
        let mut sock = tokio::time::timeout(
            self.config.connect_timeout,
            tokio::net::TcpStream::connect(self.config.upstream),
        )
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "connect timeout"))??;
        sock.write_all(
            format!(
                "GET {path} HTTP/1.1\r\nHost: {host}\r\n\
                 Accept: application/json\r\nConnection: close\r\n\r\n",
                host = upstream_host_header(self.config.upstream)
            )
            .as_bytes(),
        )
        .await?;
        let mut raw = Vec::new();
        let mut chunk = [0u8; 16 * 1024];
        loop {
            let n = tokio::time::timeout(self.config.idle_timeout, sock.read(&mut chunk))
                .await
                .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "read timeout"))??;
            if n == 0 {
                break;
            }
            raw.extend_from_slice(&chunk[..n]);
            if raw.len() > JSON_BODY_CAP {
                return Err(io::Error::other(format!("{path} response too large")));
            }
        }
        response_body(&raw).map_err(io::Error::other)
    }

    async fn approved(&self) -> io::Result<BTreeSet<String>> {
        Ok(approved_models_except(
            &self.catalog.downloaded().await?,
            &withheld_models(),
        ))
    }

    async fn refuse<S: AsyncWrite + Unpin>(
        &self,
        guest: &mut S,
        lane: &str,
        route: &str,
        refusal: Refusal,
    ) {
        tracing::warn!(lane, route = %printable(route), refusal = %refusal.body(), "lemonade relay: refused");
        let _ = guest.write_all(&refusal.response()).await;
        let _ = guest.shutdown().await;
    }

    /// Read and verify `LRLY1 <lane> <hex>\n`. Returns the lane, its gate, and
    /// any bytes already read past the preamble.
    async fn read_preamble<S: AsyncRead + Unpin>(
        &self,
        guest: &mut S,
        mut buf: Vec<u8>,
    ) -> Option<(String, LaneGates, Vec<u8>)> {
        let mut chunk = [0u8; 256];
        let nl = tokio::time::timeout(self.config.preamble_timeout, async {
            loop {
                if let Some(p) = buf.iter().position(|&b| b == b'\n') {
                    return Some(p);
                }
                if buf.len() > MAX_PREAMBLE {
                    return None;
                }
                let n = guest.read(&mut chunk).await.ok()?;
                if n == 0 {
                    return None;
                }
                buf.extend_from_slice(&chunk[..n]);
            }
        })
        .await
        .ok()??;
        if nl > MAX_PREAMBLE {
            return None;
        }
        let line = std::str::from_utf8(&buf[..nl]).ok()?;
        let mut parts = line.trim_end_matches('\r').split(' ');
        let (magic, lane, token) = (parts.next()?, parts.next()?, parts.next()?);
        if magic != PREAMBLE_MAGIC || parts.next().is_some() {
            return None;
        }
        let lane_ok = !lane.is_empty()
            && lane.len() <= 64
            && lane
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'));
        if !lane_ok {
            return None;
        }
        // Verify against the guest's CURRENT table: a cache older than the
        // refresh interval is re-read first, so a relaunch's rotation (and a
        // stopped forge's revocation) take effect on the next request rather
        // than lingering in the tray. Rate-limited inside.
        self.refresh_lanes().await;
        if let Some(age) = self.lanes.stale() {
            tracing::warn!("note:relay-lanes-stale:{}", age.as_secs());
            return None;
        }
        let gates = self.lanes.verify(lane, token)?;
        Some((lane.to_string(), gates, buf[nl + 1..].to_vec()))
    }

    /// Parse one request head with httparse, apply the route, framing and cap
    /// rules, read the body, and check the model. Errors carry the route label
    /// for the log.
    async fn read_and_check<S: AsyncRead + AsyncWrite + Unpin>(
        &self,
        guest: &mut S,
        buf: &mut Vec<u8>,
        lane: &str,
        gates: &LaneGates,
    ) -> Result<Checked, (String, Refusal)> {
        let idle = self.config.idle_timeout;
        let mut chunk = vec![0u8; 64 * 1024];
        // Head.
        let head_len = loop {
            let mut headers = [httparse::EMPTY_HEADER; MAX_HEADERS];
            let mut req = httparse::Request::new(&mut headers);
            match req.parse(buf) {
                Ok(httparse::Status::Complete(n)) => break n,
                Ok(httparse::Status::Partial) => {}
                Err(_) => return Err(("-".into(), Refusal::new(400, "malformed-request"))),
            }
            if buf.len() > MAX_HEAD {
                return Err(("-".into(), Refusal::new(400, "request-head-too-large")));
            }
            match tokio::time::timeout(idle, guest.read(&mut chunk)).await {
                Ok(Ok(0)) | Ok(Err(_)) => {
                    return Err(("-".into(), Refusal::new(400, "malformed-request")));
                }
                Ok(Ok(n)) => buf.extend_from_slice(&chunk[..n]),
                Err(_) => {
                    tracing::warn!(lane, "lemonade relay: idle timeout (120 s) reading head");
                    return Err(("-".into(), Refusal::new(400, "idle-timeout")));
                }
            }
        };
        let mut headers = [httparse::EMPTY_HEADER; MAX_HEADERS];
        let mut req = httparse::Request::new(&mut headers);
        let _ = req.parse(&buf[..head_len]);
        let method = req.method.unwrap_or("").to_string();
        let target = req.path.unwrap_or("").to_string();
        let route_label = printable(&target);

        let header = |name: &str| -> Vec<String> {
            req.headers
                .iter()
                .filter(|h| h.name.eq_ignore_ascii_case(name))
                .map(|h| String::from_utf8_lossy(h.value).trim().to_string())
                .collect()
        };
        let err = |r: Refusal| (route_label.clone(), r);

        // Upgrades (websockets) never pass.
        let upgrade = !header("upgrade").is_empty()
            || header("connection")
                .iter()
                .any(|v| v.to_ascii_lowercase().contains("upgrade"));
        if upgrade {
            return Err(err(Refusal::with(403, "upgrade-not-allowed", &target)));
        }
        // Route.
        let (path, has_query) = normalise_target(&target).map_err(err)?;
        let route = find_route(&method, &path)
            .ok_or_else(|| err(Refusal::with(403, "route-not-allowed", &path)))?;
        if has_query && route.body != BodyKind::None {
            return Err(err(Refusal::with(403, "query-not-allowed", &path)));
        }
        // Framing.
        let cl = header("content-length");
        let te = header("transfer-encoding");
        if !cl.is_empty() && !te.is_empty() {
            return Err(err(Refusal::new(
                400,
                "content-length-with-transfer-encoding",
            )));
        }
        if !te.is_empty() {
            return Err(err(Refusal::new(411, "transfer-encoding-not-supported")));
        }
        if cl.len() > 1 {
            return Err(err(Refusal::new(400, "duplicate-content-length")));
        }
        let content_length: usize = match cl.first() {
            Some(v) if !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()) => v
                .parse()
                .map_err(|_| err(Refusal::new(413, "body-too-large")))?,
            Some(_) => return Err(err(Refusal::new(400, "malformed-content-length"))),
            None => 0,
        };
        let cap = match route.body {
            BodyKind::None => 0,
            BodyKind::Json => JSON_BODY_CAP,
            BodyKind::Media => MEDIA_BODY_CAP,
        };
        if content_length > cap {
            tracing::warn!(
                lane,
                route = route.path,
                content_length,
                cap,
                "lemonade relay: body cap hit"
            );
            return Err(err(Refusal::new(413, "body-too-large")));
        }
        if route.body != BodyKind::None && cl.is_empty() {
            return Err(err(Refusal::new(411, "length-required")));
        }
        let content_type = header("content-type").into_iter().next();
        let accept = header("accept")
            .into_iter()
            .next()
            .filter(|a| a.bytes().all(|b| b.is_ascii_graphic() || b == b' '));
        let delegate = !header(DELEGATE_HEADER).is_empty();
        let expect_continue = header("expect")
            .iter()
            .any(|v| v.eq_ignore_ascii_case("100-continue"));

        // Per-lane concurrency, before a body byte is read. Only a chat body
        // can name a declared model, so everything else takes its general
        // permit here too; a chat body's second permit waits for its model.
        let at_cap = || err(Refusal::new(429, "lane-concurrency-cap"));
        let take = |g: &Arc<Semaphore>| g.clone().try_acquire_owned().map_err(|_| at_cap());
        let chat = route.path == "/api/v1/chat/completions";
        let mut permits = match route.body {
            BodyKind::None => vec![take(&gates.reads)?],
            BodyKind::Json | BodyKind::Media => vec![take(&gates.bodies)?],
        };
        if route.body != BodyKind::None && !chat {
            permits.push(take(&gates.inflight)?);
        }

        // Body: exactly Content-Length bytes; anything after is pipelining.
        let mut body = buf[head_len..].to_vec();
        if body.len() > content_length {
            return Err(err(Refusal::new(400, "pipelining-not-allowed")));
        }
        if expect_continue && body.len() < content_length {
            let _ = guest.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").await;
        }
        while body.len() < content_length {
            let want = (content_length - body.len()).min(chunk.len());
            match tokio::time::timeout(idle, guest.read(&mut chunk[..want])).await {
                Ok(Ok(0)) | Ok(Err(_)) => return Err(err(Refusal::new(400, "truncated-body"))),
                Ok(Ok(n)) => body.extend_from_slice(&chunk[..n]),
                Err(_) => {
                    tracing::warn!(
                        lane,
                        route = route.path,
                        "lemonade relay: idle timeout (120 s) reading body"
                    );
                    return Err(err(Refusal::new(400, "idle-timeout")));
                }
            }
        }

        // Model.
        let mut checked_model = None;
        if route.body != BodyKind::None {
            let ct = content_type.clone().unwrap_or_default();
            let mime = ct
                .split(';')
                .next()
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            let model = match (mime.as_str(), route.body) {
                ("application/json", _) => json_model(&body),
                ("multipart/form-data", BodyKind::Media) => multipart_model(&ct, &body),
                _ => Err(Refusal::with(415, "content-type-not-allowed", &mime)),
            }
            .map_err(err)?;
            let approved = self.approved().await.map_err(|e| {
                tracing::warn!(lane, error = %e, "lemonade relay: catalog unavailable");
                err(Refusal::new(502, "catalog-unavailable"))
            })?;
            if !approved.contains(&model) {
                return Err(err(Refusal::with(403, "model-not-approved", &model)));
            }
            if chat {
                let slots = self.chat_guard.as_ref().map_or(0, |g| g.slots(&model));
                permits.push(if slots > PER_LANE_CONCURRENCY {
                    gates.model(&model, slots).ok_or_else(at_cap)?
                } else {
                    take(&gates.inflight)?
                });
            }
            checked_model = Some(model);
        }
        Ok(Checked {
            route,
            model: checked_model,
            content_type,
            accept,
            body,
            delegate,
            _permits: permits,
        })
    }
}

/// Whether the tray runs the relay at all. OPT-IN
/// (`TILLANDSIAS_LEMONADE_RELAY=1`): without it the tray never dials, so the
/// guest never arms a lane, mints a credential or starts a forwarder.
#[cfg_attr(not(target_os = "windows"), allow(dead_code))]
pub fn relay_opted_in() -> bool {
    opted_in_from(std::env::var("TILLANDSIAS_LEMONADE_RELAY").ok().as_deref())
}

/// The flag's meaning, without the env read. Unset, empty or anything but an
/// explicit yes is OFF: #1747 lands dark. Read on the HOST only.
pub fn opted_in_from(value: Option<&str>) -> bool {
    value.is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "on" | "true"))
}

// ─── The dialer (platform-neutral) ───────────────────────────────────────────

/// Tray connections per VM boot, parked or serving: each worker serves its
/// connection to the end, so this bounds every lane's requests TOGETHER. It
/// covers two lanes at their bound, reads included (2753-q6mt): four let one
/// lane's answers leave none for its own /health read.
pub const PARKED_DIALS: usize = 2 * (MAX_LANE_SLOTS + PER_LANE_READS) as usize;
/// Capped backoff between failed dials (the guest may be booting): 1, 2, 4, 8,
/// 16, then 30 s; back to 1 s after a successful dial. Each Windows dial starts
/// an `hcsdiag`, and an unanswered one now fails after 5 s (795-tb4a), so a
/// lower cap would start them about once a second across the pool.
#[derive(Debug)]
pub struct DialBackoff {
    next: Duration,
}

impl DialBackoff {
    pub const FIRST: Duration = Duration::from_secs(1);
    pub const MAX: Duration = Duration::from_secs(30);

    /// The delay before the next attempt, then double it up to the cap.
    pub fn next_delay(&mut self) -> Duration {
        let d = self.next;
        self.next = (self.next * 2).min(Self::MAX);
        d
    }

    /// A dial succeeded.
    pub fn reset(&mut self) {
        self.next = Self::FIRST;
    }
}

impl Default for DialBackoff {
    fn default() -> Self {
        Self { next: Self::FIRST }
    }
}

/// Keeps [`PARKED_DIALS`] outbound connections parked on the guest's relay
/// listener, for ONE guest boot at a time. [`Dialer::arm`] with a new boot id
/// bumps the generation: every worker of the old generation exits (even one
/// parked mid-dial or mid-wait), and a fresh pool starts.
pub struct Dialer {
    generation: tokio::sync::watch::Sender<u64>,
    armed_for: Mutex<Option<String>>,
}

impl Default for Dialer {
    fn default() -> Self {
        Self {
            generation: tokio::sync::watch::channel(0).0,
            armed_for: Mutex::new(None),
        }
    }
}

impl Dialer {
    /// Arm for `boot_id`. `None` when already armed for it (no new workers);
    /// otherwise the new workers' handles.
    pub fn arm<D, F, S>(
        &self,
        boot_id: &str,
        relay: Arc<Relay>,
        parked: usize,
        dial: D,
    ) -> Option<Vec<tokio::task::JoinHandle<()>>>
    where
        D: Fn() -> F + Clone + Send + Sync + 'static,
        F: Future<Output = io::Result<S>> + Send + 'static,
        S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
        {
            let mut armed = self.armed_for.lock().unwrap_or_else(|p| p.into_inner());
            if armed.as_deref() == Some(boot_id) {
                return None;
            }
            *armed = Some(boot_id.to_string());
        }
        let mine = {
            let mut next = 0;
            self.generation.send_modify(|g| {
                *g += 1;
                next = *g;
            });
            next
        };
        tracing::info!(boot_id, generation = mine, "lemonade relay dialer armed");
        Some(
            (0..parked)
                .map(|_| {
                    let (rx, relay, dial) =
                        (self.generation.subscribe(), relay.clone(), dial.clone());
                    tokio::spawn(dial_worker(mine, rx, relay, dial))
                })
                .collect(),
        )
    }
}

async fn dial_worker<D, F, S>(
    mine: u64,
    mut generation: tokio::sync::watch::Receiver<u64>,
    relay: Arc<Relay>,
    dial: D,
) where
    D: Fn() -> F + Send + Sync + 'static,
    F: Future<Output = io::Result<S>> + Send + 'static,
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let mut backoff = DialBackoff::default();
    loop {
        if *generation.borrow() != mine {
            return;
        }
        let superseded = async {
            while generation.changed().await.is_ok() {
                if *generation.borrow() != mine {
                    return;
                }
            }
        };
        let work = async {
            match dial().await {
                Ok(stream) => {
                    backoff.reset();
                    relay.serve_parked(stream).await
                }
                Err(e) => {
                    let wait = backoff.next_delay();
                    tracing::debug!(error = %e, ?wait, "lemonade relay: dial failed; backing off");
                    tokio::time::sleep(wait).await;
                }
            }
        };
        tokio::select! {
            _ = superseded => return,
            _ = work => {}
        }
    }
}

// ─── hvsocket dial + control-wire lanes (Windows only) ───────────────────────

pub mod chat;
pub mod embed;
pub mod memory;
pub use chat::{
    AdmitError, ChatGuard, ChatPermit, ChatPolicy, RoomCheck, chat_load_body,
    chat_load_body_with_args,
};

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
