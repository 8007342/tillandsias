//! Tests for the role-set preload (order 2585-lmpl). Every Lemonade call goes
//! to an injected fake that records it, so "nothing was loaded" is a counted
//! zero. No network, no real Lemonade.
//!
//! @trace order:2585-lmpl

use super::*;
use std::io;
use std::sync::{Arc, Mutex};

fn models_body(downloaded: &[&str], not_downloaded: &[&str]) -> String {
    let mut data: Vec<serde_json::Value> = downloaded
        .iter()
        .map(|id| serde_json::json!({ "id": id, "downloaded": true, "labels": [] }))
        .collect();
    data.extend(
        not_downloaded
            .iter()
            .map(|id| serde_json::json!({ "id": id, "downloaded": false, "labels": [] })),
    );
    serde_json::json!({ "data": data }).to_string()
}

/// A fake Lemonade: a model list, a resident set that grows on each good
/// load, and a script of load failures. Records every call.
struct FakeLemonade {
    models: String,
    resident: Mutex<Vec<String>>,
    fail_loads: Mutex<usize>,
    /// When set, a load of this id evicts the first resident model.
    evicts_on: Option<String>,
    loads: Mutex<Vec<String>>,
    calls: Mutex<usize>,
}

impl FakeLemonade {
    fn new(models: String, resident: &[&str]) -> Self {
        Self {
            models,
            resident: Mutex::new(resident.iter().map(|s| s.to_string()).collect()),
            fail_loads: Mutex::new(0),
            evicts_on: None,
            loads: Mutex::new(Vec::new()),
            calls: Mutex::new(0),
        }
    }
    fn loaded_ids(&self) -> Vec<String> {
        self.loads
            .lock()
            .unwrap()
            .iter()
            .map(|b| {
                serde_json::from_str::<serde_json::Value>(b).unwrap()["model_name"]
                    .as_str()
                    .unwrap()
                    .to_string()
            })
            .collect()
    }
}

impl EmbedAdmin for FakeLemonade {
    fn models_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        *self.calls.lock().unwrap() += 1;
        let b = self.models.clone().into_bytes();
        Box::pin(async move { Ok(b) })
    }
    fn load(&self, body: String) -> BoxFuture<'_, io::Result<()>> {
        *self.calls.lock().unwrap() += 1;
        self.loads.lock().unwrap().push(body.clone());
        let mut fails = self.fail_loads.lock().unwrap();
        let r = if *fails > 0 {
            *fails -= 1;
            Err(io::Error::other("lemonade busy"))
        } else {
            let v: serde_json::Value = serde_json::from_str(&body).unwrap();
            let id = v["model_name"].as_str().unwrap().to_string();
            let mut res = self.resident.lock().unwrap();
            if self.evicts_on.as_deref() == Some(id.as_str()) && !res.is_empty() {
                res.remove(0);
            }
            res.push(id);
            Ok(())
        };
        Box::pin(async move { r })
    }
    fn loaded_models(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        *self.calls.lock().unwrap() += 1;
        let r = self.resident.lock().unwrap().clone();
        Box::pin(async move { Ok(r) })
    }
    fn health_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        *self.calls.lock().unwrap() += 1;
        let loaded: Vec<serde_json::Value> = self
            .resident
            .lock()
            .unwrap()
            .iter()
            .map(|m| loaded_entry(m, "llm", true))
            .collect();
        let b = serde_json::json!({
            "all_models_loaded": loaded,
            "model_loaded": null,
            "pinned_models": { "llm": 0, "embedding": 0 },
            "max_models": { "llm": 99, "embedding": 99 }
        })
        .to_string()
        .into_bytes();
        Box::pin(async move { Ok(b) })
    }
}

fn fast_backoff() -> Backoff {
    Backoff {
        gap: Duration::from_millis(7),
        retry_delays: vec![Duration::from_millis(11), Duration::from_millis(13)],
    }
}

fn recorder() -> (Arc<Mutex<Vec<Duration>>>, Sleeper) {
    let slept = Arc::new(Mutex::new(Vec::new()));
    let s2 = slept.clone();
    let sleep: Sleeper = Box::new(move |d| {
        s2.lock().unwrap().push(d);
        Box::pin(async {})
    });
    (slept, sleep)
}

fn set(models: &[&str], max_resident: usize) -> PreloadSet {
    PreloadSet {
        models: models.iter().map(|s| s.to_string()).collect(),
        max_resident,
        chat: Vec::new(),
        chat_ctx_size: 32768,
        model_ctx: Default::default(),
        llamacpp_args: Default::default(),
    }
}

// ── The flag ────────────────────────────────────────────────────────────────

#[test]
fn flag_is_off_unless_explicitly_on() {
    assert!(!enabled_from(None));
    assert!(!enabled_from(Some("")));
    assert!(!enabled_from(Some("0")));
    assert!(!enabled_from(Some("no")));
    assert!(enabled_from(Some("1")));
    assert!(enabled_from(Some(" On ")));
}

