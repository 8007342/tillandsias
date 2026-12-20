//! The capability record (CAP), row A1 of the change
//! `context-metered-local-experts-router`, order 2686-wvip.
//!
//! CAP is JSON DATA describing what this host (or forge) can do, so a harness
//! renderer can gate on it. It is never Lua or any evaluated code: every value
//! is a string, number, boolean, list or object of those, and no field carries
//! a script, an expression or a template.
//!
//! Static fields only. Live residency (which model is loaded right now) is NOT
//! here; it is the separate warmth stream (A3).
//!
//! Stale rule: a consumer that reads a CAP whose `observed_at` is older than
//! `max_age_secs` treats the local lanes as retrieve-only (no local chat, no
//! local experts) until a fresh record arrives.
//!
//! `epoch` is a monotonic counter bumped whenever any field other than
//! `epoch` and `observed_at` changes, so a consumer can cache by epoch.
//!
//! The file `$XDG_RUNTIME_DIR/tillandsias/capability.json` (`/run/tillandsias`
//! without XDG_RUNTIME_DIR) is only the tray's cache: written atomically, mode
//! 0444. The interface is the MCP resource `forge-plan://capability` (A2).
//!
//! A VM guest does not know its host OS yet (order 2685-jycj): its record has
//! profile `unknown`, no roles, and every local capability false. It never
//! claims `windows` by guess.
//!
//! Field list and schema: openspec/specs/inference-policy-router/capability-record.schema.json
//!
//! @trace order:2686-wvip, order:2609-kncz, order:2685-jycj

#![cfg_attr(
    not(all(
        target_os = "linux",
        feature = "host-services",
        not(feature = "listen-vsock")
    )),
    allow(dead_code)
)]

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

pub(crate) const SCHEMA_VERSION: u32 = 1;
/// The refusal floor when the role map names none for a model.
pub(crate) const DEFAULT_REFUSAL_FLOOR: f64 = 0.62;
/// How old a record may be before a consumer treats it as retrieve-only.
pub(crate) const DEFAULT_MAX_AGE_SECS: u64 = 600;
pub(crate) const UNKNOWN: &str = "unknown";
pub(crate) const FILE_NAME: &str = "capability.json";

const CHAT_ROLES: [&str; 5] = ["ROUTER", "DELEGATE", "FAST", "CODE", "THINK"];
const EXPERT_ROLES: [&str; 3] = ["DELEGATE", "CODE", "THINK"];

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct Accel {
    /// The probe's `legacy_tier` (cpu, gpu-vulkan, gpu-cuda, ...).
    pub tier: String,
    /// The probe's one-line envelope (`accel_class=... accel_gpu=...`).
    pub envelope: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct ModelCap {
    pub ctx: u64,
    /// The SYNTHESIS refusal floor only: a local synthesis answer scoring
    /// below it is refused. Retrieve returns scores plus `above_floor` and
    /// never applies this floor. Role-map `synth_refusal_floor`, else 0.62.
    pub synth_refusal_floor: f64,
    pub fat: bool,
    /// 2717-c77j: what this model was MEASURED able to do, from the role map's
    /// `small_model_capability`, matched by key or `lemonade_ids`. Absent when
    /// nothing was measured for it, or the measurement is another backend class.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claim: Option<Claim>,
}

/// One measured claim, rendered verbatim to the agents that pick models.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Claim {
    /// The `small_model_capability` entry the claim came from.
    pub measured_as: String,
    /// Router roles the measurement supports (may be empty: hold no role).
    pub roles: Vec<String>,
    /// The one-line `realistic` statement.
    pub realistic: String,
    /// Where the rows are (cheatsheet anchor).
    pub measured: String,
}

/// 2717-c77j: the measured claim for `id`, or None. An entry matches by its
/// key or by any of its `lemonade_ids`. A claim never crosses backend class: an
/// flm (NPU) id gets no claim from a llama.cpp measurement, and a
/// `llamacpp-prism-fork` claim needs `backend` to name the prism fork.
fn claim_for(smc: Option<&serde_json::Value>, id: &str, backend: Option<&str>) -> Option<Claim> {
    let obj = smc?.as_object()?;
    let (key, e) = obj.iter().find(|(k, e)| {
        !k.starts_with('_')
            && (k.as_str() == id || strings(e.get("lemonade_ids")).iter().any(|l| l == id))
    })?;
    let needs = e
        .get("requires_backend")
        .and_then(|b| b.as_str())
        .unwrap_or("");
    let is_flm = id.to_ascii_lowercase().ends_with("-flm");
    if needs.starts_with("llamacpp") && is_flm {
        return None;
    }
    if needs == "llamacpp-prism-fork" && !backend.is_some_and(|b| b.contains("prism")) {
        return None;
    }
    Some(Claim {
        measured_as: key.clone(),
        roles: strings(e.get("roles")),
        realistic: e.get("realistic")?.as_str()?.to_string(),
        measured: e
            .get("measured")
            .and_then(|m| m.as_str())
            .unwrap_or("")
            .to_string(),
    })
}

