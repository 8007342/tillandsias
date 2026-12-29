//! A/B verdicts for the router (2727-w6xp, lane C of openspec change
//! router-adaptive-runtime-and-ab-testing, tasks C.2/C.3, exit criterion C1).
//!
//! `tillandsias metrics-verdict <exp>` reads ONLY the tray's local curated
//! digest (`<state>/metrics-digest/curated-*.jsonl`), re-admits every line
//! through [`crate::curated::admit`], and keeps the `router.decision` spans
//! (2722-eyvg) whose `exp` is the experiment. No network, no repo write.
//!
//! Rules, in the order they decide:
//! 1. CONTAMINATION. A span whose `param_set` (or declared `model_digest`)
//!    differs from its arm's pin, or whose arm is not one of the experiment's,
//!    is contaminated and excluded. Over [`CONTAMINATION_MAX`] of the
//!    experiment's spans contaminated voids the run (`void:contamination`).
//! 2. MINIMUM SAMPLE. Unit of randomisation = the session; each session is
//!    reduced to one session-level metric value. Fewer than the declared
//!    sessions per arm (never below [`MIN_SESSIONS_FLOOR`]) is
//!    `inconclusive:min-sample`; spans spanning fewer than the declared days
//!    (never below [`MIN_DAYS_FLOOR`]) is `inconclusive:min-days`.
//! 3. STATISTIC. Difference of arm means (treatment - control) of the session
//!    metric, a [`RESAMPLES`]-resample percentile bootstrap 95% CI from a
//!    SplitMix64 stream seeded by the recorded seed, so the same digest and
//!    seed give the same bounds. `promote` only when the CI excludes 0 in the
//!    good direction and no guardrail CI crosses its margin; `keep-control`
//!    when it excludes 0 in the bad direction; else `inconclusive`.
//!
//! The verdict record is counts, bounds, seed and digests only; its
//! `verdict_id` is the first 12 hex of sha256 over its canonical form, so a
//! hand-edited record no longer matches its id. Only a `promote` record
//! carries `expires_at` (default [`DEFAULT_EXPIRY_DAYS`], configurable:
//! pending operator Q1).
//!
//! Experiments run only when listed in [`EXPERIMENTS_FLAG`]; unset, no arm is
//! assigned and routing is unchanged (operator Q2 does not arise).
//!
//! @trace order:2727-w6xp, order:2722-eyvg, order:2699-thhe

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use chrono::{DateTime, NaiveDate, Utc};
use serde_json::{Map, Value, json};
use sha2::{Digest as _, Sha256};

use crate::curated::admit;

/// Sessions per arm below which no verdict is given, whatever is declared.
pub const MIN_SESSIONS_FLOOR: usize = 30;
/// Days the spans must cover, whatever is declared.
pub const MIN_DAYS_FLOOR: i64 = 7;
/// Bootstrap resamples.
pub const RESAMPLES: usize = 10_000;
/// Contaminated share of spans above which the run is void.
pub const CONTAMINATION_MAX: f64 = 0.05;
/// Days a promoted tuning lives before it must be re-tested. PROVISIONAL:
/// operator Q1 (30 days then re-test, or indefinite) is open; configurable
/// per experiment (`expiry_days`) and per call (`--expiry-days`).
pub const DEFAULT_EXPIRY_DAYS: i64 = 30;
/// The host flag listing the experiment ids that may run. Unset: none.
pub const EXPERIMENTS_FLAG: &str = "TILLANDSIAS_ROUTER_EXPERIMENTS";

/// A refusal with its why and remedy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refusal {
    pub code: String,
    pub why: String,
    pub remedy: String,
}

impl Refusal {
    pub fn new(code: impl Into<String>, why: impl Into<String>, remedy: impl Into<String>) -> Self {
        Refusal {
            code: code.into(),
            why: why.into(),
            remedy: remedy.into(),
        }
    }
}

impl std::fmt::Display for Refusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "refused:{}\n  why: {}\n  remedy: {}",
            self.code, self.why, self.remedy
        )
    }
}

/// The session-level metric an experiment is judged on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Metric {
    /// mean time to first token of the session's ok turns (ms); lower is better
    TtftMs,
    /// mean tok/s of the session's ok turns; higher is better
    TokS,
    /// share of the session's turns with outcome ok; higher is better
    OkRate,
}

