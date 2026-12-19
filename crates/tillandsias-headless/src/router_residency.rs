//! 2778-zczq: the host-side Local Router's residency, one router for the main
//! lane and Local Experts (FORGE-ROUTER-7, ZC-2; binding order 2773-wubi).
//!
//! @trace order:2778-zczq, order:2773-wubi, order:2778-ui63, spec:inference-policy-router
//!
//! Every load is tagged with a [`Lane`]. The rules:
//!
//! - an Experts load that does not fit in the room left is refused with a
//!   typed reason; `would-evict-main` when the room is held by the main lane,
//!   `does-not-fit` otherwise. The caller falls to the next rung, ending at
//!   excerpts ([`Residency::admit_experts_ladder`]). Nothing is ever unloaded
//!   for an Experts load.
//! - a main load may unload Experts models to make room, never the reverse.
//! - a resident model of unknown lane counts as main: never displaced.
//! - fit is decided from the plan's numbers (`Plan.budget`, each placement's
//!   `resident_mib`), not from a live probe: the plan is the measurement.
//!
//! [`Residency::apply_plan`] executes `Plan.actions` in order through the same
//! admission path. [`Residency::status`] reports per-lane residents and the
//! last refusal; `gpu.status` carries it as `residency`.
//!
//! Pulls (2778-dy4p): there are none. [`ModelBackend`] has no pull and never
//! gets one; a model the plan would use and that is not on disk is carried in
//! the book as `needs_download` (with its size) and reported by
//! [`Residency::status`], and the download stays the operator's decision.
//! Models excluded by licence are reported the same way. Device-speed
//! placement (2778-47r5) is not here.

use std::collections::BTreeMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use tillandsias_core::experts_rungs::{
    Action, Excluded, Lane, Measurement, NeedsDownload, Plan, Reason, Rung,
};

/// The engine calls the router makes. The production engine is the host's
/// inference engine; tests use a recording fake.
pub trait ModelBackend: Send + Sync {
    fn load(&self, model: &str, device: &str, ctx: u64, parallel: u64) -> Result<(), String>;
    fn unload(&self, model: &str) -> Result<(), String>;
}

/// A lane-tagged load request. `resident_mib` is the plan's estimate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoadRequest {
    pub model: String,
    pub lane: Lane,
    pub device: String,
    pub ctx: u64,
    pub parallel: u64,
    pub resident_mib: u64,
}

/// Why the router refused a load or unload. Each says why and what would make
/// it not a refusal ([`Refusal::remedy`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum RefusalReason {
    /// An Experts load would need room the main lane (or an unknown-lane
    /// model) holds.
    WouldEvictMain,
    /// The model does not fit even with every evictable model gone.
    DoesNotFit,
    /// An `unload-experts` action named a model that is main or unknown lane.
    NotExpertsLane,
    /// The plan named a load the plan itself does not place.
    NotInPlan,
    /// The engine refused the load or unload.
    EngineRefused,
}