/// 2717-c77j: the lines an agent reads about this host's local models: one
/// per model with a measured claim, naming its context bound, so a small model
/// is told what it can and cannot be handed. Empty when nothing was measured.
/// Only tests call it until a reader wires it in (2958-m2ya: outside tests it
/// was dead code, and `-D warnings` failed for the tray feature set).
#[cfg(test)]
pub(crate) fn render_claims(r: &CapabilityRecord) -> String {
    let mut out = String::new();
    for (id, m) in &r.models {
        let Some(c) = &m.claim else { continue };
        let roles = if c.roles.is_empty() {
            "no role".to_string()
        } else {
            c.roles.join(", ")
        };
        out.push_str(&format!(
            "- {id} (context {}; measured as {}; roles: {roles}): {} [{}]\n",
            m.ctx, c.measured_as, c.realistic, c.measured
        ));
    }
    out
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Versions {
    pub lemonade: String,
    pub backend: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Capabilities {
    pub local_chat: bool,
    pub local_experts: bool,
    pub embed: bool,
    pub vision: bool,
    pub image: bool,
    pub tts: bool,
    pub transcribe: bool,
    pub music: bool,
    pub cloud: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct CapabilityRecord {
    pub schema_version: u32,
    pub epoch: u64,
    /// RFC 3339 UTC.
    pub observed_at: String,
    pub max_age_secs: u64,
    /// `host` or `guest`.
    pub scope: String,
    /// The role-map profile from host_profile.rs, or `unknown` on a guest.
    pub profile: String,
    pub accel: Accel,
    /// Role name -> model ids (role-map order).
    pub roles: BTreeMap<String, Vec<String>>,
    pub models: BTreeMap<String, ModelCap>,
    /// Pool -> how many models it may hold loaded at once.
    pub max_loaded: BTreeMap<String, u64>,
    pub versions: Versions,
    pub capabilities: Capabilities,
}

/// What the builder reads. Every input is plain data, so the build is pure.
#[derive(Debug, Clone)]
pub(crate) struct Inputs<'a> {
    /// `None` on a VM guest (host_profile.rs answers None there).
    pub profile: Option<&'a str>,
    pub role_map_json: &'a str,
    pub accel_tier: &'a str,
    pub accel_envelope: &'a str,
    /// Lemonade host-mode version when host mode is on; `None` otherwise.
    pub lemonade_version: Option<&'a str>,
    pub backend_version: Option<&'a str>,
    pub observed_at: &'a str,
}

fn strings(v: Option<&serde_json::Value>) -> Vec<String> {
    v.and_then(|a| a.as_array())
        .into_iter()
        .flatten()
        .filter_map(|m| m.as_str().map(str::to_string))
        .collect()
}

/// Pure builder. `epoch` is 0 here; [`next_epoch`] sets it against the
/// previous record.
pub(crate) fn build(i: &Inputs) -> CapabilityRecord {
    let map = serde_json::from_str::<serde_json::Value>(i.role_map_json).ok();
    let profile_v = i
        .profile
        .and_then(|p| map.as_ref()?.pointer(&format!("/profiles/{p}")));
    let mut roles = BTreeMap::new();
    let mut models = BTreeMap::new();
    let mut max_loaded = BTreeMap::new();
    if let Some(p) = profile_v {
        let ctx = p.get("chat_ctx_size").and_then(|c| c.as_u64()).unwrap_or(0);
        let fat = strings(p.get("fat"));
        let floors = p.get("synth_refusal_floor");
        let floor_for = |m: &str| -> f64 {
            floors
                .and_then(|f| f.get(m))
                .and_then(|f| f.as_f64())
                .or_else(|| floors.and_then(|f| f.as_f64()))
                .unwrap_or(DEFAULT_REFUSAL_FLOOR)
        };
        let ctx_for = |m: &str| -> u64 {
            p.get("ctx_size")
                .and_then(|c| c.get(m))
                .and_then(|c| c.as_u64())
                .unwrap_or(ctx)
        };
        let mut all: Vec<String> = strings(p.get("preload"));
        if let Some(r) = p.get("roles").and_then(|r| r.as_object()) {
            for (role, list) in r {
                let ids = strings(Some(list));
                all.extend(ids.iter().cloned());
                roles.insert(role.clone(), ids);
            }
        }
        let smc = map.as_ref().and_then(|v| v.get("small_model_capability"));
        for m in all {
            models.entry(m.clone()).or_insert_with(|| ModelCap {
                ctx: ctx_for(&m),
                synth_refusal_floor: floor_for(&m),
                fat: fat.contains(&m),
                claim: claim_for(smc, &m, i.backend_version),
            });
        }
        if let Some(n) = p.get("max_resident").and_then(|n| n.as_u64()) {
            max_loaded.insert("lemonade".to_string(), n);
        }
    }
    let has = |r: &str| roles.get(r).is_some_and(|l: &Vec<String>| !l.is_empty());
    // Local lanes are claimed only with a known profile AND a live Lemonade.
    let local = profile_v.is_some() && i.lemonade_version.is_some();
    let capabilities = Capabilities {
        local_chat: local && CHAT_ROLES.iter().any(|r| has(r)),
        local_experts: local && EXPERT_ROLES.iter().any(|r| has(r)),
        embed: local && has("EMBED"),
        vision: local && has("VISION"),
        image: local && has("IMAGE"),
        tts: local && has("TTS"),
        transcribe: local && has("TRANSCRIBE"),
        music: local && has("MUSIC"),
        // Cloud goes through the enclave proxy and does not depend on the
        // host OS, so a guest can claim it too.
        cloud: true,
    };
    CapabilityRecord {
        schema_version: SCHEMA_VERSION,
        epoch: 0,
        observed_at: i.observed_at.to_string(),
        max_age_secs: DEFAULT_MAX_AGE_SECS,
        scope: if i.profile.is_some() { "host" } else { "guest" }.to_string(),
        profile: i.profile.unwrap_or(UNKNOWN).to_string(),
        accel: Accel {
            tier: i.accel_tier.to_string(),
            envelope: i.accel_envelope.to_string(),
        },
        roles,
        models,
        max_loaded,
        versions: Versions {
            lemonade: i.lemonade_version.unwrap_or(UNKNOWN).to_string(),
            backend: i.backend_version.unwrap_or(UNKNOWN).to_string(),
        },
        capabilities,
    }
}

/// True when the two records differ in anything but `epoch`/`observed_at`.
fn changed(a: &CapabilityRecord, b: &CapabilityRecord) -> bool {
    let strip = |r: &CapabilityRecord| CapabilityRecord {
        epoch: 0,
        observed_at: String::new(),
        ..r.clone()
    };
    strip(a) != strip(b)
}

/// Sets `new.epoch`: previous + 1 on any change, previous when unchanged,
/// 1 with no previous record.
pub(crate) fn next_epoch(
    prev: Option<&CapabilityRecord>,
    mut new: CapabilityRecord,
) -> CapabilityRecord {
    new.epoch = match prev {
        None => 1,
        Some(p) if changed(p, &new) => p.epoch + 1,
        Some(p) => p.epoch,
    };
    new
}

/// True when a consumer must treat the record as retrieve-only.
#[allow(dead_code)] // the forge-side consumer applies it; the host serves stale records as-is
pub(crate) fn is_stale(r: &CapabilityRecord, now: chrono::DateTime<chrono::Utc>) -> bool {
    match chrono::DateTime::parse_from_rfc3339(&r.observed_at) {
        Ok(t) => (now - t.with_timezone(&chrono::Utc)).num_seconds() > r.max_age_secs as i64,
        Err(_) => true,
    }
}

/// `$XDG_RUNTIME_DIR/tillandsias/capability.json`, `/run/tillandsias/...`
/// without it.
pub(crate) fn cache_path(xdg: Option<String>) -> PathBuf {
    xdg.filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/run"))
        .join("tillandsias")
        .join(FILE_NAME)
}

/// Reads the previous record (if any), bumps the epoch, and writes the new
/// one atomically (temp file + rename) with mode 0444. Returns what it wrote.
pub(crate) fn write_record(path: &Path, new: CapabilityRecord) -> Result<CapabilityRecord, String> {
    let prev = std::fs::read_to_string(path)
        .ok()
        .and_then(|s| serde_json::from_str::<CapabilityRecord>(&s).ok());
    let rec = next_epoch(prev.as_ref(), new);
    let dir = path.parent().ok_or("capability path has no parent")?;
    std::fs::create_dir_all(dir).map_err(|e| format!("create {}: {e}", dir.display()))?;
    let body = serde_json::to_string_pretty(&rec).map_err(|e| e.to_string())?;
    let mut tmp = tempfile::NamedTempFile::new_in(dir).map_err(|e| e.to_string())?;
    std::io::Write::write_all(&mut tmp, body.as_bytes()).map_err(|e| e.to_string())?;
    tmp.as_file().sync_all().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o444))
            .map_err(|e| e.to_string())?;
    }
    tmp.persist(path).map_err(|e| e.to_string())?;
    Ok(rec)
}

