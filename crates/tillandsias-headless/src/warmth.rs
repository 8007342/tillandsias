//! Order 2689-b2tf (context-metered-local-experts-router, row A3, Linux):
//! warmth, the state machine that keeps the profile's role models warm on the
//! Linux host. It extends [`crate::lemonade_role_preload`] (same role map,
//! same profile from [`crate::host_profile::host_side_profile`], same
//! loopback-only `HostAdmin` on `localhost:13305`); it does not replace it.
//!
//! Rules:
//! - Host mode only, behind the preload's flag: the tray is the single load
//!   owner.
//! - Every load is asked of [`crate::load_admission`] first (churn breaker,
//!   floor: the 780M rule). A `Busy` answer means no `/load` and no unload.
//! - Pressure (PSI) and on-battery only UNLOAD. While either holds, nothing is
//!   loaded, not even by the reconcile.
//! - Pins and eviction order are per profile in the role map (`pin`,
//!   `evict_order`); a profile without them gets the design's defaults (its
//!   EMBED models pinned; MUSIC, IMAGE, TTS, VISION, CODE, ROUTER) and the log
//!   says so. A pin holds only when `max_loaded >= 2`. A CODE model is
//!   evicted only after more than 10 minutes idle.
//! - Event-driven: forge_open, project_switch, PSI, power. The 15-minute
//!   reconcile is the only timer and is silent unless desired != actual.
//! - Never pulls; never loads a model outside the profile's role set; never
//!   unloads a model outside it either (someone else's model is not ours).
//! - Residency goes out as `warmth.*` events on its own stream (a log target
//!   and an in-process channel). Warmth never writes the CAP record: CAP stays
//!   static. Serving the stream is rows A2/A4.
//!
//! @trace order:2689-b2tf, order:2686-wvip, order:2609-kncz, order:2568-ghcn

use crate::lemonade_role_preload::{
    PreloadAdmin, PreloadSet, WarmthPolicy, load_body_with, parse_models,
};
use crate::load_admission::{Admission, Advice, Slot};
use crate::router_usage::{self, THRASH_WINDOW, Usage};
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// The only timer.
pub(crate) const RECONCILE_EVERY: Duration = Duration::from_secs(15 * 60);
/// A CODE model is evictable only after this long idle.
pub(crate) const CODE_IDLE: Duration = Duration::from_secs(10 * 60);
/// `some avg10` (percent) on /proc/pressure/memory at or above which warmth
/// unloads and holds.
/// unmeasured: 10.0 is a placeholder, not a calibration; no host has measured
/// memory PSI under a real swap-in. Measuring it on memo and macuahuitl is
/// order 2690-7wh8.
pub(crate) const PSI_THRESHOLD: f64 = 10.0;
/// The admission lane warmth asks under.
pub(crate) const LANE: &str = "warmth";
/// Exactly `1` lets the routers' reports choose between models of one
/// `evict_order` rank, and spares a model loaded within the thrash window.
pub(crate) const USAGE_FLAG: &str = "TILLANDSIAS_WARMTH_USAGE";

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Trigger {
    /// A forge opened for this project. A project other than the last one
    /// seen is handled as a project switch: a STAND-IN, since the tray emits no
    /// real project_switch signal yet (order 2690-azkk).
    ForgeOpen(String),
    ProjectSwitch(String),
    /// Memory PSI `some avg10`, in percent.
    Pressure(f64),
    Power {
        on_battery: bool,
    },
    Reconcile,
}

/// The numbers behind a usage-based eviction (2918-exrb).
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct UsageBasis {
    pub idle_s: f64,
    pub load_s: f64,
    pub k: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum WarmthEvent {
    Loaded {
        model: String,
        role: String,
        /// 2727-w6xp: how long the `/load` took, the cold-load cost a
        /// router.decision span reports as `cold_load_ms`.
        load_ms: u64,
    },
    Evicted {
        model: String,
        role: String,
        reason: &'static str,
        /// Set only when the routers' reports decided between equal ranks.
        usage: Option<UsageBasis>,
    },
    Refused {
        model: String,
        reason: String,
    },
    NoneLoadable {
        model: String,
        reason: String,
    },
}

impl WarmthEvent {
    pub(crate) fn name(&self) -> &'static str {
        match self {
            WarmthEvent::Loaded { .. } => "warmth.loaded",
            WarmthEvent::Evicted { .. } => "warmth.evicted",
            WarmthEvent::Refused { .. } => "warmth.refused",
            WarmthEvent::NoneLoadable { .. } => "warmth.none_loadable",
        }
    }
}

/// Where `warmth.*` events go. Never the CAP record.
pub(crate) trait WarmthSink {
    fn emit(&self, e: &WarmthEvent);
}

/// Production sink: the `warmth` log target plus an in-process channel that
/// A2/A4 can drain.
pub(crate) struct LogSink {
    tx: Mutex<std::sync::mpsc::Sender<WarmthEvent>>,
}