impl Metric {
    pub fn parse(s: &str) -> Option<Metric> {
        match s {
            "ttft_ms" => Some(Metric::TtftMs),
            "tok_s" => Some(Metric::TokS),
            "ok_rate" => Some(Metric::OkRate),
            _ => None,
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            Metric::TtftMs => "ttft_ms",
            Metric::TokS => "tok_s",
            Metric::OkRate => "ok_rate",
        }
    }
    pub fn lower_is_better(self) -> bool {
        matches!(self, Metric::TtftMs)
    }
}

/// One pinned arm.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Arm {
    pub name: String,
    pub param_set: String,
    pub model_digest: Option<String>,
}

/// A guardrail: the treatment may not worsen `metric` by more than `margin`.
#[derive(Debug, Clone, PartialEq)]
pub struct Guardrail {
    pub metric: Metric,
    pub margin: f64,
}

/// Where a promoted tuning is written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Scope {
    Host,
    Project(String),
}

/// A declared experiment (an entry of `<state>/router/experiments.json`).
#[derive(Debug, Clone, PartialEq)]
pub struct Experiment {
    pub id: String,
    pub scope: Scope,
    pub metric: Metric,
    pub control: Arm,
    pub treatment: Arm,
    pub min_sessions: usize,
    pub min_days: i64,
    pub seed: u64,
    pub expiry_days: i64,
    pub guardrails: Vec<Guardrail>,
}

/// `[A-Za-z0-9._-]{1,64}`: ids that may name a file or a span field.
pub fn is_token(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

fn bad(id: &str, what: &str) -> Refusal {
    Refusal::new(
        format!("experiment:{id}:{what}"),
        format!("the experiment declaration's `{what}` is missing or malformed"),
        "fix the entry in <state>/router/experiments.json (see ab_verdict.rs for the fields) and re-run",
    )
}

fn arm(id: &str, v: Option<&Value>, name: &str) -> Result<Arm, Refusal> {
    let v = v.ok_or_else(|| bad(id, name))?;
    let ps = v
        .get("param_set")
        .and_then(Value::as_str)
        .filter(|s| is_token(s))
        .ok_or_else(|| bad(id, &format!("{name}.param_set")))?;
    Ok(Arm {
        name: name.to_string(),
        param_set: ps.to_string(),
        model_digest: v
            .get("model_digest")
            .and_then(Value::as_str)
            .map(str::to_string),
    })
}

impl Experiment {
    /// Parse one declaration. Declared minimums below the floors are refused,
    /// not silently raised: the coordinator must see what it declared.
    pub fn from_json(v: &Value) -> Result<Experiment, Refusal> {
        let id = v
            .get("id")
            .and_then(Value::as_str)
            .filter(|s| is_token(s))
            .ok_or_else(|| bad("?", "id"))?
            .to_string();
        let metric = v
            .get("metric")
            .and_then(Value::as_str)
            .and_then(Metric::parse)
            .ok_or_else(|| bad(&id, "metric"))?;
        let scope = match (
            v.get("scope").and_then(Value::as_str),
            v.get("project").and_then(Value::as_str),
        ) {
            (Some("host") | None, None) => Scope::Host,
            (Some("project"), Some(p)) if is_token(p) => Scope::Project(p.to_string()),
            _ => return Err(bad(&id, "scope")),
        };
        let min_sessions = v
            .get("min_sessions")
            .and_then(Value::as_u64)
            .map_or(MIN_SESSIONS_FLOOR, |n| n as usize);
        if min_sessions < MIN_SESSIONS_FLOOR {
            return Err(Refusal::new(
                format!("experiment:{id}:min-sessions-below-floor"),
                format!(
                    "min_sessions {min_sessions} is below the floor of {MIN_SESSIONS_FLOOR} sessions per arm"
                ),
                format!(
                    "declare min_sessions >= {MIN_SESSIONS_FLOOR}; a slow verdict is accepted, a false one is not"
                ),
            ));
        }
        let min_days = v
            .get("min_days")
            .and_then(Value::as_i64)
            .unwrap_or(MIN_DAYS_FLOOR);
        if min_days < MIN_DAYS_FLOOR {
            return Err(Refusal::new(
                format!("experiment:{id}:min-days-below-floor"),
                format!("min_days {min_days} is below the floor of {MIN_DAYS_FLOOR} days"),
                format!("declare min_days >= {MIN_DAYS_FLOOR}"),
            ));
        }
        let expiry_days = v
            .get("expiry_days")
            .and_then(Value::as_i64)
            .unwrap_or(DEFAULT_EXPIRY_DAYS);
        if expiry_days < 1 {
            return Err(bad(&id, "expiry_days"));
        }
        let mut guardrails = Vec::new();
        for g in v
            .get("guardrails")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            let metric = g
                .get("metric")
                .and_then(Value::as_str)
                .and_then(Metric::parse)
                .ok_or_else(|| bad(&id, "guardrails.metric"))?;
            let margin = g
                .get("margin")
                .and_then(Value::as_f64)
                .filter(|m| *m >= 0.0)
                .ok_or_else(|| bad(&id, "guardrails.margin"))?;
            guardrails.push(Guardrail { metric, margin });
        }
        let arms = v.get("arms");
        Ok(Experiment {
            control: arm(&id, arms.and_then(|a| a.get("control")), "control")?,
            treatment: arm(&id, arms.and_then(|a| a.get("treatment")), "treatment")?,
            seed: v.get("seed").and_then(Value::as_u64).unwrap_or(0),
            id,
            scope,
            metric,
            min_sessions,
            min_days,
            expiry_days,
            guardrails,
        })
    }

    fn arm(&self, name: &str) -> Option<&Arm> {
        [&self.control, &self.treatment]
            .into_iter()
            .find(|a| a.name == name)
    }
}

