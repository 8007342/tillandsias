//! One GPU queue per host, shared by every image engine (1955-rjv3, moved
//! here by 1956-x7xp so `image.generate` and `studio.run_workflow` take turns
//! on the same device; studio-asset-pipeline design D3).
//!
//! A ticket queue: calls wait in arrival order (never a refusal) and report
//! how many jobs are ahead. The turn is held only while an engine is on the
//! device; dropping it wakes the next ticket.
//! @trace order:1955-rjv3, order:1956-x7xp (spec: openspec/changes/studio-asset-pipeline, not yet archived)
#![cfg_attr(not(test), allow(dead_code))]

use std::collections::VecDeque;
use std::sync::{Condvar, Mutex, OnceLock};

use crate::resource_lock::ResourceLockGuard;

#[derive(Default)]
struct Tickets {
    next: u64,
    /// The tickets in order, the one on the device first, each with the bytes
    /// it needs (2918-gnyp; None when the job does not know).
    line: VecDeque<(u64, Option<u64>)>,
}

struct GpuQueue {
    state: Mutex<Tickets>,
    turn: Condvar,
}

fn gpu_queue() -> &'static GpuQueue {
    static Q: OnceLock<GpuQueue> = OnceLock::new();
    Q.get_or_init(GpuQueue::new)
}

impl GpuQueue {
    fn new() -> Self {
        GpuQueue {
            state: Mutex::new(Tickets::default()),
            turn: Condvar::new(),
        }
    }
}

/// Holds the device until dropped; dropping wakes the next ticket.
pub struct GpuTurn {
    q: &'static GpuQueue,
    /// The computer-wide turn. This queue orders the jobs of one process; each
    /// forge opened in a terminal is served by a process of its own, so the
    /// front job also needs this lock. The kernel frees it if the process dies.
    host: Option<ResourceLockGuard>,
}

impl Drop for GpuTurn {
    fn drop(&mut self) {
        let q = self.q;
        drop(self.host.take());
        let mut st = q.state.lock().unwrap_or_else(|e| e.into_inner());
        st.line.pop_front();
        q.turn.notify_all();
    }
}

/// Take a ticket and wait for the device. `queued` is told the number of
/// jobs ahead each time it changes (only while waiting; a free device says
/// nothing). `need` is the GPU memory the job will use, in bytes, shown in
/// gpu.status while it waits and runs; None when the job does not know.
///
/// Refused with a `gpu_driver_fault` reason while the NVIDIA driver is known to
/// be damaged or stuck (crate::nvidia): a job would hang and take the desktop
/// with it.
pub fn wait_for_gpu(need: Option<u64>, queued: &mut dyn FnMut(usize)) -> Result<GpuTurn, String> {
    match wait_for_gpu_while(need, queued, &mut || true) {
        Ok(t) => Ok(t),
        Err(NoTurn::Fault(why)) => Err(why),
        Err(NoTurn::GaveUp) => Err("cancelled".into()),
    }
}

/// [`wait_for_gpu`] for a caller that can leave: `keep` is asked while the job
/// waits, and false gives up its place.
pub fn wait_for_gpu_while(
    need: Option<u64>,
    queued: &mut dyn FnMut(usize),
    keep: &mut dyn FnMut() -> bool,
) -> Result<GpuTurn, NoTurn> {
    take_turn(
        gpu_queue(),
        need,
        queued,
        keep,
        &crate::nvidia::fault,
        Some("gpu-turn"),
    )
}

/// Why a job did not get the device.
#[derive(Debug, PartialEq)]
pub enum NoTurn {
    /// The driver is not safe to use until a restart; the reason.
    Fault(String),
    /// The caller stopped waiting.
    GaveUp,
}

/// How often a waiting job checks that its caller is still there, and how many
/// of those pass between two looks at the driver's health.
const WAIT_STEP: Duration = Duration::from_millis(250);
const FAULT_EVERY: u32 = 40;

/// The wait itself, on an explicit queue so a test can own one (1969-scp2).
fn take_turn(
    q: &'static GpuQueue,
    need: Option<u64>,
    queued: &mut dyn FnMut(usize),
    keep: &mut dyn FnMut() -> bool,
    fault: &dyn Fn() -> Option<String>,
    host_lock: Option<&str>,
) -> Result<GpuTurn, NoTurn> {
    if let Some(why) = fault() {
        return Err(NoTurn::Fault(why));
    }
    let ticket = {
        let mut st = q.state.lock().unwrap_or_else(|e| e.into_inner());
        let t = st.next;
        st.next += 1;
        st.line.push_back((t, need));
        t
    };
    let leave = |no: NoTurn| {
        let mut st = q.state.lock().unwrap_or_else(|e| e.into_inner());
        st.line.retain(|(t, _)| *t != ticket);
        q.turn.notify_all();
        Err(no)
    };
    let mut last = 0;
    let mut steps = 0u32;
    loop {
        let mut ahead = {
            let st = q.state.lock().unwrap_or_else(|e| e.into_inner());
            let ahead = |st: &Tickets| st.line.iter().position(|(t, _)| *t == ticket).unwrap_or(0);
            match ahead(&st) {
                // Unchanged: sleep until a turn ends or the step is over.
                n if n > 0 && n == last => {
                    let (st, _) = q
                        .turn
                        .wait_timeout(st, WAIT_STEP)
                        .unwrap_or_else(|e| e.into_inner());
                    ahead(&st)
                }
                n => n,
            }
        };
        // First here, but another process may have the card.
        let mut host = None;
        if ahead == 0
            && let Some(name) = host_lock
        {
            match crate::resource_lock::try_acquire(name) {
                Ok(Some(guard)) => host = Some(guard),
                Ok(None) => {
                    ahead = 1;
                    if last == 1 {
                        std::thread::sleep(WAIT_STEP);
                    }
                }
                // No lock directory: turns within this process still hold.
                Err(e) => tracing::warn!(error = %e, "no computer-wide GPU turn"),
            }
        }
        // The callbacks run without the lock: they talk to a forge.
        if ahead == 0 {
            // The job before this one may be what broke the driver.
            if last > 0
                && let Some(why) = fault()
            {
                return leave(NoTurn::Fault(why));
            }
            return Ok(GpuTurn { q, host });
        }
        if ahead != last {
            last = ahead;
            queued(ahead);
        }
        if !keep() {
            return leave(NoTurn::GaveUp);
        }
        steps += 1;
        // A job stuck on the device never ends its turn, so look while waiting.
        if steps.is_multiple_of(FAULT_EVERY)
            && let Some(why) = fault()
        {
            return leave(NoTurn::Fault(why));
        }
    }
}

/// A wait on an owned queue that nothing interrupts.
#[cfg(test)]
fn wait_on(q: &'static GpuQueue, need: Option<u64>, queued: &mut dyn FnMut(usize)) -> GpuTurn {
    match take_turn(q, need, queued, &mut || true, &|| None, None) {
        Ok(t) => t,
        Err(e) => panic!("{e:?}"),
    }
}

/// How many waiting jobs gpu.status lists by size; `waiting` counts them all.
const JOBS_LISTED: usize = 8;

/// Image, studio and Blender jobs on this queue now, with the GB each needs in the
/// order they run. A job that declared no size is null, with the reason.
fn jobs(q: &GpuQueue) -> serde_json::Value {
    let st = q.state.lock().unwrap_or_else(|e| e.into_inner());
    let mut it = st.line.iter().map(|(_, n)| n.map(gb));
    let running: Vec<_> = it.by_ref().take(1).collect();
    let waiting: Vec<_> = it.take(JOBS_LISTED).collect();
    let unknown = running.iter().chain(&waiting).any(Option::is_none);
    let mut out = serde_json::json!({
        "running": running.len(),
        "waiting": st.line.len() - running.len(),
        "need_gb": { "running": running, "waiting": waiting },
    });
    if unknown {
        out["need_gb"]["reason"] = "a null job did not declare its need".into();
    }
    out
}

/// Who holds GPU memory now (nvidia-smi compute apps), when it can say.
pub fn vram_holders() -> Option<String> {
    let out = crate::nvidia::smi(&[
        "--query-compute-apps=pid,process_name,used_memory",
        "--format=csv,noheader",
    ])?;
    let text = out.trim().to_string();
    (!text.is_empty()).then_some(text)
}

/// 1955-rjv3: turn an engine failure into one that says what happened.
pub fn explain_engine_failure(err: &str, holders: Option<String>) -> String {
    // 1957-emar: sd.cpp's own memory line wins over the exit code: an OOM
    // that went on to exit 139 is still an OOM, not a bare crash.
    if let Some(oom) = GpuOutOfMemory::from_engine_log(err, holders.clone()) {
        return oom.to_string();
    }
    if err.contains("cannot make enough memory available")
        || err.contains("CUDA out of memory")
        || err.contains("OutOfMemoryError")
    {
        let who = holders.map_or_else(
            || "another process (nvidia-smi could not say which; an inference container such as ollama is the usual one)".to_string(),
            |h| format!("these processes (pid, name, memory): {}", h.replace('\n', "; ")),
        );
        return format!(
            "gpu_memory_busy: the GPU does not have enough free memory for this model; it is held by {who}. \
             Stop or unload it, or retry later. Engine said: {}",
            err.lines().last().unwrap_or(err)
        );
    }
    if err.contains("exited 139") || err.contains("signal 11") {
        return format!(
            "{err} (the engine crashed; the usual cause is too little free GPU memory)"
        );
    }
    err.to_string()
}

// ---------------------------------------------------------------------------
// 1957-emar: the arbiter. The inference engine (ollama) is a GPU holder like
// any engine, so it sits under the same queue: before a job that needs N
// bytes of VRAM the arbiter compares that against free VRAM and, when short,
// asks ollama to unload its resident models (POST /api/generate
// {model, keep_alive: 0}) or waits for their keep_alive expiry. Ollama
// reloads a model on its next request, so inference is displaced for one job,
// never disabled. Measured on macuahuitl 2026-11-02: qwen2.5:14b held 22.2 GB
// of the A5000's 24 GB and sd.cpp OOMed into exit 139.
// ---------------------------------------------------------------------------

use std::sync::Arc;
use std::time::{Duration, Instant};

/// The inference engine's API, as the arbiter needs it.
pub trait LlmEngine: Send + Sync {
    /// The `/api/ps` body, or `None` when the engine could not be asked.
    fn ps(&self) -> Option<String>;
    /// Unload `model` now: `POST /api/generate {"model", "keep_alive": 0}`.
    fn unload(&self, model: &str) -> Result<(), String>;
}

/// Free device memory, in bytes, or `None` when this host cannot say.
pub trait VramMeter: Send + Sync {
    fn free_bytes(&self) -> Option<u64>;
    /// The largest GPU's total memory, or `None` when this host cannot say
    /// (3033-bk7q: only a card known to be small has its Lemonade residents
    /// unloaded for a job).
    fn total_bytes(&self) -> Option<u64> {
        None
    }
}

/// 3033-bk7q: a card under this has no room for a resident chat model and a
/// studio or image job at once (the same line as linux-cuda-small, 2940-tey7).
pub const SMALL_CARD_BYTES: u64 = 16 << 30;

/// Free GPU memory a Blender render must find when it does not say how much it
/// needs. The three renders that hung macuahuitl's driver shared 3.4 GB.
pub const RENDER_NEED: u64 = 6 << 30;

/// What the arbiter does with a resident model in the way of a job.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Policy {
    /// Unload it now.
    Evict,
    /// Wait for its keep_alive to expire when that is within `max`; evict otherwise.
    WaitForExpiry { max: Duration },
}

/// A model the inference engine holds on the device.
#[derive(Clone, Debug, PartialEq)]
pub struct Resident {
    pub name: String,
    pub vram_bytes: u64,
    pub expires_at: Option<chrono::DateTime<chrono::Utc>>,
}

/// The models in an `/api/ps` body that hold device memory, largest first.
/// `None` when the body is not an `/api/ps` answer (could not ask is not
/// "nothing resident").
pub fn parse_ps(body: &str) -> Option<Vec<Resident>> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let mut out: Vec<Resident> = v
        .get("models")?
        .as_array()?
        .iter()
        .filter_map(|m| {
            let vram_bytes = m.get("size_vram").and_then(|b| b.as_u64()).unwrap_or(0);
            let name = m
                .get("name")
                .or_else(|| m.get("model"))?
                .as_str()?
                .to_string();
            let expires_at = m
                .get("expires_at")
                .and_then(|e| e.as_str())
                .and_then(|e| chrono::DateTime::parse_from_rfc3339(e).ok())
                .map(|e| e.with_timezone(&chrono::Utc));
            (vram_bytes > 0).then_some(Resident {
                name,
                vram_bytes,
                expires_at,
            })
        })
        .collect();
    out.sort_by_key(|r| std::cmp::Reverse(r.vram_bytes));
    Some(out)
}

/// Free VRAM below this, with an LLM resident, means the two do not both fit.
pub const SHARED_HEADROOM: u64 = 1 << 30;

/// 1972-phye: why a resident image engine should give way to the LLMs in an
/// `/api/ps` body, or `None`. Only what is measured counts: a model ollama
/// placed partly off the GPU (`size_vram < size`), or measured free VRAM under
/// [`SHARED_HEADROOM`]. Unknown free VRAM with every model fully placed keeps
/// the engine: releasing it on a guess costs the next image call ~3 s.
pub fn llm_crowded(ps_body: &str, free: Option<u64>) -> Option<String> {
    let v: serde_json::Value = serde_json::from_str(ps_body).ok()?;
    let bytes = |m: &serde_json::Value, k: &str| m.get(k).and_then(|b| b.as_u64()).unwrap_or(0);
    // A model with no VRAM runs on the CPU by the engine's own choice (yoga's
    // ollama drops the 840M iGPU): it holds nothing the image engine could free.
    let on_gpu: Vec<&serde_json::Value> = v
        .get("models")?
        .as_array()?
        .iter()
        .filter(|m| bytes(m, "size_vram") > 0)
        .collect();
    let name = |m: &serde_json::Value| {
        m.get("name")
            .or_else(|| m.get("model"))
            .and_then(|n| n.as_str())
            .unwrap_or("?")
            .to_string()
    };
    if let Some(m) = on_gpu
        .iter()
        .find(|m| bytes(m, "size_vram") < bytes(m, "size"))
    {
        return Some(format!("{} is only partly on the GPU", name(m)));
    }
    let first = on_gpu.first()?;
    match free {
        Some(f) if f < SHARED_HEADROOM => Some(format!(
            "{} is resident and {:.2} GB VRAM is free",
            name(first),
            gb(f)
        )),
        _ => None,
    }
}

