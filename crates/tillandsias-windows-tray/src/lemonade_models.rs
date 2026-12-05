//! 2457-lcat: the Lemonade model catalog per role, and the TRAY-SIDE first-use
//! pull behind consent.
//!
//! - The catalog is tracked data (`images/models/lemonade-catalog.tsv`): each
//!   row maps a role to a Lemonade id, a preferred device (GPU > NPU > CPU), a
//!   download size and a licence class (`open:<spdx>` or `gated:<name>`).
//! - [`recommend`] picks a role's first row whose device is present and, for a
//!   GPU row, whose size fits the discrete VRAM budget (968-mp4e `vram_gb`).
//! - [`ensure_role`] is the first-use flow. A downloaded model is ready. A
//!   missing OPEN model asks once: the offer carries a host-minted single-use
//!   token bound to the role and model (the `imagegen_consent` shape). Spending
//!   it records a standing host grant, then the tray `POST /api/v1/pull`s and
//!   polls `GET /api/v1/downloads`. A missing GATED model is refused by name
//!   (`refused:model-pull:licence-gated:<id>:<licence>`) until the
//!   OS-verified approval signer (2458-whel) exists: the tray never accepts a
//!   licence on the operator's behalf.
//! - DARK: with the host-only `TILLANDSIAS_LEMONADE_RELAY` flag off nothing is
//!   asked, listed or pulled. Downloads go straight to Lemonade on host
//!   loopback, never through the forge relay. Nothing here deletes a model or
//!   changes Lemonade's backend.
//!
//! @trace order:2457-lcat, order:2456-lrly, order:1874-p8w7

use std::collections::{HashMap, HashSet};
use std::io;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use tillandsias_host_shell::menu_state::MenuItem;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::lemonade_relay;
pub use crate::lemonade_relay::BoxFuture;

/// How long an offer's token stays valid (same as imagegen_consent).
pub const TOKEN_TTL: Duration = Duration::from_secs(600);

/// Assumed fetch rate for the minutes estimate.
pub const ASSUMED_DOWNLOAD_BYTES_PER_S: u64 = 10_000_000;

/// The permissive register (2477-lgrt): the SPDX ids the media licence register
/// allows (scripts/lua/check-model-licence-register.lua `ALLOWED`; a test keeps
/// the two equal). Only these take a tray click as download consent; any other
/// licence needs the OS-verified accept-licence (2458-whel) and until then is
/// refused.
pub const PERMISSIVE_SPDX: &[&str] = &[
    "apache-2.0",
    "mit",
    "bsd-3-clause",
    "unlicense",
    "openrail++",
    "creativeml-openrail-m",
    "openrail",
    "openrail-m",
    "cc-by-4.0",
];

pub use tillandsias_core::local_models::{Entry, HostDevices, Licence, recommend};
#[cfg(test)]
use tillandsias_core::local_models::{catalog, parse_catalog};

/// One model's state in `GET /api/v1/downloads`.
#[derive(Debug, Clone, PartialEq)]
pub enum PullProgress {
    Running {
        percent: Option<f64>,
    },
    Done,
    Failed(String),
    /// Not listed (not started, or already finished and dropped).
    Absent,
}

