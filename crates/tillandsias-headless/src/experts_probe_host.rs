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
    BackendError, DeviceVersions, ProbeBackend, ProbeCache, ProbeOutput, ProbeRunner, ProbeTask,
    RunResult,
};
use tillandsias_core::experts_rungs::{
    CatalogRole, DeviceKind, MeasuredDevice, Measurement, default_catalog,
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

/// The engine that serves a device class (design 4.4).
pub(crate) fn engine_for(d: &MeasuredDevice) -> &'static str {
    match (d.kind, d.vendor.as_str()) {
        (DeviceKind::Cpu, _) => "llama.cpp-cpu",
        (DeviceKind::Metal, _) => "llama.cpp-metal",
        (DeviceKind::Npu, v) if v.contains("intel") => "openvino",
        (DeviceKind::Npu, v) if v.contains("amd") => "fastflowlm",
        (DeviceKind::Npu, _) => "npu-unknown",
        _ => "llama.cpp-vulkan",
    }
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

/// The versions in force now, per device. Reads files only; loads nothing.
pub(crate) fn versions_now(
    m: &Measurement,
    health: Option<&str>,
) -> BTreeMap<String, DeviceVersions> {
    let kernel = std::fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_default();
    let ev = engine_version(health);
    m.devices
        .iter()
        .map(|d| {
            let module = driver_module(d).and_then(|name| {
                std::fs::read_to_string(format!("/sys/module/{name}/version")).ok()
            });
            (
                d.id.clone(),
                DeviceVersions {
                    engine: engine_for(d).into(),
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

// ------------------------------------------------------------- real backend

/// The real backend: the host Lemonade, targeted per device by its llama.cpp
/// backend. An NPU has no engine through it yet (2656-qc8s; FastFlowLM waits
/// on its licence): `engine-missing`.
struct LemonadeBackend {
    health: Option<String>,
}

impl LemonadeBackend {
    fn call(&self, method: &str, path: &str, body: Option<&str>) -> Result<String, BackendError> {
        match crate::lemonade_host::http_call(
            crate::lemonade_host::PROBE_HOST,
            crate::lemonade_host::PROBE_PORT,
            method,
            path,
            body,
            Duration::from_secs(300),
        ) {
            Ok((200, b)) => Ok(b),
            Ok((c, b)) => Err(BackendError::Other {
                detail: format!("HTTP {c} on {path}: {b}"),
            }),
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
            DeviceKind::IntegratedGpu | DeviceKind::DiscreteGpu => "vulkan",
            DeviceKind::Npu => {
                return Err(BackendError::EngineMissing {
                    detail: format!("{} has no engine through the host Lemonade", engine_for(d)),
                });
            }
        };
        let load = serde_json::json!({"model_name": model, "llamacpp_backend": backend});
        self.call("POST", "/api/v1/load", Some(&load.to_string()))?;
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
    let backend = LemonadeBackend { health };
    let now = chrono::Utc::now().to_rfc3339();
    match (ProbeRunner { backend: &backend }).probe(&m, &device, &model, task, &now) {
        Ok((dev, cpu)) => {
            let mut cache = load_cache();
            cache.upsert(cpu);
            cache.upsert(dev.clone());
            let path = cache_path();
            if let Some(dir) = path.parent() {
                let _ = std::fs::create_dir_all(dir);
            }
            if let Err(e) = std::fs::write(&path, cache.to_json()) {
                eprintln!("blocked:experts-probe:write {}: {e}", path.display());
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
            runs: PROBE_RUNS,
            agreement: Agreement::Agrees {
                method: AgreeMethod::Cosine,
            },
            prefill_tps: Some(1.0),
            decode_tps: None,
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
}