#[tokio::test]
async fn flag_off_sends_nothing_to_lemonade() {
    let f = FakeLemonade::new(models_body(&["a", "b"], &[]), &[]);
    let (slept, sleep) = recorder();
    let got = preload_roles(false, &f, &set(&["a", "b"], 5), &fast_backoff(), &sleep).await;
    assert_eq!(got, RolePreload::Disabled);
    assert_eq!(*f.calls.lock().unwrap(), 0, "flag off must not even list");
    assert!(f.loads.lock().unwrap().is_empty());
    assert!(slept.lock().unwrap().is_empty());
}

// ── The role map ────────────────────────────────────────────────────────────

#[test]
fn windows_preload_set_comes_from_the_embedded_role_map() {
    let s = preload_set(ROLE_MAP_JSON, "windows").unwrap();
    assert!(!s.models.is_empty());
    assert!(s.max_resident >= 1);
    assert!(s.models.iter().any(|m| m == EMBED_DEFAULT_MODEL));
}

#[test]
fn unknown_profile_or_bad_map_is_an_error() {
    assert!(preload_set(ROLE_MAP_JSON, "plan9").is_err());
    assert!(preload_set("{}", "windows").is_err());
    assert!(
        preload_set(r#"{"profiles":{"windows":{"preload":["a"]}}}"#, "windows").is_err(),
        "a map without max_resident is refused, never treated as unbounded"
    );
    assert!(
        preload_set(
            r#"{"profiles":{"windows":{"preload":["a"],"max_resident":3}}}"#,
            "windows"
        )
        .is_err(),
        "a map without chat_ctx_size is refused: lemond's -1 auto-sizes to the model maximum"
    );
}

// ── Context bound (order 2611-m2w7) ─────────────────────────────────────────
// lemond's default ctx_size -1 sizes a chat model to its maximum context:
// Qwen3-4B auto-sized to ~194k tokens (~30 GB) and was OOM-killed (memo,
// 2557-9tjn). Every chat model the tray loads carries the profile's bound.

/// The profile's `chat_ctx_size` straight from the role map JSON, so these
/// tests follow a deliberate ctx change (2690-asxv: windows 32768 -> 65536)
/// instead of pinning a literal.
fn role_map_ctx(profile: &str) -> u64 {
    let v: serde_json::Value = serde_json::from_str(ROLE_MAP_JSON).unwrap();
    v["profiles"][profile]["chat_ctx_size"]
        .as_u64()
        .unwrap_or_else(|| panic!("{profile} has no chat_ctx_size"))
}

#[test]
fn both_profiles_bound_chat_context() {
    for profile in ["windows", "linux"] {
        let s = preload_set(ROLE_MAP_JSON, profile).unwrap();
        let want = role_map_ctx(profile);
        // A bound, never lemond's unbounded default (-1 / 0) and never the
        // ~194k auto-size that OOM-killed the 4B (2611-m2w7).
        assert!((4096..=131072).contains(&want), "{profile}: {want}");
        assert_eq!(s.chat_ctx_size, want, "{profile}");
    }
}

#[tokio::test]
async fn a_chat_model_load_body_carries_the_profile_ctx_size() {
    let s = preload_set(ROLE_MAP_JSON, "windows").unwrap();
    let chat = "Qwen4-35B-A3B-GGUF";
    assert!(s.models.iter().any(|m| m == chat));
    let f = FakeLemonade::new(models_body(&[chat, EMBED_DEFAULT_MODEL], &[]), &[]);
    let (_s, sleep) = recorder();
    let only = PreloadSet {
        models: vec![chat.into(), EMBED_DEFAULT_MODEL.into()],
        ..s
    };
    preload_roles(true, &f, &only, &fast_backoff(), &sleep).await;
    let loads = f.loads.lock().unwrap().clone();
    let v: serde_json::Value = serde_json::from_str(&loads[0]).unwrap();
    assert_eq!(v["model_name"], chat);
    assert_eq!(v["ctx_size"], role_map_ctx("windows"));
    assert_eq!(
        loads[1],
        embed_load_body(EMBED_DEFAULT_MODEL),
        "the embed model keeps its pinned args, untouched by the chat bound"
    );
}

#[test]
fn every_windows_preload_model_is_either_embed_or_a_bounded_chat_model() {
    let s = preload_set(ROLE_MAP_JSON, "windows").unwrap();
    for m in &s.models {
        let embed = m == EMBED_DEFAULT_MODEL || EMBED_FALLBACK_ORDER.contains(&m.as_str());
        assert!(
            embed || s.chat.contains(m),
            "{m} is preloaded but in no chat role, so it would load unbounded"
        );
    }
}

// ── Load order, skips, residency ────────────────────────────────────────────

#[tokio::test]
async fn loads_in_list_order_skipping_missing_and_resident() {
    let f = FakeLemonade::new(
        models_body(&["a", "c", "d", "user-x"], &["b"]),
        &["c", "user-x"],
    );
    let (_s, sleep) = recorder();
    let got = preload_roles(
        true,
        &f,
        &set(&["a", "b", "c", "d"], 5),
        &fast_backoff(),
        &sleep,
    )
    .await;
    assert_eq!(f.loaded_ids(), vec!["a", "d"]);
    match got {
        RolePreload::Done {
            loaded,
            missing,
            already,
            capped,
            ..
        } => {
            assert_eq!(loaded, vec!["a", "d"]);
            assert_eq!(missing, vec!["b"]);
            assert_eq!(already, vec!["c"]);
            assert!(capped.is_empty());
        }
        other => panic!("{other:?}"),
    }
}

#[tokio::test]
async fn stops_at_max_resident_counting_models_the_user_loaded() {
    let f = FakeLemonade::new(models_body(&["a", "b", "c", "u1"], &[]), &["u1"]);
    let (_s, sleep) = recorder();
    let got = preload_roles(true, &f, &set(&["a", "b", "c"], 3), &fast_backoff(), &sleep).await;
    assert_eq!(f.loaded_ids(), vec!["a", "b"]);
    match got {
        RolePreload::Done { capped, .. } => assert_eq!(capped, vec!["c"]),
        other => panic!("{other:?}"),
    }
}

#[tokio::test]
async fn never_unloads_a_user_model_and_stops_if_a_load_evicts_one() {
    let mut f = FakeLemonade::new(models_body(&["a", "b", "u1"], &[]), &["u1"]);
    f.evicts_on = Some("a".into());
    let (_s, sleep) = recorder();
    let got = preload_roles(true, &f, &set(&["a", "b"], 5), &fast_backoff(), &sleep).await;
    assert_eq!(
        f.loaded_ids(),
        vec!["a"],
        "no further load after an eviction"
    );
    assert_eq!(
        got,
        RolePreload::Evicted {
            by: "a".into(),
            lost: vec!["u1".into()]
        }
    );
}

#[tokio::test]
async fn embedding_model_keeps_its_pinned_llamacpp_args() {
    let f = FakeLemonade::new(models_body(&[EMBED_DEFAULT_MODEL, "a"], &[]), &[]);
    let (_s, sleep) = recorder();
    preload_roles(
        true,
        &f,
        &set(&[EMBED_DEFAULT_MODEL, "a"], 5),
        &fast_backoff(),
        &sleep,
    )
    .await;
    let loads = f.loads.lock().unwrap().clone();
    assert_eq!(loads[0], embed_load_body(EMBED_DEFAULT_MODEL));
    let v: serde_json::Value = serde_json::from_str(&loads[1]).unwrap();
    assert!(v.get("llamacpp_args").is_none());
}

// ── Rate limit and backoff ──────────────────────────────────────────────────

#[tokio::test]
async fn loads_are_spaced_and_a_failed_load_backs_off_then_retries() {
    let f = FakeLemonade::new(models_body(&["a", "b"], &[]), &[]);
    *f.fail_loads.lock().unwrap() = 2;
    let (slept, sleep) = recorder();
    let got = preload_roles(true, &f, &set(&["a", "b"], 5), &fast_backoff(), &sleep).await;
    assert_eq!(f.loaded_ids(), vec!["a", "a", "a", "b"]);
    assert_eq!(
        *slept.lock().unwrap(),
        vec![
            Duration::from_millis(11),
            Duration::from_millis(13),
            Duration::from_millis(7)
        ]
    );
    assert!(matches!(got, RolePreload::Done { .. }));
}

#[tokio::test]
async fn retries_exhausted_stops_the_run_without_hammering() {
    let f = FakeLemonade::new(models_body(&["a", "b"], &[]), &[]);
    *f.fail_loads.lock().unwrap() = 99;
    let (_s, sleep) = recorder();
    let got = preload_roles(true, &f, &set(&["a", "b"], 5), &fast_backoff(), &sleep).await;
    assert_eq!(
        f.loads.lock().unwrap().len(),
        3,
        "one try plus two retries, then stop"
    );
    assert!(matches!(got, RolePreload::LoadFailed { ref model, .. } if model == "a"));
}

/// One `all_models_loaded` entry in lemond 2026.48.3's real shape.
fn loaded_entry(name: &str, pool: &str, with_type: bool) -> serde_json::Value {
    let mut e = serde_json::json!({
        "model_name": name,
        "slot_pool": format!("standard/{pool}"),
        "residency_class": "standard",
        "pinned": false,
        "is_busy": false,
        "is_streaming": false,
        "loaded": true,
        "status": "ready"
    });
    if with_type {
        e["type"] = serde_json::json!(pool);
    }
    e
}

// ── memo's measurement: lemond never refuses, it evicts LRU per pool ───────

/// A fake lemond: every load answers 200; a load into a full pool silently
/// evicts that pool's least-recently-loaded model (max_loaded_models is per
/// type). Records every load body and every eviction.
struct FakeLemond {
    /// (id, pool) for every downloaded model.
    catalog: Vec<(String, String)>,
    max: Vec<(String, i64)>,
    /// Omit `type` from `all_models_loaded` entries (field names unseen live).
    omit_type: bool,
    /// Fail this many loads; a failed load makes /health report an EMPTY
    /// all_models_loaded while the models really stay resident.
    fail_and_blank: Mutex<usize>,
    blank: Mutex<bool>,
    /// Resident (id, pool), oldest first.
    resident: Mutex<Vec<(String, String)>>,
    loads: Mutex<Vec<String>>,
    evicted: Mutex<Vec<String>>,
}

impl FakeLemond {
    fn new(catalog: &[(&str, &str)], max: &[(&str, i64)], resident: &[&str]) -> Self {
        let catalog: Vec<(String, String)> = catalog
            .iter()
            .map(|(i, p)| (i.to_string(), p.to_string()))
            .collect();
        let pool = |id: &str| catalog.iter().find(|(i, _)| i == id).unwrap().1.clone();
        let resident = resident.iter().map(|r| (r.to_string(), pool(r))).collect();
        Self {
            max: max.iter().map(|(p, n)| (p.to_string(), *n)).collect(),
            resident: Mutex::new(resident),
            omit_type: false,
            fail_and_blank: Mutex::new(0),
            blank: Mutex::new(false),
            catalog,
            loads: Mutex::new(Vec::new()),
            evicted: Mutex::new(Vec::new()),
        }
    }
}

impl EmbedAdmin for FakeLemond {
    fn models_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        let data: Vec<serde_json::Value> = self
            .catalog
            .iter()
            .map(|(id, pool)| {
                let labels: Vec<&str> = match pool.as_str() {
                    "embedding" => vec!["embeddings"],
                    "llm" => vec![],
                    other => vec![other],
                };
                serde_json::json!({ "id": id, "downloaded": true, "labels": labels })
            })
            .collect();
        let b = serde_json::json!({ "data": data }).to_string().into_bytes();
        Box::pin(async move { Ok(b) })
    }
    fn load(&self, body: String) -> BoxFuture<'_, io::Result<()>> {
        self.loads.lock().unwrap().push(body.clone());
        let v: serde_json::Value = serde_json::from_str(&body).unwrap();
        let id = v["model_name"].as_str().unwrap().to_string();
        {
            let mut f = self.fail_and_blank.lock().unwrap();
            if *f > 0 {
                *f -= 1;
                *self.blank.lock().unwrap() = true;
                return Box::pin(async { Err(io::Error::other("load failed")) });
            }
        }
        let pool = self
            .catalog
            .iter()
            .find(|(i, _)| *i == id)
            .unwrap()
            .1
            .clone();
        let cap = self
            .max
            .iter()
            .find(|(p, _)| *p == pool)
            .map_or(1, |(_, n)| *n);
        let mut res = self.resident.lock().unwrap();
        // -1 is lemond's "unlimited".
        if cap >= 0 && res.iter().filter(|(_, p)| *p == pool).count() as i64 >= cap {
            let at = res.iter().position(|(_, p)| *p == pool).unwrap();
            let (gone, _) = res.remove(at);
            self.evicted.lock().unwrap().push(gone);
        }
        res.push((id, pool));
        Box::pin(async { Ok(()) })
    }
    fn loaded_models(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        // Through the real parser, from the real-shape body.
        let body = self.health_body();
        Box::pin(async move {
            crate::lemonade_models::parse_loaded_models(&body).map_err(io::Error::other)
        })
    }
    fn health_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        let b = self.health_body();
        Box::pin(async move { Ok(b) })
    }
}