/// Read the registry (`{"experiments": [...]}`) and find `id`.
pub fn find_experiment(registry: &Path, id: &str) -> Result<Experiment, Refusal> {
    let body = std::fs::read_to_string(registry).map_err(|e| {
        Refusal::new(
            format!("metrics-verdict:registry:{}", e.kind()),
            format!(
                "the experiment registry {} could not be read",
                registry.display()
            ),
            "the coordinator registers experiments there; create it or check the state dir",
        )
    })?;
    let v: Value = serde_json::from_str(&body).map_err(|_| {
        Refusal::new(
            "metrics-verdict:registry:malformed",
            format!("{} is not JSON", registry.display()),
            "restore the registry from the coordinator's copy",
        )
    })?;
    for e in v
        .get("experiments")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        if e.get("id").and_then(Value::as_str) == Some(id) {
            return Experiment::from_json(e);
        }
    }
    Err(Refusal::new(
        format!("metrics-verdict:unknown-experiment:{id}"),
        format!("no experiment `{id}` is declared in {}", registry.display()),
        "name a declared experiment id, or have the coordinator register it",
    ))
}

/// The experiment ids the host flag enables. Unset, empty, `0`, `off`,
/// `false` or `no`: none (the default).
pub fn enabled_experiments(flag: Option<&str>) -> BTreeSet<String> {
    let raw = flag.unwrap_or("").trim();
    if matches!(raw, "" | "0" | "off" | "false" | "no") {
        return BTreeSet::new();
    }
    raw.split([',', ' '])
        .map(str::trim)
        .filter(|s| is_token(s))
        .map(str::to_string)
        .collect()
}

/// The arm a session runs under, sticky: sha256(session \n exp) mod 2.
/// `None` when the flag does not list the experiment: no arm is assigned and
/// the router routes as it would without experiments.
pub fn assign_arm<'e>(flag: Option<&str>, exp: &'e Experiment, session: &str) -> Option<&'e Arm> {
    if !enabled_experiments(flag).contains(&exp.id) {
        return None;
    }
    let h = Sha256::digest(format!("{session}\n{}", exp.id).as_bytes());
    let n = u64::from_be_bytes(h[..8].try_into().expect("8 bytes"));
    Some(if n % 2 == 0 {
        &exp.control
    } else {
        &exp.treatment
    })
}

/// SplitMix64: the seeded stream of the bootstrap. The Lua twin in
/// scripts/lua/test-router-ab-verdict.lua draws the same numbers.
#[derive(Debug, Clone)]
pub struct SplitMix64(u64);

impl SplitMix64 {
    pub fn new(seed: u64) -> Self {
        SplitMix64(seed)
    }
    pub fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    /// An index below `n` (`n > 0`).
    pub fn below(&mut self, n: usize) -> usize {
        ((self.next_u64() >> 11) % n as u64) as usize
    }
}

fn mean(xs: &[f64]) -> f64 {
    let mut s = 0.0;
    for x in xs {
        s += x;
    }
    s / xs.len() as f64
}

