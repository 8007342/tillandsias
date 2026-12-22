//! ORDER 2527-pbin — a stale binary rebuilds itself and mints, when asked to.
//!
//! The checkout is a scratch linked worktree whose validator surface differs
//! from the one this binary was built from; the binary runs from that tree's own
//! target. `cargo` is a stub on PATH, so no arm compiles. A stub has to be a
//! program Windows can start by the bare name `cargo`, so the arms that need one
//! are Unix only; the plain refusals run everywhere.

use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

const OPT_IN: (&str, &str) = ("TILLANDSIAS_PLAN_SELF_REBUILD", "1");

fn exe(d: &Path) -> PathBuf {
    d.join(format!(
        "target/release/tillandsias-plan{}",
        std::env::consts::EXE_SUFFIX
    ))
}

/// ORDER 3039-xhf3: writing an executable excludes starting a process. A
/// child forked by one test thread inherits, until it execs, every fd open in
/// the test process, so an executable another thread is still writing has a
/// writer in that child, and starting the executable then fails with ETXTBSY
/// ("Text file busy"). Measured on yoga 2026-12-21 with TMPDIR on another
/// filesystem than target/ (the link below fails, so the binary is copied):
/// 15 of 20 parallel runs under load failed, at the spawn in next_order and in
/// two_stale_callers, as in the v56.12.21.1 gate. A rename does not help: the
/// inherited fd is on the same file. Writers take this lock exclusively,
/// spawns share it, so no fork happens while an executable is open for writing.
static EXEC_WRITES: std::sync::RwLock<()> = std::sync::RwLock::new(());

fn writing_an_executable() -> std::sync::RwLockWriteGuard<'static, ()> {
    EXEC_WRITES.write().unwrap_or_else(|p| p.into_inner())
}

/// A link where the filesystem allows one; otherwise a copy, made under
/// [`EXEC_WRITES`]. Every stub removes it before writing that path.
fn place_binary(at: &Path) {
    std::fs::create_dir_all(at.parent().expect("parent")).expect("dir");
    let this = env!("CARGO_BIN_EXE_tillandsias-plan");
    if std::fs::hard_link(this, at).is_err() {
        let _w = writing_an_executable();
        std::fs::copy(this, at).expect("binary");
    }
}