/// Find `id` in a downloads body. Lenient about the envelope: a bare array,
/// or one under `downloads` / `data`; the id under `model_name`/`model`/`id`.
pub fn parse_progress(body: &[u8], id: &str) -> Result<PullProgress, String> {
    let v: serde_json::Value =
        serde_json::from_slice(body).map_err(|e| format!("downloads is not JSON: {e}"))?;
    let list = v
        .as_array()
        .or_else(|| v.get("downloads").and_then(|d| d.as_array()))
        .or_else(|| v.get("data").and_then(|d| d.as_array()))
        .ok_or("downloads has no list")?;
    let Some(row) = list.iter().find(|r| {
        ["model_name", "model", "id"]
            .iter()
            .any(|k| r.get(k).and_then(|x| x.as_str()) == Some(id))
    }) else {
        return Ok(PullProgress::Absent);
    };
    let status = row
        .get("status")
        .and_then(|s| s.as_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    Ok(match status.as_str() {
        "completed" | "complete" | "done" | "success" => PullProgress::Done,
        "failed" | "error" | "cancelled" | "canceled" => PullProgress::Failed(
            row.get("error")
                .and_then(|e| e.as_str())
                .unwrap_or(&status)
                .to_string(),
        ),
        _ => PullProgress::Running {
            percent: row
                .get("progress")
                .or_else(|| row.get("percent"))
                .and_then(|p| p.as_f64()),
        },
    })
}

/// The tray's admin view of Lemonade: list, pull, poll. No delete on purpose.
pub trait LemonadeAdmin: Send + Sync {
    fn downloaded(&self) -> BoxFuture<'_, io::Result<Vec<String>>>;
    fn pull(&self, id: &str) -> BoxFuture<'_, io::Result<()>>;
    fn progress(&self, id: &str) -> BoxFuture<'_, io::Result<PullProgress>>;
}

/// Lemonade over plain HTTP on host loopback.
pub struct HttpAdmin {
    pub upstream: SocketAddr,
    pub timeout: Duration,
}

impl HttpAdmin {
    pub fn at(upstream: SocketAddr) -> Self {
        Self {
            upstream,
            timeout: Duration::from_secs(10),
        }
    }

    pub fn tray_default() -> Self {
        Self::at(
            lemonade_relay::LEMONADE_UPSTREAM
                .parse()
                .expect("LEMONADE_UPSTREAM is a socket address"),
        )
    }

    async fn call(&self, method: &str, path: &str, body: Option<&str>) -> io::Result<Vec<u8>> {
        let t = self.timeout;
        let mut sock = tokio::time::timeout(t, tokio::net::TcpStream::connect(self.upstream))
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "lemonade connect timeout"))??;
        let host = self.upstream;
        let req = match body {
            Some(b) => format!(
                "{method} {path} HTTP/1.1\r\nHost: {host}\r\nAccept: application/json\r\n\
                 Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{b}",
                b.len()
            ),
            None => format!(
                "{method} {path} HTTP/1.1\r\nHost: {host}\r\nAccept: application/json\r\n\
                 Connection: close\r\n\r\n"
            ),
        };
        sock.write_all(req.as_bytes()).await?;
        let mut raw = Vec::new();
        tokio::time::timeout(t, async {
            let mut chunk = [0u8; 16 * 1024];
            loop {
                let n = sock.read(&mut chunk).await?;
                if n == 0 {
                    return Ok::<(), io::Error>(());
                }
                raw.extend_from_slice(&chunk[..n]);
                if raw.len() > 16 * 1024 * 1024 {
                    return Err(io::Error::other("lemonade response too large"));
                }
            }
        })
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "lemonade read timeout"))??;
        lemonade_relay::response_body(&raw).map_err(io::Error::other)
    }
}

impl LemonadeAdmin for HttpAdmin {
    fn downloaded(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        Box::pin(async move {
            let body = self.call("GET", "/api/v1/models", None).await?;
            lemonade_relay::parse_downloaded_models(&body).map_err(io::Error::other)
        })
    }

    fn pull(&self, id: &str) -> BoxFuture<'_, io::Result<()>> {
        let body = serde_json::json!({ "model_name": id }).to_string();
        Box::pin(async move {
            self.call("POST", "/api/v1/pull", Some(&body)).await?;
            Ok(())
        })
    }

    fn progress(&self, id: &str) -> BoxFuture<'_, io::Result<PullProgress>> {
        let id = id.to_string();
        Box::pin(async move {
            let body = self.call("GET", "/api/v1/downloads", None).await?;
            parse_progress(&body, &id).map_err(io::Error::other)
        })
    }
}

// ─── Embed preload (order 2557-qemb, ruling (b)) ────────────────────────────

