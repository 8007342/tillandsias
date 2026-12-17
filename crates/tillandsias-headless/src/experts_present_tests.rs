//! Order 2844-8bbc: the plan prefers models the host's Lemonade already holds.
//! Fixture: a fake `/api/v1/models` body; no network, no real model.
//!
//! @trace order:2844-8bbc, order:2773-wubi, order:2825-pfzq

use super::*;
use crate::experts_download::{DryCtx, PowerProbe, PowerState, plan_from, run_dry};
use std::collections::BTreeMap;
use tillandsias_core::experts_rungs::{
    DeviceKind, Lane, LoadedModel, MeasuredDevice, Measurement, Vantage, derive,
};

/// A CPU-only host: 16 GiB, 12000 MiB available (budget ~10.1 GiB).
fn host(loaded: Vec<LoadedModel>) -> Measurement {
    Measurement {
        vantage: Vantage::Host,
        ram_total_mib: 16384,
        ram_available_mib: 12000,
        ram_reserved_mib: 0,
        devices: vec![MeasuredDevice {
            id: "cpu".into(),
            kind: DeviceKind::Cpu,
            vendor: "unknown".into(),
            vram_total_mib: None,
            vram_free_mib: None,
            shared_ceiling_mib: None,
            delivered: true,
        }],
        loaded,
    }
}

/// Chat models none of which the catalog names, two too large, an embedder,
/// a reranker, and a catalog row not on disk.
const MODELS: &str = r#"{"data":[
 {"id":"Qwen3.6-35B-A3B-MTP-GGUF","downloaded":true,"recipe":"llamacpp","labels":["reasoning"],"size":21.0},
 {"id":"GLM-4.7-Flash-GGUF","downloaded":true,"recipe":"llamacpp","labels":["tool-calling"],"size":18.3},
 {"id":"Qwen3.5-4B-GGUF","downloaded":true,"recipe":"llamacpp","labels":["vision"],"size":2.7},
 {"id":"Bonsai-8B-gguf","downloaded":true,"recipe":"llamacpp","size":1.2},
 {"id":"Bonsai-4B-gguf","downloaded":true,"recipe":"llamacpp"},
 {"id":"nomic-embed-text-v2-moe-GGUF","downloaded":true,"recipe":"llamacpp","labels":["embeddings"],"size":0.5},
 {"id":"bge-reranker-v2-m3-GGUF","downloaded":true,"recipe":"llamacpp","labels":["reranking"],"size":0.6},
 {"id":"Qwen3-14B-GGUF","downloaded":false}
]}"#;

fn plan_of(m: &Measurement, body: Option<&str>) -> tillandsias_core::experts_rungs::Plan {
    let inv = HostInventory::from_bodies(body, None);
    let cache = ProbeCache::new();
    let versions = BTreeMap::new();
    let probe = tillandsias_core::experts_probe::MeasuredProbe {
        cache: &cache,
        versions: &versions,
    };
    derive(m, &inv.catalog(&cache), &probe, &inv as &dyn ModelInventory).unwrap()
}

fn roles(p: &tillandsias_core::experts_rungs::Plan) -> Vec<String> {
    p.needs_download.iter().map(|n| n.role.clone()).collect()
}

#[test]
fn kinds_come_from_labels_then_catalog_then_name() {
    let rows = parse_lemonade_present(MODELS).unwrap();
    let kind = |id: &str| rows.iter().find(|r| r.id == id).unwrap().kind;
    assert_eq!(kind("Qwen3.5-4B-GGUF"), PresentKind::Chat);
    assert_eq!(kind("nomic-embed-text-v2-moe-GGUF"), PresentKind::Embedding);
    assert_eq!(kind("bge-reranker-v2-m3-GGUF"), PresentKind::Other);
    assert!(!rows.iter().any(|r| r.id == "Qwen3-14B-GGUF"));
    let sz = |id: &str| rows.iter().find(|r| r.id == id).unwrap().size_bytes;
    assert_eq!(sz("Qwen3.5-4B-GGUF"), Some(2_700_000_000));
    assert_eq!(sz("Bonsai-4B-gguf"), None);
}

