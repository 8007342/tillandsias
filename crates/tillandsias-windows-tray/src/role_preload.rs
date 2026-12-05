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
}

/// A profile's preload list and residency bound. A missing bound is an error.
pub fn preload_set(json: &str, profile: &str) -> Result<PreloadSet, String> {
    let _ = (json, profile);
    Err("unimplemented".into())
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

/// The `/api/v1/load` body: an embedding model keeps its pinned args.
fn load_body(id: &str) -> String {
    if id == EMBED_DEFAULT_MODEL || EMBED_FALLBACK_ORDER.contains(&id) {
        embed_load_body(id)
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
    let _ = (enabled, admin, set, backoff, sleep, load_body("x"));
    RolePreload::Unavailable("unimplemented".into())
}

/// The tray's run against host Lemonade: the windows profile, default
/// pacing, a load-sized timeout. Result to tray.log.
pub async fn tray_preload_roles() -> RolePreload {
    let enabled = role_preload_enabled();
    let set = match preload_set(ROLE_MAP_JSON, "windows") {
        Ok(s) => s,
        Err(e) => {
            tracing::warn!(%e, "lemonade role preload: role map unreadable; nothing loaded");
            return RolePreload::Unavailable(e);
        }
    };
    let mut admin = crate::lemonade_models::HttpAdmin::tray_default();
    admin.timeout = Duration::from_secs(180);
    let sleep: Sleeper = Box::new(|d| Box::pin(tokio::time::sleep(d)));
    let got = preload_roles(enabled, &admin, &set, &Backoff::default(), &sleep).await;
    tracing::info!(result = ?got, "lemonade role preload");
    got
}

#[cfg(test)]
#[path = "role_preload_tests.rs"]
mod tests;
