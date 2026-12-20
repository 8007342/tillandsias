//! Arms of 2727-w6xp's tuning store (exit criterion C2).

use super::*;
use chrono::TimeZone as _;

fn now() -> DateTime<Utc> {
    Utc.with_ymd_and_hms(2026, 12, 20, 12, 0, 0).unwrap()
}

fn record(verdict: &str, expires: Option<&str>, project: Option<&str>) -> Value {
    let mut v = json!({"v":1,"kind":"router.verdict","exp":"np4-kvu-qwen3-4b","verdict":verdict,
        "reason":"ci-better","metric":"ttft_ms","seed":7,"resamples":10000,
        "sessions_control":30,"sessions_treatment":30,"spans":120,"contaminated":0,"days":8,
        "control_param_set":"aaaaaaaaaaaa","treatment_param_set":"bbbbbbbbbbbb",
        "scope":"host","computed_at":"2026-12-20T12:00:00Z","ci_lo":-45.1,"ci_hi":-35.2});
    if let Some(e) = expires {
        v["expires_at"] = json!(e);
    }
    if let Some(p) = project {
        v["scope"] = json!("project");
        v["project"] = json!(p);
    }
    let id = verdict_id(&v);
    v["verdict_id"] = json!(id);
    v
}

fn store() -> (tempfile::TempDir, Store) {
    let t = tempfile::tempdir().unwrap();
    let s = Store::open(&t.path().join("router")).unwrap();
    (t, s)
}

/// A promote verdict that has not expired writes the layer, and the loader
/// admits it with a 12-hex digest.
#[test]
fn a_promote_verdict_writes_a_loadable_tuning() {
    let (_t, s) = store();
    let rec = record("promote", Some("2027-01-19T12:00:00Z"), None);
    s.write_verdict(&rec).unwrap();
    let id = rec["verdict_id"].as_str().unwrap();
    let p = s.promote(id, now()).unwrap();
    assert_eq!(p, s.layer_path(&Layer::Host));
    let t = s.load_layer(&Layer::Host, now()).unwrap();
    assert_eq!(t.verdict_id, id);
    assert_eq!(t.param_set, "bbbbbbbbbbbb");
    assert_eq!(t.body["expires_at"], "2027-01-19T12:00:00Z");
    let d = s.layer_digest(&Layer::Host, now());
    assert!(
        d.len() == 12 && d.chars().all(|c| c.is_ascii_hexdigit()),
        "{d}"
    );
    assert!(s.active_param_sets(now()).contains("bbbbbbbbbbbb"));
    // a project-scoped verdict writes its project's layer
    let pr = record("promote", Some("2027-01-19T12:00:00Z"), Some("tillandsias"));
    s.write_verdict(&pr).unwrap();
    let pp = s
        .promote(pr["verdict_id"].as_str().unwrap(), now())
        .unwrap();
    assert!(pp.ends_with("tunings/project/tillandsias.json"));
}

/// Writes without a promote verdict, or with an expired one, are refused
/// with why/remedy, and nothing is written.
#[test]
fn the_store_refuses_writes_without_a_live_promote_verdict() {
    let (_t, s) = store();
    let host = s.layer_path(&Layer::Host);
    // no verdict record at all
    let r = s.promote("0123456789ab", now()).unwrap_err();
    assert_eq!(r.code, "tuning-store:no-verdict:0123456789ab");
    // an inconclusive verdict
    let inc = record("inconclusive", None, None);
    s.write_verdict(&inc).unwrap();
    let r = s
        .promote(inc["verdict_id"].as_str().unwrap(), now())
        .unwrap_err();
    assert!(
        r.code.starts_with("tuning-store:not-a-promote-verdict:"),
        "{r}"
    );
    // an expired promote verdict
    let old = record("promote", Some("2026-12-01T00:00:00Z"), None);
    s.write_verdict(&old).unwrap();
    let r = s
        .promote(old["verdict_id"].as_str().unwrap(), now())
        .unwrap_err();
    assert!(r.code.starts_with("tuning-store:verdict-expired:"), "{r}");
    // a promote verdict without expiry
    let noexp = record("promote", None, None);
    s.write_verdict(&noexp).unwrap();
    let r = s
        .promote(noexp["verdict_id"].as_str().unwrap(), now())
        .unwrap_err();
    assert!(r.code.starts_with("tuning-store:no-expiry:"), "{r}");
    // a promote verdict edited after it was recorded
    let good = record("promote", Some("2027-01-19T12:00:00Z"), None);
    let gp = s.write_verdict(&good).unwrap();
    let mut edited = good.clone();
    edited["ci_hi"] = json!(-99.0);
    std::fs::write(&gp, edited.to_string()).unwrap();
    let r = s
        .promote(good["verdict_id"].as_str().unwrap(), now())
        .unwrap_err();
    assert!(r.code.starts_with("tuning-store:verdict-edited:"), "{r}");
    // a record whose id does not hash from its content is not even recorded
    let mut forged = record("promote", Some("2027-01-19T12:00:00Z"), None);
    forged["treatment_param_set"] = json!("ffffffffffff");
    assert_eq!(
        s.write_verdict(&forged).unwrap_err().code,
        "tuning-store:verdict-id-mismatch"
    );
    assert!(!host.exists(), "no refused path wrote a tuning");
    let t = r.to_string();
    assert!(t.contains("\n  why: ") && t.contains("\n  remedy: "), "{t}");
}