#[test]
fn arm1_a_present_fitting_chat_model_becomes_main_with_no_download() {
    let p = plan_of(&host(vec![]), Some(MODELS));
    // The largest present chat model that fits the budget.
    assert_eq!(p.main.as_ref().unwrap().model, "Qwen3.5-4B-GGUF");
    assert!(
        !roles(&p).contains(&"main".to_string()),
        "{:?}",
        p.needs_download
    );
    assert_eq!(p.main_reason, None);
}

#[test]
fn arm2_a_present_model_too_large_is_skipped_for_a_smaller_present_one() {
    let body = r#"{"data":[
     {"id":"Qwen3.6-35B-A3B-MTP-GGUF","downloaded":true,"size":21.0},
     {"id":"Bonsai-8B-gguf","downloaded":true,"size":1.2}]}"#;
    let p = plan_of(&host(vec![]), Some(body));
    assert_eq!(p.main.as_ref().unwrap().model, "Bonsai-8B-gguf");
    // Nothing planned exceeds the budget.
    assert!(p.budget.ram_new_resident_mib <= p.budget.ram_budget_mib);
}

#[test]
fn arm3_a_present_embedder_satisfies_the_embed_role() {
    let p = plan_of(&host(vec![]), Some(MODELS));
    assert_eq!(
        p.embedder.as_ref().unwrap().model,
        "nomic-embed-text-v2-moe-GGUF"
    );
    assert!(!roles(&p).contains(&"embedder".to_string()));
    // A reranker is never an embedder or a main.
    assert!(
        !p.actions
            .iter()
            .any(|a| format!("{a:?}").contains("reranker"))
    );
}

#[test]
fn arm4_a_role_nothing_present_fills_still_needs_download() {
    let body = r#"{"data":[{"id":"bge-reranker-v2-m3-GGUF","downloaded":true,"labels":["reranking"],"size":0.6}]}"#;
    let p = plan_of(&host(vec![]), Some(body));
    assert!(p.main.is_none());
    let r = roles(&p);
    assert!(r.contains(&"main".to_string()), "{r:?}");
    assert!(r.contains(&"embedder".to_string()), "{r:?}");
    // Downloads are catalog (permissive) candidates, never a present id.
    assert!(p.needs_download.iter().all(|n| n.bytes > 0));
}