const GB: f64 = 1_000_000_000.0;

fn gb(bytes: u64) -> f64 {
    (bytes as f64 / GB * 100.0).round() / 100.0
}

/// A holder the arbiter displaced for a job: `how` is "evicted" or "waited".
#[derive(Clone, Debug, PartialEq)]
pub struct Evicted {
    pub name: String,
    /// 3042-ramx: what the holder is (llm, embedding, ...), never assumed.
    pub kind: String,
    pub vram_gb: f64,
    pub how: &'static str,
}

impl Evicted {
    pub fn to_json(&self) -> serde_json::Value {
        serde_json::json!({ "name": self.name, "kind": self.kind, "vram_gb": self.vram_gb, "how": self.how })
    }
}

pub struct Arbiter {
    pub llm: Arc<dyn LlmEngine>,
    pub meter: Arc<dyn VramMeter>,
    pub policy: Policy,
    /// How long an unloaded model may take to leave `/api/ps`.
    pub settle: Duration,
}

impl Arbiter {
    /// Make room for a job needing `need` bytes. Only called while the caller
    /// holds the [`GpuTurn`], so no other engine starts in between. A host
    /// that cannot measure free VRAM displaces nothing: evicting the user's
    /// LLM on a guess is worse than the engine's own refusal, which
    /// [`explain_engine_failure`] names.
    pub fn admit(&self, need: u64) -> Vec<Evicted> {
        let mut evicted = Vec::new();
        let Some(mut free) = self.meter.free_bytes() else {
            return evicted;
        };
        if free >= need {
            return evicted;
        }
        // 3033-bk7q: a host without ollama (Lemonade only) still gets the Lemonade pass below.
        let residents = self
            .llm
            .ps()
            .as_deref()
            .and_then(parse_ps)
            .unwrap_or_default();
        for r in residents {
            if free >= need {
                break;
            }
            let how = match self.policy {
                Policy::WaitForExpiry { max }
                    if r.expires_at.is_some_and(|at| {
                        (at - chrono::Utc::now())
                            .to_std()
                            .is_ok_and(|left| left <= max)
                    }) =>
                {
                    "waited"
                }
                _ => {
                    if let Err(e) = self.llm.unload(&r.name) {
                        tracing::warn!(model = %r.name, error = %e, "1957-emar: unload refused");
                        continue;
                    }
                    "evicted"
                }
            };
            if self.gone(&r.name, how == "waited") {
                evicted.push(Evicted {
                    name: r.name.clone(),
                    kind: "llm".into(),
                    vram_gb: gb(r.vram_bytes),
                    how,
                });
            }
            free = self
                .meter
                .free_bytes()
                .unwrap_or(free.saturating_add(r.vram_bytes));
        }
        if free < need && self.small_card() {
            self.unload_lemonade(need, free, &mut evicted);
        }
        evicted
    }

    fn small_card(&self) -> bool {
        self.meter
            .total_bytes()
            .is_some_and(|t| t < SMALL_CARD_BYTES)
    }

    /// The same arbiter, judging another card (3123-4nhd).
    pub fn measuring(&self, meter: Arc<dyn VramMeter>) -> Arbiter {
        Arbiter {
            llm: self.llm.clone(),
            meter,
            policy: self.policy,
            settle: self.settle,
        }
    }

    /// How much of the card a render must find free: what it asked for, else
    /// [`RENDER_NEED`], never more than half of a small card.
    pub fn render_need(&self, asked: Option<u64>) -> u64 {
        asked.unwrap_or_else(|| {
            self.meter
                .total_bytes()
                .map_or(RENDER_NEED, |t| RENDER_NEED.min(t / 2))
        })
    }

    /// Make room for a Blender render, and insist on it. [`Arbiter::admit`]
    /// lets an engine try with too little and report its own refusal; a render
    /// that runs the card out of memory does not fail, it can hang the NVIDIA
    /// driver and the desktop (macuahuitl 2026-12-29: 20 GB of 24 held by idle
    /// Lemonade models). So idle Lemonade models leave a card of any size, and
    /// a job that still does not fit is refused with the bytes that were free.
    /// A host that cannot measure is let through, as before.
    pub fn admit_render(&self, need: u64) -> Result<Vec<Evicted>, u64> {
        let mut evicted = self.admit(need);
        let Some(free) = self.meter.free_bytes() else {
            return Ok(evicted);
        };
        if free >= need {
            return Ok(evicted);
        }
        self.unload_lemonade(need, free, &mut evicted);
        // An unloaded model's process gives its memory back a moment later.
        let deadline = Instant::now() + self.settle;
        loop {
            match self.meter.free_bytes() {
                Some(free) if free < need => {
                    if evicted.is_empty() || Instant::now() >= deadline {
                        return Err(free);
                    }
                }
                _ => return Ok(evicted),
            }
            std::thread::sleep(Duration::from_millis(250));
        }
    }

    /// 3033-bk7q: unload idle Lemonade residents until the job fits with
    /// headroom (the 3019/3020 fit
    /// rule: need + max(1 GiB, free / 10)). Measured on lenovinha 2026-12-21: an
    /// idle Qwen3.5-4B held 6.7 GB of 8 and a studio job failed with "VRAM grow
    /// failed" while evicted_holders stayed empty. Chat models go before embedders;
    /// a model with a request in flight (busy or streaming) is never unloaded, and
    /// is re-checked right before its unload. Lemonade reloads a model on its next
    /// request, so chat is displaced for one job, never disabled. An image or
    /// studio job does this only on a card known to be under
    /// [`SMALL_CARD_BYTES`]; a render does it on any card.
    fn unload_lemonade(&self, need: u64, mut free: u64, evicted: &mut Vec<Evicted>) {
        let lem = lemonade();
        let Some(mut rs) = lem.health().as_deref().and_then(parse_lemonade_health) else {
            return;
        };
        rs.retain(|r| r.device == "gpu" || r.device.is_empty());
        rs.sort_by_key(|r| u8::from(r.kind != "llm"));
        for r in rs {
            if free >= need + SHARED_HEADROOM.max(free / 10) {
                break;
            }
            let busy_now = lem
                .health()
                .as_deref()
                .and_then(parse_lemonade_health)
                .is_none_or(|now| now.iter().any(|x| x.name == r.name && x.busy));
            if busy_now {
                tracing::info!(model = %r.name, "3033-bk7q: Lemonade resident is answering; not unloaded");
                continue;
            }
            if let Err(e) = lem.unload(&r.name) {
                tracing::warn!(model = %r.name, error = %e, "3033-bk7q: Lemonade unload refused");
                continue;
            }
            let deadline = Instant::now() + self.settle;
            let gone = loop {
                let still = lem
                    .health()
                    .as_deref()
                    .and_then(parse_lemonade_health)
                    .is_none_or(|now| now.iter().any(|x| x.name == r.name));
                if !still {
                    break true;
                }
                if Instant::now() >= deadline {
                    break false;
                }
                std::thread::sleep(Duration::from_millis(100));
            };
            let after = self.meter.free_bytes().unwrap_or(free);
            if gone {
                evicted.push(Evicted {
                    name: r.name.clone(),
                    kind: if r.kind.is_empty() {
                        "llm".into()
                    } else {
                        r.kind.clone()
                    },
                    vram_gb: gb(after.saturating_sub(free)),
                    how: "evicted",
                });
            }
            free = after;
        }
    }

