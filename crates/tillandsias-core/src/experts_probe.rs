//! Order 2778-47r5 (openspec change `local-experts-router-pipeline`, task 2.3;
//! capability `local-experts-zero-config` ZC-3): the output-agreement probe
//! record, the cache that holds it, the [`AgreementProbe`] that reads it, and
//! the probe runner behind a backend trait.
//!
//! A device is trusted for a model only after its output agrees with the
//! CPU's on a fixed tiny prompt set, repeated ([`runs_for`]: a bad NPU
//! state once passed two inferences and gave NaN on the third, 2656-qc8s).
//! Agreement is exact match of the first [`TOP_TOKENS`] greedy tokens at
//! temperature 0 for chat, cosine at or above [`COSINE_MIN`] for embeddings.
//! The same runs measure prefill and decode tokens/s.
//!
//! - One record per (device, engine, model), keyed by the driver and engine
//!   versions too: a driver or engine change makes the record stale, and a
//!   stale record counts as no record ([`ProbeCache::lookup`]).
//! - [`MeasuredProbe`] answers the rung plan's hooks from the cache: a device
//!   that disagreed is never used for that model (`probe-failed`, with the
//!   typed [`Disagreement`] in the record); a device with no fresh record
//!   keeps the unprobed default (an iGPU or NPU stays `probe-pending`); among
//!   devices that agree the plan prefers NPU, iGPU, GPU, CPU unless a measured
//!   speed says a later one is faster; a rung's explainer is admitted when its
//!   measured decode speed meets [`decode_floor_tps`].
//! - [`ProbeRunner`] runs ONE device against the CPU reference through a
//!   [`ProbeBackend`]. It refuses a device that serves the main model
//!   ([`RunnerRefusal::MainResident`]). The real backend is in the headless
//!   crate behind `--experts-probe` and never runs in tests or the gate.
//!
//! No machine name enters this file (litmus experts-rungs-no-host-names).
//!
//! @trace order:2778-47r5, order:2778-66qw, order:2656-qc8s, spec:inference-policy-router

use crate::experts_rungs::{
    AgreementProbe, DeviceKind, Lane, MeasuredDevice, MeasuredSpeed, Measurement, ProbeVerdict,
    Rung, UnprobedDefault,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Bumped when the probe record changes shape; an older cache reads as empty.
pub const PROBE_SCHEMA_VERSION: u32 = 1;

/// The fixed prompt set's id; a record from another set is stale.
pub const PROMPT_SET_ID: &str = "experts-probe-v1";

/// The fixed tiny prompt set, the same for chat and embeddings.
pub const PROBE_PROMPTS: &[&str] = &[
    "Name the capital of France in one word.",
    "Count from one to five, separated by commas.",
    "fn add(a: i32, b: i32) -> i32 { a + b }",
    "A device is trusted only after its output agrees with the CPU.",
];

/// Repeated runs of an embedder on the device under test, every one compared
/// with the CPU reference. A bad NPU state passed two runs at cosine 1.000,
/// then gave NaN for good, and some sessions ended device-lost (2656-qc8s):
/// a handful of runs is not enough to call a device healthy.
pub const EMBED_PROBE_RUNS: u32 = 20;

/// Repeated runs of a chat model (each is several generations, so dearer).
pub const CHAT_PROBE_RUNS: u32 = 3;

/// The longest one run of the prompt set may take on the device before the
/// run counts as a disagreement (`timeout`). A healthy device answers the
/// four tiny prompts in well under a second; a wedged one never does.
pub const PROBE_RUN_TIMEOUT_SECS: u64 = 30;

/// The runs a passing record needs for its task. An agreeing record with
/// fewer (an older, shorter probe) is stale.
pub fn runs_for(task: ProbeTask) -> u32 {
    match task {
        ProbeTask::Embedding => EMBED_PROBE_RUNS,
        ProbeTask::Chat => CHAT_PROBE_RUNS,
    }
}

/// Chat: the first this many greedy tokens must match the CPU's exactly.
pub const TOP_TOKENS: usize = 16;

/// Embeddings: the least cosine against the CPU's vector. 2656-qc8s measured
/// 0.999-1.000 for a healthy Intel NPU through OpenVINO; 0.99 leaves room for
/// quantisation drift between engines and still catches garbage.
pub const COSINE_MIN: f64 = 0.99;

/// 2918-exrb: the p90 of `xs` (linear interpolation), None when empty.
pub fn p90_of(xs: &[f64]) -> Option<f64> {
    if xs.is_empty() {
        return None;
    }
    let mut s = xs.to_vec();
    s.sort_by(|a, b| a.total_cmp(b));
    let k = (s.len() - 1) as f64 * 0.9;
    let (f, c) = (k.floor() as usize, k.ceil() as usize);
    Some(s[f] + (s[c] - s[f]) * (k - f as f64))
}

/// The least measured decode speed (tokens/s) at which a rung's explainer is
/// admitted on a device. design.md 4.2 names no number, so this packet picks
/// one: an explanation must stream at least about reading speed (roughly 5
/// words/s, about 8 tokens/s) for `explain-large` to beat `explain-small`'s
/// shorter answer. `explain-small` has no floor (it is the product's floor).
pub fn decode_floor_tps(rung: Rung) -> f64 {
    match rung {
        Rung::ExplainLarge => 8.0,
        _ => 0.0,
    }
}

// --------------------------------------------------------------------- record

/// What the record is keyed by. The versions are part of the key.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProbeKey {
    pub device: String,
    pub device_kind: DeviceKind,
    /// `llama.cpp-vulkan`, `llama.cpp-cpu`, `openvino`, ...
    pub engine: String,
    pub engine_version: String,
    pub driver_version: String,
    pub model: String,
}

