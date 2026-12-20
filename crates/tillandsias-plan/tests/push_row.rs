//! ORDER 2525-prow — a local fragment is removed only once trunk holds its bytes.
//!
//! A bare origin and a working copy; the lane is a stub, so each arm can make it
//! land, refuse, or say ok without pushing. The real lane and the real hook are
//! in scripts/lua/test-claims-fleet-visible.lua.

use std::path::{Path, PathBuf};
use std::process::Command;

const ROW: &str = "plan/index.d/20260101t000000z-1-aaaa-row-fixture.yaml";
const LAND: &str = r#"export GIT_INDEX_FILE=.git/stub-index
git read-tree origin/linux-next
b=$(git hash-object -w -- "$1")
git update-index --add --cacheinfo "100644,$b,$1"
c=$(git commit-tree "$(git write-tree)" -p origin/linux-next -m row)
unset GIT_INDEX_FILE
git push -q origin "$c:refs/heads/linux-next" || exit 1
echo "ok:fragments-on-trunk:$c:1"
"#;

struct Fixture {
    top: PathBuf,
    wc: PathBuf,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.top);
    }
}

fn clean(cmd: &mut Command) -> &mut Command {
    for k in [
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "TILLANDSIAS_TRUNK_REMOTE",
        "TILLANDSIAS_TRUNK_BRANCH",
    ] {
        cmd.env_remove(k);
    }
    cmd
}

fn git(dir: &Path, args: &[&str]) -> String {
    let out = clean(Command::new("git").arg("-C").arg(dir).args(args))
        .output()
        .expect("git");
    assert!(
        out.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

fn fixture(tag: &str, lane: &str) -> Fixture {
    let top =
        tillandsias_plan::test_scratch::path(format!("push-row-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&top);
    let wc = top.join("wc");
    for d in ["scripts", "plan/index.d"] {
        std::fs::create_dir_all(wc.join(d)).expect("dir");
    }
    git(&top, &["init", "-q", "--bare", "origin.git"]);
    git(&wc, &["init", "-q", "-b", "linux-next"]);
    for (k, v) in [
        ("user.name", "f"),
        ("user.email", "f@example.invalid"),
        ("core.autocrlf", "false"),
        ("commit.gpgsign", "false"),
    ] {
        git(&wc, &["config", k, v]);
    }
    let script = wc.join("scripts/push-plan-fragments-to-trunk.sh");
    std::fs::write(&script, format!("#!/bin/sh\n{lane}")).expect("lane");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    }
    std::fs::write(wc.join("plan/index.yaml"), "packets: []\n").expect("index");
    git(&wc, &["add", "-A"]);
    git(&wc, &["commit", "-q", "-m", "base"]);
    git(&wc, &["remote", "add", "origin", "../origin.git"]);
    git(&wc, &["push", "-q", "origin", "linux-next"]);
    git(&wc, &["fetch", "-q", "origin"]);
    git(&wc, &["checkout", "-q", "-b", "work"]);
    std::fs::write(wc.join(ROW), "events: []\n").expect("row");
    Fixture { top, wc }
}

fn push_row(f: &Fixture, arg: &str) -> (i32, String) {
    let out = clean(Command::new(env!("CARGO_BIN_EXE_tillandsias-plan")).args(["push-row", arg]))
        .current_dir(&f.wc)
        .output()
        .expect("run push-row");
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).trim().to_string(),
    )
}

fn blob_on_origin(f: &Fixture) -> String {
    git(&f.wc, &["fetch", "-q", "origin"]);
    git(&f.wc, &["rev-parse", &format!("origin/linux-next:{ROW}")])
}

#[test]
fn a_row_that_lands_is_removed_here() {
    let f = fixture("lands", LAND);
    let (rc, said) = push_row(&f, ROW);
    assert_eq!(
        (rc, said),
        (0, format!("ok:push-row:{}", blob_on_origin(&f)))
    );
    assert!(!f.wc.join(ROW).exists());
}

#[test]
fn a_tracked_row_lands_and_stays_in_its_branch() {
    let f = fixture("tracked", LAND);
    git(&f.wc, &["add", "--", ROW]);
    git(&f.wc, &["commit", "-q", "-m", "row"]);
    let abs = f.wc.join(ROW);
    let (rc, said) = push_row(&f, &abs.to_string_lossy());
    let want = format!("ok:push-row:{}:kept-tracked", blob_on_origin(&f));
    assert_eq!((rc, said), (0, want));
    assert!(abs.exists());
}

#[test]
fn a_row_is_kept_unless_trunk_holds_its_bytes() {
    let edited = format!("{LAND}echo '# edited' >> \"$1\"\n");
    for (tag, lane, want) in [
        (
            "refused",
            "echo refused:fragments-to-trunk:push:STALE\nexit 1\n",
            "refused:push-row:refused:fragments-to-trunk:push:STALE".to_string(),
        ),
        (
            "lied",
            "echo ok:fragments-on-trunk:abc:1\n",
            format!("refused:push-row:not-on-trunk:{ROW}"),
        ),
        (
            "edited",
            edited.as_str(),
            format!("refused:push-row:not-on-trunk:{ROW}"),
        ),
    ] {
        let f = fixture(tag, lane);
        assert_eq!(push_row(&f, ROW), (1, want), "{tag}");
        assert!(f.wc.join(ROW).exists(), "{tag}: the row is still here");
    }
}

#[test]
fn only_a_fragment_in_the_ledger_is_taken() {
    let f = fixture("scope", LAND);
    for arg in [
        "plan/index.yaml",
        "plan/index.d/absent.yaml",
        "plan/index.d/../index.yaml",
    ] {
        let want = format!("refused:push-row:scope:{arg}");
        assert_eq!(push_row(&f, arg), (2, want));
        assert!(f.wc.join("plan/index.yaml").exists());
    }
    assert_eq!(push_row(&f, "--force").0, 2, "no flag is taken for a path");
}
