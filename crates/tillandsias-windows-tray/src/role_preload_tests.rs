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