/// The Local Experts embedding default (cheatsheets/runtime/
/// lemonade-role-model-benchmark.md).
pub const EMBED_DEFAULT_MODEL: &str = "Qwen3-Embedding-0.6B-GGUF";
/// Fallback order after the default; then any other embeddings model.
pub const EMBED_FALLBACK_ORDER: &[&str] = &["Qwen3-Embedding-4B-GGUF", "nomic-embed-text-v1-GGUF"];
/// PINNED: Lemonade's default n_ubatch 512 answers HTTP 500 on long chunks.
pub const EMBED_LLAMACPP_ARGS: &str = "--parallel 1 -b 2048 -ub 2048";

/// The `/api/v1/load` body for an embedding model.
pub fn embed_load_body(id: &str) -> String {
    serde_json::json!({ "model_name": id, "llamacpp_args": EMBED_LLAMACPP_ARGS }).to_string()
}

/// Ids Lemonade reports `downloaded: true` AND labels `embeddings`.
pub fn parse_downloaded_embedding_models(body: &[u8]) -> Result<Vec<String>, String> {
    let v: serde_json::Value =
        serde_json::from_slice(body).map_err(|e| format!("bad /models json: {e}"))?;
    let data = v
        .get("data")
        .and_then(|d| d.as_array())
        .ok_or("no data array in /models")?;
    Ok(data
        .iter()
        .filter(|m| m.get("downloaded").and_then(|d| d.as_bool()) == Some(true))
        .filter(|m| {
            m.get("labels")
                .and_then(|l| l.as_array())
                .is_some_and(|l| l.iter().any(|x| x.as_str() == Some("embeddings")))
        })
        .filter_map(|m| m.get("id").and_then(|i| i.as_str()).map(str::to_string))
        .collect())
}

/// Default, then [`EMBED_FALLBACK_ORDER`], then the first other one.
pub fn pick_embed_model(embedding: &[String]) -> Option<String> {
    std::iter::once(EMBED_DEFAULT_MODEL)
        .chain(EMBED_FALLBACK_ORDER.iter().copied())
        .find(|want| embedding.iter().any(|h| h == want))
        .map(str::to_string)
        .or_else(|| embedding.first().cloned())
}

/// What the preload needs from Lemonade: the raw model list and a load. No pull.
pub trait EmbedAdmin: Send + Sync {
    fn models_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>>;
    fn load(&self, body: String) -> BoxFuture<'_, io::Result<()>>;
    /// Model ids Lemonade has resident now (`GET /api/v1/health`,
    /// `all_models_loaded[].model_name`). Order 2560-erpl.
    fn loaded_models(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        Box::pin(async { Err(io::Error::other("loaded_models unsupported")) })
    }
    /// The raw `GET /api/v1/health` body (`all_models_loaded[].type`,
    /// `max_models` per pool). Order 2585-lmpl.
    fn health_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        Box::pin(async { Err(io::Error::other("health unsupported")) })
    }
}

/// `all_models_loaded[].model_name` from a Lemonade `/health` body.
pub fn parse_loaded_models(body: &[u8]) -> Result<Vec<String>, String> {
    let v: serde_json::Value =
        serde_json::from_slice(body).map_err(|e| format!("bad /health json: {e}"))?;
    let all = v
        .get("all_models_loaded")
        .and_then(|d| d.as_array())
        .ok_or("no all_models_loaded array in /health")?;
    Ok(all
        .iter()
        .filter_map(|m| {
            m.get("model_name")
                .and_then(|i| i.as_str())
                .map(str::to_string)
        })
        .collect())
}

