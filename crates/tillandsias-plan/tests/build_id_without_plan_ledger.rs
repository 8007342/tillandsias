//! @trace order:3073-dxh5
//!
//! `build-id` and `source-revision` say which sources a binary has, so they
//! must answer in a project with no plan/ (most forge projects). They exited 1
//! there on the missing ledger, and expert_capability then said CURRENCY
//! UNKNOWN about a current binary.

use std::process::Command;

#[test]
fn build_id_and_source_revision_agree_in_a_project_with_no_plan_directory() {
    let dir = std::env::temp_dir().join(format!("tp-build-id-no-plan-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("scratch project");
    assert!(!dir.join("plan").exists());
    let run = |args: &[&str]| {
        let out = Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
            .current_dir(&dir)
            .args(args)
            .output()
            .expect("run tillandsias-plan");
        let err = String::from_utf8_lossy(&out.stderr).into_owned();
        (
            out.status.success(),
            String::from_utf8_lossy(&out.stdout).trim().to_string(),
            err,
        )
    };
    let id = run(&["build-id"]);
    let crate_dir = std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
    let rev = run(&["source-revision", &crate_dir]);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(id.0, "build-id failed: {}", id.2);
    assert!(id.1.contains('+'), "{}", id.1);
    assert!(rev.0, "source-revision failed: {}", rev.2);
    assert_eq!(id.1, rev.1, "this binary was built from this crate");
}
