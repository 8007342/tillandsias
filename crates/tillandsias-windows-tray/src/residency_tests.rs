// @trace order:2848-iybw
use super::*;
use tillandsias_core::experts_rungs::Vantage;

// yolanda: 15.2 GB physical. Rung sizes are download sizes (the row's
// costing rule); the top rung is the 27B whose load failed beside a forge.
const TOTAL: u64 = 15_565;
const EMBED: u64 = 650;

fn ladder() -> Vec<Rung> {
    [
        ("Ternary-Bonsai-2.5-27B", 7_000),
        ("Qwen3-4B-Instruct-2507-GGUF", 2_500),
        ("Qwen3-1.7B-GGUF", 1_100),
    ]
    .iter()
    .map(|(id, n)| Rung {
        id: id.to_string(),
        need_mib: *n,
    })
    .collect()
}

fn at(available: u64) -> Measurement {
    Measurement {
        vantage: Vantage::Host,
        ram_total_mib: TOTAL,
        ram_available_mib: available,
        ram_reserved_mib: 0,
        devices: vec![],
        loaded: vec![],
    }
}

/// The available RAM at which embedder + rung + margin exactly fits.
fn fit_point(i: usize) -> u64 {
    let l = ladder();
    (0..TOTAL)
        .find(|a| EMBED + l[i].need_mib + room_margin_mib(&at(*a)) <= ram_budget_mib(&at(*a)))
        .unwrap_or(TOTAL)
}

#[test]
fn residency_at_7_8_gb_takes_the_highest_fitting_rung_and_logs_larger_ones_rejected() {
    let mut s = ResidencyState::default();
    let p = pick_home(&ladder(), EMBED, &at(7_987), &mut s, 0);
    assert_eq!(
        p.home.as_deref(),
        Some("Qwen3-4B-Instruct-2507-GGUF"),
        "{p:?}"
    );
    assert_eq!(p.why, "admit");
    assert_eq!(
        p.rejected,
        vec![("Ternary-Bonsai-2.5-27B".to_string(), 7_000)]
    );
    assert_eq!(
        p.margin_mib,
        room_margin_mib(&at(7_987)),
        "the margin is 2845-fkc3's, not a second constant"
    );
}

#[test]
fn residency_noise_of_300_mib_around_the_fit_leaves_the_home_model_unchanged() {
    let f = fit_point(1);
    let mut s = ResidencyState::default();
    assert_eq!(
        pick_home(&ladder(), EMBED, &at(f), &mut s, 0)
            .home
            .as_deref(),
        Some("Qwen3-4B-Instruct-2507-GGUF")
    );
    for (t, a) in [(10, f - 300), (20, f + 300), (30, f - 300), (40, f)] {
        let p = pick_home(&ladder(), EMBED, &at(a), &mut s, t);
        assert_eq!(
            p.home.as_deref(),
            Some("Qwen3-4B-Instruct-2507-GGUF"),
            "at {a}: {p:?}"
        );
        assert_eq!(p.why, "keep", "at {a}");
    }
    // Negative control: the same -300 with nothing resident is not admitted.
    let mut cold = ResidencyState::default();
    let p = pick_home(&ladder(), EMBED, &at(f - 300), &mut cold, 0);
    assert_eq!(p.home.as_deref(), Some("Qwen3-1.7B-GGUF"), "{p:?}");
}

#[test]
fn residency_below_the_resident_fit_steps_down_at_once_and_below_every_rung_keeps_only_the_embedder()
 {
    let mut s = ResidencyState::default();
    pick_home(&ladder(), EMBED, &at(7_987), &mut s, 0);
    // Below embedder + 4B without margin: down at once, no dwell.
    let below = (0..TOTAL)
        .rev()
        .find(|a| EMBED + 2_500 > ram_budget_mib(&at(*a)))
        .unwrap();
    let p = pick_home(&ladder(), EMBED, &at(below), &mut s, 1);
    assert_eq!(p.why, "step-down", "{p:?}");
    assert_ne!(p.home.as_deref(), Some("Qwen3-4B-Instruct-2507-GGUF"));
    let p = pick_home(&ladder(), EMBED, &at(2_000), &mut s, 2);
    assert_eq!(p.home, None, "{p:?}");
    assert_eq!(p.rejected.len(), 3);
}

