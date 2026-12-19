//! Order 2778-47r5: the HOST side of the output-agreement probe.
//!
//! - The probe cache file (`<cache dir>/tillandsias/experts-probe.json`) and
//!   the versions in force per device (driver from `/sys/module/<driver>`,
//!   engine version from the host Lemonade's health body), which key it: a
//!   driver or engine change makes a record stale.
//! - `--experts-probe --device <id> [--model <id>]`: the real runner. OPT-IN
//!   only: it loads a model on a device, so it never runs in tests, the gate
//!   or at launch. ONE device per invocation, under the `experts-probe` flock.
//!   It refuses a device that serves the main model (`main-resident`).
//!
//! No machine name enters this file (litmus experts-rungs-no-host-names).
//!
//! @trace order:2778-47r5, order:2656-qc8s, spec:inference-policy-router

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::time::Duration;
use tillandsias_core::experts_probe::{
    BackendError, DeviceVersions, ProbeBackend, ProbeCache, ProbeOutput, ProbeRecord, ProbeRunner,
    ProbeTask, RunResult, RuntimeFault, classify_runtime, demote,
};
use tillandsias_core::experts_rungs::{
    Availability, CatalogRole, DeviceKind, MeasuredDevice, Measurement, ModelInventory,
    default_catalog,
};

/// Where the probe records live on this host.
pub(crate) fn cache_path() -> PathBuf {
    let base = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".cache")))
        .unwrap_or_else(std::env::temp_dir);
    base.join("tillandsias").join("experts-probe.json")
}

pub(crate) fn load_cache() -> ProbeCache {
    std::fs::read_to_string(cache_path())
        .map(|b| ProbeCache::from_json(&b))
        .unwrap_or_default()
}

/// Pure (2978-9rkv): the llama.cpp backend the host Lemonade serves a GPU of
/// `vendor` with, from its system-info: the default one, else any installed
/// one, that lists that vendor's GPU. Vulkan on an NVIDIA host can list only
/// `cpu`. Without an answer it is vulkan, as before.
fn gpu_backend(system_info: Option<&str>, vendor: &str) -> String {
    let v: serde_json::Value = system_info
        .and_then(|b| serde_json::from_str(b).ok())
        .unwrap_or_default();
    let llama = &v["recipes"]["llamacpp"];
    let gpu = ["nvidia", "amd", "intel"]
        .iter()
        .find(|v| vendor.contains(**v))
        .map(|v| format!("{v}_gpu"));
    let serves = |b: &serde_json::Value| {
        b["state"] == "installed"
            && b["devices"]
                .as_array()
                .is_some_and(|ds| ds.iter().any(|d| d.as_str() == gpu.as_deref()))
    };
    let default = llama["default_backend"].as_str().unwrap_or("");
    let backends = llama["backends"].as_object();
    backends
        .filter(|bs| bs.get(default).is_some_and(serves))
        .map(|_| default)
        .or_else(|| {
            backends?
                .iter()
                .find(|(_, b)| serves(b))
                .map(|(k, _)| k.as_str())
        })
        .unwrap_or("vulkan")
        .to_string()
}

/// The host Lemonade's system-info body, when it answers.
fn read_system_info() -> Option<String> {
    crate::lemonade_host::http_call(
        crate::lemonade_host::PROBE_HOST,
        crate::lemonade_host::PROBE_PORT,
        "GET",
        "/api/v1/system-info",
        None,
        Duration::from_secs(5),
    )
    .ok()
    .filter(|(c, _)| *c == 200)
    .map(|(_, b)| b)
}

/// The engine that serves a device class (design 4.4).
pub(crate) fn engine_for(d: &MeasuredDevice, system_info: Option<&str>) -> String {
    match (d.kind, d.vendor.as_str()) {
        (DeviceKind::Cpu, _) => "llama.cpp-cpu",
        (DeviceKind::Metal, _) => "llama.cpp-metal",
        (DeviceKind::Npu, v) if v.contains("intel") => "openvino",
        (DeviceKind::Npu, v) if v.contains("amd") => "fastflowlm",
        (DeviceKind::Npu, _) => "npu-unknown",
        (_, v) => return format!("llama.cpp-{}", gpu_backend(system_info, v)),
    }
    .into()
}

