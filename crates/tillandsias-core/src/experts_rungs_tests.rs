//! Table-driven tests for the rung plan (order 2778-ui63). One fixture
//! measurement per host class from 2773-wubi plus a bare 8 GB CPU laptop.
//! The fixtures are classes, not machines: the class label is what the plan
//! may see; the comment says which fleet member each class came from.
//!
//! @trace order:2778-ui63, order:2773-wubi

use super::*;

const GIB: u64 = 1024;

fn cpu() -> MeasuredDevice {
    MeasuredDevice {
        id: "cpu".into(),
        kind: DeviceKind::Cpu,
        vendor: "unknown".into(),
        vram_total_mib: None,
        vram_free_mib: None,
        shared_ceiling_mib: None,
        delivered: true,
    }
}

fn dev(
    id: &str,
    kind: DeviceKind,
    vendor: &str,
    vram: Option<(u64, u64)>,
    shared: Option<u64>,
    delivered: bool,
) -> MeasuredDevice {
    MeasuredDevice {
        id: id.into(),
        kind,
        vendor: vendor.into(),
        vram_total_mib: vram.map(|v| v.0),
        vram_free_mib: vram.map(|v| v.1),
        shared_ceiling_mib: shared,
        delivered,
    }
}

fn host(total: u64, avail: u64, reserved: u64, devices: Vec<MeasuredDevice>) -> Measurement {
    Measurement {
        vantage: Vantage::Host,
        ram_total_mib: total,
        ram_available_mib: avail,
        ram_reserved_mib: reserved,
        devices,
        loaded: vec![],
    }
}

/// lenovinha's class: 13 GiB RAM, an 8 GB RTX 3070 through CDI, the Vega iGPU
/// (2 GiB) not passed through.
fn igpu_dgpu_13g() -> Measurement {
    host(
        13 * GIB,
        9500,
        0,
        vec![
            cpu(),
            dev(
                "gpu0",
                DeviceKind::DiscreteGpu,
                "nvidia",
                Some((8 * GIB, 7800)),
                None,
                true,
            ),
            dev(
                "gpu1",
                DeviceKind::IntegratedGpu,
                "amd",
                None,
                Some(2 * GIB),
                false,
            ),
        ],
    )
}

/// The Mac M5 class: 16 GB unified, the VM guest may take half of it.
fn mac_unified_16g() -> Measurement {
    host(
        16 * GIB,
        11000,
        8 * GIB,
        vec![
            cpu(),
            dev("metal", DeviceKind::Metal, "apple", None, None, true),
        ],
    )
}

/// doris's class, measured on the WINDOWS HOST: 64 GB, an iGPU reporting 2 GB
/// "dedicated" that is shared RAM, a 4 GB WSL VM.
fn windows_host_64g() -> Measurement {
    host(
        64 * GIB,
        50000,
        4 * GIB,
        vec![
            cpu(),
            dev(
                "gpu0",
                DeviceKind::IntegratedGpu,
                "amd",
                None,
                Some(2 * GIB),
                true,
            ),
        ],
    )
}

/// The same machine measured from INSIDE its WSL VM: 4 GB. Never sized from.
fn windows_guest_4g() -> Measurement {
    Measurement {
        vantage: Vantage::VmGuest,
        ..host(4 * GIB, 3000, 0, vec![cpu()])
    }
}

/// yoga's class: 14 GiB, CPU only in containers.
fn cpu_14g() -> Measurement {
    host(14 * GIB, 10500, 0, vec![cpu()])
}

/// macuahuitl's class: an RTX A5000 (24 GB) and an Intel NPU; large RAM
/// (64 GiB here, a fixture figure).
fn a5000_npu() -> Measurement {
    host(
        64 * GIB,
        52000,
        0,
        vec![
            cpu(),
            dev(
                "gpu0",
                DeviceKind::DiscreteGpu,
                "nvidia",
                Some((24564, 24000)),
                None,
                true,
            ),
            dev("npu0", DeviceKind::Npu, "intel", None, None, true),
        ],
    )
}

/// memo's class: a 780M iGPU already serving the main model (64 GiB here, a
/// fixture figure). Nothing new goes on the iGPU.
fn apu_igpu_main_loaded() -> Measurement {
    let mut m = host(
        64 * GIB,
        40000,
        0,
        vec![
            cpu(),
            dev(
                "gpu0",
                DeviceKind::IntegratedGpu,
                "amd",
                None,
                Some(32 * GIB),
                true,
            ),
        ],
    );
    m.loaded.push(LoadedModel {
        id: "Qwen3-4B-Instruct-2507-GGUF".into(),
        resident_mib: 7300,
        resident_measured: false,
        device: "gpu0".into(),
        lane: Lane::Main,
    });
    m
}

/// A bare 8 GB CPU laptop.
fn cpu_laptop_8g() -> Measurement {
    host(8 * GIB, 5600, 0, vec![cpu()])
}

fn plan(m: &Measurement) -> Plan {
    derive(m, &default_catalog(), &UnprobedDefault, &InventoryUnknown)
        .expect("host-side measurement plans")
}

struct Row {
    class: &'static str,
    m: fn() -> Measurement,
    rung: Rung,
    main: &'static str,
    main_device: &'static str,
    explainer_device: Option<&'static str>,
}

