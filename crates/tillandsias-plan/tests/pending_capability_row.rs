//! ORDER 2509-qibr — a capability row the compacted base does not carry yet is
//! pending, not lost. `check --strict-fragments` names it and passes; anything
//! else the fold could not use still refuses, with or without one beside it.

use std::process::Command;

const PENDING: &str = "capabilities:\n  - ts: \"2026-01-01T00:00:00Z\"\n    host: newhost\n    \
     locus: bare-metal\n    document:\n      host: {host_id: newhost, host_kind: linux}\n";
const NO_HOST_ID: &str = "capabilities:\n  - ts: \"2026-01-01T00:00:00Z\"\n    host: newhost\n    \
     locus: bare-metal\n    document:\n      schema_version: 2\n";
const LOST_EVENT: &str = "events:\n  - packet_id: no-such-packet\n    event:\n      type: note\n      \
     ts: \"2026-01-01T00:00:00Z\"\n      host: fixture\n      summary: lost\n";

fn check(tag: &str, rows: &[&str]) -> (i32, String) {
    let d = tillandsias_plan::test_scratch::path(format!("pending-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("plan/index.d")).expect("mkdir");
    let index = d.join("plan/index.yaml");
    std::fs::write(
        &index,
        "packets:\n  - packet_id: one-row\n    order: 1-aaaa\n    status: ready\n    title: one\n",
    )
    .expect("index");
    for (i, row) in rows.iter().enumerate() {
        let name = format!("plan/index.d/20260101t00000{i}z-{i}-fixture.yaml");
        std::fs::write(d.join(name), row).expect("fragment");
    }
    let out = Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .arg("--index")
        .arg(&index)
        .args(["check", "--strict-fragments"])
        .output()
        .expect("check");
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
    )
}

#[test]
fn a_pending_row_is_named_and_passes() {
    let (rc, said) = check("alone", &[PENDING]);
    assert_eq!(rc, 0, "{said}");
    assert!(said.contains("pending-entry: ") && said.contains("newhost/bare-metal"));
    assert!(said.contains("ok: 1 packets") && !said.contains("dropped-entry: "));
}

#[test]
fn every_other_loss_refuses_with_or_without_a_pending_row() {
    for (tag, lost) in [
        ("noid", NO_HOST_ID),
        ("event", LOST_EVENT),
        ("parse", "this: is: not: valid: [\n"),
    ] {
        assert_eq!(check(tag, &[lost]).0, 3, "{tag}");
        assert_eq!(
            check(tag, &[PENDING, lost]).0,
            3,
            "{tag} beside a pending row"
        );
    }
}
