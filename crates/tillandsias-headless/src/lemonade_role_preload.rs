//! Order 2609-kncz (task 4.2): host-side preload of the `linux` role set, the
//! Linux twin of the Windows tray's 2585-lmpl (`role_preload.rs`).
//!
//! - Only in host mode (`lemonade_host`: opt-in plus a loopback health answer),
//!   and only through the host Lemonade by name, `http://localhost:13305`
//!   (`HostLemonade`'s loopback-only `http_call`).
//! - The set is the role map's `linux` profile `preload` list
//!   (`images/default/local-models-roles.json`), embedded as data.
//! - Same rules as the Windows twin: loads are sequential, spaced, retried
//!   with backoff, and never evict. A resident model counts toward the
//!   profile's `max_resident`; a pool with no free slot under lemond's
//!   `max_loaded_models` (`/health` `max_models`) is never loaded into, since
//!   lemond would evict its LRU model with a 200. Nothing here unloads or
//!   pulls. A failed load that blanks or shrinks `all_models_loaded` stops the
//!   run and is never retried (fix 29c7e68de).
//! - `TILLANDSIAS_LEMONADE_ROLE_PRELOAD` (host-only) chooses the set
//!   ([`mode_from`]): `1`/`on`/`true` preloads the whole role set; `0`/`off`/
//!   `false`/`no` sends nothing; unset (the default) preloads the profile's
//!   EMBED models only, with [`EMBED_LLAMACPP_ARGS`] (2799-px3k). The forge
//!   no longer loads the embedder itself (FORGE-ROUTER-8: the host owns load
//!   and pull), so without this default Lemonade would auto-load it at
//!   n_ubatch 512 and long chunks would get HTTP 500.
//! - The embed-only run admits each load through the host residency book
//!   (`router_residency`) on the Experts lane, so it never evicts the main
//!   lane ([`preload_embed_via_residency`]).
//!
//! @trace order:2609-kncz, order:2585-lmpl, order:2574-lmrc, order:2799-px3k

use std::time::Duration;

/// The host-only flag, shared with the Windows tray (same meaning: `1`, `on`
/// or `true`; anything else is off).
pub(crate) const FLAG: &str = "TILLANDSIAS_LEMONADE_ROLE_PRELOAD";
/// The role map, embedded as data (order 2574-lmrc).
pub(crate) const ROLE_MAP_JSON: &str =
    include_str!("../../../images/default/local-models-roles.json");

/// Embedding models keep the pinned llama.cpp args (same as the Windows tray).
const EMBED_MODELS: [&str; 3] = [
    "Qwen3-Embedding-0.6B-GGUF",
    "Qwen3-Embedding-4B-GGUF",
    "nomic-embed-text-v1-GGUF",
];
const EMBED_LLAMACPP_ARGS: &str = "--parallel 1 -b 2048 -ub 2048";
const CHAT_ROLES: [&str; 6] = ["ROUTER", "DELEGATE", "FAST", "CODE", "THINK", "VISION"];

/// What the host preloads at tray start (2799-px3k).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PreloadMode {
    /// The whole role set (flag on).
    Full,
    /// The profile's EMBED models only (flag unset: the default).
    EmbedOnly,
    /// Nothing (flag explicitly off).
    Off,
}

/// The flag's mode. Unset or empty is [`PreloadMode::EmbedOnly`]; an
/// explicit `0`/`off`/`false`/`no` is [`PreloadMode::Off`]; any value
/// [`enabled_from`] accepts is [`PreloadMode::Full`]. Anything else keeps
/// the default.
pub(crate) fn mode_from(value: Option<&str>) -> PreloadMode {
    if enabled_from(value) {
        return PreloadMode::Full;
    }
    match value.map(|v| v.trim().to_ascii_lowercase()) {
        Some(v) if matches!(v.as_str(), "0" | "off" | "false" | "no") => PreloadMode::Off,
        _ => PreloadMode::EmbedOnly,
    }
}