fn stale_checkout(tag: &str) -> PathBuf {
    let d = tillandsias_plan::test_scratch::path(format!(
        "next-order-rebuilds-{tag}-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&d);
    let krate = d.join("crates/tillandsias-plan");
    for dir in [&krate, &d.join("plan/index.d"), &d.join("bin")] {
        std::fs::create_dir_all(dir).expect("dir");
    }
    for (file, text) in [
        (".git", "gitdir: /nowhere/.git/worktrees/wt\n"),
        ("Cargo.toml", "[workspace]\n"),
        ("plan/index.yaml", "packets: []\n"),
        ("other.txt", "not what the binary was built from\n"),
    ] {
        std::fs::write(d.join(file), text).expect("file");
    }
    std::fs::write(krate.join("validator-surface.manifest"), "file other.txt\n").expect("manifest");
    place_binary(&exe(&d));
    d
}

fn next_order(bin: &Path, d: &Path, env: &[(&str, &str)]) -> Output {
    let mut cmd = Command::new(bin);
    cmd.args(["next-order", "901", "--quiet"])
        .current_dir(d)
        .stdin(Stdio::null())
        .env("PATH", d.join("bin"))
        .env("TILLANDSIAS_SURFACE_ROOT", d);
    for k in [
        "CARGO_TARGET_DIR",
        "TILLANDSIAS_PLAN_BIN",
        "TILLANDSIAS_PLAN_REBUILT",
        "TILLANDSIAS_PLAN_SELF_REBUILD",
    ] {
        cmd.env_remove(k);
    }
    cmd.envs(env.iter().copied())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    // The fork happens under the shared lock; the child's run does not hold it.
    let child = {
        let _r = EXEC_WRITES.read().unwrap_or_else(|p| p.into_inner());
        cmd.spawn().expect("run tillandsias-plan")
    };
    child.wait_with_output().expect("wait for tillandsias-plan")
}

fn assert_refused(out: &Output) {
    let err = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(3), "{err}");
    assert!(
        err.contains("refused:next-order:stale-plan-binary"),
        "{err}"
    );
    assert!(
        err.contains("cargo build --release -p tillandsias-plan"),
        "{err}"
    );
    assert!(out.stdout.is_empty(), "a refusal mints nothing");
}

#[test]
fn without_cargo_or_a_workspace_the_refusal_stands() {
    let d = stale_checkout("no-cargo");
    assert_refused(&next_order(&exe(&d), &d, &[OPT_IN]));
    assert!(exe(&d).is_file(), "a build that failed keeps the binary");
    std::fs::remove_file(d.join("Cargo.toml")).expect("workspace");
    assert_refused(&next_order(&exe(&d), &d, &[OPT_IN]));
    let _ = std::fs::remove_dir_all(&d);
}

#[cfg(unix)]
mod with_a_stub_cargo {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// The stub counts its runs, then does what `build` says to the artifact.
    fn stub_cargo(d: &Path, build: &str) {
        let p = d.join("bin/cargo");
        let body = format!(
            "#!/bin/sh\nPATH=/usr/bin:/bin\necho \"$@\" >> builds\nE=target/release/tillandsias-plan\n{build}"
        );
        // The stub is an executable the child will start: written under the lock.
        let _w = writing_an_executable();
        std::fs::write(&p, body).expect("stub");
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    }

    const FRESH: &str =
        "rm -f $E\nprintf '#!/bin/sh\\necho \"901-abcd $*\"\\n' > $E\nchmod +x $E\n";

    fn builds(d: &Path) -> Vec<String> {
        std::fs::read_to_string(d.join("builds"))
            .unwrap_or_default()
            .lines()
            .map(str::to_string)
            .collect()
    }

    #[test]
    fn opted_in_a_worktree_rebuilds_its_own_binary_and_that_one_mints() {
        let d = stale_checkout("mints");
        stub_cargo(&d, FRESH);
        let out = next_order(&exe(&d), &d, &[OPT_IN]);
        let err = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(0), "{err}");
        assert_eq!(
            String::from_utf8_lossy(&out.stdout),
            "901-abcd next-order 901 --quiet\n",
            "the fresh binary answers the same arguments"
        );
        assert!(
            err.starts_with("+ cargo build --release -p tillandsias-plan\n"),
            "the build is announced, even under --quiet: {err}"
        );
        assert_eq!(builds(&d), ["build --release -p tillandsias-plan"]);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn nothing_is_built_unless_asked_and_only_the_running_binary_is() {
        let d = stale_checkout("refuses");
        stub_cargo(&d, FRESH);
        let own = exe(&d);
        // A script's call: no terminal and no opt-in.
        assert_refused(&next_order(&own, &d, &[]));
        // A binary the caller named.
        let named = own.display().to_string();
        assert_refused(&next_order(
            &own,
            &d,
            &[OPT_IN, ("TILLANDSIAS_PLAN_BIN", &named)],
        ));
        // A binary from another target, as a worktree borrows the main checkout's.
        let foreign = d.join("elsewhere/target/release/tillandsias-plan");
        place_binary(&foreign);
        assert_refused(&next_order(&foreign, &d, &[OPT_IN]));
        // The main checkout while its land queue runs.
        std::fs::remove_file(d.join(".git")).expect("git file");
        std::fs::create_dir_all(d.join(".git/tillandsias-land-queue.lock")).expect("queue lock");
        assert_refused(&next_order(&own, &d, &[OPT_IN]));
        assert_eq!(builds(&d), Vec::<String>::new());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn two_stale_callers_build_once_and_both_mint() {
        let d = stale_checkout("twice");
        stub_cargo(&d, &format!("sleep 1\n{FRESH}"));
        let own = exe(&d);
        let outs = std::thread::scope(|s| {
            let a = s.spawn(|| next_order(&own, &d, &[OPT_IN]));
            let b = s.spawn(|| next_order(&own, &d, &[OPT_IN]));
            [a.join().expect("first"), b.join().expect("second")]
        });
        for out in outs {
            let err = String::from_utf8_lossy(&out.stderr);
            assert!(out.stdout.starts_with(b"901-abcd "), "{err}");
        }
        assert_eq!(builds(&d).len(), 1, "the second caller finds it built");
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_failed_or_still_stale_build_refuses_and_never_loops() {
        for (tag, build) in [
            ("fails", "exit 101\n".to_string()),
            (
                "loops",
                format!(
                    "rm -f $E\ncp '{}' $E\n",
                    env!("CARGO_BIN_EXE_tillandsias-plan")
                ),
            ),
        ] {
            let d = stale_checkout(tag);
            stub_cargo(&d, &build);
            assert_refused(&next_order(&exe(&d), &d, &[OPT_IN]));
            assert_eq!(builds(&d).len(), 1, "{tag}: one build, then the refusal");
            let _ = std::fs::remove_dir_all(&d);
        }
    }
}