const TABLE: &[Row] = &[
    Row {
        class: "igpu+dgpu 13G",
        m: igpu_dgpu_13g,
        rung: Rung::ExplainSmall,
        main: "Qwen3-4B-Instruct-2507-GGUF",
        main_device: "gpu0",
        explainer_device: Some("cpu"),
    },
    Row {
        class: "mac unified 16G",
        m: mac_unified_16g,
        rung: Rung::ExplainLarge,
        main: "Qwen3-4B-Instruct-2507-GGUF",
        main_device: "metal",
        explainer_device: Some("metal"),
    },
    Row {
        class: "windows host 64G",
        m: windows_host_64g,
        rung: Rung::ExplainSmall,
        main: "Qwen3-14B-GGUF",
        main_device: "cpu",
        explainer_device: Some("cpu"),
    },
    Row {
        class: "cpu 14G",
        m: cpu_14g,
        rung: Rung::ExplainSmall,
        main: "Qwen3-4B-Instruct-2507-GGUF",
        main_device: "cpu",
        explainer_device: Some("cpu"),
    },
    Row {
        class: "a5000+npu",
        m: a5000_npu,
        rung: Rung::ExplainLarge,
        main: "Qwen3-14B-GGUF",
        main_device: "gpu0",
        explainer_device: Some("gpu0"),
    },
    Row {
        class: "apu, main loaded on iGPU",
        m: apu_igpu_main_loaded,
        rung: Rung::ExplainSmall,
        main: "Qwen3-4B-Instruct-2507-GGUF",
        main_device: "gpu0",
        explainer_device: Some("cpu"),
    },
    Row {
        class: "cpu laptop 8G",
        m: cpu_laptop_8g,
        rung: Rung::Excerpts,
        main: "Qwen3-4B-Instruct-2507-GGUF",
        main_device: "cpu",
        explainer_device: None,
    },
];

/// The sum of new resident sizes on system RAM never exceeds available RAM
/// (less any VM reservation) minus the floor: no rung causes swap.
fn assert_no_swap(class: &str, m: &Measurement, p: &Plan) {
    let limit = m
        .ram_available_mib
        .min(m.ram_total_mib - m.ram_reserved_mib)
        .saturating_sub(swap_floor_mib(m.ram_total_mib));
    assert!(
        p.budget.ram_new_resident_mib <= limit,
        "{class}: new RAM {} > available-minus-floor {limit}",
        p.budget.ram_new_resident_mib
    );
    // and every discrete GPU keeps ROUTE-4's 10% headroom
    for d in m
        .devices
        .iter()
        .filter(|d| d.kind == DeviceKind::DiscreteGpu)
    {
        let total = d.vram_total_mib.unwrap();
        let used = total - d.vram_free_mib.unwrap();
        let placed: u64 = [&p.main, &p.embedder, &p.explainer]
            .iter()
            .filter_map(|x| x.as_ref())
            .filter(|x| x.device == d.id && !x.already_loaded)
            .map(|x| x.resident_mib)
            .sum();
        assert!(
            used + placed <= total * 9 / 10,
            "{class}: {} over 90%",
            d.id
        );
    }
}

#[test]
fn each_host_class_gets_its_rung_and_fits() {
    for row in TABLE {
        let m = (row.m)();
        let p = plan(&m);
        assert_eq!(
            p.active_rung,
            row.rung,
            "{}: {}",
            row.class,
            p.status_line()
        );
        let main = p
            .main
            .as_ref()
            .unwrap_or_else(|| panic!("{}: no main", row.class));
        assert_eq!(main.model, row.main, "{}", row.class);
        assert_eq!(main.device, row.main_device, "{}", row.class);
        assert_eq!(
            p.explainer.as_ref().map(|e| e.device.as_str()),
            row.explainer_device,
            "{}",
            row.class
        );
        assert!(
            p.embedder.is_some(),
            "{}: every class here keeps an embedder",
            row.class
        );
        assert_no_swap(row.class, &m, &p);
        // exactly one active rung, and every rung above it carries a typed reason
        let active: Vec<_> = p.rungs.iter().filter(|r| r.status == "active").collect();
        assert_eq!(active.len(), 1, "{}", row.class);
        for r in p.rungs.iter().filter(|r| r.rung < p.active_rung) {
            assert!(
                r.reason.is_some() && r.remedy.is_some(),
                "{}: {:?} has no reason",
                row.class,
                r.rung
            );
        }
        for r in p.rungs.iter().filter(|r| r.rung > p.active_rung) {
            assert_eq!(r.status, "fallback", "{}", row.class);
        }
        assert_eq!(p.rungs.len(), 4);
    }
}

#[test]
fn the_ladder_spans_hosts_one_binary_different_rungs() {
    // ZC-1 scenario: the same catalog on a small CPU host and a large GPU host
    // gives different rungs and limits, from measurement alone.
    let small = plan(&cpu_laptop_8g());
    let large = plan(&a5000_npu());
    assert_ne!(small.active_rung, large.active_rung);
    assert!(
        large.explainer.as_ref().unwrap().parallel >= 2,
        "ZC-5: the large host runs Experts in parallel"
    );
}

#[test]
fn the_smallest_host_answers_at_excerpts_and_says_why() {
    // ZC-4 scenario: the embedder fits beside the main model, no explainer does.
    let p = plan(&cpu_laptop_8g());
    assert_eq!(p.active_rung, Rung::Excerpts);
    let small = p
        .rungs
        .iter()
        .find(|r| r.rung == Rung::ExplainSmall)
        .unwrap();
    assert!(
        matches!(
            small.reason,
            Some(Reason::DoesNotFit) | Some(Reason::WouldEvictMain)
        ),
        "{:?}",
        small.reason
    );
    assert!(
        p.status_line().contains("experts-rung=excerpts "),
        "{}",
        p.status_line()
    );
}