    /// Whether `model` has left `/api/ps` within the settle time (or, when
    /// waiting, within its expiry plus the settle time).
    fn gone(&self, model: &str, waiting: bool) -> bool {
        let limit = match (waiting, self.policy) {
            (true, Policy::WaitForExpiry { max }) => max + self.settle,
            _ => self.settle,
        };
        let deadline = Instant::now() + limit;
        loop {
            let still = self
                .llm
                .ps()
                .as_deref()
                .and_then(parse_ps)
                .is_none_or(|rs| rs.iter().any(|r| r.name == model));
            if !still {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    /// 1972-phye: release a resident image engine when an LLM is resident and
    /// the two do not both fit. Event-driven only (a warm call, a gpu.status):
    /// no background poll (operator ruling polling-cadence-needs-operator-approval).
    /// Returns why it released, when it did.
    pub fn yield_image_engine(&self, ps: Option<&str>) -> Option<String> {
        crate::imagegen_warm::holder()?;
        let why = llm_crowded(ps?, self.meter.free_bytes())?;
        crate::imagegen_warm::release(&why);
        Some(why)
    }

    /// gpu.status: who holds the device and how much is free.
    pub fn status(&self) -> serde_json::Value {
        let ps = self.llm.ps();
        let released = self.yield_image_engine(ps.as_deref());
        let residents = ps.as_deref().and_then(parse_ps);
        let mut holders: Vec<serde_json::Value> = residents
            .iter()
            .flatten()
            .map(|r| serde_json::json!({ "name": r.name, "kind": "llm", "engine": "ollama", "vram_gb": gb(r.vram_bytes) }))
            .collect();
        // 2568-w65c: Lemonade's residents sit on the same device.
        let health = lemonade().health();
        let lemonade = health.as_deref().and_then(parse_lemonade_health);
        // The tray's figures in a Windows guest, else the ones read here.
        let memory = health
            .as_deref()
            .and_then(relayed_memory)
            .or_else(crate::gpu_memory::read);
        holders.extend(lemonade.iter().flatten().map(LemonadeResident::to_json));
        // 2778-zczq: the engines' live residents reconcile the router's book
        // (lanes come from the router's spans; see router_residency).
        let live: Option<Vec<(String, u64)>> =
            (residents.is_some() || lemonade.is_some()).then(|| {
                residents
                    .iter()
                    .flatten()
                    .map(|r| (r.name.clone(), r.vram_bytes / (1024 * 1024)))
                    .chain(lemonade.iter().flatten().map(|l| (l.name.clone(), 0)))
                    .collect()
            });
        let (residency, router_queue) = {
            let reports = crate::router_residency::collected_elsewhere();
            let book = crate::router_residency::residency();
            let mut book = book.lock().unwrap_or_else(|e| e.into_inner());
            book.observe_digest(&reports, live.is_some());
            book.reconcile_live(live.as_deref());
            (book.status(), book.queue_status(Instant::now()))
        };
        holders.extend(crate::imagegen_warm::holder());
        serde_json::json!({
            "released_image_engine": released,
            "holders": holders,
            // Not null: no GPU job starts until this computer restarts.
            "driver_fault": crate::nvidia::fault(),
            "inference_engine_answered": residents.is_some(),
            "lemonade_answered": lemonade.is_some(),
            "free_vram_gb": self
                .meter
                .free_bytes()
                .or_else(|| memory.as_ref().and_then(most_free_bytes))
                .map(gb),
            // 2918-gnyp: host RAM and per-GPU figures; null in a VM guest
            // whose tray relayed none.
            "memory": memory,
            // 2918-gnyp: image and studio jobs taking turns on the device.
            "gpu_jobs": jobs(gpu_queue()),
            // 2778-zczq: per-lane residents and the router's last refusal.
            "residency": residency,
            // 2918-gnyp: turns waiting for a model slot, as the routers last told.
            "router_queue": router_queue,
        })
    }

    /// gpu.unload_model: unload one resident model, through the queue so it
    /// never lands in the middle of another engine's job. Ollama's residents
    /// first, then Lemonade's (2568-w65c).
    pub fn unload_model(&self, model: &str) -> Result<serde_json::Value, String> {
        self.unload_model_as(model, Caller::Host)
    }

    /// [`Arbiter::unload_model`] on behalf of `caller`. A forge may unload an
    /// ollama resident (1957-emar) but never a Lemonade one: Lemonade's load
    /// and unload stay out of the forges' reach (relay ruling (b); 2568-w65c).
    pub fn unload_model_as(
        &self,
        model: &str,
        caller: Caller,
    ) -> Result<serde_json::Value, String> {
        let residents = self.llm.ps().as_deref().and_then(parse_ps);
        if let Some(r) = residents.iter().flatten().find(|r| r.name == model) {
            let _turn = wait_for_gpu(Some(0), &mut |_| {})?;
            self.llm.unload(model)?;
            if !self.gone(model, false) {
                return Err(format!(
                    "unload_unconfirmed: {model} is still listed by /api/ps"
                ));
            }
            return Ok(
                serde_json::json!({ "evicted": Evicted { name: r.name.clone(), kind: "llm".into(), vram_gb: gb(r.vram_bytes), how: "evicted" }.to_json() }),
            );
        }
        let lem = lemonade();
        let lres = lem.health().as_deref().and_then(parse_lemonade_health);
        if residents.is_none() && lres.is_none() {
            return Err("inference_unreachable: neither ollama (/api/ps) nor Lemonade (/api/v1/health) answered".into());
        }
        let Some(r) = lres.iter().flatten().find(|r| r.name == model) else {
            return Err(format!("not_resident: {model} holds no GPU memory now"));
        };
        if caller == Caller::Forge {
            return Err(format!(
                "host_only: {model} is a Lemonade model; only the tray or the operator unloads Lemonade models. \
                 Waiting does not change this. The tray frees the slot itself when a request needs it."
            ));
        }
        let _turn = wait_for_gpu(Some(0), &mut |_| {})?;
        lem.unload(model)?;
        let deadline = Instant::now() + self.settle;
        loop {
            let still = lem
                .health()
                .as_deref()
                .and_then(parse_lemonade_health)
                .is_none_or(|rs| rs.iter().any(|x| x.name == model));
            if !still {
                break;
            }
            if Instant::now() >= deadline {
                return Err(format!(
                    "unload_unconfirmed: {model} is still listed by Lemonade /api/v1/health"
                ));
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        Ok(
            serde_json::json!({ "evicted": { "name": r.name, "engine": "lemonade", "type": r.kind, "how": "evicted" } }),
        )
    }
}

// ---------------------------------------------------------------------------
// 2568-w65c: Lemonade beside ollama in the inference container (2555-xx2m).
// Its /api/v1/health lists every loaded model with its type and slot pool;
// it reports no per-model VRAM, so a Lemonade holder's vram_gb is null.
// Lemonade itself never refuses a load (it evicts silently, measured
// 2026-12-05), so the tray has to see its residents to arbitrate them.
// ---------------------------------------------------------------------------

/// Who asks the arbiter to unload. Every call through `call_tool` comes from a
/// forge's MCP lane socket (mcp_socket.rs), so it is [`Caller::Forge`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Caller {
    Forge,
    Host,
}

/// Lemonade's API, as the arbiter needs it.
pub trait LemonadeEngine: Send + Sync {
    /// The `/api/v1/health` body, or `None` when Lemonade could not be asked.
    fn health(&self) -> Option<String>;
    /// Unload one model: `POST /api/v1/unload {"model_name"}`.
    fn unload(&self, model: &str) -> Result<(), String>;
}

/// A model Lemonade holds.
#[derive(Clone, Debug, PartialEq)]
pub struct LemonadeResident {
    pub name: String,
    /// llm, embedding, reranking, image, ...
    pub kind: String,
    /// e.g. `standard/embedding`: the pool its slot limit counts in.
    pub slot_pool: String,
    pub device: String,
    pub busy: bool,
    /// The context it was loaded with, when Lemonade said (2918-gnyp).
    pub ctx: Option<u64>,
}

impl LemonadeResident {
    fn to_json(&self) -> serde_json::Value {
        serde_json::json!({
            "name": self.name, "kind": "llm", "engine": "lemonade", "type": self.kind,
            "slot_pool": self.slot_pool, "device": self.device, "busy": self.busy, "ctx": self.ctx, "vram_gb": null,
        })
    }
}

/// The loaded models in a Lemonade `/api/v1/health` body. `None` when the body
/// is not a health answer (could not ask is not "nothing resident").
pub fn parse_lemonade_health(body: &str) -> Option<Vec<LemonadeResident>> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let s = |m: &serde_json::Value, k: &str| {
        m.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string()
    };
    Some(
        v.get("all_models_loaded")?
            .as_array()?
            .iter()
            .filter(|m| m.get("loaded").and_then(|l| l.as_bool()).unwrap_or(true))
            .filter_map(|m| {
                let name = m.get("model_name")?.as_str()?.to_string();
                Some(LemonadeResident {
                    name,
                    kind: s(m, "type"),
                    slot_pool: s(m, "slot_pool"),
                    device: s(m, "device"),
                    busy: m.get("is_busy").and_then(|b| b.as_bool()).unwrap_or(false)
                        || m.get("is_streaming")
                            .and_then(|b| b.as_bool())
                            .unwrap_or(false),
                    // The relay's projection says ctx_size; lemond nests it.
                    ctx: m
                        .get("ctx_size")
                        .or_else(|| m.pointer("/recipe_options/ctx_size"))
                        .and_then(|c| c.as_u64()),
                })
            })
            .collect(),
    )
}

/// The host's memory as the tray's relay measured it (`tillandsias_memory` in
/// its `/health`, order 2918-gnyp); None when the body carries none.
fn relayed_memory(health: &str) -> Option<serde_json::Value> {
    let v: serde_json::Value = serde_json::from_str(health).ok()?;
    v.get("tillandsias_memory")
        .filter(|m| m.is_object())
        .cloned()
}

/// The most free memory any GPU in a memory block has; None when none says.
fn most_free_bytes(memory: &serde_json::Value) -> Option<u64> {
    memory
        .get("gpus")?
        .as_array()?
        .iter()
        .filter_map(|g| g.get("free_mib")?.as_u64())
        .max()
        .map(|mib| mib * 1024 * 1024)
}

/// Order 2918-gnyp: a VM guest's way to the HOST's Lemonade. The guest has no
/// inference container, only the tray's relay, reached through the socket of
/// any armed forge lane under `root` ([`crate::lemonade_lane::LANE_ROOT`]).
/// Read-only: the relay refuses `/unload`, so this never asks.
#[cfg(unix)]
pub struct RelayLemonade {
    root: std::path::PathBuf,
}

#[cfg(unix)]
impl RelayLemonade {
    pub fn at(root: impl Into<std::path::PathBuf>) -> Self {
        Self { root: root.into() }
    }

    fn ask(sock: &std::path::Path) -> Option<String> {
        use std::io::{Read, Write};
        let mut s = std::os::unix::net::UnixStream::connect(sock).ok()?;
        let wait = Some(Duration::from_secs(3));
        s.set_read_timeout(wait).ok()?;
        s.set_write_timeout(wait).ok()?;
        s.write_all(b"GET /api/v1/health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            .ok()?;
        let mut raw = Vec::new();
        s.take(64 * 1024).read_to_end(&mut raw).ok()?;
        let raw = String::from_utf8(raw).ok()?;
        let (head, body) = raw.split_once("\r\n\r\n")?;
        (head.split_whitespace().nth(1) == Some("200")).then(|| body.to_string())
    }
}

#[cfg(unix)]
impl LemonadeEngine for RelayLemonade {
    fn health(&self) -> Option<String> {
        std::fs::read_dir(&self.root)
            .ok()?
            .flatten()
            // A socket left by a dead lane refuses at once. One that accepts
            // and stays silent costs its timeout, so at most two are tried.
            .map(|lane| lane.path().join("relay.sock"))
            .filter(|s| s.exists())
            .take(2)
            .find_map(|s| Self::ask(&s))
    }
    fn unload(&self, model: &str) -> Result<(), String> {
        Err(format!(
            "host_only: {model} is on the host's Lemonade; only the tray or the operator unloads it"
        ))
    }
}

/// Production: the inference container's Lemonade, asked from inside it over
/// `podman exec` (a socket channel; the container publishes no port).
// Tests use a stub (default_lemonade), so only a non-test build constructs it.
#[cfg_attr(test, allow(dead_code))]
pub struct ContainerLemonade;

impl LemonadeEngine for ContainerLemonade {
    fn health(&self) -> Option<String> {
        let c = crate::accel_probe::resolve_inference_container()?;
        crate::accel_probe::inference_container_exec(
            &c,
            &[
                "curl",
                "-fsS",
                "--max-time",
                "2",
                "http://localhost:13305/api/v1/health",
            ],
        )
    }
    fn unload(&self, model: &str) -> Result<(), String> {
        let c = crate::accel_probe::resolve_inference_container()
            .ok_or("inference_unreachable: no inference container")?;
        let body = serde_json::json!({ "model_name": model }).to_string();
        crate::accel_probe::inference_container_exec(
            &c,
            &[
                "curl",
                "-fsS",
                "--max-time",
                "30",
                "-X",
                "POST",
                "-H",
                "Content-Type: application/json",
                "-d",
                &body,
                "http://localhost:13305/api/v1/unload",
            ],
        )
        .map(|_| ())
        .ok_or_else(|| format!("unload_failed: Lemonade refused to unload {model}"))
    }
}

/// Order 2609-kncz (task 4.1): the HOST's bare-metal lemond, used when
/// `lemonade_host` host mode is on. Talks HTTP to it by NAME
/// (`localhost:13305`), connecting only to a loopback resolution. Unload
/// stays host-only: this engine sits behind [`Arbiter::unload_model_as`],
/// which refuses [`Caller::Forge`] for every Lemonade resident, so a forge
/// lane never reaches `/api/v1/unload`.
///
/// @trace order:2609-kncz
#[cfg(target_os = "linux")]
pub struct HostLemonade {
    host: String,
    port: u16,
}

#[cfg(target_os = "linux")]
impl HostLemonade {
    /// The host lemond: `localhost:13305`.
    #[cfg_attr(test, allow(dead_code))]
    pub fn host_default() -> Self {
        Self::at(
            crate::lemonade_host::PROBE_HOST,
            crate::lemonade_host::PROBE_PORT,
        )
    }

    pub fn at(host: &str, port: u16) -> Self {
        Self {
            host: host.to_string(),
            port,
        }
    }

    fn call(
        &self,
        method: &str,
        path: &str,
        body: Option<&str>,
        secs: u64,
    ) -> Result<(u16, String), String> {
        crate::lemonade_host::http_call(
            &self.host,
            self.port,
            method,
            path,
            body,
            Duration::from_secs(secs),
        )
    }
}

#[cfg(target_os = "linux")]
impl LemonadeEngine for HostLemonade {
    fn health(&self) -> Option<String> {
        match self.call("GET", "/api/v1/health", None, 2) {
            Ok((200, body)) => Some(body),
            _ => None,
        }
    }
    fn unload(&self, model: &str) -> Result<(), String> {
        crate::model_load_spans::timed(
            crate::model_load_spans::Op::Unload,
            "arbiter",
            model,
            None,
            || {
                let body = serde_json::json!({ "model_name": model }).to_string();
                match self.call("POST", "/api/v1/unload", Some(&body), 30) {
                    Ok((200, _)) => Ok(()),
                    Ok((code, _)) => Err(format!(
                        "unload_failed: host Lemonade answered HTTP {code} unloading {model}"
                    )),
                    Err(e) => Err(format!("inference_unreachable: host Lemonade: {e}")),
                }
            },
        )
    }
}

fn lemonade_seam() -> &'static Mutex<Option<Arc<dyn LemonadeEngine>>> {
    static SEAM: OnceLock<Mutex<Option<Arc<dyn LemonadeEngine>>>> = OnceLock::new();
    SEAM.get_or_init(|| Mutex::new(None))
}

#[cfg(test)]
pub fn install_lemonade(e: Option<Arc<dyn LemonadeEngine>>) {
    *lemonade_seam().lock().unwrap_or_else(|e| e.into_inner()) = e;
}

/// The host's Lemonade (a fixture's when one is installed).
pub fn lemonade() -> Arc<dyn LemonadeEngine> {
    lemonade_seam()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
        .unwrap_or_else(default_lemonade)
}

/// `HostLemonade` in host mode (2609-kncz), `RelayLemonade` in a VM guest whose
/// tray armed the relay (2918-gnyp), `ContainerLemonade` otherwise.
/// The decision is cached (on 30 s, off 10 s) so gpu.* calls do not each probe.
#[cfg(not(test))]
fn default_lemonade() -> Arc<dyn LemonadeEngine> {
    #[cfg(target_os = "linux")]
    if matches!(
        crate::lemonade_host::cached_host_mode(),
        crate::lemonade_host::HostMode::On(_)
    ) {
        return Arc::new(HostLemonade::host_default());
    }
    #[cfg(unix)]
    if crate::lemonade_lane::armed() {
        return Arc::new(RelayLemonade::at(crate::lemonade_lane::LANE_ROOT));
    }
    Arc::new(ContainerLemonade)
}

/// Tests never reach a real container: an un-stubbed Lemonade cannot be asked.
#[cfg(test)]
fn default_lemonade() -> Arc<dyn LemonadeEngine> {
    struct Absent;
    impl LemonadeEngine for Absent {
        fn health(&self) -> Option<String> {
            None
        }
        fn unload(&self, _: &str) -> Result<(), String> {
            Err("inference_unreachable".into())
        }
    }
    Arc::new(Absent)
}

/// Production: the inference container's ollama, asked from inside it (the
/// enclave network is internal; the same path accel_probe uses for /api/ps).
pub struct ContainerOllama;

impl LlmEngine for ContainerOllama {
    fn ps(&self) -> Option<String> {
        let c = crate::accel_probe::resolve_inference_container()?;
        crate::accel_probe::inference_container_exec(
            &c,
            &[
                "curl",
                "-fsS",
                "--max-time",
                "2",
                "http://127.0.0.1:11434/api/ps",
            ],
        )
    }
    fn unload(&self, model: &str) -> Result<(), String> {
        let c = crate::accel_probe::resolve_inference_container()
            .ok_or("inference_unreachable: no inference container")?;
        let body = serde_json::json!({ "model": model, "keep_alive": 0 }).to_string();
        crate::accel_probe::inference_container_exec(
            &c,
            &[
                "curl",
                "-fsS",
                "--max-time",
                "30",
                "-X",
                "POST",
                "-d",
                &body,
                "http://127.0.0.1:11434/api/generate",
            ],
        )
        .map(|_| ())
        .ok_or_else(|| format!("unload_failed: ollama refused keep_alive=0 for {model}"))
    }
}

/// Production: nvidia-smi, else amdgpu's sysfs counters; `None` elsewhere.
pub struct HostVram;

impl VramMeter for HostVram {
    fn free_bytes(&self) -> Option<u64> {
        if let Some(out) =
            crate::nvidia::smi(&["--query-gpu=memory.free", "--format=csv,noheader,nounits"])
            && let Some(mib) = out
                .lines()
                .filter_map(|l| l.trim().parse::<u64>().ok())
                .max()
        {
            return Some(mib * 1024 * 1024);
        }
        let mem_available = std::fs::read_to_string("/proc/meminfo")
            .ok()
            .and_then(|m| mem_available_bytes(&m));
        free_bytes_at(std::path::Path::new("/sys"), mem_available)
    }

    /// nvidia-smi's largest card; `None` elsewhere (an unknown size never
    /// unloads a Lemonade resident, 3033-bk7q).
    fn total_bytes(&self) -> Option<u64> {
        crate::nvidia::smi(&["--query-gpu=memory.total", "--format=csv,noheader,nounits"])?
            .lines()
            .filter_map(|l| l.trim().parse::<u64>().ok())
            .max()
            .map(|mib| mib * 1024 * 1024)
    }
}

// ---------------------------------------------------------------------------
// 2568-rnzy: free GPU memory on an integrated GPU. Its models live in GTT,
// which is system RAM, so dedicated-VRAM free memory alone says nothing (the
// 780M reports a 3 GiB carveout and a 30 GiB GTT). The usable figure is the
// carveout left plus the GTT left, never more than the RAM actually free, less
// a reserve for the display the same GPU drives. A discrete card keeps
// VRAM total - used.
// ---------------------------------------------------------------------------

// One definition, shared with the relay's figure for a Windows host.
use tillandsias_lemonade_relay::memory::display_reserve_bytes;

/// `MemAvailable` from a /proc/meminfo body, in bytes.
pub fn mem_available_bytes(meminfo: &str) -> Option<u64> {
    let line = meminfo.lines().find(|l| l.starts_with("MemAvailable:"))?;
    let kib: u64 = line.split_whitespace().nth(1)?.parse().ok()?;
    Some(kib * 1024)
}

/// Free device memory from a sysfs root ("/sys", or a fixture tree), the
/// largest across amdgpu cards. `mem_available` caps an integrated GPU's GTT
/// share; unknown RAM leaves it uncapped.
pub fn free_bytes_at(sys: &std::path::Path, mem_available: Option<u64>) -> Option<u64> {
    let read = |p: &std::path::Path| -> Option<u64> {
        std::fs::read_to_string(p).ok()?.trim().parse().ok()
    };
    std::fs::read_dir(sys.join("class/drm"))
        .ok()?
        .flatten()
        .filter(|c| {
            let n = c.file_name().to_string_lossy().into_owned();
            n.starts_with("card") && !n.contains('-')
        })
        .filter_map(|card| {
            let dev = card.path().join("device");
            let vram = read(&dev.join("mem_info_vram_total"))?;
            let vram_free = vram.saturating_sub(read(&dev.join("mem_info_vram_used"))?);
            let ev = crate::accel_probe::GpuMemoryEvidence {
                vram_total: Some(vram),
                vis_vram_total: read(&dev.join("mem_info_vis_vram_total")),
                largest_prefetchable_bar: None,
            };
            if crate::accel_probe::memory_model_from_evidence(&ev) == Some("discrete") {
                return Some(vram_free);
            }
            let gtt = read(&dev.join("mem_info_gtt_total")).unwrap_or(0);
            let gtt_free = gtt.saturating_sub(read(&dev.join("mem_info_gtt_used")).unwrap_or(0));
            let gtt_free = mem_available.map_or(gtt_free, |m| gtt_free.min(m));
            let reserve = display_reserve_bytes(vram + gtt);
            Some((vram_free + gtt_free).saturating_sub(reserve))
        })
        .max()
}

fn arbiter_seam() -> &'static Mutex<Option<Arc<Arbiter>>> {
    static SEAM: OnceLock<Mutex<Option<Arc<Arbiter>>>> = OnceLock::new();
    SEAM.get_or_init(|| Mutex::new(None))
}

#[cfg(test)]
pub fn install_arbiter(a: Option<Arbiter>) {
    *arbiter_seam().lock().unwrap_or_else(|e| e.into_inner()) = a.map(Arc::new);
}

/// The host's arbiter (a fixture's when one is installed).
pub fn arbiter() -> Arc<Arbiter> {
    if let Some(a) = arbiter_seam()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
    {
        return a;
    }
    Arc::new(Arbiter {
        llm: Arc::new(ContainerOllama),
        meter: Arc::new(HostVram),
        policy: Policy::Evict,
        settle: Duration::from_secs(10),
    })
}

/// 1957-emar: the GPU tools. The unload goes through the arbiter (and the
/// queue), never to ollama directly, so the ledger of who holds the device
/// stays single.
pub fn tool_descriptors() -> Vec<serde_json::Value> {
    vec![
        serde_json::json!({
            "name": "gpu.forecast",
            "description": "An educated guess, before you start, of how this host will respond to loading a Lemonade model: fits (true/false against free GPU memory, null when unknown), would_evict (the model it would push out, or null), would_wait_seconds (0, or how long gpu.load_advice would hold it), expected {load_s, tok_s, docs_s} and confidence: measured (a row measured on this GPU and backend), interpolated (this GPU, backend unknown: a load_s_range) or unknown (never measured here; no numbers are invented). basis names the GPU, backend and source. Read-only and a dry run: it changes nothing and does not count as a load. Call it before a heavy model job; then call gpu.load_advice right before the load. With need_gb (and no model needed) it plans the room for a GPU job such as a render: room {fits, need_gb, free_gb, strategy, why, models}. strategy is none, evict (the job unloads ollama's models itself), pause (unload the model between turns, on memory shared with RAM), wait (that model is answering now), demote (discrete GPU) or unknown. It is only a plan: pause and demote are not carried out yet, by this tool or by the job.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "model": { "type": "string", "description": "The Lemonade model name, e.g. gpt-oss-20b-mxfp4-GGUF. Needed unless need_gb is given" },
                    "type": { "type": "string", "description": "Its pool type: llm (default), embedding, reranking, image, transcription, tts" },
                    "need_gb": { "type": "number", "description": "GB of GPU memory a job needs, e.g. 6" }
                }
            }
        }),
        serde_json::json!({
            "name": "gpu.load_advice",
            "description": "Ask BEFORE sending a request that names a Lemonade model which may not be loaded. Lemonade never refuses: a request for an unloaded model silently pushes another model out of its pool, and swapping models on a shared GPU can freeze the host. Answers {admit: true, evicts} (evicts names the model that will be pushed out, or null) or {admit: false, busy: true, reason, retry_after_seconds}. On busy, wait retry_after_seconds, then ask again; each repeated busy doubles your wait (2 s up to 120 s). Never fall back to a cloud model because of busy. A model already loaded, or a free slot, is always admitted. Read-only: it loads nothing.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "model": { "type": "string", "description": "The Lemonade model name, e.g. Qwen3-4B-Instruct-2507-GGUF" },
                    "type": { "type": "string", "description": "Its pool type: llm (default), embedding, reranking, image, transcription, tts" }
                },
                "required": ["model"]
            }
        }),
        serde_json::json!({
            "name": "gpu.status",
            "description": "Who holds this host's GPU memory and how much is free: holders [{name, kind: llm|image|studio, engine: ollama|lemonade, vram_gb}] (a Lemonade holder adds type, slot_pool, device, busy and ctx, the context it was loaded with; its vram_gb is null because Lemonade does not report it) and free_vram_gb (null when the host cannot measure it). memory, when not null, is what the host itself measured: ram {total_mib, free_mib} and gpus [{kind, total_mib, used_mib, free_mib}]; kind unified means the GPU shares system RAM, and free_mib is then never more than the free RAM, less display_reserve_mib. A figure that could not be read is null, with a reason: do not treat it as zero. driver_fault, when not null, says the NVIDIA driver is damaged or stuck: no GPU job starts until the computer restarts, so tell the operator and do not retry. gpu_jobs {running, waiting, need_gb} counts the image, studio and Blender jobs taking turns on the GPU; need_gb {running, waiting} lists the GB each needs in the order they run (at most 8 waiting; null when a job did not say). router_queue {waiting, models [{model, waiting, age_s}]} counts the chat turns waiting for a model slot, as each forge's router last told when a turn finished, age_s seconds ago; waiting is null, with a reason, when none did in the last 15 minutes. image.generate and studio.run_workflow evict a resident LLM themselves when they need the room, and say so in evicted_holders. A resident image engine is listed (kind image) and is released here, reported in released_image_engine, when a resident LLM is spilled off the GPU or free VRAM is under 1 GiB. residency (2778-zczq) lists the router's resident models per lane (main, experts; an unknown-lane model is listed as main), room_mib, and last_refusal {model, lane, reason: would-evict-main|does-not-fit|not-experts-lane|not-in-plan|engine-refused, why, remedy}: Experts loads never evict the main model.",
            "inputSchema": { "type": "object", "properties": {} }
        }),
        serde_json::json!({
            "name": "gpu.unload_model",
            "description": "Unload one resident model from the GPU now (ollama keep_alive 0). A Lemonade model (engine lemonade in gpu.status) is refused host_only: only the tray or the operator unloads those. waiting its turn behind any running image job. The inference engine loads it back on its next request.",
            "inputSchema": {
                "type": "object",
                "properties": { "model": { "type": "string", "description": "A holder name from gpu.status, e.g. qwen2.5:14b" } },
                "required": ["model"]
            }
        }),
    ]
}