impl EmbedAdmin for HttpAdmin {
    fn models_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        Box::pin(async move { self.call("GET", "/api/v1/models", None).await })
    }
    fn load(&self, body: String) -> BoxFuture<'_, io::Result<()>> {
        Box::pin(async move {
            self.call("POST", "/api/v1/load", Some(&body)).await?;
            Ok(())
        })
    }
    fn loaded_models(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        Box::pin(async move {
            let body = self.call("GET", "/api/v1/health", None).await?;
            parse_loaded_models(&body).map_err(io::Error::other)
        })
    }
    fn health_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        Box::pin(async move { self.call("GET", "/api/v1/health", None).await })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EmbedPreload {
    Loaded(String),
    /// The default is not downloaded; a fallback was loaded instead.
    Fallback {
        missing: String,
        loaded: String,
    },
    /// No downloaded embeddings model: nothing loaded, nothing pulled.
    NoModel,
    /// The list or the load failed. Every embedding model is withheld.
    LoadFailed {
        model: String,
        error: String,
    },
}

/// Pre-load the embedding model host-side with the pinned args. FAIL CLOSED:
/// on a failed load `withhold` receives every downloaded embeddings model, so
/// the relay drops them from the approved set and the forge sees no embed
/// model (it degrades as with no endpoint) instead of a 500. On success
/// `withhold` receives an empty list. Never pulls.
pub async fn preload_embed(
    admin: &dyn EmbedAdmin,
    withhold: &mut (dyn FnMut(Vec<String>) + Send),
) -> EmbedPreload {
    let listed = admin
        .models_raw()
        .await
        .map_err(|e| e.to_string())
        .and_then(|b| parse_downloaded_embedding_models(&b));
    let embedding = match listed {
        Ok(e) => e,
        Err(error) => {
            return EmbedPreload::LoadFailed {
                model: EMBED_DEFAULT_MODEL.into(),
                error,
            };
        }
    };
    let Some(pick) = pick_embed_model(&embedding) else {
        return EmbedPreload::NoModel;
    };
    match admin.load(embed_load_body(&pick)).await {
        Ok(()) => {
            withhold(Vec::new());
            if pick == EMBED_DEFAULT_MODEL {
                EmbedPreload::Loaded(pick)
            } else {
                EmbedPreload::Fallback {
                    missing: EMBED_DEFAULT_MODEL.into(),
                    loaded: pick,
                }
            }
        }
        Err(e) => {
            withhold(embedding);
            EmbedPreload::LoadFailed {
                model: pick,
                error: e.to_string(),
            }
        }
    }
}

/// The tray's preload against host Lemonade, with a load-sized timeout; the
/// result goes to tray.log and the withheld set to the relay.
pub async fn tray_preload_embed() -> EmbedPreload {
    let mut admin = HttpAdmin::tray_default();
    admin.timeout = Duration::from_secs(180);
    let got = preload_embed(&admin, &mut lemonade_relay::set_withheld_models).await;
    match &got {
        EmbedPreload::Loaded(m) => tracing::info!(model = %m, "lemonade embed preload: loaded"),
        EmbedPreload::Fallback { missing, loaded } => tracing::info!(
            %missing, %loaded,
            "lemonade embed preload: default not downloaded; loaded fallback"
        ),
        EmbedPreload::NoModel => {
            tracing::info!("lemonade embed preload: no downloaded embeddings model; nothing loaded")
        }
        EmbedPreload::LoadFailed { model, error } => tracing::warn!(
            %model, %error,
            "lemonade embed preload failed; embedding models withheld from the relay (forge degrades)"
        ),
    }
    got
}

// ─── Consent (the imagegen_consent shape) ────────────────────────────────────

#[derive(Debug, Clone)]
struct Offered {
    role: String,
    id: String,
    minted: Instant,
}

#[derive(Default)]
struct BookState {
    granted: HashSet<String>,
    offers: HashMap<String, Offered>,
    minted: usize,
}

/// Host grants per model id plus the single-use offers. Grants live in memory
/// for this tray process (2477-lgrt). With a path, each grant is also appended
/// (`id<TAB>granted_at`) as an audit log that is never read back, so after a
/// restart the operator is asked again.
pub struct ConsentBook {
    state: Mutex<BookState>,
    path: Option<PathBuf>,
}