#[test]
fn arm5_dry_run_shows_no_would_start_for_satisfied_roles() {
    struct Ac;
    impl PowerProbe for Ac {
        fn read(&self) -> PowerState {
            PowerState {
                on_battery: Some(false),
                metered: Some(false),
            }
        }
    }
    let d = tempfile::tempdir().unwrap();
    let dry = |body: &str| {
        let inv = HostInventory::from_bodies(Some(body), None);
        let (b, cands) =
            plan_from(&host(vec![]), &ProbeCache::new(), &BTreeMap::new(), &inv).unwrap();
        run_dry(
            &cands,
            &DryCtx {
                budget_mib: b.fit_mib,
                room_mib: b.room_mib,
                power: &Ac,
                pins: &[],
                hub: d.path(),
                source: "fallback",
            },
        )
    };
    let cat = default_catalog();
    let ids_of = |role: CatalogRole| -> Vec<String> {
        cat.iter()
            .filter(|c| c.role == role)
            .map(|c| c.id.clone())
            .collect()
    };
    let starts = |out: &[String], ids: &[String]| {
        out.iter().any(|t| {
            ids.iter()
                .any(|id| t.starts_with(&format!("dry:download:would-start:{id}:")))
        })
    };
    let out = dry(MODELS);
    assert!(!starts(&out, &ids_of(CatalogRole::Main)), "{out:?}");
    assert!(!starts(&out, &ids_of(CatalogRole::Embedder)), "{out:?}");
    // Negative control: nothing present fills main, so a would-start appears.
    let out = dry(r#"{"data":[]}"#);
    assert!(starts(&out, &ids_of(CatalogRole::Main)), "{out:?}");
}

#[test]
fn arm6_with_no_models_present_the_plan_is_unchanged() {
    assert_eq!(with_present(&default_catalog(), &[]), default_catalog());
    let m = host(vec![]);
    let today = |inv: &dyn ModelInventory| {
        derive(
            &m,
            &default_catalog(),
            &tillandsias_core::experts_rungs::UnprobedDefault,
            inv,
        )
        .unwrap()
    };
    for body in [Some(r#"{"data":[]}"#), None] {
        let inv = HostInventory::from_bodies(body, None);
        let cache = ProbeCache::new();
        let versions = BTreeMap::new();
        let probe = tillandsias_core::experts_probe::MeasuredProbe {
            cache: &cache,
            versions: &versions,
        };
        let now = derive(
            &m,
            &inv.catalog(&cache),
            &probe,
            &inv as &dyn ModelInventory,
        )
        .unwrap();
        let before = today(&inv as &dyn ModelInventory);
        assert_eq!(now.main, before.main);
        assert_eq!(now.embedder, before.embedder);
        assert_eq!(now.needs_download, before.needs_download);
        assert_eq!(now.status_line(), before.status_line());
    }
}

#[test]
fn arm7_a_loaded_main_model_is_never_replaced() {
    let loaded = vec![LoadedModel {
        id: "Bonsai-4B-gguf".into(),
        resident_mib: 900,
        resident_measured: false,
        device: "cpu".into(),
        lane: Lane::Unknown,
    }];
    let p = plan_of(&host(loaded), Some(MODELS));
    let main = p.main.unwrap();
    assert_eq!(main.model, "Bonsai-4B-gguf");
    assert!(main.already_loaded);
}

#[test]
fn arm8_a_measured_claim_ranks_ahead_of_size() {
    let rows = vec![
        PresentModel {
            id: "Big-Chat-9B".into(),
            kind: PresentKind::Chat,
            size_bytes: Some(5_000_000_000),
            measured_decode_tps: None,
        },
        PresentModel {
            id: "Fast-Chat-3B".into(),
            kind: PresentKind::Chat,
            size_bytes: Some(2_000_000_000),
            measured_decode_tps: Some(40.0),
        },
        PresentModel {
            id: "No-Size-Chat".into(),
            kind: PresentKind::Chat,
            size_bytes: None,
            measured_decode_tps: None,
        },
    ];
    let cat = default_catalog();
    let out = with_present(&cat, &rows);
    let extra: Vec<&str> = out[cat.len()..].iter().map(|c| c.id.as_str()).collect();
    // Catalog first; a model with no size estimate is never added.
    assert_eq!(extra, vec!["Fast-Chat-3B", "Big-Chat-9B"]);
}

/// A unified-memory host (Metal on system RAM) with `avail` MiB available.
fn unified(total: u64, avail: u64) -> Measurement {
    let mut m = host(vec![]);
    m.ram_total_mib = total;
    m.ram_available_mib = avail;
    m.devices.push(MeasuredDevice {
        id: "metal".into(),
        kind: DeviceKind::Metal,
        vendor: "apple".into(),
        vram_total_mib: None,
        vram_free_mib: None,
        shared_ceiling_mib: None,
        delivered: true,
    });
    m
}

/// The real darwin figures: a 4B MTP main at ~4933 MiB resident at ctx 8192
/// (3253 MiB weights), two smaller present 4B mains, the catalog embedder.
const DARWIN: &str = r#"{"data":[
 {"id":"Qwen3.5-4B-MTP-GGUF","downloaded":true,"size":3411017728},
 {"id":"Qwen3.5-4B-GGUF","downloaded":true,"size":2.7},
 {"id":"Bonsai-4B-gguf","downloaded":true},
 {"id":"Qwen3-Embedding-0.6B-GGUF","downloaded":true,"labels":["embeddings"],"size":0.64}
]}"#;

#[test]
fn arm9a_the_embedder_is_kept_and_a_main_fits_beside_it() {
    let p = plan_of(&unified(16384, 6735), Some(DARWIN));
    let e = p.embedder.as_ref().expect("embedder");
    assert_eq!(e.model, "Qwen3-Embedding-0.6B-GGUF");
    let main = p.main.as_ref().expect("main");
    assert_ne!(main.model, "Qwen3.5-4B-MTP-GGUF", "{}", p.status_line());
    assert!(main.resident_mib + e.resident_mib <= p.budget.ram_budget_mib);
    assert_ne!(
        p.active_rung,
        tillandsias_core::experts_rungs::Rung::ExcerptsLexical
    );
}