impl WarmthSink for LogSink {
    fn emit(&self, e: &WarmthEvent) {
        tracing::info!(target: "warmth", event = e.name(), detail = ?e, "warmth");
        if let Ok(tx) = self.tx.lock() {
            let _ = tx.send(e.clone());
        }
    }
}

/// Host signals read when a trigger arrives (never polled on a timer of
/// their own). Tests use a fake.
pub(crate) trait HostSignals {
    fn psi_some_avg10(&self) -> Option<f64>;
    fn on_battery(&self) -> bool;
}

/// What one trigger did. `logged` is true when warmth wrote anything.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(crate) struct Outcome {
    pub loaded: Vec<String>,
    pub evicted: Vec<String>,
    pub events: usize,
    pub logged: bool,
    /// (model, param_set) for each load admitted under a durable host
    /// tuning's `Some(id)` (2727-w6xp); empty when the role map's default ran.
    pub param_sets: Vec<(String, String)>,
}

/// 2727-w6xp (task C.4): a live durable HOST tuning, resolved to the
/// role-map model it applies to (the model whose default param_set is the
/// verdict's control).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct HostTuning {
    pub model: String,
    pub param_set: String,
}

/// 2737-a5zp: param_set field -> llama.cpp flag, in the order the args are
/// written (the lane's style); `kv_unified` is a switch. `model`, `backend`
/// and `ctx_size` are not args (`ctx_size` is its own /load field).
/// 2944-w9ms: `ngl` -> `-ngl <n>`; `mmproj_offload` 0 -> `--no-mmproj-offload`,
/// 1 -> nothing (llama.cpp's default), anything else refused.
const ARG_FLAGS: [(&str, &str); 11] = [
    ("b", "-b"),
    ("ub", "-ub"),
    ("ngl", "-ngl"),
    ("fa", "-fa"),
    ("ctk", "-ctk"),
    ("ctv", "-ctv"),
    ("np", "--parallel"),
    ("kv_unified", "--kv-unified"),
    ("n_cpu_moe", "--n-cpu-moe"),
    ("spec_type", "--spec-type"),
    ("mmproj_offload", "--no-mmproj-offload"),
];

fn param_set_refusal(code: &str, id: &str, why: &str, remedy: &str) -> String {
    format!("refused:warmth:{code}:{id}\n  why: {why}\n  remedy: {remedy}")
}

/// 2737-a5zp: the /load body for `model` under the pinned treatment `id`.
/// The declaration is VERIFIED, not trusted: it must exist in the profile's
/// `param_sets`, name `model`, re-derive to `id` under the param_set digest
/// rule (`tillandsias_metrics::param_set::id`), and hold only fields warmth
/// can express. Any refusal says why/remedy; the caller then loads the
/// role-map default.
pub(crate) fn treatment_load_body(
    sets: &serde_json::Map<String, serde_json::Value>,
    id: &str,
    model: &str,
    pinned: Option<bool>,
) -> Result<String, String> {
    let fields = sets.get(id).and_then(|f| f.as_object()).ok_or_else(|| {
        param_set_refusal(
            "unknown-param-set",
            id,
            &format!("the role map profile declares no param_set {id}, so its args are unknown"),
            "declare the treatment's fields under profiles.<profile>.param_sets keyed by its id (images/default/local-models-roles.json), or let the tuning expire",
        )
    })?;
    match tillandsias_metrics::param_set::id(fields) {
        Ok(d) if d == id => {}
        got => {
            return Err(param_set_refusal(
                "param-set-tampered",
                id,
                &format!(
                    "the declared fields re-derive to {}, not {id}; a declaration whose key is not the digest of its fields is not trusted",
                    got.unwrap_or_else(|e| e.to_string())
                ),
                "restore the fields the verdict was measured with, or re-key the entry and re-run the experiment; scripts/lua/check-lane-param-sets.lua names stale keys",
            ));
        }
    }
    if fields.get("model").and_then(|m| m.as_str()) != Some(model) {
        return Err(param_set_refusal(
            "param-set-model-mismatch",
            id,
            &format!("param_set {id} does not declare model {model}"),
            "pin a param_set declared for this model",
        ));
    }
    let mut args: Vec<String> = Vec::new();
    for k in fields.keys() {
        if k.starts_with('_') || matches!(k.as_str(), "model" | "backend" | "ctx_size") {
            continue;
        }
        if !ARG_FLAGS.iter().any(|(f, _)| f == k) {
            return Err(param_set_refusal(
                "param-set-unsupported-field",
                id,
                &format!("field `{k}` has no llama.cpp flag warmth can send"),
                "add the field to warmth's ARG_FLAGS (and check-lane-param-sets FLAGS) first",
            ));
        }
    }
    for (field, flag) in ARG_FLAGS {
        match fields.get(field) {
            None => {}
            Some(v) if field == "mmproj_offload" => match v.as_u64() {
                Some(0) => args.push(flag.to_string()),
                Some(1) => {}
                _ => {
                    return Err(param_set_refusal(
                        "param-set-bad-value",
                        id,
                        &format!("mmproj_offload is {v}, not 0 or 1"),
                        "declare mmproj_offload 0 (--no-mmproj-offload) or 1 (omitted)",
                    ));
                }
            },
            Some(_) if field == "kv_unified" => {
                if fields[field].as_u64() == Some(1) {
                    args.push(flag.to_string());
                }
            }
            Some(serde_json::Value::Number(n)) => {
                args.push(format!("{flag} {n}"));
            }
            Some(serde_json::Value::String(s)) => {
                args.push(format!("{flag} {s}"));
            }
            Some(_) => {}
        }
    }
    let mut v = serde_json::json!({ "model_name": model, "llamacpp_args": args.join(" ") });
    if let Some(c) = fields.get("ctx_size").and_then(|c| c.as_u64()) {
        v["ctx_size"] = serde_json::json!(c);
    }
    if let Some(p) = pinned {
        v["pinned"] = serde_json::Value::Bool(p);
    }
    Ok(v.to_string())
}

