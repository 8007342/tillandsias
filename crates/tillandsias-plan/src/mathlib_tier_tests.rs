//! Order 3024-zimc. The replies are lean-forge's recorded ones
//! (8007342/lean tools/lemma-finder/stub/fixtures.jsonl at work/3041-warm),
//! served by a one-shot stand-in on a free loopback port.
use super::*;
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;

const COMMIT: &str = "58f6e1abecd1dd1ec62c854c5c1d0aa266502bcf";
const NAME_HIT: &str = r#"{"hits":[{"kind":"theorem","line":225,"module":"Mathlib.Data.Multiset.Defs","name":"Multiset.card_le_card","score":0.95,"signature":"{s t : Multiset α} (h : s ≤ t) : s.card ≤ t.card","source":"name"}],"mathlib_commit":"58f6e1abecd1dd1ec62c854c5c1d0aa266502bcf","span":{"id":"0000000000000001","trace":"00000000000000000000000000000001"},"v":1}"#;
const NO_HIT: &str = r#"{"best_score":0.631,"detail":"nothing above the floor","floor":0.755,"mathlib_commit":"58f6e1abecd1dd1ec62c854c5c1d0aa266502bcf","refused":"no-confident-hit","span":{"id":"0000000000000002","trace":"00000000000000000000000000000002"},"v":1}"#;
const NOT_READY: &str = r#"{"v":1,"refused":"not-ready","detail":"not-ready: embedding service 127.0.0.1:8000: Connection refused (os error 111)","retry_after_s":30,"span":{"trace":"00000000000000000000000000000000","id":"0000000000000000"}}"#;
const BAD_VERSION: &str = r#"{"detail":"this service speaks v1","refused":"bad-version","v":1}"#;

fn project(tag: &str, commit: Option<&str>) -> std::path::PathBuf {
    // Removed at process exit (2408-rkvd).
    let d = crate::test_scratch::path(format!("mathlib-tier-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    if let Some(c) = commit {
        std::fs::write(
            d.join("lake-manifest.json"),
            format!(r#"{{"version":"1.1.0","packages":[{{"name":"batteries","rev":"aaaa"}},{{"name":"mathlib","rev":"{c}"}}]}}"#),
        )
        .unwrap();
    }
    d
}

/// Serve one reply to one request; hand back the request line it saw.
fn stand_in(reply: &'static str) -> (String, std::thread::JoinHandle<String>) {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap().to_string();
    let h = std::thread::spawn(move || {
        let (s, _) = l.accept().unwrap();
        let mut line = String::new();
        BufReader::new(s.try_clone().unwrap())
            .read_line(&mut line)
            .unwrap();
        let mut s = s;
        s.write_all(format!("{reply}\n").as_bytes()).unwrap();
        line
    });
    (addr, h)
}

#[test]
fn a_project_without_mathlib_gets_no_tier_and_nothing_is_asked() {
    let d = project("none", None);
    assert!(tier_at(&d, "card_le_card", "127.0.0.1:1").is_none());
}

#[test]
fn a_lemma_query_returns_the_mathlib_hit_and_sends_a_v1_search() {
    let d = project("hit", Some(COMMIT));
    let (addr, h) = stand_in(NAME_HIT);
    let v = tier_at(&d, "card_le_card", &addr).unwrap();
    let asked: serde_json::Value = serde_json::from_str(h.join().unwrap().trim()).unwrap();
    assert_eq!(asked["v"], 1);
    assert_eq!(asked["kind"], "search");
    assert_eq!(asked["query"], "card_le_card");
    assert_eq!(
        asked["mode"], "hybrid",
        "the one mode that refuses when Mathlib lacks it"
    );
    assert_eq!(v["status"], "ok", "{v}");
    assert_eq!(v["hits"][0]["name"], "Multiset.card_le_card");
    assert_eq!(v["hits"][0]["score"], 0.95);
    assert_eq!(v["mathlib_commit"], COMMIT);
}

#[test]
fn a_different_mathlib_commit_is_refused_naming_both() {
    let d = project("mismatch", Some("1111111111111111111111111111111111111111"));
    let (addr, h) = stand_in(NAME_HIT);
    let v = tier_at(&d, "card_le_card", &addr).unwrap();
    h.join().unwrap();
    assert_eq!(v["status"], "mathlib-commit-mismatch", "{v}");
    let detail = v["detail"].as_str().unwrap();
    assert!(
        detail.contains(COMMIT) && detail.contains("1111111111"),
        "{detail}"
    );
    assert!(
        v.get("hits").is_none(),
        "no hit from the wrong Mathlib: {v}"
    );
}

#[test]
fn below_the_service_floor_says_so_with_its_numbers() {
    let d = project("nohit", Some(COMMIT));
    let (addr, h) = stand_in(NO_HIT);
    let v = tier_at(&d, "a dragon guards a hoard", &addr).unwrap();
    h.join().unwrap();
    assert_eq!(v["status"], "no-confident-hit", "{v}");
    assert_eq!(v["best_score"], 0.631);
    assert_eq!(v["floor"], 0.755);
}

#[test]
fn not_ready_is_reported_once_with_its_advice() {
    let d = project("notready", Some(COMMIT));
    let (addr, h) = stand_in(NOT_READY);
    let v = tier_at(&d, "anything", &addr).unwrap();
    assert_eq!(
        h.join().unwrap().matches('\n').count(),
        1,
        "exactly one request"
    );
    assert_eq!(v["status"], "not-ready", "{v}");
    assert_eq!(v["retry_after_s"], 30);
}

#[test]
fn a_closed_port_says_the_service_is_not_running_and_how_to_start_it() {
    let d = project("closed", Some(COMMIT));
    let free = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .to_string();
    let t = std::time::Instant::now();
    let v = tier_at(&d, "card_le_card", &free).unwrap();
    assert!(t.elapsed() < std::time::Duration::from_secs(3), "no hang");
    assert_eq!(v["status"], "not-running", "{v}");
    assert!(v["remedy"].as_str().unwrap().contains("lean-search"), "{v}");
}

#[test]
fn another_protocol_version_is_refused_with_what_to_update() {
    let d = project("version", Some(COMMIT));
    let (addr, h) = stand_in(BAD_VERSION);
    let v = tier_at(&d, "x", &addr).unwrap();
    h.join().unwrap();
    assert_eq!(v["status"], "unavailable", "{v}");
    assert!(v["remedy"].as_str().unwrap().contains("protocol"), "{v}");
}

#[test]
fn the_retrieve_answer_of_a_project_without_mathlib_is_byte_for_byte_unchanged() {
    let d = project("unchanged", None);
    let before = serde_json::json!({"confidence": "high", "query": "q", "results": [{"path": "a.md", "score": 0.9}]});
    let after = crate::pipeline::with_mathlib_tier(before.clone(), &d, "q");
    assert_eq!(after.to_string(), before.to_string());
}