#[test]
fn arm9b_a_tight_budget_follows_the_rung_table() {
    use tillandsias_core::experts_rungs::{Reason, Rung};
    // Only the embedder fits: it is placed, excerpts answers, main does not fit.
    let p = plan_of(&unified(16384, 1638 + 1000), Some(DARWIN));
    assert_eq!(
        p.embedder.as_ref().unwrap().model,
        "Qwen3-Embedding-0.6B-GGUF"
    );
    assert!(p.main.is_none());
    assert_eq!(p.main_reason, Some(Reason::DoesNotFit));
    assert_eq!(p.active_rung, Rung::Excerpts);
    // A main fits alone but not beside the embedder: main is kept (ZC-2) and
    // the trade is recorded on the excerpts rung.
    let p = plan_of(&unified(16384, 1638 + 4500), Some(DARWIN));
    assert!(p.main.is_some());
    let ex = p.rungs.iter().find(|r| r.rung == Rung::Excerpts).unwrap();
    assert_eq!(
        ex.reason,
        Some(Reason::WouldEvictMain),
        "{}",
        p.status_line()
    );
}

#[test]
fn arm9c_with_plenty_of_ram_the_largest_main_is_unchanged() {
    let p = plan_of(&unified(65536, 51200), Some(DARWIN));
    assert_eq!(p.main.as_ref().unwrap().model, "Qwen3.5-4B-MTP-GGUF");
    assert_eq!(
        p.embedder.as_ref().unwrap().model,
        "Qwen3-Embedding-0.6B-GGUF"
    );
}

// ------------------------------------------- 2845-fkc3: margin and hysteresis

fn steady(
    m: &Measurement,
    prev: &tillandsias_core::experts_rungs::PlanMemory,
    now: u64,
) -> (
    tillandsias_core::experts_rungs::Plan,
    tillandsias_core::experts_rungs::PlanMemory,
) {
    steady_on(DARWIN, m, prev, now)
}

fn steady_on(
    body: &str,
    m: &Measurement,
    prev: &tillandsias_core::experts_rungs::PlanMemory,
    now: u64,
) -> (
    tillandsias_core::experts_rungs::Plan,
    tillandsias_core::experts_rungs::PlanMemory,
) {
    let inv = HostInventory::from_bodies(Some(body), None);
    let cache = ProbeCache::new();
    let versions = BTreeMap::new();
    let probe = tillandsias_core::experts_probe::MeasuredProbe {
        cache: &cache,
        versions: &versions,
    };
    tillandsias_core::experts_rungs::derive_steady(
        m,
        &inv.catalog(&cache),
        &probe,
        &inv as &dyn ModelInventory,
        prev,
        now,
    )
    .unwrap()
}

fn pick(p: &tillandsias_core::experts_rungs::Plan) -> (Option<String>, Option<String>) {
    (
        p.main.as_ref().map(|x| x.model.clone()),
        p.embedder.as_ref().map(|x| x.model.clone()),
    )
}

/// The darwin host: 6522 MiB of RAM budget after the 1638 MiB floor.
const DARWIN_AVAIL: u64 = 6522 + 1638;

#[test]
fn arm10a_a_300_mib_wobble_keeps_main_and_embedder() {
    use tillandsias_core::experts_rungs::PlanMemory;
    let (p0, mut mem) = steady(&unified(16384, DARWIN_AVAIL), &PlanMemory::default(), 0);
    let want = pick(&p0);
    assert!(want.0.is_some() && want.1.is_some(), "{}", p0.status_line());
    // Without the memory, the low swing alone would have flipped the plan.
    let (cold, _) = steady(
        &unified(16384, DARWIN_AVAIL - 300),
        &PlanMemory::default(),
        0,
    );
    assert_ne!(pick(&cold), want, "{}", cold.status_line());
    for (i, avail) in [DARWIN_AVAIL - 300, DARWIN_AVAIL + 300, DARWIN_AVAIL - 300]
        .into_iter()
        .enumerate()
    {
        let (p, m2) = steady(&unified(16384, avail), &mem, 60 * (i as u64 + 1));
        assert_eq!(pick(&p), want, "avail {avail}: {}", p.status_line());
        mem = m2;
    }
}

