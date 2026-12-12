//! Order 2778-dy4p (openspec change `local-experts-router-pipeline`, task 2.4;
//! FORGE-ROUTER-8): the HOST-side [`ModelInventory`] the Local Router plans
//! with. It answers one question per catalog model: is it on disk?
//!
//! Sources, each read once per `--experts-plan`, each behind a pure parser so
//! tests feed fixtures:
//! - the host Lemonade's `GET /api/v1/models` (every row it lists, unless the
//!   row says `downloaded: false`);
//! - the inference container's ollama `GET /api/tags` (`models[].name`).
//!
//! Neither source answering means "not asked": every model is
//! [`Availability::Unknown`] and the plan sizes as before. A source that
//! answered and does not list a model makes it [`Availability::NeedsDownload`],
//! which the plan reports with the catalog's download size
//! (`Plan.needs_download`). NOTHING here pulls, and nothing here accepts a
//! licence: the download, and any licence outside the permissive list, are the
//! operator's decision. Licence filtering happens in the pure plan, from each
//! candidate's licence class, before ranking.
//!
//! @trace order:2778-dy4p, order:2778-66qw, spec:inference-policy-router

use std::collections::BTreeSet;
use tillandsias_core::experts_probe::ProbeCache;
use tillandsias_core::experts_rungs::{
    Availability, Candidate, CatalogRole, ModelInventory, PresentKind, PresentModel,
    default_catalog, with_present,
};

/// What the host has on disk, from the sources that answered.
#[derive(Debug, Clone, Default, PartialEq)]
pub(crate) struct HostInventory {
    /// Lower-cased model ids any answering source listed.
    present: BTreeSet<String>,
    /// Which sources answered (`lemonade`, `ollama`).
    pub(crate) sources: Vec<&'static str>,
    /// 2844-8bbc: the Lemonade rows on disk, with kind and size, for
    /// [`with_present`].
    pub(crate) rows: Vec<PresentModel>,
}

impl HostInventory {
    /// From the raw bodies; `None` is a source that did not answer.
    pub(crate) fn from_bodies(lemonade_models: Option<&str>, ollama_tags: Option<&str>) -> Self {
        let mut inv = HostInventory::default();
        if let Some(ids) = lemonade_models.and_then(parse_lemonade_models) {
            inv.sources.push("lemonade");
            inv.present.extend(ids);
            inv.rows = lemonade_models
                .and_then(parse_lemonade_present)
                .unwrap_or_default();
        }
        if let Some(ids) = ollama_tags.and_then(parse_ollama_tags) {
            inv.sources.push("ollama");
            inv.present.extend(ids);
        }
        inv
    }

    /// 2844-8bbc: the catalog the plan ranks: the compiled-in candidates plus
    /// every present Lemonade model they do not name (see [`with_present`] for
    /// the rule). A measured claim is the best decode speed of an agreeing
    /// probe record for that id, from `cache`.
    pub(crate) fn catalog(&self, cache: &ProbeCache) -> Vec<Candidate> {
        let rows: Vec<PresentModel> = self
            .rows
            .iter()
            .cloned()
            .map(|mut r| {
                r.measured_decode_tps = cache
                    .records
                    .iter()
                    .filter(|x| x.key.model.eq_ignore_ascii_case(&r.id) && x.agrees())
                    .filter_map(|x| x.decode_tps)
                    .reduce(f64::max);
                r
            })
            .collect();
        with_present(&default_catalog(), &rows)
    }

    /// The report section: which sources answered and how many models each
    /// listed in total.
    pub(crate) fn report(&self) -> serde_json::Value {
        serde_json::json!({
            "sources": self.sources,
            "models_on_disk": self.present.len(),
            "pulls": "host: a permissive model that fits downloads in the background; a gated or non-permissive one stays needs-download until the operator decides",
        })
    }
}

impl ModelInventory for HostInventory {
    fn availability(&self, id: &str) -> Availability {
        if self.sources.is_empty() {
            Availability::Unknown
        } else if self.present.contains(&id.to_ascii_lowercase()) {
            Availability::OnDisk
        } else {
            Availability::NeedsDownload
        }
    }
}

/// Lemonade `GET /api/v1/models`: `{"data":[{"id", "downloaded"?}]}`. A row
/// with `downloaded: false` is a catalog entry, not a file on disk.
pub(crate) fn parse_lemonade_models(body: &str) -> Option<Vec<String>> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let rows = v.get("data")?.as_array()?;
    Some(
        rows.iter()
            .filter(|r| r.get("downloaded").and_then(|d| d.as_bool()) != Some(false))
            .filter_map(|r| r.get("id").and_then(|i| i.as_str()))
            .map(str::to_ascii_lowercase)
            .collect(),
    )
}

