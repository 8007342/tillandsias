//! The weekly rollup of the curated digest (A4, order 2699-thhe): the ONLY
//! curated-metrics artifact that may enter the repo, produced by an explicit
//! command (`tillandsias metrics-rollup <YYYY-Www>`), never by the socket.
//!
//! COUNTS ONLY. It reads the seven daily files of one ISO week, re-admits every
//! line through [`crate::curated::admit`] (a hand-edited digest cannot smuggle
//! text into the repo), and emits counts per kind, per profile, model, harness
//! and token source, an over-budget count, and a token-size histogram. No
//! session id, no per-event row, no raw value is carried over.
//!
//! VERDICTS (2727-w6xp, lane C): when given the router's verdict dir, the
//! rollup also carries the week's A/B verdicts, each reduced to the
//! [`VERDICT_ALLOWLIST`] fields (experiment id, outcome, counts, CI bounds,
//! seed), plus counts per verdict outcome. Nothing else of a record is copied.
//!
//! @trace order:2699-thhe, order:2727-w6xp

use std::collections::BTreeMap;
use std::path::Path;

use chrono::{Datelike as _, NaiveDate, Weekday};
use serde_json::{Value, json};

use crate::curated::admit;

/// Token-size buckets, upper bounds inclusive; the last bucket is open.
pub const TOKEN_BUCKETS: [u64; 4] = [2048, 4096, 8192, 16384];

/// Parse `YYYY-Www` (ISO week) into its Monday.
pub fn parse_week(s: &str) -> Option<NaiveDate> {
    let (y, w) = s.split_once("-W")?;
    let (y, w): (i32, u32) = (y.parse().ok()?, w.parse().ok()?);
    NaiveDate::from_isoywd_opt(y, w, Weekday::Mon)
}

fn bucket(tokens: u64) -> String {
    match TOKEN_BUCKETS.iter().find(|b| tokens <= **b) {
        Some(b) => format!("le_{b}"),
        None => format!("gt_{}", TOKEN_BUCKETS[TOKEN_BUCKETS.len() - 1]),
    }
}

/// The only fields of a verdict record the rollup carries: counts, bounds,
/// the seed and enums. No session id, no param text, no timestamps.
pub const VERDICT_ALLOWLIST: [&str; 13] = [
    "exp",
    "verdict",
    "reason",
    "metric",
    "seed",
    "resamples",
    "sessions_control",
    "sessions_treatment",
    "spans",
    "contaminated",
    "days",
    "ci_lo",
    "ci_hi",
];

/// The week's verdicts from `dir` (records whose `computed_at` falls in it).
fn verdicts(dir: &Path, monday: NaiveDate) -> (BTreeMap<String, u64>, Vec<Value>) {
    let end = monday + chrono::Days::new(7);
    let mut by = BTreeMap::new();
    let mut recs: Vec<Value> = Vec::new();
    let mut paths: Vec<_> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "json"))
        .collect();
    paths.sort();
    for p in paths {
        let Some(v) = std::fs::read_to_string(&p)
            .ok()
            .and_then(|b| serde_json::from_str::<Value>(&b).ok())
        else {
            continue;
        };
        let Some(day) = v
            .get("computed_at")
            .and_then(Value::as_str)
            .and_then(|t| chrono::DateTime::parse_from_rfc3339(t).ok())
            .map(|t| t.date_naive())
        else {
            continue;
        };
        if day < monday || day >= end {
            continue;
        }
        let mut kept = serde_json::Map::new();
        for f in VERDICT_ALLOWLIST {
            match v.get(f) {
                Some(x @ (Value::Number(_) | Value::Null)) => {
                    kept.insert(f.to_string(), x.clone());
                }
                Some(Value::String(s)) if crate::ab_verdict::is_token(s) => {
                    kept.insert(f.to_string(), Value::String(s.clone()));
                }
                _ => {}
            }
        }
        if let Some(Value::String(o)) = kept.get("verdict") {
            *by.entry(o.clone()).or_default() += 1;
        }
        recs.push(Value::Object(kept));
    }
    (by, recs)
}

/// Roll up the week starting `monday` from the digest dir.
pub fn rollup(dir: &Path, monday: NaiveDate) -> Value {
    rollup_with_verdicts(dir, None, monday)
}