#[test]
fn the_main_model_is_never_displaced() {
    // A loaded main model is kept as it is, and is never an unload action.
    let m = apu_igpu_main_loaded();
    let p = plan(&m);
    let main = p.main.as_ref().unwrap();
    assert!(main.already_loaded);
    assert_eq!(main.device, "gpu0");
    assert!(
        !p.actions
            .iter()
            .any(|a| matches!(a, Action::UnloadExperts { model } if model == &main.model))
    );
    assert!(
        !p.actions
            .iter()
            .any(|a| matches!(a, Action::Load { model, .. } if model == &main.model))
    );
    // A loaded model whose lane is unknown is treated as the main lane's.
    let mut m2 = m.clone();
    m2.loaded[0].lane = Lane::Unknown;
    assert!(plan(&m2).main.unwrap().already_loaded);
    // Fresh plans: the main model is always placed before the Experts take any.
    for row in TABLE {
        let p = plan(&(row.m)());
        let load_order: Vec<&str> = p
            .actions
            .iter()
            .filter_map(|a| match a {
                Action::Load { model, .. } => Some(model.as_str()),
                _ => None,
            })
            .collect();
        if let Some(main) = p.main.as_ref().filter(|m| !m.already_loaded) {
            assert_eq!(
                load_order.first(),
                Some(&main.model.as_str()),
                "{}",
                row.class
            );
        }
    }
}

#[test]
fn nothing_new_is_placed_on_an_unprobed_igpu_or_npu() {
    // Until the agreement probe (2778-47r5) passes a device, nothing new lands
    // on it; the plan says so by name.
    for m in [apu_igpu_main_loaded(), windows_host_64g(), a5000_npu()] {
        let p = plan(&m);
        for x in [&p.embedder, &p.explainer].into_iter().flatten() {
            let kind = m.devices.iter().find(|d| d.id == x.device).map(|d| d.kind);
            assert!(
                !matches!(
                    kind,
                    Some(DeviceKind::IntegratedGpu) | Some(DeviceKind::Npu)
                ),
                "{}",
                p.status_line()
            );
        }
        assert!(
            p.unused_devices
                .iter()
                .all(|n| n.reason == Reason::ProbePending)
        );
        assert!(!p.unused_devices.is_empty());
    }
    // An iGPU not passed through is reported, not used.
    let p = plan(&igpu_dgpu_13g());
    assert_eq!(
        p.unused_devices,
        vec![DeviceNote {
            device: "gpu1".into(),
            reason: Reason::DeviceNotDelivered,
            model: None,
        }]
    );
}

#[test]
fn a_windows_machine_sizes_from_the_host_not_the_vm() {
    // Measured inside the 4 GB WSL VM: refused, never sized from.
    let err = derive(
        &windows_guest_4g(),
        &default_catalog(),
        &UnprobedDefault,
        &InventoryUnknown,
    )
    .unwrap_err();
    assert_eq!(
        err,
        MeasurementRefusal::NotHostSide {
            vantage: Vantage::VmGuest
        }
    );
    // Measured on the host: the budget comes from 64 GB less the VM's 4 GB.
    let m = windows_host_64g();
    let p = plan(&m);
    assert_eq!(p.budget.ram_budget_mib, 50000 - swap_floor_mib(64 * GIB));
    assert!(
        p.budget.ram_budget_mib > 4 * GIB * 8,
        "sized from the host's RAM"
    );
    assert_eq!(p.main.as_ref().unwrap().model, "Qwen3-14B-GGUF");
    // The iGPU's 2 GB "dedicated" is shared RAM: never a pool of its own.
    assert!(p.main.as_ref().unwrap().device == "cpu");
    // A container measurement is refused the same way.
    let c = Measurement {
        vantage: Vantage::Container,
        ..m
    };
    assert!(matches!(
        derive(&c, &default_catalog(), &UnprobedDefault, &InventoryUnknown),
        Err(MeasurementRefusal::NotHostSide { .. })
    ));
}

#[test]
fn a_measurement_change_rederives_the_plan() {
    let cat = default_catalog();
    let mut r = Rederive::default();
    let m = cpu_14g();
    let first = r
        .observe(&m, &cat, &UnprobedDefault, &InventoryUnknown)
        .unwrap()
        .cloned()
        .unwrap();
    // Same measurement, or noise under the grain: no new plan.
    assert!(
        r.observe(&m, &cat, &UnprobedDefault, &InventoryUnknown)
            .unwrap()
            .is_none()
    );
    let mut noisy = m.clone();
    noisy.ram_available_mib += 10;
    if noisy.rederive_key() == m.rederive_key() {
        assert!(
            r.observe(&noisy, &cat, &UnprobedDefault, &InventoryUnknown)
                .unwrap()
                .is_none()
        );
    }
    // ZC-1 scenario: the main lane loads a larger model after Experts started.
    // The Experts rung drops by name; the main model is kept.
    let mut bigger = m.clone();
    bigger.loaded.push(LoadedModel {
        id: "Qwen3-14B-GGUF".into(),
        resident_mib: 8000,
        resident_measured: true,
        device: "cpu".into(),
        lane: Lane::Main,
    });
    bigger.ram_available_mib -= 8000;
    let second = r
        .observe(&bigger, &cat, &UnprobedDefault, &InventoryUnknown)
        .unwrap()
        .cloned()
        .unwrap();
    assert!(
        second.active_rung > first.active_rung,
        "{} -> {}",
        first.status_line(),
        second.status_line()
    );
    assert_eq!(second.main.as_ref().unwrap().model, "Qwen3-14B-GGUF");
    assert!(second.main.as_ref().unwrap().already_loaded);
    assert_ne!(first.measurement_key, second.measurement_key);
    // Memory frees again: the rung climbs back.
    let third = r
        .observe(&m, &cat, &UnprobedDefault, &InventoryUnknown)
        .unwrap()
        .cloned()
        .unwrap();
    assert_eq!(third.active_rung, first.active_rung);
}

