//! Tests for the probe record, cache and runner (order 2778-47r5). The runner
//! is driven only through [`FakeBackend`]: no real probe runs in tests.
//!
//! @trace order:2778-47r5, order:2656-qc8s

use super::*;
use crate::experts_rungs::LoadedModel;
use std::cell::RefCell;

fn device(id: &str, kind: DeviceKind, delivered: bool) -> MeasuredDevice {
    MeasuredDevice {
        id: id.into(),
        kind,
        vendor: "fixture".into(),
        vram_total_mib: None,
        vram_free_mib: None,
        shared_ceiling_mib: None,
        delivered,
    }
}

fn host(devices: Vec<MeasuredDevice>) -> Measurement {
    Measurement {
        vantage: crate::experts_rungs::Vantage::Host,
        ram_total_mib: 65536,
        ram_available_mib: 50000,
        ram_reserved_mib: 0,
        devices,
        loaded: vec![],
    }
}

/// How the fake device answers each run.
#[derive(Clone)]
enum Behaviour {
    /// Same output as the CPU, at these speeds.
    Mirror { prefill: f64, decode: f64 },
    /// Mirrors, then NaN from this run on (2656-qc8s).
    NanFromRun(u32),
    /// Different tokens / a turned vector.
    Garbage,
    /// The device goes away on this run.
    LostOnRun(u32),
    /// No engine can target it.
    NoEngine,
}

struct FakeBackend {
    driver: String,
    behaviour: Behaviour,
    calls: RefCell<Vec<String>>,
}

impl FakeBackend {
    fn new(b: Behaviour) -> Self {
        FakeBackend {
            driver: "drv-1".into(),
            behaviour: b,
            calls: RefCell::new(vec![]),
        }
    }
    fn runs_on(&self, dev: &str) -> usize {
        self.calls.borrow().iter().filter(|c| *c == dev).count()
    }
}

fn reference(task: ProbeTask, n: usize) -> Vec<ProbeOutput> {
    (0..n)
        .map(|i| match task {
            ProbeTask::Chat => ProbeOutput::Tokens((0..20).map(|t| format!("t{i}-{t}")).collect()),
            ProbeTask::Embedding => ProbeOutput::Embedding(vec![1.0 + i as f32, 0.5, -0.25, 2.0]),
        })
        .collect()
}

impl ProbeBackend for FakeBackend {
    fn versions(&self, d: &MeasuredDevice) -> Result<DeviceVersions, BackendError> {
        Ok(DeviceVersions {
            engine: if d.kind == DeviceKind::Cpu {
                "llama.cpp-cpu".into()
            } else {
                "llama.cpp-vulkan".into()
            },
            engine_version: "b1".into(),
            driver_version: self.driver.clone(),
        })
    }

    fn run(
        &self,
        d: &MeasuredDevice,
        _model: &str,
        task: ProbeTask,
        prompts: &[&str],
    ) -> Result<RunResult, BackendError> {
        self.calls.borrow_mut().push(d.id.clone());
        let run = self.runs_on(&d.id) as u32;
        let out = reference(task, prompts.len());
        if d.kind == DeviceKind::Cpu {
            return Ok(RunResult {
                outputs: out,
                prefill_tps: Some(300.0),
                decode_tps: Some(10.0),
            });
        }
        let mirror = |prefill, decode, outputs| {
            Ok(RunResult {
                outputs,
                prefill_tps: Some(prefill),
                decode_tps: Some(decode),
            })
        };
        match self.behaviour.clone() {
            Behaviour::Mirror { prefill, decode } => mirror(prefill, decode, out),
            Behaviour::NanFromRun(k) if run >= k => mirror(
                900.0,
                40.0,
                out.into_iter()
                    .map(|o| match o {
                        ProbeOutput::Embedding(v) => {
                            ProbeOutput::Embedding(v.iter().map(|_| f32::NAN).collect())
                        }
                        t => t,
                    })
                    .collect(),
            ),
            Behaviour::NanFromRun(_) => mirror(900.0, 40.0, out),
            Behaviour::Garbage => mirror(
                900.0,
                40.0,
                out.into_iter()
                    .map(|o| match o {
                        ProbeOutput::Tokens(t) => {
                            ProbeOutput::Tokens(t.into_iter().rev().collect())
                        }
                        ProbeOutput::Embedding(v) => {
                            ProbeOutput::Embedding(v.iter().map(|x| -x).collect())
                        }
                    })
                    .collect(),
            ),
            Behaviour::LostOnRun(k) if run >= k => Err(BackendError::DeviceLost {
                detail: "fixture: device removed".into(),
            }),
            Behaviour::LostOnRun(_) => mirror(900.0, 40.0, out),
            Behaviour::NoEngine => Err(BackendError::EngineMissing {
                detail: "fixture: no engine".into(),
            }),
        }
    }
}

const EMB: &str = "Qwen3-Embedding-0.6B-GGUF";