impl FakeLemond {
    fn health_body(&self) -> Vec<u8> {
        let loaded: Vec<serde_json::Value> = if *self.blank.lock().unwrap() {
            Vec::new()
        } else {
            self.resident
                .lock()
                .unwrap()
                .iter()
                .map(|(i, p)| loaded_entry(i, p, !self.omit_type))
                .collect()
        };
        let max: serde_json::Map<String, serde_json::Value> = self
            .max
            .iter()
            .map(|(p, n)| (p.clone(), serde_json::json!(n)))
            .collect();
        let pinned: serde_json::Map<String, serde_json::Value> = self
            .max
            .iter()
            .map(|(p, _)| (p.clone(), serde_json::json!(0)))
            .collect();
        serde_json::json!({
            "all_models_loaded": loaded,
            "max_models": max,
            "pinned_models": pinned,
            "model_loaded": null
        })
        .to_string()
        .into_bytes()
    }
}

#[tokio::test]
async fn a_full_pool_stops_the_run_before_any_evicting_load_is_sent() {
    // llm pool holds 2 and the user already has one llm resident: one free
    // llm slot. The embedding pool holds 1 and is empty.
    let f = FakeLemond::new(
        &[
            ("emb", "embedding"),
            ("a", "llm"),
            ("b", "llm"),
            ("c", "llm"),
            ("user-x", "llm"),
        ],
        &[("llm", 2), ("embedding", 1)],
        &["user-x"],
    );
    let (_s, sleep) = recorder();
    let got = preload_roles(
        true,
        &f,
        &set(&["emb", "a", "b", "c"], 9),
        &fast_backoff(),
        &sleep,
    )
    .await;
    assert!(
        f.evicted.lock().unwrap().is_empty(),
        "an evicting load was sent"
    );
    let sent: Vec<String> = f
        .loads
        .lock()
        .unwrap()
        .iter()
        .map(|b| {
            serde_json::from_str::<serde_json::Value>(b).unwrap()["model_name"]
                .as_str()
                .unwrap()
                .to_string()
        })
        .collect();
    assert_eq!(sent, vec!["emb", "a"]);
    assert_eq!(
        got,
        RolePreload::PoolFull {
            model: "b".into(),
            pool: "llm".into(),
            resident: 2,
            max: 2
        }
    );
}