pub(crate) fn enabled_from(value: Option<&str>) -> bool {
    value.is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "on" | "true"))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PreloadSet {
    pub models: Vec<String>,
    pub max_resident: usize,
    pub chat: Vec<String>,
    pub chat_ctx_size: u64,
    /// 2875-3w9v: a chat model's own ctx_size from its default (not
    /// `_treatment`) param_set, which overrides `chat_ctx_size` for that model
    /// (linux-cuda: Qwen4-35B-A3B at 131072, Qwen3-4B at 32768). Without it a
    /// reload after an eviction re-sized the 4B to the profile default.
    pub chat_ctx: std::collections::BTreeMap<String, u64>,
    /// 2963-qydd: each model's llama.cpp arguments, from `llamacpp_args`.
    pub llamacpp_args: std::collections::BTreeMap<String, String>,
    /// The profile's pinned models (`pin`, else its EMBED models): loaded
    /// with `"pinned": true` when the host Lemonade supports it and
    /// `max_resident >= 2` (order 2689-b2tf).
    pub pin: Vec<String>,
}

/// A profile's preload list and bounds. A missing bound is an error.
pub(crate) fn preload_set(json: &str, profile: &str) -> Result<PreloadSet, String> {
    let v: serde_json::Value =
        serde_json::from_str(json).map_err(|e| format!("bad role map json: {e}"))?;
    let p = v
        .get("profiles")
        .and_then(|p| p.get(profile))
        .ok_or_else(|| format!("no profile {profile} in the role map"))?;
    let models = p
        .get("preload")
        .and_then(|l| l.as_array())
        .ok_or_else(|| format!("profile {profile} has no preload list"))?
        .iter()
        .filter_map(|m| m.as_str().map(str::to_string))
        .collect();
    let max_resident = p
        .get("max_resident")
        .and_then(|n| n.as_u64())
        .ok_or_else(|| format!("profile {profile} has no max_resident"))?;
    let chat_ctx_size = p
        .get("chat_ctx_size")
        .and_then(|n| n.as_u64())
        .filter(|n| *n > 0)
        .ok_or_else(|| format!("profile {profile} has no chat_ctx_size"))?;
    let mut chat: Vec<String> = Vec::new();
    if let Some(roles) = p.get("roles") {
        for role in CHAT_ROLES {
            for id in roles
                .get(role)
                .and_then(|l| l.as_array())
                .into_iter()
                .flatten()
                .filter_map(|m| m.as_str())
            {
                if !chat.iter().any(|c| c == id) {
                    chat.push(id.to_string());
                }
            }
        }
    }
    let pin = warmth_policy(json, profile)?.pin;
    let chat_ctx = model_ctx_sizes(p, &chat);
    Ok(PreloadSet {
        models,
        max_resident: usize::try_from(max_resident).map_err(|e| e.to_string())?,
        chat,
        chat_ctx_size,
        chat_ctx,
        llamacpp_args: tillandsias_lemonade_relay::chat::profile_llamacpp_args(p),
        pin,
    })
}

/// 2875-3w9v: each chat model's ctx_size from its default param_set (an entry
/// without `"_treatment": true`). A model with none, or a non-positive one,
/// is absent and loads at the profile's `chat_ctx_size`.
fn model_ctx_sizes(
    p: &serde_json::Value,
    chat: &[String],
) -> std::collections::BTreeMap<String, u64> {
    let mut out = std::collections::BTreeMap::new();
    for f in p
        .get("param_sets")
        .and_then(|s| s.as_object())
        .into_iter()
        .flat_map(|s| s.values())
    {
        if f.get("_treatment").and_then(|t| t.as_bool()) == Some(true) {
            continue;
        }
        let (Some(m), Some(ctx)) = (
            f.get("model").and_then(|m| m.as_str()),
            f.get("ctx_size")
                .and_then(|c| c.as_u64())
                .filter(|c| *c > 0),
        ) else {
            continue;
        };
        if chat.iter().any(|c| c == m) {
            out.insert(m.to_string(), ctx);
        }
    }
    out
}

impl PreloadSet {
    /// The ctx_size a chat model is loaded with: its own, else the profile's.
    pub(crate) fn ctx_for(&self, id: &str) -> u64 {
        self.chat_ctx.get(id).copied().unwrap_or(self.chat_ctx_size)
    }
}