/// Percentile bootstrap 95% CI of mean(treatment) - mean(control). Each
/// resample draws `control.len()` control values then `treatment.len()`
/// treatment values with replacement. Bounds are the sorted diffs at
/// indices floor(0.025 R) and ceil(0.975 R) - 1.
pub fn bootstrap_ci(control: &[f64], treatment: &[f64], seed: u64, resamples: usize) -> (f64, f64) {
    assert!(!control.is_empty() && !treatment.is_empty() && resamples > 0);
    let mut rng = SplitMix64::new(seed);
    let mut diffs = Vec::with_capacity(resamples);
    let mut buf_c = vec![0.0; control.len()];
    let mut buf_t = vec![0.0; treatment.len()];
    for _ in 0..resamples {
        for x in buf_c.iter_mut() {
            *x = control[rng.below(control.len())];
        }
        for x in buf_t.iter_mut() {
            *x = treatment[rng.below(treatment.len())];
        }
        diffs.push(mean(&buf_t) - mean(&buf_c));
    }
    diffs.sort_by(f64::total_cmp);
    let lo = (resamples * 25) / 1000;
    let hi = (resamples * 975).div_ceil(1000) - 1;
    (diffs[lo], diffs[hi])
}

/// One admitted span, as the verdict needs it.
#[derive(Debug, Clone)]
struct Obs {
    ok: bool,
    ttft: Option<u64>,
    tok_s_x100: Option<u64>,
}

fn session_metric(metric: Metric, obs: &[Obs]) -> Option<f64> {
    let ok: Vec<&Obs> = obs.iter().filter(|o| o.ok).collect();
    let vals: Vec<f64> = match metric {
        Metric::OkRate => {
            return (!obs.is_empty()).then(|| ok.len() as f64 / obs.len() as f64);
        }
        Metric::TtftMs => ok.iter().filter_map(|o| o.ttft).map(|t| t as f64).collect(),
        Metric::TokS => ok
            .iter()
            .filter_map(|o| o.tok_s_x100)
            .map(|t| t as f64 / 100.0)
            .collect(),
    };
    (!vals.is_empty()).then(|| mean(&vals))
}

/// The experiment's spans in the digest dir, contamination counted.
#[derive(Debug, Default)]
struct Collected {
    arms: BTreeMap<String, BTreeMap<String, Vec<Obs>>>,
    spans: u64,
    contaminated: u64,
    first: Option<NaiveDate>,
    last: Option<NaiveDate>,
}

fn collect(dir: &Path, exp: &Experiment) -> Collected {
    let mut c = Collected::default();
    let mut files: Vec<(NaiveDate, std::path::PathBuf)> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().to_string();
            let day = name
                .strip_prefix("curated-")?
                .strip_suffix(".jsonl")?
                .to_string();
            Some((NaiveDate::parse_from_str(&day, "%Y-%m-%d").ok()?, e.path()))
        })
        .collect();
    files.sort();
    for (day, path) in files {
        let Ok(body) = std::fs::read_to_string(&path) else {
            continue;
        };
        for line in body.lines().filter(|l| !l.trim().is_empty()) {
            let Ok(ev) = admit(line) else { continue };
            let f = &ev.fields;
            if ev.kind != "router.decision"
                || f.get("exp").and_then(Value::as_str) != Some(exp.id.as_str())
            {
                continue;
            }
            c.spans += 1;
            let arm_name = f.get("arm").and_then(Value::as_str).unwrap_or("-");
            let pinned = exp.arm(arm_name).is_some_and(|a| {
                f.get("param_set").and_then(Value::as_str) == Some(a.param_set.as_str())
                    && a.model_digest
                        .as_deref()
                        .is_none_or(|d| f.get("model_digest").and_then(Value::as_str) == Some(d))
            });
            if !pinned {
                c.contaminated += 1;
                continue;
            }
            c.first = Some(c.first.map_or(day, |d| d.min(day)));
            c.last = Some(c.last.map_or(day, |d| d.max(day)));
            let session = f
                .get("session")
                .and_then(Value::as_str)
                .unwrap_or("-")
                .to_string();
            c.arms
                .entry(arm_name.to_string())
                .or_default()
                .entry(session)
                .or_default()
                .push(Obs {
                    ok: f.get("outcome").and_then(Value::as_str) == Some("ok"),
                    ttft: f.get("ttft").and_then(Value::as_u64),
                    tok_s_x100: f.get("tok_s_x100").and_then(Value::as_u64),
                });
        }
    }
    c
}

