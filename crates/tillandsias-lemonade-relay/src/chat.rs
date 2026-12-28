//! ORDER 2683-g4e6: chat models are loaded by the host, bounded, and a fat
//! model serves one request at a time.
//!
//! Measured on doris 2026-12-07: a forge chat request for an unresident model
//! made Lemonade auto-load it with its default context (`--ctx-size 0`, the
//! model's full window). That load evicted the bounded role set, and
//! llama-server aborted twice (0xc0000409) while four OpenCode sub-agents hit
//! the 35B coder at once. The relay now owns both decisions, host-side, so
//! "forges never load" still holds:
//!   1. an unresident ROLE chat model is loaded HERE with the profile's ctx
//!      (none: Lemonade's saved per-model options) before forwarding; any
//!      other unresident model is refused (ruling (b)), never loaded; once, with concurrent first
//!      requests waiting on that one load; residency that cannot be read is a
//!      busy answer, never an unbounded auto-load;
//!   2. a model flagged fat takes one request in flight; a second one is a
//!      503 with Retry-After (`pool_busy:`), which opencode-router.mjs retries.

#[path = "gpu_job.rs"]
mod gpu_job;
pub use gpu_job::GpuJobPermit;

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use crate::embed::EmbedAdmin;
use crate::{LoadBusy, MAX_LANE_SLOTS, PER_LANE_CONCURRENCY};

/// What the host decided for chat models, from its role-map profile.
#[derive(Debug, Clone)]
pub struct ChatPolicy {
    /// The active profile's chat-role models: the ONLY models this guard may
    /// load. Ruling (b): the tray loads its role set; any other unresident
    /// model is a forge-triggered load, so it is refused, never loaded.
    pub roles: BTreeSet<String>,
    /// The profile's `chat_ctx_size`. `None` sends no ctx_size, so Lemonade's
    /// saved per-model options (recipe_options.json) apply untouched.
    pub ctx_size: Option<u32>,
    /// 2875-3w9v: a model's own ctx_size from its default (not `_treatment`)
    /// param_set, which overrides `ctx_size` for that model (linux-cuda:
    /// Qwen4-35B-A3B at 131072, Qwen3-4B at 32768).
    pub model_ctx: BTreeMap<String, u32>,
    /// Models that take one in-flight request (the profile's `fat` list).
    pub fat: BTreeSet<String>,
    /// Per-model llama.cpp server args from the profile (order 2708-mmnv), e.g.
    /// the 4B's `--parallel 4 --kv-unified`. A model without an entry loads
    /// with no `llamacpp_args`, so Lemonade's own options apply.
    pub llamacpp_args: BTreeMap<String, String>,
    /// The role-map profile this policy came from. The relay reports it in the
    /// forge's `/health` (`tillandsias_profile`), so the forge's router uses the
    /// same profile as the host's guard and preload, from one source.
    pub profile: Option<String>,
    /// Retry-After for a busy answer.
    pub retry_after_secs: u64,
    /// How long a request waits for the model's load before answering busy.
    pub load_wait: Duration,
}

impl ChatPolicy {
    /// A profile's policy with the default pacing (Retry-After 5 s, 110 s
    /// load wait). Nothing is hard-coded: roles, ctx and fat come from the
    /// caller's role-map profile.
    pub fn from_profile(
        roles: BTreeSet<String>,
        ctx_size: Option<u32>,
        fat: BTreeSet<String>,
    ) -> Self {
        Self {
            roles,
            ctx_size,
            model_ctx: BTreeMap::new(),
            fat,
            llamacpp_args: BTreeMap::new(),
            profile: None,
            retry_after_secs: 5,
            load_wait: Duration::from_secs(110),
        }
    }

    /// The ctx_size `model` is loaded with: its own, else the profile's.
    pub fn ctx_for(&self, model: &str) -> Option<u32> {
        self.model_ctx.get(model).copied().or(self.ctx_size)
    }

    /// How many answers one lane may have in flight on `model` (2753-q6mt,
    /// amending 2456-lrly's "2 per lane"): two, unless the role map's
    /// `llamacpp_args` declare more slots (`--parallel` / `-np`), then that
    /// many, never past [`MAX_LANE_SLOTS`]. A fat model has one.
    pub fn slots(&self, model: &str) -> u32 {
        if self.fat.contains(model) {
            return 1;
        }
        self.llamacpp_args
            .get(model)
            .and_then(|a| declared_np(a))
            .unwrap_or(0)
            .clamp(PER_LANE_CONCURRENCY, MAX_LANE_SLOTS)
    }
}