/// Why a token was not honoured.
#[derive(Debug, PartialEq, Eq)]
enum TokenRefusal {
    Unknown,
    Mismatch,
}

impl ConsentBook {
    pub fn in_memory() -> Self {
        Self {
            state: Mutex::new(BookState::default()),
            path: None,
        }
    }

    pub fn at(path: PathBuf) -> Self {
        Self {
            state: Mutex::new(BookState::default()),
            path: Some(path),
        }
    }

    /// Where the tray keeps it: beside the tray's other state.
    pub fn tray_default() -> Self {
        let base = std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        Self::at(base.join("tillandsias").join("lemonade-pull-grants.tsv"))
    }

    /// How many offers were ever minted (the "asked" count).
    pub fn offers_minted(&self) -> usize {
        self.state.lock().map(|s| s.minted).unwrap_or(0)
    }

    pub fn granted(&self, id: &str) -> bool {
        // 2477-lgrt: only a grant spent in THIS tray process counts. The file
        // is an append-only audit log, never read back: a line anything could
        // plant in the user's files must not authorise a download.
        self.state
            .lock()
            .map(|s| s.granted.contains(id))
            .unwrap_or(false)
    }

    fn offer(&self, role: &str, id: &str) -> String {
        let token =
            uuid::Uuid::new_v4().simple().to_string() + &uuid::Uuid::new_v4().simple().to_string();
        if let Ok(mut s) = self.state.lock() {
            let now = Instant::now();
            s.offers
                .retain(|_, o| now.duration_since(o.minted) < TOKEN_TTL);
            s.offers.insert(
                token.clone(),
                Offered {
                    role: role.to_string(),
                    id: id.to_string(),
                    minted: now,
                },
            );
            s.minted += 1;
        }
        token
    }

    /// The operator said no: spend the token, grant nothing.
    pub fn decline(&self, token: &str) {
        if let Ok(mut s) = self.state.lock() {
            s.offers.remove(token);
        }
    }

    /// Single use: removed whether or not it matches.
    fn redeem(&self, token: &str, role: &str, id: &str) -> Result<(), TokenRefusal> {
        let mut s = self.state.lock().map_err(|_| TokenRefusal::Unknown)?;
        let o = s.offers.remove(token).ok_or(TokenRefusal::Unknown)?;
        if o.minted.elapsed() >= TOKEN_TTL {
            return Err(TokenRefusal::Unknown);
        }
        if o.role != role || o.id != id {
            return Err(TokenRefusal::Mismatch);
        }
        s.granted.insert(id.to_string());
        drop(s);
        self.persist(id);
        Ok(())
    }

    fn persist(&self, id: &str) {
        let Some(path) = &self.path else { return };
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let at = chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ");
        use std::io::Write;
        if let Ok(mut f) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
        {
            let _ = writeln!(f, "{id}\t{at}");
        }
    }

    #[cfg(test)]
    pub fn grant_for_test(&self, id: &str) {
        self.state.lock().unwrap().granted.insert(id.to_string());
    }
}

/// The ask shown to the operator, exactly as written.
pub fn ask_download(e: &Entry) -> String {
    let bytes = (e.size_gb * 1e9) as u64;
    let min = bytes.div_ceil(ASSUMED_DOWNLOAD_BYTES_PER_S * 60).max(1);
    format!(
        "{} ({}) is not on this computer yet: it needs a one-time download of {:.1} GB \
         (about {min} min) and that much disk. Download it?",
        e.id, e.role, e.size_gb
    )
}

/// The first-use flow's answer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// The flag is off: nothing was asked, listed or pulled.
    Dark,
    Ready {
        id: String,
    },
    /// Show `ask`; call again with `token` on yes, or decline it.
    Ask {
        id: String,
        token: String,
        ask: String,
    },
    Pulled {
        id: String,
    },
    Refused(String),
}

#[derive(Debug, Clone, Copy)]
pub struct PollPolicy {
    pub interval: Duration,
    pub max_polls: u32,
}

