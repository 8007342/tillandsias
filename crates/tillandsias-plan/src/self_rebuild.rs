// @trace order:2527-pbin, order:2187-sdtz, spec:ci-release
//! A stale binary rebuilds itself from the checkout and lets the fresh one answer.

use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// Set for the rebuilt binary: one that is still stale refuses instead of
/// building again.
const REBUILT: &str = "TILLANDSIAS_PLAN_REBUILT";

/// A caller with no terminal asks for the rebuild with this set to 1. Without it
/// a script gets the refusal at once, not a build that outlasts its timeout.
const OPT_IN: &str = "TILLANDSIAS_PLAN_SELF_REBUILD";

/// Rebuild the running binary and run it again with this process's own
/// arguments. The exit code of that run, or None when nothing was rebuilt and
/// the caller must refuse as before. The build shows on stderr, with or without
/// `--quiet`: it can take minutes, and stdout stays the token.
pub fn rebuild_and_rerun(root: &Path) -> Option<i32> {
    let release = root
        .join(std::env::var_os("CARGO_TARGET_DIR").unwrap_or_else(|| "target".into()))
        .join("release");
    let exe = release.join(format!("tillandsias-plan{}", std::env::consts::EXE_SUFFIX));
    if !may_rebuild(root, &release) || !build_once(root, &release, &exe)? {
        return None;
    }
    let status = Command::new(&exe)
        .args(std::env::args_os().skip(1))
        .env(REBUILT, "1")
        .status()
        .ok()?;
    Some(status.code().unwrap_or(1))
}

/// Only when someone asked, only the binary that is running, and only in its own
/// checkout's target: never one the caller named, nor one borrowed from another
/// checkout, where a gate may be using it.
fn may_rebuild(root: &Path, release: &Path) -> bool {
    let set = |k: &str| std::env::var_os(k).filter(|v| !v.is_empty());
    let asked = set(OPT_IN).is_some_and(|v| v == "1") || std::io::stdin().is_terminal();
    let own = std::env::current_exe()
        .ok()
        .and_then(|e| e.parent()?.canonicalize().ok())
        .is_some_and(|dir| release.canonicalize().is_ok_and(|r| r == dir));
    asked
        && own
        && set(REBUILT).is_none()
        && set("TILLANDSIAS_PLAN_BIN").is_none()
        && root.join("Cargo.toml").is_file()
        // The land queue gates with the main checkout's binary while it holds this.
        && !root.join(".git/tillandsias-land-queue.lock").exists()
}

/// One caller builds at a time, and the ones that waited find it built: without
/// the lock, one would move the binary aside while another was starting it.
fn build_once(root: &Path, release: &Path, exe: &Path) -> Option<bool> {
    eprintln!("+ cargo build --release -p tillandsias-plan");
    let lock = std::fs::File::create(release.join(".tillandsias-plan-rebuild.lock")).ok()?;
    lock.lock().ok()?;
    if is_current(root, exe) {
        return Some(true);
    }
    let aside = set_aside(exe);
    let built = Command::new("cargo")
        .args(["build", "--release", "-p", "tillandsias-plan"])
        .current_dir(root)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .status()
        .is_ok_and(|s| s.success());
    if let Some(aside) = aside {
        if exe.is_file() {
            // Still running here, so Windows may refuse; the probe's next build sweeps it.
            let _ = std::fs::remove_file(&aside);
        } else {
            let _ = std::fs::rename(&aside, exe);
        }
    }
    Some(built)
}

/// Does the binary at `exe` vouch for this checkout's validator surface?
fn is_current(root: &Path, exe: &Path) -> bool {
    exe.is_file()
        && Command::new(exe)
            .args(["validator-surface-hash", "--check"])
            .current_dir(root)
            .env("TILLANDSIAS_SURFACE_ROOT", root)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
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