/// The `--parallel N`, `--parallel=N` or `-np N` in a llama-server arg string.
fn declared_np(args: &str) -> Option<u32> {
    let mut words = args.split([' ', '=']).filter(|w| !w.is_empty());
    words.find(|w| matches!(*w, "--parallel" | "-np"))?;
    words.next()?.parse().ok()
}

/// The `/api/v1/load` body for a chat model. Without a profile ctx the body
/// names the model only, so Lemonade's saved per-model options win.
pub fn chat_load_body(model: &str, ctx_size: Option<u32>) -> String {
    chat_load_body_with_args(model, ctx_size, None)
}

/// [`chat_load_body`] plus the model's profile `llamacpp_args` (order
/// 2708-mmnv). Never `save_options`: the args live in the role map, not in
/// Lemonade's saved recipe options.
pub fn chat_load_body_with_args(model: &str, ctx_size: Option<u32>, args: Option<&str>) -> String {
    let mut v = serde_json::json!({ "model_name": model });
    if let Some(ctx) = ctx_size {
        v["ctx_size"] = ctx.into();
    }
    if let Some(a) = args {
        v["llamacpp_args"] = a.into();
    }
    v.to_string()
}

/// Why a chat request was not admitted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AdmitError {
    /// Try again: a 503 with Retry-After.
    Busy(LoadBusy),
    /// Retrying will not help (an unresident non-role model): a named 403,
    /// `refused:lemonade-relay:<reason>`, and no load.
    Refused { name: &'static str, model: String },
}

pub struct ChatGuard {
    admin: Arc<dyn EmbedAdmin>,
    policy: ChatPolicy,
    room: Option<Arc<dyn RoomCheck>>,
    inflight: Arc<Mutex<HashMap<String, usize>>>,
    loading: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
    /// Told each time a request ends (2918-ciqi).
    turn_ended: Arc<tokio::sync::Notify>,
    gpu_jobs: Option<Arc<gpu_job::GpuJobs>>,
}

/// Held while a request to `model` is in flight; releases the slot on drop.
pub struct ChatPermit {
    model: String,
    inflight: Arc<Mutex<HashMap<String, usize>>>,
    ended: Arc<tokio::sync::Notify>,
}

impl Drop for ChatPermit {
    fn drop(&mut self) {
        let mut m = self.inflight.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(n) = m.get_mut(&self.model) {
            *n = n.saturating_sub(1);
        }
        self.ended.notify_waiters();
    }
}

impl ChatGuard {
    pub fn new(admin: Arc<dyn EmbedAdmin>, policy: ChatPolicy) -> Self {
        Self {
            admin,
            policy,
            room: None,
            inflight: Arc::new(Mutex::new(HashMap::new())),
            loading: Mutex::new(HashMap::new()),
            turn_ended: Arc::default(),
            gpu_jobs: None,
        }
    }

    /// ORDER 2848-iybw: refuse a load that does not fit the RAM measured now.
    pub fn with_room_check(mut self, room: Arc<dyn RoomCheck>) -> Self {
        self.room = Some(room);
        self
    }

    /// The host's residency pick for /health (home model, budget MiB).
    pub fn residency(&self) -> Option<(Option<String>, u64)> {
        self.room.as_ref().and_then(|r| r.report())
    }

    /// The role-map profile the host runs (see [`ChatPolicy::profile`]).
    pub fn profile(&self) -> Option<&str> {
        self.policy.profile.as_deref()
    }

    /// [`ChatPolicy::slots`] for this guard's policy.
    pub fn slots(&self, model: &str) -> u32 {
        self.policy.slots(model)
    }

    /// The models this host's profile lets the relay load, comma-joined.
    fn role_list(&self, except: &str) -> String {
        let v: Vec<&str> = self
            .policy
            .roles
            .iter()
            .map(String::as_str)
            .filter(|m| *m != except)
            .collect();
        if v.is_empty() {
            "none (no role map for this host)".into()
        } else {
            v.join(", ")
        }
    }

