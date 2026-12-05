//! 2568-tyqn: an educated guess, before work starts, of how this host will
//! respond to a local-model load: whether it fits, what it would push out,
//! how long it would wait, and how fast it loads and runs, with the basis.
//!
//! Pure over its inputs: the measured table (`forecast_table.toml`), this
//! host's GPU id, the free device memory, the Lemonade residents and the
//! admission state. Nothing polls; `gpu.forecast` samples on the call.
//!
//! @trace order:2568-tyqn, order:2568-ghcn, order:2568-rnzy

use std::collections::BTreeMap;

use serde::Deserialize;

const TABLE_TOML: &str = include_str!("forecast_table.toml");

#[derive(Clone, Debug, Deserialize)]
pub struct Measured {
    pub load_s: f64,
    pub tok_s: Option<f64>,
    pub docs_s: Option<f64>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Row {
    pub model: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub size_gib: f64,
    pub gpu: String,
    pub by_backend: BTreeMap<String, Measured>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Gpu {
    pub pci_device: String,
    pub name: String,
    /// The cheatsheet whose measurement the GPU's rows transcribe.
    #[serde(default)]
    pub source: String,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Table {
    pub gpu: Vec<Gpu>,
    pub row: Vec<Row>,
}

pub fn table() -> Table {
    toml::from_str(TABLE_TOML).expect("forecast_table.toml parses")
}

/// This host's amdgpu PCI device ids ("0x1900"), from a sysfs root.
pub fn gpu_ids_at(sys: &std::path::Path) -> Vec<String> {
    let Ok(cards) = std::fs::read_dir(sys.join("class/drm")) else {
        return vec![];
    };
    let mut ids: Vec<String> = cards
        .flatten()
        .filter(|c| {
            let n = c.file_name().to_string_lossy().into_owned();
            n.starts_with("card") && !n.contains('-')
        })
        .filter_map(|c| std::fs::read_to_string(c.path().join("device/device")).ok())
        .map(|s| s.trim().to_ascii_lowercase())
        .collect();
    ids.sort();
    ids.dedup();
    ids
}

/// What the forecast is asked about, and what it can see.
pub struct Inputs<'a> {
    pub model: &'a str,
    /// The llama.cpp backend in use (from Lemonade), if known.
    pub backend: Option<&'a str>,
    pub gpu_ids: &'a [String],
    pub free_bytes: Option<u64>,
    /// The admission answer for this load, already decided (a dry run).
    pub advice: &'a crate::load_admission::Advice,
}

pub fn forecast(t: &Table, i: &Inputs) -> serde_json::Value {
    let row = t
        .row
        .iter()
        .find(|r| r.model == i.model && i.gpu_ids.contains(&r.gpu));
    let (confidence, expected, basis) = match row {
        None => ("unknown", serde_json::Value::Null, serde_json::Value::Null),
        Some(r) => {
            let gpu = t.gpu.iter().find(|g| g.pci_device == r.gpu);
            let gpu_name = gpu.map_or(r.gpu.as_str(), |g| g.name.as_str());
            let source = gpu.map_or("", |g| g.source.as_str());
            match i.backend.and_then(|b| r.by_backend.get(b).map(|m| (b, m))) {
                Some((b, m)) => (
                    "measured",
                    serde_json::json!({ "load_s": m.load_s, "tok_s": m.tok_s, "docs_s": m.docs_s }),
                    serde_json::json!({ "gpu": gpu_name, "backend": b, "source": source }),
                ),
                None => {
                    // Backend unknown or unmeasured: the range across measured backends.
                    let ms: Vec<&Measured> = r.by_backend.values().collect();
                    let lo = ms.iter().map(|m| m.load_s).fold(f64::INFINITY, f64::min);
                    let hi = ms.iter().map(|m| m.load_s).fold(0.0, f64::max);
                    (
                        "interpolated",
                        serde_json::json!({ "load_s_range": [lo, hi] }),
                        serde_json::json!({ "gpu": gpu_name, "backends": r.by_backend.keys().collect::<Vec<_>>(), "source": source }),
                    )
                }
            }
        }
    };
    let fits = match (row, i.free_bytes) {
        (Some(r), Some(free)) => {
            serde_json::json!((r.size_gib * (1u64 << 30) as f64) as u64 <= free)
        }
        _ => serde_json::Value::Null,
    };
    let (would_evict, would_wait) = match i.advice {
        crate::load_admission::Advice::Admit { evicts } => (evicts.clone(), 0),
        crate::load_admission::Advice::Busy { retry_after, .. } => {
            (None, retry_after.as_secs().max(1))
        }
    };
    serde_json::json!({
        "model": i.model,
        "type": row.map(|r| r.kind.as_str()),
        "fits": fits,
        "would_evict": would_evict,
        "would_wait_seconds": would_wait,
        "expected": expected,
        "confidence": confidence,
        "basis": basis,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::load_admission::Advice;
    use std::time::Duration;

    const GIB: u64 = 1 << 30;

    #[test]
    fn the_table_parses_and_every_row_names_a_known_gpu() {
        let t = table();
        assert!(!t.row.is_empty());
        for r in &t.row {
            assert!(
                t.gpu.iter().any(|g| g.pci_device == r.gpu),
                "{} names unknown gpu {}",
                r.model,
                r.gpu
            );
            assert!(!r.by_backend.is_empty());
        }
    }

    /// The 2568-tyqn exit criterion, with fixtures: the embedder resident and
    /// its slot full, gpt-oss-20b on memo's 780M with Vulkan.
    #[test]
    fn a_measured_forecast_names_the_eviction_and_the_load_time() {
        let ids = vec!["0x1900".to_string()];
        let advice = Advice::Admit {
            evicts: Some("Qwen3-Embedding-0.6B-GGUF".into()),
        };
        let f = forecast(
            &table(),
            &Inputs {
                model: "gpt-oss-20b-mxfp4-GGUF",
                backend: Some("vulkan"),
                gpu_ids: &ids,
                free_bytes: Some(25 * GIB),
                advice: &advice,
            },
        );
        assert_eq!(f["fits"], true, "{f}");
        assert_eq!(f["would_evict"], "Qwen3-Embedding-0.6B-GGUF");
        assert_eq!(f["confidence"], "measured");
        assert_eq!(f["expected"]["load_s"], 3.1);
        assert_eq!(f["basis"]["backend"], "vulkan");
    }

    /// 2612-t3ph: doris's Radeon 890M (0x150e) rows answer from doris's own
    /// measurement and cite it; the 780M's numbers are never borrowed.
    #[test]
    fn an_890m_forecast_uses_doris_rows_and_cites_its_benchmark() {
        let ids = vec!["0x150e".to_string()];
        let advice = Advice::Admit { evicts: None };
        let f = forecast(
            &table(),
            &Inputs {
                model: "Qwen3-4B-Instruct-2507-GGUF",
                backend: Some("vulkan"),
                gpu_ids: &ids,
                free_bytes: Some(25 * GIB),
                advice: &advice,
            },
        );
        assert_eq!(f["confidence"], "measured", "{f}");
        assert_eq!(f["expected"]["load_s"], 5.2);
        assert_eq!(f["expected"]["tok_s"], 24.5);
        assert_eq!(
            f["basis"]["source"],
            "cheatsheets/runtime/lemonade-role-model-benchmark.md"
        );
        let memo = forecast(
            &table(),
            &Inputs {
                model: "gpt-oss-20b-mxfp4-GGUF",
                backend: Some("vulkan"),
                gpu_ids: &["0x1900".to_string()],
                free_bytes: None,
                advice: &advice,
            },
        );
        assert_eq!(
            memo["basis"]["source"],
            "cheatsheets/runtime/lemonade-linux-igpu-benchmark.md"
        );
    }

    #[test]
    fn every_gpu_names_the_benchmark_its_rows_came_from() {
        for g in &table().gpu {
            assert!(g.source.starts_with("cheatsheets/"), "{}", g.pci_device);
        }
    }

    #[test]
    fn unknown_backend_is_interpolated_unknown_host_is_unknown_and_busy_waits() {
        let ids = vec!["0x1900".to_string()];
        let busy = Advice::Busy {
            reason: "load_floor: x",
            retry_after: Duration::from_secs(17),
        };
        let f = forecast(
            &table(),
            &Inputs {
                model: "Qwen3-4B-Instruct-2507-GGUF",
                backend: None,
                gpu_ids: &ids,
                free_bytes: Some(GIB),
                advice: &busy,
            },
        );
        assert_eq!(f["confidence"], "interpolated");
        assert_eq!(
            f["expected"]["load_s_range"],
            serde_json::json!([5.1, 13.3])
        );
        assert_eq!(f["fits"], false, "2.3 GiB does not fit in 1 GiB");
        assert_eq!(f["would_wait_seconds"], 17);
        let other = vec!["0x150e".to_string()];
        let f = forecast(
            &table(),
            &Inputs {
                model: "Qwen3-4B-Instruct-2507-GGUF",
                backend: Some("vulkan"),
                gpu_ids: &other,
                free_bytes: None,
                advice: &Advice::Admit { evicts: None },
            },
        );
        assert_eq!(
            f["confidence"], "unknown",
            "a row from another GPU is never passed off as this host's"
        );
        assert!(f["fits"].is_null());
    }

    #[test]
    fn gpu_ids_come_from_cards_not_connectors() {
        let d = tempfile::tempdir().unwrap();
        for (c, id) in [("card1", Some("0x1900\n")), ("card1-eDP-1", None)] {
            let dev = d.path().join("class/drm").join(c).join("device");
            std::fs::create_dir_all(&dev).unwrap();
            if let Some(id) = id {
                std::fs::write(dev.join("device"), id).unwrap();
            }
        }
        assert_eq!(gpu_ids_at(d.path()), vec!["0x1900".to_string()]);
    }
}