/// `param_set id -> model` from the profile's `param_sets` (order 2722-eyvg).
pub(crate) fn role_map_param_sets(
    json: &str,
    profile: &str,
) -> std::collections::BTreeMap<String, String> {
    serde_json::from_str::<serde_json::Value>(json)
        .ok()
        .and_then(|v| v.get("profiles")?.get(profile)?.get("param_sets").cloned())
        .and_then(|p| p.as_object().cloned())
        .into_iter()
        .flatten()
        .filter_map(|(id, f)| Some((id, f.get("model")?.as_str()?.to_string())))
        .collect()
}

/// The host layer of the durable store, if the loader admits it (verdict_id
/// present, not expired, verdict record unedited and `promote`, param_set its
/// treatment) and its verdict's control is a role-map default of this
/// profile. HOST scope only, and NO experiment arms: which session-randomised
/// arm a host-wide load should run is an open operator question, so warmth
/// never reads the experiments registry or `TILLANDSIAS_ROUTER_EXPERIMENTS`
/// (it does not call `pinned_param_sets`, which adds enabled arms).
pub(crate) fn host_tuning(
    store: &tillandsias_metrics::tuning_store::Store,
    defaults: &std::collections::BTreeMap<String, String>,
    now: chrono::DateTime<chrono::Utc>,
) -> Option<HostTuning> {
    use tillandsias_metrics::tuning_store::Layer;
    let t = store.load_layer(&Layer::Host, now).ok()?;
    let verdict = store.read_verdict(&t.verdict_id).ok()?;
    let control = verdict.get("control_param_set")?.as_str()?;
    let model = defaults.get(control)?.clone();
    Some(HostTuning {
        model,
        param_set: t.param_set,
    })
}

pub(crate) struct Warmth {
    set: PreloadSet,
    policy: WarmthPolicy,
    /// lemond's slot budget warmth keeps to (the profile's `max_resident`).
    max_loaded: usize,
    /// The host Lemonade takes `pinned` (version check) and `max_loaded >= 2`.
    pin_ok: bool,
    last_active: HashMap<String, Instant>,
    pressured: bool,
    on_battery: bool,
    last_project: Option<String>,
    /// The live durable host tuning (2727-w6xp), refreshed per trigger.
    host_tuning: Option<HostTuning>,
    /// What the routers reported, and the time now in UTC ms; `None` while
    /// [`USAGE_FLAG`] is off.
    usage: Option<(Usage, u64)>,
    /// When warmth loaded a model and how many seconds that took.
    loads: HashMap<String, (Instant, f64)>,
}

#[derive(Debug, Clone)]
struct Resident {
    name: String,
    kind: String,
    pool: String,
    busy: bool,
    pinned: bool,
}

/// Residents from `/health`. `downsizing` and `downsized` (Lemonade's
/// eviction engine shrinking an idle unpinned model) still count as resident;
/// `evicting` and `unloaded` do not.
fn residents(health: &str) -> Result<Vec<Resident>, String> {
    let v: serde_json::Value =
        serde_json::from_str(health).map_err(|e| format!("bad /health json: {e}"))?;
    let s = |m: &serde_json::Value, k: &str| {
        m.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string()
    };
    Ok(v.get("all_models_loaded")
        .and_then(|d| d.as_array())
        .ok_or("no all_models_loaded array in /health")?
        .iter()
        .filter(|m| {
            !matches!(
                m.get("status").and_then(|x| x.as_str()),
                Some("evicting" | "unloaded")
            )
        })
        .filter_map(|m| {
            let name = m.get("model_name")?.as_str()?.to_string();
            let kind = s(m, "type");
            let pool = match s(m, "slot_pool") {
                p if p.is_empty() => format!("standard/{kind}"),
                p => p,
            };
            let flag = |k: &str| m.get(k).and_then(|b| b.as_bool()).unwrap_or(false);
            Some(Resident {
                name,
                kind,
                pool,
                busy: flag("is_busy") || flag("is_streaming"),
                pinned: flag("pinned"),
            })
        })
        .collect())
}