#[test]
fn experts_give_way_and_are_unloaded_when_they_no_longer_fit() {
    // ZC-2 scenario: an Experts model holds memory the main lane now needs.
    let mut m = cpu_laptop_8g();
    m.loaded.push(LoadedModel {
        id: "Qwen3.5-2B-GGUF".into(),
        resident_mib: 1786,
        resident_measured: false,
        device: "cpu".into(),
        lane: Lane::Experts,
    });
    m.ram_available_mib -= 1786;
    let p = plan(&m);
    assert_eq!(p.active_rung, Rung::Excerpts);
    assert!(p.actions.contains(&Action::UnloadExperts {
        model: "Qwen3.5-2B-GGUF".into()
    }));
}

#[test]
fn a_missing_embedder_is_excerpts_lexical_with_typed_reasons() {
    struct NoEmbedders;
    impl ModelInventory for NoEmbedders {
        fn availability(&self, id: &str) -> Availability {
            if id.contains("mbed") {
                Availability::NeedsDownload
            } else {
                Availability::OnDisk
            }
        }
    }
    let p = derive(
        &cpu_14g(),
        &default_catalog(),
        &UnprobedDefault,
        &NoEmbedders,
    )
    .unwrap();
    assert_eq!(p.active_rung, Rung::ExcerptsLexical);
    let reason = |r: Rung| p.rungs.iter().find(|x| x.rung == r).unwrap().reason;
    assert_eq!(reason(Rung::Excerpts), Some(Reason::NeedsDownload));
    assert_eq!(
        reason(Rung::ExplainLarge),
        Some(Reason::EmbedderUnavailable)
    );
    assert!(p.status_line().contains("excerpts:needs-download"));
}

#[test]
fn a_device_that_failed_its_probe_is_named_and_unused() {
    struct NpuFailed;
    impl AgreementProbe for NpuFailed {
        fn verdict(&self, d: &MeasuredDevice) -> ProbeVerdict {
            if d.kind == DeviceKind::Npu {
                ProbeVerdict::Failed
            } else {
                UnprobedDefault.verdict(d)
            }
        }
    }
    let p = derive(
        &a5000_npu(),
        &default_catalog(),
        &NpuFailed,
        &InventoryUnknown,
    )
    .unwrap();
    assert!(p.unused_devices.contains(&DeviceNote {
        device: "npu0".into(),
        reason: Reason::ProbeFailed,
        model: None,
    }));
}

#[test]
fn reasons_are_the_closed_set_and_serialise_as_their_tokens() {
    let all = [
        Reason::NeedsDownload,
        Reason::LicenceNotAccepted,
        Reason::DoesNotFit,
        Reason::WouldEvictMain,
        Reason::DeviceNotDelivered,
        Reason::EngineMissing,
        Reason::ProbeFailed,
        Reason::ProbePending,
        Reason::Busy,
        Reason::EmbedderUnavailable,
    ];
    for r in all {
        assert_eq!(
            serde_json::to_value(r).unwrap(),
            serde_json::Value::String(r.token().into())
        );
        assert!(!r.remedy().is_empty());
    }
    for r in Rung::LADDER {
        assert_eq!(
            serde_json::to_value(r).unwrap(),
            serde_json::Value::String(r.name().into())
        );
    }
}

#[test]
fn the_plan_is_pure() {
    for row in TABLE {
        let m = (row.m)();
        assert_eq!(plan(&m), plan(&m), "{}", row.class);
    }
}

// ------------------------------------------------- 2778-47r5: measured probe

mod measured {
    //! Placement read from the probe record (order 2778-47r5). The records
    //! are fixtures; no real probe runs.
    //!
    //! @trace order:2778-47r5

    use super::*;
    use crate::experts_probe::*;
    use std::collections::BTreeMap;

    const EMB: &str = "Qwen3-Embedding-0.6B-GGUF";
    const LARGE: &str = "Qwen3.5-2B-GGUF";
    const SMALL: &str = "Qwen3.5-0.8B-GGUF";

