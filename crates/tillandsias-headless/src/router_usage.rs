//! Placement slice 3: unload and pre-warm advice from the router's own
//! `router.decision` spans (the gen_ai.* events of 2891-v9mr). Design:
//! plan/issues/small-model-placement-design-2026-12-17.md, section (c).
//!
//! @trace spec:inference-policy-router
//!
//! Rules:
//! - per model, from spans: the end of the last turn, `ts_ms + total` (idle), the `queue_wait` of the
//!   last [`WINDOW`] spans (queue p90), and how many arrived cold
//!   (`warm=false`);
//! - **unload** advice only when a load needs room ([`Usage::unload_advice`]
//!   gets `need_mib > 0`), and only for a model idle longer than `k x load_s`.
//!   A model with no measured `load_s` is never advised: nothing unloads on a
//!   guess, and nothing unloads on a timer alone;
//! - **pre-warm** advice when a model's spans arrive cold and its queue p90 is
//!   over its SLO. Each such advice doubles that model's k, up to [`K_MAX`]:
//!   repeated cold starts mean it was unloaded too eagerly;
//! - every advice carries the numbers that triggered it. This module decides;
//!   it never calls an engine. [`crate::router_residency`] keeps the lane
//!   rules (a main-lane model is never displaced for an Experts load).

use std::collections::{BTreeMap, VecDeque};

/// Start value of k in "dwell = k x measured load time"
/// (openspec/changes/local-model-resource-forecast/design.md, Q3): a model that
/// reloads in 5 s is unload-eligible after 100 s idle.
/// unmeasured: provisional until that design's measurement M3 sets it.
pub const DWELL_K_START: f64 = 20.0;
/// The same design's thrash window: a model loaded less than this ago is not
/// evicted to make room. unmeasured: provisional until M3 and M5.
pub const THRASH_WINDOW: std::time::Duration = std::time::Duration::from_secs(300);
/// Models kept. A forge names the model in its report, so the book is bounded;
/// the one reported longest ago goes first.
pub const MODELS_KEPT: usize = 64;
/// k never doubles past this.
pub const K_MAX: f64 = 160.0;
/// Spans kept per model for the queue p90.
pub const WINDOW: usize = 64;

#[derive(Debug, Clone, PartialEq)]
struct ModelUsage {
    last_ts_ms: u64,
    queue_ms: VecDeque<f64>,
    cold: u64,
    k: f64,
}

/// What the spans say, per model.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Usage {
    models: BTreeMap<String, ModelUsage>,
}

/// One piece of advice and the numbers behind it.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
#[serde(tag = "action", rename_all = "kebab-case")]
pub enum Advice {
    Unload {
        model: String,
        idle_s: f64,
        load_s: f64,
        k: f64,
        need_mib: u64,
    },
    Prewarm {
        model: String,
        queue_p90_ms: f64,
        slo_ms: f64,
        cold: u64,
        k: f64,
    },
}

fn p90(xs: &VecDeque<f64>) -> Option<f64> {
    let v: Vec<f64> = xs.iter().copied().collect();
    tillandsias_core::experts_probe::p90_of(&v)
}

impl Usage {
    /// Record one span. Only a served call (`outcome: ok`) on a named model
    /// with a `ts_ms` counts. True when recorded.
    pub fn observe(&mut self, ev: &serde_json::Value) -> bool {
        let s = |k: &str| ev.get(k).and_then(|v| v.as_str());
        if s("kind") != Some("router.decision") || s("outcome") != Some("ok") {
            return false;
        }
        let Some(model) = s("model").filter(|m| !m.is_empty() && *m != "-") else {
            return false;
        };
        let Some(ts) = ev.get("ts_ms").and_then(|v| v.as_u64()) else {
            return false;
        };
        if self.models.len() >= MODELS_KEPT && !self.models.contains_key(model) {
            let oldest = self.models.iter().min_by_key(|(_, u)| u.last_ts_ms);
            if let Some(m) = oldest.map(|(m, _)| m.clone()) {
                self.models.remove(&m);
            }
        }
        let u = self
            .models
            .entry(model.to_string())
            .or_insert_with(|| ModelUsage {
                last_ts_ms: 0,
                queue_ms: VecDeque::new(),
                cold: 0,
                k: DWELL_K_START,
            });
        // `ts_ms` is the turn's start: a long turn is no idle time.
        let took = ev.get("total").and_then(|v| v.as_u64()).unwrap_or(0);
        u.last_ts_ms = u.last_ts_ms.max(ts.saturating_add(took));
        if let Some(q) = ev.get("queue_wait").and_then(|v| v.as_u64()) {
            if u.queue_ms.len() == WINDOW {
                u.queue_ms.pop_front();
            }
            u.queue_ms.push_back(q as f64);
        }
        if ev.get("warm").and_then(|v| v.as_bool()) == Some(false) {
            u.cold += 1;
        }
        true
    }

    /// The k now in force for a model ([`DWELL_K_START`] when unseen).
    pub fn k(&self, model: &str) -> f64 {
        self.models.get(model).map_or(DWELL_K_START, |u| u.k)
    }

    /// Unload advice for a load that needs `need_mib` more than the room left.
    /// `candidates` are the models the caller may unload (the lane rules are
    /// the caller's), each with its measured `load_s` (None: unmeasured, never
    /// advised). Longest idle first. Nothing when `need_mib` is 0.
    pub fn unload_advice(
        &self,
        now_ms: u64,
        need_mib: u64,
        candidates: &[(&str, Option<f64>)],
    ) -> Vec<Advice> {
        if need_mib == 0 {
            return Vec::new();
        }
        let mut out: Vec<Advice> = candidates
            .iter()
            .filter_map(|(model, load_s)| {
                let load_s = (*load_s)?;
                let u = self.models.get(*model)?;
                let idle_s = now_ms.saturating_sub(u.last_ts_ms) as f64 / 1000.0;
                (idle_s > u.k * load_s).then(|| Advice::Unload {
                    model: model.to_string(),
                    idle_s,
                    load_s,
                    k: u.k,
                    need_mib,
                })
            })
            .collect();
        out.sort_by(|a, b| match (a, b) {
            (Advice::Unload { idle_s: x, .. }, Advice::Unload { idle_s: y, .. }) => y.total_cmp(x),
            _ => std::cmp::Ordering::Equal,
        });
        out
    }

    /// Pre-warm advice for `model` against its SLO: given when its spans have
    /// arrived cold and its queue p90 is over `slo_ms`. Giving it doubles the
    /// model's k (capped) and clears the cold count, so the same cold starts
    /// are not counted twice.
    pub fn prewarm_advice(&mut self, model: &str, slo_ms: f64) -> Option<Advice> {
        let u = self.models.get_mut(model)?;
        let q = p90(&u.queue_ms)?;
        if u.cold == 0 || q <= slo_ms {
            return None;
        }
        u.k = (u.k * 2.0).min(K_MAX);
        let cold = std::mem::take(&mut u.cold);
        Some(Advice::Prewarm {
            model: model.to_string(),
            queue_p90_ms: q,
            slo_ms,
            cold,
            k: u.k,
        })
    }
}

/// This process's book, fed by the curated socket's admitted reports.
pub fn book() -> &'static std::sync::Mutex<Usage> {
    static B: std::sync::OnceLock<std::sync::Mutex<Usage>> = std::sync::OnceLock::new();
    B.get_or_init(Default::default)
}

#[cfg(test)]
#[path = "router_usage_tests.rs"]
mod tests;