impl Warmth {
    pub(crate) fn new(set: PreloadSet, policy: WarmthPolicy) -> Self {
        let max_loaded = set.max_resident;
        Self {
            set,
            policy,
            max_loaded,
            pin_ok: false,
            last_active: HashMap::new(),
            pressured: false,
            on_battery: false,
            last_project: None,
            host_tuning: None,
            usage: None,
            loads: HashMap::new(),
        }
    }

    pub(crate) fn set_usage(&mut self, u: Option<(Usage, u64)>) {
        self.usage = u;
    }

    pub(crate) fn set_host_tuning(&mut self, t: Option<HostTuning>) {
        self.host_tuning = t;
    }

    /// The param_set a load of `model` runs under a live host tuning.
    fn tuned_param_set(&self, model: &str) -> Option<String> {
        self.host_tuning
            .as_ref()
            .filter(|t| t.model == model)
            .map(|t| t.param_set.clone())
    }

    /// Pins for the param_set gate: the host tuning's set only.
    fn host_pins(&self) -> std::collections::BTreeSet<String> {
        self.host_tuning
            .iter()
            .map(|t| t.param_set.clone())
            .collect()
    }

    /// Pins that hold: none when `max_loaded < 2`.
    fn pins(&self) -> &[String] {
        if self.max_loaded >= 2 {
            &self.policy.pin
        } else {
            &[]
        }
    }

    fn roles_of(&self, model: &str) -> Vec<&str> {
        self.policy
            .roles
            .iter()
            .filter(|(_, m)| m == model)
            .map(|(r, _)| r.as_str())
            .collect()
    }

    fn in_role_set(&self, model: &str) -> bool {
        self.policy.role_set().iter().any(|m| m == model)
    }

    /// The role a model is named by in events: its earliest-evicted role, or
    /// its first role.
    fn role_label(&self, model: &str) -> String {
        let roles = self.roles_of(model);
        self.policy
            .evict_order
            .iter()
            .find(|r| roles.contains(&r.as_str()))
            .map(|r| r.to_string())
            .or_else(|| roles.first().map(|r| r.to_string()))
            .unwrap_or_else(|| "PIN".to_string())
    }

    /// Eviction rank: the smallest `evict_order` index of the model's roles;
    /// a model with no listed role goes after every listed one.
    fn rank(&self, model: &str) -> usize {
        let roles = self.roles_of(model);
        self.policy
            .evict_order
            .iter()
            .position(|r| roles.contains(&r.as_str()))
            .unwrap_or(self.policy.evict_order.len())
    }

    /// The next model to evict, or `None`. Pins (when they hold), models in
    /// `keep`, busy models, non-role models and CODE models idle for 10 min or
    /// less are never chosen.
    fn victim(&self, res: &[Resident], keep: &[String], now: Instant) -> Option<String> {
        self.evictable(res, keep, now)
            .min_by_key(|r| self.order(r, now))
            .map(|r| r.name.clone())
    }

    fn order(&self, r: &Resident, now: Instant) -> (usize, Instant) {
        (
            self.rank(&r.name),
            self.last_active.get(&r.name).copied().unwrap_or(now),
        )
    }

    /// [`Self::victim`] for a load that needs the slot. With the routers'
    /// reports, the rank still decides first; between models of one rank the
    /// one idle past its dwell longest goes, and a model loaded within the
    /// thrash window stays. Without them it is [`Self::victim`].
    fn room_victim(
        &self,
        res: &[Resident],
        keep: &[String],
        now: Instant,
    ) -> Option<(String, Option<UsageBasis>)> {
        let Some((usage, now_ms)) = &self.usage else {
            return self.victim(res, keep, now).map(|v| (v, None));
        };
        let open: Vec<&Resident> = self
            .evictable(res, keep, now)
            .filter(|r| {
                self.loads
                    .get(&r.name)
                    .is_none_or(|(at, _)| now.duration_since(*at) >= THRASH_WINDOW)
            })
            .collect();
        let timed: Vec<(&str, Option<f64>)> = open
            .iter()
            .map(|r| (r.name.as_str(), self.loads.get(&r.name).map(|(_, s)| *s)))
            .collect();
        // Warmth makes room by the slot, so any need above 0 asks the question.
        let advice = usage.unload_advice(*now_ms, 1, &timed);
        let advised = |name: &str| {
            advice.iter().enumerate().find_map(|(i, a)| match a {
                router_usage::Advice::Unload {
                    model,
                    idle_s,
                    load_s,
                    k,
                    ..
                } if model == name => Some((
                    i,
                    UsageBasis {
                        idle_s: *idle_s,
                        load_s: *load_s,
                        k: *k,
                    },
                )),
                _ => None,
            })
        };
        open.into_iter()
            .min_by_key(|r| {
                let (rank, active) = self.order(r, now);
                (rank, advised(&r.name).map_or(usize::MAX, |a| a.0), active)
            })
            .map(|r| (r.name.clone(), advised(&r.name).map(|a| a.1)))
    }

