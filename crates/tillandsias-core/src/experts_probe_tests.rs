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
    /// The run on this number times out.
    TimeoutOnRun(u32),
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
                prompts_ms: None,
                load_s: None,
            });
        }
        let mirror = |prefill, decode, outputs| {
            Ok(RunResult {
                outputs,
                prefill_tps: Some(prefill),
                decode_tps: Some(decode),
                prompts_ms: None,
                load_s: None,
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
            Behaviour::TimeoutOnRun(k) if run >= k => Err(BackendError::Timeout),
            Behaviour::TimeoutOnRun(_) => mirror(900.0, 40.0, out),
            Behaviour::NoEngine => Err(BackendError::EngineMissing {
                detail: "fixture: no engine".into(),
            }),
        }
    }
}

const EMB: &str = "Qwen3-Embedding-0.6B-GGUF";

/// A healthy host whose first run on each device loads the model, as the host
/// Lemonade does: the prompts take 100 ms, the load seconds.
struct LoadingBackend(FakeBackend);

impl ProbeBackend for LoadingBackend {
    fn versions(&self, d: &MeasuredDevice) -> Result<DeviceVersions, BackendError> {
        self.0.versions(d)
    }
    fn run(
        &self,
        d: &MeasuredDevice,
        model: &str,
        task: ProbeTask,
        prompts: &[&str],
    ) -> Result<RunResult, BackendError> {
        let mut r = self.0.run(d, model, task, prompts)?;
        r.prompts_ms = Some(100.0);
        r.load_s = (self.0.runs_on(&d.id) == 1).then_some(2.5);
        Ok(r)
    }
}

/// 2918-exrb: the CPU reference is one run, so a load counted in it made the
/// embedder look 666 ms a prompt on a CPU that answers in 25, over its 100 ms
/// limit. The load has its own field.
#[test]
fn the_model_load_is_recorded_apart_from_the_prompt_time() {
    let m = host(vec![
        device("cpu", DeviceKind::Cpu, true),
        device("npu0", DeviceKind::Npu, true),
    ]);
    let b = LoadingBackend(FakeBackend::new(Behaviour::Mirror {
        prefill: 1200.0,
        decode: 30.0,
    }));
    let (dev, cpu) = ProbeRunner { backend: &b }
        .probe(&m, "npu0", EMB, ProbeTask::Embedding, "t")
        .unwrap();
    for r in [&dev, &cpu] {
        assert_eq!(r.p90_ms, Some(25.0), "{}", r.key.device);
        // Only the first run loaded; the warm ones do not erase it.
        assert_eq!(r.load_s, Some(2.5), "{}", r.key.device);
    }
}

#[test]
fn a_probe_that_never_loaded_has_no_load_time() {
    let m = host(vec![
        device("cpu", DeviceKind::Cpu, true),
        device("npu0", DeviceKind::Npu, true),
    ]);
    let b = FakeBackend::new(Behaviour::Mirror {
        prefill: 1200.0,
        decode: 30.0,
    });
    let (dev, cpu) = ProbeRunner { backend: &b }
        .probe(&m, "npu0", EMB, ProbeTask::Embedding, "t")
        .unwrap();
    assert_eq!((dev.load_s, cpu.load_s), (None, None));
    assert!(!serde_json::to_string(&dev).unwrap().contains("load_s"));
}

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
    assert_eq!(dev.runs, EMBED_PROBE_RUNS);
    assert_eq!(dev.prefill_tps, Some(1200.0));
    assert_eq!(dev.key.driver_version, "drv-1");
    assert_eq!(cpu.key.device, "cpu");
    assert_eq!(
        cpu.agreement,
        Agreement::Agrees {
            method: AgreeMethod::Reference
        }
    );
    // one CPU reference run, EMBED_PROBE_RUNS device runs, each compared
    assert_eq!(b.runs_on("cpu"), 1);
    assert_eq!(b.runs_on("npu0"), EMBED_PROBE_RUNS as usize);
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
        runs: EMBED_PROBE_RUNS,
        agreement: Agreement::Agrees {
            method: AgreeMethod::Cosine,
        },
        prefill_tps: Some(900.0),
        decode_tps: None,
        p90_ms: None,
        load_s: None,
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