impl RefusalReason {
    pub fn token(self) -> &'static str {
        match self {
            RefusalReason::WouldEvictMain => "would-evict-main",
            RefusalReason::DoesNotFit => "does-not-fit",
            RefusalReason::NotExpertsLane => "not-experts-lane",
            RefusalReason::NotInPlan => "not-in-plan",
            RefusalReason::EngineRefused => "engine-refused",
        }
    }

    /// The ZC-4 rung reason a skipped rung carries, where one applies.
    pub fn rung_reason(self) -> Reason {
        match self {
            RefusalReason::WouldEvictMain => Reason::WouldEvictMain,
            RefusalReason::EngineRefused => Reason::EngineMissing,
            _ => Reason::DoesNotFit,
        }
    }

    pub fn remedy(self) -> &'static str {
        match self {
            RefusalReason::WouldEvictMain => {
                "the main model keeps its memory; a smaller Experts rung or the excerpts stage answers. Unloading the main model, or a host with more memory, frees room"
            }
            RefusalReason::DoesNotFit => {
                "pick a smaller model or context; the plan re-derives when memory changes"
            }
            RefusalReason::NotExpertsLane => {
                "only Experts models are unloaded by the router; the main lane's model stays"
            }
            RefusalReason::NotInPlan => "re-derive the plan so the load has a placement",
            RefusalReason::EngineRefused => {
                "the engine's error is in detail; gpu.status lists what holds the device"
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct Refusal {
    pub model: String,
    pub lane: Lane,
    pub reason: RefusalReason,
    pub detail: String,
}

impl Refusal {
    pub fn to_json(&self) -> serde_json::Value {
        serde_json::json!({
            "model": self.model,
            "lane": self.lane,
            "reason": self.reason.token(),
            "why": self.detail,
            "remedy": self.reason.remedy(),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResidentModel {
    pub model: String,
    pub lane: Lane,
    pub resident_mib: u64,
}

impl ResidentModel {
    /// Unknown-lane residents count as main: never displaced.
    fn is_main(&self) -> bool {
        self.lane != Lane::Experts
    }
}

/// What an admission did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Admitted {
    AlreadyResident,
    /// Loaded, after unloading these Experts models (empty when it fitted).
    Loaded {
        unloaded: Vec<String>,
    },
    Unloaded,
}

/// The outcome of [`Residency::admit_experts_ladder`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LadderOutcome {
    pub rung: Rung,
    pub skipped: Vec<(Rung, Reason)>,
}

/// 2918-gnyp: a router tells its queue depth only when a turn finishes, so an
/// older report than this says nothing about the line now.
const QUEUE_REPORT_MAX_AGE: Duration = Duration::from_secs(15 * 60);
/// Reports kept, over all forges and models; the oldest goes first.
const QUEUE_REPORTS_KEPT: usize = 32;
/// Models `gpu.status` lists; `waiting` sums them all.
const QUEUE_MODELS_LISTED: usize = 8;

/// The router's residency book: what is resident on which lane, and the room
/// left for new loads in MiB.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Residency {
    pub room_mib: u64,
    pub residents: Vec<ResidentModel>,
    pub last_refusal: Option<Refusal>,
    /// 2778-dy4p: what the plan would download, with sizes. Never pulled.
    pub needs_download: Vec<NeedsDownload>,
    /// 2778-dy4p: catalog models excluded by licence; never candidates.
    pub excluded: Vec<Excluded>,
    /// 2918-gnyp: (router session, model) to the turns it last said were
    /// waiting for that model, and when.
    pub queues: BTreeMap<(String, String), (u64, Instant)>,
}

impl Residency {
    /// The book a plan describes: residents from the measurement it was
    /// derived from, room from `Plan.budget.ram_budget_mib` (available RAM
    /// after the reservation and the swap floor; residents already counted).
    pub fn from_plan(measurement: &Measurement, plan: &Plan) -> Self {
        Residency {
            room_mib: plan.budget.ram_budget_mib,
            residents: measurement
                .loaded
                .iter()
                .map(|m| ResidentModel {
                    model: m.id.clone(),
                    lane: m.lane,
                    resident_mib: m.resident_mib,
                })
                .collect(),
            last_refusal: None,
            needs_download: plan.needs_download.clone(),
            excluded: plan.excluded.clone(),
            queues: BTreeMap::new(),
        }
    }

    fn mib(&self, main: bool) -> u64 {
        self.residents
            .iter()
            .filter(|r| r.is_main() == main)
            .map(|r| r.resident_mib)
            .sum()
    }

    fn refuse(
        &mut self,
        req_model: &str,
        lane: Lane,
        reason: RefusalReason,
        detail: String,
    ) -> Refusal {
        let r = Refusal {
            model: req_model.to_string(),
            lane,
            reason,
            detail,
        };
        tracing::info!(
            model = %r.model,
            lane = ?lane,
            reason = reason.token(),
            "2778-zczq: router refused"
        );
        self.last_refusal = Some(r.clone());
        r
    }

    /// Admit one lane-tagged load. Experts never displace anything; main may
    /// unload Experts models, largest first, when that makes it fit.
    pub fn admit(
        &mut self,
        req: &LoadRequest,
        backend: &dyn ModelBackend,
    ) -> Result<Admitted, Refusal> {
        if self.residents.iter().any(|r| r.model == req.model) {
            return Ok(Admitted::AlreadyResident);
        }
        let need = req.resident_mib;
        let mut unloaded = Vec::new();
        if need > self.room_mib {
            match req.lane {
                Lane::Experts => {
                    let main = self.mib(true);
                    let (reason, detail) = if main > 0
                        && need <= self.room_mib + main + self.mib(false)
                    {
                        (
                            RefusalReason::WouldEvictMain,
                            format!(
                                "{} needs {need} MiB, {} MiB is free and the main lane holds {main} MiB",
                                req.model, self.room_mib
                            ),
                        )
                    } else {
                        (
                            RefusalReason::DoesNotFit,
                            format!(
                                "{} needs {need} MiB, {} MiB is free",
                                req.model, self.room_mib
                            ),
                        )
                    };
                    return Err(self.refuse(&req.model, req.lane, reason, detail));
                }
                // Main and unknown: Experts give way, if that is enough.
                _ => {
                    let experts = self.mib(false);
                    if need > self.room_mib + experts {
                        let detail = format!(
                            "{} needs {need} MiB, {} MiB is free and Experts hold {experts} MiB",
                            req.model, self.room_mib
                        );
                        return Err(self.refuse(
                            &req.model,
                            req.lane,
                            RefusalReason::DoesNotFit,
                            detail,
                        ));
                    }
                    let mut victims: Vec<ResidentModel> = self
                        .residents
                        .iter()
                        .filter(|r| !r.is_main())
                        .cloned()
                        .collect();
                    victims.sort_by_key(|r| std::cmp::Reverse(r.resident_mib));
                    for v in victims {
                        if need <= self.room_mib {
                            break;
                        }
                        self.unload_resident(&v.model, req.lane, backend)?;
                        unloaded.push(v.model);
                    }
                }
            }
        }
        if let Err(e) = backend.load(&req.model, &req.device, req.ctx, req.parallel) {
            return Err(self.refuse(&req.model, req.lane, RefusalReason::EngineRefused, e));
        }
        self.room_mib -= need;
        self.residents.push(ResidentModel {
            model: req.model.clone(),
            lane: req.lane,
            resident_mib: need,
        });
        Ok(Admitted::Loaded { unloaded })
    }

    fn unload_resident(
        &mut self,
        model: &str,
        lane: Lane,
        backend: &dyn ModelBackend,
    ) -> Result<(), Refusal> {
        if let Err(e) = backend.unload(model) {
            return Err(self.refuse(model, lane, RefusalReason::EngineRefused, e));
        }
        if let Some(i) = self.residents.iter().position(|r| r.model == model) {
            let r = self.residents.remove(i);
            self.room_mib += r.resident_mib;
        }
        Ok(())
    }

    /// Unload an Experts model. A main or unknown-lane model is refused.
    pub fn unload_experts(
        &mut self,
        model: &str,
        backend: &dyn ModelBackend,
    ) -> Result<Admitted, Refusal> {
        match self.residents.iter().find(|r| r.model == model) {
            None => Ok(Admitted::Unloaded),
            Some(r) if r.is_main() => {
                let lane = r.lane;
                Err(self.refuse(
                    model,
                    lane,
                    RefusalReason::NotExpertsLane,
                    format!("{model} is on the {lane:?} lane"),
                ))
            }
            Some(_) => self
                .unload_resident(model, Lane::Experts, backend)
                .map(|_| Admitted::Unloaded),
        }
    }

    // The Experts stage (expert-serve's escalation) is its caller; until that
    // is wired through the host side, only the tests call it.
    #[cfg_attr(not(test), allow(dead_code))]
    /// Try the Experts rungs in order; the first admitted answers. A refused
    /// rung is skipped with its ZC-4 reason, and the ladder ends at excerpts,
    /// which needs no model.
    pub fn admit_experts_ladder(
        &mut self,
        rungs: &[(Rung, LoadRequest)],
        backend: &dyn ModelBackend,
    ) -> LadderOutcome {
        let mut skipped = Vec::new();
        for (rung, req) in rungs {
            let req = LoadRequest {
                lane: Lane::Experts,
                ..req.clone()
            };
            match self.admit(&req, backend) {
                Ok(_) => {
                    return LadderOutcome {
                        rung: *rung,
                        skipped,
                    };
                }
                Err(r) => skipped.push((*rung, r.reason.rung_reason())),
            }
        }
        LadderOutcome {
            rung: Rung::Excerpts,
            skipped,
        }
    }

    /// Execute `plan.actions` in order through the admission path. Each load
    /// takes its lane and size from the plan's placement (`main` is the main
    /// lane; the embedder and explainer are Experts). Stops at nothing: every
    /// action is tried and its outcome returned in order.
    pub fn apply_plan(
        &mut self,
        plan: &Plan,
        backend: &dyn ModelBackend,
    ) -> Vec<Result<Admitted, Refusal>> {
        plan.actions
            .iter()
            .map(|a| match a {
                Action::UnloadExperts { model } => self.unload_experts(model, backend),
                Action::Load {
                    model,
                    device,
                    ctx,
                    parallel,
                } => {
                    let placed = [
                        (&plan.main, Lane::Main),
                        (&plan.embedder, Lane::Experts),
                        (&plan.explainer, Lane::Experts),
                    ]
                    .into_iter()
                    .find_map(|(p, lane)| {
                        p.as_ref()
                            .filter(|p| &p.model == model)
                            .map(|p| (lane, p.resident_mib))
                    });
                    match placed {
                        Some((lane, resident_mib)) => self.admit(
                            &LoadRequest {
                                model: model.clone(),
                                lane,
                                device: device.clone(),
                                ctx: *ctx,
                                parallel: *parallel,
                                resident_mib,
                            },
                            backend,
                        ),
                        None => Err(self.refuse(
                            model,
                            Lane::Unknown,
                            RefusalReason::NotInPlan,
                            format!("{model} has no placement in the plan"),
                        )),
                    }
                }
            })
            .collect()
    }

    /// The live source, half one: record what the router served, from one
    /// admitted `router.decision` span (the curated socket). Only a served
    /// call (`outcome: ok`) on a named model counts. The span's lane says
    /// which lane ([`lane_of_span`]); a model served on both lanes is main,
    /// never downgraded to Experts. True when the span was recorded.
    #[cfg_attr(
        not(all(unix, any(feature = "tray", feature = "listen-vsock"))),
        allow(dead_code)
    )]
    pub fn observe_decision(&mut self, ev: &serde_json::Value) -> bool {
        let field = |k: &str| ev.get(k).and_then(|v| v.as_str());
        if field("kind") != Some("router.decision") || field("outcome") != Some("ok") {
            return false;
        }
        let model = match field("model") {
            Some(m) if !m.is_empty() && m != "-" => m,
            _ => return false,
        };
        let lane = lane_of_span(field("lane"));
        match self.residents.iter_mut().find(|r| r.model == model) {
            Some(r) => {
                if lane != Lane::Experts {
                    r.lane = Lane::Main;
                }
            }
            None => self.residents.push(ResidentModel {
                model: model.to_string(),
                lane,
                resident_mib: 0,
            }),
        }
        true
    }

    /// 2918-gnyp: record the queue depth a router told with a finished turn,
    /// whatever its outcome. A turn that never took a slot carries none.
    #[cfg_attr(not(all(unix, feature = "tray")), allow(dead_code))]
    pub fn observe_queue(&mut self, ev: &serde_json::Value, now: Instant) {
        let field = |k: &str| ev.get(k).and_then(|v| v.as_str());
        let Some(waiting) = ev.get("queue_depth").and_then(|v| v.as_u64()) else {
            return;
        };
        let (Some(session), Some(model)) = (field("session"), field("model")) else {
            return;
        };
        self.queues
            .insert((session.into(), model.into()), (waiting, now));
        if self.queues.len() > QUEUE_REPORTS_KEPT {
            let oldest = self.queues.iter().min_by_key(|(_, (_, at))| *at);
            if let Some(key) = oldest.map(|(k, _)| k.clone()) {
                self.queues.remove(&key);
            }
        }
    }

    /// 2956-3j9j: record the reports another process collected, from the tail
    /// of its daily digest. Reading them again changes nothing. Lanes count
    /// only when an engine answered (`lanes`): [`Self::reconcile_live`] then
    /// drops the models no longer loaded.
    #[cfg(feature = "host-services")]
    pub fn observe_digest(&mut self, reports: &[serde_json::Value], lanes: bool) {
        let (now, now_ms) = (Instant::now(), chrono::Utc::now().timestamp_millis());
        for ev in reports {
            let ms = |k: &str| ev.get(k).and_then(|v| v.as_i64());
            if let (Some(began), Some(took)) = (ms("ts_ms"), ms("latency_ms")) {
                let age = now_ms.saturating_sub(began.saturating_add(took)).max(0);
                let age = Duration::from_millis(age as u64);
                if age <= QUEUE_REPORT_MAX_AGE
                    && let Some(at) = now.checked_sub(age)
                {
                    self.observe_queue(ev, at);
                }
            }
            if lanes {
                self.observe_decision(ev);
            }
        }
    }

    /// The routers' queues for `gpu.status`: turns waiting for a model slot,
    /// as last told, with the age of the report. Null with a reason when no
    /// router told one lately.
    #[cfg_attr(not(feature = "host-services"), allow(dead_code))]
    pub fn queue_status(&self, now: Instant) -> serde_json::Value {
        let mut models: BTreeMap<&str, (u64, u64)> = BTreeMap::new();
        for ((_, model), (waiting, at)) in &self.queues {
            let age = now.saturating_duration_since(*at);
            if age <= QUEUE_REPORT_MAX_AGE {
                let m = models.entry(model).or_default();
                m.0 += waiting;
                m.1 = m.1.max(age.as_secs());
            }
        }
        if models.is_empty() {
            return serde_json::json!({
                "waiting": null,
                "reason": "no router report in the last 15 minutes: turns may still have run, as a router reports only where the tray serves curated metrics and the forge was launched with TILLANDSIAS_CURATED_METRICS=1",
            });
        }
        let listed: Vec<_> = models
            .iter()
            .take(QUEUE_MODELS_LISTED)
            .map(|(m, (w, age))| serde_json::json!({ "model": m, "waiting": w, "age_s": age }))
            .collect();
        serde_json::json!({ "waiting": models.values().map(|m| m.0).sum::<u64>(), "models": listed })
    }

    /// The live source, half two: reconcile the book with what the engines
    /// report resident now (`(model, resident MiB)`, 0 when the engine does
    /// not say). A model no longer loaded leaves the book; a loaded model the
    /// router never served joins it on the unknown lane (listed as main,
    /// never displaced). `None` (no engine answered) keeps the book as is.
    #[cfg_attr(not(feature = "host-services"), allow(dead_code))]
    pub fn reconcile_live(&mut self, live: Option<&[(String, u64)]>) {
        let Some(live) = live else { return };
        self.residents
            .retain(|r| live.iter().any(|(m, _)| *m == r.model));
        for (model, mib) in live {
            match self.residents.iter_mut().find(|r| r.model == *model) {
                Some(r) => {
                    if *mib > 0 {
                        r.resident_mib = *mib;
                    }
                }
                None => self.residents.push(ResidentModel {
                    model: model.clone(),
                    lane: Lane::Unknown,
                    resident_mib: *mib,
                }),
            }
        }
    }

    /// Per-lane residents and the last refusal, for `gpu.status`.
    pub fn status(&self) -> serde_json::Value {
        let lane = |main: bool| -> Vec<serde_json::Value> {
            self.residents
                .iter()
                .filter(|r| r.is_main() == main)
                .map(|r| serde_json::json!({ "model": r.model, "lane": r.lane, "resident_mib": r.resident_mib }))
                .collect()
        };
        serde_json::json!({
            "main": lane(true),
            "experts": lane(false),
            "room_mib": self.room_mib,
            "last_refusal": self.last_refusal.as_ref().map(Refusal::to_json),
            "needs_download": self.needs_download,
            "excluded": self.excluded,
        })
    }
}

/// The lane a `router.decision` span names (2778-zczq, FORGE-ROUTER-7): an
/// Experts call carries `lane=expert`; anything else, or nothing, is main.
#[cfg_attr(
    not(all(unix, any(feature = "tray", feature = "listen-vsock"))),
    allow(dead_code)
)]
pub fn lane_of_span(lane: Option<&str>) -> Lane {
    match lane {
        Some("expert") => Lane::Experts,
        _ => Lane::Main,
    }
}