/// The kernel module whose version keys a device's records.
fn driver_module(d: &MeasuredDevice) -> Option<&'static str> {
    let v = d.vendor.as_str();
    match d.kind {
        DeviceKind::Cpu | DeviceKind::Metal => None,
        DeviceKind::Npu if v.contains("intel") => Some("intel_vpu"),
        DeviceKind::Npu if v.contains("amd") => Some("amdxdna"),
        _ if v.contains("nvidia") => Some("nvidia"),
        _ if v.contains("amd") => Some("amdgpu"),
        _ if v.contains("intel") => Some("xe"),
        _ => None,
    }
}

/// Pure: the driver version from a module's `version` file, else the kernel
/// release (an in-tree module moves with the kernel).
pub(crate) fn driver_version(module_version: Option<&str>, kernel_release: &str) -> String {
    module_version
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| format!("kernel-{}", kernel_release.trim()))
}

/// Pure: the engine version from the host Lemonade's health body.
pub(crate) fn engine_version(health: Option<&str>) -> String {
    health
        .and_then(|b| serde_json::from_str::<serde_json::Value>(b).ok())
        .and_then(|v| v.get("version")?.as_str().map(str::to_string))
        .unwrap_or_else(|| "unknown".into())
}

/// The versions in force now, per device. Reads files, and asks the host
/// Lemonade for its system-info when it answered health; loads nothing.
pub(crate) fn versions_now(
    m: &Measurement,
    health: Option<&str>,
) -> BTreeMap<String, DeviceVersions> {
    let kernel = std::fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_default();
    let ev = engine_version(health);
    let si = health.and_then(|_| read_system_info());
    m.devices
        .iter()
        .map(|d| {
            let module = driver_module(d).and_then(|name| {
                std::fs::read_to_string(format!("/sys/module/{name}/version")).ok()
            });
            (
                d.id.clone(),
                DeviceVersions {
                    engine: engine_for(d, si.as_deref()),
                    engine_version: ev.clone(),
                    driver_version: driver_version(module.as_deref(), &kernel),
                },
            )
        })
        .collect()
}

/// The probe section of the `--experts-plan` report: every record, marked
/// fresh or stale under the versions now.
pub(crate) fn report_section(
    cache: &ProbeCache,
    versions: &BTreeMap<String, DeviceVersions>,
) -> serde_json::Value {
    use tillandsias_core::experts_probe::Lookup;
    let records: Vec<serde_json::Value> = cache
        .records
        .iter()
        .map(|r| {
            let state = match cache.lookup(&r.key.device, &r.key.model, versions.get(&r.key.device))
            {
                Lookup::Fresh(f) if f == r => "fresh",
                _ => "stale",
            };
            serde_json::json!({"state": state, "record": r})
        })
        .collect();
    serde_json::json!({
        "cache": cache_path(),
        "decode_floor_tps": {"explain-large": tillandsias_core::experts_probe::decode_floor_tps(
            tillandsias_core::experts_rungs::Rung::ExplainLarge)},
        "versions_now": versions,
        "records": records,
        "run": "tillandsias --experts-probe --device <id> [--model <id>] (opt-in; one device; loads a model)",
    })
}

// -------------------------------------------------------- runtime demotion

/// Pure: the demotion for a fault seen on `model`'s lane. The device is the
/// one the engine reports the model loaded on; a model on the CPU (the
/// reference) or not loaded is not demoted.
pub(crate) fn apply_demotion(
    cache: &mut ProbeCache,
    m: &Measurement,
    versions: &BTreeMap<String, DeviceVersions>,
    model: &str,
    fault: &RuntimeFault,
    now_utc: &str,
) -> Option<ProbeRecord> {
    let l = m.loaded.iter().find(|l| l.id == model)?;
    let d = m.devices.iter().find(|d| d.id == l.device)?;
    demote(cache, d, versions.get(&d.id)?, model, fault, now_utc)
}

/// The relay's [`ResultObserver`]: a lane in service that answers NaN or
/// loses its device is demoted for that model at once (a `Disagrees` record
/// with reason runtime-nan / runtime-device-lost), and the plan is
/// re-derived from the flipped cache. Classifying is cheap and inline; the
/// write and re-derivation run on a thread, off the guest's path.
pub(crate) struct RuntimeDemoter;