/// The versions in force for one device now.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceVersions {
    pub engine: String,
    pub engine_version: String,
    pub driver_version: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AgreeMethod {
    /// Chat: the first [`TOP_TOKENS`] greedy tokens matched.
    TopTokens,
    /// Embeddings: cosine at or above [`COSINE_MIN`].
    Cosine,
    /// The CPU itself: the reference agrees with itself.
    Reference,
}

/// Why a device disagreed. Typed, so the plan can name it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "why", rename_all = "kebab-case")]
pub enum Disagreement {
    TopTokensDiffer {
        run: u32,
        prompt: usize,
    },
    CosineBelow {
        run: u32,
        prompt: usize,
        cosine: f64,
    },
    /// NaN or infinity in the output.
    NonFinite {
        run: u32,
        prompt: usize,
    },
    /// The output's shape differs from the CPU's (count or dimension).
    ShapeDiffers {
        run: u32,
    },
    DeviceLost {
        run: u32,
        detail: String,
    },
    /// The run took longer than [`PROBE_RUN_TIMEOUT_SECS`].
    Timeout {
        run: u32,
    },
    /// A lane in service returned NaN (runtime demotion, not a probe run).
    RuntimeNan {
        detail: String,
    },
    /// A lane in service hit device-lost or an engine error naming the device.
    RuntimeDeviceLost {
        detail: String,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "agreement", rename_all = "kebab-case")]
pub enum Agreement {
    Agrees { method: AgreeMethod },
    Disagrees { disagreement: Disagreement },
}

/// One probe record per (device, engine, model).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProbeRecord {
    pub schema_version: u32,
    pub key: ProbeKey,
    pub prompt_set: String,
    pub runs: u32,
    pub agreement: Agreement,
    /// Prompt tokens/s, the slowest run. None when not measured.
    pub prefill_tps: Option<f64>,
    /// Generated tokens/s, the slowest run. None for an embedder.
    pub decode_tps: Option<f64>,
    /// 2918-exrb: p90 over the runs of the per-prompt wall time, in ms (one
    /// run's time over the prompt count, without the model load). None when
    /// not measured; a record written before this field reads as None.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub p90_ms: Option<f64>,
    /// 2918-exrb: seconds a real load took, the slowest seen. None when the
    /// model was already loaded in every run, so never a warm load's few ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub load_s: Option<f64>,
    /// UTC, RFC 3339.
    pub measured_at: String,
}

impl ProbeRecord {
    pub fn agrees(&self) -> bool {
        matches!(self.agreement, Agreement::Agrees { .. })
    }

    /// An agreeing record taken with fewer runs than its task now needs
    /// (the CPU reference is exempt). A disagreeing one stopped early on
    /// purpose (fail fast) and stays valid.
    pub fn too_few_runs(&self) -> bool {
        match self.agreement {
            Agreement::Agrees {
                method: AgreeMethod::Cosine,
            } => self.runs < runs_for(ProbeTask::Embedding),
            Agreement::Agrees {
                method: AgreeMethod::TopTokens,
            } => self.runs < runs_for(ProbeTask::Chat),
            _ => false,
        }
    }
}

