//! 2918-ciqi: how this host would make room for a GPU job, as a plan. Pure and
//! read-only: it unloads nothing and starts nothing. The strategy follows the
//! memory kind (openspec/changes/resource-aware-agents): pause the model on
//! unified memory, demote its placement on discrete memory. A plan never
//! offers a smaller context: `restore_ctx` is the one the model has now.
//!
//! The free figure is gpu.status's: on unified memory the smaller of the GPU
//! counter and free RAM, less the display reserve. The GPU counter alone does
//! not see an NPU model.
//! @trace order:2918-ciqi (openspec/changes/resource-aware-agents, not archived)

use crate::gpu_queue::LemonadeResident;
use serde_json::{Value, json};

pub struct Inputs<'a> {
    /// What the job needs, in bytes.
    pub need: u64,
    /// The `memory` block of gpu.status, when there is one.
    pub memory: Option<&'a Value>,
    /// Free GPU memory measured here, for a host without that block.
    pub free_bytes: Option<u64>,
    /// GPU memory ollama's models hold; a job's admission unloads those.
    pub evictable: u64,
    /// Lemonade's loaded models; None when it did not answer.
    pub residents: Option<&'a [LemonadeResident]>,
}

fn gb(bytes: u64) -> f64 {
    (bytes as f64 / 1e7).round() / 100.0
}

/// The GPU with the most free memory; one with no figure never wins.
fn roomiest(memory: &Value) -> Option<&Value> {
    memory["gpus"]
        .as_array()?
        .iter()
        .filter(|g| g["free_mib"].is_u64())
        .max_by_key(|g| g["free_mib"].as_u64())
}

