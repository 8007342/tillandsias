//! Order 2778-ui63 (openspec change `local-experts-router-pipeline`, task 2.2;
//! capability `local-experts-zero-config` ZC-1, ZC-2, ZC-4, ZC-5): the runtime
//! measurement record and the pure function from (measurement, catalog) to a
//! plan with a named rung.
//!
//! The binding order is 2773-wubi: a stock tray launch picks its models from
//! the hardware it finds, with no configuration. So:
//!
//! - No machine name and no per-machine limit enters this module. The litmus
//!   `experts-rungs-no-host-names` refuses one (its list is the fleet's
//!   attestation file names plus aliases).
//! - The measurement is taken on the HOST side, where the Local Router runs. A
//!   measurement taken inside a VM guest or a container sees the VM's slice of
//!   memory (a 4 GB WSL VM on a 64 GB machine), so [`derive`] refuses it with
//!   [`MeasurementRefusal::NotHostSide`] instead of sizing from it.
//! - The main lane is planned first (ZC-2). A loaded model whose lane is not
//!   known counts as the main lane's: the plan never displaces it.
//! - Experts take what remains. A floor ([`swap_floor_mib`]) keeps the sum of
//!   new resident sizes at or under available RAM minus the floor, so no rung
//!   causes swap (ZC-1, ROUTE-4's 10% headroom).
//! - The active rung is named from the ZC-4 ladder; every rung above it carries
//!   a typed reason from ZC-4's closed set, with a remedy.
//! - Parallelism is derived from what fits (ZC-5): the benchmark rule of one
//!   agent per host is not a product limit and does not appear here.
//! - Re-derivation: [`Rederive`] keeps the last measurement's key and answers a
//!   new plan only when the key changes.
//!
//! Relation to the other records. The capability record (CAP, order 2686-wvip)
//! stays static and carries no residency field; this measurement carries the
//! live part (free memory, what is loaded) and is never written into CAP. The
//! accel probe's `CapabilityDocument` is the device source the host adapter
//! reads (crates/tillandsias-headless/src/experts_measure.rs).
//!
//! Hooks left for sibling packets, typed and not implemented here:
//! - 2778-47r5 placement by measured speed behind the agreement probe:
//!   [`AgreementProbe`]. The default ([`UnprobedDefault`]) passes the device
//!   classes the product already drives (discrete GPU, Metal, CPU) and leaves
//!   an integrated GPU or an NPU at `probe-pending`, so nothing is placed on
//!   one before its probe exists. Memory is still accounted the same way.
//! - 2778-dy4p pulls: [`ModelInventory`]. A model reported missing makes its
//!   rung `needs-download` with the catalog's download size
//!   ([`Plan::needs_download`]); the plan never pulls. A candidate whose
//!   licence class is not ungated and permissive ([`licence_admits`]) is
//!   dropped before ranking and listed in [`Plan::excluded`]; it is never a
//!   candidate, whatever it would fit. The host's inventory is
//!   crates/tillandsias-headless/src/experts_inventory.rs.
//! - 2778-zczq residency enforcement: [`Plan::actions`] lists the loads and
//!   Experts unloads the plan implies. Nothing here sends them.
//!
//! @trace order:2778-ui63, order:2773-wubi, order:2778-66qw, spec:inference-policy-router

use serde::{Deserialize, Serialize};

/// Bumped when the plan JSON changes shape.
pub const PLAN_SCHEMA_VERSION: u32 = 1;

/// ROUTE-4: a model must fit device memory with at least 10% headroom.
pub const HEADROOM_PERCENT: u64 = 10;

/// The least RAM the floor keeps free for the OS and the tray, whatever the
/// machine's size.
pub const MIN_FLOOR_MIB: u64 = 1024;

/// RAM that free memory may hide is rounded to this when keying a measurement,
/// so the plan does not flap on a few MiB of page-cache movement.
pub const REDERIVE_GRAIN_MIB: u64 = 256;

// ---------------------------------------------------------------- measurement

/// Where the measurement was taken.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Vantage {
    /// On the machine itself, where the Local Router runs.
    Host,
    /// Inside a VM guest (WSL2, the macOS VM): sees the VM's slice only.
    VmGuest,
    /// Inside a container or forge.
    Container,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum DeviceKind {
    Cpu,
    /// A GPU with its own memory.
    DiscreteGpu,
    /// A GPU that shares system RAM. A "dedicated" figure it reports is a
    /// carve-out of system RAM, never a pool of its own.
    IntegratedGpu,
    /// Apple unified memory through Metal: system RAM is the pool.
    Metal,
    /// An NPU: its models live in system RAM.
    Npu,
}

impl DeviceKind {
    /// Whether models on this device draw from system RAM.
    pub fn uses_system_ram(self) -> bool {
        !matches!(self, DeviceKind::DiscreteGpu)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeasuredDevice {
    /// A stable device key (`gpu0`, `npu0`, `metal`, `cpu`), never a machine name.
    pub id: String,
    pub kind: DeviceKind,
    /// `nvidia`, `amd`, `intel`, `apple`, `unknown`.
    pub vendor: String,
    /// Discrete GPU only: its memory.
    pub vram_total_mib: Option<u64>,
    /// Discrete GPU only: free memory as read now.
    pub vram_free_mib: Option<u64>,
    /// Integrated GPU: the system RAM it may address (carve-out plus GTT).
    /// Recorded for 2778-47r5; the RAM pool is still the limit.
    pub shared_ceiling_mib: Option<u64>,
    /// Whether the device reaches the inference engine (passed through to the
    /// container, or the host-native engine sees it).
    pub delivered: bool,
}

/// The lane a loaded model belongs to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Lane {
    Main,
    Experts,
    /// Not known. Treated as the main lane's: never displaced.
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LoadedModel {
    pub id: String,
    /// Resident size as measured, or the catalog estimate when the engine does
    /// not report one (`resident_measured` says which).
    pub resident_mib: u64,
    pub resident_measured: bool,
    /// The device key it is loaded on.
    pub device: String,
    pub lane: Lane,
}

/// The runtime measurement (ZC-1). Live data: never written into CAP.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Measurement {
    pub vantage: Vantage,
    pub ram_total_mib: u64,
    /// `MemAvailable` (or the platform's equivalent), loaded models already out.
    pub ram_available_mib: u64,
    /// RAM promised to a VM guest that available memory may not show yet (a
    /// VM that balloons up to half of RAM). Subtracted from the budget.
    pub ram_reserved_mib: u64,
    pub devices: Vec<MeasuredDevice>,
    pub loaded: Vec<LoadedModel>,
}

impl Measurement {
    /// The fields the plan depends on, rounded so noise does not re-derive.
    pub fn rederive_key(&self) -> String {
        let g = |v: u64| v / REDERIVE_GRAIN_MIB;
        let mut k = format!(
            "{:?}|{}|{}|{}",
            self.vantage,
            g(self.ram_total_mib),
            g(self.ram_available_mib),
            g(self.ram_reserved_mib)
        );
        for d in &self.devices {
            k.push_str(&format!(
                "|{}:{:?}:{:?}:{:?}:{}",
                d.id,
                d.kind,
                d.vram_total_mib.map(g),
                d.vram_free_mib.map(g),
                d.delivered
            ));
        }
        let mut loaded: Vec<String> = self
            .loaded
            .iter()
            .map(|l| format!("{}@{}:{:?}:{}", l.id, l.device, l.lane, g(l.resident_mib)))
            .collect();
        loaded.sort();
        k.push('|');
        k.push_str(&loaded.join(","));
        k
    }
}

// -------------------------------------------------------------------- catalog

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum CatalogRole {
    Main,
    Embedder,
    Explainer,
}

/// One candidate model. Sizes are estimates the bake-off and 2778-47r5's
/// measurement replace; the order within a role is preference order.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Candidate {
    pub id: String,
    pub role: CatalogRole,
    /// Explainers only: the rung this model serves.
    pub rung: Option<Rung>,
    pub quant: String,
    /// Weights resident size.
    pub weights_mib: u64,
    /// KV cache per 1024 tokens of context, per parallel slot.
    pub kv_mib_per_1k: u64,
    /// Compute buffers and engine overhead.
    pub overhead_mib: u64,
    pub ctx_max: u64,
    pub ctx_min: u64,
    /// 2778-dy4p: the download size, reported with `needs-download`.
    #[serde(default)]
    pub download_bytes: u64,
    /// 2778-dy4p: the licence class, as images/models/lemonade-catalog.tsv
    /// spells it: `open:<spdx>` or `gated:<name>`. Only an `open:` class
    /// whose SPDX id is in [`PERMISSIVE_LICENCES`] is ever a candidate.
    #[serde(default)]
    pub licence: String,
}