/// What the cache knows about one (device, model) under the versions now.
#[derive(Debug, Clone, PartialEq)]
pub enum Lookup<'a> {
    Fresh(&'a ProbeRecord),
    /// A record exists but was taken under another driver, engine or prompt
    /// set: it counts as none.
    Stale(&'a ProbeRecord),
    Missing,
}

/// The host-side cache of probe records.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProbeCache {
    pub schema_version: u32,
    pub records: Vec<ProbeRecord>,
}

impl Default for ProbeCache {
    fn default() -> Self {
        ProbeCache::new()
    }
}

impl ProbeCache {
    pub fn new() -> Self {
        ProbeCache {
            schema_version: PROBE_SCHEMA_VERSION,
            records: vec![],
        }
    }

    /// Parse a cache file; an unreadable or older-shaped one is empty (every
    /// device back to its unprobed default), never an error.
    pub fn from_json(body: &str) -> Self {
        serde_json::from_str::<ProbeCache>(body)
            .ok()
            .filter(|c| c.schema_version == PROBE_SCHEMA_VERSION)
            .unwrap_or_default()
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string_pretty(self).unwrap_or_default()
    }

    /// Insert, replacing any record for the same (device, engine, model).
    pub fn upsert(&mut self, r: ProbeRecord) {
        self.records.retain(|x| {
            !(x.key.device == r.key.device
                && x.key.engine == r.key.engine
                && x.key.model == r.key.model)
        });
        self.records.push(r);
    }

    pub fn lookup(&self, device: &str, model: &str, now: Option<&DeviceVersions>) -> Lookup<'_> {
        let Some(now) = now else {
            // No versions read for this device: nothing can be called fresh.
            return match self
                .records
                .iter()
                .find(|r| r.key.device == device && r.key.model == model)
            {
                Some(r) => Lookup::Stale(r),
                None => Lookup::Missing,
            };
        };
        let mut stale = None;
        for r in self.records.iter().filter(|r| {
            r.key.device == device && r.key.model == model && r.key.engine == now.engine
        }) {
            if r.key.engine_version == now.engine_version
                && r.key.driver_version == now.driver_version
                && r.prompt_set == PROMPT_SET_ID
                && r.schema_version == PROBE_SCHEMA_VERSION
                && !r.too_few_runs()
            {
                return Lookup::Fresh(r);
            }
            stale = Some(r);
        }
        stale.map(Lookup::Stale).unwrap_or(Lookup::Missing)
    }
}

// ------------------------------------------------------------ the plan's view

/// The rung plan's [`AgreementProbe`], answered from the cache under the
/// versions in force now.
pub struct MeasuredProbe<'a> {
    pub cache: &'a ProbeCache,
    /// Device id to the versions read now.
    pub versions: &'a BTreeMap<String, DeviceVersions>,
}

impl MeasuredProbe<'_> {
    fn fresh(&self, device: &str, model: &str) -> Option<&ProbeRecord> {
        match self.cache.lookup(device, model, self.versions.get(device)) {
            Lookup::Fresh(r) => Some(r),
            _ => None,
        }
    }

    fn fresh_for_device(&self, device: &str) -> Vec<&ProbeRecord> {
        let mut models: Vec<&str> = self
            .cache
            .records
            .iter()
            .filter(|r| r.key.device == device)
            .map(|r| r.key.model.as_str())
            .collect();
        models.sort();
        models.dedup();
        models
            .into_iter()
            .filter_map(|m| self.fresh(device, m))
            .collect()
    }
}

