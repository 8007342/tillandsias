// @trace order:2525-prow, order:1153-j2nm
//! `tillandsias-plan push-row <fragment>...` — push plan fragments to trunk, and
//! remove a local copy only once trunk is seen to hold the same bytes.
//!
//! The push itself is scripts/push-plan-fragments-to-trunk.sh, with its checks
//! and its race handling. By hand the next step was `rm`, and a refused push
//! followed by `rm` lost the row. A tracked copy is kept: it belongs to its
//! branch, where removing it would be a change of its own.
//!
//!   ok:push-row:<blob>                trunk holds it, the local copy is gone
//!   ok:push-row:<blob>:kept-tracked   trunk holds it, the copy is in this branch
//!   refused:push-row:<why>            rc 1, every local copy is still here
//!   refused:push-row:not-removed:...  rc 1, on trunk but the copy could not be deleted
//!   refused:push-row:scope:<path>     rc 2, not a file directly in plan/index.d

use std::path::Path;
use std::process::Command;
use std::time::Duration;

pub const USAGE: &str = "usage: tillandsias-plan push-row <plan/index.d/FRAGMENT.yaml>...";
const LANE: &str = "scripts/push-plan-fragments-to-trunk.sh";

pub fn main(args: &[String]) -> i32 {
    if args.is_empty() || args.iter().any(|a| a.starts_with('-')) {
        eprintln!("{USAGE}");
        return 2;
    }
    let Some(root) = git(Path::new("."), &["rev-parse", "--show-toplevel"]) else {
        return refuse("not-a-git-checkout", 2);
    };
    let root = Path::new(&root);
    let mut rows: Vec<String> = Vec::new();
    for a in args {
        let Some(rel) = fragment_path(root, a) else {
            return refuse(&format!("scope:{a}"), 2);
        };
        if !rows.contains(&rel) {
            rows.push(rel);
        }
    }
    if let Err(why) = push(root, &rows) {
        return refuse(&why, 1);
    }
    // Every row is checked before any is removed.
    let mut blobs = Vec::new();
    for r in &rows {
        match on_trunk(root, r) {
            Some(blob) => blobs.push(blob),
            None => return refuse(&format!("not-on-trunk:{r}"), 1),
        }
    }
    let mut rc = 0;
    for (r, blob) in rows.iter().zip(blobs) {
        if git(root, &["ls-files", "--error-unmatch", "--", r]).is_some() {
            println!("ok:push-row:{blob}:kept-tracked");
        } else if std::fs::remove_file(root.join(r)).is_ok() {
            println!("ok:push-row:{blob}");
        } else {
            rc = refuse(&format!("not-removed:{r}"), 1);
        }
    }
    rc
}

fn refuse(why: &str, rc: i32) -> i32 {
    println!("refused:push-row:{why}");
    rc
}

fn git(dir: &Path, args: &[&str]) -> Option<String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()
        .ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// `plan/index.d/<name>.yaml` for an existing file there, named from the
/// repository root or by its absolute path.
fn fragment_path(root: &Path, arg: &str) -> Option<String> {
    let rel = if Path::new(arg).is_absolute() {
        let full = Path::new(arg).canonicalize().ok()?;
        let base = root.canonicalize().ok()?;
        full.strip_prefix(base).ok()?.to_string_lossy().into_owned()
    } else {
        arg.to_string()
    }
    .replace('\\', "/");
    let rel = rel.trim_start_matches("./");
    let name = rel.strip_prefix("plan/index.d/")?;
    let fits = name.ends_with(".yaml") && !name.starts_with('.') && !name.contains('/');
    (fits && root.join(rel).is_file()).then(|| rel.to_string())
}

/// Run the lane on `rows`. Its output goes to stderr; its verdict is the error.
fn push(root: &Path, rows: &[String]) -> Result<(), String> {
    let script = root.join(LANE);
    if !script.is_file() {
        return Err(format!("no-lane:{LANE}"));
    }
    let mut argv = vec![script.to_string_lossy().into_owned()];
    argv.extend(rows.iter().cloned());
    let mut cmd = tillandsias_exec::Command::new(argv)
        .current_dir(root)
        .timeout(Duration::from_secs(1800));
    if std::env::var_os("TILLANDSIAS_PLAN_BIN").is_none_or(|v| v.is_empty())
        && let Ok(me) = std::env::current_exe()
    {
        cmd = cmd.env("TILLANDSIAS_PLAN_BIN", me);
    }
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("lane-not-started:{e}"))?;
    let out = rt
        .block_on(cmd.run())
        .map_err(|e| format!("lane-not-started:{e}"))?;
    eprint!("{}{}", out.stderr_lossy(), out.stdout_lossy());
    if out.completion.is_success() {
        return Ok(());
    }
    let said = out.stdout_lossy();
    let last = said.lines().rev().find(|l| !l.trim().is_empty());
    Err(last.unwrap_or("lane-failed").trim().to_string())
}

/// The blob trunk holds at `row` now, if it is the bytes of the local file now.
fn on_trunk(root: &Path, row: &str) -> Option<String> {
    let set = |k: &str, d: &str| {
        std::env::var(k)
            .ok()
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| d.to_string())
    };
    let remote = set("TILLANDSIAS_TRUNK_REMOTE", "origin");
    let trunk = set("TILLANDSIAS_TRUNK_BRANCH", "linux-next");
    let track = format!("refs/remotes/{remote}/{trunk}");
    let spec = format!("+refs/heads/{trunk}:{track}");
    git(root, &["fetch", "-q", &remote, &spec])?;
    let there = git(root, &["rev-parse", "--verify", &format!("{track}:{row}")])?;
    let here = git(root, &["hash-object", "--", row])?;
    (there == here).then_some(there)
}