#[tokio::test]
async fn a_pool_with_no_known_limit_is_not_loaded_into() {
    let f = FakeLemond::new(&[("img", "image")], &[("llm", 2)], &[]);
    let (_s, sleep) = recorder();
    let got = preload_roles(true, &f, &set(&["img"], 9), &fast_backoff(), &sleep).await;
    assert!(f.loads.lock().unwrap().is_empty());
    assert!(
        matches!(got, RolePreload::PoolFull { ref pool, max: 0, .. } if pool == "image"),
        "{got:?}"
    );
}

// ── The real shape (doris, Lemonade 2026.48.3): every pool -1 = unlimited ──

const REAL_MAX: &[(&str, i64)] = &[
    ("classification", -1),
    ("embedding", -1),
    ("image", -1),
    ("llm", -1),
    ("reranking", -1),
    ("transcription", -1),
    ("tts", -1),
];

#[tokio::test]
async fn unlimited_pools_defer_to_the_role_maps_max_resident() {
    let f = FakeLemond::new(
        &[
            ("emb", "embedding"),
            ("a", "llm"),
            ("b", "llm"),
            ("c", "llm"),
            ("user-x", "llm"),
        ],
        REAL_MAX,
        &["user-x"],
    );
    let (_s, sleep) = recorder();
    let got = preload_roles(
        true,
        &f,
        &set(&["emb", "a", "b", "c"], 3),
        &fast_backoff(),
        &sleep,
    )
    .await;
    assert!(f.evicted.lock().unwrap().is_empty());
    match got {
        RolePreload::Done { loaded, capped, .. } => {
            assert_eq!(loaded, vec!["emb", "a"]);
            assert_eq!(capped, vec!["b", "c"]);
        }
        other => panic!("-1 must not refuse: {other:?}"),
    }
}

