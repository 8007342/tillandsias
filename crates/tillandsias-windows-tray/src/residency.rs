// @trace order:2848-iybw, order:2845-fkc3, spec:small-host-npu-local-models
//
// ORDER 2848-iybw: on a low-RAM Windows host the tray picks the home model
// beside the embedder from the RAM measured NOW, not from a constant.
//
// The margin and the dwell are 2845-fkc3's, read from
// `tillandsias_core::experts_rungs` (one definition, no second constant):
//
// - admit (nothing resident) or step up: embedder + rung + margin must fit
//   the budget, and a step up must keep fitting for UPGRADE_DWELL_SECS;
// - keep: the resident rung stays while embedder + rung fits WITHOUT the
//   margin (the margin is the band, so +/- noise does not flap);
// - step down: at once, as soon as the resident rung no longer fits.
//
// Below every rung only the embedder stays. Rungs are downloaded ids only,
// in the profile's preference order (first = best); nothing is pulled to
// fill one. The caller measures with the plan's own residents added back
// (2844-8bbc: never a loaded main it does not own).

use tillandsias_core::experts_rungs::{
    Measurement, UPGRADE_DWELL_SECS, ram_budget_mib, room_margin_mib,
};

/// One candidate home model and the RAM it costs resident (download size
/// until the NPU benchmark row measures working sets).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rung {
    pub id: String,
    pub need_mib: u64,
}

/// What the tray keeps between evaluations: the resident rung (an index
/// into the ladder) and since when a strictly better rung has kept fitting.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ResidencyState {
    pub home: Option<usize>,
    pub better_since: Option<(usize, u64)>,
}

/// One evaluation, with everything the log line and /health project.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pick {
    pub home: Option<String>,
    pub budget_mib: u64,
    pub margin_mib: u64,
    /// Rungs better than the pick that did not fit with the margin.
    pub rejected: Vec<(String, u64)>,
    pub why: &'static str,
}

/// Decide the home rung. `now_secs` is any monotonic clock in seconds.
pub fn pick_home(
    ladder: &[Rung],
    embed_need_mib: u64,
    m: &Measurement,
    state: &mut ResidencyState,
    now_secs: u64,
) -> Pick {
    let budget = ram_budget_mib(m);
    let margin = room_margin_mib(m);
    let fits = |i: usize, with_margin: bool| {
        embed_need_mib + ladder[i].need_mib + if with_margin { margin } else { 0 } <= budget
    };
    let best = (0..ladder.len()).find(|&i| fits(i, true));
    let rejected = |upto: Option<usize>| {
        (0..upto.unwrap_or(ladder.len()))
            .filter(|&i| !fits(i, true))
            .map(|i| (ladder[i].id.clone(), ladder[i].need_mib))
            .collect()
    };
    let (home, why) = match state.home.filter(|&h| h < ladder.len()) {
        None => {
            state.better_since = None;
            (
                best,
                if best.is_some() {
                    "admit"
                } else {
                    "embedder-only"
                },
            )
        }
        Some(h) if !fits(h, false) => {
            state.better_since = None;
            (best, "step-down")
        }
        Some(h) => match best.filter(|&b| b < h) {
            None => {
                state.better_since = None;
                (Some(h), "keep")
            }
            Some(b) => match state.better_since {
                Some((rb, since))
                    if rb == b && now_secs.saturating_sub(since) >= UPGRADE_DWELL_SECS =>
                {
                    state.better_since = None;
                    (Some(b), "step-up")
                }
                Some((rb, _)) if rb == b => (Some(h), "dwell"),
                _ => {
                    state.better_since = Some((b, now_secs));
                    (Some(h), "dwell")
                }
            },
        },
    };
    state.home = home;
    Pick {
        home: home.map(|i| ladder[i].id.clone()),
        budget_mib: budget,
        margin_mib: margin,
        rejected: rejected(home),
        why,
    }
}

#[cfg(test)]
#[path = "residency_tests.rs"]
mod tests;
