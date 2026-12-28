//! Provenance v1: one record per generated output (studio-asset-pipeline
//! design D5). `image.generate` (engine sd.cpp) and `studio.run_workflow`
//! (engine comfyui) write the same schema, `<output>.provenance.json`
//! beside each file, and return the same object in the result.
//!
//! 1996-pvpr (Kumbia catalogue): the record also names the `tool` that wrote
//! it, the `output_sha256` of the file it describes, when it was written
//! (`at`), and its `parents`: the sha256 of each input's own sidecar
//! (`<input>.provenance.json`, or `.finish.json` for a finished file), so a
//! multi-stage chain (generate -> finish -> pack) resolves sidecar to sidecar
//! across tools. Additive: the schema name stays v1.
//! @trace order:1956-x7xp (spec: openspec/changes/studio-asset-pipeline, not yet archived)
#![cfg_attr(not(test), allow(dead_code))]

use std::path::Path;

use serde_json::{Value, json};

use crate::imagegen_models::ModelFile;

pub const SCHEMA: &str = "tillandsias.provenance/v1";

/// The studio's ComfyUI pin. A test keeps these equal to the Containerfile's
/// `ARG COMFYUI_REF` / `ARG COMFYUI_SHA` (images/imagegen-studio/Containerfile).
pub const COMFYUI_REF: &str = "v0.40.0";
pub const COMFYUI_SHA: &str = "3541246a9c997f4b8c32f9f88f3c985d02021c79";

/// The sd.cpp pin, `ARG SDCPP_TAG` in images/imagegen/Containerfile.
pub const SDCPP_TAG: &str = "master-1015-e41fbcf";

/// Which engine drew the output.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Engine {
    /// sd.cpp at its Containerfile tag.
    SdCpp,
    /// ComfyUI at the pinned ref, with the custom-node packages (name, commit).
    ComfyUi { nodes: Vec<(String, String)> },
    /// CorridorKey 2.0 infer.py at the pinned upstream commit (1956-ucix,
    /// design D9); `upstream` is the repository, `commit` its 40-hex sha.
    CorridorKey {
        upstream: &'static str,
        commit: &'static str,
    },
    /// 2055-grzz: the audio studio appliance. `versions` is what audio-tool
    /// reports for itself and every tool it ran (ffmpeg, sox, rubberband and
    /// the Python stack); `op` and `params` are the call's.
    AudioStudio {
        versions: Value,
        op: String,
        params: Value,
    },
}

impl Engine {
    fn to_json(&self) -> Value {
        match self {
            Engine::SdCpp => {
                json!({ "name": "sd.cpp", "ref": SDCPP_TAG, "sha": null, "nodes": [] })
            }
            Engine::ComfyUi { nodes } => json!({
                "name": "comfyui", "ref": COMFYUI_REF, "sha": COMFYUI_SHA,
                "nodes": nodes.iter().map(|(n, c)| json!({ "name": n, "commit": c })).collect::<Vec<_>>(),
            }),
            Engine::CorridorKey { upstream, commit } => json!({
                "name": "corridorkey", "ref": upstream, "sha": commit, "nodes": [],
            }),
            Engine::AudioStudio {
                versions,
                op,
                params,
            } => json!({
                "name": "audio-studio", "ref": versions["audio_tool"], "sha": null, "nodes": [],
                "versions": versions, "op": op, "params": params,
            }),
        }
    }
}

/// One named input file and its digest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Input {
    pub name: String,
    /// The path as the forge sees it.
    pub path: String,
    pub sha256: String,
}

/// Everything a record carries besides the output itself.
#[derive(Debug, Clone, PartialEq)]
pub struct Record {
    /// 1996-pvpr: the tool that wrote the output (`studio.run_workflow`, ...).
    pub tool: &'static str,
    /// 1996-pvpr: sha256 of each input's own sidecar ([`parent_of`]).
    pub parents: Vec<String>,
    pub engine: Engine,
    /// `(path, sha256)` of the workflow; `None` for sd.cpp.
    pub workflow: Option<(String, String)>,
    pub models: Vec<ModelFile>,
    pub inputs: Vec<Input>,
    /// The seed a sampler actually received; `None` when no node took one (3034-i563:
    /// a record never names a seed nothing used).
    pub seed: Option<u64>,
    pub prompt: String,
    pub negative_prompt: String,
    pub tier: Option<String>,
    /// `cuda`, `cpu`, `vulkan`, `mixed`, ...
    pub placement: String,
    /// `(path, sha256)` of the family spec, when one was given.
    pub family: Option<(String, String)>,
    /// D6: acknowledgement ids admitting each of `models`, in order, when
    /// the weights are restricted (1956-ucix); `None` for permissive rows.
    pub consent: Option<Vec<String>>,
    /// The engine's command-line arguments, for a CLI engine (1956-ucix).
    pub cli: Option<Vec<String>>,
}