/// The design's defaults for a profile with no `pin`/`evict_order`
/// (context-metered-local-experts-router, row A3): the profile's EMBED
/// models are pinned, and this order.
pub(crate) const DEFAULT_EVICT_ORDER: [&str; 6] =
    ["MUSIC", "IMAGE", "TTS", "VISION", "CODE", "ROUTER"];

/// Warmth's per-profile policy (order 2689-b2tf), read from the same profile
/// as [`PreloadSet`]: `pin`, `evict_order`, and every role's model ids.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct WarmthPolicy {
    pub pin: Vec<String>,
    pub evict_order: Vec<String>,
    /// (role, model id) for every role entry of the profile.
    pub roles: Vec<(String, String)>,
    /// Which fields fell back to the design's defaults (logged by warmth).
    pub defaulted: Vec<&'static str>,
    /// The profile's declared `param_sets` (id -> fields), verbatim; warmth
    /// re-derives each id before using one (2737-a5zp).
    pub param_sets: serde_json::Map<String, serde_json::Value>,
}

impl WarmthPolicy {
    /// Every model id the profile names in any role, or pins.
    pub(crate) fn role_set(&self) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for id in self.roles.iter().map(|(_, m)| m).chain(self.pin.iter()) {
            if !out.contains(id) {
                out.push(id.clone());
            }
        }
        out
    }
}

pub(crate) fn warmth_policy(json: &str, profile: &str) -> Result<WarmthPolicy, String> {
    let v: serde_json::Value =
        serde_json::from_str(json).map_err(|e| format!("bad role map json: {e}"))?;
    let p = v
        .get("profiles")
        .and_then(|p| p.get(profile))
        .ok_or_else(|| format!("no profile {profile} in the role map"))?;
    let strs = |l: &serde_json::Value| -> Vec<String> {
        l.as_array()
            .into_iter()
            .flatten()
            .filter_map(|m| m.as_str().map(str::to_string))
            .collect()
    };
    let mut roles = Vec::new();
    if let Some(r) = p.get("roles").and_then(|r| r.as_object()) {
        for (role, ids) in r {
            for id in strs(ids) {
                roles.push((role.clone(), id));
            }
        }
    }
    let mut defaulted = Vec::new();
    let pin = match p.get("pin") {
        Some(l) => strs(l),
        None => {
            defaulted.push("pin");
            roles
                .iter()
                .filter(|(r, _)| r == "EMBED")
                .map(|(_, m)| m.clone())
                .collect()
        }
    };
    let evict_order = match p.get("evict_order") {
        Some(l) => strs(l),
        None => {
            defaulted.push("evict_order");
            DEFAULT_EVICT_ORDER.iter().map(|s| s.to_string()).collect()
        }
    };
    Ok(WarmthPolicy {
        pin,
        evict_order,
        roles,
        defaulted,
        param_sets: p
            .get("param_sets")
            .and_then(|s| s.as_object())
            .cloned()
            .unwrap_or_default(),
    })
}

/// The admin calls the preload makes. The real one is [`HostAdmin`]; tests
/// use a fake.
pub(crate) trait PreloadAdmin {
    fn models_raw(&self) -> Result<String, String>;
    fn health_raw(&self) -> Result<String, String>;
    fn load(&self, body: &str) -> Result<(), String>;
    /// `POST /api/v1/unload`. Only warmth (2689-b2tf) unloads; the preload
    /// never calls it. A fake that does not override it refuses.
    fn unload(&self, _body: &str) -> Result<(), String> {
        Err("unload not supported by this admin".into())
    }
    /// Pin or unpin a LOADED model: re-POST `/load` with only `pinned`
    /// (upstream: a loaded model keeps its options; `pinned` alone flips it).
    fn set_pinned(&self, model: &str, pinned: bool) -> Result<(), String> {
        self.load(&serde_json::json!({ "model_name": model, "pinned": pinned }).to_string())
    }
    fn loaded_models(&self) -> Result<Vec<String>, String> {
        parse_loaded_models(&self.health_raw()?)
    }
}

fn json(body: &str, what: &str) -> Result<serde_json::Value, String> {
    serde_json::from_str(body).map_err(|e| format!("bad {what} json: {e}"))
}