#[test]
fn an_agreeing_device_records_agreement_and_slowest_speed() {
    let m = host(vec![
        device("cpu", DeviceKind::Cpu, true),
        device("npu0", DeviceKind::Npu, true),
    ]);
    let b = FakeBackend::new(Behaviour::Mirror {
        prefill: 1200.0,
        decode: 30.0,
    });
    let (dev, cpu) = ProbeRunner { backend: &b }
        .probe(
            &m,
            "npu0",
            EMB,
            ProbeTask::Embedding,
            "2026-12-11T00:00:00Z",
        )
        .unwrap();
    assert!(dev.agrees());
    assert_eq!(dev.runs, PROBE_RUNS);
    assert_eq!(dev.prefill_tps, Some(1200.0));
    assert_eq!(dev.key.driver_version, "drv-1");
    assert_eq!(cpu.key.device, "cpu");
    assert_eq!(
        cpu.agreement,
        Agreement::Agrees {
            method: AgreeMethod::Reference
        }
    );
    // one CPU reference run, PROBE_RUNS device runs
    assert_eq!(b.runs_on("cpu"), 1);
    assert_eq!(b.runs_on("npu0"), PROBE_RUNS as usize);
}

#[test]
fn a_device_that_nans_on_the_third_run_disagrees() {
    // ZC-3 scenario "a device that fails late" (2656-qc8s).
    let m = host(vec![
        device("cpu", DeviceKind::Cpu, true),
        device("npu0", DeviceKind::Npu, true),
    ]);
    let b = FakeBackend::new(Behaviour::NanFromRun(3));
    let (dev, _) = ProbeRunner { backend: &b }
        .probe(&m, "npu0", EMB, ProbeTask::Embedding, "t")
        .unwrap();
    assert_eq!(
        dev.agreement,
        Agreement::Disagrees {
            disagreement: Disagreement::NonFinite { run: 3, prompt: 0 }
        }
    );
    assert_eq!(
        dev.decode_tps, None,
        "a disagreeing device carries no speed"
    );
}

#[test]
fn garbage_and_lost_devices_disagree_with_typed_reasons() {
    let m = host(vec![
        device("cpu", DeviceKind::Cpu, true),
        device("gpu0", DeviceKind::IntegratedGpu, true),
    ]);
    type Case = (Behaviour, ProbeTask, fn(&Disagreement) -> bool);
    let cases: Vec<Case> = vec![
        (Behaviour::Garbage, ProbeTask::Chat, |d| {
            matches!(d, Disagreement::TopTokensDiffer { run: 1, prompt: 0 })
        }),
        (Behaviour::Garbage, ProbeTask::Embedding, |d| {
            matches!(d, Disagreement::CosineBelow { run: 1, .. })
        }),
        (Behaviour::LostOnRun(2), ProbeTask::Chat, |d| {
            matches!(d, Disagreement::DeviceLost { run: 2, .. })
        }),
    ];
    for (b, task, want) in cases {
        let b = FakeBackend::new(b);
        let (dev, _) = ProbeRunner { backend: &b }
            .probe(&m, "gpu0", "x", task, "t")
            .unwrap();
        match &dev.agreement {
            Agreement::Disagrees { disagreement } => {
                assert!(want(disagreement), "{disagreement:?}")
            }
            a => panic!("expected disagreement, got {a:?}"),
        }
    }
}

#[test]
fn the_runner_refuses_a_main_resident_igpu_and_loads_nothing() {
    let mut m = host(vec![
        device("cpu", DeviceKind::Cpu, true),
        device("gpu0", DeviceKind::IntegratedGpu, true),
    ]);
    m.loaded.push(LoadedModel {
        id: "Qwen3-4B-Instruct-2507-GGUF".into(),
        resident_mib: 7300,
        resident_measured: false,
        device: "gpu0".into(),
        lane: Lane::Main,
    });
    let b = FakeBackend::new(Behaviour::Mirror {
        prefill: 1.0,
        decode: 1.0,
    });
    let r = ProbeRunner { backend: &b }.probe(&m, "gpu0", EMB, ProbeTask::Embedding, "t");
    let e = r.unwrap_err();
    assert_eq!(
        e,
        RunnerRefusal::MainResident {
            device: "gpu0".into(),
            model: "Qwen3-4B-Instruct-2507-GGUF".into()
        }
    );
    assert_eq!(e.token(), "main-resident");
    assert!(b.calls.borrow().is_empty(), "nothing ran on any device");
    // An unknown-lane model counts as main too.
    m.loaded[0].lane = Lane::Unknown;
    assert!(matches!(
        ProbeRunner { backend: &b }.probe(&m, "gpu0", EMB, ProbeTask::Embedding, "t"),
        Err(RunnerRefusal::MainResident { .. })
    ));
}

