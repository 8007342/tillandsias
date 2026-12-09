//! 2568-ghcn: model-load admission for local models on a shared GPU.
//!
//! Lemonade never refuses a load: it evicts the least-recently-used model in
//! the pool and answers 200 (measured 2026-12-05). Two clients that alternate
//! models on one slot therefore churn load/evict, and on memo's 780M (which
//! also drives the display) that froze the desktop (2557-9tjn). The operator
//! ruled (2026-12-04): rate-limit with exponential backoff, and answer
//! "resource busy, try again" at our routing level.
//!
//! This module is that answer. It is pure: the caller passes the residents it
//! read from Lemonade's `/api/v1/health`, the clock and the lane; it decides
//! whether the load may go now, and if not, when to retry. Nothing polls.
//!
//! Rules, in order, for a load that WOULD EVICT (a load into a free slot, or of
//! a model already resident, is always admitted and never counted):
//!   1. Churn breaker: [`Policy::churn_evictions`] evicting loads on the device
//!      within [`Policy::churn_window`] hold every evicting load until the
//!      oldest leaves the window.
//!   2. Floor: at most one evicting load per device per [`Policy::floor`].
//!   3. A busy answer doubles the lane's back-off (base 2 s, cap 120 s), and
//!      `retry_after` is the larger of the rule's wait and the back-off. An
//!      admitted load resets the lane.
//!
//! @trace order:2568-ghcn, order:2557-9tjn

use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

/// PROVISIONAL figures: 2568-tj5m Q3 (the load floor) awaits the operator.
#[derive(Clone, Debug)]
pub struct Policy {
    pub floor: Duration,
    pub churn_window: Duration,
    pub churn_evictions: usize,
    pub backoff_base: Duration,
    pub backoff_cap: Duration,
}

impl Default for Policy {
    fn default() -> Self {
        Policy {
            floor: Duration::from_secs(20),
            churn_window: Duration::from_secs(60),
            churn_evictions: 3,
            backoff_base: Duration::from_secs(2),
            backoff_cap: Duration::from_secs(120),
        }
    }
}

/// The decision for one proposed load.
#[derive(Clone, Debug, PartialEq)]
pub enum Advice {
    /// Go now. `evicts` names the model Lemonade will push out, if any.
    Admit { evicts: Option<String> },
    /// Do not send the load yet.
    Busy {
        reason: &'static str,
        retry_after: Duration,
    },
}

/// One loaded model as the decision needs it.
#[derive(Clone, Debug)]
pub struct Slot {
    pub name: String,
    pub pool: String,
    pub busy: bool,
}

/// Per-device memory of evicting loads, and per-lane back-off.
#[derive(Clone, Default)]
pub struct Admission {
    policy: Policy,
    evicting_loads: VecDeque<Instant>,
    lane_level: HashMap<String, u32>,
}

impl Admission {
    pub fn new(policy: Policy) -> Self {
        Admission {
            policy,
            ..Default::default()
        }
    }