pub(crate) fn parse_loaded_models(body: &str) -> Result<Vec<String>, String> {
    let v = json(body, "/health")?;
    Ok(v.get("all_models_loaded")
        .and_then(|d| d.as_array())
        .ok_or("no all_models_loaded array in /health")?
        .iter()
        .filter_map(|m| m.get("model_name")?.as_str().map(str::to_string))
        .collect())
}

/// (id, pool) for every listed model.
pub(crate) type Pools = Vec<(String, String)>;

/// (downloaded ids, the pool of every listed model).
pub(crate) fn parse_models(body: &str) -> Result<(Vec<String>, Pools), String> {
    let v = json(body, "/models")?;
    let data = v
        .get("data")
        .and_then(|d| d.as_array())
        .ok_or("no data array in /models")?;
    let downloaded = data
        .iter()
        .filter(|m| m.get("downloaded").and_then(|d| d.as_bool()) == Some(true))
        .filter_map(|m| m.get("id")?.as_str().map(str::to_string))
        .collect();
    let pools = data
        .iter()
        .filter_map(|m| {
            let id = m.get("id")?.as_str()?.to_string();
            let pool = match m.get("type").and_then(|t| t.as_str()) {
                Some(t) => t.to_string(),
                None => {
                    let labels: Vec<&str> = m
                        .get("labels")
                        .and_then(|l| l.as_array())
                        .map(|l| l.iter().filter_map(|x| x.as_str()).collect())
                        .unwrap_or_default();
                    pool_of(&labels).to_string()
                }
            };
            Some((id, pool))
        })
        .collect();
    Ok((downloaded, pools))
}

fn pool_of(labels: &[&str]) -> &'static str {
    for l in labels {
        match *l {
            "embeddings" | "embedding" => return "embedding",
            "reranking" => return "reranking",
            "image" => return "image",
            "classification" => return "classification",
            "tts" => return "tts",
            "transcription" => return "transcription",
            _ => {}
        }
    }
    "llm"
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PoolLimit {
    Unlimited,
    Max(usize),
}

/// How many models `pool` holds now and lemond's limit for it. A negative
/// `max_models` is unlimited; an absent key is `Max(0)`: never loaded into.
fn pool_usage(
    body: &str,
    pool: &str,
    pools: &[(String, String)],
) -> Result<(usize, PoolLimit), String> {
    let v = json(body, "/health")?;
    let used = v
        .get("all_models_loaded")
        .and_then(|d| d.as_array())
        .ok_or("no all_models_loaded array in /health")?
        .iter()
        .filter(|m| {
            let p = m
                .get("type")
                .and_then(|t| t.as_str())
                .map(str::to_string)
                .or_else(|| {
                    let name = m.get("model_name")?.as_str()?;
                    Some(
                        pools
                            .iter()
                            .find(|(id, _)| id == name)
                            .map_or_else(|| "llm".to_string(), |(_, p)| p.clone()),
                    )
                });
            p.as_deref() == Some(pool)
        })
        .count();
    let limit = match v
        .get("max_models")
        .and_then(|m| m.get(pool))
        .and_then(|n| n.as_i64())
    {
        Some(n) if n < 0 => PoolLimit::Unlimited,
        Some(n) => PoolLimit::Max(usize::try_from(n).unwrap_or(0)),
        None => PoolLimit::Max(0),
    };
    Ok((used, limit))
}

/// The `/load` body, with `"pinned"` when `pinned` is `Some`. Never carries
/// `save_options`: pins are runtime state warmth owns, never saved options.
pub(crate) fn load_body_with(id: &str, set: &PreloadSet, pinned: Option<bool>) -> String {
    let mut v = if EMBED_MODELS.contains(&id) {
        serde_json::json!({
            "model_name": id,
            "ctx_size": tillandsias_lemonade_relay::embed::EMBED_CTX_SIZE,
            "llamacpp_args": EMBED_LLAMACPP_ARGS,
        })
    } else if set.chat.iter().any(|c| c == id) {
        let mut v = serde_json::json!({ "model_name": id, "ctx_size": set.ctx_for(id) });
        if let Some(args) = set.llamacpp_args.get(id) {
            v["llamacpp_args"] = args.as_str().into();
        }
        v
    } else {
        serde_json::json!({ "model_name": id })
    };
    if let Some(p) = pinned {
        v["pinned"] = serde_json::Value::Bool(p);
    }
    v.to_string()
}