impl tillandsias_lemonade_relay::ResultObserver for RuntimeDemoter {
    fn observe(&self, route: &str, model: &str, raw: &[u8]) {
        let Some(fault) = classify_runtime(route, raw) else {
            return;
        };
        let model = model.to_string();
        std::thread::spawn(move || demote_now(&model, &fault));
    }
}

fn demote_now(model: &str, fault: &RuntimeFault) {
    let Ok((m, health)) =
        crate::experts_measure::read_measurement(crate::effective_inference_tier())
    else {
        return;
    };
    let versions = versions_now(&m, health.as_deref());
    let mut cache = load_cache();
    let now = chrono::Utc::now().to_rfc3339();
    let Some(r) = apply_demotion(&mut cache, &m, &versions, model, fault, &now) else {
        return;
    };
    if let Err(e) = save_cache(&cache) {
        tracing::warn!(error = %e, "experts probe: runtime demotion not written");
        return;
    }
    // The inventory is not re-read on this path: the status line is about the
    // device, and Unknown plans as before (2778-dy4p).
    let none = crate::experts_inventory::HostInventory::default();
    let (plan, _) = crate::experts_measure::report_with(&m, &cache, &versions, &none);
    tracing::warn!(
        device = %r.key.device, %model, ?fault,
        status = %plan["status_line"].as_str().unwrap_or(""),
        "experts probe: device demoted for this model at runtime; plan re-derived"
    );
}

/// 2845-fkc3: the previous plan's main and embedder and any pending upgrade,
/// beside the probe cache.
pub(crate) fn plan_memory_path() -> PathBuf {
    cache_path().with_file_name("experts-plan-memory.json")
}

pub(crate) fn load_plan_memory() -> tillandsias_core::experts_rungs::PlanMemory {
    std::fs::read_to_string(plan_memory_path())
        .map(|b| tillandsias_core::experts_rungs::PlanMemory::from_json(&b))
        .unwrap_or_default()
}

/// Write the plan memory through a temporary file and a rename.
pub(crate) fn save_plan_memory(
    mem: &tillandsias_core::experts_rungs::PlanMemory,
) -> Result<(), String> {
    let path = plan_memory_path();
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, mem.to_json()).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp, &path).map_err(|e| e.to_string())
}

/// Write the cache through a temporary file and a rename.
pub(crate) fn save_cache(cache: &ProbeCache) -> Result<(), String> {
    let path = cache_path();
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, cache.to_json()).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp, &path).map_err(|e| e.to_string())
}

// ------------------------------------------------------------- real backend

/// The real backend: the host Lemonade, targeted per device by its llama.cpp
/// backend. An NPU has no engine through it yet (2656-qc8s; FastFlowLM waits
/// on its licence): `engine-missing`.
struct LemonadeBackend {
    health: Option<String>,
    system_info: Option<String>,
}

/// Pure: the process that serves `model`, from the host Lemonade's health body.
fn server_pid(health: &str, model: &str) -> Option<u64> {
    let v: serde_json::Value = serde_json::from_str(health).ok()?;
    v.get("all_models_loaded")?
        .as_array()?
        .iter()
        .find(|m| m.get("model_name").and_then(|n| n.as_str()) == Some(model))?
        .get("pid")?
        .as_u64()
}

/// Pure: the load's time, when a new server process shows that the model was
/// really loaded. A model already loaded answers `/load` in a few ms, and an
/// unreadable health body says nothing; neither is a load time (2918-exrb).
fn real_load_s(before: Option<&str>, after: &str, model: &str, took_s: f64) -> Option<f64> {
    let now = server_pid(after, model)?;
    (server_pid(before?, model) != Some(now)).then_some(took_s)
}

impl LemonadeBackend {
    fn call(&self, method: &str, path: &str, body: Option<&str>) -> Result<String, BackendError> {
        match crate::lemonade_host::http_call(
            crate::lemonade_host::PROBE_HOST,
            crate::lemonade_host::PROBE_PORT,
            method,
            path,
            body,
            Duration::from_secs(tillandsias_core::experts_probe::PROBE_RUN_TIMEOUT_SECS),
        ) {
            Ok((200, b)) => Ok(b),
            Ok((c, b)) => Err(BackendError::Other {
                detail: format!("HTTP {c} on {path}: {b}"),
            }),
            Err(e) if e.contains("timed out") || e.contains("WouldBlock") => {
                Err(BackendError::Timeout)
            }
            Err(e) => Err(BackendError::DeviceLost { detail: e }),
        }
    }