#[tokio::test]
async fn loaded_entries_without_a_type_are_pooled_by_their_labels() {
    let mut f = FakeLemond::new(
        &[("a", "llm"), ("b", "llm"), ("user-x", "llm")],
        &[("llm", 2), ("embedding", -1)],
        &["user-x"],
    );
    f.omit_type = true;
    let (_s, sleep) = recorder();
    let got = preload_roles(true, &f, &set(&["a", "b"], 9), &fast_backoff(), &sleep).await;
    assert!(
        f.evicted.lock().unwrap().is_empty(),
        "an evicting load was sent"
    );
    assert!(
        matches!(got, RolePreload::PoolFull { ref model, .. } if model == "b"),
        "{got:?}"
    );
}

#[test]
fn labels_map_to_lemonds_exact_pool_keys() {
    assert_eq!(pool_of(&["embeddings"]), "embedding");
    assert_eq!(pool_of(&["classification"]), "classification");
    assert_eq!(pool_of(&["reranking"]), "reranking");
    assert_eq!(pool_of(&["image"]), "image");
    assert_eq!(pool_of(&["tts"]), "tts");
    assert_eq!(pool_of(&["transcription"]), "transcription");
    assert_eq!(pool_of(&["audio"]), "llm", "lemond has no audio pool");
    assert_eq!(pool_of(&["tool-calling"]), "llm");
}

#[test]
fn a_models_own_type_field_wins_over_its_labels() {
    let body = serde_json::json!({ "data": [
        { "id": "m", "downloaded": true, "labels": ["embeddings"], "type": "classification" },
        { "id": "n", "downloaded": true, "labels": ["embeddings"] }
    ]})
    .to_string();
    let p = parse_pools(body.as_bytes()).unwrap();
    assert_eq!(
        p,
        vec![
            ("m".to_string(), "classification".to_string()),
            ("n".to_string(), "embedding".to_string())
        ]
    );
}

#[tokio::test]
async fn a_failed_load_that_blanks_the_resident_list_stops_the_run_unretried() {
    // memo: after a failed load all_models_loaded can come back EMPTY while
    // the models stay resident. That is never "free slots": stop, no retry.
    let f = FakeLemond::new(
        &[("a", "llm"), ("b", "llm"), ("user-x", "llm")],
        &[("llm", 2)],
        &["user-x"],
    );
    *f.fail_and_blank.lock().unwrap() = 1;
    let (_s, sleep) = recorder();
    let got = preload_roles(true, &f, &set(&["a", "b"], 9), &fast_backoff(), &sleep).await;
    assert_eq!(
        f.loads.lock().unwrap().len(),
        1,
        "no load after the list went blank"
    );
    assert!(f.evicted.lock().unwrap().is_empty());
    assert!(
        matches!(got, RolePreload::LoadFailed { ref model, .. } if model == "a"),
        "{got:?}"
    );
}