pub fn plan(i: &Inputs) -> Value {
    let gpu = i.memory.and_then(roomiest);
    let free = gpu
        .and_then(|g| g["free_mib"].as_u64())
        .map(|mib| mib << 20)
        .or(i.free_bytes);
    let kind = gpu.and_then(|g| g["kind"].as_str());
    let mut out = json!({ "need_gb": gb(i.need), "free_gb": free.map(gb), "memory_kind": kind });
    let mut say = |fits: Option<bool>, strategy: &str, why: &str| {
        out["fits"] = fits.into();
        out["strategy"] = strategy.into();
        out["why"] = why.into();
    };
    let Some(free) = free else {
        say(
            None,
            "unknown",
            "the free GPU memory could not be read, so nothing is freed on a guess",
        );
        return out;
    };
    if free >= i.need {
        say(Some(true), "none", "it fits now");
        return out;
    }
    if free.saturating_add(i.evictable) >= i.need {
        say(
            Some(false),
            "evict",
            "the job unloads ollama's models itself when its turn comes",
        );
        return out;
    }
    let Some(residents) = i.residents else {
        say(
            Some(false),
            "unknown",
            "Lemonade did not answer, so what holds the GPU is not known",
        );
        return out;
    };
    let held: Vec<_> = residents
        .iter()
        .filter(|r| r.kind == "llm" && r.device.to_ascii_lowercase().contains("gpu"))
        .collect();
    if held.is_empty() {
        say(
            Some(false),
            "none",
            "no chat model is on the GPU, so there is nothing to pause",
        );
        return out;
    }
    match (kind, held.iter().any(|r| r.busy)) {
        (Some("unified"), true) => say(
            Some(false),
            "wait",
            "a model to pause is answering; it is paused between turns, never in one",
        ),
        (Some("unified"), false) => say(
            Some(false),
            "pause",
            "the GPU shares system RAM, so only unloading the model frees room",
        ),
        (Some("discrete"), _) => say(
            Some(false),
            "demote",
            "more of the model's layers would move to the CPU; the cost is not measured yet",
        ),
        _ => {
            say(
                Some(false),
                "unknown",
                "the memory kind is not known, so no strategy is picked",
            );
            return out;
        }
    }
    out["models"] = held
        .iter()
        .map(|r| json!({ "model": r.name, "busy": r.busy, "restore_ctx": r.ctx }))
        .collect();
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const GB: u64 = 1_000_000_000;

    fn llm(name: &str, device: &str, busy: bool) -> LemonadeResident {
        LemonadeResident {
            name: name.into(),
            kind: "llm".into(),
            slot_pool: "standard/llm".into(),
            device: device.into(),
            busy,
            ctx: Some(65_536),
        }
    }

    /// doris, 2026-12-18: Qwen4 on the GPU, a 4B on the NPU.
    fn unified() -> Value {
        json!({ "ram": { "total_mib": 63_097, "free_mib": 8_816 },
            "gpus": [{ "kind": "unified", "total_mib": 48_587, "used_mib": 28_108, "free_mib": 3_958 }] })
    }

    fn ask(need: u64, memory: &Value, residents: Option<&[LemonadeResident]>) -> Value {
        plan(&Inputs {
            need,
            memory: Some(memory),
            // The GPU counter alone would say there is plenty.
            free_bytes: Some(20 * GB),
            evictable: 0,
            residents,
        })
    }

    #[test]
    fn unified_memory_pauses_the_gpu_model_and_restores_its_own_ctx() {
        let on = [llm("Qwen4", "gpu", false), llm("npu-4b", "npu", false)];
        let p = ask(6 * GB, &unified(), Some(&on));
        assert_eq!(
            (&p["fits"], &p["strategy"]),
            (&json!(false), &json!("pause")),
            "{p}"
        );
        assert_eq!(
            p["models"],
            json!([{ "model": "Qwen4", "busy": false, "restore_ctx": 65_536 }]),
            "the NPU model frees no GPU room and the ctx is never lowered"
        );
        assert_eq!(
            p["free_gb"], 4.15,
            "gpu.status's figure, not the counter's: {p}"
        );
    }

    #[test]
    fn a_busy_model_is_waited_for_never_paused_mid_turn() {
        let p = ask(6 * GB, &unified(), Some(&[llm("Qwen4", "gpu", true)]));
        assert_eq!(p["strategy"], "wait", "{p}");
        assert_eq!(p["models"][0]["busy"], true);
    }

    #[test]
    fn a_job_that_fits_touches_nothing() {
        let p = ask(4 * GB, &unified(), Some(&[llm("Qwen4", "gpu", false)]));
        assert_eq!(
            (&p["fits"], &p["strategy"]),
            (&json!(true), &json!("none")),
            "{p}"
        );
        assert!(p["models"].is_null());
    }

    #[test]
    fn discrete_memory_demotes_and_an_unknown_kind_picks_nothing() {
        let mut m = json!({ "gpus": [{ "kind": "discrete", "free_mib": 2_150 }] });
        let on = [llm("Qwen4", "gpu", true)];
        assert_eq!(ask(6 * GB, &m, Some(&on))["strategy"], "demote");
        m["gpus"][0]["kind"] = Value::Null;
        let p = ask(6 * GB, &m, Some(&on));
        assert_eq!(p["strategy"], "unknown", "{p}");
        assert!(p["models"].is_null(), "{p}");
    }

    #[test]
    fn what_cannot_be_read_is_unknown_with_a_reason() {
        let blind = Inputs {
            need: GB,
            memory: None,
            free_bytes: None,
            evictable: 0,
            residents: None,
        };
        let p = plan(&blind);
        assert!(p["fits"].is_null() && p["why"].is_string(), "{p}");
        assert_eq!(p["strategy"], "unknown");
        let p = ask(6 * GB, &unified(), None);
        assert_eq!(
            (&p["fits"], &p["strategy"]),
            (&json!(false), &json!("unknown")),
            "{p}"
        );
        let p = ask(6 * GB, &unified(), Some(&[]));
        assert_eq!(
            (&p["fits"], &p["strategy"]),
            (&json!(false), &json!("none")),
            "{p}"
        );
    }

    #[test]
    fn ollama_models_count_as_room_the_job_frees_itself() {
        let m = unified();
        let p = plan(&Inputs {
            need: 6 * GB,
            memory: Some(&m),
            free_bytes: None,
            evictable: 5 * GB,
            residents: Some(&[llm("Qwen4", "gpu", false)]),
        });
        assert_eq!(p["strategy"], "evict", "{p}");
    }
}