    fn evictable<'a>(
        &'a self,
        res: &'a [Resident],
        keep: &'a [String],
        now: Instant,
    ) -> impl Iterator<Item = &'a Resident> {
        res.iter()
            .filter(|r| !r.busy)
            .filter(move |r| self.in_role_set(&r.name))
            .filter(move |r| !self.pins().contains(&r.name))
            .filter(move |r| !keep.contains(&r.name))
            .filter(move |r| {
                !self.roles_of(&r.name).contains(&"CODE")
                    || self
                        .last_active
                        .get(&r.name)
                        .is_some_and(|t| now.duration_since(*t) > CODE_IDLE)
            })
    }

    /// The models warmth wants resident: the holding pins, then the
    /// profile's preload, only role-set members, at most `max_loaded`.
    fn desired(&self) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for id in self.pins().iter().chain(self.set.models.iter()) {
            if self.in_role_set(id) && !out.contains(id) {
                out.push(id.clone());
            }
        }
        out.truncate(self.max_loaded);
        out
    }

    /// Mark use: a busy model is active now; a model first seen is active now.
    fn touch(&mut self, res: &[Resident], now: Instant) {
        for r in res {
            if r.busy || !self.last_active.contains_key(&r.name) {
                self.last_active.insert(r.name.clone(), now);
            }
        }
        self.last_active
            .retain(|m, _| res.iter().any(|r| &r.name == m));
    }

    fn evict(
        &mut self,
        admin: &dyn PreloadAdmin,
        sink: &dyn WarmthSink,
        model: &str,
        (reason, usage): (&'static str, Option<UsageBasis>),
        out: &mut Outcome,
    ) -> bool {
        // Unpin right before our own unload (pinned:false via /load).
        if self.pin_ok
            && let Err(e) = admin.set_pinned(model, false)
        {
            tracing::debug!(target: "warmth", %model, %e, "warmth: unpin before unload failed");
        }
        let body = serde_json::json!({ "model_name": model }).to_string();
        match admin.unload(&body) {
            Ok(()) => {
                self.last_active.remove(model);
                out.evicted.push(model.to_string());
                emit(
                    sink,
                    out,
                    WarmthEvent::Evicted {
                        model: model.to_string(),
                        role: self.role_label(model),
                        reason,
                        usage,
                    },
                );
                true
            }
            Err(e) => {
                emit(
                    sink,
                    out,
                    WarmthEvent::Refused {
                        model: model.to_string(),
                        reason: format!("unload_failed: {e}"),
                    },
                );
                false
            }
        }
    }

    /// Handle one trigger. `signals` is read once per trigger.
    pub(crate) fn handle(
        &mut self,
        trigger: Trigger,
        admin: &dyn PreloadAdmin,
        admission: &Mutex<Admission>,
        signals: &dyn HostSignals,
        sink: &dyn WarmthSink,
        now: Instant,
    ) -> Outcome {
        let mut out = Outcome::default();
        let trigger = match trigger {
            Trigger::ForgeOpen(p) if self.last_project.as_ref().is_some_and(|l| *l != p) => {
                Trigger::ProjectSwitch(p)
            }
            t => t,
        };
        if let Trigger::ForgeOpen(p) | Trigger::ProjectSwitch(p) = &trigger {
            self.last_project = Some(p.clone());
        }
        // Signals: the trigger's own value wins; otherwise read now.
        self.pressured = match &trigger {
            Trigger::Pressure(avg10) => *avg10 >= PSI_THRESHOLD,
            _ => signals.psi_some_avg10().is_some_and(|a| a >= PSI_THRESHOLD),
        };
        self.on_battery = match &trigger {
            Trigger::Power { on_battery } => *on_battery,
            _ => signals.on_battery(),
        };
        let health = match admin
            .health_raw()
            .and_then(|h| residents(&h).map(|r| (h, r)))
        {
            Ok(h) => h,
            Err(e) => {
                if !matches!(trigger, Trigger::Reconcile) {
                    tracing::debug!(target: "warmth", %e, "warmth: Lemonade unreadable; nothing done");
                }
                return out;
            }
        };
        let (health_body, mut res) = health;
        self.pin_ok = self.max_loaded >= 2
            && crate::lemonade_role_preload::supports_pin(
                crate::lemonade_role_preload::health_version(&health_body).as_deref(),
            );
        self.touch(&res, now);

        match &trigger {
            // Unload-only triggers: never a load from here.
            Trigger::Pressure(_) if self.pressured => {
                if let Some(v) = self.victim(&res, &[], now) {
                    self.evict(admin, sink, &v, ("psi", None), &mut out);
                }
                return out;
            }
            Trigger::Power { on_battery: true } => {
                while let Some(v) = self.victim(&res, &[], now) {
                    if !self.evict(admin, sink, &v, ("on_battery", None), &mut out) {
                        break;
                    }
                    res.retain(|r| r.name != v);
                }
                return out;
            }
            Trigger::Pressure(_) | Trigger::Power { .. } => return out,
            _ => {}
        }
        if self.pressured || self.on_battery {
            // Held: nothing loads while the host is short of memory or power.
            return out;
        }
        // A resident pinned role that Lemonade reports unpinned is pinned
        // now (pinned:true on /load of a loaded model; nothing new loads).
        if self.pin_ok {
            let unpinned: Vec<String> = res
                .iter()
                .filter(|r| !r.pinned && self.pins().contains(&r.name))
                .map(|r| r.name.clone())
                .collect();
            for m in unpinned {
                out.logged = true;
                match admin.set_pinned(&m, true) {
                    Ok(()) => {
                        tracing::info!(target: "warmth", model = %m, "warmth: pinned a resident role")
                    }
                    Err(e) => emit(
                        sink,
                        &mut out,
                        WarmthEvent::Refused {
                            model: m,
                            reason: format!("pin_failed: {e}"),
                        },
                    ),
                }
            }
        }

        let (downloaded, pools) = match admin.models_raw().and_then(|b| parse_models(&b)) {
            Ok(m) => m,
            Err(_) => return out,
        };
        let reconcile = matches!(trigger, Trigger::Reconcile);
        // Non-role models named by the preload are refused, never loaded.
        for id in &self.set.models {
            if !self.in_role_set(id) && !reconcile {
                emit(
                    sink,
                    &mut out,
                    WarmthEvent::Refused {
                        model: id.clone(),
                        reason: "not_in_role_set".into(),
                    },
                );
            }
        }
        let desired = self.desired();
        let missing: Vec<String> = desired
            .iter()
            .filter(|d| !res.iter().any(|r| &r.name == *d))
            .filter(|d| {
                let dl = downloaded.contains(d);
                if !dl && !reconcile {
                    // Never pull.
                    out.events += 1;
                    sink.emit(&WarmthEvent::Refused {
                        model: (*d).clone(),
                        reason: "not_downloaded".into(),
                    });
                    out.logged = true;
                }
                dl
            })
            .cloned()
            .collect();
        if missing.is_empty() {
            return out;
        }
        if reconcile {
            tracing::info!(target: "warmth", ?missing, "warmth: reconcile found desired != actual");
            out.logged = true;
        }
        for id in missing {
            let victim = if res.len() >= self.max_loaded {
                match self.room_victim(&res, &desired, now) {
                    Some(v) => Some(v),
                    None => {
                        emit(
                            sink,
                            &mut out,
                            WarmthEvent::NoneLoadable {
                                model: id.clone(),
                                reason: "no evictable model under the profile's rules".into(),
                            },
                        );
                        break;
                    }
                }
            } else {
                None
            };
            let kind = pools
                .iter()
                .find(|(m, _)| *m == id)
                .map_or("llm", |(_, p)| p.as_str())
                .to_string();
            let pool = res
                .iter()
                .find(|r| r.kind == kind)
                .map(|r| r.pool.clone())
                .unwrap_or_else(|| format!("standard/{kind}"));
            let pool_max = crate::load_admission::pool_max(&health_body, &kind).unwrap_or(1);
            let slots: Vec<Slot> = res
                .iter()
                .map(|r| Slot {
                    name: r.name.clone(),
                    pool: r.pool.clone(),
                    busy: r.busy,
                })
                .collect();
            // 2727-w6xp (task C.4): through the param_set gate. A live
            // durable HOST tuning for this model goes in as `Some(id)` with
            // the host pin set; otherwise the role map's default (`None`),
            // which needs no pin, exactly as before.
            // 2737-a5zp: the body is built here, before the advice. A pinned
            // treatment whose declaration is unknown or does not re-derive is
            // refused (why/remedy) and the default runs as `None`.
            let pinned = (self.pin_ok && self.pins().contains(&id)).then_some(true);
            let (tuned, body) = match self.tuned_param_set(&id) {
                None => (None, load_body_with(&id, &self.set, pinned)),
                Some(ps) => match treatment_load_body(&self.policy.param_sets, &ps, &id, pinned) {
                    Ok(b) => (Some(ps), b),
                    Err(reason) => {
                        emit(
                            sink,
                            &mut out,
                            WarmthEvent::Refused {
                                model: id.clone(),
                                reason,
                            },
                        );
                        (None, load_body_with(&id, &self.set, pinned))
                    }
                },
            };
            let pins = self.host_pins();
            let advice = match admission
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .advise_param_set(
                    LANE,
                    &id,
                    tuned.as_deref(),
                    &pins,
                    &pool,
                    pool_max,
                    &slots,
                    now,
                ) {
                Ok(a) => a,
                Err(r) => {
                    emit(
                        sink,
                        &mut out,
                        WarmthEvent::Refused {
                            model: id.clone(),
                            reason: r.to_string(),
                        },
                    );
                    break;
                }
            };
            if let Advice::Busy {
                reason,
                retry_after,
            } = advice
            {
                emit(
                    sink,
                    &mut out,
                    WarmthEvent::Refused {
                        model: id.clone(),
                        reason: format!("{reason} (retry after {}s)", retry_after.as_secs()),
                    },
                );
                break;
            }
            if let Some((v, usage)) = victim {
                if !self.evict(admin, sink, &v, ("make_room", usage), &mut out) {
                    break;
                }
                res.retain(|r| r.name != v);
            }
            if !self.in_role_set(&id) {
                // Unreachable by construction (desired() filters); kept as
                // the last guard before a /load.
                break;
            }
            let started = Instant::now();
            match admin.load(&body) {
                Ok(()) => {
                    let load_ms = started.elapsed().as_millis() as u64;
                    out.loaded.push(id.clone());
                    if let Some(ps) = tuned {
                        out.param_sets.push((id.clone(), ps));
                    }
                    self.last_active.insert(id.clone(), now);
                    self.loads
                        .insert(id.clone(), (now, load_ms as f64 / 1000.0));
                    res.push(Resident {
                        name: id.clone(),
                        kind: kind.clone(),
                        pool,
                        busy: false,
                        pinned: pinned.is_some(),
                    });
                    emit(
                        sink,
                        &mut out,
                        WarmthEvent::Loaded {
                            role: self.role_label(&id),
                            model: id,
                            load_ms,
                        },
                    );
                }
                Err(e) => {
                    emit(
                        sink,
                        &mut out,
                        WarmthEvent::Refused {
                            model: id,
                            reason: if e.contains("slots_pinned_error") {
                                // 409: every loaded model of this type is
                                // pinned. Busy, not a crash.
                                "busy: slots_pinned_error".to_string()
                            } else {
                                format!("load_failed: {e}")
                            },
                        },
                    );
                    break;
                }
            }
        }
        out
    }
}