/// 2568-ghcn: `gpu.load_advice` for `lane` (the caller's project lane). Reads
/// Lemonade's residents now (no poll) and asks [`crate::load_admission`].
pub fn load_advice(lane: &str, args: &serde_json::Value) -> Result<serde_json::Value, String> {
    lemonade_decision(lane, args, true).map(|(advice, ..)| advice.to_json())
}

/// The admission decision for `args` on `lane`, from Lemonade's residents now.
/// `record` false is a dry run: the host state is not changed (gpu.forecast).
/// Also returns the backend Lemonade is using (if any model is loaded), the
/// model name and the host's free GPU memory when a tray relayed it.
fn lemonade_decision(
    lane: &str,
    args: &serde_json::Value,
    record: bool,
) -> Result<
    (
        crate::load_admission::Advice,
        Option<String>,
        String,
        Option<u64>,
    ),
    String,
> {
    let model = args
        .get("model")
        .and_then(|m| m.as_str())
        .map(str::trim)
        .filter(|m| !m.is_empty())
        .ok_or("bad_request: needs model (the Lemonade model name you are about to use)")?;
    let kind = args.get("type").and_then(|t| t.as_str()).unwrap_or("llm");
    let health = lemonade()
        .health()
        .ok_or("inference_unreachable: Lemonade did not answer /api/v1/health")?;
    let resident = parse_lemonade_health(&health)
        .ok_or("inference_unreachable: Lemonade's /api/v1/health was not a health answer")?;
    let pool = resident
        .iter()
        .find(|r| r.kind == kind)
        .map(|r| r.slot_pool.clone())
        .unwrap_or_else(|| format!("standard/{kind}"));
    let max = crate::load_admission::pool_max(&health, kind).unwrap_or(1);
    let slots: Vec<crate::load_admission::Slot> = resident
        .iter()
        .map(|r| crate::load_admission::Slot {
            name: r.name.clone(),
            pool: r.slot_pool.clone(),
            busy: r.busy,
        })
        .collect();
    let backend = serde_json::from_str::<serde_json::Value>(&health)
        .ok()
        .and_then(|v| {
            v.get("all_models_loaded")?
                .as_array()?
                .iter()
                .find_map(|m| {
                    m.pointer("/recipe_options/llamacpp_backend")?
                        .as_str()
                        .map(str::to_string)
                })
        });
    let mut host = crate::load_admission::host()
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let advice = if record {
        host.advise(lane, model, &pool, max, &slots, Instant::now())
    } else {
        host.clone()
            .advise(lane, model, &pool, max, &slots, Instant::now())
    };
    let free = relayed_memory(&health).as_ref().and_then(most_free_bytes);
    Ok((advice, backend, model.to_string(), free))
}

/// 2568-tyqn: gpu.forecast. A dry run of gpu.load_advice plus the measured table.
/// With `need_gb` it also plans the room for a GPU job of that size (2918-ciqi).
pub fn forecast(lane: &str, args: &serde_json::Value) -> Result<serde_json::Value, String> {
    let Some(need) = args.get("need_gb").filter(|n| !n.is_null()) else {
        return load_forecast(lane, args);
    };
    let need = need
        .as_f64()
        .filter(|n| *n > 0.0 && *n <= 4096.0)
        .ok_or("bad_request: need_gb is the GB the GPU job needs, above 0 and at most 4096")?;
    let mut out = match args.get("model") {
        Some(_) => load_forecast(lane, args)?,
        None => serde_json::json!({}),
    };
    out["room"] = room((need * GB) as u64);
    Ok(out)
}

/// How this host would make room for a GPU job of `need` bytes, sampled now.
fn room(need: u64) -> serde_json::Value {
    let health = lemonade().health();
    let residents = health.as_deref().and_then(parse_lemonade_health);
    let memory = health
        .as_deref()
        .and_then(relayed_memory)
        .or_else(crate::gpu_memory::read);
    let arb = arbiter();
    let ollama = arb.llm.ps().as_deref().and_then(parse_ps);
    crate::gpu_room::plan(&crate::gpu_room::Inputs {
        need,
        memory: memory.as_ref(),
        free_bytes: arb.meter.free_bytes(),
        evictable: ollama.iter().flatten().map(|r| r.vram_bytes).sum(),
        residents: residents.as_deref(),
    })
}

fn load_forecast(lane: &str, args: &serde_json::Value) -> Result<serde_json::Value, String> {
    let (advice, backend, model, relayed_free) = lemonade_decision(lane, args, false)?;
    let ids = crate::forecast::gpu_ids_at(std::path::Path::new("/sys"));
    Ok(crate::forecast::forecast(
        &crate::forecast::table(),
        &crate::forecast::Inputs {
            model: &model,
            backend: backend.as_deref(),
            gpu_ids: &ids,
            free_bytes: arbiter().meter.free_bytes().or(relayed_free),
            advice: &advice,
        },
    ))
}

/// Dispatch one GPU tool; `None` when `name` is not one.
pub fn call_tool(
    name: &str,
    args: &serde_json::Value,
) -> Option<Result<serde_json::Value, String>> {
    match name {
        "gpu.status" => Some(Ok(arbiter().status())),
        "gpu.unload_model" => Some(match args.get("model").and_then(|m| m.as_str()) {
            // The forge lane: a Lemonade resident is refused host_only.
            Some(m) if !m.trim().is_empty() => arbiter().unload_model_as(m.trim(), Caller::Forge),
            _ => Err(
                "bad_request: gpu.unload_model needs model (a holder name from gpu.status)".into(),
            ),
        }),
        _ => None,
    }
}
/// 1957-emar: sd.cpp's out-of-memory, typed. Carries what the engine said it
/// had and needed, and who held the device at the time.
#[derive(Clone, Debug, PartialEq)]
pub struct GpuOutOfMemory {
    pub free_mb: f64,
    pub need_mb: f64,
    pub holders: Option<String>,
}

impl GpuOutOfMemory {
    /// From an engine log: "... reported free 1179 MB ... need 1343.65 MB".
    pub fn from_engine_log(log: &str, holders: Option<String>) -> Option<Self> {
        let num_after = |line: &str, key: &str| -> Option<f64> {
            let rest = &line[line.find(key)? + key.len()..];
            let n: String = rest
                .trim_start()
                .chars()
                .take_while(|c| c.is_ascii_digit() || *c == '.')
                .collect();
            n.parse().ok()
        };
        // The free figure and the need may share a line or not; the need is
        // the first "need <n>" at or after the free line.
        let at = log.find("reported free")?;
        let tail = &log[at..];
        let free_mb = num_after(tail, "reported free")?;
        let need_mb = tail
            .match_indices("need")
            .find_map(|(i, _)| num_after(&tail[i..], "need"))?;
        Some(Self {
            free_mb,
            need_mb,
            holders,
        })
    }
}

impl std::fmt::Display for GpuOutOfMemory {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let who = self.holders.as_deref().map_or_else(
            || "not known (nvidia-smi could not say; an inference container such as ollama is the usual one)".to_string(),
            |h| h.replace('\n', "; "),
        );
        write!(
            f,
            "gpu_out_of_memory: the engine had {:.0} MB free and needed {:.0} MB; held by: {who}. \
             gpu.status lists the holders and gpu.unload_model frees one",
            self.free_mb, self.need_mb
        )
    }
}
#[cfg(test)]
mod tests {
    use super::*;

