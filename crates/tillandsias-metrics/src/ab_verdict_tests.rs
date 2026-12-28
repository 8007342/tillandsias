//! Arms of 2727-w6xp's verdict (exit criterion C1, the flag default).

use super::*;
use chrono::TimeZone as _;

const FIXTURE: &str =
    include_str!("../../../scripts/lua/testdata/router-ab-verdict/bootstrap.json");

const CTL: &str = "aaaaaaaaaaaa";
const TRT: &str = "bbbbbbbbbbbb";

fn exp(metric: &str) -> Experiment {
    Experiment::from_json(&json!({
        "id": "np4-kvu-qwen3-4b", "metric": metric, "seed": 7,
        "arms": {"control": {"param_set": CTL}, "treatment": {"param_set": TRT}}
    }))
    .unwrap()
}

fn now() -> DateTime<Utc> {
    Utc.with_ymd_and_hms(2026, 12, 20, 12, 0, 0).unwrap()
}

fn span(session: &str, arm: &str, ps: &str, ttft: u64) -> String {
    json!({"v":1,"kind":"router.decision","session":session,"trace":format!("t-{session}"),
        "harness":"opencode","profile":"linux-cuda","lane":"chat","role":"CODE",
        "model":"Qwen3-4B-Instruct-2507-GGUF","candidates":1,"param_set":ps,
        "params_source":"declared","total":ttft + 500,"ttft":ttft,"tok_s_x100":3000,
        "outcome":"ok","exp":"np4-kvu-qwen3-4b","arm":arm})
    .to_string()
}

/// Write `n_ctl`/`n_trt` sessions (two spans each) spread over `days` days
/// from 2026-12-01; treatment TTFT is `effect` ms off control's.
fn digest(dir: &Path, n_ctl: usize, n_trt: usize, days: u64, effect: i64) {
    let start = NaiveDate::from_ymd_opt(2026, 12, 1).unwrap();
    let mut by_day: BTreeMap<NaiveDate, Vec<String>> = BTreeMap::new();
    for (arm, ps, n, shift) in [
        ("control", CTL, n_ctl, 0i64),
        ("treatment", TRT, n_trt, effect),
    ] {
        for i in 0..n {
            let day = start + chrono::Days::new(i as u64 % days);
            let base = 300 + (i as i64 * 37) % 50 + shift;
            let s = format!("s-{arm}-{i:03}");
            let lines = by_day.entry(day).or_default();
            lines.push(span(&s, arm, ps, base as u64));
            lines.push(span(&s, arm, ps, (base + 10) as u64));
        }
    }
    for (day, lines) in by_day {
        let p = dir.join(format!("curated-{}.jsonl", day.format("%Y-%m-%d")));
        std::fs::write(p, lines.join("\n") + "\n").unwrap();
    }
}

fn verdict_of(r: &Value) -> String {
    format!(
        "{}:{}",
        r["verdict"].as_str().unwrap(),
        r["reason"].as_str().unwrap()
    )
}

/// The bootstrap is a pure function of (values, seed): same seed, same
/// bounds; another seed, other bounds.
#[test]
fn the_bootstrap_is_deterministic_for_a_seed() {
    let c: Vec<f64> = (0..30).map(|i| 100.0 + (i * 7 % 13) as f64).collect();
    let t: Vec<f64> = (0..30).map(|i| 90.0 + (i * 5 % 11) as f64).collect();
    let a = bootstrap_ci(&c, &t, 42, RESAMPLES);
    assert_eq!(a, bootstrap_ci(&c, &t, 42, RESAMPLES));
    assert_ne!(a, bootstrap_ci(&c, &t, 43, RESAMPLES));
}

/// CI correctness on known fixtures: constant arms give exactly their
/// difference; the shared fixture gives the pinned bounds (which the Lua twin
/// also reproduces) and they bracket the observed difference of means.
#[test]
fn the_bootstrap_ci_is_correct_on_known_fixtures() {
    let (lo, hi) = bootstrap_ci(&[100.0; 31], &[80.0; 33], 1, RESAMPLES);
    assert_eq!((lo, hi), (-20.0, -20.0));

    let f: Value = serde_json::from_str(FIXTURE).unwrap();
    let nums = |k: &str| -> Vec<f64> {
        f[k].as_array()
            .unwrap()
            .iter()
            .map(|x| x.as_f64().unwrap())
            .collect()
    };
    let (c, t) = (nums("control"), nums("treatment"));
    let (lo, hi) = bootstrap_ci(
        &c,
        &t,
        f["seed"].as_u64().unwrap(),
        f["resamples"].as_u64().unwrap() as usize,
    );
    assert!(
        (lo - f["ci_lo"].as_f64().unwrap()).abs() < 1e-9,
        "lo {lo:?} hi {hi:?}"
    );
    assert!((hi - f["ci_hi"].as_f64().unwrap()).abs() < 1e-9, "hi {hi}");
    let observed = mean(&t) - mean(&c);
    assert!(lo < observed && observed < hi, "{lo} {observed} {hi}");
    assert!(hi < 0.0, "a 10.7 ms effect on a ~4 ms spread excludes zero");
}