/// The coordinator's arms (2656-qc8s): every embedder run is compared with
/// the CPU, the session fails fast on the first bad run, and the record says
/// which run.
#[test]
fn embedder_probe_arms_twenty_runs_fail_fast() {
    let m = host(vec![
        device("cpu", DeviceKind::Cpu, true),
        device("npu0", DeviceKind::Npu, true),
    ]);
    let ok = Behaviour::Mirror {
        prefill: 800.0,
        decode: 0.0,
    };
    let cases: Vec<(&str, Behaviour, Agreement, u32)> = vec![
        (
            "runs 1-2 agree, run 3 NaN",
            Behaviour::NanFromRun(3),
            Agreement::Disagrees {
                disagreement: Disagreement::NonFinite { run: 3, prompt: 0 },
            },
            3,
        ),
        (
            "device-lost on run 7",
            Behaviour::LostOnRun(7),
            Agreement::Disagrees {
                disagreement: Disagreement::DeviceLost {
                    run: 7,
                    detail: "fixture: device removed".into(),
                },
            },
            7,
        ),
        (
            "timeout on run 15",
            Behaviour::TimeoutOnRun(15),
            Agreement::Disagrees {
                disagreement: Disagreement::Timeout { run: 15 },
            },
            15,
        ),
        (
            "all runs agree (negative control)",
            ok,
            Agreement::Agrees {
                method: AgreeMethod::Cosine,
            },
            EMBED_PROBE_RUNS,
        ),
    ];
    for (name, b, want, runs) in cases {
        let b = FakeBackend::new(b);
        let (dev, _) = ProbeRunner { backend: &b }
            .probe(&m, "npu0", EMB, ProbeTask::Embedding, "t")
            .unwrap();
        assert_eq!(dev.agreement, want, "{name}");
        assert_eq!(dev.runs, runs, "{name}: the record names the run");
        assert_eq!(b.runs_on("npu0"), runs as usize, "{name}: fail fast");
    }
}

#[test]
fn an_agreeing_record_with_fewer_runs_than_the_constant_is_stale() {
    let mut c = ProbeCache::new();
    let mut old = record("drv-1");
    old.runs = 3; // the first schema's count
    c.upsert(old);
    assert!(matches!(
        c.lookup("gpu0", EMB, Some(&now("drv-1", "b1"))),
        Lookup::Stale(_)
    ));
    // A disagreeing record stops early on purpose and stays fresh.
    let mut bad = record("drv-1");
    bad.runs = 3;
    bad.agreement = Agreement::Disagrees {
        disagreement: Disagreement::NonFinite { run: 3, prompt: 0 },
    };
    c.upsert(bad);
    assert!(matches!(
        c.lookup("gpu0", EMB, Some(&now("drv-1", "b1"))),
        Lookup::Fresh(_)
    ));
}

#[test]
fn runtime_responses_are_classified() {
    let ok = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"data\":[{\"embedding\":[0.1,0.2]}]}";
    let nan = b"HTTP/1.1 200 OK\r\n\r\n{\"data\":[{\"embedding\":[NaN,0.2]}]}";
    let null = b"HTTP/1.1 200 OK\r\n\r\n{\"data\":[{\"embedding\":[null,0.2]}]}";
    let lost = b"HTTP/1.1 500 Internal Server Error\r\n\r\n{\"error\":\"vk::Queue::submit: ErrorDeviceLost\"}";
    let other500 = b"HTTP/1.1 500 Internal Server Error\r\n\r\n{\"error\":\"model not loaded\"}";
    let e = "/api/v1/embeddings";
    assert_eq!(classify_runtime(e, ok), None);
    assert!(matches!(
        classify_runtime(e, nan),
        Some(RuntimeFault::Nan(_))
    ));
    assert!(matches!(
        classify_runtime(e, null),
        Some(RuntimeFault::Nan(_))
    ));
    assert!(matches!(
        classify_runtime("/api/v1/chat/completions", lost),
        Some(RuntimeFault::DeviceLost(_))
    ));
    assert_eq!(classify_runtime(e, other500), None);
    // chat text that says "nan" is not a fault
    assert_eq!(
        classify_runtime(
            "/api/v1/chat/completions",
            b"HTTP/1.1 200 OK\r\n\r\n{\"choices\":[{\"message\":{\"content\":\"nan\"}}]}"
        ),
        None
    );
}

// The coordinator floor: at least 20 embedder runs per session.
const _: () = assert!(EMBED_PROBE_RUNS >= 20);

#[test]
fn p90_of_interpolates_and_is_none_when_empty() {
    // 2918-exrb
    assert_eq!(p90_of(&[]), None);
    assert_eq!(p90_of(&[5.0]), Some(5.0));
    let xs: Vec<f64> = (1..=11).map(f64::from).collect();
    assert_eq!(p90_of(&xs), Some(10.0));
}