/// The first Lemonade release whose `/load` takes `pinned` and whose eviction
/// engine (downsize after 60 s idle, evict after 300 s) skips pinned models:
/// both are in upstream v2026.48.3 (docs/api/lemonade.md `pinned`,
/// src/cpp/server/eviction_engine.cpp `if (server->is_pinned()) continue;`).
pub(crate) const PIN_MIN_VERSION: (u32, u32, u32) = (2026, 48, 3);

/// Whether a `/health` `version` takes the `pinned` load field. An unknown or
/// unparsable version is not trusted with it.
pub(crate) fn supports_pin(version: Option<&str>) -> bool {
    let Some(v) = version else { return false };
    let mut it = v
        .trim()
        .trim_start_matches('v')
        .split('.')
        .map(|n| n.parse::<u32>());
    match (it.next(), it.next(), it.next()) {
        (Some(Ok(a)), Some(Ok(b)), Some(Ok(c))) => (a, b, c) >= PIN_MIN_VERSION,
        _ => false,
    }
}

/// `version` from a `/health` body.
pub(crate) fn health_version(body: &str) -> Option<String> {
    serde_json::from_str::<serde_json::Value>(body)
        .ok()?
        .get("version")?
        .as_str()
        .map(str::to_string)
}

#[derive(Debug, Clone)]
pub(crate) struct Backoff {
    pub gap: Duration,
    pub retry_delays: Vec<Duration>,
}