impl AgreementProbe for MeasuredProbe<'_> {
    /// Device level: the CPU is the reference. A device with fresh records
    /// passes when one model agreed on it and fails when every one disagreed;
    /// with none it keeps the unprobed default.
    fn verdict(&self, d: &MeasuredDevice) -> ProbeVerdict {
        if d.kind == DeviceKind::Cpu {
            return ProbeVerdict::Passed;
        }
        let recs = self.fresh_for_device(&d.id);
        if recs.iter().any(|r| r.agrees()) {
            ProbeVerdict::Passed
        } else if !recs.is_empty() {
            ProbeVerdict::Failed
        } else {
            UnprobedDefault.verdict(d)
        }
    }

    fn verdict_for(&self, d: &MeasuredDevice, model: &str) -> ProbeVerdict {
        if d.kind == DeviceKind::Cpu {
            return ProbeVerdict::Passed;
        }
        match self.fresh(&d.id, model) {
            Some(r) if r.agrees() => ProbeVerdict::Passed,
            Some(_) => ProbeVerdict::Failed,
            None => UnprobedDefault.verdict(d),
        }
    }

    fn speed(&self, d: &MeasuredDevice, model: &str) -> Option<MeasuredSpeed> {
        let r = self.fresh(&d.id, model).filter(|r| r.agrees())?;
        Some(MeasuredSpeed {
            prefill_tps: r.prefill_tps,
            decode_tps: r.decode_tps,
            p90_ms: r.p90_ms,
        })
    }

    fn speed_admits(&self, d: &MeasuredDevice, model: &str, rung: Rung) -> ProbeVerdict {
        let floor = decode_floor_tps(rung);
        if floor <= 0.0 {
            return ProbeVerdict::Passed;
        }
        match self.speed(d, model).and_then(|s| s.decode_tps) {
            Some(tps) if tps >= floor => ProbeVerdict::Passed,
            Some(_) => ProbeVerdict::Pending,
            None => UnprobedDefault.speed_admits(d, model, rung),
        }
    }
}

// --------------------------------------------------------------------- judge

/// One prompt's output.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProbeOutput {
    /// Chat at temperature 0: the greedy tokens (or whitespace tokens of the
    /// text when the engine does not return ids).
    Tokens(Vec<String>),
    Embedding(Vec<f32>),
}

fn cosine(a: &[f32], b: &[f32]) -> f64 {
    let (mut dot, mut na, mut nb) = (0f64, 0f64, 0f64);
    for (x, y) in a.iter().zip(b) {
        let (x, y) = (*x as f64, *y as f64);
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    if na == 0.0 || nb == 0.0 {
        return 0.0;
    }
    dot / (na.sqrt() * nb.sqrt())
}

/// Compare one run's outputs with the CPU reference.
pub fn judge(run: u32, reference: &[ProbeOutput], device: &[ProbeOutput]) -> Option<Disagreement> {
    if reference.len() != device.len() {
        return Some(Disagreement::ShapeDiffers { run });
    }
    for (prompt, (r, d)) in reference.iter().zip(device).enumerate() {
        match (r, d) {
            (ProbeOutput::Tokens(r), ProbeOutput::Tokens(d)) => {
                let n = TOP_TOKENS.min(r.len());
                if d.len() < n || r[..n] != d[..n] {
                    return Some(Disagreement::TopTokensDiffer { run, prompt });
                }
            }
            (ProbeOutput::Embedding(r), ProbeOutput::Embedding(d)) => {
                if d.iter().any(|v| !v.is_finite()) {
                    return Some(Disagreement::NonFinite { run, prompt });
                }
                if r.len() != d.len() {
                    return Some(Disagreement::ShapeDiffers { run });
                }
                let c = cosine(r, d);
                if c < COSINE_MIN {
                    return Some(Disagreement::CosineBelow {
                        run,
                        prompt,
                        cosine: c,
                    });
                }
            }
            _ => return Some(Disagreement::ShapeDiffers { run }),
        }
    }
    None
}

// -------------------------------------------------------------------- runner

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProbeTask {
    Chat,
    Embedding,
}

/// One run of the prompt set on one device.
#[derive(Debug, Clone, PartialEq)]
pub struct RunResult {
    pub outputs: Vec<ProbeOutput>,
    pub prefill_tps: Option<f64>,
    pub decode_tps: Option<f64>,
    /// Wall time of the prompts alone, without the model load. None when the
    /// backend cannot tell them apart: the whole run's time counts.
    pub prompts_ms: Option<f64>,
    /// Seconds the model load took, when this run really loaded it.
    pub load_s: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "error", rename_all = "kebab-case")]
pub enum BackendError {
    /// The device went away mid-run.
    DeviceLost {
        detail: String,
    },
    /// No engine here can target this device (an NPU before its engine).
    EngineMissing {
        detail: String,
    },
    /// The run did not finish within [`PROBE_RUN_TIMEOUT_SECS`].
    Timeout,
    Other {
        detail: String,
    },
}