    /// The engine's VRAM refusal names who holds the device.
    #[test]
    fn a_vram_refusal_names_the_holders() {
        let log = "model manager memory on Vulkan0: reported free 180.38 MB / total 24564.00 MB\n\
                   cannot make enough memory available";
        let e = explain_engine_failure(
            &format!("engine_failed: sd-cli exited 1\n{log}"),
            Some("1234, ollama, 23900 MiB".into()),
        );
        assert!(e.starts_with("gpu_memory_busy:"), "{e}");
        assert!(e.contains("ollama"), "{e}");
        let e = explain_engine_failure("engine_failed: sd-cli exited 139", None);
        assert!(e.starts_with("engine_failed:"), "{e}");
        assert!(e.contains("crashed"), "a segfault says so: {e}");
        // ComfyUI's wording of the same failure.
        let e = explain_engine_failure(
            "engine_failed: torch.OutOfMemoryError: CUDA out of memory",
            None,
        );
        assert!(e.starts_with("gpu_memory_busy:"), "{e}");
    }

    // ---- 1957-emar: the arbiter, against a stub ollama on a real socket ----

    use std::io::{BufRead, BufReader, Read as _, Write as _};
    use std::net::{TcpListener, TcpStream};
    use std::sync::Arc;

    const GIB: u64 = 1024 * 1024 * 1024;

    /// A stub ollama: `/api/ps` lists what it holds, `POST /api/generate`
    /// with keep_alive 0 unloads a model, and any other generate loads it
    /// back (ollama's reload on demand). Every request is recorded.
    struct StubOllama {
        addr: String,
        resident: Arc<Mutex<Vec<(String, u64)>>>,
        calls: Arc<Mutex<Vec<String>>>,
    }

    impl StubOllama {
        fn start(model: &str, vram: u64) -> Self {
            Self::start_expiring(model, vram, None)
        }

        /// As [`StubOllama::start`]; with `expiry`, the model's keep_alive
        /// runs out that far from now and the stub drops it then, as ollama does.
        fn start_expiring(model: &str, vram: u64, expiry: Option<Duration>) -> Self {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let addr = listener.local_addr().unwrap().to_string();
            let resident = Arc::new(Mutex::new(vec![(model.to_string(), vram)]));
            let calls = Arc::new(Mutex::new(Vec::new()));
            let expires_at = expiry.map_or_else(
                || "2099-01-01T00:00:00Z".to_string(),
                |d| (chrono::Utc::now() + chrono::Duration::from_std(d).unwrap()).to_rfc3339(),
            );
            if let Some(d) = expiry {
                let r = resident.clone();
                std::thread::spawn(move || {
                    std::thread::sleep(d);
                    r.lock().unwrap().clear();
                });
            }
            let (r, c) = (resident.clone(), calls.clone());
            std::thread::spawn(move || {
                for stream in listener.incoming().flatten() {
                    let (r, c, e) = (r.clone(), c.clone(), expires_at.clone());
                    std::thread::spawn(move || serve_stub(stream, &r, &c, &e));
                }
            });
            Self {
                addr,
                resident,
                calls,
            }
        }
        fn held(&self) -> u64 {
            self.resident.lock().unwrap().iter().map(|(_, b)| b).sum()
        }
    }

    fn serve_stub(
        stream: TcpStream,
        resident: &Mutex<Vec<(String, u64)>>,
        calls: &Mutex<Vec<String>>,
        expires_at: &str,
    ) {
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut head = String::new();
        reader.read_line(&mut head).unwrap();
        let mut len = 0usize;
        loop {
            let mut h = String::new();
            reader.read_line(&mut h).unwrap();
            if h.trim().is_empty() {
                break;
            }
            if let Some(v) = h.to_ascii_lowercase().strip_prefix("content-length:") {
                len = v.trim().parse().unwrap();
            }
        }
        let mut body = vec![0; len];
        reader.read_exact(&mut body).unwrap();
        let body = String::from_utf8(body).unwrap();
        calls
            .lock()
            .unwrap()
            .push(format!("{} {body}", head.trim()));
        let reply = if head.starts_with("GET /api/ps") {
            let models: Vec<serde_json::Value> = resident
                .lock()
                .unwrap()
                .iter()
                .map(|(n, b)| {
                    serde_json::json!({"name": n, "model": n, "size": b, "size_vram": b,
                                                 "expires_at": expires_at})
                })
                .collect();
            serde_json::json!({ "models": models }).to_string()
        } else {
            let req: serde_json::Value = serde_json::from_str(&body).unwrap();
            let model = req["model"].as_str().unwrap().to_string();
            let mut r = resident.lock().unwrap();
            r.retain(|(n, _)| *n != model);
            if req["keep_alive"] != 0 {
                r.push((model, 22 * GIB)); // reload on demand
            }
            "{\"done\":true}".to_string()
        };
        let mut s = stream;
        let _ = write!(
            s,
            "HTTP/1.1 200 OK\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{reply}",
            reply.len()
        );
    }

    fn http(addr: &str, method: &str, path: &str, body: &str) -> Option<String> {
        let mut s = TcpStream::connect(addr).ok()?;
        write!(s, "{method} {path} HTTP/1.1\r\nhost: x\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}", body.len()).ok()?;
        let mut out = String::new();
        s.read_to_string(&mut out).ok()?;
        Some(out.split_once("\r\n\r\n")?.1.to_string())
    }

    /// The arbiter's LLM seam over the stub's real HTTP API.
    struct HttpOllama(String);
    impl LlmEngine for HttpOllama {
        fn ps(&self) -> Option<String> {
            http(&self.0, "GET", "/api/ps", "")
        }
        fn unload(&self, model: &str) -> Result<(), String> {
            let body = serde_json::json!({ "model": model, "keep_alive": 0 }).to_string();
            http(&self.0, "POST", "/api/generate", &body)
                .map(|_| ())
                .ok_or("unreachable".into())
        }
    }

    /// A 24 GiB device: free is whatever the stub LLM does not hold.
    struct Device(Arc<Mutex<Vec<(String, u64)>>>);
    impl VramMeter for Device {
        fn free_bytes(&self) -> Option<u64> {
            Some(24 * GIB - self.0.lock().unwrap().iter().map(|(_, b)| b).sum::<u64>())
        }
    }

    /// An image engine that fails the way sd.cpp did on macuahuitl when the
    /// device is short, and draws otherwise.
    struct NeedsVram {
        device: Device,
        need: u64,
    }
    impl crate::imagegen_tool::Engine for NeedsVram {
        fn generate(
            &self,
            job: &crate::imagegen_tool::Job,
            out_dir: &std::path::Path,
            names: &[String],
            _progress: &mut dyn FnMut(crate::imagegen_tool::Progress),
        ) -> Result<crate::imagegen_tool::EngineOut, String> {
            let free = self.device.free_bytes().unwrap();
            if free < self.need {
                return Err(format!(
                    "engine_failed: sd-cli exited 139\nmodel manager memory on Vulkan0: reported free {} MB, need {} MB\ncorrupted double-linked list",
                    free / (1024 * 1024),
                    self.need / (1024 * 1024)
                ));
            }
            for n in names {
                image::RgbImage::new(job.width, job.height)
                    .save(out_dir.join(n))
                    .map_err(|e| e.to_string())?;
            }
            Ok(crate::imagegen_tool::EngineOut {
                timings: Default::default(),
                backend: "vulkan".into(),
                first_use: false,
            })
        }
    }

    /// 1957-emar verifiable closure. Pre-fix: FAILS (nothing asked ollama to
    /// unload; the engine OOMed into exit 139 with a resident LLM).
    #[test]
    fn an_image_job_evicts_a_resident_llm_and_runs() {
        // 2719-rwu6: the arbiter also reads the lemonade seam, which the
        // lemonade tests install under this lock (1/20 at 32 threads saw a
        // stub Lemonade here and no LLM eviction). Same order as the others.
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let _g = crate::imagegen_tool::SEAM_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        crate::imagegen_consent::reset_for_test();
        let ollama = StubOllama::start("qwen2.5:14b", 22 * GIB);
        install_arbiter(Some(Arbiter {
            llm: Arc::new(HttpOllama(ollama.addr.clone())),
            meter: Arc::new(Device(ollama.resident.clone())),
            policy: Policy::Evict,
            settle: Duration::from_secs(2),
        }));
        let scratch =
            tempfile::tempdir_in(std::env::current_exe().unwrap().parent().unwrap()).unwrap();
        crate::imagegen_tool::install_seam(Some(crate::imagegen_tool::Seam {
            engine: Arc::new(NeedsVram {
                device: Device(ollama.resident.clone()),
                need: 3 * GIB,
            }),
            scratch_root: scratch.path().to_path_buf(),
            ceiling: "I0".into(),
            // 1973-prvc: pinned (as 1967-seam), so the test never reads the host's
            // real model cache; a host without I0 answered consent_required.
            present: Some(vec!["I0".into()]),
        }));
        let r = crate::imagegen_tool::call(
            "emar-proj",
            "lane0",
            &serde_json::json!({"prompt": "a fox", "width": 64, "height": 64, "seed": 1}),
            &mut |_| {},
        );
        crate::imagegen_tool::install_seam(None);
        install_arbiter(None);
        let r = r.expect("the job runs once the LLM is evicted");
        let ev = &r["evicted_holders"];
        assert_eq!(ev[0]["name"], "qwen2.5:14b", "{r}");
        assert_eq!(ev[0]["kind"], "llm");
        assert_eq!(ev[0]["how"], "evicted");
        assert!(ev[0]["vram_gb"].as_f64().is_some_and(|g| g > 20.0), "{r}");
        let calls = ollama.calls.lock().unwrap().clone();
        assert!(
            calls.iter().any(|c| c.starts_with("POST /api/generate")
                && c.contains("\"keep_alive\":0")
                && c.contains("qwen2.5:14b")),
            "the arbiter asked ollama to unload: {calls:?}"
        );
        // Inference is displaced for one job, not disabled: its next request
        // reloads the model, and the arbiter left nothing that prevents it.
        assert_eq!(ollama.held(), 0);
        http(
            &ollama.addr,
            "POST",
            "/api/generate",
            r#"{"model":"qwen2.5:14b","prompt":"hi"}"#,
        )
        .unwrap();
        assert_eq!(ollama.held(), 22 * GIB, "ollama reloads on demand");
    }

    /// A job that fits, or a host that cannot measure, displaces nothing.
    #[test]
    fn the_arbiter_leaves_the_llm_alone_when_the_job_fits_or_free_is_unknown() {
        struct Unknown;
        impl VramMeter for Unknown {
            fn free_bytes(&self) -> Option<u64> {
                None
            }
        }
        let ollama = StubOllama::start("small:1b", GIB);
        let fits = Arbiter {
            llm: Arc::new(HttpOllama(ollama.addr.clone())),
            meter: Arc::new(Device(ollama.resident.clone())),
            policy: Policy::Evict,
            settle: Duration::from_secs(1),
        };
        assert!(fits.admit(3 * GIB).is_empty());
        let blind = Arbiter {
            meter: Arc::new(Unknown),
            ..fits
        };
        assert!(blind.admit(30 * GIB).is_empty());
        assert_eq!(ollama.held(), GIB);
        assert!(
            !ollama
                .calls
                .lock()
                .unwrap()
                .iter()
                .any(|c| c.starts_with("POST"))
        );
    }

    /// The wait policy: a model whose keep_alive runs out within `max` is
    /// waited for, never unloaded; one that would outlast `max` is evicted.
    #[test]
    fn the_wait_policy_waits_for_a_near_expiry_and_evicts_a_far_one() {
        let near =
            StubOllama::start_expiring("qwen2.5:14b", 22 * GIB, Some(Duration::from_millis(800)));
        let wait = Arbiter {
            llm: Arc::new(HttpOllama(near.addr.clone())),
            meter: Arc::new(Device(near.resident.clone())),
            policy: Policy::WaitForExpiry {
                max: Duration::from_secs(5),
            },
            settle: Duration::from_secs(2),
        };
        let ev = wait.admit(3 * GIB);
        assert_eq!(ev.len(), 1, "{ev:?}");
        assert_eq!(ev[0].how, "waited");
        assert!(
            !near
                .calls
                .lock()
                .unwrap()
                .iter()
                .any(|c| c.starts_with("POST")),
            "waiting never unloads"
        );

        let far = StubOllama::start("qwen2.5:14b", 22 * GIB);
        let evict = Arbiter {
            llm: Arc::new(HttpOllama(far.addr.clone())),
            meter: Arc::new(Device(far.resident.clone())),
            ..wait
        };
        let ev = evict.admit(3 * GIB);
        assert_eq!(ev.len(), 1, "{ev:?}");
        assert_eq!(ev[0].how, "evicted");
    }

    /// 1972-phye: what counts as an LLM crowding the image engine.
    #[test]
    fn an_llm_crowds_the_image_engine_only_on_a_measured_shortfall() {
        let ps = |size: u64, vram: u64| {
            serde_json::json!({"models":[{"name":"qwen2.5:14b","size":size,"size_vram":vram}]})
                .to_string()
        };
        let spilled = llm_crowded(&ps(9 * GIB, 6 * GIB), None).unwrap();
        assert!(spilled.contains("partly on the GPU"), "{spilled}");
        assert!(llm_crowded(&ps(9 * GIB, 9 * GIB), Some(GIB / 2)).is_some());
        assert_eq!(
            llm_crowded(&ps(9 * GIB, 9 * GIB), None),
            None,
            "unknown free is not a shortfall"
        );
        assert_eq!(llm_crowded(&ps(9 * GIB, 9 * GIB), Some(4 * GIB)), None);
        assert_eq!(
            llm_crowded("{\"models\":[]}", Some(0)),
            None,
            "no LLM, nothing to yield to"
        );
        assert_eq!(llm_crowded("not json", Some(0)), None);
        // MEASURED on yoga 2026-11-03: ollama dropped the 840M iGPU, so
        // qwen2.5:0.5b ran with size_vram 0 beside 0.21 GB free carve-out.
        // It holds no VRAM: not a reason to release the image engine.
        assert_eq!(
            llm_crowded(&ps(578_331_605, 0), Some(GIB / 5)),
            None,
            "a CPU-only model crowds nothing"
        );
    }