/// [`rollup`], plus the week's A/B verdicts from `verdict_dir` when given.
pub fn rollup_with_verdicts(dir: &Path, verdict_dir: Option<&Path>, monday: NaiveDate) -> Value {
    let mut events = 0u64;
    let mut refused_lines = 0u64;
    let mut over = 0u64;
    let mut days_present = 0u64;
    let mut by: BTreeMap<&str, BTreeMap<String, u64>> = BTreeMap::new();
    // 3080-fcmw: (n, sum) of tok_s_x100 per model@ctx, and per model and op
    // (load, unload): (n, sum of dur_ms, failed).
    let mut tok: BTreeMap<String, (u64, u64)> = BTreeMap::new();
    let mut loads: BTreeMap<String, BTreeMap<&'static str, (u64, u64, u64)>> = BTreeMap::new();
    for name in [
        "kind",
        "profile",
        "model",
        "harness",
        "token_source",
        "tokens",
    ] {
        by.insert(name, BTreeMap::new());
    }
    for d in 0..7 {
        let day = monday + chrono::Days::new(d);
        let path = dir.join(format!("curated-{}.jsonl", day.format("%Y-%m-%d")));
        let Ok(body) = std::fs::read_to_string(&path) else {
            continue;
        };
        days_present += 1;
        for line in body.lines().filter(|l| !l.trim().is_empty()) {
            let Ok(ev) = admit(line) else {
                refused_lines += 1;
                continue;
            };
            events += 1;
            *by.get_mut("kind")
                .unwrap()
                .entry(ev.kind.clone())
                .or_default() += 1;
            for f in ["profile", "model", "harness", "token_source"] {
                if let Some(Value::String(s)) = ev.fields.get(f) {
                    *by.get_mut(f).unwrap().entry(s.clone()).or_default() += 1;
                }
            }
            if let Some(t) = ev.fields.get("tokens").and_then(Value::as_u64) {
                *by.get_mut("tokens").unwrap().entry(bucket(t)).or_default() += 1;
            }
            if ev.fields.get("over") == Some(&Value::Bool(true)) {
                over += 1;
            }
            let model = ev.fields.get("model").and_then(Value::as_str);
            if ev.kind == "router.decision"
                && let (Some(m), Some(c), Some(t)) = (
                    model,
                    ev.fields.get("ctx").and_then(Value::as_u64),
                    ev.fields.get("tok_s_x100").and_then(Value::as_u64),
                )
            {
                let e = tok.entry(format!("{m}@{c}")).or_default();
                *e = (e.0 + 1, e.1 + t);
            }
            let op = match ev.kind.as_str() {
                "arbiter.model.load" => Some("load"),
                "arbiter.model.unload" => Some("unload"),
                _ => None,
            };
            if let (Some(op), Some(m)) = (op, model) {
                let ms = ev.fields.get("dur_ms").and_then(Value::as_u64).unwrap_or(0);
                let bad = u64::from(ev.fields.get("outcome").and_then(Value::as_str) != Some("ok"));
                let e = loads
                    .entry(m.to_string())
                    .or_default()
                    .entry(op)
                    .or_default();
                *e = (e.0 + 1, e.1 + ms, e.2 + bad);
            }
        }
    }
    let iso = monday.iso_week();
    let mut out = json!({
        "v": 1,
        "week": format!("{}-W{:02}", iso.year(), iso.week()),
        "days_present": days_present,
        "events": events,
        "refused_lines": refused_lines,
        "over_budget": over,
        "by_kind": by["kind"],
        "by_profile": by["profile"],
        "by_model": by["model"],
        "by_harness": by["harness"],
        "by_token_source": by["token_source"],
        "tokens_histogram": by["tokens"],
    });
    out["tok_s_by_model_ctx"] = tok
        .into_iter()
        .map(|(k, (n, s))| (k, json!({ "n": n, "mean_x100": s / n.max(1) })))
        .collect::<serde_json::Map<_, _>>()
        .into();
    out["model_loads"] = loads
        .into_iter()
        .map(|(m, ops)| {
            let o = ops
                .into_iter()
                .map(|(op, (n, s, bad))| {
                    (
                        op.to_string(),
                        json!({ "n": n, "mean_ms": s / n.max(1), "failed": bad }),
                    )
                })
                .collect::<serde_json::Map<_, _>>();
            (m, Value::Object(o))
        })
        .collect::<serde_json::Map<_, _>>()
        .into();
    if let Some(vd) = verdict_dir {
        let (by_verdict, recs) = verdicts(vd, monday);
        out["by_verdict"] = json!(by_verdict);
        out["verdicts"] = Value::Array(recs);
    }
    out
}

/// `tillandsias metrics-rollup <YYYY-Www> [--out <path>]`, given the digest
/// dir. Prints the rollup (or writes it to --out) and a verdict line on
/// stderr. Returns the exit code.
pub fn run_cli(args: &[String], dir: &Path) -> i32 {
    run_cli_with(args, dir, None)
}