/// What actually loads a model on a device and runs the prompt set. The real
/// one talks to the host engine; tests use a fake.
pub trait ProbeBackend {
    fn versions(&self, device: &MeasuredDevice) -> Result<DeviceVersions, BackendError>;
    fn run(
        &self,
        device: &MeasuredDevice,
        model: &str,
        task: ProbeTask,
        prompts: &[&str],
    ) -> Result<RunResult, BackendError>;
}

/// Why the runner did not probe. Typed, each with a remedy.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "refusal", rename_all = "kebab-case")]
pub enum RunnerRefusal {
    /// The device serves the main model; the probe never loads beside it.
    MainResident {
        device: String,
        model: String,
    },
    UnknownDevice {
        device: String,
    },
    NotDelivered {
        device: String,
    },
    /// The CPU is the reference; it is not probed against itself.
    CpuIsReference,
    EngineMissing {
        device: String,
        detail: String,
    },
    /// The CPU reference could not run: nothing to compare with.
    ReferenceFailed {
        detail: String,
    },
}

impl RunnerRefusal {
    pub fn token(&self) -> &'static str {
        match self {
            RunnerRefusal::MainResident { .. } => "main-resident",
            RunnerRefusal::UnknownDevice { .. } => "unknown-device",
            RunnerRefusal::NotDelivered { .. } => "device-not-delivered",
            RunnerRefusal::CpuIsReference => "cpu-is-reference",
            RunnerRefusal::EngineMissing { .. } => "engine-missing",
            RunnerRefusal::ReferenceFailed { .. } => "reference-failed",
        }
    }

    pub fn remedy(&self) -> &'static str {
        match self {
            RunnerRefusal::MainResident { .. } => {
                "the device serves the main model; probe it when the main model is elsewhere or unloaded"
            }
            RunnerRefusal::UnknownDevice { .. } => "name a device from --experts-plan's devices",
            RunnerRefusal::NotDelivered { .. } => "pass the device to the inference engine first",
            RunnerRefusal::CpuIsReference => {
                "the CPU is the reference; probe another device (its CPU record is written alongside)"
            }
            RunnerRefusal::EngineMissing { .. } => "install the engine for this device's vendor",
            RunnerRefusal::ReferenceFailed { .. } => {
                "start the host engine so the CPU reference can run"
            }
        }
    }
}

/// One run's time per prompt: the prompts alone when the backend timed them,
/// else the whole run.
fn per_prompt_ms(r: &RunResult, elapsed_ms: f64) -> f64 {
    r.prompts_ms.unwrap_or(elapsed_ms) / PROBE_PROMPTS.len().max(1) as f64
}

fn slowest(a: Option<f64>, b: Option<f64>) -> Option<f64> {
    match (a, b) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
    }
}

/// Probes ONE device for ONE model against the CPU reference. Serialising
/// devices (the flock) is the caller's: this type never runs two at once.
pub struct ProbeRunner<'a> {
    pub backend: &'a dyn ProbeBackend,
}