    /// 1972-phye criterion 1 (re-scoped, coordinator 2026-11-03): an LLM that
    /// crowds the device makes gpu.status release the resident image engine,
    /// with no background poll; one that fits leaves it listed. Red before
    /// 1972-phye: nothing released it (the engine stayed until its TTL).
    #[test]
    fn a_crowding_llm_releases_the_resident_image_engine_on_gpu_status() {
        use crate::imagegen_warm::test_seam;
        let _l = test_seam::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // 2719-rwu6: a studio job releases the warm image engine
        // (studio_tool: "a studio job takes the GPU"), and the studio tests
        // run jobs under their own seam lock, not this one; 1/20 at 32 threads
        // saw the resident engine vanish between install and status().
        let _s = crate::studio_tool::SEAM_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let arbiter = |ollama: &StubOllama| Arbiter {
            llm: Arc::new(HttpOllama(ollama.addr.clone())),
            meter: Arc::new(Device(ollama.resident.clone())),
            policy: Policy::Evict,
            settle: Duration::from_secs(2),
        };

        let fits = StubOllama::start("qwen2.5:3b", 3 * GIB);
        test_seam::install_resident("tillandsias-imagegen-warm-fits");
        let s = arbiter(&fits).status();
        assert!(s["released_image_engine"].is_null(), "{s}");
        assert!(
            s["holders"]
                .as_array()
                .unwrap()
                .iter()
                .any(|h| h["kind"] == "image"),
            "an engine that fits beside the LLM stays listed: {s}"
        );

        let big = StubOllama::start("qwen2.5:32b", 23 * GIB + GIB / 2);
        let s = arbiter(&big).status();
        assert!(
            s["released_image_engine"]
                .as_str()
                .is_some_and(|w| w.contains("qwen2.5:32b")),
            "{s}"
        );
        assert!(
            !s["holders"]
                .as_array()
                .unwrap()
                .iter()
                .any(|h| h["kind"] == "image"),
            "{s}"
        );
        assert!(crate::imagegen_warm::holder().is_none());
        let stopped = test_seam::STOPPED.lock().unwrap().clone();
        assert!(
            stopped.contains(&"tillandsias-imagegen-warm-fits".to_string()),
            "{stopped:?}"
        );
        assert_eq!(big.held(), 23 * GIB + GIB / 2, "the LLM is left alone");
    }

    /// gpu.status names the holder; gpu.unload_model goes through the arbiter.
    /// 2568-w65c: a real lemond 2026.48.3 health entry (memo, 2026-12-05), trimmed.
    const LEMONADE_HEALTH: &str = r#"{"all_models_loaded":[{"model_name":"Qwen3-Embedding-0.6B-GGUF","type":"embedding","slot_pool":"standard/embedding","device":"gpu","loaded":true,"is_busy":false,"is_streaming":false,"backend_url":"http://127.0.0.1:8001/v1"}],"max_models":{"embedding":1,"llm":1},"model_loaded":"Qwen3-Embedding-0.6B-GGUF","status":"ok"}"#;

    struct StubLemonade(Mutex<Vec<String>>);
    impl LemonadeEngine for StubLemonade {
        fn health(&self) -> Option<String> {
            let names = self.0.lock().unwrap();
            let items: Vec<String> = names
                .iter()
                .map(|n| format!(r#"{{"model_name":"{n}","type":"embedding","slot_pool":"standard/embedding","device":"gpu","loaded":true,"is_busy":false}}"#))
                .collect();
            Some(format!(
                r#"{{"all_models_loaded":[{}],"status":"ok"}}"#,
                items.join(",")
            ))
        }
        fn unload(&self, model: &str) -> Result<(), String> {
            self.0.lock().unwrap().retain(|n| n != model);
            Ok(())
        }
    }

    /// 3033-bk7q: a Lemonade holding models of known size on a card of `total`
    /// bytes; `busy` names the models with a request in flight.
    struct SizedLemonade {
        held: Mutex<Vec<(String, &'static str, u64)>>,
        busy: Mutex<Vec<String>>,
        unloads: Mutex<Vec<String>>,
    }
    impl LemonadeEngine for SizedLemonade {
        fn health(&self) -> Option<String> {
            let busy = self.busy.lock().unwrap();
            let items: Vec<String> = self
                .held
                .lock()
                .unwrap()
                .iter()
                .map(|(n, t, _)| {
                    format!(
                        r#"{{"model_name":"{n}","type":"{t}","device":"gpu","is_busy":{}}}"#,
                        busy.contains(n)
                    )
                })
                .collect();
            Some(format!(r#"{{"all_models_loaded":[{}]}}"#, items.join(",")))
        }
        fn unload(&self, model: &str) -> Result<(), String> {
            self.unloads.lock().unwrap().push(model.into());
            self.held.lock().unwrap().retain(|(n, _, _)| n != model);
            Ok(())
        }
    }
    struct SizedCard(Arc<SizedLemonade>, Option<u64>);
    impl VramMeter for SizedCard {
        fn free_bytes(&self) -> Option<u64> {
            let total = self.1.unwrap_or(8 * GIB);
            Some(
                total
                    - self
                        .0
                        .held
                        .lock()
                        .unwrap()
                        .iter()
                        .map(|(_, _, b)| b)
                        .sum::<u64>(),
            )
        }
        fn total_bytes(&self) -> Option<u64> {
            self.1
        }
    }
    struct NoOllama;
    impl LlmEngine for NoOllama {
        fn ps(&self) -> Option<String> {
            None
        }
        fn unload(&self, _: &str) -> Result<(), String> {
            Err("no ollama".into())
        }
    }

    fn lenovinha_lemonade(busy: &[&str]) -> Arc<SizedLemonade> {
        Arc::new(SizedLemonade {
            // measured on lenovinha 2026-12-21: 6.7 GB chat, 0.54 GB embedder, 8 GB card
            held: Mutex::new(vec![
                ("Qwen3-Embedding-4B-GGUF".into(), "embedding", 540 << 20),
                ("Qwen3.5-4B-MTP-GGUF".into(), "llm", 6740 << 20),
            ]),
            busy: Mutex::new(busy.iter().map(|s| s.to_string()).collect()),
            unloads: Mutex::new(vec![]),
        })
    }

    fn arbiter_on(lem: &Arc<SizedLemonade>, total: Option<u64>) -> Arbiter {
        install_lemonade(Some(lem.clone()));
        Arbiter {
            llm: Arc::new(NoOllama),
            meter: Arc::new(SizedCard(lem.clone(), total)),
            policy: Policy::Evict,
            settle: Duration::from_millis(300),
        }
    }

    /// 3033-bk7q arm 1: on linux-next before this row evicted_holders stayed
    /// empty and the studio job failed with "VRAM grow failed".
    #[test]
    fn a_studio_job_on_a_small_card_unloads_the_idle_lemonade_chat_model() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let lem = lenovinha_lemonade(&[]);
        let ev = arbiter_on(&lem, Some(8 * GIB)).admit(4 * GIB);
        install_lemonade(None);
        assert_eq!(ev.len(), 1, "{ev:?}");
        assert_eq!(
            ev[0].name, "Qwen3.5-4B-MTP-GGUF",
            "the chat model goes first"
        );
        assert!(ev[0].vram_gb > 6.0, "{ev:?}");
        // 3042-ramx: the holder's own Lemonade type, never a blanket "llm".
        assert_eq!(ev[0].to_json()["kind"], "llm");
        assert_eq!(
            *lem.unloads.lock().unwrap(),
            ["Qwen3.5-4B-MTP-GGUF"],
            "the embedder stays: the job already fits"
        );
    }

    /// macuahuitl 2026-12-29: 24 GB, idle chat models holding 20 of them. The
    /// render unloads them although the card is large, and keeps the embedder.
    #[test]
    fn a_render_unloads_idle_models_on_a_large_card() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let lem = Arc::new(SizedLemonade {
            held: Mutex::new(vec![
                ("embedder".into(), "embedding", GIB),
                ("chat".into(), "llm", 20 * GIB),
            ]),
            busy: Mutex::new(vec![]),
            unloads: Mutex::new(vec![]),
        });
        let a = arbiter_on(&lem, Some(24 * GIB));
        let need = a.render_need(None);
        assert_eq!(need, RENDER_NEED);
        let ev = a.admit_render(need);
        // Room enough: nothing more is unloaded.
        let again = a.admit_render(need);
        install_lemonade(None);
        assert_eq!(ev.unwrap()[0].name, "chat");
        assert_eq!(again, Ok(vec![]));
        assert_eq!(*lem.unloads.lock().unwrap(), ["chat"]);
    }

    /// A render that does not fit is refused, not tried: here the model is
    /// answering a request, so it stays.
    #[test]
    fn a_render_without_room_is_refused_with_what_was_free() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let lem = Arc::new(SizedLemonade {
            held: Mutex::new(vec![("chat".into(), "llm", 21 * GIB)]),
            busy: Mutex::new(vec!["chat".into()]),
            unloads: Mutex::new(vec![]),
        });
        let a = arbiter_on(&lem, Some(24 * GIB));
        let refused = a.admit_render(a.render_need(None));
        let small = a.admit_render(a.render_need(Some(2 * GIB)));
        let on_8gb = arbiter_on(&lem, Some(8 * GIB)).render_need(None);
        install_lemonade(None);
        assert_eq!(refused, Err(3 * GIB));
        assert_eq!(small, Ok(vec![]), "a job that says it needs less may run");
        assert_eq!(on_8gb, 4 * GIB);
        assert!(lem.unloads.lock().unwrap().is_empty());
    }

    /// 3033-bk7q arm 2: a model answering a request is never unloaded.
    #[test]
    fn a_busy_lemonade_model_is_never_unloaded_for_a_job() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let lem = lenovinha_lemonade(&["Qwen3.5-4B-MTP-GGUF"]);
        let ev = arbiter_on(&lem, Some(8 * GIB)).admit(4 * GIB);
        install_lemonade(None);
        assert!(
            !lem.unloads
                .lock()
                .unwrap()
                .contains(&"Qwen3.5-4B-MTP-GGUF".to_string()),
            "{ev:?}"
        );
        assert!(ev.iter().all(|e| e.name != "Qwen3.5-4B-MTP-GGUF"));
    }

    /// 3033-bk7q arm 3: a card of 16 GiB or more, or one of unknown size, is unchanged.
    #[test]
    fn large_or_unknown_cards_keep_their_lemonade_residents() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for total in [Some(24 * GIB), Some(16 * GIB), None] {
            let lem = lenovinha_lemonade(&[]);
            // a need the card cannot meet with the residents in place, so only the gate decides
            let need = total.unwrap_or(8 * GIB) - (2 * GIB);
            let ev = arbiter_on(&lem, total).admit(need);
            install_lemonade(None);
            assert!(
                ev.is_empty() && lem.unloads.lock().unwrap().is_empty(),
                "{total:?}: {ev:?}"
            );
        }
    }

    #[test]
    fn lemonade_health_parses_type_pool_and_busy_and_hides_its_internal_address() {
        let r = parse_lemonade_health(LEMONADE_HEALTH).unwrap();
        assert_eq!(r.len(), 1);
        assert_eq!(r[0].name, "Qwen3-Embedding-0.6B-GGUF");
        assert_eq!(r[0].kind, "embedding");
        assert_eq!(r[0].slot_pool, "standard/embedding");
        assert!(!r[0].busy);
        assert!(!r[0].to_json().to_string().contains("127.0.0.1"));
        assert_eq!(
            parse_lemonade_health(r#"{"all_models_loaded":[]}"#),
            Some(vec![])
        );
        assert_eq!(
            parse_lemonade_health("not json"),
            None,
            "could not ask is not 'nothing resident'"
        );
    }

    #[test]
    fn load_advice_admits_one_swap_then_answers_busy_with_retry_after() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let lem = Arc::new(StubLemonade(Mutex::new(vec![
            "Qwen3-Embedding-0.6B-GGUF".into(),
        ])));
        install_lemonade(Some(lem));
        let ask = |lane: &str, m: &str| {
            load_advice(lane, &serde_json::json!({"model": m, "type": "embedding"})).unwrap()
        };
        // Resident: admitted, nothing evicted. Unique lane names keep the shared host state clean.
        assert_eq!(ask("la-test-a", "Qwen3-Embedding-0.6B-GGUF")["admit"], true);
        let first = ask("la-test-a", "nomic-embed-text-v1-GGUF");
        let second = ask("la-test-b", "nomic-embed-text-v2-moe-GGUF");
        // The host state may already hold a swap from another test; at least one of
        // these two must be busy, and a busy answer carries reason and retry_after.
        let busy = [&first, &second]
            .into_iter()
            .find(|a| a["busy"] == true)
            .expect("a second swap within the floor is busy");
        assert!(
            busy["retry_after_seconds"].as_u64().is_some_and(|s| s >= 1),
            "{busy}"
        );
        assert!(busy["reason"].as_str().is_some());
        assert!(
            load_advice("x", &serde_json::json!({}))
                .unwrap_err()
                .starts_with("bad_request:")
        );
        install_lemonade(None);
    }

    #[test]
    fn depth_counts_the_running_job_apart_from_the_waiting_ones() {
        let q: &'static GpuQueue = Box::leak(Box::new(GpuQueue::new()));
        assert_eq!(
            (jobs(q)["running"].as_u64(), jobs(q)["waiting"].as_u64()),
            (Some(0), Some(0))
        );
        let turn = wait_on(q, None, &mut |_| {});
        assert_eq!(
            (jobs(q)["running"].as_u64(), jobs(q)["waiting"].as_u64()),
            (Some(1), Some(0))
        );
        let (tx, rx) = std::sync::mpsc::channel();
        let second = std::thread::spawn(move || {
            drop(wait_on(q, None, &mut |ahead| tx.send(ahead).unwrap()));
        });
        assert_eq!(rx.recv().unwrap(), 1, "the second job is now queued");
        assert_eq!(
            (jobs(q)["running"].as_u64(), jobs(q)["waiting"].as_u64()),
            (Some(1), Some(1))
        );
        drop(turn);
        second.join().unwrap();
        assert_eq!(
            (jobs(q)["running"].as_u64(), jobs(q)["waiting"].as_u64()),
            (Some(0), Some(0))
        );
    }