/// 2844-8bbc: the on-disk Lemonade rows as [`PresentModel`]s. Kind from the
/// row's `type` or `labels`, else the catalog's role for that id, else the
/// name (`embed` is an embedder, `rerank` is neither). Size from `size`
/// (bytes, or GB when under a million).
pub(crate) fn parse_lemonade_present(body: &str) -> Option<Vec<PresentModel>> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let rows = v.get("data")?.as_array()?;
    let cat = default_catalog();
    Some(
        rows.iter()
            .filter(|r| r.get("downloaded").and_then(|d| d.as_bool()) != Some(false))
            .filter_map(|r| {
                let id = r.get("id")?.as_str()?.to_string();
                let labels: Vec<String> = r
                    .get("labels")
                    .and_then(|l| l.as_array())
                    .map(|l| {
                        l.iter()
                            .filter_map(|x| x.as_str().map(str::to_ascii_lowercase))
                            .collect()
                    })
                    .unwrap_or_default();
                let ty = r
                    .get("type")
                    .and_then(|t| t.as_str())
                    .map(str::to_ascii_lowercase);
                Some(PresentModel {
                    kind: present_kind(&id, ty.as_deref(), &labels, &cat),
                    size_bytes: r.get("size").and_then(|s| s.as_f64()).map(|s| {
                        if s < 1_000_000.0 {
                            (s * 1e9) as u64
                        } else {
                            s as u64
                        }
                    }),
                    measured_decode_tps: None,
                    id,
                })
            })
            .collect(),
    )
}

fn present_kind(id: &str, ty: Option<&str>, labels: &[String], cat: &[Candidate]) -> PresentKind {
    let from_tag = |t: &str| match t {
        "embedding" | "embeddings" => Some(PresentKind::Embedding),
        "llm" => Some(PresentKind::Chat),
        "reranking" | "reranker" | "image" | "tts" | "transcription" | "classification"
        | "audio" => Some(PresentKind::Other),
        _ => None,
    };
    if let Some(k) = ty.and_then(from_tag) {
        return k;
    }
    if let Some(k) = labels.iter().find_map(|l| match from_tag(l) {
        Some(PresentKind::Chat) => None,
        k => k,
    }) {
        return k;
    }
    if let Some(c) = cat.iter().find(|c| c.id.eq_ignore_ascii_case(id)) {
        return match c.role {
            CatalogRole::Embedder => PresentKind::Embedding,
            _ => PresentKind::Chat,
        };
    }
    let lower = id.to_ascii_lowercase();
    if lower.contains("rerank") {
        PresentKind::Other
    } else if lower.contains("embed") {
        PresentKind::Embedding
    } else {
        PresentKind::Chat
    }
}

/// ollama `GET /api/tags`: `{"models":[{"name"}]}`.
pub(crate) fn parse_ollama_tags(body: &str) -> Option<Vec<String>> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let rows = v.get("models")?.as_array()?;
    Some(
        rows.iter()
            .filter_map(|r| r.get("name").and_then(|i| i.as_str()))
            .map(str::to_ascii_lowercase)
            .collect(),
    )
}

/// Read both sources on this host. Read-only GETs; a source that does not
/// answer is left out.
pub(crate) fn read_host_inventory() -> HostInventory {
    let lemonade = crate::lemonade_host::http_call(
        crate::lemonade_host::PROBE_HOST,
        crate::lemonade_host::PROBE_PORT,
        "GET",
        "/api/v1/models",
        None,
        std::time::Duration::from_secs(5),
    )
    .ok()
    .filter(|(c, _)| *c == 200)
    .map(|(_, b)| b);
    let ollama = crate::accel_probe::resolve_inference_container().and_then(|c| {
        crate::accel_probe::inference_container_exec(
            &c,
            &[
                "curl",
                "-fsS",
                "--max-time",
                "2",
                "http://localhost:11434/api/tags",
            ],
        )
    });
    HostInventory::from_bodies(lemonade.as_deref(), ollama.as_deref())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lemonade_rows_marked_not_downloaded_are_not_on_disk() {
        let body = r#"{"data":[{"id":"Qwen3-1.7B-GGUF","downloaded":true},{"id":"Qwen3.5-2B-GGUF","downloaded":false},{"id":"nomic-embed-text-v1-GGUF"}]}"#;
        let inv = HostInventory::from_bodies(Some(body), None);
        assert_eq!(inv.sources, vec!["lemonade"]);
        assert_eq!(inv.availability("Qwen3-1.7B-GGUF"), Availability::OnDisk);
        assert_eq!(
            inv.availability("nomic-embed-text-v1-GGUF"),
            Availability::OnDisk
        );
        assert_eq!(
            inv.availability("Qwen3.5-2B-GGUF"),
            Availability::NeedsDownload
        );
    }

    #[test]
    fn ollama_tags_count_as_on_disk() {
        let inv = HostInventory::from_bodies(None, Some(r#"{"models":[{"name":"qwen3:4b"}]}"#));
        assert_eq!(inv.sources, vec!["ollama"]);
        assert_eq!(inv.availability("qwen3:4b"), Availability::OnDisk);
        assert_eq!(
            inv.availability("Qwen3-1.7B-GGUF"),
            Availability::NeedsDownload
        );
    }

    #[test]
    fn no_source_answering_is_unknown_not_missing() {
        let inv = HostInventory::from_bodies(None, Some("not json"));
        assert!(inv.sources.is_empty());
        assert_eq!(inv.availability("Qwen3-1.7B-GGUF"), Availability::Unknown);
    }
}

#[cfg(test)]
#[path = "experts_present_tests.rs"]
mod present_tests;