    fn engine(kind: DeviceKind) -> &'static str {
        match kind {
            DeviceKind::Cpu => "llama.cpp-cpu",
            DeviceKind::Npu => "openvino",
            _ => "llama.cpp-vulkan",
        }
    }

    fn vers(m: &Measurement, driver: &str) -> BTreeMap<String, DeviceVersions> {
        m.devices
            .iter()
            .map(|d| {
                (
                    d.id.clone(),
                    DeviceVersions {
                        engine: engine(d.kind).into(),
                        engine_version: "b1".into(),
                        driver_version: driver.into(),
                    },
                )
            })
            .collect()
    }

    /// A record: `agrees`, measured (prefill, decode).
    fn rec(
        m: &Measurement,
        device: &str,
        model: &str,
        agrees: bool,
        speed: (Option<f64>, Option<f64>),
    ) -> ProbeRecord {
        let kind = m.devices.iter().find(|d| d.id == device).unwrap().kind;
        ProbeRecord {
            schema_version: PROBE_SCHEMA_VERSION,
            key: ProbeKey {
                device: device.into(),
                device_kind: kind,
                engine: engine(kind).into(),
                engine_version: "b1".into(),
                driver_version: "drv-1".into(),
                model: model.into(),
            },
            prompt_set: PROMPT_SET_ID.into(),
            runs: EMBED_PROBE_RUNS,
            agreement: if agrees {
                Agreement::Agrees {
                    method: AgreeMethod::Cosine,
                }
            } else {
                Agreement::Disagrees {
                    disagreement: Disagreement::NonFinite { run: 3, prompt: 0 },
                }
            },
            prefill_tps: speed.0,
            decode_tps: speed.1,
            p90_ms: None,
            load_s: None,
            measured_at: "2026-12-11T00:00:00Z".into(),
        }
    }

    fn measured_plan(m: &Measurement, recs: Vec<ProbeRecord>, driver: &str) -> Plan {
        let mut cache = ProbeCache::new();
        for r in recs {
            cache.upsert(r);
        }
        let versions = vers(m, driver);
        let probe = MeasuredProbe {
            cache: &cache,
            versions: &versions,
        };
        derive(m, &default_catalog(), &probe, &InventoryUnknown).unwrap()
    }

    fn at(p: &Option<Placement>) -> String {
        p.as_ref()
            .map(|p| format!("{}@{}", p.model, p.device))
            .unwrap_or_else(|| "none".into())
    }

    /// a5000 + npu with a delivered iGPU too: NPU, iGPU and GPU all present.
    fn three_devices() -> Measurement {
        let mut m = a5000_npu();
        m.devices.push(dev(
            "gpu1",
            DeviceKind::IntegratedGpu,
            "intel",
            None,
            Some(2 * GIB),
            true,
        ));
        m
    }

    #[test]
    fn a_disagreeing_npu_is_skipped_with_a_typed_reason() {
        let m = a5000_npu();
        let p = measured_plan(&m, vec![rec(&m, "npu0", EMB, false, (None, None))], "drv-1");
        assert_eq!(p.embedder.as_ref().unwrap().device, "gpu0");
        assert!(
            p.unused_devices.contains(&DeviceNote {
                device: "npu0".into(),
                reason: Reason::ProbeFailed,
                model: None,
            }),
            "{:?}",
            p.unused_devices
        );
    }

    #[test]
    fn a_device_disagreeing_for_one_model_is_skipped_for_that_model_only() {
        // npu0 agrees for the small explainer, disagrees for the embedder.
        let m = three_devices();
        let p = measured_plan(
            &m,
            vec![
                rec(&m, "npu0", EMB, false, (None, None)),
                rec(&m, "npu0", SMALL, true, (Some(500.0), Some(30.0))),
            ],
            "drv-1",
        );
        assert_ne!(p.embedder.as_ref().unwrap().device, "npu0");
        assert!(p.unused_devices.contains(&DeviceNote {
            device: "npu0".into(),
            reason: Reason::ProbeFailed,
            model: Some(EMB.into()),
        }));
    }

    #[test]
    fn an_agreeing_npu_is_preferred_over_the_gpu() {
        let m = a5000_npu();
        let p = measured_plan(
            &m,
            vec![rec(&m, "npu0", EMB, true, (Some(800.0), None))],
            "drv-1",
        );
        assert_eq!(at(&p.embedder), format!("{EMB}@npu0"));
        // the main model stays on the dGPU, placed first (ZC-2)
        assert_eq!(p.main.as_ref().unwrap().device, "gpu0");
    }

    #[test]
    fn an_agreeing_but_slower_igpu_loses_to_a_measured_faster_gpu() {
        let m = three_devices();
        let igpu = rec(&m, "gpu1", LARGE, true, (Some(300.0), Some(18.0)));
        // Only the iGPU measured: preference order puts it before the GPU.
        let p = measured_plan(&m, vec![igpu.clone()], "drv-1");
        assert_eq!(at(&p.explainer), format!("{LARGE}@gpu1"));
        // The GPU measured faster: it wins.
        let p = measured_plan(
            &m,
            vec![
                igpu,
                rec(&m, "gpu0", LARGE, true, (Some(4000.0), Some(120.0))),
            ],
            "drv-1",
        );
        assert_eq!(at(&p.explainer), format!("{LARGE}@gpu0"));
    }

    /// 2918-exrb: a record with a measured p90 per-prompt wall time.
    fn rec_p90(
        m: &Measurement,
        device: &str,
        model: &str,
        prefill: f64,
        p90_ms: f64,
    ) -> ProbeRecord {
        let mut r = rec(m, device, model, true, (Some(prefill), None));
        r.p90_ms = Some(p90_ms);
        r
    }

    #[test]
    fn a_small_model_within_its_slo_goes_to_the_cpu_not_the_gpu() {
        // 2918-exrb: RAM is plentiful, VRAM scarce. The GPU is measured far
        // faster, but the CPU's p90 meets the embedder SLO (100 ms), so the
        // embedder takes system RAM and leaves the GPU to the main model.
        let m = a5000_npu();
        let p = measured_plan(
            &m,
            vec![
                rec_p90(&m, "gpu0", EMB, 9000.0, 20.0),
                rec_p90(&m, "cpu", EMB, 400.0, 58.0),
            ],
            "drv-1",
        );
        assert_eq!(at(&p.embedder), format!("{EMB}@cpu"));
    }

    #[test]
    fn a_small_model_over_its_slo_on_the_cpu_keeps_the_gpu() {
        let m = a5000_npu();
        let p = measured_plan(
            &m,
            vec![
                rec_p90(&m, "gpu0", EMB, 9000.0, 20.0),
                rec_p90(&m, "cpu", EMB, 40.0, 250.0),
            ],
            "drv-1",
        );
        assert_eq!(at(&p.embedder), format!("{EMB}@gpu0"));
    }

    #[test]
    fn within_the_slo_an_npu_still_beats_the_cpu() {
        let m = a5000_npu();
        let p = measured_plan(
            &m,
            vec![
                rec_p90(&m, "npu0", EMB, 300.0, 80.0),
                rec_p90(&m, "cpu", EMB, 400.0, 58.0),
            ],
            "drv-1",
        );
        assert_eq!(at(&p.embedder), format!("{EMB}@npu0"));
    }

    #[test]
    fn a_record_written_before_p90_reads_as_unmeasured() {
        let m = a5000_npu();
        let r = rec(&m, "cpu", EMB, true, (Some(400.0), None));
        let mut v: serde_json::Value = serde_json::to_value(&r).unwrap();
        assert!(v.get("p90_ms").is_none(), "None is not written");
        v.as_object_mut().unwrap().remove("p90_ms");
        let back: ProbeRecord = serde_json::from_value(v).unwrap();
        assert_eq!(back.p90_ms, None);
    }

    #[test]
    fn an_unmeasured_device_stays_probe_pending() {
        for m in [windows_host_64g(), a5000_npu(), apu_igpu_main_loaded()] {
            let p = measured_plan(&m, vec![], "drv-1");
            assert_eq!(p, plan(&m), "an empty cache plans as #2301's default");
            assert!(
                p.unused_devices
                    .iter()
                    .any(|n| n.reason == Reason::ProbePending)
            );
        }
    }

    #[test]
    fn a_cpu_explainer_is_admitted_when_fast_enough_and_pending_when_not() {
        let m = cpu_14g();
        let fast = measured_plan(
            &m,
            vec![rec(&m, "cpu", LARGE, true, (Some(150.0), Some(12.0)))],
            "drv-1",
        );
        assert_eq!(
            fast.active_rung,
            Rung::ExplainLarge,
            "{}",
            fast.status_line()
        );
        assert_eq!(at(&fast.explainer), format!("{LARGE}@cpu"));
        let slow = measured_plan(
            &m,
            vec![rec(&m, "cpu", LARGE, true, (Some(150.0), Some(5.0)))],
            "drv-1",
        );
        assert_eq!(slow.active_rung, Rung::ExplainSmall);
        assert_eq!(slow.rungs[0].reason, Some(Reason::ProbePending));
        assert!(decode_floor_tps(Rung::ExplainLarge) > 5.0);
        assert!(decode_floor_tps(Rung::ExplainLarge) <= 12.0);
    }

    #[test]
    fn a_driver_version_change_invalidates_the_record_in_the_plan() {
        let m = cpu_14g();
        let recs = || vec![rec(&m, "cpu", LARGE, true, (Some(150.0), Some(12.0)))];
        assert_eq!(
            measured_plan(&m, recs(), "drv-1").active_rung,
            Rung::ExplainLarge
        );
        let after = measured_plan(&m, recs(), "drv-2");
        assert_eq!(after.active_rung, Rung::ExplainSmall);
        assert_eq!(after, plan(&m), "a stale record plans as no record");
    }

    /// Runtime demotion: a ready iGPU embedder lane answers NaN, the cache
    /// flips to Disagrees(runtime-nan), and the next plan does not place the
    /// embedder there. A good answer flips nothing (negative control).
    #[test]
    fn a_lane_in_service_that_returns_nan_is_demoted_now() {
        let m = windows_host_64g();
        let mut cache = ProbeCache::new();
        cache.upsert(rec(&m, "gpu0", EMB, true, (Some(900.0), None)));
        let versions = vers(&m, "drv-1");
        let plan_now = |c: &ProbeCache| {
            let probe = MeasuredProbe {
                cache: c,
                versions: &versions,
            };
            derive(&m, &default_catalog(), &probe, &InventoryUnknown).unwrap()
        };
        assert_eq!(plan_now(&cache).embedder.unwrap().device, "gpu0");
        let igpu = m.devices.iter().find(|d| d.id == "gpu0").unwrap();
        let route = "/api/v1/embeddings";

        // negative control: a good answer
        let good = b"HTTP/1.1 200 OK\r\n\r\n{\"data\":[{\"embedding\":[0.1,0.2]}]}";
        assert_eq!(classify_runtime(route, good), None);
        assert_eq!(plan_now(&cache).embedder.unwrap().device, "gpu0");

        // NaN from the lane in service
        let bad = b"HTTP/1.1 200 OK\r\n\r\n{\"data\":[{\"embedding\":[NaN,0.2]}]}";
        let fault = classify_runtime(route, bad).expect("NaN is a fault");
        let w = demote(&mut cache, igpu, &versions["gpu0"], EMB, &fault, "t").unwrap();
        assert!(matches!(
            w.agreement,
            Agreement::Disagrees {
                disagreement: Disagreement::RuntimeNan { .. }
            }
        ));
        let after = plan_now(&cache);
        assert_ne!(after.embedder.as_ref().unwrap().device, "gpu0");
        assert!(
            after
                .unused_devices
                .iter()
                .any(|n| n.device == "gpu0" && n.reason == Reason::ProbeFailed)
        );
        // the CPU is the reference and is never demoted
        assert_eq!(
            demote(&mut cache, &cpu(), &versions["cpu"], EMB, &fault, "t"),
            None
        );
    }

    /// #2301's fixtures, before (no record: `UnprobedDefault`) and after (the
    /// records a probe of that class would write). Rows that do not change
    /// are listed too, so a later change to them is seen.
    #[test]
    fn rung_changes_per_fixture() {
        struct Change {
            class: &'static str,
            m: fn() -> Measurement,
            recs: fn(&Measurement) -> Vec<ProbeRecord>,
            before: (Rung, &'static str, &'static str),
            after: (Rung, &'static str, &'static str),
        }
        let table = [
            Change {
                class: "igpu+dgpu 13G (iGPU not delivered: no record)",
                m: igpu_dgpu_13g,
                recs: |_| vec![],
                before: (Rung::ExplainSmall, "embedder@gpu0", "explainer@cpu"),
                after: (Rung::ExplainSmall, "embedder@gpu0", "explainer@cpu"),
            },
            Change {
                class: "mac unified 16G (Metal passes already)",
                m: mac_unified_16g,
                recs: |_| vec![],
                before: (Rung::ExplainLarge, "embedder@metal", "explainer@metal"),
                after: (Rung::ExplainLarge, "embedder@metal", "explainer@metal"),
            },
            Change {
                class: "windows host 64G, iGPU agrees and decodes at 25 tok/s",
                m: windows_host_64g,
                recs: |m| {
                    vec![
                        rec(m, "gpu0", EMB, true, (Some(900.0), None)),
                        rec(m, "gpu0", LARGE, true, (Some(400.0), Some(25.0))),
                    ]
                },
                before: (Rung::ExplainSmall, "embedder@cpu", "explainer@cpu"),
                after: (Rung::ExplainLarge, "embedder@gpu0", "explainer@gpu0"),
            },
            Change {
                class: "cpu 14G, CPU decodes the 2B at 12 tok/s",
                m: cpu_14g,
                recs: |m| vec![rec(m, "cpu", LARGE, true, (Some(150.0), Some(12.0)))],
                before: (Rung::ExplainSmall, "embedder@cpu", "explainer@cpu"),
                after: (Rung::ExplainLarge, "embedder@cpu", "explainer@cpu"),
            },
            Change {
                class: "a5000+npu, NPU agrees for the embedder",
                m: a5000_npu,
                recs: |m| vec![rec(m, "npu0", EMB, true, (Some(800.0), None))],
                before: (Rung::ExplainLarge, "embedder@gpu0", "explainer@gpu0"),
                after: (Rung::ExplainLarge, "embedder@npu0", "explainer@gpu0"),
            },
            Change {
                class: "apu, main on iGPU (runner refuses main-resident: no record)",
                m: apu_igpu_main_loaded,
                recs: |_| vec![],
                before: (Rung::ExplainSmall, "embedder@cpu", "explainer@cpu"),
                after: (Rung::ExplainSmall, "embedder@cpu", "explainer@cpu"),
            },
            Change {
                class: "cpu laptop 8G (memory, not speed, decides)",
                m: cpu_laptop_8g,
                recs: |m| vec![rec(m, "cpu", LARGE, true, (Some(150.0), Some(12.0)))],
                before: (Rung::Excerpts, "embedder@cpu", "explainer@none"),
                after: (Rung::Excerpts, "embedder@cpu", "explainer@none"),
            },
        ];
        let dev = |p: &Option<Placement>| {
            p.as_ref()
                .map(|p| p.device.clone())
                .unwrap_or_else(|| "none".into())
        };
        for c in table {
            let m = (c.m)();
            let b = plan(&m);
            let a = measured_plan(&m, (c.recs)(&m), "drv-1");
            let shape = |p: &Plan| {
                (
                    p.active_rung,
                    format!("embedder@{}", dev(&p.embedder)),
                    format!("explainer@{}", dev(&p.explainer)),
                )
            };
            let want = |t: (Rung, &str, &str)| (t.0, t.1.to_string(), t.2.to_string());
            assert_eq!(shape(&b), want(c.before), "before: {}", c.class);
            assert_eq!(
                shape(&a),
                want(c.after),
                "after: {}: {}",
                c.class,
                a.status_line()
            );
            assert_no_swap(c.class, &m, &a);
        }
    }
}