/// Feed one curated-socket line the digest admitted into the host's book.
#[cfg(all(unix, any(feature = "tray", feature = "listen-vsock")))]
pub fn observe_line(line: &str) -> bool {
    let Ok(ev) = serde_json::from_str::<serde_json::Value>(line) else {
        return false;
    };
    crate::router_usage::book()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .observe(&ev);
    let book = residency();
    let mut book = book.lock().unwrap_or_else(|e| e.into_inner());
    book.observe_queue(&ev, Instant::now());
    book.observe_decision(&ev)
}

/// The `--experts-plan` backend: records the calls, performs none. The report
/// shows what the router would do with the plan, through the real admission
/// path, without loading anything.
#[derive(Default)]
pub struct DryRun(Mutex<Vec<String>>);

impl ModelBackend for DryRun {
    fn load(&self, model: &str, device: &str, ctx: u64, parallel: u64) -> Result<(), String> {
        self.0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(format!(
                "load {model}@{device} ctx={ctx} parallel={parallel}"
            ));
        Ok(())
    }
    fn unload(&self, model: &str) -> Result<(), String> {
        self.0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(format!("unload {model}"));
        Ok(())
    }
}

/// The plan's actions through admission, as a dry run: the calls the router
/// would make, each action's outcome in order, and the resulting residency.
pub fn dry_run(measurement: &Measurement, plan: &Plan) -> serde_json::Value {
    let backend = DryRun::default();
    let mut book = Residency::from_plan(measurement, plan);
    let outcomes: Vec<serde_json::Value> = book
        .apply_plan(plan, &backend)
        .into_iter()
        .map(|o| match o {
            Ok(a) => serde_json::json!({ "admitted": format!("{a:?}") }),
            Err(r) => serde_json::json!({ "refused": r.to_json() }),
        })
        .collect();
    let calls = backend.0.into_inner().unwrap_or_else(|e| e.into_inner());
    serde_json::json!({ "calls": calls, "outcomes": outcomes, "residency": book.status() })
}