    /// What an agent that met an [`AdmitError::Refused`] can do next: the
    /// models it may name instead, which are resident now, and the router.
    pub async fn refusal_hint(&self, name: &str, model: &str) -> String {
        let profile = self.policy.profile.as_deref().unwrap_or("unnamed");
        let resident = match self.admin.loaded_models().await {
            Ok(l) if !l.is_empty() => l.join(", "),
            Ok(_) => "none".into(),
            Err(_) => "unknown".into(),
        };
        match name {
            "not-a-role" => format!(
                "{model} is downloaded in Lemonade but is not a role model of this host's profile '{profile}', so the relay will not load it. Name one of: {}. Resident now: {resident}. Or send model=auto to the forge router (http://localhost:13306/v1) and it picks a role model.",
                self.role_list(model)
            ),
            "not-resident" => format!(
                "a delegated call never loads a model; {model} is not loaded. Resident now: {resident}. Delegate to a resident model, or make a normal (non-delegated) request so the relay loads a role model of profile '{profile}': {}.",
                self.role_list("")
            ),
            _ => format!("profile '{profile}'; role models: {}", self.role_list("")),
        }
    }

    fn busy(&self, reason: String) -> LoadBusy {
        LoadBusy {
            reason,
            retry_after_secs: self.policy.retry_after_secs.max(1),
        }
    }

    /// Admit one request for `model`: the in-flight cap first (cheap, no I/O),
    /// then residency, loading bounded when absent.
    pub async fn admit(&self, model: &str) -> Result<ChatPermit, AdmitError> {
        let permit = self.take_slot(model)?;
        self.ensure_resident(model).await?;
        Ok(permit)
    }

    /// Admit one DELEGATED request (order 2700-jake, B-W2): the same in-flight
    /// cap, but residency is only read, never established. An unresident model
    /// is `not-resident` (a 403, no load issued, role or not): a delegated call
    /// never loads on demand, implicitly or otherwise.
    pub async fn admit_resident_only(&self, model: &str) -> Result<ChatPermit, AdmitError> {
        let permit = self.take_slot(model)?;
        if !self.resident(model).await.map_err(AdmitError::Busy)? {
            return Err(AdmitError::Refused {
                name: "not-resident",
                model: model.to_string(),
            });
        }
        Ok(permit)
    }

    fn take_slot(&self, model: &str) -> Result<ChatPermit, AdmitError> {
        // Read and counted under one lock: a job that displaces the model now
        // either sees this turn or turns it away (2918-ciqi).
        let mut m = self.inflight.lock().unwrap_or_else(|e| e.into_inner());
        if self
            .gpu_jobs
            .as_ref()
            .is_some_and(|j| j.is_displaced(model))
        {
            return Err(AdmitError::Busy(
                self.busy(format!("pool_busy:displaced-by-gpu-job:{model}")),
            ));
        }
        let n = m.entry(model.to_string()).or_insert(0);
        if self.policy.fat.contains(model) && *n >= 1 {
            return Err(AdmitError::Busy(
                self.busy(format!("pool_busy:inflight:{model}")),
            ));
        }
        *n += 1;
        Ok(ChatPermit {
            model: model.to_string(),
            inflight: self.inflight.clone(),
            ended: self.turn_ended.clone(),
        })
    }

    async fn ensure_resident(&self, model: &str) -> Result<(), AdmitError> {
        if self.resident(model).await.map_err(AdmitError::Busy)? {
            return Ok(());
        }
        if !self.policy.roles.contains(model) {
            return Err(AdmitError::Refused {
                name: "not-a-role",
                model: model.to_string(),
            });
        }
        let lock = {
            let mut l = self.loading.lock().unwrap_or_else(|e| e.into_inner());
            l.entry(model.to_string()).or_default().clone()
        };
        let wait = self.policy.load_wait;
        let r = tokio::time::timeout(wait, async {
            let _one = lock.lock().await;
            // A concurrent first request may have loaded it while we waited.
            if self.resident(model).await? {
                return Ok(());
            }
            if let Some(room) = self.room.as_ref()
                && room.fits(model) == Some(false)
            {
                return Err(self.busy(format!("pool_busy:low-memory:{model}")));
            }
            tracing::info!(%model, ctx = ?self.policy.ctx_for(model), "lemonade relay: preloading a role chat model");
            self.admin
                .load(chat_load_body_with_args(
                    model,
                    self.policy.ctx_for(model),
                    self.policy.llamacpp_args.get(model).map(String::as_str),
                ))
                .await
                .map_err(|e| {
                    self.busy(format!(
                        "load_floor:preload-failed:{model}: {e}; Lemonade could not load it on this host (usually not enough free memory, or its backend is unavailable); retrying the same model will likely fail again; name another role model instead: {}",
                        self.role_list(model)
                    ))
                })
        })
        .await;
        match r {
            Ok(r) => r.map_err(AdmitError::Busy),
            Err(_) => Err(AdmitError::Busy(
                self.busy(format!("load_floor:preloading:{model}")),
            )),
        }
    }