#[test]
fn arm10b_a_role_admitted_only_without_the_margin_gives_no_would_start() {
    use tillandsias_core::experts_rungs::{ram_budget_mib, room_margin_mib};
    let m = unified(16384, DARWIN_AVAIL);
    let margin = room_margin_mib(&m);
    // Derived from the floor and the pool headroom, not a new constant.
    assert_eq!(margin, (ram_budget_mib(&m) / 10).max(256));
    let inv = HostInventory::from_bodies(Some(DARWIN), None);
    let (b, _) = plan_from(&m, &ProbeCache::new(), &BTreeMap::new(), &inv).unwrap();
    let (p, _) = steady(&m, &Default::default(), 0);
    assert_eq!(
        b.room_mib + margin,
        ram_budget_mib(&m) - p.budget.ram_new_resident_mib,
        "the download room keeps the margin back"
    );
}

#[test]
fn arm10c_a_real_drop_below_need_steps_down_at_once() {
    use tillandsias_core::experts_rungs::PlanMemory;
    let (p0, mem) = steady(&unified(16384, DARWIN_AVAIL), &PlanMemory::default(), 0);
    let need = p0.main.as_ref().unwrap().resident_mib + p0.embedder.as_ref().unwrap().resident_mib;
    // Far below what the pair needs, even without the margin.
    let low = unified(16384, need / 2 + 1024);
    let (p, m2) = steady(&low, &mem, 1);
    assert_ne!(pick(&p), pick(&p0), "{}", p.status_line());
    assert_eq!((m2.main.clone(), m2.embedder.clone()), pick(&p));
}

#[test]
fn arm10d_an_upgrade_waits_out_the_dwell() {
    use tillandsias_core::experts_rungs::{PlanMemory, UPGRADE_DWELL_SECS};
    // arm9a's figures: a smaller main beside the embedder.
    let tight = unified(16384, 6735);
    let (small, mem) = steady(&tight, &PlanMemory::default(), 0);
    let big = unified(65536, 51200);
    let (fresh, _) = steady(&big, &PlanMemory::default(), 0);
    assert_ne!(
        pick(&fresh),
        pick(&small),
        "the big host must offer an upgrade"
    );
    // Before the dwell: kept.
    let (p, m1) = steady(&big, &mem, 1000);
    assert_eq!(pick(&p), pick(&small));
    let (p, m2) = steady(&big, &m1, 1000 + UPGRADE_DWELL_SECS - 1);
    assert_eq!(pick(&p), pick(&small));
    // After it: stepped up.
    let (p, m3) = steady(&big, &m2, 1000 + UPGRADE_DWELL_SECS);
    assert_eq!(pick(&p), pick(&fresh));
    assert!(m3.candidate.is_none());
    // Negative control: a candidate that stopped fitting restarts the dwell.
    let (_, m1) = steady(&big, &mem, 1000);
    let (_, gap) = steady(&tight, &m1, 1100);
    assert!(gap.candidate.is_none());
    let (p, _) = steady(&big, &gap, 1000 + UPGRADE_DWELL_SECS);
    assert_eq!(pick(&p), pick(&small));
}

/// The darwin models plus both catalog explainers on disk.
const DARWIN_X: &str = r#"{"data":[
 {"id":"Qwen3.5-4B-MTP-GGUF","downloaded":true,"size":3411017728},
 {"id":"Qwen3.5-4B-GGUF","downloaded":true,"size":2.7},
 {"id":"Qwen3-Embedding-0.6B-GGUF","downloaded":true,"labels":["embeddings"],"size":0.64},
 {"id":"Qwen3.5-2B-GGUF","downloaded":true},
 {"id":"Qwen3.5-0.8B-GGUF","downloaded":true}
]}"#;

fn expl(p: &tillandsias_core::experts_rungs::Plan) -> Option<String> {
    p.explainer.as_ref().map(|x| x.model.clone())
}

fn x_host(avail: u64) -> Measurement {
    unified(16384, avail)
}