/// 2683-g4e6: the relay's chat guard takes its roles, ctx and fat list from the
/// embedded role map's windows profile, never from a hard-coded default.
#[test]
fn the_chat_policy_comes_from_the_windows_profile() {
    let p = chat_policy(ROLE_MAP_JSON, "windows").expect("windows profile");
    assert_eq!(p.ctx_size.map(u64::from), Some(role_map_ctx("windows")));
    assert!(p.roles.contains("Qwen4-35B-A3B-GGUF"), "{:?}", p.roles);
    assert!(
        !p.roles.contains("Qwen3-Embedding-0.6B-GGUF"),
        "the embedder is not a chat role"
    );
    assert!(p.fat.contains("Qwen4-35B-A3B-GGUF"), "{:?}", p.fat);
    assert!(chat_policy(ROLE_MAP_JSON, "no-such-profile").is_err());
}

/// 2918-ciqi lands dark: no stand-in, so no model is ever moved for a GPU job,
/// unless the host sets the flag to exactly 1.
#[test]
fn gpu_jobs_move_no_model_unless_the_host_flag_is_on() {
    let of = |flag| gpu_job_stand_ins(ROLE_MAP_JSON, "windows", flag);
    for off in [None, Some(""), Some("0"), Some("true")] {
        assert!(of(off).is_empty(), "{off:?}");
    }
    let on = of(Some("1"));
    assert_eq!(on, ["qwen3-it-4b-FLM"]);
    let p = chat_policy(ROLE_MAP_JSON, "windows").unwrap();
    assert!(on.iter().all(|m| p.roles.contains(m) && !p.fat.contains(m)));
}

/// 2962-xts7: llama.cpp keeps old prompts in RAM, up to 8 GB for each model, unless
/// told less. Every chat model the tray preloads on llama.cpp names its limit.
#[test]
fn every_preloaded_llamacpp_chat_model_limits_its_prompt_cache() {
    let set = preload_set(ROLE_MAP_JSON, "windows").unwrap();
    let mut total = 0;
    for m in set.models.iter().filter(|m| set.chat.contains(m)) {
        if m.ends_with("-FLM") {
            continue;
        }
        let args = set.llamacpp_args.get(m).map_or("", String::as_str);
        let mut words = args.split_whitespace();
        let limit = words
            .find(|w| *w == "--cache-ram")
            .and_then(|_| words.next()?.parse::<u64>().ok());
        total += limit.unwrap_or_else(|| panic!("{m} has no --cache-ram: {args:?}"));
    }
    assert!((1..=6144).contains(&total), "{total} MiB in all");
}

/// 3013-ym4n: windows-small preloads no llama.cpp chat model, but loads one on
/// demand, so every llama.cpp chat model in its roles names a limit. 1024 MiB at
/// most on a 15 GB host, and not 0, which rereads every earlier prompt.
#[test]
fn every_windows_small_llamacpp_chat_model_limits_its_prompt_cache() {
    let p = chat_policy(ROLE_MAP_JSON, "windows-small").unwrap();
    let set = preload_set(ROLE_MAP_JSON, "windows-small").unwrap();
    let mut seen = 0;
    for m in set.chat.iter().filter(|m| !m.ends_with("-FLM")) {
        seen += 1;
        let args = p.llamacpp_args.get(m).map_or("", String::as_str);
        let mut words = args.split_whitespace();
        let limit = words
            .find(|w| *w == "--cache-ram")
            .and_then(|_| words.next()?.parse::<u64>().ok())
            .unwrap_or_else(|| panic!("{m} has no --cache-ram: {args:?}"));
        assert!((1..=1024).contains(&limit), "{m}: {limit} MiB");
    }
    assert!(seen >= 2, "only {seen} llama.cpp chat models seen");
}

/// 2708-uk9j had added Qwen3.8-27B-ThinkingCoder to THINK as a fat swap-in
/// (operator 2026-12-08). 2918-evwy (operator 2026-12-17): one big model on
/// doris; a swap-in evicted Qwen4 live and a turn produced nothing, so the
/// windows chat policy admits Qwen4 as its only fat model.
#[test]
fn the_windows_chat_policy_has_qwen4_as_its_only_big_model() {
    let p = chat_policy(ROLE_MAP_JSON, "windows").expect("windows profile");
    for m in ["Qwen3.8-27B-ThinkingCoder", "Qwen3.6-35B-A3B-MTP-GGUF"] {
        assert!(!p.roles.contains(m), "{m}: {:?}", p.roles);
    }
    assert_eq!(p.fat.iter().collect::<Vec<_>>(), ["Qwen4-35B-A3B-GGUF"]);
}