    /// 2918-gnyp: in a VM guest gpu.status and gpu.forecast get the host's
    /// residents and free memory over a forge lane's relay socket. Figures:
    /// doris, 2026-12-18, Qwen4 on the GPU and a 4B on the NPU.
    #[cfg(unix)]
    #[test]
    fn a_guest_reads_the_hosts_residents_and_free_memory_through_a_lane_socket() {
        use std::io::{Read, Write};
        struct Blind;
        impl VramMeter for Blind {
            fn free_bytes(&self) -> Option<u64> {
                None
            }
        }
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let root = tempfile::tempdir().unwrap();
        // A dead lane's leftover socket is passed over.
        let dead = root.path().join("forge-a");
        std::fs::create_dir(&dead).unwrap();
        drop(std::os::unix::net::UnixListener::bind(dead.join("relay.sock")).unwrap());
        let live = root.path().join("forge-b");
        std::fs::create_dir(&live).unwrap();
        let listener = std::os::unix::net::UnixListener::bind(live.join("relay.sock")).unwrap();
        std::thread::spawn(move || {
            const BODY: &str = r#"{"status":"ok","all_models_loaded":[{"model_name":"Qwen4","type":"llm","device":"gpu","ctx_size":65536},{"model_name":"qwen3-it-4b-FLM","type":"llm","device":"npu"}],"tillandsias_memory":{"ram":{"total_mib":63097,"free_mib":8816},"gpus":[{"kind":"unified","total_mib":48587,"used_mib":28108,"free_mib":8816}]}}"#;
            for s in listener.incoming() {
                let Ok(mut s) = s else { continue };
                let _ = s.read(&mut [0u8; 1024]);
                let _ = write!(
                    s,
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{BODY}",
                    BODY.len()
                );
            }
        });
        let ollama = StubOllama::start("qwen2.5:14b", GIB);
        let blind = || Arbiter {
            llm: Arc::new(HttpOllama(ollama.addr.clone())),
            meter: Arc::new(Blind),
            policy: Policy::Evict,
            settle: Duration::from_secs(1),
        };
        let unanswered = blind().status();
        assert!(unanswered["memory"].is_null(), "{unanswered}");
        assert!(unanswered["free_vram_gb"].is_null(), "{unanswered}");

        install_lemonade(Some(Arc::new(RelayLemonade::at(root.path()))));
        install_arbiter(Some(blind()));
        let s = arbiter().status();
        assert_eq!(s["lemonade_answered"], true, "{s}");
        assert_eq!(s["holders"][1]["ctx"], 65_536, "{s}");
        assert_eq!(s["holders"][2]["device"], "npu", "{s}");
        assert!(s["holders"][2]["ctx"].is_null(), "{s}");
        assert_eq!(s["memory"]["gpus"][0]["free_mib"], 8_816);
        assert_eq!(s["memory"]["gpus"][0]["kind"], "unified");
        assert!(s["free_vram_gb"].as_f64().is_some_and(|g| g < 9.5), "{s}");
        // 1024 tokens, at a pessimistic three bytes a token.
        assert!(s.to_string().len() <= 3072, "{} bytes", s.to_string().len());
        let (.., free) =
            lemonade_decision("relay-t", &serde_json::json!({"model": "Qwen4"}), false).unwrap();
        assert_eq!(free, Some(8_816 * 1024 * 1024));
        // 2918-ciqi: the room for a 20 GB job, planned from the same figures.
        let planned = |a: serde_json::Value| forecast("relay-t", &a);
        let p = planned(serde_json::json!({"need_gb": 20})).unwrap();
        let bad = planned(serde_json::json!({"need_gb": 0})).unwrap_err();
        let none = planned(serde_json::json!({})).unwrap_err();
        let both = planned(serde_json::json!({"need_gb": 20, "model": "Qwen4"})).unwrap();
        let refused = arbiter().unload_model_as("Qwen4", Caller::Host);
        install_arbiter(None);
        install_lemonade(None);
        assert!(refused.unwrap_err().contains("host_only"));
        assert_eq!(p["room"]["strategy"], "pause", "{p}");
        assert_eq!(p["room"]["models"][0]["model"], "Qwen4", "{p}");
        assert_eq!(p["room"]["models"][0]["restore_ctx"], 65_536, "{p}");
        assert!(bad.starts_with("bad_request:") && none.starts_with("bad_request:"));
        assert_eq!(both["room"]["strategy"], "pause", "{both}");
        assert!(
            both.as_object().unwrap().len() > 1,
            "the load forecast too: {both}"
        );
    }