#[test]
fn arm11a_a_resident_explainer_is_kept_inside_the_band() {
    use tillandsias_core::experts_rungs::PlanMemory;
    let (p0, mem) = steady_on(DARWIN_X, &x_host(10250), &PlanMemory::default(), 0);
    assert_eq!(
        expl(&p0).as_deref(),
        Some("Qwen3.5-2B-GGUF"),
        "{}",
        p0.status_line()
    );
    assert_eq!(mem.explainer.as_deref(), Some("Qwen3.5-2B-GGUF"));
    let (p, m2) = steady_on(DARWIN_X, &x_host(9750), &mem, 60);
    assert_eq!(pick(&p), pick(&p0));
    assert_eq!(expl(&p), expl(&p0), "{}", p.status_line());
    assert_eq!(m2.explainer, mem.explainer);
    // Negative control: without the memory the same dip admits only explain-small.
    let (cold, _) = steady_on(DARWIN_X, &x_host(9750), &PlanMemory::default(), 0);
    assert_eq!(expl(&cold).as_deref(), Some("Qwen3.5-0.8B-GGUF"));
}

#[test]
fn arm11b_an_explainer_that_no_longer_fits_steps_down_alone_and_never_crowds_main() {
    use tillandsias_core::experts_rungs::PlanMemory;
    let (p0, mem) = steady_on(DARWIN_X, &x_host(10250), &PlanMemory::default(), 0);
    // main + embedder still fit without the margin, the explainer does not.
    let (p, m2) = steady_on(DARWIN_X, &x_host(8000), &mem, 1);
    assert_eq!(pick(&p), pick(&p0), "{}", p.status_line());
    assert_eq!(expl(&p), None, "stepped down at once, no dwell");
    assert_eq!(m2.explainer, None);
    assert_eq!((m2.main.clone(), m2.embedder.clone()), pick(&p0));
    // Negative control: where the explainer still fits, it is kept.
    let (p, _) = steady_on(DARWIN_X, &x_host(9750), &mem, 1);
    assert_eq!(expl(&p), expl(&p0));
}

#[test]
fn arm11c_admitting_an_explainer_waits_out_the_dwell() {
    use tillandsias_core::experts_rungs::{PlanMemory, UPGRADE_DWELL_SECS};
    let (p0, mem) = steady_on(DARWIN_X, &x_host(9000), &PlanMemory::default(), 0);
    assert_eq!(expl(&p0), None, "{}", p0.status_line());
    let roomy = x_host(10250);
    let (p, m1) = steady_on(DARWIN_X, &roomy, &mem, 100);
    assert_eq!(expl(&p), None);
    assert_eq!(pick(&p), pick(&p0));
    // Negative control: one second short of the dwell, still none.
    let (p, m2) = steady_on(DARWIN_X, &roomy, &m1, 100 + UPGRADE_DWELL_SECS - 1);
    assert_eq!(expl(&p), None);
    let (p, m3) = steady_on(DARWIN_X, &roomy, &m2, 100 + UPGRADE_DWELL_SECS);
    assert_eq!(expl(&p).as_deref(), Some("Qwen3.5-2B-GGUF"));
    assert_eq!(m3.explainer.as_deref(), Some("Qwen3.5-2B-GGUF"));
}

#[test]
fn arm11d_experts_plan_reports_kept_admitted_and_stepped_down_read_only() {
    use tillandsias_core::experts_rungs::PlanMemory;
    let inv = HostInventory::from_bodies(Some(DARWIN_X), None);
    let report = |avail: u64, prev: &PlanMemory| {
        crate::experts_measure::report_steady(
            &x_host(avail),
            &ProbeCache::new(),
            &BTreeMap::new(),
            &inv,
            prev,
            1,
        )
        .0
    };
    let (_, mem) = steady_on(DARWIN_X, &x_host(10250), &PlanMemory::default(), 0);
    let v = report(9750, &mem);
    assert_eq!(v["steady"]["roles"]["main"], "kept");
    assert_eq!(v["steady"]["roles"]["explainer"], "kept");
    assert_eq!(v["steady"]["memory_written"], false);
    // Negative controls: a drop steps the explainer down; a first launch admits.
    let v = report(8000, &mem);
    assert_eq!(v["steady"]["roles"]["main"], "kept");
    assert_eq!(v["steady"]["roles"]["explainer"], "stepped-down");
    let v = report(10250, &PlanMemory::default());
    assert_eq!(v["steady"]["roles"]["main"], "admitted");
    assert_eq!(v["steady"]["roles"]["explainer"], "admitted");
    assert_eq!(v["plan"]["explainer"]["model"], "Qwen3.5-2B-GGUF");
}