/// The tray's run at startup on a Linux host (blocking; call from
/// `spawn_blocking`). Reads the one profile selector, the cached accel probe
/// and the Lemonade host-mode decision; contacts nothing else.
#[cfg(all(
    target_os = "linux",
    feature = "host-services",
    not(feature = "listen-vsock")
))]
pub(crate) fn tray_write_capability() {
    let profile = crate::host_profile::host_side_profile();
    let tier = crate::effective_inference_tier();
    let doc = crate::accel_probe::load_or_probe(tier);
    let envelope = crate::accel_probe::accel_envelope(&doc);
    // 2694-wkz5: the cached decision, so a state change seen here also
    // reaches request_refresh like any other health observation.
    let lemonade = match crate::lemonade_host::cached_host_mode() {
        crate::lemonade_host::HostMode::On(v) => Some(v),
        crate::lemonade_host::HostMode::Off(_) => None,
    };
    let now = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
    let rec = build(&Inputs {
        profile: Some(&profile),
        role_map_json: crate::linux_relay::ROLE_MAP_JSON,
        accel_tier: &doc.legacy_tier,
        accel_envelope: &envelope,
        lemonade_version: lemonade.as_deref(),
        backend_version: None,
        observed_at: &now,
    });
    let path = cache_path(std::env::var("XDG_RUNTIME_DIR").ok());
    match write_and_publish(&path, rec) {
        Ok((r, _)) => {
            tracing::info!(path = %path.display(), epoch = r.epoch, profile = %r.profile, "capability record written")
        }
        Err(e) => tracing::warn!(path = %path.display(), %e, "capability record not written"),
    }
}

// ---------------------------------------------------------------------------
// 2694-wkz5: event-driven rewrites. The tray rewrites CAP when a health signal
// it already has changes state: the Lemonade host-mode decision flipping
// on/off or changing version (lemonade_host::decide_host_mode_cached), or the
// relay arming or disarming (linux_relay::run_if_host_mode; 2713-injn). Each
// calls [`request_refresh`].
// A slow [`REFRESH_TICK`] also rewrites, which keeps `observed_at` inside
// `max_age_secs` and catches a profile or role-map change; an unchanged
// rewrite holds the epoch, so only a real change sends cap_changed. With
// Lemonade down the record's local capabilities are false (build()).
// ---------------------------------------------------------------------------