impl Default for PollPolicy {
    fn default() -> Self {
        Self {
            interval: Duration::from_secs(2),
            max_polls: 3600,
        }
    }
}

fn refused(what: &str) -> Outcome {
    Outcome::Refused(format!("refused:model-pull:{what}"))
}

/// Make `role`'s model available. `opted_in` is
/// [`lemonade_relay::relay_opted_in`] in the tray; tests pass it directly.
#[allow(clippy::too_many_arguments)]
pub async fn ensure_role(
    opted_in: bool,
    cat: &[Entry],
    role: &str,
    host: &HostDevices,
    admin: &dyn LemonadeAdmin,
    book: &ConsentBook,
    token: Option<&str>,
    poll: PollPolicy,
) -> Outcome {
    if !opted_in {
        return Outcome::Dark;
    }
    let have = match admin.downloaded().await {
        Ok(v) => v,
        Err(e) => return refused(&format!("lemonade-unreachable:{e}")),
    };
    // Any downloaded row for the role is ready, even one the chooser would
    // not pick: the operator's own downloads are never second-guessed.
    if let Some(e) = cat
        .iter()
        .filter(|e| e.role == role)
        .find(|e| have.iter().any(|h| h == &e.id))
    {
        return Outcome::Ready { id: e.id.clone() };
    }
    let Some(e) = recommend(cat, role, host) else {
        return refused(&format!("no-model-for-role:{role}"));
    };
    if let Licence::Gated(l) = &e.licence {
        // Until 2458-whel's OS-verified signer exists, never pulled.
        return refused(&format!("licence-gated:{}:{l}", e.id));
    }
    if let Licence::Open(l) = &e.licence
        && !PERMISSIVE_SPDX.contains(&l.as_str())
    {
        // 2477-lgrt: outside the permissive register a click is not enough;
        // the OS-verified accept-licence (2458-whel) does not exist yet.
        return refused(&format!("licence-not-permissive:{}:{l}", e.id));
    }
    if !book.granted(&e.id) {
        match token.filter(|t| !t.is_empty()) {
            None => {
                return Outcome::Ask {
                    id: e.id.clone(),
                    token: book.offer(role, &e.id),
                    ask: ask_download(e),
                };
            }
            Some(t) => match book.redeem(t, role, &e.id) {
                Ok(()) => {}
                Err(TokenRefusal::Unknown) => return refused("consent-unknown"),
                Err(TokenRefusal::Mismatch) => return refused("consent-mismatch"),
            },
        }
    }
    if let Err(err) = admin.pull(&e.id).await {
        return refused(&format!("pull-failed:{}:{err}", e.id));
    }
    for _ in 0..poll.max_polls {
        match admin.progress(&e.id).await {
            Ok(PullProgress::Done) => return Outcome::Pulled { id: e.id.clone() },
            Ok(PullProgress::Failed(why)) => {
                return refused(&format!("pull-failed:{}:{why}", e.id));
            }
            Ok(PullProgress::Absent) => {
                if admin
                    .downloaded()
                    .await
                    .is_ok_and(|v| v.iter().any(|h| h == &e.id))
                {
                    return Outcome::Pulled { id: e.id.clone() };
                }
            }
            Ok(PullProgress::Running { .. }) | Err(_) => {}
        }
        tokio::time::sleep(poll.interval).await;
    }
    refused(&format!("pull-timeout:{}", e.id))
}

// ---- 2478-lcal: the operator-initiated "Local models" tray submenu ----

/// Menu id of the submenu, and the prefix of each role leaf's id.
pub const MENU_LOCAL_MODELS: &str = "lemonade-local-models";
pub const MENU_ROLE_PREFIX: &str = "lemonade-model:";

/// What a role's leaf shows. Computed without minting an offer, with the same
/// order of checks as [`ensure_role`], so a gated or non-permissive model is
/// shown refused by name and is never offered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RoleStatus {
    Ready(String),
    Missing(String),
    Refused(String),
}