/// Order 2844-8bbc follow-up: the darwin inventory with a 9B main, the
/// catalog embedder and both catalog explainers on disk.
const DARWIN_9B: &str = r#"{"data":[
 {"id":"Ternary-Bonsai-9B-GGUF","downloaded":true,"size":4082106368},
 {"id":"Qwen3-Embedding-0.6B-GGUF","downloaded":true,"labels":["embeddings"],"size":979369984},
 {"id":"Qwen3.5-2B-GGUF","downloaded":true,"size":1.3},
 {"id":"Qwen3.5-0.8B-GGUF","downloaded":true,"size":0.76}
]}"#;

fn darwin_9b_catalog() -> Vec<tillandsias_core::experts_rungs::Candidate> {
    HostInventory::from_bodies(Some(DARWIN_9B), None).catalog(&ProbeCache::new())
}

#[test]
fn arm12a_main_precedes_explainers_across_the_ram_sweep() {
    use tillandsias_core::experts_rungs::CatalogRole;
    let cat = darwin_9b_catalog();
    let on_disk = [
        "Ternary-Bonsai-9B-GGUF",
        "Qwen3.5-2B-GGUF",
        "Qwen3.5-0.8B-GGUF",
    ];
    let min_of = |role: CatalogRole| {
        cat.iter()
            .filter(|c| c.role == role)
            .filter(|c| role != CatalogRole::Main || on_disk.contains(&c.id.as_str()))
            .filter(|c| role != CatalogRole::Embedder || c.id == "Qwen3-Embedding-0.6B-GGUF")
            .map(|c| c.resident_mib(c.ctx_min, 1))
            .min()
            .unwrap()
    };
    let (main_min, embed_min) = (min_of(CatalogRole::Main), min_of(CatalogRole::Embedder));
    let mut avail = 4000;
    while avail <= 11000 {
        let p = plan_of(&unified(16384, avail), Some(DARWIN_9B));
        let line = format!("avail={avail}: {}", p.status_line());
        if main_min + embed_min <= p.budget.ram_budget_mib {
            assert!(p.main.is_some(), "{line}");
            assert!(p.embedder.is_some(), "{line}");
        }
        if p.explainer.is_some() {
            assert!(p.main.is_some(), "{line}");
        }
        avail += 250;
    }
    // The reported case: ~6000 MiB available yields a main, never main=none
    // beside an explainer.
    let p = plan_of(&unified(16384, 6000), Some(DARWIN_9B));
    assert!(p.main.is_some(), "{}", p.status_line());
}

#[test]
fn arm12b_with_no_main_no_explainer_is_admitted() {
    use tillandsias_core::experts_rungs::{CatalogRole, Reason, Rung};
    // Documented rule: with no main, the embedder alone answers (excerpts)
    // and both explainer rungs carry main's reason. A budget that holds only
    // the embedder:
    let p = plan_of(&unified(16384, 1638 + 1000), Some(DARWIN_9B));
    assert!(p.main.is_none(), "{}", p.status_line());
    assert!(p.embedder.is_some());
    assert!(p.explainer.is_none());
    assert_eq!(p.active_rung, Rung::Excerpts);
    // The guard itself, with the explainers withheld as main candidates (the
    // shape before the fix): the 9B does not fit, the explainers would, and
    // still none is admitted.
    let cat: Vec<_> = darwin_9b_catalog()
        .into_iter()
        .filter(|c| c.role != CatalogRole::Main || c.id == "Ternary-Bonsai-9B-GGUF")
        .collect();
    let inv = HostInventory::from_bodies(Some(DARWIN_9B), None);
    let cache = ProbeCache::new();
    let versions = BTreeMap::new();
    let probe = tillandsias_core::experts_probe::MeasuredProbe {
        cache: &cache,
        versions: &versions,
    };
    let p = derive(
        &unified(16384, 6000),
        &cat,
        &probe,
        &inv as &dyn ModelInventory,
    )
    .unwrap();
    assert!(p.main.is_none(), "{}", p.status_line());
    assert!(p.explainer.is_none(), "{}", p.status_line());
    for rung in [Rung::ExplainLarge, Rung::ExplainSmall] {
        let r = p.rungs.iter().find(|r| r.rung == rung).unwrap();
        assert_eq!(r.reason, Some(Reason::DoesNotFit), "{}", p.status_line());
    }
}
