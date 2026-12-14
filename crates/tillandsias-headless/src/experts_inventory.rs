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
//! Order 2809-hhbn adds a third, file-only source: a known embedder whose
//! bytes are already in the host's HF cache or ollama store counts as on disk
//! (`present-on-disk:<source>:<path>`), so Local Experts uses what the operator
//! already has. Only ids in [`ON_DISK_MODELS`] are looked for, only when their
//! licence class is admitted, and only when the blob's sha256 matches the pin.
//! The scan reads directory entries and manifests; it never hashes, fetches or
//! pulls.
//!
//! @trace order:2778-dy4p, order:2778-66qw, order:2809-hhbn, spec:inference-policy-router

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use tillandsias_core::experts_probe::ProbeCache;
use tillandsias_core::experts_rungs::{
    Availability, Candidate, CatalogRole, ModelInventory, PresentKind, PresentModel,
    default_catalog, licence_admits, with_present,
};

/// 2809-hhbn: a catalog model that may already be on disk under another tool's
/// store. `sha256` pins the exact GGUF bytes, so an HF copy and an ollama copy
/// of the same file are one model, checked rather than inferred from a name.
pub(crate) struct OnDiskModel {
    /// The catalog id (experts_rungs::default_catalog).
    pub id: &'static str,
    /// Licence class, `open:<spdx>` or `gated:<name>`; [`licence_admits`] decides.
    pub licence: &'static str,
    /// HF hub cache directory name (`models--<org>--<repo>`).
    pub hf_repo: &'static str,
    /// ollama manifest path under `library/` (`<name>/<tag>`).
    pub ollama: &'static str,
    /// sha256 of the GGUF blob, matched against the store's content-addressed
    /// blob NAME (ollama `sha256-<hex>`, HF `blobs/<hex>`); the weights are
    /// never re-hashed, so a scan on every launch stays cheap.
    pub sha256: &'static str,
    /// Exact byte size of the blob: a cheap guard that the named blob is whole.
    pub size: u64,
}

/// 2809-hhbn: the models looked for on disk. Pins only what has been measured:
/// Qwen3-Embedding-0.6B Q8_0 is the same blob in the HF cache and in ollama's
/// qwen3-embedding:0.6b (measured on tlatoanis-macbook-air 2026-12-11).
pub(crate) const ON_DISK_MODELS: &[OnDiskModel] = &[OnDiskModel {
    id: "Qwen3-Embedding-0.6B-GGUF",
    licence: "open:apache-2.0",
    hf_repo: "models--Qwen--Qwen3-Embedding-0.6B-GGUF",
    ollama: "qwen3-embedding/0.6b",
    sha256: "06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439",
    size: 639_150_592,
}];

/// A pinned model found on disk: which store and the file to register.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct OnDiskHit {
    pub id: String,
    pub source: &'static str,
    pub path: PathBuf,
}

/// 2809-hhbn: find each admitted, pinned model in the ollama store, then the
/// HF cache (the order the router prefers), first hit per id. `None` roots
/// are stores this host does not have.
pub(crate) fn scan_on_disk(
    table: &[OnDiskModel],
    ollama_models: Option<&Path>,
    hf_hub: Option<&Path>,
) -> Vec<OnDiskHit> {
    let mut hits = Vec::new();
    for m in table {
        if !licence_admits(m.licence) {
            continue;
        }
        let hit = ollama_models
            .and_then(|root| ollama_blob(root, m))
            .map(|p| ("ollama-store", p))
            .or_else(|| {
                hf_hub
                    .and_then(|root| hf_blob(root, m))
                    .map(|p| ("hf-cache", p))
            });
        if let Some((source, path)) = hit {
            hits.push(OnDiskHit {
                id: m.id.to_string(),
                source,
                path,
            });
        }
    }
    hits
}