#[test]
fn residency_steps_up_only_after_the_dwell() {
    let mut s = ResidencyState::default();
    pick_home(&ladder(), EMBED, &at(4_000), &mut s, 0);
    assert_eq!(s.home, Some(2), "1.7B at 4 GB");
    let p = pick_home(&ladder(), EMBED, &at(7_987), &mut s, 100);
    assert_eq!(
        (p.home.as_deref(), p.why),
        (Some("Qwen3-1.7B-GGUF"), "dwell")
    );
    let p = pick_home(
        &ladder(),
        EMBED,
        &at(7_987),
        &mut s,
        100 + UPGRADE_DWELL_SECS - 1,
    );
    assert_eq!(p.why, "dwell");
    let p = pick_home(
        &ladder(),
        EMBED,
        &at(7_987),
        &mut s,
        100 + UPGRADE_DWELL_SECS,
    );
    assert_eq!(
        (p.home.as_deref(), p.why),
        (Some("Qwen3-4B-Instruct-2507-GGUF"), "step-up")
    );
}

#[test]
fn residency_trim_keeps_the_embedder_and_only_the_picked_home() {
    let set = crate::role_preload::preload_set(crate::role_preload::ROLE_MAP_JSON, "windows-small")
        .unwrap();
    let embed = "Qwen3-Embedding-0.6B-GGUF".to_string();
    assert!(set.models.contains(&embed));
    let t = trim_to(&set, Some("Qwen3-1.7B-GGUF"));
    assert_eq!(t.models, vec![embed.clone(), "Qwen3-1.7B-GGUF".to_string()]);
    assert_eq!(trim_to(&set, None).models, vec![embed]);
}

/// 2921-xsns: with the REAL costs, every windows-small chat model is a rung and
/// the NPU one comes first (operator 2026-12-17: NPU, then GPU).
#[test]
fn residency_windows_small_rungs_are_costed_and_npu_first() {
    let set = crate::role_preload::preload_set(crate::role_preload::ROLE_MAP_JSON, "windows-small")
        .unwrap();
    let dl: Vec<String> = [
        "Qwen3-1.7B-GGUF",
        "Qwen3-4B-Instruct-2507-GGUF",
        "qwen3-it-4b-FLM",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    let l = ladder_for(&set, &dl, catalog_size_mib);
    let ids: Vec<&str> = l.iter().map(|r| r.id.as_str()).collect();
    assert_eq!(
        ids,
        [
            "qwen3-it-4b-FLM",
            "Qwen3-4B-Instruct-2507-GGUF",
            "Qwen3-1.7B-GGUF"
        ]
    );
}

#[test]
fn residency_ladder_is_downloaded_ids_only_in_profile_order() {
    let set = crate::role_preload::preload_set(crate::role_preload::ROLE_MAP_JSON, "windows-small")
        .unwrap();
    let dl = vec![
        "Qwen3-1.7B-GGUF".to_string(),
        "Qwen3-4B-Instruct-2507-GGUF".to_string(),
    ];
    let l = ladder_for(&set, &dl, |_| Some(1));
    let ids: Vec<&str> = l.iter().map(|r| r.id.as_str()).collect();
    assert_eq!(
        ids,
        ["Qwen3-4B-Instruct-2507-GGUF", "Qwen3-1.7B-GGUF"],
        "nothing pulled; preference order kept"
    );
    assert!(
        ladder_for(&set, &dl, |_| None).is_empty(),
        "an uncosted id is not a rung"
    );
}

#[test]
fn residency_swap_in_counts_only_the_replaced_home_as_room() {
    let m = at(3_500);
    // A 2.5 GB swap-in does not fit 3.5 GB available on its own...
    assert!(!swap_fits(2_500, 0, &m));
    // ...but does when it replaces a resident 1.1 GB home.
    assert!(swap_fits(2_500, 1_100, &m));
}

#[test]
fn residency_step_down_unloads_only_profile_chat_models_other_than_the_pick() {
    let set = crate::role_preload::preload_set(crate::role_preload::ROLE_MAP_JSON, "windows-small")
        .unwrap();
    let resident: Vec<String> = [
        "Qwen3-Embedding-0.6B-GGUF",
        "Qwen3-4B-Instruct-2507-GGUF",
        "someone-elses-model",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    assert_eq!(
        to_unload(&set, &resident, Some("Qwen3-1.7B-GGUF")),
        ["Qwen3-4B-Instruct-2507-GGUF"]
    );
    assert!(
        to_unload(&set, &resident, Some("Qwen3-4B-Instruct-2507-GGUF")).is_empty(),
        "keep unloads nothing"
    );
}