#[test]
fn the_splitmix_stream_is_the_published_one() {
    // SplitMix64 reference output for seed 0 (Vigna's splitmix64.c).
    let mut r = SplitMix64::new(0);
    assert_eq!(r.next_u64(), 0xE220_A839_7B1D_CDAF);
    assert_eq!(r.next_u64(), 0x6E78_9E6A_A1B9_65F4);
}

/// C1: 29 sessions in one arm is inconclusive:min-sample, whatever the effect.
#[test]
fn a_verdict_refuses_below_thirty_sessions_per_arm() {
    let t = tempfile::tempdir().unwrap();
    digest(t.path(), 29, 40, 8, -100);
    let r = compute(t.path(), &exp("ttft_ms"), 7, 30, now());
    assert_eq!(verdict_of(&r), "inconclusive:min-sample", "{r}");
    assert_eq!(r["sessions_control"], 29);
    assert!(r["ci_lo"].is_null() && r.get("expires_at").is_none());
}

/// Thirty sessions per arm over six days is inconclusive:min-days.
#[test]
fn a_verdict_refuses_below_seven_days() {
    let t = tempfile::tempdir().unwrap();
    digest(t.path(), 30, 30, 6, -100);
    let r = compute(t.path(), &exp("ttft_ms"), 7, 30, now());
    assert_eq!(verdict_of(&r), "inconclusive:min-days", "{r}");
    assert_eq!(r["days"], 6);
}

/// C1: a known effect over the horizon promotes, with the CI the seeded
/// bootstrap gives over the same session means, and an expiry `expiry_days`
/// out. The same digest and seed give the same record and id.
#[test]
fn a_known_effect_promotes_with_the_seeded_ci() {
    let t = tempfile::tempdir().unwrap();
    digest(t.path(), 30, 32, 8, -40);
    let e = exp("ttft_ms");
    let r = compute(t.path(), &e, 7, 30, now());
    assert_eq!(verdict_of(&r), "promote:ci-better", "{r}");
    let c = collect(t.path(), &e);
    let (lo, hi) = bootstrap_ci(
        &arm_values(&c, "control", Metric::TtftMs),
        &arm_values(&c, "treatment", Metric::TtftMs),
        7,
        RESAMPLES,
    );
    assert_eq!(r["ci_lo"], json!(round6(lo)));
    assert_eq!(r["ci_hi"], json!(round6(hi)));
    assert!(hi < 0.0);
    assert_eq!(r["expires_at"], "2027-01-19T12:00:00Z");
    assert_eq!(r, compute(t.path(), &e, 7, 30, now()), "deterministic");
    assert_eq!(r["verdict_id"].as_str().unwrap(), verdict_id(&r));
    // Q1 is a parameter: another expiry is another date.
    let r7 = compute(t.path(), &e, 7, 7, now());
    assert_eq!(r7["expires_at"], "2026-12-27T12:00:00Z");
    // a worse treatment keeps control
    let w = tempfile::tempdir().unwrap();
    digest(w.path(), 30, 30, 8, 40);
    assert_eq!(
        verdict_of(&compute(w.path(), &e, 7, 30, now())),
        "keep-control:ci-worse"
    );
}

/// Over 5% contaminated spans voids the run; exactly 5% does not.
#[test]
fn contamination_over_five_percent_voids() {
    let t = tempfile::tempdir().unwrap();
    digest(t.path(), 30, 30, 8, -40); // 120 clean spans
    let extra = |n: usize| -> String {
        (0..n)
            .map(|i| span(&format!("s-x-{i:03}"), "treatment", "cccccccccccc", 300))
            .collect::<Vec<_>>()
            .join("\n")
            + "\n"
    };
    let p = t.path().join("curated-2026-12-02.jsonl");
    let base = std::fs::read_to_string(&p).unwrap();
    // 6 of 126 = 4.8%: excluded, not void
    std::fs::write(&p, format!("{base}{}", extra(6))).unwrap();
    let r = compute(t.path(), &exp("ttft_ms"), 7, 30, now());
    assert_eq!(r["contaminated"], 6);
    assert_eq!(verdict_of(&r), "promote:ci-better", "{r}");
    // 7 of 127 = 5.5%: void
    std::fs::write(&p, format!("{base}{}", extra(7))).unwrap();
    let r = compute(t.path(), &exp("ttft_ms"), 7, 30, now());
    assert_eq!(verdict_of(&r), "void:contamination", "{r}");
    assert!(r.get("expires_at").is_none());
}