impl ProbeRunner<'_> {
    /// Returns the device's record and the CPU's (its speed is measured on
    /// the same prompts). A device that disagrees is a record, not a refusal.
    pub fn probe(
        &self,
        m: &Measurement,
        device: &str,
        model: &str,
        task: ProbeTask,
        now_utc: &str,
    ) -> Result<(ProbeRecord, ProbeRecord), RunnerRefusal> {
        let d = m.devices.iter().find(|d| d.id == device).ok_or_else(|| {
            RunnerRefusal::UnknownDevice {
                device: device.into(),
            }
        })?;
        if d.kind == DeviceKind::Cpu {
            return Err(RunnerRefusal::CpuIsReference);
        }
        if !d.delivered {
            return Err(RunnerRefusal::NotDelivered {
                device: device.into(),
            });
        }
        // Never load beside the main model (a 780M iGPU serving main).
        if let Some(l) = m
            .loaded
            .iter()
            .find(|l| l.device == d.id && matches!(l.lane, Lane::Main | Lane::Unknown))
        {
            return Err(RunnerRefusal::MainResident {
                device: device.into(),
                model: l.id.clone(),
            });
        }
        let cpu = m
            .devices
            .iter()
            .find(|d| d.kind == DeviceKind::Cpu)
            .cloned()
            .unwrap_or(MeasuredDevice {
                id: "cpu".into(),
                kind: DeviceKind::Cpu,
                vendor: "unknown".into(),
                vram_total_mib: None,
                vram_free_mib: None,
                shared_ceiling_mib: None,
                delivered: true,
            });
        let engine_missing = |e: BackendError| match e {
            BackendError::EngineMissing { detail } => RunnerRefusal::EngineMissing {
                device: device.into(),
                detail,
            },
            BackendError::DeviceLost { detail } | BackendError::Other { detail } => {
                RunnerRefusal::EngineMissing {
                    device: device.into(),
                    detail,
                }
            }
            BackendError::Timeout => RunnerRefusal::EngineMissing {
                device: device.into(),
                detail: "timeout reading versions".into(),
            },
        };
        let dev_v = self.backend.versions(d).map_err(engine_missing)?;
        let cpu_v = self
            .backend
            .versions(&cpu)
            .map_err(|e| RunnerRefusal::ReferenceFailed {
                detail: format!("{e:?}"),
            })?;
        let ref_started = std::time::Instant::now();
        let reference = self
            .backend
            .run(&cpu, model, task, PROBE_PROMPTS)
            .map_err(|e| RunnerRefusal::ReferenceFailed {
                detail: format!("{e:?}"),
            })?;
        let ref_elapsed_ms = ref_started.elapsed().as_secs_f64() * 1000.0;

        let mut agreement = Agreement::Agrees {
            method: match task {
                ProbeTask::Chat => AgreeMethod::TopTokens,
                ProbeTask::Embedding => AgreeMethod::Cosine,
            },
        };
        let (mut prefill, mut decode) = (None, None);
        let mut prompt_ms: Vec<f64> = Vec::new();
        let mut load_s: Option<f64> = None;
        let mut runs = 0;
        // Every run is compared with the CPU reference; the first bad one ends
        // the session (fail fast).
        let limit = std::time::Duration::from_secs(PROBE_RUN_TIMEOUT_SECS);
        for run in 1..=runs_for(task) {
            runs = run;
            let started = std::time::Instant::now();
            let result = self.backend.run(d, model, task, PROBE_PROMPTS);
            let result = match result {
                Ok(_) if started.elapsed() > limit => Err(BackendError::Timeout),
                r => r,
            };
            match result {
                Err(BackendError::Timeout) => {
                    agreement = Agreement::Disagrees {
                        disagreement: Disagreement::Timeout { run },
                    };
                    break;
                }
                Ok(r) => {
                    if let Some(why) = judge(run, &reference.outputs, &r.outputs) {
                        agreement = Agreement::Disagrees { disagreement: why };
                        break;
                    }
                    prefill = slowest(prefill, r.prefill_tps);
                    decode = slowest(decode, r.decode_tps);
                    prompt_ms.push(per_prompt_ms(&r, started.elapsed().as_secs_f64() * 1000.0));
                    load_s = load_s.into_iter().chain(r.load_s).reduce(f64::max);
                }
                Err(BackendError::EngineMissing { detail }) if run == 1 => {
                    return Err(RunnerRefusal::EngineMissing {
                        device: device.into(),
                        detail,
                    });
                }
                Err(BackendError::DeviceLost { detail })
                | Err(BackendError::Other { detail })
                | Err(BackendError::EngineMissing { detail }) => {
                    agreement = Agreement::Disagrees {
                        disagreement: Disagreement::DeviceLost { run, detail },
                    };
                    break;
                }
            }
        }
        let agrees = matches!(agreement, Agreement::Agrees { .. });
        let p90 = p90_of(&prompt_ms);
        let record = |dev: &MeasuredDevice, v: DeviceVersions, agreement, p, dc| ProbeRecord {
            schema_version: PROBE_SCHEMA_VERSION,
            key: ProbeKey {
                device: dev.id.clone(),
                device_kind: dev.kind,
                engine: v.engine,
                engine_version: v.engine_version,
                driver_version: v.driver_version,
                model: model.into(),
            },
            prompt_set: PROMPT_SET_ID.into(),
            runs,
            agreement,
            prefill_tps: p,
            decode_tps: dc,
            p90_ms: None,
            load_s: None,
            measured_at: now_utc.into(),
        };
        let dev_rec = record(
            d,
            dev_v,
            agreement,
            prefill.filter(|_| agrees),
            decode.filter(|_| agrees),
        );
        let mut dev_rec = dev_rec;
        dev_rec.p90_ms = p90.filter(|_| agrees);
        dev_rec.load_s = load_s.filter(|_| agrees);
        let mut cpu_rec = record(
            &cpu,
            cpu_v,
            Agreement::Agrees {
                method: AgreeMethod::Reference,
            },
            reference.prefill_tps,
            reference.decode_tps,
        );
        cpu_rec.runs = 1;
        // The CPU reference is one run: its p90 is that run's per-prompt time.
        cpu_rec.p90_ms = Some(per_prompt_ms(&reference, ref_elapsed_ms));
        cpu_rec.load_s = reference.load_s;
        Ok((dev_rec, cpu_rec))
    }
}

