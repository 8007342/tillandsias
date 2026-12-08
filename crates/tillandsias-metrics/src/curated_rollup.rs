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
//! @trace order:2699-thhe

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

/// Roll up the week starting `monday` from the digest dir.
pub fn rollup(dir: &Path, monday: NaiveDate) -> Value {
    let mut events = 0u64;
    let mut refused_lines = 0u64;
    let mut over = 0u64;
    let mut days_present = 0u64;
    let mut by: BTreeMap<&str, BTreeMap<String, u64>> = BTreeMap::new();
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
        }
    }
    let iso = monday.iso_week();
    json!({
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
    })
}

/// `tillandsias metrics-rollup <YYYY-Www> [--out <path>]`, given the digest
/// dir. Prints the rollup (or writes it to --out) and a verdict line on
/// stderr. Returns the exit code.
pub fn run_cli(args: &[String], dir: &Path) -> i32 {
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
    let r = rollup(dir, monday);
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
}