fn emit(sink: &dyn WarmthSink, out: &mut Outcome, e: WarmthEvent) {
    out.events += 1;
    out.logged = true;
    sink.emit(&e);
}

/// `some avg10=` from a /proc/pressure/* body.
pub(crate) fn parse_psi_some_avg10(body: &str) -> Option<f64> {
    body.lines()
        .find(|l| l.starts_with("some "))?
        .split_whitespace()
        .find_map(|f| f.strip_prefix("avg10="))?
        .parse()
        .ok()
}

/// On battery: a Mains supply exists, none is online, and a Battery exists.
/// A host with no Mains supply (a desktop) is never on battery.
pub(crate) fn on_battery_from(supplies: &[(String, String)]) -> bool {
    let mains: Vec<&(String, String)> = supplies.iter().filter(|(t, _)| t == "Mains").collect();
    !mains.is_empty()
        && mains.iter().all(|(_, online)| online.trim() != "1")
        && supplies.iter().any(|(t, _)| t == "Battery")
}

/// Production signals: /proc/pressure/memory and /sys/class/power_supply.
pub(crate) struct SysSignals;

impl HostSignals for SysSignals {
    fn psi_some_avg10(&self) -> Option<f64> {
        parse_psi_some_avg10(&std::fs::read_to_string("/proc/pressure/memory").ok()?)
    }
    fn on_battery(&self) -> bool {
        let Ok(dir) = std::fs::read_dir("/sys/class/power_supply") else {
            return false;
        };
        let supplies: Vec<(String, String)> = dir
            .flatten()
            .map(|e| {
                let p = e.path();
                let r = |f: &str| {
                    std::fs::read_to_string(p.join(f))
                        .unwrap_or_default()
                        .trim()
                        .to_string()
                };
                (r("type"), r("online"))
            })
            .collect();
        on_battery_from(&supplies)
    }
}

