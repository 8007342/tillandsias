//! ORDER 2451-wpth. The token path `policy consent grant` prints is written in
//! one separator style and names the file the grant wrote. Nothing is run: a
//! grant only judges the argv.
// @trace order:2451-wpth, spec:command-policies

use std::path::Path;
use std::process::Command;

#[test]
fn a_granted_token_path_has_one_separator_style_and_exists() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir(root.join(".git")).unwrap();
    // The form a Git Bash user sets on Windows; unchanged elsewhere.
    let consent = format!(
        "{}/consent/store",
        root.to_str().unwrap().replace('\\', "/")
    );
    let out = Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .current_dir(root)
        .env_remove("CI")
        .env_remove("TILLANDSIAS_HOST_KIND")
        .env("TILLANDSIAS_REPO_ROOT", root)
        .env("TILLANDSIAS_CONSENT_DIR", &consent)
        .args(["policy", "consent", "grant", "workspace-destroy", "--"])
        .args(["rm", "-rf", "/etc/some-dir"])
        .output()
        .unwrap();
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "{err}");
    let token = err
        .lines()
        .find_map(|l| l.trim().strip_prefix("token: "))
        .expect("the grant prints its token path");
    assert!(!(token.contains('/') && token.contains('\\')), "{token}");
    assert!(Path::new(token).is_file(), "{token}");
}