/// 2778-dy4p: the SPDX ids a model may carry and still be a candidate: the
/// permissive register (crates/tillandsias-headless/src/imagegen_tiers.rs
/// `PERMISSIVE_LICENCES`; a headless test keeps the two equal). Anything else
/// (gated, community, research, non-commercial, unknown) needs the operator's
/// accept-licence decision, which the router never makes.
pub const PERMISSIVE_LICENCES: &[&str] = &[
    "apache-2.0",
    "mit",
    "bsd-2-clause",
    "bsd-3-clause",
    "creativeml-openrail-m",
    "openrail++",
    "openrail",
    "openrail-m",
    "cc-by-4.0",
];

/// Whether a licence class admits a model as a candidate: `open:<spdx>` with
/// a permissive id. `gated:*`, a non-permissive `open:*`, and an empty or
/// unknown class are refused (fail closed).
pub fn licence_admits(class: &str) -> bool {
    class.strip_prefix("open:").is_some_and(|spdx| {
        PERMISSIVE_LICENCES.contains(&spdx.trim().to_ascii_lowercase().as_str())
    })
}

/// 2844-8bbc: the licence class of a present model that is not in the
/// catalog. It is already on disk, so using it needs no licence decision; it
/// is never a download candidate (its `download_bytes` is 0 and it is only
/// ever planned when the inventory reports it on disk). A download still goes
/// through [`licence_admits`].
pub const ON_DISK_LICENCE: &str = "on-disk:present";

fn admits_candidate(c: &Candidate) -> bool {
    licence_admits(&c.licence) || c.licence == ON_DISK_LICENCE
}

/// 2844-8bbc: what a present model is for, from Lemonade's `type`/`labels`,
/// else the catalog, else the name (`embed`, `rerank`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum PresentKind {
    Chat,
    Embedding,
    /// Reranker, image, speech, ...: never a main or an embedder.
    Other,
}

/// 2844-8bbc: one model the host's engine reports on disk.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PresentModel {
    pub id: String,
    pub kind: PresentKind,
    /// The engine's reported size, when it reports one.
    pub size_bytes: Option<u64>,
    /// The best agreeing decode speed a probe record holds for this id.
    pub measured_decode_tps: Option<f64>,
}

/// The weights estimate for a present model: the reported size, else the
/// largest `<n>B` parameter count in its id at Q4 (~0.6 GiB per billion).
/// `None` when neither is known: such a model is never planned, since its fit
/// cannot be shown.
fn present_weights_mib(p: &PresentModel) -> Option<u64> {
    if let Some(b) = p.size_bytes.filter(|b| *b > 0) {
        return Some(b.div_ceil(1024 * 1024));
    }
    let id = p.id.to_ascii_lowercase();
    let bytes = id.as_bytes();
    let mut best: Option<f64> = None;
    for (i, ch) in bytes.iter().enumerate() {
        if *ch != b'b' || i == 0 || !bytes[i - 1].is_ascii_digit() {
            continue;
        }
        if bytes.get(i + 1).is_some_and(|n| n.is_ascii_alphanumeric()) {
            continue;
        }
        let mut j = i;
        while j > 0 && (bytes[j - 1].is_ascii_digit() || bytes[j - 1] == b'.') {
            j -= 1;
        }
        if j > 0 && bytes[j - 1].is_ascii_alphabetic() {
            continue;
        }
        if let Ok(n) = id[j..i].parse::<f64>() {
            best = Some(best.map_or(n, |b: f64| b.max(n)));
        }
    }
    best.map(|n| (n * 0.6 * 1024.0).ceil() as u64)
}

/// 2844-8bbc: the catalog extended with the present models it does not name,
/// for the main and embedder roles.
///
/// Ranking rule within a role (the order [`derive`] tries candidates in; it
/// takes the first that is on disk and fits, so a model too large for the
/// budget is passed over for the next):
/// 1. catalog candidates, in catalog order (their rung): a present one wins;
/// 2. then present models the catalog does not name that carry a measured
///    claim (an agreeing probe record), fastest first;
/// 3. then the rest, largest estimated size first, so the largest that fits
///    the role's headroom is taken.
///
/// A present model of [`PresentKind::Other`], or with no size estimate, is
/// never added. Catalog candidates keep their place, so with nothing present
/// the result is the catalog unchanged.
pub fn with_present(cat: &[Candidate], present: &[PresentModel]) -> Vec<Candidate> {
    let mut out = cat.to_vec();
    // A present chat model the catalog names only as an explainer is also a
    // main candidate, with the catalog's own figures: otherwise a host whose
    // only present main is too large would admit that explainer and leave
    // main none, although the same model fits as main.
    let mut as_main: Vec<Candidate> = present
        .iter()
        .filter(|p| p.kind == PresentKind::Chat)
        .filter(|p| {
            !cat.iter()
                .any(|c| c.role == CatalogRole::Main && c.id.eq_ignore_ascii_case(&p.id))
        })
        .filter_map(|p| {
            cat.iter()
                .find(|c| c.role == CatalogRole::Explainer && c.id.eq_ignore_ascii_case(&p.id))
        })
        .map(|c| Candidate {
            role: CatalogRole::Main,
            rung: None,
            ..c.clone()
        })
        .collect();
    as_main.sort_by(|a, b| b.weights_mib.cmp(&a.weights_mib).then(a.id.cmp(&b.id)));
    as_main.dedup_by(|a, b| a.id == b.id);
    let mut extra: Vec<(&PresentModel, Candidate)> = present
        .iter()
        .filter(|p| !cat.iter().any(|c| c.id.eq_ignore_ascii_case(&p.id)))
        .filter_map(|p| {
            let weights = present_weights_mib(p)?;
            let (role, kv, overhead, ctx) = match p.kind {
                PresentKind::Chat => (CatalogRole::Main, 160, 400, (32768, 8192)),
                PresentKind::Embedding => (CatalogRole::Embedder, 56, 100, (8192, 2048)),
                PresentKind::Other => return None,
            };
            Some((
                p,
                Candidate {
                    id: p.id.clone(),
                    role,
                    rung: None,
                    quant: "present".into(),
                    weights_mib: weights,
                    kv_mib_per_1k: kv,
                    overhead_mib: overhead,
                    ctx_max: ctx.0,
                    ctx_min: ctx.1,
                    download_bytes: 0,
                    licence: ON_DISK_LICENCE.into(),
                },
            ))
        })
        .collect();
    extra.sort_by(|(a, ca), (b, cb)| {
        let ka = a.measured_decode_tps.unwrap_or(-1.0);
        let kb = b.measured_decode_tps.unwrap_or(-1.0);
        kb.total_cmp(&ka)
            .then(cb.weights_mib.cmp(&ca.weights_mib))
            .then(ca.id.cmp(&cb.id))
    });
    out.extend(extra.into_iter().map(|(_, c)| c));
    // After every other main: a larger present main still wins when it fits.
    out.extend(as_main);
    out
}

impl Candidate {
    pub fn resident_mib(&self, ctx: u64, parallel: u64) -> u64 {
        self.weights_mib + self.kv_mib_per_1k * ctx.div_ceil(1024) * parallel + self.overhead_mib
    }
}