#[test]
fn the_runner_refuses_cpu_undelivered_unknown_and_engineless() {
    let m = host(vec![
        device("cpu", DeviceKind::Cpu, true),
        device("gpu1", DeviceKind::IntegratedGpu, false),
        device("npu0", DeviceKind::Npu, true),
    ]);
    let ok = FakeBackend::new(Behaviour::Mirror {
        prefill: 1.0,
        decode: 1.0,
    });
    let r = |b: &FakeBackend, d: &str| {
        ProbeRunner { backend: b }
            .probe(&m, d, EMB, ProbeTask::Embedding, "t")
            .unwrap_err()
            .token()
    };
    assert_eq!(r(&ok, "cpu"), "cpu-is-reference");
    assert_eq!(r(&ok, "gpu1"), "device-not-delivered");
    assert_eq!(r(&ok, "gpu9"), "unknown-device");
    assert_eq!(
        r(&FakeBackend::new(Behaviour::NoEngine), "npu0"),
        "engine-missing"
    );
}

fn record(driver: &str) -> ProbeRecord {
    ProbeRecord {
        schema_version: PROBE_SCHEMA_VERSION,
        key: ProbeKey {
            device: "gpu0".into(),
            device_kind: DeviceKind::IntegratedGpu,
            engine: "llama.cpp-vulkan".into(),
            engine_version: "b1".into(),
            driver_version: driver.into(),
            model: EMB.into(),
        },
        prompt_set: PROMPT_SET_ID.into(),
        runs: PROBE_RUNS,
        agreement: Agreement::Agrees {
            method: AgreeMethod::Cosine,
        },
        prefill_tps: Some(900.0),
        decode_tps: None,
        measured_at: "t".into(),
    }
}

fn now(driver: &str, engine_version: &str) -> DeviceVersions {
    DeviceVersions {
        engine: "llama.cpp-vulkan".into(),
        engine_version: engine_version.into(),
        driver_version: driver.into(),
    }
}

#[test]
fn a_driver_or_engine_version_change_invalidates_the_record() {
    let mut c = ProbeCache::new();
    c.upsert(record("drv-1"));
    assert!(matches!(
        c.lookup("gpu0", EMB, Some(&now("drv-1", "b1"))),
        Lookup::Fresh(_)
    ));
    assert!(matches!(
        c.lookup("gpu0", EMB, Some(&now("drv-2", "b1"))),
        Lookup::Stale(_)
    ));
    assert!(matches!(
        c.lookup("gpu0", EMB, Some(&now("drv-1", "b2"))),
        Lookup::Stale(_)
    ));
    assert!(matches!(c.lookup("gpu0", EMB, None), Lookup::Stale(_)));
    assert!(matches!(
        c.lookup("gpu0", "other", Some(&now("drv-1", "b1"))),
        Lookup::Missing
    ));
    // The plan's view: fresh passes, stale falls back to the unprobed default.
    let d = device("gpu0", DeviceKind::IntegratedGpu, true);
    let v1: BTreeMap<_, _> = [("gpu0".to_string(), now("drv-1", "b1"))].into();
    let v2: BTreeMap<_, _> = [("gpu0".to_string(), now("drv-2", "b1"))].into();
    let p1 = MeasuredProbe {
        cache: &c,
        versions: &v1,
    };
    let p2 = MeasuredProbe {
        cache: &c,
        versions: &v2,
    };
    assert_eq!(p1.verdict_for(&d, EMB), ProbeVerdict::Passed);
    assert_eq!(p2.verdict_for(&d, EMB), ProbeVerdict::Pending);
    assert_eq!(p2.verdict(&d), ProbeVerdict::Pending);
}

#[test]
fn the_cache_round_trips_and_replaces_per_device_engine_model() {
    let mut c = ProbeCache::new();
    c.upsert(record("drv-1"));
    c.upsert(record("drv-2"));
    assert_eq!(c.records.len(), 1);
    assert_eq!(c.records[0].key.driver_version, "drv-2");
    assert_eq!(ProbeCache::from_json(&c.to_json()), c);
    // An unreadable or older-shaped file is an empty cache, not an error.
    assert_eq!(ProbeCache::from_json("not json"), ProbeCache::new());
    assert_eq!(
        ProbeCache::from_json(r#"{"schema_version":0,"records":[]}"#),
        ProbeCache::new()
    );
}

#[test]
fn judge_compares_top_tokens_and_cosine() {
    let r = reference(ProbeTask::Chat, 1);
    assert_eq!(judge(1, &r, &r), None);
    // Tokens past TOP_TOKENS may differ.
    let mut late = r.clone();
    if let ProbeOutput::Tokens(t) = &mut late[0] {
        t[TOP_TOKENS] = "other".into();
    }
    assert_eq!(judge(1, &r, &late), None);
    let e = reference(ProbeTask::Embedding, 1);
    let near = vec![ProbeOutput::Embedding(vec![1.0, 0.5, -0.25, 2.01])];
    assert_eq!(judge(1, &e, &near), None);
    assert!(matches!(
        judge(2, &e, &[]),
        Some(Disagreement::ShapeDiffers { run: 2 })
    ));
}