fn arm_values(c: &Collected, arm: &str, metric: Metric) -> Vec<f64> {
    c.arms
        .get(arm)
        .into_iter()
        .flat_map(|s| s.values())
        .filter_map(|obs| session_metric(metric, obs))
        .collect()
}

/// Sorted-key JSON, the form a verdict id is computed over.
pub fn canonical_json(v: &Value) -> String {
    match v {
        Value::Object(m) => {
            let sorted: BTreeMap<&String, &Value> = m.iter().collect();
            let body: Vec<String> = sorted
                .iter()
                .map(|(k, v)| format!("{}:{}", Value::String((*k).clone()), canonical_json(v)))
                .collect();
            format!("{{{}}}", body.join(","))
        }
        Value::Array(a) => format!(
            "[{}]",
            a.iter().map(canonical_json).collect::<Vec<_>>().join(",")
        ),
        other => other.to_string(),
    }
}

/// The 12-hex id of a verdict record (its `verdict_id` field excluded).
pub fn verdict_id(record: &Value) -> String {
    let mut m = record.as_object().cloned().unwrap_or_default();
    m.remove("verdict_id");
    let d = Sha256::digest(canonical_json(&Value::Object(m)).as_bytes());
    d.iter().map(|b| format!("{b:02x}")).collect::<String>()[..12].to_string()
}

fn round6(x: f64) -> f64 {
    (x * 1e6).round() / 1e6
}

/// Compute the verdict for `exp` over the digest dir at `now`.
pub fn compute(
    dir: &Path,
    exp: &Experiment,
    seed: u64,
    expiry_days: i64,
    now: DateTime<Utc>,
) -> Value {
    let c = collect(dir, exp);
    let ctl = arm_values(&c, &exp.control.name, exp.metric);
    let trt = arm_values(&c, &exp.treatment.name, exp.metric);
    let days = match (c.first, c.last) {
        (Some(a), Some(b)) => (b - a).num_days() + 1,
        _ => 0,
    };
    let mut rec = Map::new();
    rec.insert("v".into(), json!(1));
    rec.insert("kind".into(), json!("router.verdict"));
    rec.insert("exp".into(), json!(exp.id));
    rec.insert("metric".into(), json!(exp.metric.name()));
    rec.insert("seed".into(), json!(seed));
    rec.insert("resamples".into(), json!(RESAMPLES));
    rec.insert("sessions_control".into(), json!(ctl.len()));
    rec.insert("sessions_treatment".into(), json!(trt.len()));
    rec.insert("spans".into(), json!(c.spans));
    rec.insert("contaminated".into(), json!(c.contaminated));
    rec.insert("days".into(), json!(days));
    rec.insert("control_param_set".into(), json!(exp.control.param_set));
    rec.insert("treatment_param_set".into(), json!(exp.treatment.param_set));
    match &exp.scope {
        Scope::Host => {
            rec.insert("scope".into(), json!("host"));
        }
        Scope::Project(p) => {
            rec.insert("scope".into(), json!("project"));
            rec.insert("project".into(), json!(p));
        }
    }
    rec.insert(
        "computed_at".into(),
        json!(now.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)),
    );
    let (verdict, reason, ci) = decide(exp, &c, &ctl, &trt, days, seed);
    rec.insert("verdict".into(), json!(verdict));
    rec.insert("reason".into(), json!(reason));
    let (lo, hi) = ci.map_or((Value::Null, Value::Null), |(l, h)| {
        (json!(round6(l)), json!(round6(h)))
    });
    rec.insert("ci_lo".into(), lo);
    rec.insert("ci_hi".into(), hi);
    if verdict == "promote" {
        let exp_at = now + chrono::Duration::days(expiry_days);
        rec.insert(
            "expires_at".into(),
            json!(exp_at.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)),
        );
    }
    let mut v = Value::Object(rec);
    let id = verdict_id(&v);
    v["verdict_id"] = json!(id);
    v
}