pub fn role_status(cat: &[Entry], role: &str, host: &HostDevices, have: &[String]) -> RoleStatus {
    if let Some(e) = cat
        .iter()
        .filter(|e| e.role == role)
        .find(|e| have.iter().any(|h| h == &e.id))
    {
        return RoleStatus::Ready(e.id.clone());
    }
    let Some(e) = recommend(cat, role, host) else {
        return RoleStatus::Refused(format!("refused:model-pull:no-model-for-role:{role}"));
    };
    match &e.licence {
        Licence::Gated(l) => {
            RoleStatus::Refused(format!("refused:model-pull:licence-gated:{}:{l}", e.id))
        }
        Licence::Open(l) if !PERMISSIVE_SPDX.contains(&l.as_str()) => RoleStatus::Refused(format!(
            "refused:model-pull:licence-not-permissive:{}:{l}",
            e.id
        )),
        Licence::Open(_) => RoleStatus::Missing(e.id.clone()),
    }
}

/// The catalog's roles, first-seen order.
fn roles(cat: &[Entry]) -> Vec<&str> {
    let mut out: Vec<&str> = Vec::new();
    for e in cat {
        if !out.contains(&e.role.as_str()) {
            out.push(&e.role);
        }
    }
    out
}

/// The "Local models" submenu, or `None` when the host-only flag is off. Pure:
/// it reads the catalog, the last-known downloaded list and the last click's
/// refusal per role; it never talks to Lemonade or mints an offer.
pub fn local_models_menu(
    opted_in: bool,
    cat: &[Entry],
    host: &HostDevices,
    have: &[String],
    last: &HashMap<String, String>,
) -> Option<MenuItem> {
    if !opted_in {
        return None;
    }
    let children = roles(cat)
        .into_iter()
        .map(|role| {
            let status = match (role_status(cat, role, host, have), last.get(role)) {
                (RoleStatus::Ready(id), _) => format!("ready: {id}"),
                (_, Some(why)) => format!("refused: {why}"),
                (RoleStatus::Missing(id), None) => format!("not downloaded ({id})"),
                (RoleStatus::Refused(why), None) => format!("refused: {why}"),
            };
            MenuItem::leaf(
                format!("{MENU_ROLE_PREFIX}{role}"),
                format!("{role}: {status}"),
            )
        })
        .collect();
    Some(MenuItem::submenu(
        MENU_LOCAL_MODELS,
        "Local models",
        children,
    ))
}

pub fn role_for_menu_id(id: &str) -> Option<&str> {
    id.strip_prefix(MENU_ROLE_PREFIX).filter(|r| !r.is_empty())
}

/// One operator click on a role. `confirm` is the modal Yes/No dialog: it is
/// handed [`Outcome::Ask`]'s `ask` verbatim. Yes spends the token and pulls;
/// No declines it (spent, nothing granted, nothing pulled). Only the tray's
/// own click path calls this.
#[allow(clippy::too_many_arguments)]
pub async fn click_role<F, Fut>(
    opted_in: bool,
    cat: &[Entry],
    role: &str,
    host: &HostDevices,
    admin: &dyn LemonadeAdmin,
    book: &ConsentBook,
    poll: PollPolicy,
    confirm: F,
) -> Outcome
where
    F: FnOnce(String) -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    let first = ensure_role(opted_in, cat, role, host, admin, book, None, poll).await;
    let Outcome::Ask { token, ask, .. } = first else {
        return first;
    };
    if confirm(ask).await {
        ensure_role(opted_in, cat, role, host, admin, book, Some(&token), poll).await
    } else {
        book.decline(&token);
        refused("declined")
    }
}

/// What this host can run (2492-tdev, Windows side): DXGI adapters and PnP
/// ComputeAccelerator presence, or the shared fallback when the probe fails.
pub fn tray_host_devices() -> HostDevices {
    crate::host_devices::host_devices()
}

#[cfg(test)]
#[path = "lemonade_models_tests.rs"]
mod tests;