    fn stats(&self) -> (Option<f64>, Option<f64>) {
        let Ok(b) = self.call("GET", "/api/v1/stats", None) else {
            return (None, None);
        };
        let v: serde_json::Value = serde_json::from_str(&b).unwrap_or_default();
        let f = |k: &str| v.get(k).and_then(|x| x.as_f64());
        let prefill = match (f("input_tokens"), f("time_to_first_token")) {
            (Some(n), Some(t)) if t > 0.0 => Some(n / t),
            _ => None,
        };
        (prefill, f("tokens_per_second"))
    }
}

fn min_opt(a: Option<f64>, b: Option<f64>) -> Option<f64> {
    match (a, b) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
    }
}

impl ProbeBackend for LemonadeBackend {
    fn versions(&self, d: &MeasuredDevice) -> Result<DeviceVersions, BackendError> {
        let m = Measurement {
            vantage: tillandsias_core::experts_rungs::Vantage::Host,
            ram_total_mib: 1,
            ram_available_mib: 0,
            ram_reserved_mib: 0,
            devices: vec![d.clone()],
            loaded: vec![],
        };
        versions_now(&m, self.health.as_deref())
            .remove(&d.id)
            .ok_or(BackendError::Other {
                detail: "no versions".into(),
            })
    }

    fn run(
        &self,
        d: &MeasuredDevice,
        model: &str,
        task: ProbeTask,
        prompts: &[&str],
    ) -> Result<RunResult, BackendError> {
        let backend = match d.kind {
            DeviceKind::Cpu => "cpu",
            DeviceKind::Metal => "metal",
            DeviceKind::IntegratedGpu | DeviceKind::DiscreteGpu => {
                &gpu_backend(self.system_info.as_deref(), &d.vendor)
            }
            DeviceKind::Npu => {
                return Err(BackendError::EngineMissing {
                    detail: format!(
                        "{} has no engine through the host Lemonade",
                        engine_for(d, None)
                    ),
                });
            }
        };
        let load = serde_json::json!({"model_name": model, "llamacpp_backend": backend});
        let before = self.call("GET", "/api/v1/health", None).ok();
        let started = std::time::Instant::now();
        self.call("POST", "/api/v1/load", Some(&load.to_string()))?;
        let took_s = started.elapsed().as_secs_f64();
        let load_s = self
            .call("GET", "/api/v1/health", None)
            .ok()
            .and_then(|after| real_load_s(before.as_deref(), &after, model, took_s));
        let started = std::time::Instant::now();
        let mut outputs = Vec::new();
        let (mut prefill, mut decode) = (None, None);
        match task {
            ProbeTask::Embedding => {
                let body = serde_json::json!({"model": model, "input": prompts});
                let b = self.call("POST", "/api/v1/embeddings", Some(&body.to_string()))?;
                let v: serde_json::Value = serde_json::from_str(&b).unwrap_or_default();
                for item in v
                    .get("data")
                    .and_then(|d| d.as_array())
                    .into_iter()
                    .flatten()
                {
                    let e = item
                        .get("embedding")
                        .and_then(|e| e.as_array())
                        .map(|a| {
                            a.iter()
                                .map(|x| x.as_f64().map(|f| f as f32).unwrap_or(f32::NAN))
                                .collect()
                        })
                        .unwrap_or_default();
                    outputs.push(ProbeOutput::Embedding(e));
                }
                prefill = self.stats().0;
            }
            ProbeTask::Chat => {
                for p in prompts {
                    let body = serde_json::json!({
                        "model": model,
                        "messages": [{"role": "user", "content": p}],
                        "temperature": 0,
                        "max_tokens": 24,
                        "stream": false,
                    });
                    let b =
                        self.call("POST", "/api/v1/chat/completions", Some(&body.to_string()))?;
                    let v: serde_json::Value = serde_json::from_str(&b).unwrap_or_default();
                    let text = v
                        .pointer("/choices/0/message/content")
                        .and_then(|c| c.as_str())
                        .unwrap_or("");
                    outputs.push(ProbeOutput::Tokens(
                        text.split_whitespace().map(str::to_string).collect(),
                    ));
                    let (p, dc) = self.stats();
                    prefill = min_opt(prefill, p);
                    decode = min_opt(decode, dc);
                }
            }
        }
        Ok(RunResult {
            outputs,
            prefill_tps: prefill,
            decode_tps: decode,
            prompts_ms: Some(started.elapsed().as_secs_f64() * 1000.0),
            load_s,
        })
    }
}

