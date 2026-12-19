//! ORDER 2527-pbin — a stale binary rebuilds itself and mints, instead of refusing.
//!
//! The checkout is a scratch tree whose validator surface differs from the one
//! this binary was built from. `cargo` is a stub on PATH, so no arm compiles.
//! A stub has to be a program Windows can start by the bare name `cargo`, so
//! the arms that need one are Unix only; the refusal arms run everywhere.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn stale_checkout(tag: &str, workspace: bool) -> PathBuf {
    let d = tillandsias_plan::test_scratch::path(format!(
        "next-order-rebuilds-{tag}-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&d);
    let krate = d.join("crates/tillandsias-plan");
    std::fs::create_dir_all(&krate).expect("crate dir");
    std::fs::create_dir_all(d.join(".git")).expect("git dir");
    std::fs::create_dir_all(d.join("plan/index.d")).expect("plan dir");
    std::fs::create_dir_all(d.join("bin")).expect("bin dir");
    std::fs::write(d.join("plan/index.yaml"), "packets: []\n").expect("index");
    std::fs::write(d.join("other.txt"), "not what the binary was built from\n").expect("surface");
    std::fs::write(krate.join("validator-surface.manifest"), "file other.txt\n").expect("manifest");
    if workspace {
        std::fs::write(d.join("Cargo.toml"), "[workspace]\n").expect("workspace");
    }
    d
}

fn next_order(d: &Path) -> Output {
    Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .args(["next-order", "901", "--quiet"])
        .current_dir(d)
        .env("PATH", d.join("bin"))
        .env("TILLANDSIAS_SURFACE_ROOT", d)
        .env_remove("CARGO_TARGET_DIR")
        .env_remove("TILLANDSIAS_PLAN_REBUILT")
        .output()
        .expect("run tillandsias-plan")
}

fn assert_refused(out: &Output) {
    let err = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(3), "{err}");
    assert!(
        err.contains("refused:next-order:stale-plan-binary"),
        "{err}"
    );
    assert!(out.stdout.is_empty(), "a refusal mints nothing");
}

#[test]
fn without_cargo_or_a_workspace_the_refusal_stands() {
    for (tag, workspace) in [("no-cargo", true), ("no-workspace", false)] {
        let d = stale_checkout(tag, workspace);
        assert_refused(&next_order(&d));
        let _ = std::fs::remove_dir_all(&d);
    }
}

#[cfg(unix)]
mod with_a_stub_cargo {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn stub_cargo(d: &Path, body: &str) {
        let p = d.join("bin/cargo");
        std::fs::write(&p, format!("#!/bin/sh\nPATH=/usr/bin:/bin\n{body}")).expect("stub");
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    }

    #[test]
    fn a_stale_binary_rebuilds_and_the_fresh_one_mints() {
        let d = stale_checkout("mints", true);
        stub_cargo(
            &d,
            r#"echo "$@" > cargo-args
echo "   Compiling" >&2
mkdir -p target/release
cat > target/release/tillandsias-plan <<'X'
#!/bin/sh
echo "901-abcd $*"
X
chmod +x target/release/tillandsias-plan
"#,
        );
        let out = next_order(&d);
        let err = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(0), "{err}");
        assert_eq!(
            String::from_utf8_lossy(&out.stdout),
            "901-abcd next-order 901 --quiet\n",
            "the fresh binary answers the same arguments"
        );
        assert!(
            err.contains("Compiling"),
            "cargo's progress is shown: {err}"
        );
        let args = std::fs::read_to_string(d.join("cargo-args")).expect("cargo ran");
        assert!(
            args.contains("build --release -p tillandsias-plan"),
            "{args}"
        );
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn two_stale_callers_build_once_and_both_mint() {
        let d = stale_checkout("twice", true);
        stub_cargo(
            &d,
            r#"echo x >> builds
sleep 1
mkdir -p target/release
printf '#!/bin/sh\necho 901-abcd\n' > target/release/tillandsias-plan
chmod +x target/release/tillandsias-plan
"#,
        );
        let outs = std::thread::scope(|s| {
            let a = s.spawn(|| next_order(&d));
            let b = s.spawn(|| next_order(&d));
            [a.join().expect("first"), b.join().expect("second")]
        });
        for out in outs {
            let err = String::from_utf8_lossy(&out.stderr);
            assert_eq!(String::from_utf8_lossy(&out.stdout), "901-abcd\n", "{err}");
        }
        let builds = std::fs::read_to_string(d.join("builds")).expect("cargo ran");
        assert_eq!(
            builds.lines().count(),
            1,
            "the second caller finds it built"
        );
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_failed_build_still_refuses() {
        let d = stale_checkout("fails", true);
        stub_cargo(&d, "exit 101\n");
        assert_refused(&next_order(&d));
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_rebuild_that_is_still_stale_refuses_and_never_loops() {
        let d = stale_checkout("loops", true);
        stub_cargo(
            &d,
            &format!(
                "echo x >> builds\nmkdir -p target/release\ncp '{}' target/release/tillandsias-plan\n",
                env!("CARGO_BIN_EXE_tillandsias-plan")
            ),
        );
        assert_refused(&next_order(&d));
        let builds = std::fs::read_to_string(d.join("builds")).expect("cargo ran");
        assert_eq!(builds.lines().count(), 1, "one build, then the refusal");
        let _ = std::fs::remove_dir_all(&d);
    }
}