// ------------------------------------------------------- runtime demotion

/// A fault seen on a lane already in service.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RuntimeFault {
    Nan(String),
    DeviceLost(String),
}

/// Words an engine uses for a lost device, compared with spaces, `_` and `-`
/// removed and case folded (Vulkan `VK_ERROR_DEVICE_LOST`, CUDA, the NPU
/// driver, llama.cpp's own messages).
const DEVICE_LOST_MARKERS: &[&str] = &[
    "devicelost",
    "errordevicelost",
    "gpuhang",
    "ringtimeout",
    "npuhang",
    "deviceremoved",
];

/// Pure: classify one raw HTTP response from the engine for a route. An
/// embedding whose vector holds NaN (or that does not parse because it holds
/// a bare `NaN`) is [`RuntimeFault::Nan`]; a 5xx whose body says the device
/// was lost is [`RuntimeFault::DeviceLost`]. Anything else is `None`.
pub fn classify_runtime(route: &str, raw: &[u8]) -> Option<RuntimeFault> {
    let text = String::from_utf8_lossy(raw);
    let (head, body) = text.split_once("\r\n\r\n").unwrap_or(("", &text));
    let status: u16 = head
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse().ok())
        .unwrap_or(0);
    if status >= 500 {
        let folded: String = body
            .chars()
            .filter(|c| !matches!(c, ' ' | '_' | '-'))
            .flat_map(char::to_lowercase)
            .collect();
        if let Some(m) = DEVICE_LOST_MARKERS.iter().find(|m| folded.contains(*m)) {
            return Some(RuntimeFault::DeviceLost(format!("HTTP {status}: {m}")));
        }
        return None;
    }
    if status != 200 || !route.ends_with("/embeddings") {
        return None;
    }
    match serde_json::from_str::<serde_json::Value>(body.trim()) {
        Ok(v) => {
            let bad = v
                .get("data")
                .and_then(|d| d.as_array())
                .into_iter()
                .flatten()
                .filter_map(|i| i.get("embedding")?.as_array())
                .any(|e| e.iter().any(|x| !x.is_number()));
            bad.then(|| RuntimeFault::Nan("embedding holds a non-number".into()))
        }
        Err(_) if body.to_ascii_lowercase().contains("nan") => {
            Some(RuntimeFault::Nan("embedding holds NaN".into()))
        }
        Err(_) => None,
    }
}

/// Write the runtime demotion: a `Disagrees` record for (device, engine,
/// model) under the versions now, replacing an agreeing one. The CPU is the
/// reference and is never demoted. Returns the record written.
pub fn demote(
    cache: &mut ProbeCache,
    device: &MeasuredDevice,
    versions: &DeviceVersions,
    model: &str,
    fault: &RuntimeFault,
    now_utc: &str,
) -> Option<ProbeRecord> {
    if device.kind == DeviceKind::Cpu {
        return None;
    }
    let disagreement = match fault {
        RuntimeFault::Nan(d) => Disagreement::RuntimeNan { detail: d.clone() },
        RuntimeFault::DeviceLost(d) => Disagreement::RuntimeDeviceLost { detail: d.clone() },
    };
    let r = ProbeRecord {
        schema_version: PROBE_SCHEMA_VERSION,
        key: ProbeKey {
            device: device.id.clone(),
            device_kind: device.kind,
            engine: versions.engine.clone(),
            engine_version: versions.engine_version.clone(),
            driver_version: versions.driver_version.clone(),
            model: model.into(),
        },
        prompt_set: PROMPT_SET_ID.into(),
        runs: 0,
        agreement: Agreement::Disagrees { disagreement },
        prefill_tps: None,
        decode_tps: None,
        p90_ms: None,
        load_s: None,
        measured_at: now_utc.into(),
    };
    cache.upsert(r.clone());
    Some(r)
}

#[cfg(test)]
#[path = "experts_probe_tests.rs"]
mod tests;