/// The slowest-moving safety net: minutes, never faster. Below max_age_secs
/// so a healthy host's record never goes stale.
pub(crate) const REFRESH_TICK: std::time::Duration = std::time::Duration::from_secs(300);

static REFRESH: (std::sync::Mutex<bool>, std::sync::Condvar) =
    (std::sync::Mutex::new(false), std::sync::Condvar::new());

/// Ask the watcher to rewrite CAP now. Cheap; coalesces.
pub(crate) fn request_refresh() {
    let (m, c) = &REFRESH;
    *m.lock().unwrap_or_else(|p| p.into_inner()) = true;
    c.notify_one();
}

/// Block until a refresh is requested or `tick` passes. True when requested.
fn wait_for_refresh(tick: std::time::Duration) -> bool {
    let (m, c) = &REFRESH;
    let g = m.lock().unwrap_or_else(|p| p.into_inner());
    let (mut g, _) = c
        .wait_timeout_while(g, tick, |pending| !*pending)
        .unwrap_or_else(|p| p.into_inner());
    std::mem::replace(&mut *g, false)
}

/// True when a health observation is a CAP-relevant state change: on/off, or
/// a different version. The same answer again is not.
pub(crate) fn host_mode_changed(
    prev: Option<&crate::lemonade_host::HostMode>,
    now: &crate::lemonade_host::HostMode,
) -> bool {
    use crate::lemonade_host::HostMode::{Off, On};
    match (prev, now) {
        (None, _) => true,
        (Some(On(a)), On(b)) => a != b,
        (Some(Off(_)), Off(_)) => false,
        _ => true,
    }
}

/// The tray's watcher thread: write once, then on every request or tick.
#[cfg(all(
    target_os = "linux",
    feature = "host-services",
    not(feature = "listen-vsock")
))]
pub(crate) fn tray_watch_capability() {
    loop {
        tray_write_capability();
        wait_for_refresh(REFRESH_TICK);
    }
}

// ---------------------------------------------------------------------------
// A2 (order 2693-zfgk): CAP served as the MCP resource `forge-plan://capability`
// on every forge's MCP lane socket, plus the `cap_changed` event.
//
// The forge reaches it only through its lane's unix socket
// ($XDG_RUNTIME_DIR/tillandsias/mcp/<project>-<instance>/mcp.sock, mounted
// into the forge). No TCP, no loopback address.
//
// Per-forge CAP: for now every forge is served the host record unchanged; the
// per-forge adjustment the design allows is not made yet.
//
// cap_changed: an MCP `notifications/resources/updated` for the URI, sent to
// every connection that sent `resources/subscribe` for it, ONLY when the epoch
// increases. The epoch moves only on static changes, so warmth never sends it.
// ---------------------------------------------------------------------------

/// The resource's URI.
pub(crate) const RESOURCE_URI: &str = "forge-plan://capability";

/// Fields that describe live residency or warmth. Never served (A3 owns them).
const LIVE_FIELDS: &[&str] = &["residency", "resident", "warmth", "warm", "loaded"];

/// The `resources/list` entry.
pub(crate) fn resource_descriptor() -> serde_json::Value {
    serde_json::json!({
        "uri": RESOURCE_URI,
        "name": "capability",
        "mimeType": "application/json",
        "description": "This forge's capability record (CAP): static JSON naming the profile, \
            accelerator, roles, models (ctx, synth_refusal_floor, fat), max_loaded, versions and \
            capabilities. Cache it by `epoch`; subscribe for `notifications/resources/updated` \
            (sent only when the epoch increases). STALE RULE: when now - `observed_at` exceeds \
            `max_age_secs`, treat local lanes as retrieve-only (no local chat, no local experts) \
            until a fresh record arrives. A stale record is still served. Holds no residency or \
            warmth.",
    })
}

/// The record as served: parsed through [`CapabilityRecord`] so only its
/// declared static fields survive, then stripped of any live field.
pub(crate) fn served_json(body: &str) -> Result<serde_json::Value, String> {
    let rec: CapabilityRecord =
        serde_json::from_str(body).map_err(|e| format!("capability record unreadable: {e}"))?;
    let mut v = serde_json::to_value(rec).map_err(|e| e.to_string())?;
    if let Some(o) = v.as_object_mut() {
        for f in LIVE_FIELDS {
            o.remove(*f);
        }
    }
    Ok(v)
}

/// The `resources/read` result for the cache at `path`, or the JSON-RPC error
/// body when there is no record yet.
pub(crate) fn read_resource(path: &Path) -> serde_json::Value {
    let served = std::fs::read_to_string(path)
        .map_err(|e| format!("no capability record at {}: {e}", path.display()))
        .and_then(|b| served_json(&b));
    match served {
        Ok(v) => serde_json::json!({ "result": { "contents": [{
            "uri": RESOURCE_URI,
            "mimeType": "application/json",
            "text": v.to_string(),
        }]}}),
        Err(e) => serde_json::json!({ "error": { "code": -32002, "message": e } }),
    }
}

/// The `cap_changed` event line.
pub(crate) fn updated_notification() -> serde_json::Value {
    serde_json::json!({
        "jsonrpc": "2.0",
        "method": "notifications/resources/updated",
        "params": { "uri": RESOURCE_URI },
    })
}

/// A subscribed connection's writer (the lane's one shared writer).
pub(crate) type Subscriber = std::sync::Arc<std::sync::Mutex<std::os::unix::net::UnixStream>>;

static SUBSCRIBERS: std::sync::OnceLock<std::sync::Mutex<Vec<(u64, Subscriber)>>> =
    std::sync::OnceLock::new();
static NEXT_SUB: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