fn ollama_blob(root: &Path, m: &OnDiskModel) -> Option<PathBuf> {
    let man = root
        .join("manifests/registry.ollama.ai/library")
        .join(m.ollama);
    let v: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(man).ok()?).ok()?;
    let want = format!("sha256:{}", m.sha256);
    v.get("layers")?.as_array()?.iter().find(|l| {
        l.get("mediaType")
            .and_then(|t| t.as_str())
            .is_some_and(|t| t.ends_with(".model"))
            && l.get("digest").and_then(|d| d.as_str()) == Some(want.as_str())
    })?;
    let blob = root.join("blobs").join(format!("sha256-{}", m.sha256));
    whole(&blob, m).then_some(blob)
}

/// The blob is a file of exactly the pinned size.
fn whole(blob: &Path, m: &OnDiskModel) -> bool {
    std::fs::metadata(blob).is_ok_and(|md| md.is_file() && md.len() == m.size)
}

/// The HF cache names each blob by its sha256 and points snapshot files at it,
/// so the pin is checked by the blob's name, without reading the weights.
fn hf_blob(root: &Path, m: &OnDiskModel) -> Option<PathBuf> {
    let blob = root.join(m.hf_repo).join("blobs").join(m.sha256);
    if !whole(&blob, m) {
        return None;
    }
    for snap in std::fs::read_dir(root.join(m.hf_repo).join("snapshots"))
        .ok()?
        .flatten()
    {
        for f in std::fs::read_dir(snap.path()).ok()?.flatten() {
            let p = f.path();
            if p.extension().is_some_and(|e| e == "gguf")
                && std::fs::canonicalize(&p).ok() == std::fs::canonicalize(&blob).ok()
            {
                return Some(p);
            }
        }
    }
    None
}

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
    /// 2809-hhbn: pinned models found in a file store; on disk whatever the
    /// API sources say, but not a source (they cover only [`ON_DISK_MODELS`]).
    pub(crate) on_disk: Vec<OnDiskHit>,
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
            "present_on_disk": self.on_disk.iter()
                .map(|h| format!("present-on-disk:{}:{}", h.source, h.path.display()))
                .collect::<Vec<_>>(),
            "pulls": "host: a permissive model that fits downloads in the background; a gated or non-permissive one stays needs-download until the operator decides",
        })
    }
}

impl ModelInventory for HostInventory {
    fn availability(&self, id: &str) -> Availability {
        if self.on_disk.iter().any(|h| h.id.eq_ignore_ascii_case(id)) {
            Availability::OnDisk
        } else if self.sources.is_empty() {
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
    let mut inv = HostInventory::from_bodies(lemonade.as_deref(), ollama.as_deref());
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let ollama_root = std::env::var_os("OLLAMA_MODELS")
        .map(PathBuf::from)
        .or_else(|| home.as_ref().map(|h| h.join(".ollama/models")));
    let hf_root = std::env::var_os("HF_HUB_CACHE")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HF_HOME").map(|h| PathBuf::from(h).join("hub")))
        .or_else(|| home.as_ref().map(|h| h.join(".cache/huggingface/hub")));
    inv.on_disk = scan_on_disk(ON_DISK_MODELS, ollama_root.as_deref(), hf_root.as_deref());
    inv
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

    #[cfg(unix)]
    const SHA: &str = "06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439";

    #[cfg(unix)]
    fn model(licence: &'static str, sha256: &'static str) -> OnDiskModel {
        OnDiskModel {
            id: "Qwen3-Embedding-0.6B-GGUF",
            licence,
            hf_repo: "models--Qwen--Qwen3-Embedding-0.6B-GGUF",
            ollama: "qwen3-embedding/0.6b",
            sha256,
            size: 4, // the fixtures' blobs are b"gguf"
        }
    }

    #[cfg(unix)]
    /// An HF cache holding one blob named `blob_sha`, linked from a snapshot.
    fn hf_cache(blob_sha: &str) -> tempfile::TempDir {
        let d = tempfile::tempdir().unwrap();
        let repo = d.path().join("models--Qwen--Qwen3-Embedding-0.6B-GGUF");
        std::fs::create_dir_all(repo.join("blobs")).unwrap();
        std::fs::create_dir_all(repo.join("snapshots/abc")).unwrap();
        std::fs::write(repo.join("blobs").join(blob_sha), b"gguf").unwrap();
        std::os::unix::fs::symlink(
            format!("../../blobs/{blob_sha}"),
            repo.join("snapshots/abc/Qwen3-Embedding-0.6B-Q8_0.gguf"),
        )
        .unwrap();
        d
    }

    #[cfg(unix)]
    #[test]
    fn a_model_only_in_the_hf_cache_is_on_disk_and_named() {
        let hf = hf_cache(SHA);
        let hits = scan_on_disk(&[model("open:apache-2.0", SHA)], None, Some(hf.path()));
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].source, "hf-cache");
        assert!(
            hits[0]
                .path
                .ends_with("snapshots/abc/Qwen3-Embedding-0.6B-Q8_0.gguf")
        );
        // no API source answered, yet the embedder is on disk
        let inv = HostInventory {
            on_disk: hits,
            ..Default::default()
        };
        assert_eq!(
            inv.availability("Qwen3-Embedding-0.6B-GGUF"),
            Availability::OnDisk
        );
        assert_eq!(inv.availability("Qwen3-1.7B-GGUF"), Availability::Unknown);
        let r = inv.report().to_string();
        assert!(r.contains("present-on-disk:hf-cache:"), "{r}");
    }

