//! The read-only view of the durable tuning store a forge's router gets
//! (2727-w6xp, task C.1 of openspec change router-adaptive-runtime-and-ab-testing).
//!
//! The tray owns `<state>/router` ([`tillandsias_metrics::tuning_store`]) and
//! is its only writer. A forge sees, read-only, at most:
//! - `<MOUNT_DIR>/host.json`              the PerHost layer
//! - `<MOUNT_DIR>/project.json`           THIS forge's PerProject layer only
//! - `<MOUNT_DIR>/verdicts/<id>.json`     the verdict record each of those
//!   two names, so the router can apply the loader's rules (id hashes from
//!   content, verdict is `promote`, param_set is the treatment)
//!
//! Each is a single-file bind, so no other project's tuning and no other
//! verdict is ever inside the forge. A file the store does not hold is not
//! mounted; an absent store mounts nothing and sets no env. `promote()`
//! rewrites a layer in place, so a re-promotion of a mounted layer is live;
//! a layer first promoted after launch is seen on the next launch.
//!
//! @trace order:2727-w6xp, spec:inference-policy-router

use std::path::{Path, PathBuf};

use tillandsias_metrics::ab_verdict::is_token;

/// Where the forge sees the tunings (a directory of single-file binds).
pub const MOUNT_DIR: &str = "/run/tillandsias/router-tunings";
/// The env the router reads the mount path from.
pub const ENV: &str = "TILLANDSIAS_ROUTER_TUNINGS_DIR";

/// `(host file, container file)` for each file to bind, read-only.
pub fn binds(store_root: &Path, project: &str) -> Vec<(PathBuf, String)> {
    let mut out = Vec::new();
    let mut layers = vec![(store_root.join("tunings/host.json"), "host.json")];
    if is_token(project) {
        layers.push((
            store_root
                .join("tunings/project")
                .join(format!("{project}.json")),
            "project.json",
        ));
    }
    for (src, name) in layers {
        if !src.is_file() {
            continue;
        }
        out.push((src.clone(), format!("{MOUNT_DIR}/{name}")));
        // The verdict it names, when that is a plain 12-hex id on disk.
        let id = std::fs::read_to_string(&src)
            .ok()
            .and_then(|b| serde_json::from_str::<serde_json::Value>(&b).ok())
            .and_then(|v| v.get("verdict_id")?.as_str().map(str::to_string))
            .filter(|i| i.len() == 12 && i.bytes().all(|b| b.is_ascii_hexdigit()));
        if let Some(id) = id {
            let rec = store_root.join("verdicts").join(format!("{id}.json"));
            let target = format!("{MOUNT_DIR}/verdicts/{id}.json");
            if rec.is_file() && !out.iter().any(|(_, t)| *t == target) {
                out.push((rec, target));
            }
        }
    }
    out
}

/// The `-v`/`--env` podman args for a forge of `project`; empty when the
/// store holds nothing for it.
pub fn forge_args(store_root: &Path, project: &str) -> Vec<String> {
    let b = binds(store_root, project);
    if b.is_empty() {
        return Vec::new();
    }
    let mut args = Vec::new();
    for (src, target) in b {
        args.push("-v".to_string());
        args.push(format!("{}:{target}:ro,z", src.display()));
    }
    args.push("--env".to_string());
    args.push(format!("{ENV}={MOUNT_DIR}"));
    args
}

/// The live store root (`<state>/router`), or None under test so argv
/// builders never depend on the operator's state dir.
pub fn live_store_root() -> Option<PathBuf> {
    if cfg!(test) {
        return None;
    }
    Some(tillandsias_core::config::state_dir().join("router"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> tempfile::TempDir {
        let d = tempfile::tempdir().unwrap();
        let r = d.path();
        std::fs::create_dir_all(r.join("tunings/project")).unwrap();
        std::fs::create_dir_all(r.join("verdicts")).unwrap();
        std::fs::write(
            r.join("tunings/host.json"),
            r#"{"verdict_id":"aaaaaaaaaaaa"}"#,
        )
        .unwrap();
        std::fs::write(
            r.join("tunings/project/alpha.json"),
            r#"{"verdict_id":"bbbbbbbbbbbb"}"#,
        )
        .unwrap();
        std::fs::write(
            r.join("tunings/project/beta.json"),
            r#"{"verdict_id":"cccccccccccc"}"#,
        )
        .unwrap();
        for id in ["aaaaaaaaaaaa", "bbbbbbbbbbbb", "cccccccccccc"] {
            std::fs::write(r.join(format!("verdicts/{id}.json")), "{}").unwrap();
        }
        d
    }

    #[test]
    fn forge_args_mount_only_this_project_read_only() {
        let d = store();
        let args = forge_args(d.path(), "alpha");
        let vols: Vec<&String> = args
            .iter()
            .zip(args.iter().skip(1))
            .filter(|(f, _)| *f == "-v")
            .map(|(_, v)| v)
            .collect();
        assert_eq!(vols.len(), 4, "{args:?}");
        assert!(vols.iter().all(|v| v.ends_with(":ro,z")), "{args:?}");
        assert!(vols.iter().any(|v| v.ends_with(&format!(
            "tunings/project/alpha.json:{MOUNT_DIR}/project.json:ro,z"
        ))));
        assert!(
            vols.iter()
                .any(|v| v.ends_with(&format!("tunings/host.json:{MOUNT_DIR}/host.json:ro,z")))
        );
        assert!(
            vols.iter()
                .any(|v| v.contains(&format!("{MOUNT_DIR}/verdicts/bbbbbbbbbbbb.json")))
        );
        // No other project's tuning or verdict, and no directory bind.
        assert!(
            !args
                .iter()
                .any(|a| a.contains("beta") || a.contains("cccccccccccc")),
            "{args:?}"
        );
        assert!(
            !vols
                .iter()
                .any(|v| v.contains("tunings/project:") || v.contains("verdicts:")),
            "{args:?}"
        );
        assert_eq!(args.last().unwrap(), &format!("{ENV}={MOUNT_DIR}"));
    }

    #[test]
    fn absent_store_mounts_nothing() {
        let d = tempfile::tempdir().unwrap();
        assert!(forge_args(&d.path().join("router"), "alpha").is_empty());
        // A store with only another project's layer is also nothing here.
        let s = store();
        std::fs::remove_file(s.path().join("tunings/host.json")).unwrap();
        assert!(forge_args(s.path(), "gamma").is_empty());
    }

    #[test]
    fn non_token_project_never_reaches_a_path() {
        let s = store();
        let args = forge_args(s.path(), "../tunings/project/beta");
        assert!(!args.iter().any(|a| a.contains("beta")), "{args:?}");
        assert!(!args.iter().any(|a| a.contains("project.json")), "{args:?}");
    }

    #[test]
    fn launch_builders_carry_no_live_store_under_test() {
        assert!(live_store_root().is_none());
    }
}