fn subscribers() -> &'static std::sync::Mutex<Vec<(u64, Subscriber)>> {
    SUBSCRIBERS.get_or_init(Default::default)
}

/// Removes its subscription when dropped (the connection closed).
pub(crate) struct Subscription(u64);

impl Drop for Subscription {
    fn drop(&mut self) {
        subscribers()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .retain(|(id, _)| *id != self.0);
    }
}

/// Subscribe a lane connection to `cap_changed`.
pub(crate) fn subscribe(writer: Subscriber) -> Subscription {
    let id = NEXT_SUB.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    subscribers()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .push((id, writer));
    Subscription(id)
}

/// Send `cap_changed` to every subscriber. Returns how many it reached.
pub(crate) fn notify_updated() -> usize {
    let line = format!("{}\n", updated_notification());
    let targets: Vec<Subscriber> = subscribers()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .iter()
        .map(|(_, w)| w.clone())
        .collect();
    targets
        .iter()
        .filter(|w| {
            let mut s = w.lock().unwrap_or_else(|p| p.into_inner());
            std::io::Write::write_all(&mut *s, line.as_bytes()).is_ok()
        })
        .count()
}

/// [`write_record`], then `cap_changed` iff the epoch increased over the
/// record that was there before. Returns the record and whether it notified.
pub(crate) fn write_and_publish(
    path: &Path,
    new: CapabilityRecord,
) -> Result<(CapabilityRecord, bool), String> {
    let prev_epoch = std::fs::read_to_string(path)
        .ok()
        .and_then(|s| serde_json::from_str::<CapabilityRecord>(&s).ok())
        .map(|r| r.epoch);
    let rec = write_record(path, new)?;
    let bumped = prev_epoch.is_none_or(|p| rec.epoch > p);
    if bumped {
        notify_updated();
    }
    Ok((rec, bumped))
}

#[cfg(test)]
mod tests {
    use super::*;

    const MAP: &str = include_str!("../../../images/default/local-models-roles.json");
    const T0: &str = "2026-12-07T00:00:00Z";

    fn host(profile: &str, lemonade: Option<&str>) -> CapabilityRecord {
        build(&Inputs {
            profile: Some(profile),
            role_map_json: MAP,
            accel_tier: "gpu-vulkan",
            accel_envelope: "accel_class=workstation-gpu",
            lemonade_version: lemonade,
            backend_version: None,
            observed_at: T0,
        })
    }

    fn guest() -> CapabilityRecord {
        build(&Inputs {
            profile: None,
            role_map_json: MAP,
            accel_tier: "cpu",
            accel_envelope: "accel_class=cpu-only",
            lemonade_version: None,
            backend_version: None,
            observed_at: T0,
        })
    }

    #[test]
    fn host_linux_reads_the_role_map() {
        let r = host("linux", Some("9.1.2"));
        assert_eq!(r.schema_version, SCHEMA_VERSION);
        assert_eq!(r.scope, "host");
        assert_eq!(r.profile, "linux");
        assert_eq!(r.max_loaded.get("lemonade"), Some(&3));
        let m = &r.models["Qwen3-4B-Instruct-2507-GGUF"];
        assert_eq!(m.ctx, 32768);
        assert_eq!(m.synth_refusal_floor, DEFAULT_REFUSAL_FLOOR);
        assert!(!m.fat);
        assert!(r.capabilities.local_chat && r.capabilities.local_experts && r.capabilities.embed);
        assert!(!r.capabilities.image && !r.capabilities.music);
        assert_eq!(r.versions.lemonade, "9.1.2");
        assert_eq!(r.versions.backend, UNKNOWN);
    }

    #[test]
    fn windows_profile_marks_fat_models() {
        let r = host("windows", Some("1"));
        assert!(
            r.models.values().any(|m| m.fat),
            "windows profile has a fat list"
        );
    }