    #[cfg(unix)]
    #[test]
    fn a_gated_model_on_disk_is_ignored() {
        let hf = hf_cache(SHA);
        assert!(
            scan_on_disk(&[model("gated:qwen-research", SHA)], None, Some(hf.path())).is_empty()
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_permissive_id_whose_blob_sha_differs_is_ignored() {
        let other = "1111111111111111111111111111111111111111111111111111111111111111";
        let hf = hf_cache(other);
        assert!(scan_on_disk(&[model("open:apache-2.0", SHA)], None, Some(hf.path())).is_empty());
    }

    #[test]
    fn nothing_on_disk_leaves_the_api_answer_unchanged() {
        let empty = tempfile::tempdir().unwrap();
        let hits = scan_on_disk(ON_DISK_MODELS, Some(empty.path()), Some(empty.path()));
        assert!(hits.is_empty());
        let inv = HostInventory {
            on_disk: hits,
            ..HostInventory::from_bodies(Some(r#"{"data":[]}"#), None)
        };
        assert_eq!(
            inv.availability("Qwen3-Embedding-0.6B-GGUF"),
            Availability::NeedsDownload
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_blob_of_the_wrong_size_is_ignored() {
        let hf = hf_cache(SHA);
        let m = OnDiskModel {
            size: 5,
            ..model("open:apache-2.0", SHA)
        };
        assert!(scan_on_disk(&[m], None, Some(hf.path())).is_empty());
    }

    #[cfg(unix)]
    #[test]
    fn the_ollama_copy_of_the_same_blob_wins_and_dedupes_with_hf() {
        let o = tempfile::tempdir().unwrap();
        let man = o
            .path()
            .join("manifests/registry.ollama.ai/library/qwen3-embedding");
        std::fs::create_dir_all(&man).unwrap();
        std::fs::write(
            man.join("0.6b"),
            format!(r#"{{"layers":[{{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:{SHA}"}}]}}"#),
        )
        .unwrap();
        std::fs::create_dir_all(o.path().join("blobs")).unwrap();
        std::fs::write(
            o.path().join("blobs").join(format!("sha256-{SHA}")),
            b"gguf",
        )
        .unwrap();
        let hf = hf_cache(SHA);
        let hits = scan_on_disk(
            &[model("open:apache-2.0", SHA)],
            Some(o.path()),
            Some(hf.path()),
        );
        assert_eq!(hits.len(), 1, "one model, two copies: {hits:?}");
        assert_eq!(hits[0].source, "ollama-store");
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