static TX: std::sync::OnceLock<Mutex<std::sync::mpsc::Sender<Trigger>>> =
    std::sync::OnceLock::new();

/// Tell warmth a forge opened for `project`. A no-op unless warmth runs.
#[cfg_attr(test, allow(dead_code))]
pub(crate) fn notify(t: Trigger) {
    if let Some(tx) = TX.get()
        && let Ok(tx) = tx.lock()
    {
        let _ = tx.send(t);
    }
}

/// What the routers reported up to now. On a Linux host the tray process
/// collects the reports and warmth runs in the headless service, so most come
/// from the digest the other process writes (as in 2956-3j9j).
fn reported_usage() -> (Usage, u64) {
    let mut usage = router_usage::book()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    for ev in crate::router_residency::collected_elsewhere() {
        usage.observe(&ev);
    }
    let now_ms = chrono::Utc::now().timestamp_millis().max(0) as u64;
    (usage, now_ms)
}

/// The tray's warmth loop (blocking; run on its own thread). Same gates as
/// the preload: the flag, then host mode.
#[cfg_attr(test, allow(dead_code))]
pub(crate) fn run_host() {
    use crate::lemonade_role_preload as rp;
    let flag = std::env::var(rp::FLAG).ok();
    if rp::gate(flag.as_deref(), crate::lemonade_host::current_host_mode).is_err() {
        return;
    }
    let profile = crate::host_profile::host_side_profile();
    let (set, policy) = match (
        rp::preload_set(rp::ROLE_MAP_JSON, &profile),
        rp::warmth_policy(rp::ROLE_MAP_JSON, &profile),
    ) {
        (Ok(s), Ok(p)) => (s, p),
        (Err(e), _) | (_, Err(e)) => {
            tracing::warn!(target: "warmth", %e, "warmth: role map unreadable; not started");
            return;
        }
    };
    if !policy.defaulted.is_empty() {
        tracing::info!(target: "warmth", %profile, defaulted = ?policy.defaulted,
            "warmth: profile has no pin/evict_order; using the design's defaults (EMBED pinned; MUSIC, IMAGE, TTS, VISION, CODE, ROUTER)");
    }
    let (tx, rx) = std::sync::mpsc::channel::<Trigger>();
    if TX.set(Mutex::new(tx.clone())).is_err() {
        return;
    }
    let (etx, _erx) = std::sync::mpsc::channel::<WarmthEvent>();
    let sink = LogSink {
        tx: Mutex::new(etx),
    };
    spawn_psi_watch(tx.clone());
    spawn_power_watch(tx);
    let admin = rp::HostAdmin::host_default().with_who("warmth");
    let mut w = Warmth::new(set, policy);
    let by_usage = std::env::var(USAGE_FLAG).is_ok_and(|v| v == "1");
    let defaults = role_map_param_sets(rp::ROLE_MAP_JSON, &profile);
    let store = crate::router_tunings::live_store_root()
        .and_then(|r| tillandsias_metrics::tuning_store::Store::open(&r).ok());
    loop {
        let t = match rx.recv_timeout(RECONCILE_EVERY) {
            Ok(t) => t,
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => Trigger::Reconcile,
            Err(_) => return,
        };
        // Re-read per trigger (event-driven; the reconcile is the only timer),
        // so an expired or edited host tuning stops pinning on the next one.
        w.set_host_tuning(
            store
                .as_ref()
                .and_then(|s| host_tuning(s, &defaults, chrono::Utc::now())),
        );
        w.set_usage(by_usage.then(reported_usage));
        w.handle(
            t,
            &admin,
            crate::load_admission::host(),
            &SysSignals,
            &sink,
            Instant::now(),
        );
    }
}