/// C2: a hand-written tuning (no verdict_id, expired, unknown verdict, wrong
/// param_set) is refused by the loader, and its layer digest is `-`.
#[test]
fn the_loader_refuses_tunings_not_written_from_a_promote_verdict() {
    let (_t, s) = store();
    let host = s.layer_path(&Layer::Host);
    std::fs::create_dir_all(host.parent().unwrap()).unwrap();
    let good = record("promote", Some("2027-01-19T12:00:00Z"), None);
    s.write_verdict(&good).unwrap();
    let id = good["verdict_id"].as_str().unwrap();
    for (body, want) in [
        (
            json!({"param_set":"bbbbbbbbbbbb","expires_at":"2027-01-19T12:00:00Z"}),
            "tuning-store:no-verdict-id",
        ),
        (
            json!({"verdict_id":id,"param_set":"bbbbbbbbbbbb"}),
            "tuning-store:no-expiry",
        ),
        (
            json!({"verdict_id":id,"param_set":"bbbbbbbbbbbb","expires_at":"2026-12-19T00:00:00Z"}),
            "tuning-store:expired",
        ),
        (
            json!({"verdict_id":"0123456789ab","param_set":"bbbbbbbbbbbb","expires_at":"2027-01-19T12:00:00Z"}),
            "tuning-store:no-verdict:0123456789ab",
        ),
        (
            json!({"verdict_id":id,"param_set":"ffffffffffff","expires_at":"2027-01-19T12:00:00Z"}),
            "tuning-store:param-set-mismatch",
        ),
    ] {
        std::fs::write(&host, body.to_string()).unwrap();
        assert_eq!(s.load_layer(&Layer::Host, now()).unwrap_err().code, want);
        assert_eq!(s.layer_digest(&Layer::Host, now()), "-");
        assert!(s.active_param_sets(now()).is_empty());
    }
    // an absent layer is `-` too
    std::fs::remove_file(&host).unwrap();
    assert_eq!(s.layer_digest(&Layer::Host, now()), "-");
}

/// The store refuses to live inside a git work tree.
#[test]
fn a_store_inside_a_git_tree_is_refused() {
    let t = tempfile::tempdir().unwrap();
    std::fs::create_dir(t.path().join(".git")).unwrap();
    let r = Store::open(&t.path().join("state/router")).unwrap_err();
    assert_eq!(r.code, "tuning-store:inside-git-tree");
    assert!(r.to_string().contains("remedy:"));
}

/// Pins: durable tunings always; experiment arms only when the flag lists
/// the experiment (off by default).
#[test]
fn pinned_param_sets_follow_tunings_and_the_flag() {
    let (_t, s) = store();
    let rec = record("promote", Some("2027-01-19T12:00:00Z"), None);
    s.write_verdict(&rec).unwrap();
    s.promote(rec["verdict_id"].as_str().unwrap(), now())
        .unwrap();
    let e = Experiment::from_json(&json!({"id":"exp2","metric":"tok_s",
        "arms":{"control":{"param_set":"111111111111"},"treatment":{"param_set":"222222222222"}}}))
    .unwrap();
    let off = pinned_param_sets(&s, std::slice::from_ref(&e), None, now());
    assert_eq!(off.into_iter().collect::<Vec<_>>(), vec!["bbbbbbbbbbbb"]);
    let on = pinned_param_sets(&s, &[e], Some("exp2"), now());
    assert_eq!(on.len(), 3);
    assert!(on.contains("111111111111") && on.contains("222222222222"));
}

/// 2727-w6xp C.1 twin: the router (opencode-router.mjs, held by
/// scripts/lua/test-router-tunings-mount.lua) reads the same fixture and must
/// reach the same verdict_id and layer digest as this loader.
#[test]
fn the_router_tunings_fixture_loads_with_the_pinned_digest() {
    const DIR: &str = "../../../scripts/lua/testdata/router-tunings";
    let expect: Value = serde_json::from_str(include_str!(
        "../../../scripts/lua/testdata/router-tunings/expect.json"
    ))
    .unwrap();
    let id = expect["verdict_id"].as_str().unwrap();
    let (_t, s) = store();
    let rec: Value = serde_json::from_str(include_str!(
        "../../../scripts/lua/testdata/router-tunings/verdicts/336e3eff0edb.json"
    ))
    .unwrap();
    assert_eq!(verdict_id(&rec), id, "fixture verdict under {DIR}");
    s.write_verdict(&rec).unwrap();
    let host = s.layer_path(&Layer::Host);
    std::fs::create_dir_all(host.parent().unwrap()).unwrap();
    std::fs::write(
        &host,
        include_str!("../../../scripts/lua/testdata/router-tunings/host.json"),
    )
    .unwrap();
    let t = s.load_layer(&Layer::Host, now()).unwrap();
    assert_eq!(t.verdict_id, id);
    assert_eq!(
        s.layer_digest(&Layer::Host, now()),
        expect["host_digest"].as_str().unwrap()
    );
}