// ── Per-model llamacpp_args (order 2708-mmnv) ───────────────────────────────
// doris 2026-12-08: the 4B at --parallel 4 --kv-unified served 57.0 tok/s
// aggregate at 4 concurrent vs 21.7 at --parallel 1. The value is policy in
// the role map; these tests read it from there, never a literal.

/// 2918-evwy: an inline map for the llamacpp_args mechanism (2708-mmnv); the
/// windows profile no longer lists the GPU 4B, so it carries no entry.
const ARGS_MAP: &str = r#"{"profiles":{"p":{"max_resident":3,"chat_ctx_size":32768,"preload":["Qwen3-4B-Instruct-2507-GGUF"],"llamacpp_args":{"Qwen3-4B-Instruct-2507-GGUF":"--parallel 4 --kv-unified"},"roles":{"FAST":["Qwen3-4B-Instruct-2507-GGUF","Qwen3.6-35B-A3B-MTP-GGUF"]}}}}"#;

fn role_map_args(profile: &str, model: &str) -> Option<String> {
    let v: serde_json::Value = serde_json::from_str(ARGS_MAP).unwrap();
    v["profiles"][profile]["llamacpp_args"][model]
        .as_str()
        .map(str::to_string)
}

#[tokio::test]
async fn the_windows_4b_preload_carries_its_role_map_llamacpp_args() {
    let chat = "Qwen3-4B-Instruct-2507-GGUF";
    let want = role_map_args("p", chat).expect("the map sets the 4B's llamacpp_args");
    let s = preload_set(ARGS_MAP, "p").unwrap();
    let f = FakeLemonade::new(models_body(&[chat], &[]), &[]);
    let (_s, sleep) = recorder();
    let only = PreloadSet {
        models: vec![chat.into()],
        ..s
    };
    preload_roles(true, &f, &only, &fast_backoff(), &sleep).await;
    let loads = f.loads.lock().unwrap().clone();
    let v: serde_json::Value = serde_json::from_str(&loads[0]).unwrap();
    assert_eq!(v["llamacpp_args"], want.as_str());
    assert_eq!(v["ctx_size"], 32768);
    assert!(v.get("save_options").is_none());
}

#[tokio::test]
async fn a_chat_model_without_an_args_entry_loads_without_llamacpp_args() {
    let chat = "Qwen3.6-35B-A3B-MTP-GGUF";
    assert!(role_map_args("p", chat).is_none());
    let s = preload_set(ARGS_MAP, "p").unwrap();
    let f = FakeLemonade::new(models_body(&[chat], &[]), &[]);
    let (_s, sleep) = recorder();
    let only = PreloadSet {
        models: vec![chat.into()],
        ..s
    };
    preload_roles(true, &f, &only, &fast_backoff(), &sleep).await;
    let v: serde_json::Value = serde_json::from_str(&f.loads.lock().unwrap()[0]).unwrap();
    assert!(v.get("llamacpp_args").is_none(), "{v}");
}

#[test]
fn the_windows_chat_policy_carries_the_role_map_llamacpp_args() {
    let chat = "Qwen3-4B-Instruct-2507-GGUF";
    let want = role_map_args("p", chat).expect("the map sets the 4B's llamacpp_args");
    let p = chat_policy(ARGS_MAP, "p").unwrap();
    assert_eq!(p.llamacpp_args.get(chat), Some(&want));
    assert!(!p.llamacpp_args.contains_key("Qwen3.6-35B-A3B-MTP-GGUF"));
}

// ── windows-small: the low-power profile, chosen by RAM ─────────────────────

#[test]
fn a_small_windows_host_takes_windows_small_and_an_explicit_profile_wins() {
    assert_eq!(windows_profile_for(None, Some(15.2)), "windows-small");
    assert_eq!(windows_profile_for(None, None), "windows-small");
    assert_eq!(windows_profile_for(None, Some(64.0)), "windows");
    assert_eq!(windows_profile_for(Some("windows"), Some(15.2)), "windows");
    assert_eq!(windows_profile_for(Some("  "), Some(64.0)), "windows");
}

#[test]
fn the_windows_small_policy_starts_on_the_npu_4b_and_offers_no_27b() {
    let p = chat_policy(ROLE_MAP_JSON, "windows-small").expect("windows-small profile");
    assert_eq!(p.profile.as_deref(), Some("windows-small"));
    let b27 = "Ternary-Bonsai-2.5-27B-GGUF-Ternary-Bonsai-2.5-27B-Q2_0";
    assert!(
        !p.roles.contains(b27),
        "the 27B failed to load on 15 GB: {:?}",
        p.roles
    );
    assert!(p.fat.is_empty(), "{:?}", p.fat);
    assert!(
        p.roles.contains("Qwen3-4B-Instruct-2507-GGUF"),
        "{:?}",
        p.roles
    );
    assert!(p.roles.contains("qwen3-it-4b-FLM"), "{:?}", p.roles);
    let s = preload_set(ROLE_MAP_JSON, "windows-small").unwrap();
    assert_eq!(s.models, ["Qwen3-Embedding-0.6B-GGUF", "qwen3-it-4b-FLM"]);
}