#[cfg(feature = "host-services")]
fn seam() -> &'static Mutex<Option<std::sync::Arc<Mutex<Residency>>>> {
    static S: std::sync::OnceLock<Mutex<Option<std::sync::Arc<Mutex<Residency>>>>> =
        std::sync::OnceLock::new();
    S.get_or_init(|| Mutex::new(None))
}

/// Whether THIS process serves the curated socket, so its book is already fed.
#[cfg(feature = "host-services")]
pub static COLLECTS_REPORTS: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// How much of each daily digest is read: several hundred reports.
#[cfg(feature = "host-services")]
const DIGEST_TAIL_BYTES: u64 = 256 * 1024;

/// 2956-3j9j: the router reports the collecting process wrote yesterday and
/// today, oldest first. Empty in that process itself, and when there are none.
#[cfg(feature = "host-services")]
pub fn collected_elsewhere() -> Vec<serde_json::Value> {
    use std::io::{Read as _, Seek as _, SeekFrom};
    if COLLECTS_REPORTS.load(std::sync::atomic::Ordering::Relaxed) {
        return Vec::new();
    }
    let Some(dir) = reports_dir() else {
        return Vec::new();
    };
    let today = chrono::Utc::now().date_naive();
    let mut out = Vec::new();
    for day in [today.pred_opt(), Some(today)].into_iter().flatten() {
        let Ok(mut f) = std::fs::File::open(dir.join(format!("curated-{day}.jsonl"))) else {
            continue;
        };
        let skip = f
            .metadata()
            .map_or(0, |m| m.len().saturating_sub(DIGEST_TAIL_BYTES));
        let mut tail = Vec::new();
        if f.seek(SeekFrom::Start(skip)).is_err()
            || f.take(DIGEST_TAIL_BYTES).read_to_end(&mut tail).is_err()
        {
            continue;
        }
        // A line cut off at either end does not parse and is skipped.
        out.extend(
            tail.split(|b| *b == b'\n')
                .filter_map(|l| serde_json::from_slice::<serde_json::Value>(l).ok())
                .filter(|ev| ev["kind"] == "router.decision"),
        );
    }
    out
}