/// [`run_cli`] with the router's verdict dir (2727-w6xp).
pub fn run_cli_with(args: &[String], dir: &Path, verdict_dir: Option<&Path>) -> i32 {
    let usage = "usage: tillandsias metrics-rollup <YYYY-Www> [--out <path>]";
    let (mut week, mut out) = (None, None);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--out" => out = it.next().cloned(),
            w if week.is_none() && !w.starts_with('-') => week = Some(w.to_string()),
            other => {
                eprintln!("refused:metrics-rollup:usage:{other}\n{usage}");
                return 2;
            }
        }
    }
    let Some(monday) = week.as_deref().and_then(parse_week) else {
        eprintln!("refused:metrics-rollup:week\n{usage}");
        return 2;
    };
    let r = rollup_with_verdicts(dir, verdict_dir, monday);
    let text = serde_json::to_string_pretty(&r).unwrap_or_default() + "\n";
    match out {
        Some(p) => {
            if let Err(e) = std::fs::write(&p, &text) {
                eprintln!("could-not-run:metrics-rollup:write:{}", e.kind());
                return 3;
            }
        }
        None => print!("{text}"),
    }
    eprintln!(
        "ok:metrics-rollup:{}:events={}:refused_lines={}",
        r["week"].as_str().unwrap_or("?"),
        r["events"],
        r["refused_lines"]
    );
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ev(profile: &str, model: &str, tokens: u64, over: bool, session: &str) -> String {
        json!({"v":1,"kind":"ctx.first_turn","session":session,"harness":"opencode","profile":profile,
            "model":model,"tokens":tokens,"token_source":"est-chars/3","chars":tokens*3,
            "schema_chars":10,"over":over})
        .to_string()
    }

    #[test]
    fn a_week_rolls_up_to_counts_with_no_ids_and_no_text() {
        let t = tempfile::tempdir().unwrap();
        let monday = parse_week("2026-W50").unwrap();
        assert_eq!(monday, NaiveDate::from_ymd_opt(2026, 12, 7).unwrap());
        let tue = t.path().join("curated-2026-12-08.jsonl");
        let sun = t.path().join("curated-2026-12-13.jsonl");
        let next_mon = t.path().join("curated-2026-12-14.jsonl");
        // a hand-edited line with text must be counted as refused, not rolled up
        let smuggled = r#"{"v":1,"kind":"ctx.first_turn","prompt":"SECRET-TEXT"}"#;
        std::fs::write(
            &tue,
            format!(
                "{}\n{}\n{smuggled}\n",
                ev("linux-npu", "Qwen3-4B", 3000, false, "s-aaa111"),
                ev("linux-npu", "Qwen3-4B", 9000, true, "s-bbb222")
            ),
        )
        .unwrap();
        std::fs::write(
            &sun,
            format!("{}\n", ev("linux-cpu", "Phi-4", 100, false, "s-ccc333")),
        )
        .unwrap();
        std::fs::write(
            &next_mon,
            format!("{}\n", ev("linux-cpu", "Phi-4", 100, false, "s-ddd444")),
        )
        .unwrap();

        let r = rollup(t.path(), monday);
        assert_eq!(r["week"], "2026-W50");
        assert_eq!(r["days_present"], 2);
        assert_eq!(r["events"], 3, "next week's Monday is not this week");
        assert_eq!(r["refused_lines"], 1);
        assert_eq!(r["over_budget"], 1);
        assert_eq!(r["by_profile"]["linux-npu"], 2);
        assert_eq!(r["by_model"]["Phi-4"], 1);
        assert_eq!(r["tokens_histogram"]["le_2048"], 1);
        assert_eq!(r["tokens_histogram"]["le_4096"], 1);
        assert_eq!(r["tokens_histogram"]["le_16384"], 1);
        let text = r.to_string();
        for leaked in ["SECRET", "s-aaa111", "s-bbb222", "s-ccc333", "session"] {
            assert!(!text.contains(leaked), "{leaked} in {text}");
        }
    }

    /// C3 (2727-w6xp): verdicts enter the rollup as allowlisted counts and
    /// CI bounds only; a record's other fields (session ids, text, param
    /// sets, timestamps) never do, and a verdict from another week is left out.
    #[test]
    fn verdicts_roll_up_counts_only() {
        let t = tempfile::tempdir().unwrap();
        let vd = t.path().join("verdicts");
        std::fs::create_dir_all(&vd).unwrap();
        let rec = |id: &str, at: &str, verdict: &str| {
            json!({"v":1,"kind":"router.verdict","exp":"np4-kvu-qwen3-4b","verdict":verdict,
                "reason":"ci-better","metric":"tok_s","seed":7,"resamples":10000,
                "sessions_control":31,"sessions_treatment":33,"spans":400,"contaminated":3,
                "days":8,"ci_lo":1.25,"ci_hi":3.5,"computed_at":at,"verdict_id":id,
                "control_param_set":"aaaaaaaaaaaa","treatment_param_set":"bbbbbbbbbbbb",
                "session":"s-secret1","note":"the model said SECRET-TEXT"})
        };
        for (id, at, v) in [
            ("111111111111", "2026-12-08T10:00:00Z", "promote"),
            ("222222222222", "2026-12-09T10:00:00Z", "inconclusive"),
            ("333333333333", "2026-12-15T10:00:00Z", "promote"),
        ] {
            std::fs::write(vd.join(format!("{id}.json")), rec(id, at, v).to_string()).unwrap();
        }
        let r = rollup_with_verdicts(t.path(), Some(&vd), parse_week("2026-W50").unwrap());
        assert_eq!(r["by_verdict"]["promote"], 1, "{r}");
        assert_eq!(r["by_verdict"]["inconclusive"], 1);
        let recs = r["verdicts"].as_array().unwrap();
        assert_eq!(recs.len(), 2);
        for v in recs {
            for k in v.as_object().unwrap().keys() {
                assert!(
                    VERDICT_ALLOWLIST.contains(&k.as_str()),
                    "{k} left the allowlist"
                );
            }
            assert_eq!(v["ci_lo"], 1.25);
        }
        let text = r.to_string();
        for leaked in [
            "SECRET",
            "s-secret1",
            "\"session\"",
            "aaaaaaaaaaaa",
            "verdict_id",
            "computed_at",
        ] {
            assert!(!text.contains(leaked), "{leaked} in {text}");
        }
        assert!(
            rollup(t.path(), parse_week("2026-W50").unwrap())
                .get("verdicts")
                .is_none()
        );
    }

    #[test]
    fn week_parsing_and_usage_refuse_bad_input() {
        assert!(
            parse_week("2026-W53").is_some()
                == NaiveDate::from_isoywd_opt(2026, 53, Weekday::Mon).is_some()
        );
        assert_eq!(parse_week("2026-50"), None);
        assert_eq!(parse_week("2026-W60"), None);
        let t = tempfile::tempdir().unwrap();
        assert_eq!(run_cli(&["nope".into()], t.path()), 2);
        assert_eq!(run_cli(&["2026-W50".into(), "--bogus".into()], t.path()), 2);
        let out = t.path().join("rollup.json");
        assert_eq!(
            run_cli(
                &["2026-W50".into(), "--out".into(), out.display().to_string()],
                t.path()
            ),
            0
        );
        let v: Value = serde_json::from_str(&std::fs::read_to_string(out).unwrap()).unwrap();
        assert_eq!(v["events"], 0);
    }

    /// 3080-fcmw (task 2.4): throughput is kept per model AND context, so one
    /// model at 8192 and at 32768 stays two rows; loads and unloads count by
    /// model with their mean duration.
    #[test]
    fn throughput_rolls_up_by_model_and_ctx_and_loads_by_model() {
        let t = tempfile::tempdir().unwrap();
        let monday = NaiveDate::from_ymd_opt(2026, 12, 21).unwrap();
        let dec = |ctx: u64, tok: u64| {
            json!({"v":1,"kind":"router.decision","session":"s-1","trace":"t-1","harness":"opencode",
                "profile":"linux","lane":"chat","role":"CODE","model":"Qwen3-4B","candidates":1,
                "param_set":"p","params_source":"declared","total":900,"outcome":"ok","ctx":ctx,"tok_s_x100":tok})
            .to_string()
        };
        let load = |ms: u64| {
            json!({"v":1,"kind":"arbiter.model.load","who":"preload","model":"Qwen3-4B","ctx_size":8192,
                "dur_ms":ms,"outcome":"ok"})
            .to_string()
        };
        let unload = json!({"v":1,"kind":"arbiter.model.unload","who":"warmth","model":"Qwen3-4B",
            "dur_ms":40,"outcome":"error","reason":"http-409"})
        .to_string();
        std::fs::write(
            t.path().join("curated-2026-12-22.jsonl"),
            [
                dec(8192, 4000),
                dec(8192, 2000),
                dec(32768, 1000),
                load(3000),
                load(5000),
                unload,
            ]
            .join("\n")
                + "\n",
        )
        .unwrap();
        let r = rollup(t.path(), monday);
        let tk = &r["tok_s_by_model_ctx"];
        assert_eq!(tk["Qwen3-4B@8192"]["n"], 2, "{r}");
        assert_eq!(tk["Qwen3-4B@8192"]["mean_x100"], 3000);
        assert_eq!(tk["Qwen3-4B@32768"]["n"], 1);
        assert_eq!(tk["Qwen3-4B@32768"]["mean_x100"], 1000);
        let ld = &r["model_loads"]["Qwen3-4B"];
        assert_eq!(ld["load"]["n"], 2);
        assert_eq!(ld["load"]["mean_ms"], 4000);
        assert_eq!(ld["unload"]["n"], 1);
        assert_eq!(ld["unload"]["failed"], 1);
    }
}