    /// 2609-kncz: a fake host lemond on a temp port, bound and reached by the
    /// name `localhost`. Serves /api/v1/health and /api/v1/unload; records calls.
    // Only the Linux HostLemonade tests construct it (2709-rphq).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    struct FakeLemond {
        port: u16,
        models: Arc<Mutex<Vec<String>>>,
        calls: Arc<Mutex<Vec<String>>>,
    }

    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    impl FakeLemond {
        fn start(models: &[&str]) -> Self {
            use std::io::{Read, Write};
            let listener = TcpListener::bind("localhost:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let models = Arc::new(Mutex::new(
                models.iter().map(|m| m.to_string()).collect::<Vec<_>>(),
            ));
            let calls = Arc::new(Mutex::new(Vec::new()));
            let (m, c) = (models.clone(), calls.clone());
            std::thread::spawn(move || {
                for stream in listener.incoming() {
                    let Ok(mut s) = stream else { continue };
                    let mut buf = vec![0u8; 8192];
                    let mut got = Vec::new();
                    // Read the head, then the body by Content-Length.
                    loop {
                        let n = s.read(&mut buf).unwrap_or(0);
                        if n == 0 {
                            break;
                        }
                        got.extend_from_slice(&buf[..n]);
                        let t = String::from_utf8_lossy(&got).to_string();
                        if let Some((head, body)) = t.split_once("\r\n\r\n") {
                            let want = head
                                .lines()
                                .find_map(|l| l.strip_prefix("Content-Length: "))
                                .and_then(|v| v.trim().parse::<usize>().ok())
                                .unwrap_or(0);
                            if body.len() >= want {
                                break;
                            }
                        }
                    }
                    let t = String::from_utf8_lossy(&got).to_string();
                    let line = t.lines().next().unwrap_or("").to_string();
                    c.lock().unwrap().push(line.clone());
                    let (code, body) = if line.starts_with("GET /api/v1/health") {
                        let items: Vec<String> = m.lock().unwrap().iter().map(|n| format!(
                            r#"{{"model_name":"{n}","type":"embedding","slot_pool":"standard/embedding","device":"npu","loaded":true,"is_busy":false}}"#
                        )).collect();
                        (
                            200,
                            format!(
                                r#"{{"all_models_loaded":[{}],"max_models":{{"embedding":1}},"status":"ok","version":"9.9.9"}}"#,
                                items.join(",")
                            ),
                        )
                    } else if line.starts_with("POST /api/v1/unload") {
                        let body = t.split_once("\r\n\r\n").map(|x| x.1).unwrap_or("");
                        let v: serde_json::Value = serde_json::from_str(body).unwrap_or_default();
                        let name = v["model_name"].as_str().unwrap_or("").to_string();
                        m.lock().unwrap().retain(|n| *n != name);
                        (200, r#"{"status":"success"}"#.to_string())
                    } else {
                        (404, "{}".to_string())
                    };
                    let _ = write!(
                        s,
                        "HTTP/1.0 {code} X\r\nContent-Length: {}\r\n\r\n{body}",
                        body.len()
                    );
                }
            });
            Self {
                port,
                models,
                calls,
            }
        }

        // HostLemonade is a Linux-host type; on darwin this module compiles only
        // with listen-vsock (the guest), where it does not exist (2709-rphq).
        #[cfg(target_os = "linux")]
        fn engine(&self) -> Arc<HostLemonade> {
            Arc::new(HostLemonade::at("localhost", self.port))
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn host_lemonade_engine_talks_to_lemond_by_name() {
        let fake = FakeLemond::start(&["Qwen3-Embedding-0.6B-GGUF"]);
        let e = fake.engine();
        let h = e.health().expect("health answered");
        let r = parse_lemonade_health(&h).unwrap();
        assert_eq!(r[0].name, "Qwen3-Embedding-0.6B-GGUF");
        assert_eq!(r[0].device, "npu");
        e.unload("Qwen3-Embedding-0.6B-GGUF").unwrap();
        assert!(fake.models.lock().unwrap().is_empty());
        // Unreachable: health is None (could not ask), unload is a named error.
        let dead = HostLemonade::at("localhost", 1);
        assert!(dead.health().is_none());
        assert!(
            dead.unload("x")
                .unwrap_err()
                .starts_with("inference_unreachable:")
        );
    }

    /// 2956-3j9j: the resident service collects the routers' reports, but a
    /// command-line lane's gpu.status is answered by its launcher. It reads the
    /// digest the other process writes.
    #[cfg(target_os = "linux")]
    #[test]
    fn gpu_status_shows_the_reports_another_process_collected() {
        use crate::router_residency::tests::{REPORTS, finished};
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let _g = crate::imagegen_tool::SEAM_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let fake = FakeLemond::start(&["3j9j-explainer"]);
        let ollama = StubOllama::start("qwen2.5:14b", 22 * GIB);
        install_lemonade(Some(fake.engine()));
        install_arbiter(Some(Arbiter {
            llm: Arc::new(HttpOllama(ollama.addr.clone())),
            meter: Arc::new(Device(ollama.resident.clone())),
            policy: Policy::Evict,
            settle: Duration::from_secs(2),
        }));
        let dir = tempfile::tempdir().unwrap();
        let digest = tillandsias_metrics::curated_digest::Digest::open(dir.path()).unwrap();
        for line in [
            finished("expert", "3j9j-explainer", 2, 100),
            finished("chat", "3j9j-long-ago", 5, 3600),
        ] {
            assert_eq!(
                digest.handle_line(&line),
                "ok:curated-event:router.decision"
            );
        }
        *REPORTS.lock().unwrap_or_else(|e| e.into_inner()) = Some(dir.path().to_path_buf());
        let st = call_tool("gpu.status", &serde_json::json!({}))
            .unwrap()
            .unwrap();
        *REPORTS.lock().unwrap_or_else(|e| e.into_inner()) = None;
        install_lemonade(None);
        install_arbiter(None);
        let queue = st["router_queue"]["models"].as_array().cloned();
        let queue = queue.unwrap_or_default();
        let told = |m: &str| queue.iter().find(|q| q["model"] == m);
        let q = told("3j9j-explainer").unwrap_or_else(|| panic!("no report: {st}"));
        assert_eq!(q["waiting"], 2, "{st}");
        let age = q["age_s"].as_u64().unwrap();
        assert!((99..130).contains(&age), "{st}");
        assert!(told("3j9j-long-ago").is_none(), "{st}");
        let experts = st["residency"]["experts"].to_string();
        assert!(experts.contains("3j9j-explainer"), "{st}");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn host_lemonade_serves_each_gpu_tool_and_keeps_unload_host_only() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let _g = crate::imagegen_tool::SEAM_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let fake = FakeLemond::start(&["Qwen3-Embedding-0.6B-GGUF"]);
        let ollama = StubOllama::start("qwen2.5:14b", 22 * GIB);
        install_lemonade(Some(fake.engine()));
        install_arbiter(Some(Arbiter {
            llm: Arc::new(HttpOllama(ollama.addr.clone())),
            meter: Arc::new(Device(ollama.resident.clone())),
            policy: Policy::Evict,
            settle: Duration::from_secs(2),
        }));
        // gpu.status lists the host lemond's resident.
        let st = call_tool("gpu.status", &serde_json::json!({}))
            .unwrap()
            .unwrap();
        assert_eq!(st["lemonade_answered"], true, "{st}");
        assert!(st.to_string().contains("Qwen3-Embedding-0.6B-GGUF"), "{st}");
        // gpu.load_advice and gpu.forecast decide from the host lemond's health.
        let args = serde_json::json!({"model": "Qwen3-Embedding-0.6B-GGUF", "type": "embedding"});
        assert_eq!(load_advice("hl-test-a", &args).unwrap()["admit"], true);
        assert!(forecast("hl-test-a", &args).is_ok());
        // gpu.unload_model from a forge lane: host_only, and lemond never sees /unload.
        let e = call_tool(
            "gpu.unload_model",
            &serde_json::json!({"model": "Qwen3-Embedding-0.6B-GGUF"}),
        )
        .unwrap()
        .unwrap_err();
        assert!(e.starts_with("host_only:"), "{e}");
        assert!(
            !fake
                .calls
                .lock()
                .unwrap()
                .iter()
                .any(|c| c.contains("/unload")),
            "a forge lane must never reach the host lemond's /unload"
        );
        assert_eq!(fake.models.lock().unwrap().len(), 1);
        // The tray (host) may unload it.
        let ok = arbiter()
            .unload_model_as("Qwen3-Embedding-0.6B-GGUF", Caller::Host)
            .unwrap();
        assert_eq!(ok["evicted"]["engine"], "lemonade");
        assert!(fake.models.lock().unwrap().is_empty());
        install_arbiter(None);
        install_lemonade(None);
    }

    #[test]
    fn a_forge_cannot_unload_a_lemonade_model_through_the_tool() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        // The arbiter seam is shared with an_image_job_evicts_a_resident_llm_and_runs.
        let _g = crate::imagegen_tool::SEAM_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let ollama = StubOllama::start("qwen2.5:14b", 22 * GIB);
        let lem = Arc::new(StubLemonade(Mutex::new(vec![
            "Qwen3-Embedding-0.6B-GGUF".into(),
        ])));
        install_lemonade(Some(lem.clone()));
        install_arbiter(Some(Arbiter {
            llm: Arc::new(HttpOllama(ollama.addr.clone())),
            meter: Arc::new(Device(ollama.resident.clone())),
            policy: Policy::Evict,
            settle: Duration::from_secs(2),
        }));
        // The forge lane (mcp_socket.rs dispatches here): refused, nothing unloaded.
        let e = call_tool(
            "gpu.unload_model",
            &serde_json::json!({"model": "Qwen3-Embedding-0.6B-GGUF"}),
        )
        .unwrap()
        .unwrap_err();
        assert!(e.starts_with("host_only:"), "{e}");
        assert_eq!(
            *lem.0.lock().unwrap(),
            vec!["Qwen3-Embedding-0.6B-GGUF".to_string()]
        );
        // gpu.status stays readable from the forge lane.
        assert!(
            call_tool("gpu.status", &serde_json::json!({}))
                .unwrap()
                .is_ok()
        );
        // An ollama resident is still the forge's to unload (1957-emar, unchanged).
        let a = arbiter();
        let r = a.unload_model_as("qwen2.5:14b", Caller::Forge);
        assert!(r.is_ok(), "{r:?}");
        // The tray (host) may unload the Lemonade model.
        assert!(
            arbiter()
                .unload_model_as("Qwen3-Embedding-0.6B-GGUF", Caller::Host)
                .is_ok()
        );
        assert!(lem.0.lock().unwrap().is_empty());
        install_arbiter(None);
        install_lemonade(None);
    }

    #[test]
    fn gpu_status_lists_lemonade_beside_ollama_and_unloads_either() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let ollama = StubOllama::start("qwen2.5:14b", 22 * GIB);
        let lem = Arc::new(StubLemonade(Mutex::new(vec![
            "Qwen3-Embedding-0.6B-GGUF".into(),
        ])));
        install_lemonade(Some(lem.clone()));
        let a = Arbiter {
            llm: Arc::new(HttpOllama(ollama.addr.clone())),
            meter: Arc::new(Device(ollama.resident.clone())),
            policy: Policy::Evict,
            settle: Duration::from_secs(2),
        };
        let s = a.status();
        let engines: Vec<&str> = s["holders"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|h| h["engine"].as_str())
            .collect();
        assert_eq!(engines, ["ollama", "lemonade"], "{s}");
        assert_eq!(s["lemonade_answered"], true);
        assert_eq!(s["holders"][1]["type"], "embedding");
        let u = a.unload_model("Qwen3-Embedding-0.6B-GGUF").unwrap();
        assert_eq!(u["evicted"]["engine"], "lemonade");
        assert!(lem.0.lock().unwrap().is_empty());
        assert_eq!(
            ollama.held(),
            22 * GIB,
            "unloading a Lemonade model leaves ollama alone"
        );
        assert!(
            a.unload_model("nope")
                .unwrap_err()
                .starts_with("not_resident:")
        );
        let u = a.unload_model("qwen2.5:14b").unwrap();
        assert_eq!(u["evicted"]["name"], "qwen2.5:14b");
        install_lemonade(None);
    }

    #[test]
    fn gpu_status_names_holders_and_unload_goes_through_the_arbiter() {
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let ollama = StubOllama::start("qwen2.5:14b", 22 * GIB);
        let a = Arbiter {
            llm: Arc::new(HttpOllama(ollama.addr.clone())),
            meter: Arc::new(Device(ollama.resident.clone())),
            policy: Policy::Evict,
            settle: Duration::from_secs(2),
        };
        let s = a.status();
        assert_eq!(s["holders"][0]["name"], "qwen2.5:14b", "{s}");
        assert_eq!(s["holders"][0]["kind"], "llm");
        assert!(s["free_vram_gb"].as_f64().is_some_and(|g| g < 3.0), "{s}");
        assert!(
            s["residency"]["main"].is_array() && s["residency"]["experts"].is_array(),
            "2778-zczq: {s}"
        );
        // 2778-zczq live source: the engine's resident is in the book (the
        // router never served it here, so its lane is unknown: listed as main).
        assert!(
            s["residency"]["main"]
                .as_array()
                .is_some_and(|m| m.iter().any(|r| r["model"] == "qwen2.5:14b")),
            "2778-zczq: gpu.status residency is empty: {s}"
        );
        assert!(
            a.unload_model("nope:1b")
                .unwrap_err()
                .starts_with("not_resident:")
        );
        let u = a.unload_model("qwen2.5:14b").unwrap();
        assert_eq!(u["evicted"]["name"], "qwen2.5:14b");
        assert_eq!(ollama.held(), 0);
    }

    /// 1957-emar verifiable closure. Pre-fix: FAILS (the transcript came back
    /// as "sd-cli exited 139 (the engine crashed ...)", untyped).
    #[test]
    fn sd_cpp_oom_surfaces_as_a_typed_error_not_a_segfault() {
        let log = "engine_failed: sd-cli exited 139\n\
                   [ERROR] model manager memory on Vulkan0: reported free 1179 MB / total 24564.00 MB, need 1343.65 MB\n\
                   corrupted double-linked list";
        let oom = GpuOutOfMemory::from_engine_log(log, Some("4321, ollama, 22200 MiB".into()))
            .expect("the OOM transcript parses as GpuOutOfMemory");
        assert_eq!(oom.free_mb, 1179.0);
        assert_eq!(oom.need_mb, 1343.65);
        let e = explain_engine_failure(log, Some("4321, ollama, 22200 MiB".into()));
        assert!(e.starts_with("gpu_out_of_memory:"), "{e}");
        assert!(
            e.contains("1179") && e.contains("1344") && e.contains("ollama"),
            "{e}"
        );
        assert!(
            !e.contains("exited 139") && !e.contains("crashed"),
            "a typed OOM, not a segfault: {e}"
        );
        // The same split over two lines, as some sd.cpp builds print it.
        let two = "reported free 900 MB\nneed 1200 MB";
        assert_eq!(
            GpuOutOfMemory::from_engine_log(two, None).map(|o| o.need_mb),
            Some(1200.0)
        );
    }
    fn fake_card(root: &std::path::Path, card: &str, files: &[(&str, u64)]) {
        let dev = root.join("class/drm").join(card).join("device");
        std::fs::create_dir_all(&dev).unwrap();
        for (f, v) in files {
            std::fs::write(dev.join(f), v.to_string()).unwrap();
        }
    }

    /// 2568-rnzy: memo's Radeon 780M, read 2026-12-05 (3 GiB carveout, ~29.8 GiB GTT).
    #[test]
    fn an_igpu_counts_gtt_capped_by_free_ram_less_the_display_reserve() {
        let d = tempfile::tempdir().unwrap();
        fake_card(
            d.path(),
            "card1",
            &[
                ("mem_info_vram_total", 3_221_225_472),
                ("mem_info_vis_vram_total", 3_221_225_472),
                ("mem_info_vram_used", 626_278_400),
                ("mem_info_gtt_total", 32_014_094_336),
                ("mem_info_gtt_used", 52_830_208),
            ],
        );
        fake_card(d.path(), "card1-eDP-1", &[]); // a connector, not a card
        let reserve = (3_221_225_472u64 + 32_014_094_336) / 100 * 10; // 10% > 2 GiB
        let carve_free = 3_221_225_472u64 - 626_278_400;
        // Plenty of RAM: carveout left + GTT left - reserve.
        let gtt_free = 32_014_094_336u64 - 52_830_208;
        assert_eq!(
            free_bytes_at(d.path(), Some(50 * GIB)),
            Some(carve_free + gtt_free - reserve)
        );
        // GTT is system RAM: 8 GiB free RAM caps it.
        assert_eq!(
            free_bytes_at(d.path(), Some(8 * GIB)),
            Some((carve_free + 8 * GIB).saturating_sub(reserve))
        );
        // Far more than the dedicated-VRAM-only reading this replaced (2.4 GiB).
        assert!(free_bytes_at(d.path(), Some(50 * GIB)).unwrap() > 20 * GIB);
        // Almost no RAM: the reserve wins, never an underflow.
        assert_eq!(free_bytes_at(d.path(), Some(0)), Some(0));
    }

    #[test]
    fn a_discrete_card_keeps_vram_left_and_the_larger_card_wins() {
        let d = tempfile::tempdir().unwrap();
        fake_card(
            d.path(),
            "card0",
            &[
                ("mem_info_vram_total", 24 * GIB),
                ("mem_info_vis_vram_total", 256 << 20),
                ("mem_info_vram_used", 4 * GIB),
                ("mem_info_gtt_total", 30 * GIB),
                ("mem_info_gtt_used", 0),
            ],
        );
        assert_eq!(
            free_bytes_at(d.path(), Some(GIB)),
            Some(20 * GIB),
            "GTT and RAM do not count for a discrete card"
        );
        assert_eq!(
            free_bytes_at(&d.path().join("nope"), None),
            None,
            "no sysfs: cannot say"
        );
        assert_eq!(
            mem_available_bytes("MemTotal: 10 kB\nMemAvailable:   2048 kB\n"),
            Some(2 << 20)
        );
    }

    #[test]
    fn tickets_are_served_in_order_and_a_waiter_learns_its_position() {
        // 1969-scp2: a private queue. On the process-wide one an image or
        // studio test running in parallel holds a ticket, so the waiter is
        // told 2 (or more), not 1, and the assert fails.
        let q: &'static GpuQueue = Box::leak(Box::new(GpuQueue::new()));
        let first = wait_on(q, None, &mut |_| {});
        let seen = std::sync::Arc::new(Mutex::new(Vec::new()));
        let s2 = seen.clone();
        let h = std::thread::spawn(move || {
            let _t = wait_on(q, None, &mut |p| s2.lock().unwrap().push(p));
        });
        std::thread::sleep(std::time::Duration::from_millis(30));
        assert_eq!(seen.lock().unwrap().as_slice(), &[1]);
        drop(first);
        h.join().unwrap();
    }

    /// A caller that leaves gives up its place, and the job behind moves up.
    #[test]
    fn a_waiting_job_can_leave_the_queue() {
        let q: &'static GpuQueue = Box::leak(Box::new(GpuQueue::new()));
        let first = wait_on(q, None, &mut |_| {});
        let mut asked = 0;
        let mut keep = || {
            asked += 1;
            asked < 2
        };
        let gone = take_turn(q, Some(GIB), &mut |_| {}, &mut keep, &|| None, None);
        assert_eq!(gone.err(), Some(NoTurn::GaveUp));
        assert_eq!(jobs(q)["waiting"], 0, "it left no ticket behind");
        let (tx, rx) = std::sync::mpsc::channel();
        let h = std::thread::spawn(move || {
            drop(wait_on(q, None, &mut |ahead| tx.send(ahead).unwrap()));
        });
        assert_eq!(rx.recv().unwrap(), 1);
        drop(first);
        h.join().unwrap();
        assert_eq!(jobs(q)["running"], 0);
    }

    /// Two forges are two processes with a queue each, and one card: found on
    /// macuahuitl 2026-12-29, right after the queue alone was thought enough.
    #[test]
    fn two_processes_take_turns_on_one_card() {
        let queue = || -> &'static GpuQueue { Box::leak(Box::new(GpuQueue::new())) };
        let (a, b) = (queue(), queue());
        let lock = Some("gpu-turn-two-processes");
        let take = |q, queued: &mut dyn FnMut(usize), keep: &mut dyn FnMut() -> bool| {
            take_turn(q, None, queued, keep, &|| None, lock)
        };
        let held = take(a, &mut |_| {}, &mut || true).ok().unwrap();
        // The other process waits, says so once, and can leave.
        let mut told = Vec::new();
        let mut steps = 0;
        let gone = take(b, &mut |n| told.push(n), &mut || {
            steps += 1;
            steps < 4
        });
        assert_eq!((gone.err(), told), (Some(NoTurn::GaveUp), vec![1]));
        // It gets the card when the first is done.
        let mut held = Some(held);
        let next = take(b, &mut |_| drop(held.take()), &mut || true);
        assert!(next.is_ok() && jobs(b)["running"] == 1);
        drop(next);
        assert!(take(a, &mut |_| panic!("free"), &mut || true).is_ok());
    }

    /// A damaged driver starts nothing: not a new job, and not one that was
    /// waiting when the job before it did the damage.
    #[test]
    fn no_job_starts_on_a_damaged_driver() {
        let q: &'static GpuQueue = Box::leak(Box::new(GpuQueue::new()));
        let bad = || Some("gpu_driver_fault: x".to_string());
        let fault = Some(NoTurn::Fault("gpu_driver_fault: x".into()));
        let now = take_turn(q, None, &mut |_| {}, &mut || true, &bad, None);
        assert_eq!(now.err(), fault);

        let first = Mutex::new(Some(wait_on(q, None, &mut |_| {})));
        let broken = std::sync::atomic::AtomicBool::new(false);
        let later = take_turn(
            q,
            None,
            &mut |_| {
                broken.store(true, std::sync::atomic::Ordering::SeqCst);
                first.lock().unwrap().take();
            },
            &mut || true,
            &|| {
                broken
                    .load(std::sync::atomic::Ordering::SeqCst)
                    .then(|| bad().unwrap())
            },
            None,
        );
        assert_eq!(later.err(), fault);
        assert_eq!(jobs(q)["running"], 0, "the queue is empty again");
    }

    /// 2918-gnyp: each job's declared need shows while it waits, in order, and
    /// leaves with the job; an undeclared one is null with a reason.
    #[test]
    fn gpu_jobs_list_the_gb_each_job_needs_in_order() {
        let q: &'static GpuQueue = Box::leak(Box::new(GpuQueue::new()));
        assert_eq!(
            jobs(q)["need_gb"],
            serde_json::json!({ "running": [], "waiting": [] })
        );
        let mut turn = Some(wait_on(q, Some(12_000_000_000), &mut |_| {}));
        let (tx, rx) = std::sync::mpsc::channel();
        let mut waiters = Vec::new();
        for need in [Some(7_500_000_000), None] {
            let tx = tx.clone();
            let (go, held) = std::sync::mpsc::channel::<()>();
            let t = std::thread::spawn(move || {
                let turn = wait_on(q, need, &mut |ahead| tx.send(Some(ahead)).unwrap());
                tx.send(None).unwrap();
                held.recv().unwrap();
                drop(turn);
            });
            assert!(rx.recv().unwrap().is_some(), "it queues");
            waiters.push((t, go));
        }
        let j = jobs(q);
        assert_eq!(
            (j["running"].as_u64(), j["waiting"].as_u64()),
            (Some(1), Some(2))
        );
        assert_eq!(j["need_gb"]["running"], serde_json::json!([12.0]));
        assert_eq!(j["need_gb"]["waiting"], serde_json::json!([7.5, null]));
        assert!(j["need_gb"]["reason"].is_string(), "{j}");
        drop(turn.take());
        // The second job has the device; the third moved up.
        while rx.recv().unwrap().is_some() {}
        let j = jobs(q);
        assert_eq!(j["need_gb"]["running"], serde_json::json!([7.5]));
        assert_eq!(j["need_gb"]["waiting"], serde_json::json!([null]));
        for (t, go) in waiters {
            go.send(()).unwrap();
            t.join().unwrap();
        }
        assert_eq!(jobs(q)["running"], 0);
        assert!(jobs(q)["need_gb"]["reason"].is_null());
    }

    /// A long queue stays small in gpu.status: eight sizes, the full count.
    #[test]
    fn a_long_gpu_queue_lists_eight_needs_and_counts_them_all() {
        let q = GpuQueue::new();
        q.state.lock().unwrap().line = (0..30).map(|t| (t, Some(GIB))).collect();
        let j = jobs(&q);
        assert_eq!(
            (j["running"].as_u64(), j["waiting"].as_u64()),
            (Some(1), Some(29))
        );
        assert_eq!(
            j["need_gb"]["waiting"].as_array().unwrap().len(),
            JOBS_LISTED
        );
        assert!(j.to_string().len() <= 200, "{j}");
    }
}
