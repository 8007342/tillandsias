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
    /// Which media models and forge media tools exist (order 2711-iykj).
    /// Absent in a record written before 2711-iykj, read as none.
    #[serde(default)]
    pub media: Media,
}

/// Media awareness (order 2711-iykj). Model lists come from what Lemonade
/// already lists (its `/api/v1/models` catalog, classified by recipe and
/// labels) plus the role map's media roles; `affordances` are forge tools
/// the caller saw present. Every list is empty when its capability is absent,
/// and every list is sorted, so the record stays stable for the epoch.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Media {
    pub image: Vec<String>,
    pub tts: Vec<String>,
    pub transcribe: Vec<String>,
    pub music: Vec<String>,
    /// A subset of [`AFFORDANCES`].
    pub affordances: Vec<String>,
}

/// The forge media affordances a record may name: the relay's media routes
/// (images/audio through the lemonade relay), Studio (the ComfyUI-style
/// imagegen pipelines) and headless Blender.
pub(crate) const AFFORDANCES: [&str; 3] = ["relay-media", "studio", "blender"];

/// The media kind of one Lemonade catalog entry, by recipe first, then
/// labels. `None` for chat, embeddings and anything not downloaded.
pub(crate) fn media_kind(entry: &serde_json::Value) -> Option<&'static str> {
    if entry.get("downloaded").and_then(|d| d.as_bool()) == Some(false) {
        return None;
    }
    let recipe = entry
        .get("recipe")
        .and_then(|r| r.as_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let labels: Vec<String> = strings(entry.get("labels"))
        .into_iter()
        .map(|l| l.to_ascii_lowercase())
        .collect();
    let label = |names: &[&str]| labels.iter().any(|l| names.contains(&l.as_str()));
    if recipe.starts_with("sd-")
        || recipe.contains("diffusion")
        || label(&["image", "image-generation"])
    {
        Some("image")
    } else if recipe.contains("kokoro") || label(&["tts", "speech", "text-to-speech"]) {
        Some("tts")
    } else if recipe.contains("whisper")
        || label(&[
            "transcription",
            "stt",
            "speech-to-text",
            "audio-transcription",
        ])
    {
        Some("transcribe")
    } else if recipe.contains("ace") || label(&["music", "sfx", "audio-generation"]) {
        Some("music")
    } else {
        None
    }
}

