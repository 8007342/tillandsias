// @trace order:2848-iybw, order:2845-fkc3
//
// Design: openspec/changes/small-host-npu-local-models/design.md section 9
// (SMALL-HOST-4). Not a @trace: the change is not archived, so no spec yet.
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

/// The ladder: the profile's chat ids in preference order, downloaded only,
/// costed by `size_mib` (an id with no size cannot be costed and is not a
/// rung).
pub fn ladder_for(
    set: &crate::role_preload::PreloadSet,
    downloaded: &[String],
    size_mib: impl Fn(&str) -> Option<u64>,
) -> Vec<Rung> {
    set.chat
        .iter()
        .filter(|id| downloaded.contains(id))
        .filter_map(|id| {
            size_mib(id).map(|need_mib| Rung {
                id: id.clone(),
                need_mib,
            })
        })
        .collect()
}

/// The preload set trimmed to the pick: every non-chat id (the embedder)
/// stays; of the chat ids only the picked home is loaded.
pub fn trim_to(
    set: &crate::role_preload::PreloadSet,
    home: Option<&str>,
) -> crate::role_preload::PreloadSet {
    let mut out = set.clone();
    out.models = set
        .models
        .iter()
        .filter(|m| !set.chat.contains(m))
        .cloned()
        .collect();
    if let Some(h) = home {
        out.models.push(h.to_string());
    }
    out
}

/// Working sets measured at ctx 8192 on yolanda 2026-12-17 (2921-xsns): the
/// drop in available RAM when Lemonade loads the model. The windows-small chat
/// models are not in the catalog, and an uncosted id is not a rung, so without
/// these the role preload loaded the embedder and no chat model.
const MEASURED_MIB: [(&str, u64); 3] = [
    ("qwen3-it-4b-FLM", 3_584),
    ("Qwen3-4B-Instruct-2507-GGUF", 2_970),
    ("Qwen3-1.7B-GGUF", 2_253),
];

/// A model's RAM cost in MiB: the measured working set, else the download size
/// from the Lemonade catalog.
pub fn catalog_size_mib(id: &str) -> Option<u64> {
    if let Some((_, mib)) = MEASURED_MIB.iter().find(|(m, _)| *m == id) {
        return Some(*mib);
    }
    tillandsias_core::local_models::catalog()
        .into_iter()
        .find(|e| e.id == id)
        .map(|e| (e.size_gb * 1e9 / (1u64 << 20) as f64).ceil() as u64)
}

/// This host's RAM now, host-side, with `add_back_mib` (the plan's own
/// residents) counted as available.
#[cfg(target_os = "windows")]
pub fn measure_host(add_back_mib: u64) -> Option<Measurement> {
    use windows::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    let mut m = MEMORYSTATUSEX {
        dwLength: std::mem::size_of::<MEMORYSTATUSEX>() as u32,
        ..Default::default()
    };
    // SAFETY: m is a properly sized, initialised MEMORYSTATUSEX.
    unsafe { GlobalMemoryStatusEx(&mut m) }.ok()?;
    let total = m.ullTotalPhys >> 20;
    Some(Measurement {
        vantage: tillandsias_core::experts_rungs::Vantage::Host,
        ram_total_mib: total,
        ram_available_mib: ((m.ullAvailPhys >> 20) + add_back_mib).min(total),
        ram_reserved_mib: 0,
        devices: vec![],
        loaded: vec![],
    })
}
#[cfg(not(target_os = "windows"))]
pub fn measure_host(_add_back_mib: u64) -> Option<Measurement> {
    None
}

/// The tray's state across evaluations (start, load refusal, return-home).
pub static STATE: std::sync::Mutex<ResidencyState> = std::sync::Mutex::new(ResidencyState {
    home: None,
    better_since: None,
});

/// Seconds since the first evaluation (monotonic).
pub fn now_secs() -> u64 {
    static T0: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    T0.get_or_init(std::time::Instant::now).elapsed().as_secs()
}

#[cfg(test)]
#[path = "residency_tests.rs"]
mod tests;

/// The last pick, for the relay's /health (home, budget MiB).
pub static LAST: std::sync::Mutex<Option<(Option<String>, u64)>> = std::sync::Mutex::new(None);

/// Would loading `need_mib` fit, the resident home added back (a swap-in
/// replaces it; 2844-8bbc: nothing else is counted as room)? Admission needs
/// the margin, like a step up.
pub fn swap_fits(need_mib: u64, home_need_mib: u64, m_without_add_back: &Measurement) -> bool {
    let mut m = m_without_add_back.clone();
    m.ram_available_mib = (m.ram_available_mib + home_need_mib).min(m.ram_total_mib);
    need_mib + room_margin_mib(&m) <= ram_budget_mib(&m)
}

/// The host's RAM for the relay's /health memory block (order 2918-gnyp).
pub struct TrayRam;

impl tillandsias_lemonade_relay::memory::HostRamMeter for TrayRam {
    fn measure(&self) -> Option<tillandsias_lemonade_relay::memory::HostRam> {
        let m = measure_host(0)?;
        Some(tillandsias_lemonade_relay::memory::HostRam {
            total_mib: m.ram_total_mib,
            available_mib: m.ram_available_mib,
        })
    }
}

/// The tray's room check for the relay's chat guard (windows-small only).
pub struct TrayRoom;

impl tillandsias_lemonade_relay::RoomCheck for TrayRoom {
    fn fits(&self, model: &str) -> Option<bool> {
        let need = catalog_size_mib(model)?;
        let home = LAST.lock().unwrap_or_else(|p| p.into_inner()).clone()?.0;
        let home_need = home.as_deref().and_then(catalog_size_mib).unwrap_or(0);
        let fits = swap_fits(need, home_need, &measure_host(0)?);
        if !fits {
            // A refusal is an event: re-pick now (RAM may have moved).
            request_reevaluation(std::time::Duration::ZERO);
        }
        Some(fits)
    }
    fn report(&self) -> Option<(Option<String>, u64)> {
        LAST.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }
}

/// The profile's chat ids resident now that are not the pick: the step-down
/// (or step-up) unloads them. Only ids the plan owns (2844-8bbc); a model
/// outside the profile is never touched.
pub fn to_unload(
    set: &crate::role_preload::PreloadSet,
    resident: &[String],
    home: Option<&str>,
) -> Vec<String> {
    resident
        .iter()
        .filter(|m| set.chat.contains(m) && Some(m.as_str()) != home)
        .cloned()
        .collect()
}

static PENDING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Re-evaluate once after `delay` (0: now): a load refusal, or the
/// return-home timer after a dwell or a step-down. One pending at a time;
/// no polling loop: a pick that is already the best schedules nothing.
pub fn request_reevaluation(delay: std::time::Duration) {
    use std::sync::atomic::Ordering;
    if PENDING.swap(true, Ordering::SeqCst) {
        return;
    }
    let Ok(rt) = tokio::runtime::Handle::try_current() else {
        PENDING.store(false, Ordering::SeqCst);
        return;
    };
    rt.spawn(async move {
        tokio::time::sleep(delay).await;
        PENDING.store(false, Ordering::SeqCst);
        crate::role_preload::tray_preload_roles().await;
    });
}
