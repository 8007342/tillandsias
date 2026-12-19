//! Order 2585-lmpl: the tray preloads the Local Models role set host-side.
//!
//! - The set is the role map's `preload` list for this host's profile
//!   (`images/default/local-models-roles.json`, order 2574-lmrc), embedded at
//!   build time as data.
//! - Ruling (b): the tray loads on host loopback; the forge relay keeps
//!   denying `/load` and `/unload`.
//! - Operator ruling: loads are sequential, spaced, retried with backoff, and
//!   never evict. A model already resident counts toward `max_resident`
//!   (including models the user loaded); the run stops at the cap. Nothing
//!   here unloads. If a load makes Lemonade drop a resident model, the run
//!   stops. Models Lemonade does not list as downloaded are skipped, never
//!   pulled.
//! - DARK: host-only `TILLANDSIAS_LEMONADE_ROLE_PRELOAD`, off by default. Off,
//!   no call reaches Lemonade. Only the operator sets it (flag row 2586-rhev).
//!
//! @trace order:2585-lmpl, order:2574-lmrc, order:2557-qemb

use std::time::Duration;

use crate::lemonade_models::{
    BoxFuture, EMBED_DEFAULT_MODEL, EMBED_FALLBACK_ORDER, EmbedAdmin, embed_load_body,
};

/// The host-only flag. Unset, empty or anything but an explicit yes is OFF.
pub const FLAG: &str = "TILLANDSIAS_LEMONADE_ROLE_PRELOAD";

/// The role map, embedded as data (order 2574-lmrc).
pub const ROLE_MAP_JSON: &str = include_str!("../../../images/default/local-models-roles.json");

/// The flag's meaning, without the env read.
pub fn enabled_from(value: Option<&str>) -> bool {
    crate::lemonade_relay::opted_in_from(value)
}