    /// Decide whether `lane` may load `model` into `pool` (max `pool_max`
    /// models) given `resident`, at `now`. An admitted evicting load is recorded.
    pub fn advise(
        &mut self,
        lane: &str,
        model: &str,
        pool: &str,
        pool_max: usize,
        resident: &[Slot],
        now: Instant,
    ) -> Advice {
        if resident.iter().any(|s| s.name == model) {
            return self.admit(lane, None);
        }
        let in_pool: Vec<&Slot> = resident.iter().filter(|s| s.pool == pool).collect();
        if in_pool.len() < pool_max.max(1) {
            return self.admit(lane, None);
        }
        // Would evict. A pool whose every model is mid-request cannot give way.
        let victim = in_pool.iter().find(|s| !s.busy).map(|s| s.name.clone());
        let p = self.policy.clone();
        while self
            .evicting_loads
            .front()
            .is_some_and(|t| now.duration_since(*t) >= p.churn_window)
        {
            self.evicting_loads.pop_front();
        }
        let wait = if victim.is_none() {
            Some((
                "pool_busy: every model in this pool is serving a request",
                p.floor,
            ))
        } else if self.evicting_loads.len() >= p.churn_evictions {
            let oldest = *self
                .evicting_loads
                .front()
                .expect("len >= churn_evictions >= 1");
            Some((
                "churn: too many model swaps on this GPU in the last minute",
                p.churn_window.saturating_sub(now.duration_since(oldest)),
            ))
        } else if let Some(last) = self.evicting_loads.back()
            && now.duration_since(*last) < p.floor
        {
            Some((
                "load_floor: another model was swapped onto this GPU moments ago",
                p.floor - now.duration_since(*last),
            ))
        } else {
            None
        };
        match wait {
            None => {
                self.evicting_loads.push_back(now);
                self.admit(lane, victim)
            }
            Some((reason, w)) => {
                let level = self.lane_level.entry(lane.to_string()).or_insert(0);
                let backoff = p
                    .backoff_base
                    .saturating_mul(1u32 << (*level).min(16))
                    .min(p.backoff_cap);
                *level += 1;
                Advice::Busy {
                    reason,
                    retry_after: w.max(backoff),
                }
            }
        }
    }

    fn admit(&mut self, lane: &str, evicts: Option<String>) -> Advice {
        self.lane_level.remove(lane);
        Advice::Admit { evicts }
    }
}

/// Why a param_set may not be loaded (2727-w6xp).
// 2727-w6xp: only warmth (Linux host services) calls this; it does not exist where it cannot be called.
#[cfg(all(target_os = "linux", feature = "host-services"))]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PinRefusal {
    pub param_set: String,
}

#[cfg(all(target_os = "linux", feature = "host-services"))]
impl std::fmt::Display for PinRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "refused:load-admission:unpinned-param-set:{}\n  why: param_set {} is neither the role map's default nor pinned by a live promote verdict or a running experiment arm\n  remedy: run the experiment (listed in TILLANDSIAS_ROUTER_EXPERIMENTS) or promote its verdict with `tillandsias metrics-verdict <exp> --promote`; the router's hints never apply args directly",
            self.param_set, self.param_set
        )
    }
}

impl Admission {
    /// 2727-w6xp (lane C, task C.4): a load that runs a NON-default
    /// `param_set` is admitted only when that set is in `pins` (live durable
    /// tunings and the arms of experiments the host flag enables, from
    /// `tillandsias_metrics::tuning_store::pinned_param_sets`), and then only
    /// per [`Admission::advise`]: a pinned set still waits on churn, the floor
    /// and a busy pool. `None` is the role map's default and goes straight to
    /// `advise`, so with no tunings and the flag off nothing changes.
    #[cfg(all(target_os = "linux", feature = "host-services"))]
    #[allow(clippy::too_many_arguments)]
    pub fn advise_param_set(
        &mut self,
        lane: &str,
        model: &str,
        param_set: Option<&str>,
        pins: &std::collections::BTreeSet<String>,
        pool: &str,
        pool_max: usize,
        resident: &[Slot],
        now: Instant,
    ) -> Result<Advice, PinRefusal> {
        if let Some(ps) = param_set
            && !pins.contains(ps)
        {
            return Err(PinRefusal {
                param_set: ps.to_string(),
            });
        }
        Ok(self.advise(lane, model, pool, pool_max, resident, now))
    }
}

/// The host's admission state (one GPU per host today).
pub fn host() -> &'static Mutex<Admission> {
    static A: OnceLock<Mutex<Admission>> = OnceLock::new();
    A.get_or_init(|| Mutex::new(Admission::new(Policy::default())))
}

/// `max_models{type: n}` from a Lemonade `/api/v1/health` body.
pub fn pool_max(health: &str, kind: &str) -> Option<usize> {
    let v: serde_json::Value = serde_json::from_str(health).ok()?;
    v.get("max_models")?.get(kind)?.as_u64().map(|n| n as usize)
}