/// 2918-evwy (operator 2026-12-17): on a doris-class host the coder and
/// thinker are Qwen4-35B-A3B (measured there: loads in 44 s on the 890M,
/// 16 tok/s with MTP drafts) and nothing behind it; it is the one fat model
/// and the one 35B the profile preloads.
#[test]
fn the_windows_coder_is_qwen4_alone() {
    let roles: serde_json::Value = serde_json::from_str(ROLE_MAP_JSON).unwrap();
    let w = &roles["profiles"]["windows"];
    for role in ["CODE", "THINK"] {
        assert_eq!(w["roles"][role][0], "Qwen4-35B-A3B-GGUF", "{role}");
        assert_eq!(w["roles"][role].as_array().unwrap().len(), 1, "{role}");
    }
    let p = chat_policy(ROLE_MAP_JSON, "windows").expect("windows profile");
    assert!(p.fat.contains("Qwen4-35B-A3B-GGUF"), "{:?}", p.fat);
    let s = preload_set(ROLE_MAP_JSON, "windows").unwrap();
    assert!(s.models.iter().any(|m| m == "Qwen4-35B-A3B-GGUF"));
    assert!(!s.models.iter().any(|m| m == "Qwen3.6-35B-A3B-MTP-GGUF"));
}

/// 2918-evwy: one FastFlowLM model fits on the NPU at a time (loading
/// qwen3-it-4b-FLM evicted gemma4-it-e4b-FLM on doris, 2026-12-17), so the
/// NPU 4B is the windows ROUTER, DELEGATE and FAST home. It cannot hold the
/// profile's 65536 (yolanda: at 32768 it does not load), so its own
/// param_set caps it at 8192, in the preload's /load and in the chat guard.
#[tokio::test]
async fn the_windows_npu_4b_is_the_helper_home_and_loads_at_its_own_ctx() {
    let npu = "qwen3-it-4b-FLM";
    let roles: serde_json::Value = serde_json::from_str(ROLE_MAP_JSON).unwrap();
    let w = &roles["profiles"]["windows"];
    for role in ["ROUTER", "DELEGATE", "FAST"] {
        assert_eq!(w["roles"][role][0], npu, "{role}");
    }
    let s = preload_set(ROLE_MAP_JSON, "windows").unwrap();
    assert_eq!(s.model_ctx.get(npu), Some(&8192));
    let f = FakeLemonade::new(models_body(&[npu], &[]), &[]);
    let (_s, sleep) = recorder();
    let only = PreloadSet {
        models: vec![npu.into()],
        ..s
    };
    preload_roles(true, &f, &only, &fast_backoff(), &sleep).await;
    let loads = f.loads.lock().unwrap().clone();
    let v: serde_json::Value = serde_json::from_str(&loads[0]).unwrap();
    assert_eq!(v["model_name"], npu);
    assert_eq!(v["ctx_size"], 8192);
    let p = chat_policy(ROLE_MAP_JSON, "windows").unwrap();
    assert_eq!(p.ctx_for(npu), Some(8192));
    assert_eq!(p.ctx_for("Qwen4-35B-A3B-GGUF"), Some(65536));
}

/// 2918-evwy, live on doris: with Qwen4 at its one-request cap the router
/// fell back to gemma4-it-e4b-FLM, and loading it evicted the NPU 4B. One
/// FLM model fits on the NPU, so the windows roles name exactly one.
#[test]
fn the_windows_roles_name_exactly_one_npu_flm_model() {
    let roles: serde_json::Value = serde_json::from_str(ROLE_MAP_JSON).unwrap();
    let mut flm: Vec<&str> = roles["profiles"]["windows"]["roles"]
        .as_object()
        .unwrap()
        .values()
        .flat_map(|l| l.as_array().unwrap())
        .filter_map(|m| m.as_str())
        .filter(|m| m.ends_with("-FLM"))
        .collect();
    flm.sort_unstable();
    flm.dedup();
    assert_eq!(flm, ["qwen3-it-4b-FLM"]);
}

/// 2918-evwy (operator 2026-12-17): Qwen4 takes ~37 GB of doris's 62, and a
/// GPU 4B loaded beside it as a fallback drove the host to 0 GB free. The
/// windows chat roles are the NPU 4B and Qwen4 only, so nothing else lands on
/// the GPU next to Qwen4.
#[test]
fn no_small_gpu_chat_model_is_a_windows_role() {
    let s = preload_set(ROLE_MAP_JSON, "windows").unwrap();
    let mut chat: Vec<&str> = s.chat.iter().map(String::as_str).collect();
    chat.sort_unstable();
    chat.dedup();
    assert_eq!(chat, ["Qwen4-35B-A3B-GGUF", "qwen3-it-4b-FLM"]);
}