/// Media lists from the catalog body (`{"data":[...]}` or a bare array) and
/// the role map's media roles, merged, sorted and deduplicated.
fn media_lists(catalog_json: Option<&str>, roles: &BTreeMap<String, Vec<String>>) -> Media {
    let mut m = Media::default();
    let mut push = |kind: &str, id: String| {
        let list = match kind {
            "image" => &mut m.image,
            "tts" => &mut m.tts,
            "transcribe" => &mut m.transcribe,
            "music" => &mut m.music,
            _ => return,
        };
        if !list.contains(&id) {
            list.push(id);
        }
    };
    let cat = catalog_json.and_then(|c| serde_json::from_str::<serde_json::Value>(c).ok());
    let entries = cat
        .as_ref()
        .and_then(|c| c.get("data").or(Some(c)))
        .and_then(|d| d.as_array());
    for e in entries.into_iter().flatten() {
        if let (Some(kind), Some(id)) = (media_kind(e), e.get("id").and_then(|i| i.as_str())) {
            push(kind, id.to_string());
        }
    }
    for (role, kind) in [
        ("IMAGE", "image"),
        ("TTS", "tts"),
        ("TRANSCRIBE", "transcribe"),
        ("MUSIC", "music"),
    ] {
        for id in roles.get(role).into_iter().flatten() {
            push(kind, id.clone());
        }
    }
    for l in [&mut m.image, &mut m.tts, &mut m.transcribe, &mut m.music] {
        l.sort();
    }
    m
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
    /// Lemonade's `/api/v1/models` body when the caller fetched it.
    pub catalog_json: Option<&'a str>,
    /// Forge media tools the caller saw present (names from [`AFFORDANCES`];
    /// anything else is dropped).
    pub affordances: &'a [&'a str],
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
        for m in all {
            models.entry(m.clone()).or_insert_with(|| ModelCap {
                ctx: ctx_for(&m),
                synth_refusal_floor: floor_for(&m),
                fat: fat.contains(&m),
            });
        }
        if let Some(n) = p.get("max_resident").and_then(|n| n.as_u64()) {
            max_loaded.insert("lemonade".to_string(), n);
        }
    }
    let has = |r: &str| roles.get(r).is_some_and(|l: &Vec<String>| !l.is_empty());
    // Local lanes are claimed only with a known profile AND a live Lemonade.
    let local = profile_v.is_some() && i.lemonade_version.is_some();
    // Media models are claimed under the same rule as every local lane.
    let mut media = if local {
        media_lists(i.catalog_json, &roles)
    } else {
        Media::default()
    };
    let any_media = !(media.image.is_empty()
        && media.tts.is_empty()
        && media.transcribe.is_empty()
        && media.music.is_empty());
    media.affordances = AFFORDANCES
        .iter()
        .filter(|a| i.affordances.contains(a))
        // The relay's media routes are only worth naming with a model behind them.
        .filter(|a| **a != "relay-media" || any_media)
        .map(|a| a.to_string())
        .collect();
    let capabilities = Capabilities {
        local_chat: local && CHAT_ROLES.iter().any(|r| has(r)),
        local_experts: local && EXPERT_ROLES.iter().any(|r| has(r)),
        embed: local && has("EMBED"),
        vision: local && has("VISION"),
        image: !media.image.is_empty(),
        tts: !media.tts.is_empty(),
        transcribe: !media.transcribe.is_empty(),
        music: !media.music.is_empty(),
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
        media,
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
#[allow(dead_code)] // consumers land with A2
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

/// The forge env var that carries the record into a forge at launch
/// (2711-iykj). The forge-start step
/// (images/default/config-overlay/mcp/forge-media-guidance.lua) reads it.
pub(crate) const FORGE_ENV: &str = "TILLANDSIAS_CAPABILITY_JSON";

/// The record as one compact JSON line for [`FORGE_ENV`], or `None` when the
/// body is not a capability record (a forge then gets no record, which its
/// start step reads as retrieve-only, never as a guess).
pub(crate) fn forge_env_value(body: &str) -> Option<String> {
    let rec: CapabilityRecord = serde_json::from_str(body).ok()?;
    serde_json::to_string(&rec).ok()
}

/// `(FORGE_ENV, record)` from the tray's cache, when there is one.
pub(crate) fn forge_env() -> Option<(&'static str, String)> {
    let path = cache_path(std::env::var("XDG_RUNTIME_DIR").ok());
    let body = std::fs::read_to_string(path).ok()?;
    forge_env_value(&body).map(|v| (FORGE_ENV, v))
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

/// The tray's capability thread (2711-iykj): rewrites the record every half
/// `max_age_secs`, so a forge launched hours after the tray started still
/// gets a FRESH record (the stale rule would otherwise make it
/// retrieve-only, and its agents would deny the media tools it has). The
/// epoch only moves when something other than `observed_at` changed.
#[cfg(all(
    target_os = "linux",
    feature = "host-services",
    not(feature = "listen-vsock")
))]
pub(crate) fn tray_refresh_loop() {
    loop {
        tray_write_capability();
        std::thread::sleep(std::time::Duration::from_secs(DEFAULT_MAX_AGE_SECS / 2));
    }
}