/// Where the collecting process writes the reports it admitted. Tests read
/// none unless they name a directory.
#[cfg(feature = "host-services")]
fn reports_dir() -> Option<std::path::PathBuf> {
    #[cfg(test)]
    return tests::REPORTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    #[cfg(not(test))]
    Some(tillandsias_core::config::state_dir().join("metrics-digest"))
}

/// The host's residency book, empty until a plan is applied.
#[cfg(feature = "host-services")]
pub fn residency() -> std::sync::Arc<Mutex<Residency>> {
    seam()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get_or_insert_with(|| std::sync::Arc::new(Mutex::new(Residency::default())))
        .clone()
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use tillandsias_core::experts_rungs::{Budget, PLAN_SCHEMA_VERSION, Placement};

    #[derive(Default)]
    struct Fake {
        calls: Mutex<Vec<String>>,
        refuse_load: Option<String>,
    }

    impl ModelBackend for Fake {
        fn load(&self, model: &str, _: &str, _: u64, _: u64) -> Result<(), String> {
            self.calls.lock().unwrap().push(format!("load {model}"));
            match &self.refuse_load {
                Some(m) if m == model => Err("out of memory".into()),
                _ => Ok(()),
            }
        }
        fn unload(&self, model: &str) -> Result<(), String> {
            self.calls.lock().unwrap().push(format!("unload {model}"));
            Ok(())
        }
    }

    impl Fake {
        fn calls(&self) -> Vec<String> {
            self.calls.lock().unwrap().clone()
        }
    }

    fn res(model: &str, lane: Lane, mib: u64) -> ResidentModel {
        ResidentModel {
            model: model.into(),
            lane,
            resident_mib: mib,
        }
    }

    fn req(model: &str, lane: Lane, mib: u64) -> LoadRequest {
        LoadRequest {
            model: model.into(),
            lane,
            device: "cpu".into(),
            ctx: 4096,
            parallel: 1,
            resident_mib: mib,
        }
    }

    struct Case {
        name: &'static str,
        room: u64,
        residents: Vec<ResidentModel>,
        req: LoadRequest,
        want: Result<Vec<&'static str>, RefusalReason>,
        calls: Vec<&'static str>,
    }

    #[test]
    fn admission_table() {
        let cases = vec![
            Case {
                name: "experts refused when it would evict main",
                room: 1000,
                residents: vec![res("coder", Lane::Main, 8000)],
                req: req("explainer", Lane::Experts, 3000),
                want: Err(RefusalReason::WouldEvictMain),
                calls: vec![],
            },
            Case {
                name: "negative control: the same experts load fits and is admitted",
                room: 4000,
                residents: vec![res("coder", Lane::Main, 8000)],
                req: req("explainer", Lane::Experts, 3000),
                want: Ok(vec![]),
                calls: vec!["load explainer"],
            },
            Case {
                name: "unknown-lane resident counts as main",
                room: 1000,
                residents: vec![res("mystery", Lane::Unknown, 8000)],
                req: req("explainer", Lane::Experts, 3000),
                want: Err(RefusalReason::WouldEvictMain),
                calls: vec![],
            },
            Case {
                name: "experts that would not fit even without main",
                room: 1000,
                residents: vec![res("coder", Lane::Main, 1000)],
                req: req("explainer", Lane::Experts, 9000),
                want: Err(RefusalReason::DoesNotFit),
                calls: vec![],
            },
            Case {
                name: "experts never unload other experts to fit",
                room: 1000,
                residents: vec![res("small", Lane::Experts, 3000)],
                req: req("large", Lane::Experts, 3000),
                want: Err(RefusalReason::DoesNotFit),
                calls: vec![],
            },
            Case {
                name: "main admitted by unloading experts, largest first",
                room: 1000,
                residents: vec![
                    res("embed", Lane::Experts, 500),
                    res("explainer", Lane::Experts, 3000),
                ],
                req: req("coder", Lane::Main, 3500),
                want: Ok(vec!["explainer"]),
                calls: vec!["unload explainer", "load coder"],
            },
            Case {
                name: "main never unloads an unknown-lane model",
                room: 1000,
                residents: vec![
                    res("mystery", Lane::Unknown, 8000),
                    res("embed", Lane::Experts, 500),
                ],
                req: req("coder", Lane::Main, 3000),
                want: Err(RefusalReason::DoesNotFit),
                calls: vec![],
            },
        ];
        for c in cases {
            let fake = Fake::default();
            let mut r = Residency {
                room_mib: c.room,
                residents: c.residents,
                last_refusal: None,
                ..Residency::default()
            };
            let got = r.admit(&c.req, &fake);
            match (&got, &c.want) {
                (Ok(Admitted::Loaded { unloaded }), Ok(want)) => {
                    assert_eq!(unloaded, want, "{}", c.name);
                    assert!(
                        r.residents.iter().any(|x| x.model == c.req.model),
                        "{}",
                        c.name
                    );
                    assert_eq!(r.last_refusal, None, "{}", c.name);
                }
                (Err(e), Err(want)) => {
                    assert_eq!(e.reason, *want, "{}", c.name);
                    assert_eq!(
                        r.last_refusal.as_ref().map(|x| x.reason),
                        Some(*want),
                        "{}",
                        c.name
                    );
                }
                _ => panic!("{}: got {got:?}, want {:?}", c.name, c.want),
            }
            assert_eq!(fake.calls(), c.calls, "{}", c.name);
        }
    }

    #[test]
    fn refused_experts_fall_down_the_ladder_to_excerpts() {
        let fake = Fake::default();
        let mut r = Residency {
            room_mib: 1000,
            residents: vec![res("coder", Lane::Main, 8000)],
            last_refusal: None,
            ..Residency::default()
        };
        let out = r.admit_experts_ladder(
            &[
                (Rung::ExplainLarge, req("large", Lane::Main, 5000)),
                (Rung::ExplainSmall, req("small", Lane::Experts, 2000)),
            ],
            &fake,
        );
        assert_eq!(out.rung, Rung::Excerpts);
        assert_eq!(
            out.skipped,
            vec![
                (Rung::ExplainLarge, Reason::WouldEvictMain),
                (Rung::ExplainSmall, Reason::WouldEvictMain)
            ]
        );
        assert!(fake.calls().is_empty(), "no load requested");
        // A smaller rung that fits answers instead.
        let out = r.admit_experts_ladder(
            &[
                (Rung::ExplainLarge, req("large", Lane::Experts, 5000)),
                (Rung::ExplainSmall, req("small", Lane::Experts, 800)),
            ],
            &fake,
        );
        assert_eq!(out.rung, Rung::ExplainSmall);
        assert_eq!(fake.calls(), vec!["load small"]);
    }

    fn placement(role: &str, model: &str, mib: u64) -> Placement {
        Placement {
            role: role.into(),
            model: model.into(),
            quant: "q4".into(),
            ctx: 4096,
            parallel: 1,
            device: "cpu".into(),
            resident_mib: mib,
            already_loaded: false,
        }
    }

    fn load(model: &str) -> Action {
        Action::Load {
            model: model.into(),
            device: "cpu".into(),
            ctx: 4096,
            parallel: 1,
        }
    }

    #[test]
    fn plan_actions_are_applied_in_order_through_admission() {
        let plan = Plan {
            schema_version: PLAN_SCHEMA_VERSION,
            active_rung: Rung::ExplainSmall,
            main: Some(placement("main", "coder", 6000)),
            main_reason: None,
            embedder: Some(placement("embedder", "embed", 500)),
            explainer: Some(placement("explainer", "small", 2000)),
            rungs: vec![],
            actions: vec![
                Action::UnloadExperts {
                    model: "old".into(),
                },
                load("coder"),
                load("embed"),
                load("small"),
                load("stray"),
            ],
            unused_devices: vec![],
            budget: Budget {
                ram_floor_mib: 1024,
                ram_budget_mib: 6500,
                ram_new_resident_mib: 8500,
            },
            measurement_key: String::new(),
            needs_download: vec![],
            excluded: vec![],
        };
        let fake = Fake::default();
        let mut r = Residency {
            room_mib: plan.budget.ram_budget_mib,
            residents: vec![res("old", Lane::Experts, 1500)],
            last_refusal: None,
            ..Residency::default()
        };
        let out = r.apply_plan(&plan, &fake);
        assert_eq!(
            fake.calls(),
            vec!["unload old", "load coder", "load embed"],
            "in order; the explainer that no longer fits is not loaded"
        );
        assert_eq!(out[0], Ok(Admitted::Unloaded));
        assert_eq!(
            out[3].as_ref().unwrap_err().reason,
            RefusalReason::WouldEvictMain
        );
        assert_eq!(
            out[4].as_ref().unwrap_err().reason,
            RefusalReason::NotInPlan
        );
        let s = r.status();
        assert_eq!(s["main"][0]["model"], "coder");
        assert_eq!(s["experts"][0]["model"], "embed");
        assert_eq!(s["last_refusal"]["reason"], "not-in-plan");
        assert!(s["last_refusal"]["remedy"].as_str().is_some());
    }

    #[test]
    fn unload_experts_refuses_main_and_unknown() {
        let fake = Fake::default();
        let mut r = Residency {
            room_mib: 0,
            residents: vec![
                res("coder", Lane::Main, 1),
                res("mystery", Lane::Unknown, 1),
            ],
            last_refusal: None,
            ..Residency::default()
        };
        for m in ["coder", "mystery"] {
            assert_eq!(
                r.unload_experts(m, &fake).unwrap_err().reason,
                RefusalReason::NotExpertsLane
            );
        }
        assert!(fake.calls().is_empty());
    }

    #[test]
    fn an_engine_refusal_is_typed_and_leaves_the_book_unchanged() {
        let fake = Fake {
            refuse_load: Some("coder".into()),
            ..Fake::default()
        };
        let mut r = Residency {
            room_mib: 9000,
            ..Residency::default()
        };
        let e = r.admit(&req("coder", Lane::Main, 100), &fake).unwrap_err();
        assert_eq!(e.reason, RefusalReason::EngineRefused);
        assert_eq!(r.room_mib, 9000);
        assert!(r.residents.is_empty());
    }

    // 2778-zczq live source: the router's router.decision spans (the curated
    // socket) tag lanes; the engines' live residents (gpu.status) say what is
    // loaded. Fixture events and fixture engine lists, no model loads.
    fn decision(lane: &str, model: &str, outcome: &str) -> serde_json::Value {
        serde_json::json!({"v": 1, "kind": "router.decision", "session": "s-1", "trace": "t-1",
            "harness": "claude", "profile": "linux", "lane": lane, "role": "CODE",
            "model": model, "candidates": 1, "outcome": outcome})
    }

    #[test]
    fn a_span_lane_expert_is_the_experts_lane_and_anything_else_is_main() {
        assert_eq!(lane_of_span(Some("expert")), Lane::Experts);
        for l in [
            Some("chat"),
            Some("delegate"),
            Some("embed"),
            Some(""),
            None,
        ] {
            assert_eq!(lane_of_span(l), Lane::Main, "{l:?}");
        }
    }

    /// 2918-gnyp: the last depth each router told per model, summed over the
    /// routers of several forges; a report grows old and then says nothing.
    #[test]
    fn the_router_queue_depth_is_the_last_one_told_and_ages_out() {
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);
        let told = |session: &str, model: &str, outcome: &str, depth: u64| {
            let mut ev = decision("chat", model, outcome);
            ev["session"] = session.into();
            ev["queue_depth"] = depth.into();
            ev
        };
        let mut r = Residency::default();
        let none = r.queue_status(at(0));
        assert!(
            none["waiting"].is_null() && none["reason"].is_string(),
            "{none}"
        );
        // Silence is not "no turns": the report is opt-in (2703-fjbp), and the
        // answer must not claim otherwise.
        let why = none["reason"].as_str().unwrap();
        assert!(
            why.contains("no router report") && why.contains("TILLANDSIAS_CURATED_METRICS=1"),
            "{why}"
        );
        // A turn that never took a slot says nothing about the line.
        r.observe_queue(&decision("chat", "coder", "fit_fail"), at(0));
        assert!(r.queue_status(at(0))["waiting"].is_null());
        r.observe_queue(&told("s-1", "coder", "ok", 3), at(0));
        r.observe_queue(&told("s-1", "coder", "cancelled", 2), at(10));
        r.observe_queue(&told("s-2", "coder", "ok", 1), at(20));
        r.observe_queue(&told("s-2", "small", "ok", 0), at(30));
        let q = r.queue_status(at(40));
        assert_eq!(q["waiting"], 3);
        assert_eq!(
            q["models"],
            serde_json::json!([
                { "model": "coder", "waiting": 3, "age_s": 30 },
                { "model": "small", "waiting": 0, "age_s": 10 },
            ])
        );
        let old = r.queue_status(at(30 + QUEUE_REPORT_MAX_AGE.as_secs() + 1));
        assert!(
            old["waiting"].is_null() && old["reason"].is_string(),
            "{old}"
        );
    }

    #[cfg(feature = "host-services")]
    pub(crate) static REPORTS: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);

    /// A turn that took a second and finished `ago_s` seconds ago.
    #[cfg(all(target_os = "linux", feature = "host-services"))]
    pub(crate) fn finished(lane: &str, model: &str, depth: u64, ago_s: u64) -> String {
        let mut ev = decision(lane, model, "ok");
        ev["total"] = 1000.into();
        ev["latency_ms"] = 1000.into();
        ev["param_set"] = "-".into();
        ev["params_source"] = "unknown".into();
        ev["queue_depth"] = depth.into();
        let ended = chrono::Utc::now().timestamp_millis() as u64 - ago_s * 1000;
        ev["ts_ms"] = (ended - 1000).into();
        ev.to_string()
    }

    /// Forges come and go, so the book keeps a bounded number of reports and
    /// gpu.status stays small.
    #[test]
    fn the_router_queue_reports_are_bounded() {
        let t0 = Instant::now();
        let mut r = Residency::default();
        for i in 0..500 {
            let mut ev = decision("chat", &format!("m-{i}"), "ok");
            ev["queue_depth"] = 1.into();
            r.observe_queue(&ev, t0 + Duration::from_millis(i));
        }
        assert_eq!(r.queues.len(), QUEUE_REPORTS_KEPT);
        let q = r.queue_status(t0 + Duration::from_secs(1));
        assert_eq!(q["waiting"], QUEUE_REPORTS_KEPT);
        assert_eq!(q["models"].as_array().unwrap().len(), QUEUE_MODELS_LISTED);
    }

    #[test]
    fn served_decisions_fill_the_book_per_lane() {
        let mut r = Residency::default();
        assert!(r.observe_decision(&decision("chat", "coder", "ok")));
        assert!(r.observe_decision(&decision("expert", "explainer", "ok")));
        // Not served: nothing was loaded for it.
        assert!(!r.observe_decision(&decision("expert", "nope", "busy")));
        assert!(!r.observe_decision(&serde_json::json!({"kind": "ctx.first_turn", "model": "x"})));
        let s = r.status();
        assert_eq!(s["main"][0]["model"], "coder");
        assert_eq!(s["experts"][0]["model"], "explainer");
        assert_eq!(s["experts"][0]["lane"], "experts");
        assert_eq!(r.residents.len(), 2);
    }

    #[test]
    fn a_model_served_on_both_lanes_is_main() {
        let mut r = Residency::default();
        r.observe_decision(&decision("expert", "qwen", "ok"));
        r.observe_decision(&decision("chat", "qwen", "ok"));
        r.observe_decision(&decision("expert", "qwen", "ok"));
        assert_eq!(r.residents.len(), 1);
        assert_eq!(r.residents[0].lane, Lane::Main);
    }

    #[test]
    fn the_live_engine_list_reconciles_the_book() {
        let mut r = Residency::default();
        r.observe_decision(&decision("chat", "coder", "ok"));
        r.observe_decision(&decision("expert", "explainer", "ok"));
        r.observe_decision(&decision("expert", "gone", "ok"));
        r.reconcile_live(Some(&[
            ("coder".to_string(), 4096),
            ("explainer".to_string(), 0),
            ("stranger".to_string(), 512),
        ]));
        let s = r.status();
        // `gone` is no longer loaded; `stranger` was loaded by nobody this
        // router served, so its lane is unknown and it is listed as main.
        let main: Vec<_> = s["main"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["model"].clone())
            .collect();
        assert_eq!(
            main,
            vec![serde_json::json!("coder"), serde_json::json!("stranger")]
        );
        assert_eq!(s["main"][0]["resident_mib"], 4096);
        assert_eq!(s["main"][1]["lane"], "unknown");
        assert_eq!(s["experts"][0]["model"], "explainer");
        assert_eq!(s["experts"].as_array().unwrap().len(), 1);
        // No engine answered: the book is kept, never wiped.
        r.reconcile_live(None);
        assert_eq!(r.residents.len(), 3);
    }

    #[test]
    fn an_observed_experts_resident_is_never_displaced_by_another_experts_load() {
        let fake = Fake::default();
        let mut r = Residency {
            room_mib: 100,
            ..Residency::default()
        };
        r.observe_decision(&decision("chat", "coder", "ok"));
        r.reconcile_live(Some(&[("coder".to_string(), 8000)]));
        let e = r
            .admit(&req("explainer", Lane::Experts, 500), &fake)
            .unwrap_err();
        assert_eq!(e.reason, RefusalReason::WouldEvictMain);
        assert!(fake.calls().is_empty());
    }

    /// 2778-dy4p, FORGE-ROUTER-8: a plan whose explainer is not on disk,
    /// applied through admission on a recording backend: the backend sees no
    /// call for the missing model (it has no pull at all), the book reports
    /// needs-download with the size, and the rung below answers.
    #[test]
    fn a_missing_explainer_records_no_call_and_the_book_reports_its_size() {
        use tillandsias_core::experts_rungs::{
            Availability, MeasuredDevice, ModelInventory, UnprobedDefault, Vantage,
            default_catalog, derive,
        };
        struct Missing;
        impl ModelInventory for Missing {
            fn availability(&self, id: &str) -> Availability {
                if id == "Qwen3.5-0.8B-GGUF" || id == "Qwen3-1.7B-GGUF" {
                    Availability::NeedsDownload
                } else {
                    Availability::OnDisk
                }
            }
        }
        let m = Measurement {
            vantage: Vantage::Host,
            ram_total_mib: 64 * 1024,
            ram_available_mib: 50 * 1024,
            ram_reserved_mib: 0,
            devices: vec![MeasuredDevice {
                id: "cpu".into(),
                kind: tillandsias_core::experts_rungs::DeviceKind::Cpu,
                vendor: "unknown".into(),
                vram_total_mib: None,
                vram_free_mib: None,
                shared_ceiling_mib: None,
                delivered: true,
            }],
            loaded: vec![],
        };
        let plan = derive(&m, &default_catalog(), &UnprobedDefault, &Missing).unwrap();
        assert_eq!(plan.active_rung, Rung::Excerpts);
        let fake = Fake::default();
        let mut book = Residency::from_plan(&m, &plan);
        for o in book.apply_plan(&plan, &fake) {
            o.unwrap();
        }
        let calls = fake.calls();
        assert!(!calls.is_empty());
        assert!(
            calls
                .iter()
                .all(|c| c.starts_with("load ") && !c.contains("0.8B") && !c.contains("1.7B")),
            "{calls:?}"
        );
        let st = book.status();
        assert_eq!(st["needs_download"][0]["model"], "Qwen3.5-0.8B-GGUF");
        assert_eq!(st["needs_download"][0]["bytes"], 731u64 * 1024 * 1024);
        assert_eq!(st["excluded"], serde_json::json!([]));
    }
}