// ------------------------------------------------- 2778-dy4p: FORGE-ROUTER-8

/// An inventory that answered: the listed ids are missing, everything else is
/// on disk.
struct Missing(&'static [&'static str]);

impl ModelInventory for Missing {
    fn availability(&self, id: &str) -> Availability {
        if self.0.contains(&id) {
            Availability::NeedsDownload
        } else {
            Availability::OnDisk
        }
    }
}

const EXPLAIN_LARGE: [&str; 2] = ["Qwen3.5-2B-GGUF", "Qwen3-4B-Instruct-2507-GGUF"];

#[test]
fn a_missing_explainer_is_needs_download_with_its_size_and_the_rung_falls_back() {
    // Control: with everything on disk this host answers at explain-large.
    let all = derive(
        &a5000_npu(),
        &default_catalog(),
        &UnprobedDefault,
        &Missing(&[]),
    )
    .unwrap();
    assert_eq!(all.active_rung, Rung::ExplainLarge);
    assert!(all.needs_download.is_empty(), "{:?}", all.needs_download);

    let p = derive(
        &a5000_npu(),
        &default_catalog(),
        &UnprobedDefault,
        &Missing(&EXPLAIN_LARGE),
    )
    .unwrap();
    let large = p
        .rungs
        .iter()
        .find(|r| r.rung == Rung::ExplainLarge)
        .unwrap();
    let want = default_catalog()
        .into_iter()
        .find(|c| c.id == "Qwen3.5-2B-GGUF")
        .unwrap()
        .download_bytes;
    assert!(want > 0);
    assert_eq!(large.reason, Some(Reason::NeedsDownload));
    assert_eq!(large.model.as_deref(), Some("Qwen3.5-2B-GGUF"));
    assert_eq!(large.download_bytes, Some(want));
    assert_eq!(
        p.needs_download,
        vec![NeedsDownload {
            role: "explain-large".into(),
            model: "Qwen3.5-2B-GGUF".into(),
            bytes: want,
        }]
    );
    // The next rung down answers.
    assert_eq!(p.active_rung, Rung::ExplainSmall);
    // Nothing missing is loaded (and nothing is ever pulled: Action has no pull).
    for a in &p.actions {
        if let Action::Load { model, .. } = a {
            assert!(!EXPLAIN_LARGE.contains(&model.as_str()), "{a:?}");
        }
    }
    let json = serde_json::to_string(&p).unwrap();
    assert!(!json.contains("\"pull"), "{json}");
}