/// A PSI trigger on /proc/pressure/memory (150 ms stalled in 1 s): the
/// kernel wakes us; no polling timer.
fn spawn_psi_watch(tx: std::sync::mpsc::Sender<Trigger>) {
    let _ = std::thread::Builder::new()
        .name("warmth-psi".into())
        .spawn(move || {
            use std::io::Write;
            use std::os::fd::AsRawFd;
            let Ok(mut f) = std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open("/proc/pressure/memory")
            else {
                tracing::info!(target: "warmth", "warmth: no PSI trigger (no writable /proc/pressure/memory)");
                return;
            };
            if f.write_all(b"some 150000 1000000\0").is_err() {
                return;
            }
            loop {
                let mut pfd = libc::pollfd {
                    fd: f.as_raw_fd(),
                    events: libc::POLLPRI,
                    revents: 0,
                };
                // SAFETY: one valid pollfd for the life of the call.
                let n = unsafe { libc::poll(&mut pfd, 1, -1) };
                if n < 0 || pfd.revents & libc::POLLERR != 0 {
                    return;
                }
                let avg10 = SysSignals.psi_some_avg10().unwrap_or(PSI_THRESHOLD);
                if tx.send(Trigger::Pressure(avg10)).is_err() {
                    return;
                }
            }
        });
}

/// power_supply uevents on the kernel's netlink socket: no polling timer.
fn spawn_power_watch(tx: std::sync::mpsc::Sender<Trigger>) {
    let _ = std::thread::Builder::new()
        .name("warmth-power".into())
        .spawn(move || {
            // SAFETY: plain socket/bind/recv on a fd this thread owns.
            unsafe {
                let fd = libc::socket(
                    libc::AF_NETLINK,
                    libc::SOCK_DGRAM | libc::SOCK_CLOEXEC,
                    libc::NETLINK_KOBJECT_UEVENT,
                );
                if fd < 0 {
                    return;
                }
                let mut addr: libc::sockaddr_nl = std::mem::zeroed();
                addr.nl_family = libc::AF_NETLINK as u16;
                addr.nl_groups = 1;
                if libc::bind(
                    fd,
                    &addr as *const libc::sockaddr_nl as *const libc::sockaddr,
                    std::mem::size_of::<libc::sockaddr_nl>() as u32,
                ) < 0
                {
                    libc::close(fd);
                    return;
                }
                let mut buf = vec![0u8; 8192];
                let mut last = SysSignals.on_battery();
                loop {
                    let n = libc::recv(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len(), 0);
                    if n <= 0 {
                        libc::close(fd);
                        return;
                    }
                    let msg = &buf[..n as usize];
                    if !String::from_utf8_lossy(msg).contains("SUBSYSTEM=power_supply") {
                        continue;
                    }
                    let now = SysSignals.on_battery();
                    if now != last {
                        last = now;
                        if tx.send(Trigger::Power { on_battery: now }).is_err() {
                            libc::close(fd);
                            return;
                        }
                    }
                }
            }
        });
}

#[cfg(test)]
#[path = "warmth_tests.rs"]
mod tests;