/// Read the flag on the host.
pub fn role_preload_enabled() -> bool {
    enabled_from(std::env::var(FLAG).ok().as_deref())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PreloadSet {
    pub models: Vec<String>,
    pub max_resident: usize,
    /// Ids in a chat role (ROUTER, DELEGATE, FAST, CODE, THINK, VISION).
    pub chat: Vec<String>,
    /// `ctx_size` sent with every chat-model load (order 2611-m2w7).
    pub chat_ctx_size: u64,
    /// 2918-evwy: a chat model's own ctx_size from its default (not
    /// `_treatment`) param_set; a model without one loads at `chat_ctx_size`.
    pub model_ctx: std::collections::BTreeMap<String, u64>,
    /// Per-model llama.cpp args from the profile (order 2708-mmnv).
    pub llamacpp_args: std::collections::BTreeMap<String, String>,
}

/// Roles whose models answer chat turns, so load with the context bound.
const CHAT_ROLES: [&str; 6] = ["ROUTER", "DELEGATE", "FAST", "CODE", "THINK", "VISION"];

/// A profile's preload list, residency bound and chat context bound. A
/// missing bound is an error, never read as unbounded.
/// Physical memory (GiB) from which a Windows host takes the `windows` profile
/// (the doris class: 64 GB, a 35B coder resident). Below it, `windows-small`:
/// a low-power host (yolanda: 15 GB, Ryzen AI 7 350) that prefers NPU and
/// small models. The same 48 GB line as macOS (host_profile.rs, 2709-rphq).
pub const WINDOWS_LARGE_MIN_GB: f64 = 48.0;

/// Pure selector: an explicit `OPENCODE_ROUTER_HOST_PROFILE` wins; otherwise
/// RAM decides. An unreadable RAM takes `windows-small`, the profile that
/// cannot over-commit memory.
pub fn windows_profile_for(explicit: Option<&str>, ram_gb: Option<f64>) -> String {
    if let Some(p) = explicit.map(str::trim).filter(|p| !p.is_empty()) {
        return p.to_string();
    }
    if ram_gb.is_some_and(|g| g >= WINDOWS_LARGE_MIN_GB) {
        "windows".into()
    } else {
        "windows-small".into()
    }
}

/// This host's physical memory in GiB.
#[cfg(target_os = "windows")]
pub fn host_ram_gb() -> Option<f64> {
    use windows::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    let mut m = MEMORYSTATUSEX {
        dwLength: std::mem::size_of::<MEMORYSTATUSEX>() as u32,
        ..Default::default()
    };
    // SAFETY: m is a properly sized, initialised MEMORYSTATUSEX.
    unsafe { GlobalMemoryStatusEx(&mut m) }.ok()?;
    Some(m.ullTotalPhys as f64 / (1u64 << 30) as f64)
}
#[cfg(not(target_os = "windows"))]
pub fn host_ram_gb() -> Option<f64> {
    None
}

/// The profile this tray runs: relay guard, role preload and (via /health)
/// the forge's router all read this one name.
pub fn tray_profile() -> String {
    windows_profile_for(
        std::env::var("OPENCODE_ROUTER_HOST_PROFILE")
            .ok()
            .as_deref(),
        host_ram_gb(),
    )
}

pub fn preload_set(json: &str, profile: &str) -> Result<PreloadSet, String> {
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
    let model_ctx = model_ctx_sizes(p, &chat);
    Ok(PreloadSet {
        models,
        max_resident: usize::try_from(max_resident).map_err(|e| e.to_string())?,
        chat,
        chat_ctx_size,
        model_ctx,
        llamacpp_args: p
            .get("llamacpp_args")
            .and_then(|m| m.as_object())
            .into_iter()
            .flatten()
            .filter_map(|(k, v)| v.as_str().map(|a| (k.clone(), a.to_string())))
            .collect(),
    })
}

/// 2918-evwy: each chat model's ctx_size from its default param_set (an entry
/// without `"_treatment": true`), the rule the Linux tray uses (2875-3w9v). A
/// model with none, or a non-positive one, is absent.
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

/// ORDER 2683-g4e6: the relay's chat-guard policy from the same profile. The
/// guard may load only the profile's chat-role models, with the profile's
/// ctx; `fat` (optional, default none) takes one request in flight.
pub fn chat_policy(
    json: &str,
    profile: &str,
) -> Result<tillandsias_lemonade_relay::ChatPolicy, String> {
    let set = preload_set(json, profile)?;
    let v: serde_json::Value =
        serde_json::from_str(json).map_err(|e| format!("bad role map json: {e}"))?;
    let fat = v["profiles"][profile]["fat"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|m| m.as_str().map(str::to_string))
        .collect();
    let ctx = u32::try_from(set.chat_ctx_size).map_err(|e| e.to_string())?;
    let mut policy = tillandsias_lemonade_relay::ChatPolicy::from_profile(
        set.chat.into_iter().collect(),
        Some(ctx),
        fat,
    );
    for (m, c) in &set.model_ctx {
        let c = u32::try_from(*c).map_err(|e| e.to_string())?;
        policy.model_ctx.insert(m.clone(), c);
    }
    policy.llamacpp_args = set.llamacpp_args;
    policy.profile = Some(profile.to_string());
    Ok(policy)
}

/// 2918-ciqi: the small chat models that may stand in for the big one during a
/// GPU job, from the profile's `gpu_job_chat`. Empty (jobs run as before)
/// unless `flag`, the host's TILLANDSIAS_GPU_JOB_CHAT, is exactly `1`.
pub fn gpu_job_stand_ins(json: &str, profile: &str, flag: Option<&str>) -> Vec<String> {
    if flag != Some("1") {
        return Vec::new();
    }
    let v: serde_json::Value = serde_json::from_str(json).unwrap_or_default();
    v["profiles"][profile]["gpu_job_chat"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|m| m.as_str().map(str::to_string))
        .collect()
}

/// Every id Lemonade reports `downloaded: true`.
pub fn parse_downloaded_models(body: &[u8]) -> Result<Vec<String>, String> {
    let v: serde_json::Value =
        serde_json::from_slice(body).map_err(|e| format!("bad /models json: {e}"))?;
    let data = v
        .get("data")
        .and_then(|d| d.as_array())
        .ok_or("no data array in /models")?;
    Ok(data
        .iter()
        .filter(|m| m.get("downloaded").and_then(|d| d.as_bool()) == Some(true))
        .filter_map(|m| m.get("id").and_then(|i| i.as_str()).map(str::to_string))
        .collect())
}

/// lemond's pool for a model, from its `/models` labels, spelled as the
/// `max_models` keys (Lemonade 2026.48.3: classification, embedding, image,
/// llm, reranking, transcription, tts; no audio pool). A label this does not
/// know falls to `llm`; a pool `max_models` does not name is never loaded into.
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

/// The pool of every downloaded model in a `/models` body.
fn parse_pools(body: &[u8]) -> Result<Vec<(String, String)>, String> {
    let v: serde_json::Value =
        serde_json::from_slice(body).map_err(|e| format!("bad /models json: {e}"))?;
    let data = v
        .get("data")
        .and_then(|d| d.as_array())
        .ok_or("no data array in /models")?;
    Ok(data
        .iter()
        .filter_map(|m| {
            let id = m.get("id")?.as_str()?.to_string();
            let labels: Vec<&str> = m
                .get("labels")
                .and_then(|l| l.as_array())
                .map(|l| l.iter().filter_map(|x| x.as_str()).collect())
                .unwrap_or_default();
            // The entry's own type wins when lemond gives one.
            let pool = m
                .get("type")
                .and_then(|t| t.as_str())
                .map_or_else(|| pool_of(&labels).to_string(), str::to_string);
            Some((id, pool))
        })
        .collect())
}

/// A pool's slots per `/health`: lemond's limit, or unlimited (`-1`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PoolLimit {
    Unlimited,
    Max(usize),
}