#[allow(clippy::too_many_arguments)]
fn cand(
    id: &str,
    role: CatalogRole,
    rung: Option<Rung>,
    quant: &str,
    weights_mib: u64,
    kv_mib_per_1k: u64,
    overhead_mib: u64,
    ctx: (u64, u64),
) -> Candidate {
    Candidate {
        id: id.to_string(),
        role,
        rung,
        quant: quant.to_string(),
        weights_mib,
        kv_mib_per_1k,
        overhead_mib,
        ctx_max: ctx.0,
        ctx_min: ctx.1,
        // A GGUF download is the weights file: its size is the resident
        // weights estimate (the catalog's sizes are the GGUF file sizes).
        download_bytes: weights_mib * 1024 * 1024,
        // Every compiled-in candidate is Apache-2.0 (Qwen3, Qwen3.5,
        // nomic-embed-text-v1; lemonade-catalog.tsv `open:apache-2.0`).
        licence: "open:apache-2.0".to_string(),
    }
}

/// The compiled-in candidates. Weights from the GGUF file sizes in
/// images/models/lemonade-catalog.tsv and design section 4.2; KV from each
/// architecture's layers x KV heads x head dim at f16. ESTIMATES: the engine's
/// measured resident size replaces them once 2778-47r5 records it.
pub fn default_catalog() -> Vec<Candidate> {
    use CatalogRole::*;
    vec![
        // main lane, largest first
        cand(
            "Qwen3-14B-GGUF",
            Main,
            None,
            "Q4_K_M",
            7629,
            160,
            400,
            (32768, 8192),
        ),
        cand(
            "Qwen3-4B-Instruct-2507-GGUF",
            Main,
            None,
            "Q4_K_M",
            2384,
            144,
            300,
            (32768, 8192),
        ),
        cand(
            "Qwen3-1.7B-GGUF",
            Main,
            None,
            "Q4_K_M",
            1060,
            112,
            200,
            (16384, 4096),
        ),
        // embedders
        cand(
            "Qwen3-Embedding-0.6B-GGUF",
            Embedder,
            None,
            "Q8_0",
            610,
            56,
            100,
            (8192, 2048),
        ),
        cand(
            "nomic-embed-text-v1-GGUF",
            Embedder,
            None,
            "F16",
            70,
            6,
            40,
            (2048, 2048),
        ),
        // explainers, by rung
        cand(
            "Qwen3.5-2B-GGUF",
            Explainer,
            Some(Rung::ExplainLarge),
            "Q4_K_M",
            1280,
            64,
            250,
            (8192, 4096),
        ),
        cand(
            "Qwen3-4B-Instruct-2507-GGUF",
            Explainer,
            Some(Rung::ExplainLarge),
            "Q4_K_M",
            2384,
            144,
            300,
            (8192, 4096),
        ),
        cand(
            "Qwen3.5-0.8B-GGUF",
            Explainer,
            Some(Rung::ExplainSmall),
            "Q4_K_M",
            731,
            48,
            200,
            (8192, 4096),
        ),
        cand(
            "Qwen3-1.7B-GGUF",
            Explainer,
            Some(Rung::ExplainSmall),
            "Q4_K_M",
            1060,
            112,
            200,
            (8192, 4096),
        ),
    ]
}

// ---------------------------------------------------------------------- rungs

/// The ZC-4 ladder, highest first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Rung {
    ExplainLarge,
    ExplainSmall,
    Excerpts,
    ExcerptsLexical,
}

impl Rung {
    pub const LADDER: [Rung; 4] = [
        Rung::ExplainLarge,
        Rung::ExplainSmall,
        Rung::Excerpts,
        Rung::ExcerptsLexical,
    ];

    pub fn name(self) -> &'static str {
        match self {
            Rung::ExplainLarge => "explain-large",
            Rung::ExplainSmall => "explain-small",
            Rung::Excerpts => "excerpts",
            Rung::ExcerptsLexical => "excerpts-lexical",
        }
    }
}

/// ZC-4's closed set of reasons a rung is unavailable.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Reason {
    NeedsDownload,
    LicenceNotAccepted,
    DoesNotFit,
    WouldEvictMain,
    DeviceNotDelivered,
    EngineMissing,
    ProbeFailed,
    ProbePending,
    Busy,
    EmbedderUnavailable,
}

impl Reason {
    pub fn token(self) -> &'static str {
        match self {
            Reason::NeedsDownload => "needs-download",
            Reason::LicenceNotAccepted => "licence-not-accepted",
            Reason::DoesNotFit => "does-not-fit",
            Reason::WouldEvictMain => "would-evict-main",
            Reason::DeviceNotDelivered => "device-not-delivered",
            Reason::EngineMissing => "engine-missing",
            Reason::ProbeFailed => "probe-failed",
            Reason::ProbePending => "probe-pending",
            Reason::Busy => "busy",
            Reason::EmbedderUnavailable => "embedder-unavailable",
        }
    }

    pub fn remedy(self) -> &'static str {
        match self {
            Reason::NeedsDownload => {
                "accept the download in the tray; the router never pulls on its own"
            }
            Reason::LicenceNotAccepted => "accept the model's licence (/accept-licence)",
            Reason::DoesNotFit => {
                "free memory or close other models; the rung re-derives when memory changes"
            }
            Reason::WouldEvictMain => "use a smaller main model; Experts never evict the main lane",
            Reason::DeviceNotDelivered => "pass the device to the inference container",
            Reason::EngineMissing => "install the engine for this device's vendor",
            Reason::ProbeFailed => "the device failed the agreement probe; the CPU serves instead",
            Reason::ProbePending => "the agreement probe has not run on this device yet",
            Reason::Busy => "try again; the router answers busy rather than churn models",
            Reason::EmbedderUnavailable => {
                "start the embedder; until then use lexical search (grep)"
            }
        }
    }
}

// ---------------------------------------------------------------------- hooks

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProbeVerdict {
    Passed,
    Pending,
    Failed,
}

/// Measured speed of one model on one device (2778-47r5's probe record).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct MeasuredSpeed {
    pub prefill_tps: Option<f64>,
    pub decode_tps: Option<f64>,
    /// 2918-exrb: p90 per-prompt wall time on the probe set, in ms.
    pub p90_ms: Option<f64>,
}

/// 2918-exrb: the latency SLO a small resident model's class must meet, as
/// p90 per-prompt wall time on the probe set (experts-probe-v1, 16-token
/// chat answers), in ms. A device whose measured p90 meets it is placed by
/// least GPU memory first ([`vram_rank`]): RAM is plentiful and VRAM scarce
/// (operator direction 2026-12-16). Measured on an APU 2026-12-17: the 4B
/// classifier p90 is 658 ms on the CPU, the 0.6B embedder 58 ms
/// (plan/issues/small-model-placement-design-2026-12-17.md).
pub fn latency_slo_ms(role: CatalogRole) -> Option<f64> {
    match role {
        CatalogRole::Embedder => Some(100.0),
        _ => Some(1000.0),
    }
}

/// 2918-exrb: the order devices are preferred in when each meets the SLO:
/// the device that spends the least GPU memory first.
fn vram_rank(kind: DeviceKind) -> u8 {
    match kind {
        DeviceKind::Npu => 0,
        DeviceKind::Cpu => 1,
        DeviceKind::IntegratedGpu => 2,
        DeviceKind::DiscreteGpu | DeviceKind::Metal => 3,
    }
}

/// Whether a device has passed the repeated output-agreement probe against
/// the CPU. 2778-47r5 answers it from the probe record
/// ([`crate::experts_probe::MeasuredProbe`]); [`UnprobedDefault`] is the
/// answer with no record.
pub trait AgreementProbe {
    /// Device level: whether the device may hold any Experts model.
    fn verdict(&self, device: &MeasuredDevice) -> ProbeVerdict;

    /// Per model: a device that disagreed for this model is never used for
    /// it. Without a per-model answer, the device's verdict.
    fn verdict_for(&self, device: &MeasuredDevice, _model: &str) -> ProbeVerdict {
        self.verdict(device)
    }

    /// The model's measured speed on the device, when the probe measured it.
    /// Placement prefers NPU, iGPU, GPU, CPU unless this says a later device
    /// is faster.
    fn speed(&self, _device: &MeasuredDevice, _model: &str) -> Option<MeasuredSpeed> {
        None
    }

