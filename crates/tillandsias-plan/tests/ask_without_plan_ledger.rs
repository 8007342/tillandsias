//! @trace order:2763-q2jq
//!
//! `tillandsias-plan ask` answers from the spec index, never the plan ledger,
//! so it must run in a project with no plan/ (every non-Tillandsias forge
//! project). On v56.12.10.1 it exited 1 there with "error: read
//! plan/index.yaml", and forge-plan.sh's spec_answer reported that as a
//! degraded experts state.

use std::process::Command;

#[test]
fn ask_answers_an_envelope_in_a_project_with_no_plan_directory() {
    let dir = std::env::temp_dir().join(format!("tp-ask-no-plan-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("scratch project");
    assert!(!dir.join("plan").exists());
    let out = Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .current_dir(&dir)
        .args(["ask", "--root"])
        .arg(&dir)
        .args(["--", "how does the relay forward frames"])
        // No index anywhere: the answer is a typed unsupported envelope.
        .env("TILLANDSIAS_SPEC_INDEX_DIR", dir.join("no-index"))
        .env("TILLANDSIAS_SPEC_INDEX_NO_PODMAN", "1")
        .env("XDG_CACHE_HOME", dir.join("cache"))
        .env_remove("FORGE_SPEC_INDEX_DIR")
        .env_remove("FORGE_SPEC_INDEX_ROOT")
        .output()
        .expect("run tillandsias-plan ask");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(
        out.status.success(),
        "ask exited {:?}: {stderr}",
        out.status
    );
    assert!(!stderr.contains("plan/index.yaml"), "{stderr}");
    let v: serde_json::Value = serde_json::from_str(&stdout).expect("ask prints one JSON envelope");
    assert!(v.get("confidence").is_some(), "{v}");
}