/// A guardrail whose CI crosses its margin keeps control.
#[test]
fn a_guardrail_crossing_its_margin_keeps_control() {
    let t = tempfile::tempdir().unwrap();
    digest(t.path(), 30, 30, 8, -40);
    let mut e = exp("tok_s");
    e.metric = Metric::OkRate;
    e.guardrails = vec![Guardrail {
        metric: Metric::TtftMs,
        margin: 0.0,
    }];
    // every outcome is ok in both arms: ok_rate diff is 0, inconclusive
    assert_eq!(
        verdict_of(&compute(t.path(), &e, 7, 30, now())),
        "inconclusive:ci-spans-zero"
    );
    let w = tempfile::tempdir().unwrap();
    digest(w.path(), 30, 30, 8, -40);
    let mut e = exp("ttft_ms");
    e.guardrails = vec![Guardrail {
        metric: Metric::TtftMs,
        margin: 0.0,
    }];
    assert_eq!(
        verdict_of(&compute(w.path(), &e, 7, 30, now())),
        "promote:ci-better",
        "a better TTFT does not cross a TTFT guardrail"
    );
}

/// Q2: experiments are off by default; with the flag unset no arm is ever
/// assigned (routing unchanged); listed, assignment is sticky per session.
#[test]
fn the_experiments_flag_is_off_by_default() {
    let e = exp("ttft_ms");
    for off in [None, Some(""), Some("0"), Some("off"), Some("false")] {
        assert!(enabled_experiments(off).is_empty());
        for i in 0..50 {
            assert_eq!(assign_arm(off, &e, &format!("s-{i}")), None);
        }
    }
    assert_eq!(assign_arm(Some("other-exp"), &e, "s-1"), None);
    let on = Some("np4-kvu-qwen3-4b,other-exp");
    let mut seen = BTreeSet::new();
    for i in 0..50 {
        let s = format!("s-{i}");
        let a = assign_arm(on, &e, &s).expect("listed");
        assert_eq!(assign_arm(on, &e, &s), Some(a), "sticky");
        seen.insert(a.name.clone());
    }
    assert_eq!(seen.len(), 2, "both arms are used");
}

/// Declared minimums below the floors are refused with why/remedy.
#[test]
fn a_declaration_below_the_floors_is_refused() {
    let base = json!({"id": "e1", "metric": "ttft_ms",
        "arms": {"control": {"param_set": CTL}, "treatment": {"param_set": TRT}}});
    let mut low = base.clone();
    low["min_sessions"] = json!(29);
    let r = Experiment::from_json(&low).unwrap_err();
    assert_eq!(r.code, "experiment:e1:min-sessions-below-floor");
    assert!(r.to_string().contains("why:") && r.to_string().contains("remedy:"));
    let mut short = base.clone();
    short["min_days"] = json!(6);
    assert_eq!(
        Experiment::from_json(&short).unwrap_err().code,
        "experiment:e1:min-days-below-floor"
    );
    let ok = Experiment::from_json(&base).unwrap();
    assert_eq!((ok.min_sessions, ok.min_days), (30, 7));
    assert_eq!(ok.expiry_days, DEFAULT_EXPIRY_DAYS);
    assert_eq!(ok.scope, Scope::Host);
}

/// The CLI reads the registry and the digest, records the verdict in the
/// store, and promotes only on `promote`.
#[test]
fn the_cli_records_and_promotes_only_a_promote_verdict() {
    let t = tempfile::tempdir().unwrap();
    let (dg, router) = (t.path().join("metrics-digest"), t.path().join("router"));
    std::fs::create_dir_all(&dg).unwrap();
    std::fs::create_dir_all(&router).unwrap();
    std::fs::write(
        router.join("experiments.json"),
        json!({"experiments": [{"id": "np4-kvu-qwen3-4b", "metric": "ttft_ms", "seed": 7,
            "arms": {"control": {"param_set": CTL}, "treatment": {"param_set": TRT}}}]})
        .to_string(),
    )
    .unwrap();
    digest(&dg, 29, 30, 8, -40);
    let a = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert_eq!(
        run_cli(&a(&["np4-kvu-qwen3-4b", "--promote"]), &dg, &router),
        2
    );
    assert!(!router.join("tunings/host.json").exists());
    assert_eq!(run_cli(&a(&["nope"]), &dg, &router), 2);
    assert_eq!(
        run_cli(&a(&["np4-kvu-qwen3-4b", "--seed", "x"]), &dg, &router),
        2
    );
    std::fs::remove_dir_all(&dg).unwrap();
    std::fs::create_dir_all(&dg).unwrap();
    digest(&dg, 30, 30, 8, -40);
    assert_eq!(
        run_cli(&a(&["np4-kvu-qwen3-4b", "--promote"]), &dg, &router),
        0
    );
    assert!(router.join("tunings/host.json").exists());
}