impl Record {
    pub fn to_json(&self) -> Value {
        json!({
            "schema": SCHEMA,
            "tool": self.tool,
            "parents": self.parents,
            "pipelineVersion": crate::VERSION.trim(),
            "engine": self.engine.to_json(),
            "workflow": self.workflow.as_ref().map(|(p, s)| json!({ "path": p, "sha256": s })),
            "models": self.models.iter().enumerate().map(|(i, m)| json!({
                "file": m.cache_name(), "repo": m.repo, "revision": m.revision,
                "sha256": m.sha256, "licence": m.licence,
                "consent": self.consent.as_ref().and_then(|c| c.get(i)),
            })).collect::<Vec<_>>(),
            "cli": self.cli,
            "inputs": self.inputs.iter().map(|i| json!({
                "name": i.name, "path": i.path, "sha256": i.sha256,
            })).collect::<Vec<_>>(),
            "seed": self.seed,
            "prompt": self.prompt,
            "negative_prompt": self.negative_prompt,
            "tier": self.tier,
            "placement": self.placement,
            "family": self.family.as_ref().map(|(p, s)| json!({
                "path": p, "sha256": s, "contract": "1935-k2ib/v1",
            })),
        })
    }

    /// Write `<output>.provenance.json` beside `output` (a host path) and
    /// return the record. The sidecar's name keeps the output's extension:
    /// `0000.png` → `0000.png.provenance.json`.
    pub fn write_beside(&self, output: &Path) -> Result<Value, String> {
        let mut v = self.to_json();
        // 1996-pvpr: what this record describes, and when.
        v["output_sha256"] = json!(sha256_file(output).ok());
        v["at"] = json!(chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true));
        let side = sidecar_path(output);
        std::fs::write(&side, serde_json::to_vec_pretty(&v).unwrap_or_default())
            .map_err(|e| format!("engine_failed: {}: {e}", side.display()))?;
        Ok(v)
    }
}

/// 1996-pvpr: the parent link for an input file: the sha256 of its own
/// sidecar, `<input>.provenance.json` (generate, run_workflow) or
/// `<input stem>.finish.json` (finish_pixels). `None` for a hand-made input.
pub fn parent_of(input: &Path) -> Option<String> {
    let finish = input.with_extension("finish.json");
    [sidecar_path(input), finish]
        .iter()
        .find(|p| p.is_file())
        .and_then(|p| sha256_file(p).ok())
}

/// 1996-pvpr: the parents of a set of input files, in order, deduplicated.
pub fn parents_of<'a>(inputs: impl IntoIterator<Item = &'a Path>) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for p in inputs {
        if let Some(sha) = parent_of(p)
            && !out.contains(&sha)
        {
            out.push(sha);
        }
    }
    out
}

/// `<output>.provenance.json`.
pub fn sidecar_path(output: &Path) -> std::path::PathBuf {
    let mut name = output
        .file_name()
        .map(|n| n.to_os_string())
        .unwrap_or_default();
    name.push(".provenance.json");
    output.with_file_name(name)
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    format!("{:x}", Sha256::digest(bytes))
}

pub fn sha256_file(path: &Path) -> Result<String, String> {
    std::fs::read(path)
        .map(|b| sha256_hex(&b))
        .map_err(|e| format!("{}: {e}", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn containerfile_arg(rel: &str, arg: &str) -> String {
        // Read at run time (1590-j20f: never compile-time env!).
        let root = std::path::PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("../..");
        let text = std::fs::read_to_string(root.join(rel)).unwrap();
        text.lines()
            .find_map(|l| l.trim().strip_prefix(&format!("ARG {arg}=")))
            .unwrap_or_else(|| panic!("{rel} has no ARG {arg}"))
            .trim()
            .to_string()
    }

    /// D5: the engine pins in the record are the Containerfiles' pins.
    #[test]
    fn provenance_engine_pins_match_the_containerfiles() {
        assert_eq!(
            containerfile_arg("images/imagegen-studio/Containerfile", "COMFYUI_SHA"),
            COMFYUI_SHA
        );
        assert_eq!(
            containerfile_arg("images/imagegen-studio/Containerfile", "COMFYUI_REF"),
            COMFYUI_REF
        );
        assert_eq!(
            containerfile_arg("images/imagegen/Containerfile", "SDCPP_TAG"),
            SDCPP_TAG
        );
    }

    #[test]
    fn a_record_is_written_beside_its_output_with_the_crate_version() {
        let dir = tempfile::tempdir_in(std::env::current_exe().unwrap().parent().unwrap()).unwrap();
        let out = dir.path().join("0000.png");
        std::fs::write(&out, b"png").unwrap();
        let rec = Record {
            engine: Engine::SdCpp,
            workflow: None,
            models: vec![],
            inputs: vec![],
            seed: Some(7),
            prompt: "a fox".into(),
            negative_prompt: String::new(),
            tier: Some("I0".into()),
            placement: "cuda".into(),
            family: None,
            consent: None,
            cli: None,
            tool: "image.generate",
            parents: vec![],
        };
        let v = rec.write_beside(&out).unwrap();
        assert_eq!(v["schema"], SCHEMA);
        assert_eq!(v["pipelineVersion"], crate::VERSION.trim());
        assert_eq!(v["engine"]["name"], "sd.cpp");
        assert_eq!(v["engine"]["ref"], SDCPP_TAG);
        let side = dir.path().join("0000.png.provenance.json");
        let on_disk: Value = serde_json::from_slice(&std::fs::read(side).unwrap()).unwrap();
        assert_eq!(on_disk, v);
    }
}
