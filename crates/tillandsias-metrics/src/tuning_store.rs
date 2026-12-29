//! The durable tuning store (2727-w6xp, lane C of openspec change
//! router-adaptive-runtime-and-ab-testing, task C.1/C.3, exit criterion C2).
//!
//! Layout, all under `<state>/router` (the tray state dir, OUTSIDE git):
//! - `experiments.json`               the coordinator's experiment registry
//! - `verdicts/<verdict_id>.json`     verdict records ([`crate::ab_verdict`])
//! - `tunings/host.json`              the PerHost layer
//! - `tunings/project/<project>.json` the PerProject layers
//!
//! Rules:
//! - OUT OF TREE: [`Store::open`] refuses a root inside a git work tree.
//! - ONE WRITE PATH: a tuning is written only by [`Store::promote`], from a
//!   verdict record in this store whose content still hashes to its id, whose
//!   verdict is `promote`, and whose `expires_at` is in the future. The
//!   tuning carries `verdict_id`, `param_set`, `promoted_at`, `expires_at`.
//! - THE LOADER TRUSTS NOTHING ELSE: [`Store::load_layer`] refuses a tuning
//!   without `verdict_id` or `expires_at`, an expired one, one whose verdict
//!   record is missing, edited or not `promote`, or whose `param_set` is not
//!   the verdict's treatment. A refused layer's digest is `-`.
//!
//! Session tunings never come here: they live in router memory.
//!
//! @trace order:2727-w6xp

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use chrono::{DateTime, Utc};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use crate::ab_verdict::{
    Experiment, Refusal, canonical_json, enabled_experiments, is_token, verdict_id,
};

/// A layer of durable tunings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Layer {
    Host,
    Project(String),
}

/// An admitted durable tuning.
#[derive(Debug, Clone, PartialEq)]
pub struct Tuning {
    pub verdict_id: String,
    pub param_set: String,
    pub expires_at: DateTime<Utc>,
    pub body: Value,
}

/// The store. Opening it checks it is out of tree.
#[derive(Debug, Clone)]
pub struct Store {
    root: PathBuf,
}

fn io_refusal(what: &str, path: &Path, e: &std::io::Error) -> Refusal {
    Refusal::new(
        format!("tuning-store:io:{what}:{:?}", e.kind()),
        format!("{} could not be {what}", path.display()),
        "check the tray state dir is writable and has space, then re-run",
    )
}

fn parse_time(v: Option<&Value>) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(v?.as_str()?)
        .ok()
        .map(|t| t.with_timezone(&Utc))
}