fn with_licence(id: &str, licence: &str) -> Vec<Candidate> {
    default_catalog()
        .into_iter()
        .map(|mut c| {
            if c.id == id {
                c.licence = licence.into();
            }
            c
        })
        .collect()
}

#[test]
fn a_gated_model_is_never_a_candidate_even_when_it_is_the_best_fit() {
    // Negative control: marked permissive, it is the explain-large pick.
    let open = derive(
        &a5000_npu(),
        &with_licence("Qwen3.5-2B-GGUF", "open:apache-2.0"),
        &UnprobedDefault,
        &Missing(&[]),
    )
    .unwrap();
    assert_eq!(
        open.explainer.as_ref().map(|e| e.model.as_str()),
        Some("Qwen3.5-2B-GGUF")
    );
    assert!(open.excluded.is_empty());

    for licence in [
        "gated:llama-community",
        "gated:unverified",
        "open:cc-by-nc-4.0",
        "",
    ] {
        let p = derive(
            &a5000_npu(),
            &with_licence("Qwen3.5-2B-GGUF", licence),
            &UnprobedDefault,
            &Missing(&[]),
        )
        .unwrap();
        let json = serde_json::to_string(&(
            &p.main,
            &p.embedder,
            &p.explainer,
            &p.rungs,
            &p.actions,
            &p.needs_download,
        ))
        .unwrap();
        assert!(
            !json.contains("Qwen3.5-2B-GGUF"),
            "{licence}: the gated model appears as a candidate: {json}"
        );
        assert_eq!(
            p.excluded,
            vec![Excluded {
                model: "Qwen3.5-2B-GGUF".into(),
                licence: if licence.is_empty() {
                    "unknown".into()
                } else {
                    licence.into()
                },
            }],
            "{licence}"
        );
        // The rung is still served, by the next permissive candidate.
        assert_eq!(p.active_rung, Rung::ExplainLarge, "{licence}");
    }
}

