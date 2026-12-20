//! ORDER 2525-prow — `set-field` takes `--agent`, as `append-event` does, and
//! records it. Without the flag the fragment is what it always was.

use std::path::{Path, PathBuf};
use std::process::Command;

const AGENT: &str = "windows-fixture-opus-20260101t000000z";

fn scratch(tag: &str) -> PathBuf {
    let d = tillandsias_plan::test_scratch::path(format!(
        "set-field-agent-{tag}-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("index.d")).expect("mkdir");
    std::fs::write(
        d.join("index.yaml"),
        "packets:\n  - packet_id: live-packet\n    order: 900-live\n    status: ready\n    \
         priority: p2\n    title: a live packet\n    kind: bug\n",
    )
    .expect("index");
    d
}

fn set_priority(d: &Path, value: &str, more: &[&str]) -> i32 {
    Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .arg("--index")
        .arg(d.join("index.yaml"))
        .args(["set-field", "900-live", "priority", value])
        .args(["--host", "fixture", "--reason", "host: why"])
        .args(more)
        .env_remove("TILLANDSIAS_AGENT_ID")
        .output()
        .expect("set-field")
        .status
        .code()
        .unwrap_or(-1)
}

fn written(d: &Path) -> Vec<String> {
    std::fs::read_dir(d.join("index.d"))
        .expect("index.d")
        .map(|e| std::fs::read_to_string(e.expect("entry").path()).expect("fragment"))
        .collect()
}

#[test]
fn the_agent_is_recorded_on_the_write_and_on_its_note() {
    // p1 moves the field; p2 is already the value, so only the note is written.
    for (value, entries) in [("p1", 2), ("p2", 1)] {
        let d = scratch(value);
        assert_eq!(set_priority(&d, value, &["--agent", AGENT]), 0);
        let w = written(&d);
        assert_eq!(w.len(), 1);
        let named = w[0].matches(&format!("agent_id: {AGENT}\n")).count();
        assert_eq!(named, entries, "{}", w[0]);
    }
}

#[test]
fn without_the_flag_no_agent_is_written() {
    let d = scratch("absent");
    assert_eq!(set_priority(&d, "p1", &[]), 0);
    assert!(!written(&d)[0].contains("agent_id"));
}

#[test]
fn an_id_append_event_refuses_is_refused_here_too() {
    let d = scratch("bad");
    for bad in ["Doris", "unknown", ""] {
        assert_eq!(set_priority(&d, "p1", &["--agent", bad]), 2, "{bad:?}");
    }
    assert!(written(&d).is_empty());
}