    /// Whether a rung's explainer is fast enough on a device to serve that
    /// rung. With no measurement a 2-4B explainer on the CPU waits for one
    /// (design 4.2: a new excerpt's CPU prefill is seconds), and every other
    /// pairing passes.
    fn speed_admits(&self, device: &MeasuredDevice, _model: &str, rung: Rung) -> ProbeVerdict {
        match (device.kind, rung) {
            (DeviceKind::Cpu, Rung::ExplainLarge) => ProbeVerdict::Pending,
            _ => ProbeVerdict::Passed,
        }
    }
}

/// Until 2778-47r5 lands: the device classes the product already drives pass;
/// an integrated GPU and an NPU stay pending, so nothing is placed on them
/// (an iGPU that also drives the display is not churned).
pub struct UnprobedDefault;

impl AgreementProbe for UnprobedDefault {
    fn verdict(&self, d: &MeasuredDevice) -> ProbeVerdict {
        match d.kind {
            DeviceKind::Cpu | DeviceKind::DiscreteGpu | DeviceKind::Metal => ProbeVerdict::Passed,
            DeviceKind::IntegratedGpu | DeviceKind::Npu => ProbeVerdict::Pending,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Availability {
    OnDisk,
    NeedsDownload,
    LicenceNotAccepted,
    /// Not asked yet; planned as if present (2778-dy4p answers it).
    Unknown,
}

/// Hook for 2778-dy4p: whether a model is on disk. The plan never pulls.
pub trait ModelInventory {
    fn availability(&self, id: &str) -> Availability;
}

pub struct InventoryUnknown;

impl ModelInventory for InventoryUnknown {
    fn availability(&self, _id: &str) -> Availability {
        Availability::Unknown
    }
}

// ----------------------------------------------------------------------- plan

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Placement {
    /// `main`, `embedder` or `explainer`.
    pub role: String,
    pub model: String,
    pub quant: String,
    pub ctx: u64,
    pub parallel: u64,
    pub device: String,
    pub resident_mib: u64,
    /// True when the model is already loaded and kept as it is.
    pub already_loaded: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RungStatus {
    pub rung: Rung,
    /// `active`, `fallback` (below the active rung) or `unavailable`.
    pub status: String,
    pub reason: Option<Reason>,
    pub remedy: Option<String>,
    /// The model that would serve it, when one was considered.
    pub model: Option<String>,
    /// 2778-dy4p: with `needs-download`, the model's download size.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub download_bytes: Option<u64>,
}

/// 2778-dy4p: a model the plan would use and that is not on disk. Reported,
/// never pulled: the download is the operator's decision.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NeedsDownload {
    /// `main`, `embedder` or the rung's name.
    pub role: String,
    pub model: String,
    pub bytes: u64,
}

/// 2778-dy4p: a catalog model dropped before ranking because its licence is
/// not ungated and permissive. Never a candidate.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Excluded {
    pub model: String,
    pub licence: String,
}

/// What the plan implies for the router to do. 2778-zczq enforces these.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "kebab-case")]
pub enum Action {
    Load {
        model: String,
        device: String,
        ctx: u64,
        parallel: u64,
    },
    UnloadExperts {
        model: String,
    },
}

/// A device that was seen and not used, with why (for 2778-47r5). With a
/// `model`, the device was skipped for that model only (it disagreed with the
/// CPU for it); without, for every model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceNote {
    pub device: String,
    pub reason: Reason,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Budget {
    pub ram_floor_mib: u64,
    /// Available RAM minus the reservation and the floor, before any placement.
    pub ram_budget_mib: u64,
    /// New resident RAM the plan adds (loads not already resident).
    pub ram_new_resident_mib: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Plan {
    pub schema_version: u32,
    pub active_rung: Rung,
    pub main: Option<Placement>,
    /// Main lane's reason when no main model fits.
    pub main_reason: Option<Reason>,
    pub embedder: Option<Placement>,
    pub explainer: Option<Placement>,
    pub rungs: Vec<RungStatus>,
    pub actions: Vec<Action>,
    pub unused_devices: Vec<DeviceNote>,
    pub budget: Budget,
    pub measurement_key: String,
    /// 2778-dy4p: what the plan would download, with sizes. Nothing pulls it.
    #[serde(default)]
    pub needs_download: Vec<NeedsDownload>,
    /// 2778-dy4p: catalog models excluded by licence before ranking.
    #[serde(default)]
    pub excluded: Vec<Excluded>,
}

impl Plan {
    /// One status line: `rung=<name> main=<model>@<device> ... skipped=<rung>:<reason>,...`.
    pub fn status_line(&self) -> String {
        let p = |o: &Option<Placement>| {
            o.as_ref()
                .map(|p| format!("{}@{}", p.model, p.device))
                .unwrap_or_else(|| "none".into())
        };
        let skipped: Vec<String> = self
            .rungs
            .iter()
            .filter_map(|r| Some(format!("{}:{}", r.rung.name(), r.reason?.token())))
            .collect();
        format!(
            "experts-rung={} main={} embedder={} explainer={} parallel={} skipped={}",
            self.active_rung.name(),
            p(&self.main),
            p(&self.embedder),
            p(&self.explainer),
            self.explainer.as_ref().map(|e| e.parallel).unwrap_or(0),
            if skipped.is_empty() {
                "none".into()
            } else {
                skipped.join(",")
            }
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "refusal", rename_all = "kebab-case")]
pub enum MeasurementRefusal {
    /// Measured inside a VM guest or container: its RAM is the VM's slice.
    NotHostSide { vantage: Vantage },
    /// No RAM figure at all.
    NoMemoryReading,
}

/// The ROUTE-4 / ZC-1 floor: at least 10% of RAM, never less than 1 GiB.
pub fn swap_floor_mib(ram_total_mib: u64) -> u64 {
    (ram_total_mib * HEADROOM_PERCENT / 100).max(MIN_FLOOR_MIB)
}

/// Available RAM minus the reservation and the swap floor: the RAM pool's
/// budget before any placement ([`Budget::ram_budget_mib`]).
pub fn ram_budget_mib(m: &Measurement) -> u64 {
    m.ram_available_mib
        .min(m.ram_total_mib.saturating_sub(m.ram_reserved_mib))
        .saturating_sub(swap_floor_mib(m.ram_total_mib))
}

/// 2845-fkc3: how long a strictly better (main, embedder) must keep fitting
/// with the margin before the plan steps up to it.
pub const UPGRADE_DWELL_SECS: u64 = 300;

/// 2845-fkc3: the room a NEW admission must leave beyond its need. It is the
/// pool headroom ([`HEADROOM_PERCENT`], the share a GPU pool already keeps
/// back) applied to the RAM budget, which is what is left AFTER the swap
/// floor, so the floor is not counted twice. It is never less than
/// [`REDERIVE_GRAIN_MIB`], the noise the measurement key already ignores.
/// Keeping a resident plan does not need it: the margin is the band.
pub fn room_margin_mib(m: &Measurement) -> u64 {
    (ram_budget_mib(m) * HEADROOM_PERCENT / 100).max(REDERIVE_GRAIN_MIB)
}

/// 2845-fkc3: what the planner remembers between launches.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlanMemory {
    /// The previous plan's main, embedder and explainer models.
    #[serde(default)]
    pub main: Option<String>,
    #[serde(default)]
    pub embedder: Option<String>,
    #[serde(default)]
    pub explainer: Option<String>,
    /// A strictly better pick that fits with the margin, and when it was
    /// first seen to (UNIX seconds).
    #[serde(default)]
    pub candidate: Option<Pick>,
    #[serde(default)]
    pub first_fit_at: Option<u64>,
}

impl PlanMemory {
    pub fn from_json(s: &str) -> Self {
        serde_json::from_str(s).unwrap_or_default()
    }
    pub fn to_json(&self) -> String {
        serde_json::to_string_pretty(self).unwrap_or_default()
    }
    fn pick(&self) -> Pick {
        Pick {
            main: self.main.clone(),
            embedder: self.embedder.clone(),
            explainer: self.explainer.clone(),
        }
    }
}

/// The models a plan places, by role.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pick {
    #[serde(default)]
    pub main: Option<String>,
    #[serde(default)]
    pub embedder: Option<String>,
    #[serde(default)]
    pub explainer: Option<String>,
}

impl Pick {
    pub fn of(p: &Plan) -> Self {
        let id = |o: &Option<Placement>| o.as_ref().map(|x| x.model.clone());
        Pick {
            main: id(&p.main),
            embedder: id(&p.embedder),
            explainer: id(&p.explainer),
        }
    }
    fn remember(&self) -> PlanMemory {
        PlanMemory {
            main: self.main.clone(),
            embedder: self.embedder.clone(),
            explainer: self.explainer.clone(),
            candidate: None,
            first_fit_at: None,
        }
    }
}

/// Rank of a model in its role, best first; none ranks last. An explainer
/// ranks by its rung first (explain-large above explain-small).
fn rank(cat: &[Candidate], role: CatalogRole, id: &Option<String>) -> usize {
    id.as_ref().map_or(usize::MAX, |id| {
        cat.iter()
            .filter(|c| c.role == role)
            .position(|c| &c.id == id)
            .map(|i| {
                let rung = cat
                    .iter()
                    .find(|c| c.role == role && &c.id == id)
                    .and_then(|c| c.rung)
                    .map_or(0, |r| r as usize);
                rung * 100_000 + i
            })
            .unwrap_or(usize::MAX - 1)
    })
}

fn ranks(cat: &[Candidate], p: &Pick) -> [usize; 3] {
    [
        rank(cat, CatalogRole::Main, &p.main),
        rank(cat, CatalogRole::Embedder, &p.embedder),
        rank(cat, CatalogRole::Explainer, &p.explainer),
    ]
}

/// Whether `a` is strictly better than `b`, in the order main, embedder,
/// explainer: a later role never outweighs an earlier one.
fn better(cat: &[Candidate], a: &Pick, b: &Pick) -> bool {
    ranks(cat, a) < ranks(cat, b)
}

/// 2845-fkc3: what launch did to one role, against the previous plan.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum RoleChange {
    /// The same model as the previous plan.
    Kept,
    /// A new model, or a better one, that fitted with the margin.
    Admitted,
    /// A worse model or none: the previous one no longer fitted.
    SteppedDown,
    /// No model, as before.
    None,
}

impl RoleChange {
    pub fn token(self) -> &'static str {
        match self {
            RoleChange::Kept => "kept",
            RoleChange::Admitted => "admitted",
            RoleChange::SteppedDown => "stepped-down",
            RoleChange::None => "none",
        }
    }
}

