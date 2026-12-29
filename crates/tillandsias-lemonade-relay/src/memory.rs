// @trace order:2918-gnyp, order:2918-wpqb
//
// The host's free memory, for agents: one small block the relay adds to the
// `/health` it builds (`tillandsias_memory`). A forge cannot read it itself: the
// Windows guest sees only its own VM's RAM, and `/system-info` and `/stats`
// stay refused to forges (relay ruling (b)). Read on the call; nothing polls.

use serde_json::{Value, json};

/// GPUs listed at most, so the block stays under 1 KiB; `gpus_omitted` counts
/// the rest.
const MAX_GPUS: usize = 4;
/// Longest `memory_type` word echoed back in a reason.
const MAX_KIND_CHARS: usize = 24;

/// The display reserve on an integrated GPU: the larger of this floor and
/// [`DISPLAY_RESERVE_PERCENT`] of the memory it can use (2568-tj5m, Q2).
pub const DISPLAY_RESERVE_MIN: u64 = 2 << 30;
pub const DISPLAY_RESERVE_PERCENT: u64 = 10;

/// What the display keeps of `total` bytes of unified memory.
pub fn display_reserve_bytes(total: u64) -> u64 {
    DISPLAY_RESERVE_MIN.max(total / 100 * DISPLAY_RESERVE_PERCENT)
}

/// The host's physical RAM, measured by the host process itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HostRam {
    pub total_mib: u64,
    pub available_mib: u64,
}

/// Measures the host's RAM now; None when it cannot. Installing one turns the
/// `/health` memory block on.
pub trait HostRamMeter: Send + Sync {
    fn measure(&self) -> Option<HostRam>;
}

/// A Lemonade GB figure (GiB in practice) as MiB; None unless a finite,
/// non-negative number.
fn mib(v: Option<&Value>) -> Option<u64> {
    let g = v?.as_f64()?;
    (g.is_finite() && g >= 0.0).then_some((g * 1024.0) as u64)
}

fn gpu(g: &Value, ram: Option<HostRam>) -> Value {
    let total = mib(g.get("memory_total_gb"));
    let used = mib(g.get("memory_used_gb"));
    let word = g.get("memory_type").and_then(Value::as_str).unwrap_or("");
    let unified = word == "shared";
    let reserve = total
        .filter(|_| unified)
        .map(|t| display_reserve_bytes(t << 20) >> 20);
    let free = if !unified {
        let word: String = word
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
            .take(MAX_KIND_CHARS)
            .collect();
        Err(format!("memory-kind-unknown:{word}"))
    } else {
        match (total, used, ram) {
            (Some(t), Some(u), Some(r)) => Ok(t
                .saturating_sub(u)
                .min(r.available_mib)
                .saturating_sub(reserve.unwrap_or(0))),
            (Some(_), Some(_), None) => Err("host-ram-unmeasured".into()),
            _ => Err("gpu-counter-unreadable".into()),
        }
    };
    let mut out = json!({
        "kind": unified.then_some("unified"),
        "total_mib": total,
        "used_mib": used,
        "display_reserve_mib": reserve,
        "free_mib": free.as_ref().ok(),
    });
    if let Err(why) = free {
        out["reason"] = why.into();
    }
    out
}

/// Pure: the memory block from a Lemonade `/system-stats` body (None when it
/// was not answered) and the host's RAM (None when it was not measured).
///
/// On unified memory a GPU's free figure is the smaller of the GPU counter and
/// the free RAM, less the display reserve: the counter does not see an NPU model or any other RAM user
/// (doris, 2026-12-18: 20 GiB by the counter, 8.6 GiB really free).
pub fn host_memory(stats: Option<&[u8]>, ram: Option<HostRam>) -> Value {
    let mut out = json!({
        "ram": {
            "total_mib": ram.map(|r| r.total_mib),
            "free_mib": ram.map(|r| r.available_mib),
        },
        "gpus": null,
    });
    if ram.is_none() {
        out["ram"]["reason"] = "host-ram-unmeasured".into();
    }
    let Some(body) = stats else {
        out["gpus_reason"] = "system-stats-unavailable".into();
        return out;
    };
    let parsed: Option<Value> = serde_json::from_slice(body).ok();
    let Some(gpus) = parsed
        .as_ref()
        .and_then(|v| v.get("gpus"))
        .and_then(Value::as_array)
    else {
        out["gpus_reason"] = "system-stats-unreadable".into();
        return out;
    };
    out["gpus"] = gpus.iter().take(MAX_GPUS).map(|g| gpu(g, ram)).collect();
    if gpus.len() > MAX_GPUS {
        out["gpus_omitted"] = (gpus.len() - MAX_GPUS).into();
    }
    out
}

/// The projected `/health` plus the block as `tillandsias_memory`. A body that
/// is not a JSON object is returned unchanged.
pub fn health_with_memory(projected: String, memory: Value) -> String {
    match serde_json::from_str::<Value>(&projected) {
        Ok(Value::Object(mut m)) => {
            m.insert("tillandsias_memory".into(), memory);
            Value::Object(m).to_string()
        }
        _ => projected,
    }
}

#[cfg(test)]
#[path = "memory_tests.rs"]
mod tests;