/// One write of the record on a Linux host (blocking). Reads the one profile selector, the cached accel probe
/// and the Lemonade host-mode decision; with host mode on it also asks that
/// same Lemonade for its model catalog (media awareness, 2711-iykj). It
/// contacts nothing else and downloads nothing.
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
    let lemonade = match crate::lemonade_host::current_host_mode() {
        crate::lemonade_host::HostMode::On(v) => Some(v),
        crate::lemonade_host::HostMode::Off(_) => None,
    };
    let catalog = lemonade.as_ref().and_then(|_| {
        crate::lemonade_host::http_call(
            crate::lemonade_host::PROBE_HOST,
            crate::lemonade_host::PROBE_PORT,
            "GET",
            "/api/v1/models",
            None,
            std::time::Duration::from_secs(3),
        )
        .ok()
        .filter(|(code, _)| *code == 200)
        .map(|(_, body)| body)
    });
    // The relay serves the media routes whenever it runs; Studio and Blender
    // detection are not wired yet, so they are never claimed here.
    let affordances: &[&str] = &["relay-media"];
    let now = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
    let rec = build(&Inputs {
        profile: Some(&profile),
        role_map_json: crate::linux_relay::ROLE_MAP_JSON,
        accel_tier: &doc.legacy_tier,
        accel_envelope: &envelope,
        lemonade_version: lemonade.as_deref(),
        backend_version: None,
        observed_at: &now,
        catalog_json: catalog.as_deref(),
        affordances,
    });
    let path = cache_path(std::env::var("XDG_RUNTIME_DIR").ok());
    match write_record(&path, rec) {
        Ok(r) => {
            tracing::info!(path = %path.display(), epoch = r.epoch, profile = %r.profile, "capability record written")
        }
        Err(e) => tracing::warn!(path = %path.display(), %e, "capability record not written"),
    }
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
            catalog_json: None,
            affordances: &[],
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
            catalog_json: None,
            affordances: &[],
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
            catalog_json: None,
            affordances: &[],
        });
        assert_eq!(
            r.models["a"],
            ModelCap {
                ctx: 50,
                synth_refusal_floor: 0.8,
                fat: true
            }
        );
        assert_eq!(
            r.models["b"],
            ModelCap {
                ctx: 100,
                synth_refusal_floor: 0.62,
                fat: false
            }
        );
        assert_eq!(r.versions.backend, "llamacpp-b1");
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

    /// A Lemonade catalog the way `/api/v1/models` lists it: chat, embed, one
    /// model per media recipe, and an image model not downloaded.
    const CATALOG: &str = r#"{"data":[
        {"id":"Qwen3-4B-Instruct-2507-GGUF","recipe":"llamacpp","labels":["chat"],"downloaded":true},
        {"id":"Qwen3-Embedding-0.6B-GGUF","recipe":"llamacpp","labels":["embeddings"],"downloaded":true},
        {"id":"SD-Turbo","recipe":"sd-cpp","labels":["image"],"downloaded":true},
        {"id":"Flux-2-Klein-4B","recipe":"sd-cpp","labels":["image"],"downloaded":false},
        {"id":"kokoro-v1","recipe":"kokoro","labels":["tts"],"downloaded":true},
        {"id":"Whisper-Base","recipe":"whispercpp","labels":["audio"],"downloaded":true},
        {"id":"ACE-Step-Music","recipe":"ace-step","labels":["music"],"downloaded":true}
    ]}"#;

    fn host_media(
        lemonade: Option<&str>,
        affordances: &'static [&'static str],
    ) -> CapabilityRecord {
        build(&Inputs {
            profile: Some("linux"),
            role_map_json: MAP,
            accel_tier: "gpu-vulkan",
            accel_envelope: "accel_class=workstation-gpu",
            lemonade_version: lemonade,
            backend_version: None,
            observed_at: T0,
            catalog_json: Some(CATALOG),
            affordances,
        })
    }

    #[test]
    fn media_present_is_listed_from_the_catalog() {
        let r = host_media(Some("9.1.2"), &["relay-media", "studio", "bogus"]);
        assert_eq!(r.media.image, vec!["SD-Turbo".to_string()]);
        assert_eq!(r.media.tts, vec!["kokoro-v1".to_string()]);
        assert_eq!(r.media.transcribe, vec!["Whisper-Base".to_string()]);
        assert_eq!(r.media.music, vec!["ACE-Step-Music".to_string()]);
        assert_eq!(r.media.affordances, vec!["relay-media", "studio"]);
        let c = &r.capabilities;
        assert!(c.image && c.tts && c.transcribe && c.music);
    }

    #[test]
    fn media_absent_is_not_listed() {
        // no Lemonade: nothing local, so no media model and no relay route
        let r = host_media(None, &["relay-media"]);
        assert_eq!(r.media, Media::default());
        assert!(!(r.capabilities.image || r.capabilities.tts));
        // a live Lemonade with no media model: relay-media is not named
        let r = host("linux", Some("1"));
        assert!(r.media.image.is_empty() && r.media.music.is_empty());
        assert!(!r.capabilities.image);
        let r = build(&Inputs {
            affordances: &["relay-media", "blender"],
            ..Inputs {
                profile: Some("linux"),
                role_map_json: MAP,
                accel_tier: "cpu",
                accel_envelope: "",
                lemonade_version: Some("1"),
                backend_version: None,
                observed_at: T0,
                catalog_json: None,
                affordances: &[],
            }
        });
        assert_eq!(r.media.affordances, vec!["blender"]);
    }

    #[test]
    fn role_map_media_roles_still_count() {
        let map = r#"{"profiles":{"p":{"roles":{"IMAGE":["img-a"],"CODE":["c"]}}}}"#;
        let r = build(&Inputs {
            profile: Some("p"),
            role_map_json: map,
            accel_tier: "cpu",
            accel_envelope: "",
            lemonade_version: Some("1"),
            backend_version: None,
            observed_at: T0,
            catalog_json: None,
            affordances: &[],
        });
        assert_eq!(r.media.image, vec!["img-a".to_string()]);
        assert!(r.capabilities.image);
    }

    #[test]
    fn forge_env_carries_a_record_and_nothing_else() {
        let rec = host_media(Some("9.1.2"), &["relay-media"]);
        let pretty = serde_json::to_string_pretty(&rec).unwrap();
        let v = forge_env_value(&pretty).expect("a record passes");
        assert!(!v.contains('\n'), "one env line");
        let back: CapabilityRecord = serde_json::from_str(&v).unwrap();
        assert_eq!(back, rec);
        assert_eq!(forge_env_value("{\"not\":\"a record\"}"), None);
        assert_eq!(forge_env_value("garbage"), None);
    }

    #[test]
    fn a_record_without_media_still_parses() {
        let mut v = serde_json::to_value(host("linux", Some("1"))).unwrap();
        v.as_object_mut().unwrap().remove("media");
        let r: CapabilityRecord = serde_json::from_value(v).unwrap();
        assert_eq!(r.media, Media::default());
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
            (
                "host-media.json",
                next_epoch(None, host_media(Some("9.1.2"), &["relay-media", "studio"])),
            ),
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
}