    #[test]
    fn per_model_floor_and_ctx_override_the_defaults() {
        let map = r#"{"profiles":{"p":{"max_resident":2,"chat_ctx_size":100,
            "ctx_size":{"a":50},"synth_refusal_floor":{"a":0.8},"fat":["a"],
            "roles":{"CODE":["a","b"]},"preload":[]}}}"#;
        let r = build(&Inputs {
            profile: Some("p"),
            role_map_json: map,
            accel_tier: "cpu",
            accel_envelope: "",
            lemonade_version: Some("1"),
            backend_version: Some("llamacpp-b1"),
            observed_at: T0,
        });
        assert_eq!(
            r.models["a"],
            ModelCap {
                ctx: 50,
                synth_refusal_floor: 0.8,
                fat: true,
                claim: None
            }
        );
        assert_eq!(
            r.models["b"],
            ModelCap {
                ctx: 100,
                synth_refusal_floor: 0.62,
                fat: false,
                claim: None
            }
        );
        assert_eq!(r.versions.backend, "llamacpp-b1");
    }

    /// 2717-c77j: on yolanda's windows-small profile the measured claim reaches
    /// the Lemonade id it was measured as, the rendered line names the context
    /// bound, a different model of the same size gets nothing, and an flm id
    /// never inherits a llama.cpp claim.
    #[test]
    fn measured_claims_reach_lemonade_ids_and_never_cross_backend_class() {
        let r = host("windows-small", Some("2026.47.1"));
        let c = r.models["Qwen3-1.7B-GGUF"]
            .claim
            .as_ref()
            .expect("Qwen3-1.7B-GGUF carries the Qwen3-1.7B-Q8_0 claim");
        assert_eq!(c.measured_as, "Qwen3-1.7B-Q8_0");
        assert!(c.roles.contains(&"ROUTER".to_string()));
        assert!(
            r.models["Qwen3-4B-Instruct-2507-GGUF"].claim.is_none(),
            "Instruct-2507 is not the measured Qwen3-4B"
        );
        assert!(
            r.models["qwen3-it-4b-FLM"].claim.is_none(),
            "no claim for an flm id"
        );
        let text = render_claims(&r);
        assert!(text.contains("- Qwen3-1.7B-GGUF (context "), "{text}");
        assert!(text.contains("no code edits"), "{text}");
        assert!(!text.contains("FLM"), "{text}");

        let map = r#"{"profiles":{"p":{"chat_ctx_size":8192,
            "roles":{"FAST":["x-FLM","pq"]}}},
            "small_model_capability":{"_doc":"d",
              "m":{"requires_backend":"llamacpp","lemonade_ids":["x-FLM"],
                   "roles":["FAST"],"realistic":"r","measured":"c"},
              "pq":{"requires_backend":"llamacpp-prism-fork","roles":["CODE"],
                    "realistic":"p","measured":"c"}}}"#;
        let with = |backend| {
            build(&Inputs {
                profile: Some("p"),
                role_map_json: map,
                accel_tier: "cpu",
                accel_envelope: "",
                lemonade_version: Some("1"),
                backend_version: backend,
                observed_at: T0,
            })
        };
        let stock = with(Some("llamacpp-b1"));
        assert!(
            stock.models["x-FLM"].claim.is_none(),
            "flm listed as a lemonade_id still gets none"
        );
        assert!(
            stock.models["pq"].claim.is_none(),
            "prism claim needs the prism backend"
        );
        assert!(
            with(Some("llamacpp-prism-ba8becb")).models["pq"]
                .claim
                .is_some()
        );
        assert_eq!(render_claims(&with(None)), "");
    }

    #[test]
    fn no_lemonade_claims_no_local_lane() {
        let c = host("linux", None).capabilities;
        assert!(!c.local_chat && !c.local_experts && !c.embed);
        assert!(c.cloud);
    }

    #[test]
    fn guest_is_unknown_and_conservative_never_windows() {
        let r = guest();
        assert_eq!(r.profile, UNKNOWN);
        assert_eq!(r.scope, "guest");
        assert!(r.roles.is_empty() && r.models.is_empty() && r.max_loaded.is_empty());
        let c = &r.capabilities;
        assert!(!(c.local_chat || c.local_experts || c.embed || c.vision || c.image));
        assert!(!(c.tts || c.transcribe || c.music));
        assert!(!serde_json::to_string(&r).unwrap().contains("windows"));
    }

    #[test]
    fn epoch_starts_at_one_holds_when_unchanged_and_bumps_on_change() {
        let a = next_epoch(None, host("linux", Some("1")));
        assert_eq!(a.epoch, 1);
        let mut same = host("linux", Some("1"));
        same.observed_at = "2026-12-07T01:00:00Z".into();
        assert_eq!(next_epoch(Some(&a), same).epoch, 1);
        let b = next_epoch(Some(&a), host("linux", Some("2")));
        assert_eq!(b.epoch, 2);
        assert_eq!(next_epoch(Some(&b), host("linux-cuda", Some("2"))).epoch, 3);
    }

    #[test]
    fn stale_after_max_age() {
        let r = host("linux", None);
        let t = chrono::DateTime::parse_from_rfc3339(T0)
            .unwrap()
            .with_timezone(&chrono::Utc);
        assert!(!is_stale(
            &r,
            t + chrono::Duration::seconds(DEFAULT_MAX_AGE_SECS as i64)
        ));
        assert!(is_stale(
            &r,
            t + chrono::Duration::seconds(DEFAULT_MAX_AGE_SECS as i64 + 1)
        ));
    }

    #[test]
    fn no_residency_field() {
        let s = serde_json::to_string(&host("linux", Some("1"))).unwrap();
        for k in ["resident", "residency", "warm", "loaded_now"] {
            assert!(!s.contains(k), "{k} must not be in CAP");
        }
    }

    #[test]
    fn cache_path_uses_xdg_runtime_dir() {
        assert_eq!(
            cache_path(Some("/run/user/1000".into())),
            PathBuf::from("/run/user/1000/tillandsias/capability.json")
        );
        assert_eq!(
            cache_path(Some(String::new())),
            PathBuf::from("/run/tillandsias/capability.json")
        );
    }

    #[cfg(unix)]
    #[test]
    fn writer_is_atomic_read_only_and_bumps_epoch() {
        use std::os::unix::fs::PermissionsExt;
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("tillandsias").join(FILE_NAME);
        assert_eq!(write_record(&p, host("linux", Some("1"))).unwrap().epoch, 1);
        let mode = std::fs::metadata(&p).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o444);
        assert_eq!(write_record(&p, host("linux", Some("1"))).unwrap().epoch, 1);
        assert_eq!(write_record(&p, host("linux", Some("2"))).unwrap().epoch, 2);
        let on_disk: CapabilityRecord =
            serde_json::from_str(&std::fs::read_to_string(&p).unwrap()).unwrap();
        assert_eq!(on_disk.epoch, 2);
    }

    /// The litmus fixtures are the builder's own output: regenerate with
    /// `TILLANDSIAS_REGEN_CAP_FIXTURES=1`, otherwise any drift fails here.
    #[test]
    fn litmus_fixtures_match_the_builder() {
        let dir =
            Path::new(&std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"))
                .join("src/testdata/capability");
        let a = next_epoch(None, host("linux", Some("9.1.2")));
        let b = next_epoch(Some(&a), host("linux", None));
        let fixtures = [
            ("host.json", a),
            ("host-changed.json", b),
            ("guest.json", next_epoch(None, guest())),
        ];
        for (name, rec) in fixtures {
            let body = serde_json::to_string_pretty(&rec).unwrap() + "\n";
            let p = dir.join(name);
            if std::env::var_os("TILLANDSIAS_REGEN_CAP_FIXTURES").is_some() {
                std::fs::create_dir_all(&dir).unwrap();
                std::fs::write(&p, &body).unwrap();
            }
            assert_eq!(std::fs::read_to_string(&p).unwrap(), body, "{name} drifted");
        }
    }

    // ---- A2 (2693-zfgk): the resource and cap_changed, over a fake unix socket.

    /// cap_changed fans out to a process-wide subscriber list; serialise the
    /// tests that write records so one test never reads another's event.
    static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());

    fn fake_lane() -> (Subscriber, std::os::unix::net::UnixStream) {
        let (ours, theirs) = std::os::unix::net::UnixStream::pair().unwrap();
        theirs.set_nonblocking(true).unwrap();
        (std::sync::Arc::new(std::sync::Mutex::new(ours)), theirs)
    }

    /// Every complete line waiting on the forge's end of the fake socket.
    fn drain(s: &mut std::os::unix::net::UnixStream) -> Vec<serde_json::Value> {
        use std::io::Read;
        let mut raw = Vec::new();
        let _ = s.read_to_end(&mut raw); // WouldBlock ends it; bytes read are kept
        String::from_utf8(raw)
            .unwrap()
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect()
    }

    #[test]
    fn resource_read_serves_cap_json_without_residency() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        let mut v = serde_json::to_value(host("linux", Some("10.0.0"))).unwrap();
        v["residency"] = serde_json::json!({"qwen": "loaded"});
        v["warmth"] = serde_json::json!("hot");
        std::fs::write(&path, v.to_string()).unwrap();
        let r = read_resource(&path);
        let c = &r["result"]["contents"][0];
        assert_eq!(c["uri"], RESOURCE_URI);
        assert_eq!(c["mimeType"], "application/json");
        let cap: serde_json::Value = serde_json::from_str(c["text"].as_str().unwrap()).unwrap();
        serde_json::from_value::<CapabilityRecord>(cap.clone()).expect("valid CAP");
        for f in LIVE_FIELDS {
            assert!(cap.get(*f).is_none(), "{f} must never be served");
        }
        assert_eq!(cap["schema_version"], SCHEMA_VERSION);
    }

    #[test]
    fn resource_read_without_a_record_is_a_typed_error() {
        let dir = tempfile::tempdir().unwrap();
        let r = read_resource(&dir.path().join(FILE_NAME));
        assert_eq!(r["error"]["code"], -32002);
    }

    #[test]
    fn stale_record_is_still_served_with_max_age() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        let mut rec = host("linux", None);
        rec.observed_at = "2020-01-01T00:00:00Z".into();
        std::fs::write(&path, serde_json::to_string(&rec).unwrap()).unwrap();
        assert!(is_stale(&rec, chrono::Utc::now()));
        let r = read_resource(&path);
        let cap: serde_json::Value =
            serde_json::from_str(r["result"]["contents"][0]["text"].as_str().unwrap()).unwrap();
        assert_eq!(cap["max_age_secs"], DEFAULT_MAX_AGE_SECS);
        assert_eq!(cap["observed_at"], "2020-01-01T00:00:00Z");
        assert!(
            resource_descriptor()["description"]
                .as_str()
                .unwrap()
                .contains("retrieve-only")
        );
    }

    #[test]
    fn epoch_bump_sends_exactly_one_updated_notification() {
        let _g = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        write_record(&path, host("linux", None)).unwrap();
        let (w, mut forge) = fake_lane();
        let _sub = subscribe(w);
        let (rec, bumped) = write_and_publish(&path, host("linux", Some("10.0.0"))).unwrap();
        assert!(bumped);
        assert_eq!(rec.epoch, 2);
        let lines = drain(&mut forge);
        assert_eq!(lines.len(), 1, "{lines:?}");
        assert_eq!(lines[0]["method"], "notifications/resources/updated");
        assert_eq!(lines[0]["params"]["uri"], RESOURCE_URI);
    }

    #[test]
    fn unchanged_rewrite_sends_no_notification() {
        let _g = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        write_record(&path, host("linux", None)).unwrap();
        let (w, mut forge) = fake_lane();
        let _sub = subscribe(w);
        let mut later = host("linux", None);
        later.observed_at = "2026-12-07T01:00:00Z".into();
        let (rec, bumped) = write_and_publish(&path, later).unwrap();
        assert!(!bumped);
        assert_eq!(rec.epoch, 1);
        assert!(drain(&mut forge).is_empty());
    }

    #[test]
    fn dropped_subscription_gets_nothing() {
        let _g = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        write_record(&path, host("linux", None)).unwrap();
        let (w, mut forge) = fake_lane();
        drop(subscribe(w));
        write_and_publish(&path, host("windows", None)).unwrap();
        assert!(drain(&mut forge).is_empty());
    }

    // ---- 2694-wkz5: event-driven rewrites.

    fn with_role_map(map: &str, lemonade: Option<&str>, at: &str) -> CapabilityRecord {
        build(&Inputs {
            profile: Some("linux"),
            role_map_json: map,
            accel_tier: "gpu-vulkan",
            accel_envelope: "accel_class=workstation-gpu",
            lemonade_version: lemonade,
            backend_version: None,
            observed_at: at,
        })
    }

    #[test]
    fn lemonade_down_then_up_bumps_once_each_and_down_is_retrieve_only() {
        let _g = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        write_record(&path, with_role_map(MAP, Some("10.0.0"), T0)).unwrap();
        let (w, mut forge) = fake_lane();
        let _sub = subscribe(w);

        let (down, bumped) =
            write_and_publish(&path, with_role_map(MAP, None, "2026-12-07T00:05:00Z")).unwrap();
        assert!(bumped);
        assert_eq!(down.epoch, 2);
        assert!(!down.capabilities.local_chat && !down.capabilities.local_experts);
        assert_eq!(drain(&mut forge).len(), 1);

        // An unchanged health tick: Lemonade still down.
        let (still, bumped) =
            write_and_publish(&path, with_role_map(MAP, None, "2026-12-07T00:10:00Z")).unwrap();
        assert!(!bumped);
        assert_eq!(still.epoch, 2);
        assert!(drain(&mut forge).is_empty());

        let (up, bumped) = write_and_publish(
            &path,
            with_role_map(MAP, Some("10.0.0"), "2026-12-07T00:15:00Z"),
        )
        .unwrap();
        assert!(bumped);
        assert_eq!(up.epoch, 3);
        assert!(up.capabilities.local_chat);
        assert_eq!(drain(&mut forge).len(), 1);
    }

    // ---- 2713-injn: the relay disarm requests a CAP rewrite.

    #[test]
    fn relay_disarm_bumps_the_epoch_exactly_once() {
        use crate::lemonade_host::HostMode;
        use crate::linux_relay::disarm_on_host_mode_off;
        let _g = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        write_record(&path, with_role_map(MAP, Some("10.0.0"), T0)).unwrap();
        let (w, mut forge) = fake_lane();
        let _sub = subscribe(w);

        // Each refresh the disarm requests is one CAP rewrite (Lemonade down).
        let mut armed = true;
        let mut refreshes = 0;
        let mut bumps = 0;
        let mut epoch = 1;
        let observations = [
            HostMode::On("10.0.0".into()),
            HostMode::Off("lemond stopped".into()),
            HostMode::Off("lemond stopped".into()),
            HostMode::Off("still stopped".into()),
        ];
        for (i, mode) in observations.iter().enumerate() {
            let at = format!("2026-12-07T00:0{}:00Z", i + 1);
            disarm_on_host_mode_off(&mut armed, mode, || {
                refreshes += 1;
                let (rec, bumped) =
                    write_and_publish(&path, with_role_map(MAP, None, &at)).unwrap();
                epoch = rec.epoch;
                if bumped {
                    bumps += 1;
                }
            });
        }
        assert!(!armed, "host mode off disarms the relay");
        assert_eq!(refreshes, 1, "the disarm requests exactly one rewrite");
        assert_eq!(bumps, 1, "the disarm bumps the epoch exactly once");
        assert_eq!(epoch, 2);
        assert_eq!(drain(&mut forge).len(), 1, "one cap_changed for the disarm");
    }

    #[test]
    fn a_relay_that_is_on_or_already_disarmed_requests_nothing() {
        use crate::lemonade_host::HostMode;
        use crate::linux_relay::disarm_on_host_mode_off;
        let mut armed = true;
        let mut calls = 0;
        assert!(!disarm_on_host_mode_off(
            &mut armed,
            &HostMode::On("1".into()),
            || calls += 1
        ));
        assert!(armed);
        armed = false;
        assert!(!disarm_on_host_mode_off(
            &mut armed,
            &HostMode::Off("x".into()),
            || calls += 1
        ));
        assert_eq!(calls, 0);
    }

    #[test]
    fn role_map_change_bumps_the_epoch() {
        let _g = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        write_record(&path, with_role_map(MAP, Some("10.0.0"), T0)).unwrap();
        let mut v: serde_json::Value = serde_json::from_str(MAP).unwrap();
        // Drop every role of the linux profile: a real role-map change.
        v["profiles"]["linux"]["roles"] = serde_json::json!({});
        let changed = v.to_string();
        let (rec, bumped) =
            write_and_publish(&path, with_role_map(&changed, Some("10.0.0"), T0)).unwrap();
        assert!(bumped, "role map change must bump");
        assert_eq!(rec.epoch, 2);
    }

    #[test]
    fn host_mode_change_is_on_off_or_version_only() {
        use crate::lemonade_host::HostMode::{Off, On};
        assert!(host_mode_changed(None, &Off("x".into())));
        assert!(host_mode_changed(
            Some(&On("1".into())),
            &Off("down".into())
        ));
        assert!(host_mode_changed(Some(&Off("a".into())), &On("1".into())));
        assert!(host_mode_changed(Some(&On("1".into())), &On("2".into())));
        assert!(!host_mode_changed(Some(&On("1".into())), &On("1".into())));
        assert!(!host_mode_changed(Some(&Off("a".into())), &Off("b".into())));
    }

    #[test]
    fn a_refresh_request_wakes_the_watcher_without_waiting_for_the_tick() {
        request_refresh();
        let t = std::time::Instant::now();
        assert!(wait_for_refresh(std::time::Duration::from_secs(60)));
        assert!(t.elapsed() < std::time::Duration::from_secs(5));
        assert!(!wait_for_refresh(std::time::Duration::from_millis(10)));
    }
}