impl Store {
    pub fn open(root: &Path) -> Result<Store, Refusal> {
        std::fs::create_dir_all(root).map_err(|e| io_refusal("created", root, &e))?;
        let root = root
            .canonicalize()
            .map_err(|e| io_refusal("resolved", root, &e))?;
        if let Some(git) = root.ancestors().find(|a| a.join(".git").exists()) {
            return Err(Refusal::new(
                "tuning-store:inside-git-tree",
                format!(
                    "{} is inside the git work tree at {}; durable tunings must never be committable",
                    root.display(),
                    git.display()
                ),
                "use the tray state dir (<state>/router), which is outside every repo",
            ));
        }
        Ok(Store { root })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn verdict_path(&self, id: &str) -> PathBuf {
        self.root.join("verdicts").join(format!("{id}.json"))
    }

    pub fn layer_path(&self, layer: &Layer) -> PathBuf {
        match layer {
            Layer::Host => self.root.join("tunings/host.json"),
            Layer::Project(p) => self.root.join("tunings/project").join(format!("{p}.json")),
        }
    }

    /// Record a verdict (any outcome). Its id must match its content.
    pub fn write_verdict(&self, rec: &Value) -> Result<PathBuf, Refusal> {
        let id = rec
            .get("verdict_id")
            .and_then(Value::as_str)
            .filter(|i| *i == verdict_id(rec))
            .ok_or_else(|| {
                Refusal::new(
                    "tuning-store:verdict-id-mismatch",
                    "the verdict record's verdict_id does not hash from its content",
                    "write only records produced by `tillandsias metrics-verdict`",
                )
            })?
            .to_string();
        let path = self.verdict_path(&id);
        std::fs::create_dir_all(path.parent().expect("verdicts dir"))
            .map_err(|e| io_refusal("created", &path, &e))?;
        let text = serde_json::to_string_pretty(rec).unwrap_or_default() + "\n";
        std::fs::write(&path, text).map_err(|e| io_refusal("written", &path, &e))?;
        Ok(path)
    }

    /// Read a verdict record and check it still hashes to its id.
    pub fn read_verdict(&self, id: &str) -> Result<Value, Refusal> {
        if !is_token(id) {
            return Err(Refusal::new(
                "tuning-store:verdict-id-malformed",
                format!("`{id}` is not a verdict id"),
                "pass the 12-hex verdict_id metrics-verdict printed",
            ));
        }
        let path = self.verdict_path(id);
        let body = std::fs::read_to_string(&path).map_err(|_| {
            Refusal::new(
                format!("tuning-store:no-verdict:{id}"),
                format!("no verdict record {} exists", path.display()),
                "run `tillandsias metrics-verdict <exp>` first; a tuning is written only from a recorded verdict",
            )
        })?;
        let v: Value = serde_json::from_str(&body).map_err(|_| {
            Refusal::new(
                format!("tuning-store:verdict-malformed:{id}"),
                format!("{} is not JSON", path.display()),
                "re-run metrics-verdict to record it again",
            )
        })?;
        if v.get("verdict_id").and_then(Value::as_str) != Some(id) || verdict_id(&v) != id {
            return Err(Refusal::new(
                format!("tuning-store:verdict-edited:{id}"),
                "the verdict record no longer hashes to its verdict_id (it was edited)",
                "re-run metrics-verdict; a hand-edited verdict cannot promote a tuning",
            ));
        }
        Ok(v)
    }

    /// THE write path of a durable tuning: from a `promote` verdict that has
    /// not expired. Anything else is refused with why/remedy.
    pub fn promote(&self, verdict: &str, now: DateTime<Utc>) -> Result<PathBuf, Refusal> {
        let v = self.read_verdict(verdict)?;
        if v.get("verdict").and_then(Value::as_str) != Some("promote") {
            return Err(Refusal::new(
                format!("tuning-store:not-a-promote-verdict:{verdict}"),
                format!(
                    "verdict {verdict} is `{}` ({}); only a promote verdict may write a durable tuning",
                    v.get("verdict").and_then(Value::as_str).unwrap_or("?"),
                    v.get("reason").and_then(Value::as_str).unwrap_or("?")
                ),
                "let the experiment run to its declared horizon and re-run metrics-verdict",
            ));
        }
        let Some(expires) = parse_time(v.get("expires_at")) else {
            return Err(Refusal::new(
                format!("tuning-store:no-expiry:{verdict}"),
                "the promote verdict carries no expires_at",
                "re-run metrics-verdict; every promotion carries an expiry",
            ));
        };
        if expires <= now {
            return Err(Refusal::new(
                format!("tuning-store:verdict-expired:{verdict}"),
                format!("verdict {verdict} expired at {}", expires.to_rfc3339()),
                "re-test: run the experiment again and promote the fresh verdict",
            ));
        }
        let layer = match (
            v.get("scope").and_then(Value::as_str),
            v.get("project").and_then(Value::as_str),
        ) {
            (Some("project"), Some(p)) if is_token(p) => Layer::Project(p.to_string()),
            _ => Layer::Host,
        };
        let tuning = json!({
            "v": 1,
            "verdict_id": verdict,
            "exp": v["exp"],
            "param_set": v["treatment_param_set"],
            "promoted_at": now.to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
            "expires_at": v["expires_at"],
        });
        let path = self.layer_path(&layer);
        std::fs::create_dir_all(path.parent().expect("tunings dir"))
            .map_err(|e| io_refusal("created", &path, &e))?;
        let text = serde_json::to_string_pretty(&tuning).unwrap_or_default() + "\n";
        std::fs::write(&path, text).map_err(|e| io_refusal("written", &path, &e))?;
        Ok(path)
    }

    /// Load one layer, or say why it does not count.
    pub fn load_layer(&self, layer: &Layer, now: DateTime<Utc>) -> Result<Tuning, Refusal> {
        let path = self.layer_path(layer);
        let body = std::fs::read_to_string(&path).map_err(|_| {
            Refusal::new(
                "tuning-store:no-layer",
                format!("{} does not exist", path.display()),
                "nothing to do: the layer falls through to the next one",
            )
        })?;
        let v: Value = serde_json::from_str(&body).map_err(|_| {
            Refusal::new(
                "tuning-store:layer-malformed",
                format!("{} is not JSON", path.display()),
                "delete it; tunings are written only by `metrics-verdict --promote`",
            )
        })?;
        let Some(id) = v.get("verdict_id").and_then(Value::as_str) else {
            return Err(Refusal::new(
                "tuning-store:no-verdict-id",
                format!("{} carries no verdict_id", path.display()),
                "delete it; a durable tuning is written only from a promote verdict (`metrics-verdict <exp> --promote`)",
            ));
        };
        let Some(expires) = parse_time(v.get("expires_at")) else {
            return Err(Refusal::new(
                "tuning-store:no-expiry",
                format!("{} carries no expires_at", path.display()),
                "delete it and promote again; every durable tuning expires",
            ));
        };
        if expires <= now {
            return Err(Refusal::new(
                "tuning-store:expired",
                format!("{} expired at {}", path.display(), expires.to_rfc3339()),
                "re-test: run the experiment again and promote the fresh verdict",
            ));
        }
        let verdict = self.read_verdict(id)?;
        if verdict.get("verdict").and_then(Value::as_str) != Some("promote") {
            return Err(Refusal::new(
                "tuning-store:verdict-not-promote",
                format!(
                    "{} names verdict {id}, which is not a promote verdict",
                    path.display()
                ),
                "delete it; only a promote verdict makes a tuning durable",
            ));
        }
        let param_set = v.get("param_set").and_then(Value::as_str).unwrap_or("");
        if Some(param_set) != verdict.get("treatment_param_set").and_then(Value::as_str) {
            return Err(Refusal::new(
                "tuning-store:param-set-mismatch",
                format!(
                    "{} pins param_set `{param_set}`, not the treatment its verdict promoted",
                    path.display()
                ),
                "delete it and re-run `metrics-verdict <exp> --promote`",
            ));
        }
        Ok(Tuning {
            verdict_id: id.to_string(),
            param_set: param_set.to_string(),
            expires_at: expires,
            body: v,
        })
    }

    /// The layer's digest for a span (`tune_host` / `tune_project`): the
    /// first 12 hex of sha256 over the canonical tuning, or `-` when the
    /// layer is absent or refused.
    pub fn layer_digest(&self, layer: &Layer, now: DateTime<Utc>) -> String {
        match self.load_layer(layer, now) {
            Ok(t) => {
                let d = Sha256::digest(canonical_json(&t.body).as_bytes());
                d.iter().map(|b| format!("{b:02x}")).collect::<String>()[..12].to_string()
            }
            Err(_) => "-".to_string(),
        }
    }

    /// The param_sets of every admitted durable layer.
    pub fn active_param_sets(&self, now: DateTime<Utc>) -> BTreeSet<String> {
        let mut layers = vec![Layer::Host];
        for e in std::fs::read_dir(self.root.join("tunings/project"))
            .into_iter()
            .flatten()
            .flatten()
        {
            let name = e.file_name().to_string_lossy().to_string();
            if let Some(p) = name.strip_suffix(".json").filter(|p| is_token(p)) {
                layers.push(Layer::Project(p.to_string()));
            }
        }
        layers
            .iter()
            .filter_map(|l| self.load_layer(l, now).ok())
            .map(|t| t.param_set)
            .collect()
    }
}

/// The param_sets the tray may load besides the role map's defaults: those of
/// admitted durable tunings, plus the arms of experiments the host flag
/// enables (none by default).
pub fn pinned_param_sets(
    store: &Store,
    experiments: &[Experiment],
    flag: Option<&str>,
    now: DateTime<Utc>,
) -> BTreeSet<String> {
    let on = enabled_experiments(flag);
    let mut pins = store.active_param_sets(now);
    for e in experiments.iter().filter(|e| on.contains(&e.id)) {
        pins.insert(e.control.param_set.clone());
        pins.insert(e.treatment.param_set.clone());
    }
    pins
}

#[cfg(test)]
#[path = "tuning_store_tests.rs"]
mod tests;