/// Pure: the `--device` and `--model` values.
pub(crate) fn parse_args(args: &[String]) -> (Option<String>, Option<String>) {
    let val = |flag: &str| {
        args.iter()
            .position(|a| a == flag)
            .and_then(|i| args.get(i + 1))
            .cloned()
    };
    (val("--device"), val("--model"))
}

/// `--experts-probe`: probe ONE device for ONE model against the CPU, under
/// the flock, and write the record. Exit 0 with a record (agreeing or not),
/// 2 on a usage or measurement problem, 4 when the runner refuses.
pub(crate) fn run_cli(args: &[String], tier: &str) -> i32 {
    let (device, model) = parse_args(args);
    let Some(device) = device else {
        eprintln!(
            "blocked:experts-probe:no-device (pass --device <id>; one device per run; see --experts-plan for ids)"
        );
        return 2;
    };
    let cat = default_catalog();
    let model = model.unwrap_or_else(|| {
        cat.iter()
            .find(|c| c.role == CatalogRole::Embedder)
            .map(|c| c.id.clone())
            .unwrap_or_default()
    });
    let task = match cat.iter().find(|c| c.id == model).map(|c| c.role) {
        Some(CatalogRole::Embedder) => ProbeTask::Embedding,
        _ => ProbeTask::Chat,
    };
    let _lock =
        match crate::resource_lock::acquire("experts-probe", Duration::from_secs(600), false) {
            Ok(g) => g,
            Err(e) => {
                eprintln!("blocked:experts-probe:lock ({e})");
                return 2;
            }
        };
    let (m, health) = match crate::experts_measure::read_measurement(tier) {
        Ok(x) => x,
        Err(code) => return code,
    };
    // 2978-9rkv: name the missing model here; otherwise its failed load reads as
    // an engine that is not running.
    let inventory = crate::experts_inventory::read_host_inventory();
    if inventory.sources.contains(&"lemonade")
        && inventory.availability(&model) == Availability::NeedsDownload
    {
        eprintln!("refused:experts-probe:model-not-downloaded ({model})");
        return 4;
    }
    let backend = LemonadeBackend {
        health,
        system_info: read_system_info(),
    };
    let now = chrono::Utc::now().to_rfc3339();
    match (ProbeRunner { backend: &backend }).probe(&m, &device, &model, task, &now) {
        Ok((dev, cpu)) => {
            let mut cache = load_cache();
            cache.upsert(cpu);
            cache.upsert(dev.clone());
            if let Err(e) = save_cache(&cache) {
                eprintln!(
                    "blocked:experts-probe:write {}: {e}",
                    cache_path().display()
                );
                return 2;
            }
            println!("{}", serde_json::to_string_pretty(&dev).unwrap_or_default());
            println!(
                "ok:experts-probe:{}:{}:{}",
                device,
                model,
                if dev.agrees() { "agrees" } else { "disagrees" }
            );
            0
        }
        Err(r) => {
            eprintln!("refused:experts-probe:{} ({})", r.token(), r.remedy());
            4
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn versions_key_on_driver_and_engine() {
        assert_eq!(driver_version(Some("575.64\n"), "6.1"), "575.64");
        assert_eq!(driver_version(None, "7.3.6\n"), "kernel-7.3.6");
        assert_eq!(driver_version(Some(" "), "7.3.6"), "kernel-7.3.6");
        assert_eq!(engine_version(Some(r#"{"version":"9.1.0"}"#)), "9.1.0");
        assert_eq!(engine_version(None), "unknown");
    }

    /// 2978-9rkv. The llamacpp recipe as Lemonade 2026.50.5 answers it on an NVIDIA host.
    #[test]
    fn the_gpu_backend_is_the_one_lemonade_serves_that_gpu_with() {
        let nv = r#"{"recipes":{"llamacpp":{"default_backend":"cuda","backends":{
            "cpu":{"state":"installed","devices":["cpu"]},
            "cuda":{"state":"installed","devices":["nvidia_gpu"]},
            "rocm":{"state":"unsupported","devices":["amd_gpu"]},
            "vulkan":{"state":"installed","devices":["cpu"]}}}}}"#;
        assert_eq!(gpu_backend(Some(nv), "nvidia"), "cuda");
        let no_default = nv.replace(r#""default_backend":"cuda","#, "");
        assert_eq!(gpu_backend(Some(&no_default), "nvidia"), "cuda");
        // Unsupported, so not used; and nothing else lists that GPU.
        assert_eq!(gpu_backend(Some(nv), "amd"), "vulkan");
        // An AMD host: both list the AMD GPU, and Lemonade's default is vulkan.
        let amd = r#"{"recipes":{"llamacpp":{"default_backend":"vulkan","backends":{
            "rocm":{"state":"installed","devices":["amd_gpu"]},
            "vulkan":{"state":"installed","devices":["amd_gpu","cpu"]}}}}}"#;
        assert_eq!(gpu_backend(Some(amd), "amd"), "vulkan");
        assert_eq!(gpu_backend(None, "nvidia"), "vulkan");
        // The record names it, so a Vulkan number never reads as a CUDA one.
        let d = MeasuredDevice {
            id: "gpu0".into(),
            kind: DeviceKind::DiscreteGpu,
            vendor: "nvidia".into(),
            vram_total_mib: None,
            vram_free_mib: None,
            shared_ceiling_mib: None,
            delivered: true,
        };
        assert_eq!(engine_for(&d, Some(nv)), "llama.cpp-cuda");
    }

    /// 2918-exrb: only a new server process is a load; a warm `/load` is not.
    #[test]
    fn a_load_time_counts_only_when_the_model_was_really_loaded() {
        let on = |pid: u64| {
            serde_json::json!({"all_models_loaded": [
                {"model_name": "other", "pid": 1},
                {"model_name": "emb", "pid": pid},
            ]})
            .to_string()
        };
        let none = r#"{"all_models_loaded":[]}"#;
        assert_eq!(real_load_s(Some(none), &on(7), "emb", 2.5), Some(2.5));
        // Moved from another backend: the old process is replaced.
        assert_eq!(real_load_s(Some(&on(7)), &on(8), "emb", 2.4), Some(2.4));
        assert_eq!(real_load_s(Some(&on(8)), &on(8), "emb", 0.002), None);
        // Unknown before, or not listed after: not a measurement.
        assert_eq!(real_load_s(None, &on(8), "emb", 2.5), None);
        assert_eq!(real_load_s(Some(none), none, "emb", 2.5), None);
    }

    #[test]
    fn args_name_one_device_and_a_model() {
        let a: Vec<String> = ["--experts-probe", "--device", "npu0", "--model", "m"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        assert_eq!(parse_args(&a), (Some("npu0".into()), Some("m".into())));
        assert_eq!(parse_args(&a[..1]), (None, None));
    }

    #[test]
    fn the_report_marks_fresh_and_stale_records() {
        use tillandsias_core::experts_probe::*;
        let mut cache = ProbeCache::new();
        cache.upsert(ProbeRecord {
            schema_version: PROBE_SCHEMA_VERSION,
            key: ProbeKey {
                device: "npu0".into(),
                device_kind: DeviceKind::Npu,
                engine: "openvino".into(),
                engine_version: "1".into(),
                driver_version: "d1".into(),
                model: "e".into(),
            },
            prompt_set: PROMPT_SET_ID.into(),
            runs: EMBED_PROBE_RUNS,
            agreement: Agreement::Agrees {
                method: AgreeMethod::Cosine,
            },
            prefill_tps: Some(1.0),
            decode_tps: None,
            p90_ms: None,
            load_s: None,
            measured_at: "t".into(),
        });
        let v = |d: &str| {
            BTreeMap::from([(
                "npu0".to_string(),
                DeviceVersions {
                    engine: "openvino".into(),
                    engine_version: "1".into(),
                    driver_version: d.into(),
                },
            )])
        };
        assert_eq!(
            report_section(&cache, &v("d1"))["records"][0]["state"],
            "fresh"
        );
        assert_eq!(
            report_section(&cache, &v("d2"))["records"][0]["state"],
            "stale"
        );
    }

    #[test]
    fn a_ready_igpu_lane_returning_nan_is_demoted_and_a_good_one_is_not() {
        use tillandsias_core::experts_probe::*;
        use tillandsias_core::experts_rungs::{
            InventoryUnknown, Lane, LoadedModel, MeasuredDevice, Vantage, derive,
        };
        let emb = "Qwen3-Embedding-0.6B-GGUF";
        let dev = |id: &str, kind| MeasuredDevice {
            id: id.into(),
            kind,
            vendor: "amd".into(),
            vram_total_mib: None,
            vram_free_mib: None,
            shared_ceiling_mib: None,
            delivered: true,
        };
        let m = Measurement {
            vantage: Vantage::Host,
            ram_total_mib: 65536,
            ram_available_mib: 50000,
            ram_reserved_mib: 0,
            devices: vec![
                dev("cpu", DeviceKind::Cpu),
                dev("gpu0", DeviceKind::IntegratedGpu),
            ],
            loaded: vec![LoadedModel {
                id: emb.into(),
                resident_mib: 800,
                resident_measured: false,
                device: "gpu0".into(),
                lane: Lane::Experts,
            }],
        };
        let versions: BTreeMap<String, DeviceVersions> = m
            .devices
            .iter()
            .map(|d| {
                (
                    d.id.clone(),
                    DeviceVersions {
                        engine: engine_for(d, None),
                        engine_version: "1".into(),
                        driver_version: "d1".into(),
                    },
                )
            })
            .collect();
        let mut cache = ProbeCache::new();
        cache.upsert(ProbeRecord {
            schema_version: PROBE_SCHEMA_VERSION,
            key: ProbeKey {
                device: "gpu0".into(),
                device_kind: DeviceKind::IntegratedGpu,
                engine: "llama.cpp-vulkan".into(),
                engine_version: "1".into(),
                driver_version: "d1".into(),
                model: emb.into(),
            },
            prompt_set: PROMPT_SET_ID.into(),
            runs: EMBED_PROBE_RUNS,
            agreement: Agreement::Agrees {
                method: AgreeMethod::Cosine,
            },
            prefill_tps: Some(900.0),
            decode_tps: None,
            p90_ms: None,
            load_s: None,
            measured_at: "t".into(),
        });
        let embedder_device = |c: &ProbeCache| {
            let p = MeasuredProbe {
                cache: c,
                versions: &versions,
            };
            derive(&m, &default_catalog(), &p, &InventoryUnknown)
                .unwrap()
                .embedder
                .unwrap()
                .device
        };
        assert_eq!(embedder_device(&cache), "gpu0");
        let route = "/api/v1/embeddings";
        // negative control: a good answer flips nothing
        let good = b"HTTP/1.1 200 OK\r\n\r\n{\"data\":[{\"embedding\":[0.5,0.25]}]}";
        assert!(classify_runtime(route, good).is_none());
        assert_eq!(embedder_device(&cache), "gpu0");
        // NaN: the cache flips and the next plan does not place there
        let bad = b"HTTP/1.1 200 OK\r\n\r\n{\"data\":[{\"embedding\":[NaN,0.25]}]}";
        let fault = classify_runtime(route, bad).unwrap();
        let r = apply_demotion(&mut cache, &m, &versions, emb, &fault, "t").unwrap();
        assert_eq!(r.key.device, "gpu0");
        assert!(
            !cache
                .records
                .iter()
                .any(|x| x.key.device == "gpu0" && x.agrees())
        );
        assert_ne!(embedder_device(&cache), "gpu0");
        // device-lost on a model not loaded anywhere: nothing to demote
        let lost = RuntimeFault::DeviceLost("x".into());
        assert!(apply_demotion(&mut cache, &m, &versions, "other", &lost, "t").is_none());
    }
}