/// From a `/health` body: how many models `pool` holds now, and its limit.
/// A loaded entry's `type` names its pool; without one, its pool comes from
/// `pools` (the `/models` labels). A `max_models` value below zero is
/// lemond's "unlimited" (the role map's max_resident still applies); an
/// absent key is `Max(0)`: never loaded into.
fn pool_usage(
    body: &[u8],
    pool: &str,
    pools: &[(String, String)],
) -> Result<(usize, PoolLimit), String> {
    let v: serde_json::Value =
        serde_json::from_slice(body).map_err(|e| format!("bad /health json: {e}"))?;
    let loaded = v
        .get("all_models_loaded")
        .and_then(|d| d.as_array())
        .ok_or("no all_models_loaded array in /health")?;
    let used = loaded
        .iter()
        .filter(|m| {
            let typed = m.get("type").and_then(|t| t.as_str()).map(str::to_string);
            let p = typed.or_else(|| {
                let name = m.get("model_name").and_then(|n| n.as_str())?;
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

/// The `/api/v1/load` body: an embedding model keeps its pinned args; a chat
/// model carries the profile's `ctx_size`, because lemond's default -1 sizes
/// it to the model's maximum context (order 2611-m2w7).
fn load_body(id: &str, set: &PreloadSet) -> String {
    if id == EMBED_DEFAULT_MODEL || EMBED_FALLBACK_ORDER.contains(&id) {
        embed_load_body(id)
    } else if set.chat.iter().any(|c| c == id) {
        let ctx = set.model_ctx.get(id).copied().unwrap_or(set.chat_ctx_size);
        let mut v = serde_json::json!({ "model_name": id, "ctx_size": ctx });
        if let Some(a) = set.llamacpp_args.get(id) {
            v["llamacpp_args"] = a.as_str().into();
        }
        v.to_string()
    } else {
        serde_json::json!({ "model_name": id }).to_string()
    }
}

/// Sequential-load pacing: `gap` between successful loads, and one sleep per
/// retry after a failed load. Retries exhausted stop the run.
#[derive(Debug, Clone)]
pub struct Backoff {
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

/// An injected sleep, so tests record the pacing instead of waiting.
pub type Sleeper = Box<dyn Fn(Duration) -> BoxFuture<'static, ()> + Send + Sync>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RolePreload {
    /// Flag off: nothing was sent.
    Disabled,
    Done {
        loaded: Vec<String>,
        /// Listed in the preload set but not downloaded: skipped, not pulled.
        missing: Vec<String>,
        /// Already resident: left alone.
        already: Vec<String>,
        /// Not loaded because the residency bound was reached.
        capped: Vec<String>,
    },
    /// The model list or the resident set could not be read: nothing loaded.
    Unavailable(String),
    /// Retries exhausted on `model`; the run stopped.
    LoadFailed { model: String, error: String },
    /// `model`'s pool (`llm`, `embedding`, ...) has no free slot, or no known
    /// limit (`max` 0): lemond would evict its LRU model with a 200, so the
    /// load was not sent and the run stopped.
    PoolFull {
        model: String,
        pool: String,
        resident: usize,
        max: usize,
    },
    /// Loading `by` made Lemonade drop `lost`; the run stopped.
    Evicted { by: String, lost: Vec<String> },
}

/// Load `set` in order, one at a time. With `enabled` false, returns
/// [`RolePreload::Disabled`] before any call. Never pulls, never unloads.
pub async fn preload_roles(
    enabled: bool,
    admin: &dyn EmbedAdmin,
    set: &PreloadSet,
    backoff: &Backoff,
    sleep: &Sleeper,
) -> RolePreload {
    if !enabled {
        return RolePreload::Disabled;
    }
    let listed = match admin.models_raw().await {
        Ok(b) => parse_downloaded_models(&b).and_then(|d| Ok((d, parse_pools(&b)?))),
        Err(e) => Err(e.to_string()),
    };
    let (downloaded, pools) = match listed {
        Ok(l) => l,
        Err(e) => return RolePreload::Unavailable(e),
    };
    let mut resident = match admin.loaded_models().await {
        Ok(r) => r,
        Err(e) => return RolePreload::Unavailable(e.to_string()),
    };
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
            sleep(backoff.gap).await;
        }
        // lemond never refuses a load: a full pool evicts its LRU model
        // with a 200. So check the pool BEFORE sending; the diff below is the
        // backstop.
        let pool = pools
            .iter()
            .find(|(m, _)| m == id)
            .map_or("llm", |(_, p)| p.as_str());
        let usage = match admin.health_raw().await {
            Ok(b) => pool_usage(&b, pool, &pools),
            Err(e) => Err(e.to_string()),
        };
        match usage {
            Ok((_, PoolLimit::Unlimited)) => {}
            Ok((used, PoolLimit::Max(max))) if used < max => {}
            Ok((used, PoolLimit::Max(max))) => {
                tracing::warn!(
                    model = %id, %pool, resident = used, max,
                    "lemonade role preload: pool full; load not sent (it would evict); run stopped"
                );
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
            match admin.load(load_body(id, set)).await {
                Ok(()) => break,
                Err(e) => {
                    // After a failed load lemond can report an EMPTY
                    // all_models_loaded while models stay resident. Retry
                    // only while the resident list is still intact; a
                    // blank or shrunken list is never read as free slots.
                    let intact = match admin.loaded_models().await {
                        Ok(now) => resident.iter().all(|m| now.contains(m)),
                        Err(_) => false,
                    };
                    match tries.next() {
                        Some(d) if intact => sleep(*d).await,
                        _ => {
                            tracing::warn!(
                                model = %id, error = %e, intact,
                                "lemonade role preload: load failed; run stopped"
                            );
                            return RolePreload::LoadFailed {
                                model: id.clone(),
                                error: e.to_string(),
                            };
                        }
                    }
                }
            }
        }
        let now = match admin.loaded_models().await {
            Ok(r) => r,
            Err(e) => return RolePreload::Unavailable(e.to_string()),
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

/// ORDER 2848-iybw: trim `set` to the embedder plus the home rung that fits
/// the RAM available now. Any read that fails leaves `set` as it was.
pub async fn fit_to_measured_ram(admin: &dyn EmbedAdmin, set: PreloadSet) -> PreloadSet {
    use crate::residency;
    let downloaded = match admin
        .models_raw()
        .await
        .map(|b| parse_downloaded_models(&b))
    {
        Ok(Ok(d)) => d,
        _ => return set,
    };
    let resident = admin.loaded_models().await.unwrap_or_default();
    let size = residency::catalog_size_mib;
    // The plan's own residents count as room; never a model it does not own.
    let add_back: u64 = set
        .models
        .iter()
        .filter(|m| resident.contains(m))
        .filter_map(|m| size(m))
        .sum();
    let Some(m) = residency::measure_host(add_back) else {
        return set;
    };
    let embed: u64 = set
        .models
        .iter()
        .filter(|id| !set.chat.contains(id))
        .filter_map(|id| size(id))
        .sum();
    let ladder = residency::ladder_for(&set, &downloaded, size);
    let pick = {
        let mut st = residency::STATE.lock().unwrap_or_else(|p| p.into_inner());
        residency::pick_home(&ladder, embed, &m, &mut st, residency::now_secs())
    };
    *residency::LAST.lock().unwrap_or_else(|p| p.into_inner()) =
        Some((pick.home.clone(), pick.budget_mib));
    tracing::info!(
        available_mib = m.ram_available_mib, total_mib = m.ram_total_mib,
        budget_mib = pick.budget_mib, margin_mib = pick.margin_mib,
        home = ?pick.home, why = pick.why, rejected = ?pick.rejected,
        "lemonade role preload: residency from measured RAM"
    );
    for m in residency::to_unload(&set, &resident, pick.home.as_deref()) {
        match admin.unload(&m).await {
            Ok(()) => {
                tracing::info!(model = %m, why = pick.why, "lemonade role preload: unloaded the previous home model")
            }
            Err(e) => {
                tracing::warn!(model = %m, error = %e, "lemonade role preload: unload failed")
            }
        }
    }
    // Return-home timer: while a better rung was rejected or is dwelling,
    // look again once after the dwell. At the best rung nothing is scheduled.
    if pick.why == "dwell" || !pick.rejected.is_empty() {
        residency::request_reevaluation(std::time::Duration::from_secs(
            tillandsias_core::experts_rungs::UPGRADE_DWELL_SECS,
        ));
    }
    residency::trim_to(&set, pick.home.as_deref())
}

/// The tray's run against host Lemonade: the windows profile, default
/// pacing, a load-sized timeout. Result to tray.log.
pub async fn tray_preload_roles() -> RolePreload {
    let enabled = role_preload_enabled();
    let profile = tray_profile();
    tracing::info!(%profile, "lemonade role preload: profile");
    let set = match preload_set(ROLE_MAP_JSON, &profile) {
        Ok(s) => s,
        Err(e) => {
            tracing::warn!(%e, "lemonade role preload: role map unreadable; nothing loaded");
            return RolePreload::Unavailable(e);
        }
    };
    let mut admin = crate::lemonade_models::HttpAdmin::tray_default();
    admin.timeout = Duration::from_secs(180);
    // ORDER 2848-iybw: on the small profile the home model follows the RAM
    // measured now (margin and dwell from 2845-fkc3), not a constant list.
    let set = if enabled && profile == "windows-small" {
        fit_to_measured_ram(&admin, set).await
    } else {
        set
    };
    let sleep: Sleeper = Box::new(|d| Box::pin(tokio::time::sleep(d)));
    let got = preload_roles(enabled, &admin, &set, &Backoff::default(), &sleep).await;
    tracing::info!(result = ?got, "lemonade role preload");
    got
}

#[cfg(test)]
#[path = "role_preload_tests.rs"]
mod tests;