#[test]
fn a_rung_whose_only_candidates_are_gated_says_licence_not_accepted() {
    let cat: Vec<Candidate> = default_catalog()
        .into_iter()
        .map(|mut c| {
            if c.rung == Some(Rung::ExplainLarge) {
                c.licence = "gated:research".into();
            }
            c
        })
        .collect();
    let p = derive(&a5000_npu(), &cat, &UnprobedDefault, &Missing(&[])).unwrap();
    let large = p
        .rungs
        .iter()
        .find(|r| r.rung == Rung::ExplainLarge)
        .unwrap();
    assert_eq!(large.reason, Some(Reason::LicenceNotAccepted));
    assert_eq!(large.model, None);
    assert!(p.needs_download.is_empty());
    assert_eq!(p.active_rung, Rung::ExplainSmall);
}

#[test]
fn licence_classes_admit_only_open_permissive() {
    assert!(licence_admits("open:apache-2.0"));
    assert!(licence_admits("open:MIT"));
    assert!(!licence_admits("gated:sai-nc-community"));
    assert!(!licence_admits("open:cc-by-nc-4.0"));
    assert!(!licence_admits("apache-2.0"));
    assert!(!licence_admits(""));
    for c in default_catalog() {
        assert!(licence_admits(&c.licence), "{}", c.id);
        assert!(c.download_bytes > 0, "{}", c.id);
    }
}