/// Per role (`main`, `embedder`, `explainer`), what `now` is against `prev`.
pub fn role_changes(
    cat: &[Candidate],
    prev: &PlanMemory,
    now: &Pick,
) -> [(&'static str, RoleChange); 3] {
    let (pr, nr) = (ranks(cat, &prev.pick()), ranks(cat, now));
    let was = prev.pick();
    let ids = [
        (&was.main, &now.main),
        (&was.embedder, &now.embedder),
        (&was.explainer, &now.explainer),
    ];
    let names = ["main", "embedder", "explainer"];
    std::array::from_fn(|i| {
        let (w, n) = ids[i];
        let c = match (w, n) {
            (None, None) => RoleChange::None,
            _ if w == n => RoleChange::Kept,
            _ if nr[i] < pr[i] => RoleChange::Admitted,
            _ => RoleChange::SteppedDown,
        };
        (names[i], c)
    })
}

/// `cat` with the main, embedder and explainer roles each limited to the one
/// model `keep` names (none when it names none).
fn limited(cat: &[Candidate], keep: &Pick) -> Vec<Candidate> {
    cat.iter()
        .filter(|c| {
            let k = match c.role {
                CatalogRole::Main => &keep.main,
                CatalogRole::Embedder => &keep.embedder,
                CatalogRole::Explainer => &keep.explainer,
            };
            k.as_ref() == Some(&c.id)
        })
        .cloned()
        .collect()
}

/// 2845-fkc3: [`derive`] with a margin and hysteresis, pure over
/// (measurement, previous memory, now).
///
/// - A new admission or a step up needs need + [`room_margin_mib`]: the
///   fresh plan is derived with the margin taken out of available RAM.
/// - The previous main, embedder and explainer are kept while they still fit
///   WITHOUT the margin, placed in that order (main, then embedder, then the
///   explainer), so keeping an explainer never crowds out the other two.
///   When only the explainer no longer fits, it alone steps down; when main
///   or the embedder no longer fits, the plan steps down to the fresh one at
///   once.
/// - A strictly better pick (main first, then embedder, then explainer)
///   replaces the kept one only after it has kept fitting with the margin
///   for [`UPGRADE_DWELL_SECS`].
/// - A loaded main is never evicted: [`derive`] keeps it in either plan.
pub fn derive_steady(
    m: &Measurement,
    cat: &[Candidate],
    probe: &dyn AgreementProbe,
    inventory: &dyn ModelInventory,
    prev: &PlanMemory,
    now: u64,
) -> Result<(Plan, PlanMemory), MeasurementRefusal> {
    let mut strict_m = m.clone();
    strict_m.ram_available_mib = m
        .ram_available_mib
        .min(m.ram_total_mib.saturating_sub(m.ram_reserved_mib))
        .saturating_sub(room_margin_mib(m));
    let fresh = derive(&strict_m, cat, probe, inventory)?;
    let fresh_pick = Pick::of(&fresh);
    let prev_pick = prev.pick();
    if prev_pick == Pick::default() {
        return Ok((fresh, fresh_pick.remember()));
    }
    // Keep: only the previous models, no margin. First all three, then main
    // and embedder alone (the explainer steps down by itself).
    let mut held = None;
    for keep in [
        prev_pick.clone(),
        Pick {
            explainer: None,
            ..prev_pick.clone()
        },
    ] {
        let kept = derive(m, &limited(cat, &keep), probe, inventory)?;
        if Pick::of(&kept) == keep {
            held = Some((kept, keep));
            break;
        }
    }
    let Some((mut kept, kept_pick)) = held else {
        // Main or the embedder is below need without the margin.
        return Ok((fresh, fresh_pick.remember()));
    };
    // What the limited catalog cannot say, the fresh plan does.
    if kept.main.is_none() {
        kept.main_reason = fresh.main_reason;
    }
    if kept.explainer.is_none() {
        for r in kept.rungs.iter_mut() {
            if r.status == "unavailable"
                && let Some(f) = fresh.rungs.iter().find(|f| f.rung == r.rung)
                && f.status == "unavailable"
            {
                *r = f.clone();
            }
        }
    }
    if !better(cat, &fresh_pick, &kept_pick) {
        return Ok((kept, kept_pick.remember()));
    }
    let since = match (&prev.candidate, prev.first_fit_at) {
        (Some(c), Some(t)) if *c == fresh_pick => t,
        _ => now,
    };
    if now.saturating_sub(since) >= UPGRADE_DWELL_SECS {
        return Ok((fresh, fresh_pick.remember()));
    }
    let mut mem = kept_pick.remember();
    mem.candidate = Some(fresh_pick);
    mem.first_fit_at = Some(since);
    Ok((kept, mem))
}

struct Pool {
    /// Device keys drawing from this pool, best first.
    devices: Vec<String>,
    budget: i64,
}

struct Pools {
    list: Vec<Pool>,
}

impl Pools {
    /// Try a candidate across the pools in order; the largest (ctx, parallel)
    /// on the first pool where it fits. `extra` adds to one pool's budget (to ask
    /// "would it fit if the main lane's model were gone"). `reserve` is room
    /// that must remain in some pool after the placement, for a later stage.
    fn fit(
        &self,
        c: &Candidate,
        parallels: &[u64],
        extra: Option<(usize, i64)>,
        reserve: i64,
    ) -> Option<(usize, u64, u64, u64)> {
        (0..self.list.len()).find_map(|i| {
            self.fit_on(i, c, parallels, extra, reserve)
                .map(|(ctx, par, r)| (i, ctx, par, r))
        })
    }

    /// The largest (ctx, parallel) of `c` on pool `i`, or None.
    fn fit_on(
        &self,
        i: usize,
        c: &Candidate,
        parallels: &[u64],
        extra: Option<(usize, i64)>,
        reserve: i64,
    ) -> Option<(u64, u64, u64)> {
        let pool = &self.list[i];
        let mut ctx = c.ctx_max;
        loop {
            for &par in parallels {
                let r = c.resident_mib(ctx, par) as i64;
                let bonus = extra.filter(|(p, _)| *p == i).map(|(_, b)| b).unwrap_or(0);
                let left = pool.budget + bonus - r;
                let reserve_ok = reserve <= 0
                    || left >= reserve
                    || self
                        .list
                        .iter()
                        .enumerate()
                        .any(|(j, p)| j != i && p.budget >= reserve);
                if left >= 0 && reserve_ok {
                    return Some((ctx, par, r as u64));
                }
            }
            if ctx <= c.ctx_min {
                return None;
            }
            ctx = (ctx / 2).max(c.ctx_min);
        }
    }

    /// The first reserve level, highest first, at which `c` fits.
    fn fit_reserving(
        &self,
        c: &Candidate,
        parallels: &[u64],
        levels: &[i64],
    ) -> Option<(usize, u64, u64, u64)> {
        levels.iter().find_map(|&r| self.fit(c, parallels, None, r))
    }
}

/// Placement preference among devices that agree (2778-47r5): NPU, iGPU,
/// GPU, CPU. A measured speed overrides it (`slots`).
fn preference(kind: DeviceKind) -> u8 {
    match kind {
        DeviceKind::Npu => 0,
        DeviceKind::IntegratedGpu => 1,
        DeviceKind::DiscreteGpu | DeviceKind::Metal => 2,
        DeviceKind::Cpu => 3,
    }
}

/// A device a candidate may go on: (pool index, device key).
type Slot = (usize, String);

/// The slots for one Experts model, best first: every device whose probe
/// passed for this model, in [`preference`] order, except that a device with
/// a measured speed moves ahead of each earlier device measured slower. A
/// device that disagreed for this model is noted and left out.
fn slots(
    pools: &Pools,
    m: &Measurement,
    probe: &dyn AgreementProbe,
    model: &str,
    metric: fn(&MeasuredSpeed) -> Option<f64>,
    slo_ms: Option<f64>,
    notes: &mut Vec<DeviceNote>,
) -> Vec<Slot> {
    let mut all: Vec<(Slot, u8, Option<f64>)> = Vec::new();
    // 2918-exrb: devices measured within the SLO, ranked by least VRAM.
    let mut within: Vec<(Slot, u8)> = Vec::new();
    for (i, pool) in pools.list.iter().enumerate() {
        for id in &pool.devices {
            let d = device_or_cpu(m, id);
            match probe.verdict_for(&d, model) {
                ProbeVerdict::Passed => {}
                ProbeVerdict::Failed => {
                    let note = DeviceNote {
                        device: id.clone(),
                        reason: Reason::ProbeFailed,
                        model: Some(model.into()),
                    };
                    if !notes.contains(&note) {
                        notes.push(note);
                    }
                    continue;
                }
                ProbeVerdict::Pending => continue,
            }
            let measured = probe.speed(&d, model);
            let p90 = measured.as_ref().and_then(|s| s.p90_ms);
            if let (Some(p), Some(slo)) = (p90, slo_ms)
                && p <= slo
            {
                within.push(((i, id.clone()), vram_rank(d.kind)));
                continue;
            }
            let speed = measured.as_ref().and_then(metric);
            all.push(((i, id.clone()), preference(d.kind), speed));
        }
    }
    all.sort_by_key(|(_, rank, _)| *rank);
    within.sort_by_key(|(_, rank)| *rank);
    // Selection: every device within the SLO first, least VRAM first; then
    // the first in preference order, unless a later device is measured
    // faster than it (both measured).
    let mut out: Vec<Slot> = within.into_iter().map(|(s, _)| s).collect();
    while !all.is_empty() {
        let mut best = 0;
        for j in 1..all.len() {
            if let (Some(sj), Some(sb)) = (all[j].2, all[best].2)
                && sj > sb
            {
                best = j;
            }
        }
        out.push(all.remove(best).0);
    }
    out
}

fn place(
    pools: &mut Pools,
    role: &str,
    c: &Candidate,
    device: String,
    (i, ctx, par, r): (usize, u64, u64, u64),
    actions: &mut Vec<Action>,
) -> Placement {
    let pool = &mut pools.list[i];
    pool.budget -= r as i64;
    actions.push(Action::Load {
        model: c.id.clone(),
        device: device.clone(),
        ctx,
        parallel: par,
    });
    Placement {
        role: role.into(),
        model: c.id.clone(),
        quant: c.quant.clone(),
        ctx,
        parallel: par,
        device,
        resident_mib: r,
        already_loaded: false,
    }
}

fn loaded_placement(role: &str, l: &LoadedModel, cat: &[Candidate]) -> Placement {
    let c = cat.iter().find(|c| c.id == l.id);
    Placement {
        role: role.into(),
        model: l.id.clone(),
        quant: c
            .map(|c| c.quant.clone())
            .unwrap_or_else(|| "unknown".into()),
        ctx: c.map(|c| c.ctx_min).unwrap_or(0),
        parallel: 1,
        device: l.device.clone(),
        resident_mib: l.resident_mib,
        already_loaded: true,
    }
}

/// The measured device by key; the CPU when none is listed.
fn device_or_cpu(m: &Measurement, dev: &str) -> MeasuredDevice {
    m.devices
        .iter()
        .find(|d| d.id == dev)
        .cloned()
        .unwrap_or(MeasuredDevice {
            id: dev.into(),
            kind: DeviceKind::Cpu,
            vendor: "unknown".into(),
            vram_total_mib: None,
            vram_free_mib: None,
            shared_ceiling_mib: None,
            delivered: true,
        })
}

/// The pure plan (ZC-1, ZC-2, ZC-4, ZC-5). Same inputs, same plan.
pub fn derive(
    m: &Measurement,
    cat: &[Candidate],
    probe: &dyn AgreementProbe,
    inventory: &dyn ModelInventory,
) -> Result<Plan, MeasurementRefusal> {
    if m.vantage != Vantage::Host {
        return Err(MeasurementRefusal::NotHostSide { vantage: m.vantage });
    }
    if m.ram_total_mib == 0 {
        return Err(MeasurementRefusal::NoMemoryReading);
    }
    // 2778-dy4p: a model whose licence is not ungated and permissive is never
    // a candidate. It is dropped here, before any ranking or fit, so the best
    // fit cannot be one; the plan names it with its licence class.
    let mut excluded: Vec<Excluded> = Vec::new();
    for c in cat.iter().filter(|c| !admits_candidate(c)) {
        if !excluded.iter().any(|e| e.model == c.id) {
            excluded.push(Excluded {
                model: c.id.clone(),
                licence: if c.licence.is_empty() {
                    "unknown".into()
                } else {
                    c.licence.clone()
                },
            });
        }
    }
    let admitted: Vec<Candidate> = cat
        .iter()
        .filter(|c| admits_candidate(c))
        .cloned()
        .collect();
    let full_cat = cat;
    let cat = admitted.as_slice();
    let floor = swap_floor_mib(m.ram_total_mib);
    let ram_budget = ram_budget_mib(m);

    // Experts models already loaded are ours to re-plan: their memory returns
    // to the pool they sit on. Main (and unknown-lane) models are never touched.
    let reclaim = |dev: &str| -> u64 {
        m.loaded
            .iter()
            .filter(|l| l.lane == Lane::Experts && l.device == dev)
            .map(|l| l.resident_mib)
            .sum()
    };
    let ram_devices: Vec<&MeasuredDevice> = m
        .devices
        .iter()
        .filter(|d| d.kind.uses_system_ram())
        .collect();
    let ram_reclaim: u64 = m
        .loaded
        .iter()
        .filter(|l| {
            l.lane == Lane::Experts
                && !m
                    .devices
                    .iter()
                    .any(|d| d.id == l.device && d.kind == DeviceKind::DiscreteGpu)
        })
        .map(|l| l.resident_mib)
        .sum();

    let mut unused = Vec::new();
    let mut usable = |d: &MeasuredDevice| -> bool {
        if !d.delivered {
            unused.push(DeviceNote {
                device: d.id.clone(),
                reason: Reason::DeviceNotDelivered,
                model: None,
            });
            return false;
        }
        match probe.verdict(d) {
            ProbeVerdict::Passed => true,
            ProbeVerdict::Pending => {
                unused.push(DeviceNote {
                    device: d.id.clone(),
                    reason: Reason::ProbePending,
                    model: None,
                });
                false
            }
            ProbeVerdict::Failed => {
                unused.push(DeviceNote {
                    device: d.id.clone(),
                    reason: Reason::ProbeFailed,
                    model: None,
                });
                false
            }
        }
    };

    // Pools: discrete GPUs (largest budget first), then system RAM.
    let mut gpu_pools: Vec<Pool> = Vec::new();
    for d in m
        .devices
        .iter()
        .filter(|d| d.kind == DeviceKind::DiscreteGpu)
    {
        if !usable(d) {
            continue;
        }
        let total = d.vram_total_mib.unwrap_or(0);
        let free = d.vram_free_mib.unwrap_or(total);
        let used = total.saturating_sub(free).saturating_sub(reclaim(&d.id));
        let budget = (total * (100 - HEADROOM_PERCENT) / 100) as i64 - used as i64;
        gpu_pools.push(Pool {
            devices: vec![d.id.clone()],
            budget,
        });
    }
    gpu_pools.sort_by_key(|p| std::cmp::Reverse(p.budget));
    // Order within RAM: Metal, a probed iGPU/NPU, then the CPU.
    let mut ram_devs: Vec<String> = Vec::new();
    for kind in [
        DeviceKind::Metal,
        DeviceKind::IntegratedGpu,
        DeviceKind::Npu,
    ] {
        for d in ram_devices.iter().filter(|d| d.kind == kind) {
            if usable(d) {
                ram_devs.push(d.id.clone());
            }
        }
    }
    ram_devs.push("cpu".into());
    let mut pools = Pools { list: gpu_pools };
    pools.list.push(Pool {
        devices: ram_devs,
        budget: (ram_budget + ram_reclaim) as i64,
    });

    let mut actions = Vec::new();
    let by_role = |r: CatalogRole| cat.iter().filter(move |c| c.role == r);
    let present = |c: &&Candidate| {
        matches!(
            inventory.availability(&c.id),
            Availability::OnDisk | Availability::Unknown
        )
    };

    // The smallest resident of each Experts stage, for the reserves below.
    let min_of = |role: CatalogRole, rung: Option<Rung>| -> i64 {
        by_role(role)
            .filter(|c| c.rung == rung)
            .filter(present)
            .map(|c| c.resident_mib(c.ctx_min, 1))
            .min()
            .unwrap_or(0) as i64
    };
    let embed_min = min_of(CatalogRole::Embedder, None);
    let large_min = min_of(CatalogRole::Explainer, Some(Rung::ExplainLarge));
    let small_min = min_of(CatalogRole::Explainer, Some(Rung::ExplainSmall));

    let device_of = |dev: &str| device_or_cpu(m, dev);
    let on_ram_dev = |dev: &str| {
        !m.devices
            .iter()
            .any(|d| d.id == dev && d.kind == DeviceKind::DiscreteGpu)
    };

    // --- main lane first (ZC-2)
    let resident_main: Vec<&LoadedModel> = m
        .loaded
        .iter()
        .filter(|l| matches!(l.lane, Lane::Main | Lane::Unknown))
        .collect();
    let mut main_reason = None;
    let main = if let Some(l) = resident_main
        .iter()
        .find(|l| l.lane == Lane::Main)
        .or(resident_main.first())
    {
        // Already loaded: kept, and its memory is already out of `available`.
        Some(loaded_placement("main", l, cat))
    } else {
        // 2844-8bbc rule. The main lane is planned first (ZC-2) but must
        // leave the embedder room, since every Experts rung above
        // excerpts-lexical needs it. So the main candidate is chosen at two
        // floors in turn: first the first candidate in rank order that fits
        // beside the embedder's smallest resident, then (only when none does)
        // the first that fits at all. A smaller main beside the embedder thus
        // beats a larger one that crowds it out. Once chosen, the model keeps
        // its place and only its context gives way, down to its own minimum,
        // to leave room for explain-large, then explain-small, then the
        // embedder alone (ZC-2, ZC-4): an explainer never downgrades main.
        // When no main fits beside the embedder, main is still kept (it is
        // not itself a rung) and the trade is recorded as the excerpts
        // rung's `would-evict-main`. The margin is the existing one: the
        // swap floor and the pool headroom.
        let levels = [embed_min + large_min, embed_min + small_min, embed_min, 0];
        let pick = [embed_min, 0].iter().find_map(|&floor_r| {
            let at: Vec<i64> = levels.iter().copied().filter(|l| *l >= floor_r).collect();
            by_role(CatalogRole::Main)
                .filter(present)
                .find_map(|c| pools.fit_reserving(c, &[1], &at).map(|f| (c, f)))
        });
        match pick {
            Some((c, f)) => {
                let device = pools.list[f.0].devices[0].clone();
                Some(place(&mut pools, "main", c, device, f, &mut actions))
            }
            None => {
                main_reason = Some(if by_role(CatalogRole::Main).any(|c| present(&c)) {
                    Reason::DoesNotFit
                } else {
                    Reason::NeedsDownload
                });
                None
            }
        }
    };
    // The pool the main model sits on, and its size: "would it fit without it".
    let main_bonus = main.as_ref().and_then(|p| {
        let i = if on_ram_dev(&p.device) {
            Some(pools.list.len() - 1)
        } else {
            pools
                .list
                .iter()
                .position(|pool| pool.devices.contains(&p.device))
        };
        i.map(|i| (i, p.resident_mib as i64))
    });

    // --- Experts take what remains
    let parallels = [4u64, 2, 1];
    let mut rungs: Vec<RungStatus> = Vec::new();
    let unavailable = |rung: Rung, reason: Reason, model: Option<String>| RungStatus {
        rung,
        status: "unavailable".into(),
        reason: Some(reason),
        remedy: Some(reason.remedy().into()),
        download_bytes: model
            .as_ref()
            .filter(|_| reason == Reason::NeedsDownload)
            .and_then(|id| cat.iter().find(|c| &c.id == id))
            .map(|c| c.download_bytes),
        model,
    };
    // Whether the licence filter removed every candidate a stage had.
    let excluded_in = |role: CatalogRole, rung: Option<Rung>| {
        full_cat
            .iter()
            .any(|c| c.role == role && c.rung == rung && !admits_candidate(c))
    };

    // Embedder decides between excerpts and excerpts-lexical.
    // An embedding is all prefill: its slots rank by prefill speed.
    let embed_pick = by_role(CatalogRole::Embedder)
        .filter(present)
        .find_map(|c| {
            let sl = slots(
                &pools,
                m,
                probe,
                &c.id,
                |s| s.prefill_tps,
                latency_slo_ms(c.role),
                &mut unused,
            );
            [large_min, small_min, 0].iter().find_map(|&reserve| {
                sl.iter().find_map(|(i, dev)| {
                    pools
                        .fit_on(*i, c, &[1], None, reserve)
                        .map(|(ctx, par, r)| (c, dev.clone(), (*i, ctx, par, r)))
                })
            })
        });
    let mut embedder =
        embed_pick.map(|(c, dev, f)| place(&mut pools, "embedder", c, dev, f, &mut actions));

    let mut explainer = None;
    let active = if main.is_none() && embedder.is_some() {
        // 2844-8bbc: main takes precedence over every explainer. With no
        // main (none present fits, or none is on disk), no explainer is
        // admitted: the explainer rungs carry main's reason and the
        // embedder alone answers at excerpts.
        let r = main_reason.unwrap_or(Reason::DoesNotFit);
        for rung in [Rung::ExplainLarge, Rung::ExplainSmall] {
            rungs.push(unavailable(rung, r, None));
        }
        Rung::Excerpts
    } else if embedder.is_none() {
        let any_embedder = by_role(CatalogRole::Embedder).any(|c| present(&c));
        let r = if any_embedder
            && by_role(CatalogRole::Embedder)
                .filter(present)
                .any(|c| pools.fit(c, &[1], main_bonus, 0).is_some())
        {
            // 2844-8bbc: the main lane holds the room the embedder needs.
            Reason::WouldEvictMain
        } else if any_embedder {
            Reason::DoesNotFit
        } else if by_role(CatalogRole::Embedder).next().is_none()
            && excluded_in(CatalogRole::Embedder, None)
        {
            Reason::LicenceNotAccepted
        } else {
            Reason::NeedsDownload
        };
        for rung in [Rung::ExplainLarge, Rung::ExplainSmall] {
            rungs.push(unavailable(rung, Reason::EmbedderUnavailable, None));
        }
        rungs.push(unavailable(
            Rung::Excerpts,
            r,
            by_role(CatalogRole::Embedder)
                .find(|c| c.licence != ON_DISK_LICENCE)
                .map(|c| c.id.clone()),
        ));
        Rung::ExcerptsLexical
    } else {
        let mut chosen = None;
        for rung in [Rung::ExplainLarge, Rung::ExplainSmall] {
            let cands: Vec<&Candidate> = by_role(CatalogRole::Explainer)
                .filter(|c| c.rung == Some(rung))
                .collect();
            if cands.is_empty() {
                // Every candidate was excluded by licence: the operator's
                // accept-licence decision, not a download.
                let reason = if excluded_in(CatalogRole::Explainer, Some(rung)) {
                    Reason::LicenceNotAccepted
                } else {
                    Reason::NeedsDownload
                };
                rungs.push(unavailable(rung, reason, None));
                continue;
            }
            let on_disk: Vec<&Candidate> = cands.iter().copied().filter(present).collect();
            if on_disk.is_empty() {
                let reason = match inventory.availability(&cands[0].id) {
                    Availability::LicenceNotAccepted => Reason::LicenceNotAccepted,
                    _ => Reason::NeedsDownload,
                };
                rungs.push(unavailable(rung, reason, Some(cands[0].id.clone())));
                continue;
            }
            // The first (candidate, device) that fits and whose measured
            // speed admits the rung; one that fits but is not admitted names
            // the rung's reason.
            let mut held: Option<(ProbeVerdict, &Candidate)> = None;
            'cands: for c in &on_disk {
                let sl = slots(
                    &pools,
                    m,
                    probe,
                    &c.id,
                    |s| s.decode_tps,
                    latency_slo_ms(c.role),
                    &mut unused,
                );
                for (i, dev) in sl {
                    let Some((ctx, par, r)) = pools.fit_on(i, c, &parallels, None, 0) else {
                        continue;
                    };
                    match probe.speed_admits(&device_of(&dev), &c.id, rung) {
                        ProbeVerdict::Passed => {
                            chosen = Some((rung, *c, dev, (i, ctx, par, r)));
                            break 'cands;
                        }
                        v => {
                            if held.is_none_or(|(h, _)| h == ProbeVerdict::Pending) {
                                held = Some((v, *c));
                            }
                        }
                    }
                }
            }
            if chosen.is_some() {
                break;
            }
            if let Some((v, c)) = held {
                let reason = if v == ProbeVerdict::Failed {
                    Reason::ProbeFailed
                } else {
                    Reason::ProbePending
                };
                rungs.push(unavailable(rung, reason, Some(c.id.clone())));
                continue;
            }
            // Would it fit if the main lane's model were gone? Then say so.
            let reason = if on_disk
                .iter()
                .any(|c| pools.fit(c, &[1], main_bonus, 0).is_some())
            {
                Reason::WouldEvictMain
            } else {
                Reason::DoesNotFit
            };
            rungs.push(unavailable(rung, reason, Some(on_disk[0].id.clone())));
        }
        match chosen {
            Some((rung, c, dev, f)) => {
                explainer = Some(place(&mut pools, "explainer", c, dev, f, &mut actions));
                rung
            }
            None => Rung::Excerpts,
        }
    };
    for rung in Rung::LADDER {
        if rungs.iter().any(|r| r.rung == rung) {
            continue;
        }
        let model = match rung {
            r if r == active => explainer
                .as_ref()
                .or(embedder.as_ref())
                .filter(|_| rung != Rung::ExcerptsLexical)
                .map(|p| p.model.clone()),
            _ => None,
        };
        rungs.push(RungStatus {
            rung,
            status: if rung == active {
                "active".into()
            } else {
                "fallback".into()
            },
            reason: None,
            remedy: None,
            model,
            download_bytes: None,
        });
    }
    rungs.sort_by_key(|r| r.rung);

    // 2778-dy4p: what the plan would download, with sizes. Reported only.
    let mut needs_download: Vec<NeedsDownload> = Vec::new();
    let size_of = |id: &str| cat.iter().find(|c| c.id == id).map(|c| c.download_bytes);
    if main.is_none()
        && main_reason == Some(Reason::NeedsDownload)
        && let Some(c) = by_role(CatalogRole::Main).find(|c| c.licence != ON_DISK_LICENCE)
    {
        needs_download.push(NeedsDownload {
            role: "main".into(),
            model: c.id.clone(),
            bytes: c.download_bytes,
        });
    }
    for r in rungs
        .iter()
        .filter(|r| r.reason == Some(Reason::NeedsDownload))
    {
        if let Some(model) = &r.model
            && !needs_download.iter().any(|n| &n.model == model)
        {
            needs_download.push(NeedsDownload {
                role: if r.rung == Rung::Excerpts {
                    "embedder".into()
                } else {
                    r.rung.name().into()
                },
                model: model.clone(),
                bytes: size_of(model).unwrap_or(0),
            });
        }
    }

    // Experts models loaded now and not in the plan: unload (zczq enforces).
    let planned: Vec<&str> = [&embedder, &explainer]
        .iter()
        .filter_map(|p| p.as_ref().map(|p| p.model.as_str()))
        .collect();
    for l in m.loaded.iter().filter(|l| l.lane == Lane::Experts) {
        if !planned.contains(&l.id.as_str()) {
            actions.push(Action::UnloadExperts {
                model: l.id.clone(),
            });
        }
    }
    // A planned Experts model already loaded on the same device needs no load.
    for p in [&mut embedder, &mut explainer].into_iter().flatten() {
        if m.loaded
            .iter()
            .any(|l| l.lane == Lane::Experts && l.id == p.model && l.device == p.device)
        {
            p.already_loaded = true;
            actions.retain(|a| !matches!(a, Action::Load { model, .. } if model == &p.model));
        }
    }
    // New resident RAM: every planned load onto a RAM-backed device.
    let new_ram: u64 = [&main, &embedder, &explainer]
        .iter()
        .filter_map(|p| p.as_ref())
        .filter(|p| !p.already_loaded && on_ram_dev(&p.device))
        .map(|p| p.resident_mib)
        .sum();

    Ok(Plan {
        schema_version: PLAN_SCHEMA_VERSION,
        active_rung: active,
        main,
        main_reason,
        embedder,
        explainer,
        rungs,
        actions,
        unused_devices: unused,
        budget: Budget {
            ram_floor_mib: floor,
            ram_budget_mib: ram_budget,
            ram_new_resident_mib: new_ram,
        },
        measurement_key: m.rederive_key(),
        needs_download,
        excluded,
    })
}

/// Re-derivation (ZC-1): holds the last plan and answers a new one only when
/// the measurement's key changes.
#[derive(Default)]
pub struct Rederive {
    last_key: Option<String>,
    last: Option<Plan>,
}

impl Rederive {
    /// `Some(plan)` when the measurement changed (or on the first call);
    /// `None` when the plan in hand still holds.
    pub fn observe(
        &mut self,
        m: &Measurement,
        cat: &[Candidate],
        probe: &dyn AgreementProbe,
        inventory: &dyn ModelInventory,
    ) -> Result<Option<&Plan>, MeasurementRefusal> {
        let key = m.rederive_key();
        if self.last_key.as_deref() == Some(key.as_str()) {
            return Ok(None);
        }
        let plan = derive(m, cat, probe, inventory)?;
        self.last_key = Some(key);
        self.last = Some(plan);
        Ok(self.last.as_ref())
    }

    pub fn current(&self) -> Option<&Plan> {
        self.last.as_ref()
    }
}

#[cfg(test)]
#[path = "experts_rungs_tests.rs"]
mod tests;