    async fn resident(&self, model: &str) -> Result<bool, LoadBusy> {
        match self.admin.loaded_models().await {
            Ok(l) => Ok(l.iter().any(|m| m == model)),
            Err(e) => Err(self.busy(format!("load_floor:residency-unknown: {e}"))),
        }
    }
}

/// A role-map profile's `llamacpp_args`: the llama.cpp arguments each model is
/// loaded with (2708-mmnv). Every host's loads read them here (2963-qydd).
pub fn profile_llamacpp_args(profile: &serde_json::Value) -> BTreeMap<String, String> {
    profile
        .get("llamacpp_args")
        .and_then(|m| m.as_object())
        .into_iter()
        .flatten()
        .filter_map(|(model, args)| Some((model.clone(), args.as_str()?.to_string())))
        .collect()
}

/// The chat guard's policy from one role-map profile (order 2683-g4e6), shared by
/// every host relay (Linux headless, the macOS tray, order 2714-v64k): roles = its
/// `preload` plus every model its `roles` lists; ctx = its `chat_ctx_size` (None if
/// absent), overridden per model by a default param_set's ctx_size (2875-3w9v); fat = its `fat` list (empty if absent). An unreadable map or a missing
/// profile gives an empty role set, so the guard loads nothing (resident models are
/// still served). Returns the policy and a note on where it came from.
pub fn chat_policy_from(role_map: &str, profile: &str) -> (ChatPolicy, String) {
    let strings = |v: Option<&serde_json::Value>| -> BTreeSet<String> {
        v.and_then(|a| a.as_array())
            .into_iter()
            .flatten()
            .filter_map(|m| m.as_str().map(str::to_string))
            .collect()
    };
    let map = serde_json::from_str::<serde_json::Value>(role_map).ok();
    let Some(p) = map
        .as_ref()
        .and_then(|v| v.pointer(&format!("/profiles/{profile}")))
    else {
        return (
            ChatPolicy::from_profile(BTreeSet::new(), None, BTreeSet::new()),
            format!("no role map profile {profile}: no roles, nothing is loaded"),
        );
    };
    let mut roles = strings(p.get("preload"));
    if let Some(r) = p.get("roles").and_then(|r| r.as_object()) {
        for list in r.values() {
            roles.extend(strings(Some(list)));
        }
    }
    let ctx = p
        .get("chat_ctx_size")
        .and_then(|c| c.as_u64())
        .and_then(|n| u32::try_from(n).ok());
    let fat = strings(p.get("fat"));
    let mut policy = ChatPolicy::from_profile(roles, ctx, fat);
    policy.llamacpp_args = profile_llamacpp_args(p);
    // 2875-3w9v: per-model ctx from each default param_set.
    for f in p
        .get("param_sets")
        .and_then(|s| s.as_object())
        .into_iter()
        .flat_map(|s| s.values())
    {
        if f.get("_treatment").and_then(|t| t.as_bool()) == Some(true) {
            continue;
        }
        let model = f.get("model").and_then(|m| m.as_str());
        let c = f
            .get("ctx_size")
            .and_then(|c| c.as_u64())
            .filter(|c| *c > 0)
            .and_then(|n| u32::try_from(n).ok());
        if let (Some(m), Some(c)) = (model, c) {
            policy.model_ctx.insert(m.to_string(), c);
        }
    }
    (policy, format!("role map profile {profile}"))
}

/// ORDER 2848-iybw: the host's view of RAM for a chat load. `fits` is None
/// when the host cannot say (no measurement, uncosted model): the load goes
/// ahead as before. `report` is projected into the relay's `/health`.
pub trait RoomCheck: Send + Sync {
    fn fits(&self, model: &str) -> Option<bool>;
    fn report(&self) -> Option<(Option<String>, u64)>;
}