impl Default for Backoff {
    fn default() -> Self {
        Self {
            gap: Duration::from_secs(5),
            retry_delays: vec![Duration::from_secs(15), Duration::from_secs(60)],
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RolePreload {
    /// Flag off: nothing was sent.
    Disabled,
    /// Host mode off: nothing was sent (the enclave lane is not preloaded here).
    NotHostMode(String),
    Done {
        loaded: Vec<String>,
        missing: Vec<String>,
        already: Vec<String>,
        capped: Vec<String>,
    },
    Unavailable(String),
    LoadFailed {
        model: String,
        error: String,
    },
    PoolFull {
        model: String,
        pool: String,
        resident: usize,
        max: usize,
    },
    Evicted {
        by: String,
        lost: Vec<String>,
    },
}

/// Load `set` in order, one at a time. Never pulls, never unloads.
pub(crate) fn preload_roles(
    admin: &dyn PreloadAdmin,
    set: &PreloadSet,
    backoff: &Backoff,
    sleep: &dyn Fn(Duration),
) -> RolePreload {
    let (downloaded, pools) = match admin.models_raw().and_then(|b| parse_models(&b)) {
        Ok(l) => l,
        Err(e) => return RolePreload::Unavailable(e),
    };
    let mut resident = match admin.loaded_models() {
        Ok(r) => r,
        Err(e) => return RolePreload::Unavailable(e),
    };
    // 2689-b2tf: pin the profile's pinned roles on load, when lemond can.
    let pin_ok = set.max_resident >= 2
        && supports_pin(
            admin
                .health_raw()
                .ok()
                .and_then(|h| health_version(&h))
                .as_deref(),
        );
    let (mut loaded, mut missing, mut already, mut capped) =
        (Vec::new(), Vec::new(), Vec::new(), Vec::new());
    for id in &set.models {
        if resident.contains(id) {
            already.push(id.clone());
            continue;
        }
        if !downloaded.contains(id) {
            missing.push(id.clone());
            continue;
        }
        if resident.len() >= set.max_resident {
            capped.push(id.clone());
            continue;
        }
        if !loaded.is_empty() {
            sleep(backoff.gap);
        }
        let pool = pools
            .iter()
            .find(|(m, _)| m == id)
            .map_or("llm", |(_, p)| p.as_str());
        match admin
            .health_raw()
            .and_then(|b| pool_usage(&b, pool, &pools))
        {
            Ok((_, PoolLimit::Unlimited)) => {}
            Ok((used, PoolLimit::Max(max))) if used < max => {}
            Ok((used, PoolLimit::Max(max))) => {
                tracing::warn!(model = %id, %pool, resident = used, max,
                    "lemonade role preload: pool full; load not sent (it would evict); run stopped");
                return RolePreload::PoolFull {
                    model: id.clone(),
                    pool: pool.to_string(),
                    resident: used,
                    max,
                };
            }
            Err(e) => return RolePreload::Unavailable(e),
        }
        let mut tries = backoff.retry_delays.iter();
        loop {
            let pinned = (pin_ok && set.pin.contains(id)).then_some(true);
            match admin.load(&load_body_with(id, set, pinned)) {
                Ok(()) => break,
                Err(e) => {
                    // A blank or shrunken resident list after a failed load is
                    // never read as free slots: stop, never retry (29c7e68de).
                    let intact = match admin.loaded_models() {
                        Ok(now) => resident.iter().all(|m| now.contains(m)),
                        Err(_) => false,
                    };
                    match tries.next() {
                        Some(d) if intact => sleep(*d),
                        _ => {
                            tracing::warn!(model = %id, error = %e, intact,
                                "lemonade role preload: load failed; run stopped");
                            return RolePreload::LoadFailed {
                                model: id.clone(),
                                error: e,
                            };
                        }
                    }
                }
            }
        }
        let now = match admin.loaded_models() {
            Ok(r) => r,
            Err(e) => return RolePreload::Unavailable(e),
        };
        let lost: Vec<String> = resident
            .iter()
            .filter(|m| !now.contains(m))
            .cloned()
            .collect();
        if !lost.is_empty() {
            return RolePreload::Evicted {
                by: id.clone(),
                lost,
            };
        }
        resident = now;
        loaded.push(id.clone());
    }
    RolePreload::Done {
        loaded,
        missing,
        already,
        capped,
    }
}

/// The host lemond by name, loopback-only (`lemonade_host::http_call`).
pub(crate) struct HostAdmin {
    host: String,
    port: u16,
    /// Who the spans of its loads and unloads name (3080-fcmw).
    who: &'static str,
}

impl HostAdmin {
    pub(crate) fn host_default() -> Self {
        Self {
            host: crate::lemonade_host::PROBE_HOST.to_string(),
            port: crate::lemonade_host::PROBE_PORT,
            who: "preload",
        }
    }
    /// An admin for a lemond at `host:port` (tests).
    #[cfg(test)]
    pub(crate) fn at(host: &str, port: u16) -> Self {
        Self {
            host: host.to_string(),
            port,
            who: "preload",
        }
    }
    /// The same admin, its spans naming `who` (3080-fcmw).
    pub(crate) fn with_who(mut self, who: &'static str) -> Self {
        self.who = who;
        self
    }
    fn get(&self, path: &str) -> Result<String, String> {
        match crate::lemonade_host::http_call(
            &self.host,
            self.port,
            "GET",
            path,
            None,
            Duration::from_secs(10),
        )? {
            (200, b) => Ok(b),
            (c, _) => Err(format!("host Lemonade answered HTTP {c} on {path}")),
        }
    }
}

impl PreloadAdmin for HostAdmin {
    fn models_raw(&self) -> Result<String, String> {
        self.get("/api/v1/models")
    }
    fn health_raw(&self) -> Result<String, String> {
        self.get("/api/v1/health")
    }
    fn load(&self, body: &str) -> Result<(), String> {
        let call = || {
            match crate::lemonade_host::http_call(
                &self.host,
                self.port,
                "POST",
                "/api/v1/load",
                Some(body),
                Duration::from_secs(180),
            )? {
                (200, _) => Ok(()),
                // The body names the error type (409 slots_pinned_error).
                (c, b) => Err(format!(
                    "host Lemonade answered HTTP {c} on /api/v1/load: {b}"
                )),
            }
        };
        match crate::model_load_spans::load_target(body) {
            Some((m, ctx)) => crate::model_load_spans::timed(
                crate::model_load_spans::Op::Load,
                self.who,
                &m,
                ctx,
                call,
            ),
            None => call(),
        }
    }
    fn unload(&self, body: &str) -> Result<(), String> {
        let call = || match crate::lemonade_host::http_call(
            &self.host,
            self.port,
            "POST",
            "/api/v1/unload",
            Some(body),
            Duration::from_secs(60),
        )? {
            (200, _) => Ok(()),
            (c, _) => Err(format!("host Lemonade answered HTTP {c} on /api/v1/unload")),
        };
        match crate::model_load_spans::unload_target(body) {
            Some(m) => crate::model_load_spans::timed(
                crate::model_load_spans::Op::Unload,
                self.who,
                &m,
                None,
                call,
            ),
            None => call(),
        }
    }
}

/// The gates before any call: the flag, then host mode. Pure, for tests.
pub(crate) fn gate(
    flag: Option<&str>,
    host_mode: impl FnOnce() -> crate::lemonade_host::HostMode,
) -> Result<(), RolePreload> {
    if !enabled_from(flag) {
        return Err(RolePreload::Disabled);
    }
    match host_mode() {
        crate::lemonade_host::HostMode::On(_) => Ok(()),
        crate::lemonade_host::HostMode::Off(why) => Err(RolePreload::NotHostMode(why)),
    }
}

/// The embed-only gate (2799-px3k): the mode, then host mode. Pure.
pub(crate) fn embed_gate(
    flag: Option<&str>,
    host_mode: impl FnOnce() -> crate::lemonade_host::HostMode,
) -> Result<PreloadMode, RolePreload> {
    let mode = mode_from(flag);
    if mode == PreloadMode::Off {
        return Err(RolePreload::Disabled);
    }
    match host_mode() {
        crate::lemonade_host::HostMode::On(_) => Ok(mode),
        crate::lemonade_host::HostMode::Off(why) => Err(RolePreload::NotHostMode(why)),
    }
}

/// The profile's set cut to its EMBED models (in role order, deduplicated).
pub(crate) fn embed_only_set(json: &str, profile: &str) -> Result<PreloadSet, String> {
    let mut set = preload_set(json, profile)?;
    let mut models: Vec<String> = Vec::new();
    for (_, id) in warmth_policy(json, profile)?
        .roles
        .iter()
        .filter(|(r, _)| r == "EMBED")
    {
        if !models.contains(id) {
            models.push(id.clone());
        }
    }
    if models.is_empty() {
        return Err(format!("profile {profile} names no EMBED model"));
    }
    set.models = models;
    Ok(set)
}

/// What an embedder holds resident, in MiB, for the residency book. Measured
/// where noted; the 4B figure is the macuahuitl nvidia-smi delta in the role
/// map. An unknown model counts as the largest.
pub(crate) fn embed_resident_mib(model: &str) -> u64 {
    match model {
        "Qwen3-Embedding-0.6B-GGUF" => 1_024,
        "nomic-embed-text-v1-GGUF" => 512,
        _ => 5_800,
    }
}

/// Routes each preload `/load` through the residency book on the Experts
/// lane. A book with no room figure (no plan applied yet) cannot size the
/// load, so the lemond pool guard in [`preload_roles`] stays the only check
/// and the loaded model is recorded on the Experts lane; once a plan set the
/// room, an embed load the main lane would have to make room for is refused
/// `would-evict-main` and never sent.
struct ResidencyAdmin<'a> {
    inner: &'a dyn PreloadAdmin,
    book: &'a std::sync::Mutex<crate::router_residency::Residency>,
}

/// The book's admission backend: it admits, the real load follows outside
/// the book (a [`PreloadAdmin`] need not be `Sync`). A failed real load is
/// rolled back out of the book.
struct AdmitOnly;

impl crate::router_residency::ModelBackend for AdmitOnly {
    fn load(&self, _m: &str, _d: &str, _c: u64, _p: u64) -> Result<(), String> {
        Ok(())
    }
    fn unload(&self, model: &str) -> Result<(), String> {
        Err(format!("the embed preload never unloads ({model})"))
    }
}

impl PreloadAdmin for ResidencyAdmin<'_> {
    fn models_raw(&self) -> Result<String, String> {
        self.inner.models_raw()
    }
    fn health_raw(&self) -> Result<String, String> {
        self.inner.health_raw()
    }
    fn load(&self, body: &str) -> Result<(), String> {
        use crate::router_residency::{LoadRequest, ResidentModel};
        use tillandsias_core::experts_rungs::Lane;
        let model = serde_json::from_str::<serde_json::Value>(body)
            .ok()
            .and_then(|v| v.get("model_name")?.as_str().map(str::to_string))
            .ok_or("preload body has no model_name")?;
        let mut book = self.book.lock().unwrap_or_else(|e| e.into_inner());
        let live: Vec<(String, u64)> = self
            .inner
            .loaded_models()?
            .into_iter()
            .map(|m| (m, 0))
            .collect();
        book.reconcile_live(Some(&live));
        if book.room_mib == 0 {
            // No plan sized the room: record it on the Experts lane after
            // the lemond-level load (pool guard already passed).
            self.inner.load(body)?;
            if !book.residents.iter().any(|r| r.model == model) {
                book.residents.push(ResidentModel {
                    model,
                    lane: Lane::Experts,
                    resident_mib: 0,
                });
            }
            return Ok(());
        }
        let req = LoadRequest {
            resident_mib: embed_resident_mib(&model),
            model,
            lane: Lane::Experts,
            device: "lemonade".into(),
            ctx: 0,
            parallel: 1,
        };
        let model = req.model.clone();
        match book.admit(&req, &AdmitOnly) {
            Ok(crate::router_residency::Admitted::AlreadyResident) => Ok(()),
            Ok(_) => self.inner.load(body).inspect_err(|_| {
                if let Some(i) = book.residents.iter().position(|r| r.model == model) {
                    let r = book.residents.remove(i);
                    book.room_mib += r.resident_mib;
                }
            }),
            Err(r) => Err(format!(
                "residency refused: {}: {}",
                r.reason.token(),
                r.detail
            )),
        }
    }
}

/// The embed-only preload through the residency book (2799-px3k). Never
/// pulls, never unloads, never evicts the main lane.
pub(crate) fn preload_embed_via_residency(
    admin: &dyn PreloadAdmin,
    set: &PreloadSet,
    book: &std::sync::Mutex<crate::router_residency::Residency>,
    backoff: &Backoff,
    sleep: &dyn Fn(Duration),
) -> RolePreload {
    let through = ResidencyAdmin { inner: admin, book };
    preload_roles(&through, set, backoff, sleep)
}

/// The tray's run at startup (blocking; call from `spawn_blocking`).
#[cfg_attr(test, allow(dead_code))]
pub(crate) fn tray_preload_roles() -> RolePreload {
    let flag = std::env::var(FLAG).ok();
    let mode = match embed_gate(flag.as_deref(), crate::lemonade_host::current_host_mode) {
        Ok(m) => m,
        Err(r) => {
            tracing::debug!(result = ?r, "lemonade role preload: skipped");
            return r;
        }
    };
    let profile = crate::host_profile::host_side_profile();
    let set = match mode {
        PreloadMode::EmbedOnly => embed_only_set(ROLE_MAP_JSON, &profile),
        _ => preload_set(ROLE_MAP_JSON, &profile),
    };
    let set = match set {
        // 2825-pfzq: a model the download could not verify is never loaded.
        Ok(mut s) => {
            crate::experts_download::drop_unverified(
                [&mut s.models, &mut s.chat, &mut s.pin],
                &crate::experts_download::unverified_dir(),
            );
            s
        }
        Err(e) => {
            tracing::warn!(%e, "lemonade role preload: role map unreadable; nothing loaded");
            return RolePreload::Unavailable(e);
        }
    };
    let admin = HostAdmin::host_default();
    let got = if mode == PreloadMode::EmbedOnly {
        let book = crate::router_residency::residency();
        preload_embed_via_residency(
            &admin,
            &set,
            &book,
            &Backoff::default(),
            &std::thread::sleep,
        )
    } else {
        preload_roles(&admin, &set, &Backoff::default(), &std::thread::sleep)
    };
    tracing::info!(result = ?got, ?mode, "lemonade role preload (linux host)");
    got
}

#[cfg(test)]
#[path = "lemonade_role_preload_tests.rs"]
mod tests;
