use super::*;
use serde_json::json;

fn span(model: &str, ts_ms: u64, queue_wait: u64, warm: bool) -> serde_json::Value {
    json!({ "kind": "router.decision", "outcome": "ok", "model": model,
            "ts_ms": ts_ms, "queue_wait": queue_wait, "warm": warm })
}

#[test]
fn an_idle_model_past_k_times_its_load_time_is_advised_when_room_is_needed() {
    let mut u = Usage::default();
    assert!(u.observe(&span("qwen3-4b", 1_000, 5, true)));
    // load_s 5 x k 20 = 100 s; 101 s idle.
    let a = u.unload_advice(102_000, 512, &[("qwen3-4b", Some(5.0))]);
    assert_eq!(
        a,
        vec![Advice::Unload {
            model: "qwen3-4b".into(),
            idle_s: 101.0,
            load_s: 5.0,
            k: 20.0,
            need_mib: 512
        }]
    );
}

#[test]
fn nothing_unloads_on_a_timer_alone() {
    let mut u = Usage::default();
    u.observe(&span("qwen3-4b", 1_000, 5, true));
    assert!(
        u.unload_advice(10_000_000, 0, &[("qwen3-4b", Some(5.0))])
            .is_empty()
    );
}

#[test]
fn a_model_idle_less_than_k_times_load_is_kept() {
    let mut u = Usage::default();
    u.observe(&span("qwen3-4b", 1_000, 5, true));
    assert!(
        u.unload_advice(100_000, 512, &[("qwen3-4b", Some(5.0))])
            .is_empty()
    );
}

#[test]
fn an_unmeasured_load_time_is_never_advised() {
    let mut u = Usage::default();
    u.observe(&span("qwen3-4b", 1_000, 5, true));
    assert!(
        u.unload_advice(10_000_000, 512, &[("qwen3-4b", None)])
            .is_empty()
    );
}

#[test]
fn longest_idle_is_advised_first() {
    let mut u = Usage::default();
    u.observe(&span("a", 50_000, 5, true));
    u.observe(&span("b", 1_000, 5, true));
    let a = u.unload_advice(1_000_000, 1, &[("a", Some(1.0)), ("b", Some(1.0))]);
    let names: Vec<_> = a
        .iter()
        .map(|x| match x {
            Advice::Unload { model, .. } => model.as_str(),
            _ => "",
        })
        .collect();
    assert_eq!(names, ["b", "a"]);
}

#[test]
fn cold_arrivals_over_the_slo_advise_a_prewarm_and_double_k() {
    let mut u = Usage::default();
    for i in 0..10 {
        u.observe(&span("emb", 1_000 + i, 300, i != 0));
    }
    let a = u.prewarm_advice("emb", 100.0).expect("advice");
    assert_eq!(
        a,
        Advice::Prewarm {
            model: "emb".into(),
            queue_p90_ms: 300.0,
            slo_ms: 100.0,
            cold: 1,
            k: 40.0
        }
    );
    assert_eq!(u.k("emb"), 40.0);
    // The same cold start is not counted twice.
    assert!(u.prewarm_advice("emb", 100.0).is_none());
}

#[test]
fn k_doubles_up_to_its_cap() {
    let mut u = Usage::default();
    for _ in 0..10 {
        u.observe(&span("emb", 1_000, 300, false));
        u.prewarm_advice("emb", 100.0);
    }
    assert_eq!(u.k("emb"), K_MAX);
}

#[test]
fn warm_arrivals_or_a_queue_within_the_slo_advise_nothing() {
    let mut u = Usage::default();
    u.observe(&span("warm", 1_000, 300, true));
    assert!(u.prewarm_advice("warm", 100.0).is_none());
    u.observe(&span("fast", 1_000, 50, false));
    assert!(u.prewarm_advice("fast", 100.0).is_none());
}

#[test]
fn only_served_named_spans_with_a_timestamp_count() {
    let mut u = Usage::default();
    assert!(!u.observe(
        &json!({ "kind": "router.decision", "outcome": "upstream_err", "model": "m", "ts_ms": 1 })
    ));
    assert!(
        !u.observe(
            &json!({ "kind": "router.decision", "outcome": "ok", "model": "-", "ts_ms": 1 })
        )
    );
    assert!(!u.observe(&json!({ "kind": "router.decision", "outcome": "ok", "model": "m" })));
    assert!(!u.observe(&json!({ "kind": "other", "outcome": "ok", "model": "m", "ts_ms": 1 })));
}

#[test]
fn the_queue_window_is_bounded() {
    let mut u = Usage::default();
    for _ in 0..WINDOW {
        u.observe(&span("m", 1, 1_000, false));
    }
    for _ in 0..WINDOW {
        u.observe(&span("m", 1, 10, false));
    }
    // The old slow samples left the window: p90 is 10, within a 100 ms SLO.
    assert!(u.prewarm_advice("m", 100.0).is_none());
}

#[test]
fn the_book_is_bounded_and_drops_the_model_reported_longest_ago() {
    let mut u = Usage::default();
    for i in 0..MODELS_KEPT as u64 + 1 {
        assert!(u.observe(&serde_json::json!({"kind": "router.decision",
            "outcome": "ok", "model": format!("m{i}"), "ts_ms": 1000 + i})));
    }
    assert_eq!(u.models.len(), MODELS_KEPT);
    assert!(!u.models.contains_key("m0"));
    assert!(u.models.contains_key(&format!("m{MODELS_KEPT}")));
}

#[test]
fn a_model_is_idle_from_the_end_of_its_last_turn() {
    let mut u = Usage::default();
    assert!(u.observe(
        &serde_json::json!({"kind": "router.decision", "outcome": "ok",
        "model": "m", "ts_ms": 100_000, "total": 400_000})
    ));
    let idle_at = |now_ms| u.unload_advice(now_ms, 1, &[("m", Some(5.0))]);
    assert!(idle_at(501_000).is_empty(), "it answered a second ago");
    assert_eq!(idle_at(700_000).len(), 1);
}