fn decide(
    exp: &Experiment,
    c: &Collected,
    ctl: &[f64],
    trt: &[f64],
    days: i64,
    seed: u64,
) -> (&'static str, String, Option<(f64, f64)>) {
    if c.spans > 0 && (c.contaminated as f64) / (c.spans as f64) > CONTAMINATION_MAX {
        return ("void", "contamination".into(), None);
    }
    if ctl.len() < exp.min_sessions || trt.len() < exp.min_sessions {
        return ("inconclusive", "min-sample".into(), None);
    }
    if days < exp.min_days {
        return ("inconclusive", "min-days".into(), None);
    }
    let (lo, hi) = bootstrap_ci(ctl, trt, seed, RESAMPLES);
    let lower = exp.metric.lower_is_better();
    let good = if lower { hi < 0.0 } else { lo > 0.0 };
    let worse = if lower { lo > 0.0 } else { hi < 0.0 };
    if worse {
        return ("keep-control", "ci-worse".into(), Some((lo, hi)));
    }
    if !good {
        return ("inconclusive", "ci-spans-zero".into(), Some((lo, hi)));
    }
    for g in &exp.guardrails {
        let gc = arm_values(c, &exp.control.name, g.metric);
        let gt = arm_values(c, &exp.treatment.name, g.metric);
        if gc.is_empty() || gt.is_empty() {
            return (
                "inconclusive",
                format!("guardrail-no-data:{}", g.metric.name()),
                Some((lo, hi)),
            );
        }
        let (glo, ghi) = bootstrap_ci(&gc, &gt, seed, RESAMPLES);
        let crosses = if g.metric.lower_is_better() {
            ghi > g.margin
        } else {
            glo < -g.margin
        };
        if crosses {
            return (
                "keep-control",
                format!("guardrail:{}", g.metric.name()),
                Some((lo, hi)),
            );
        }
    }
    ("promote", "ci-better".into(), Some((lo, hi)))
}

/// `tillandsias metrics-verdict <exp> [--seed N] [--expiry-days N] [--promote]`.
/// `digest` is `<state>/metrics-digest`, `router` is `<state>/router` (the
/// registry, the verdict records and the tuning store). Returns the exit code.
pub fn run_cli(args: &[String], digest: &Path, router: &Path) -> i32 {
    let usage = "usage: tillandsias metrics-verdict <exp> [--seed N] [--expiry-days N] [--promote]";
    let (mut exp_id, mut seed, mut expiry, mut promote) = (None, None, None, false);
    let mut bad_number = false;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--seed" => {
                seed = it.next().and_then(|s| s.parse::<u64>().ok());
                bad_number |= seed.is_none();
            }
            "--expiry-days" => {
                expiry = it
                    .next()
                    .and_then(|s| s.parse::<i64>().ok())
                    .filter(|d| *d >= 1);
                bad_number |= expiry.is_none();
            }
            "--promote" => promote = true,
            e if exp_id.is_none() && is_token(e) => exp_id = Some(e.to_string()),
            other => {
                println!("refused:metrics-verdict:usage:{other}");
                eprintln!("  why: `{other}` is not an argument metrics-verdict takes");
                eprintln!("  remedy: {usage}");
                return 2;
            }
        }
    }
    let Some(exp_id) = exp_id else {
        println!("refused:metrics-verdict:usage:no-experiment");
        eprintln!("  why: no experiment id was given");
        eprintln!("  remedy: {usage}");
        return 2;
    };
    if bad_number {
        println!("refused:metrics-verdict:usage:number");
        eprintln!("  why: --seed takes an unsigned integer and --expiry-days a positive integer");
        eprintln!("  remedy: {usage}");
        return 2;
    }
    let exp = match find_experiment(&router.join("experiments.json"), &exp_id) {
        Ok(e) => e,
        Err(r) => {
            println!("{r}");
            return 2;
        }
    };
    let store = match crate::tuning_store::Store::open(router) {
        Ok(s) => s,
        Err(r) => {
            println!("{r}");
            return 2;
        }
    };
    let now = Utc::now();
    let rec = compute(
        digest,
        &exp,
        seed.unwrap_or(exp.seed),
        expiry.unwrap_or(exp.expiry_days),
        now,
    );
    if let Err(r) = store.write_verdict(&rec) {
        println!("{r}");
        return 3;
    }
    println!("{}", serde_json::to_string_pretty(&rec).unwrap_or_default());
    let id = rec["verdict_id"].as_str().unwrap_or("?").to_string();
    eprintln!(
        "ok:metrics-verdict:{}:{}:{}:{id}",
        exp.id,
        rec["verdict"].as_str().unwrap_or("?"),
        rec["reason"].as_str().unwrap_or("?")
    );
    if promote {
        match store.promote(&id, now) {
            Ok(p) => eprintln!("ok:tuning-promoted:{id}:{}", p.display()),
            Err(r) => {
                println!("{r}");
                return 2;
            }
        }
    }
    0
}

#[cfg(test)]
#[path = "ab_verdict_tests.rs"]
mod tests;