impl Advice {
    pub fn to_json(&self) -> serde_json::Value {
        match self {
            Advice::Admit { evicts } => serde_json::json!({ "admit": true, "evicts": evicts }),
            Advice::Busy {
                reason,
                retry_after,
            } => serde_json::json!({
                "admit": false,
                "busy": true,
                "reason": reason,
                "retry_after_seconds": retry_after.as_secs().max(1),
            }),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 2727-w6xp: a verdict-pinned param_set is admitted or held per
    /// load_admission; an unpinned one is refused with why/remedy; the
    /// default (None) is unchanged.
    #[test]
    #[cfg(all(target_os = "linux", feature = "host-services"))]
    fn a_verdict_pinned_param_set_is_admitted_or_refused_per_load_admission() {
        let pins: std::collections::BTreeSet<String> = ["bbbbbbbbbbbb".to_string()].into();
        let t0 = Instant::now();
        let mut a = Admission::new(Policy::default());
        let r = a
            .advise_param_set(
                "warmth",
                "Qwen3-4B",
                Some("ffffffffffff"),
                &pins,
                "standard/llm",
                1,
                &[],
                t0,
            )
            .unwrap_err();
        let text = r.to_string();
        assert!(text.starts_with("refused:load-admission:unpinned-param-set:ffffffffffff"));
        assert!(text.contains("\n  why: ") && text.contains("\n  remedy: "));
        assert_eq!(
            a.advise_param_set(
                "warmth",
                "Qwen3-4B",
                Some("bbbbbbbbbbbb"),
                &pins,
                "standard/llm",
                1,
                &[],
                t0
            ),
            Ok(Advice::Admit { evicts: None })
        );
        assert_eq!(
            a.advise_param_set(
                "warmth",
                "Qwen3-4B",
                None,
                &Default::default(),
                "standard/llm",
                1,
                &[],
                t0
            ),
            Ok(Advice::Admit { evicts: None }),
            "the role-map default needs no pin"
        );
        // pinned, but the one slot is serving a request: load_admission holds it
        let busy = [Slot {
            name: "Other".into(),
            pool: "standard/llm".into(),
            busy: true,
        }];
        assert!(matches!(
            a.advise_param_set(
                "warmth",
                "Qwen3-4B",
                Some("bbbbbbbbbbbb"),
                &pins,
                "standard/llm",
                1,
                &busy,
                t0
            ),
            Ok(Advice::Busy { .. })
        ));
    }

    fn slot(name: &str, pool: &str) -> Slot {
        Slot {
            name: name.into(),
            pool: pool.into(),
            busy: false,
        }
    }
    const EMB: &str = "standard/embedding";
    fn s(n: u64) -> Duration {
        Duration::from_secs(n)
    }

    #[test]
    fn a_free_slot_or_a_resident_model_is_always_admitted_and_never_counted() {
        let mut a = Admission::new(Policy::default());
        let t = Instant::now();
        assert_eq!(
            a.advise("x", "A", EMB, 1, &[], t),
            Advice::Admit { evicts: None }
        );
        let r = [slot("A", EMB)];
        for i in 0..10 {
            assert_eq!(
                a.advise("x", "A", EMB, 1, &r, t + s(i)),
                Advice::Admit { evicts: None }
            );
        }
        // Nothing was counted, so the next evicting load goes at once.
        assert_eq!(
            a.advise("x", "B", EMB, 1, &r, t + s(10)),
            Advice::Admit {
                evicts: Some("A".into())
            }
        );
    }

    /// The 2557 repro: two lanes alternating A and B on one slot.
    #[test]
    fn two_lanes_alternating_models_are_spaced_by_the_floor_and_back_off() {
        let mut a = Admission::new(Policy::default());
        let t = Instant::now();
        assert!(matches!(
            a.advise("one", "B", EMB, 1, &[slot("A", EMB)], t),
            Advice::Admit { .. }
        ));
        // 3 s later the other lane wants A back: busy, floor 17 s left.
        match a.advise("two", "A", EMB, 1, &[slot("B", EMB)], t + s(3)) {
            Advice::Busy {
                reason,
                retry_after,
            } => {
                assert!(reason.starts_with("load_floor"));
                assert_eq!(retry_after, s(17));
            }
            other => panic!("{other:?}"),
        }
        // Asking again at once doubles that lane's back-off, never below the floor wait.
        let b2 = a.advise("two", "A", EMB, 1, &[slot("B", EMB)], t + s(4));
        assert!(matches!(b2, Advice::Busy { retry_after, .. } if retry_after == s(16)));
        // After the floor it is admitted, and the lane's back-off resets.
        assert!(matches!(
            a.advise("two", "A", EMB, 1, &[slot("B", EMB)], t + s(20)),
            Advice::Admit { .. }
        ));
    }

    #[test]
    fn the_churn_breaker_holds_after_three_swaps_in_a_minute() {
        let p = Policy {
            floor: s(1),
            ..Policy::default()
        };
        let mut a = Admission::new(p);
        let t = Instant::now();
        let r = [slot("A", EMB)];
        for i in 0..3 {
            assert!(matches!(
                a.advise("l", "B", EMB, 1, &r, t + s(2 * i)),
                Advice::Admit { .. }
            ));
        }
        match a.advise("l", "B", EMB, 1, &r, t + s(10)) {
            Advice::Busy {
                reason,
                retry_after,
            } => {
                assert!(reason.starts_with("churn"));
                assert_eq!(
                    retry_after,
                    s(50),
                    "until the first swap leaves the 60 s window"
                );
            }
            other => panic!("{other:?}"),
        }
        assert!(matches!(
            a.advise("l", "B", EMB, 1, &r, t + s(61)),
            Advice::Admit { .. }
        ));
    }

    #[test]
    fn backoff_doubles_per_lane_and_is_capped() {
        let p = Policy {
            floor: s(0),
            churn_evictions: 1,
            churn_window: s(1000),
            ..Policy::default()
        };
        let mut a = Admission::new(p);
        let t = Instant::now();
        let r = [slot("A", EMB)];
        assert!(matches!(
            a.advise("l", "B", EMB, 1, &r, t),
            Advice::Admit { .. }
        ));
        let mut seen = vec![];
        for i in 0..10 {
            if let Advice::Busy { .. } = a.advise("m", "B", EMB, 1, &r, t + s(999 - 10 + i)) {
                // retry_after = max(window left, backoff): read the lane level instead.
                seen.push(*a.lane_level.get("m").unwrap());
            }
        }
        assert_eq!(seen, (1..=10).collect::<Vec<u32>>());
        let p = &a.policy;
        assert_eq!(
            p.backoff_base.saturating_mul(1 << 10).min(p.backoff_cap),
            s(120)
        );
        assert!(
            !a.lane_level.contains_key("l"),
            "lanes back off independently"
        );
    }

    #[test]
    fn a_pool_with_every_model_mid_request_is_busy_not_evicted() {
        let mut a = Admission::new(Policy::default());
        let r = [Slot {
            name: "A".into(),
            pool: EMB.into(),
            busy: true,
        }];
        assert!(matches!(
            a.advise("l", "B", EMB, 1, &r, Instant::now()),
            Advice::Busy { reason, .. } if reason.starts_with("pool_busy")
        ));
    }

    #[test]
    fn busy_json_carries_reason_and_whole_seconds() {
        let j = Advice::Busy {
            reason: "load_floor: x",
            retry_after: Duration::from_millis(300),
        }
        .to_json();
        assert_eq!(j["busy"], true);
        assert_eq!(j["retry_after_seconds"], 1);
        assert_eq!(
            pool_max(r#"{"max_models":{"embedding":3}}"#, "embedding"),
            Some(3)
        );
    }
}
