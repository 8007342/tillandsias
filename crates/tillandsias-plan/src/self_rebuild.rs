// @trace order:2527-pbin, order:2187-sdtz, spec:ci-release
//! A stale binary rebuilds itself from the checkout and lets the fresh one answer.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// Set for the rebuilt binary: one that is still stale refuses instead of
/// building again.
const REBUILT: &str = "TILLANDSIAS_PLAN_REBUILT";

/// Build the checkout's release binary and run it with this process's own
/// arguments. The exit code of that run, or None when nothing was rebuilt and
/// the caller must refuse as before.
pub fn rebuild_and_rerun(root: &Path, quiet: bool) -> Option<i32> {
    if std::env::var_os(REBUILT).is_some() || !root.join("Cargo.toml").is_file() {
        return None;
    }
    let exe = root
        .join(std::env::var_os("CARGO_TARGET_DIR").unwrap_or_else(|| "target".into()))
        .join("release")
        .join(format!("tillandsias-plan{}", std::env::consts::EXE_SUFFIX));
    let aside = set_aside(&exe);
    let mut cargo = Command::new("cargo");
    cargo
        .args(["build", "--release", "-p", "tillandsias-plan"])
        .current_dir(root)
        .stdin(Stdio::null())
        .stdout(Stdio::null());
    if quiet {
        cargo.arg("--quiet");
    }
    let built = cargo.status().is_ok_and(|s| s.success());
    if let Some(aside) = aside {
        if exe.is_file() {
            // Still running here, so Windows may refuse; the probe's next build sweeps it.
            let _ = std::fs::remove_file(&aside);
        } else {
            let _ = std::fs::rename(&aside, &exe);
        }
    }
    if !built {
        return None;
    }
    let status = Command::new(&exe)
        .args(std::env::args_os().skip(1))
        .env(REBUILT, "1")
        .status()
        .ok()?;
    Some(status.code().unwrap_or(1))
}

/// Windows refuses to overwrite a running image but allows renaming one. Move
/// it aside under the name scripts/plan-binary-probe.sh uses and sweeps, and
/// leave a copy, so a build killed halfway still leaves a binary there.
fn set_aside(exe: &Path) -> Option<PathBuf> {
    if !cfg!(windows) || !exe.is_file() {
        return None;
    }
    let mut name = exe.as_os_str().to_os_string();
    name.push(format!(".old-{}", std::process::id()));
    let aside = PathBuf::from(name);
    std::fs::rename(exe, &aside).ok()?;
    let _ = std::fs::copy(&aside, exe);
    Some(aside)
}
