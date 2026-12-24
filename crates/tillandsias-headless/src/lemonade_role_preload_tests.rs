//! Tests for the Linux host role preload (2609-kncz task 4.2). Every Lemonade
//! call goes to an in-memory fake; no network, no real Lemonade, no GPU.
//!
//! @trace order:2609-kncz, order:2585-lmpl

use super::*;
use crate::lemonade_host::HostMode;
use std::cell::RefCell;

struct Fake {
    models: String,
    resident: RefCell<Vec<(String, String)>>, // (id, pool)
    max_models: serde_json::Value,
    fail_loads: RefCell<usize>,
    blank_on_fail: bool,
    evict_on: Option<String>,
    loads: RefCell<Vec<String>>,
}

fn models_body(entries: &[(&str, bool, &str)]) -> String {
    let data: Vec<_> = entries
        .iter()
        .map(|(id, dl, pool)| serde_json::json!({"id": id, "downloaded": dl, "type": pool}))
        .collect();
    serde_json::json!({ "data": data }).to_string()
}

impl Fake {
    fn new(models: String, resident: &[(&str, &str)], llm: i64, emb: i64) -> Self {
        Self {
            models,
            resident: RefCell::new(
                resident
                    .iter()
                    .map(|(a, b)| (a.to_string(), b.to_string()))
                    .collect(),
            ),
            max_models: serde_json::json!({"llm": llm, "embedding": emb}),
            fail_loads: RefCell::new(0),
            blank_on_fail: false,
            evict_on: None,
            loads: RefCell::new(Vec::new()),
        }
    }
    fn loaded_ids(&self) -> Vec<String> {
        self.loads
            .borrow()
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

impl PreloadAdmin for Fake {
    fn models_raw(&self) -> Result<String, String> {
        Ok(self.models.clone())
    }
    fn health_raw(&self) -> Result<String, String> {
        let loaded: Vec<_> = self
            .resident
            .borrow()
            .iter()
            .map(|(id, p)| serde_json::json!({"model_name": id, "type": p}))
            .collect();
        Ok(serde_json::json!({"status":"ok","all_models_loaded": loaded, "max_models": self.max_models}).to_string())
    }
    fn load(&self, body: &str) -> Result<(), String> {
        self.loads.borrow_mut().push(body.to_string());
        if *self.fail_loads.borrow() > 0 {
            *self.fail_loads.borrow_mut() -= 1;
            if self.blank_on_fail {
                self.resident.borrow_mut().clear();
            }
            return Err("busy".into());
        }
        let v: serde_json::Value = serde_json::from_str(body).unwrap();
        let id = v["model_name"].as_str().unwrap().to_string();
        let pool = if id.contains("Embedding") {
            "embedding"
        } else {
            "llm"
        };
        let mut r = self.resident.borrow_mut();
        if self.evict_on.as_deref() == Some(id.as_str()) && !r.is_empty() {
            r.remove(0);
        }
        r.push((id, pool.to_string()));
        Ok(())
    }
}

const EMB: &str = "Qwen3-Embedding-0.6B-GGUF";
const CHAT: &str = "Qwen3-4B-Instruct-2507-GGUF";

fn linux_set() -> PreloadSet {
    preload_set(ROLE_MAP_JSON, "linux").unwrap()
}

fn fast() -> Backoff {
    Backoff {
        gap: Duration::from_millis(1),
        retry_delays: vec![Duration::from_millis(2), Duration::from_millis(3)],
    }
}

fn run(f: &Fake) -> RolePreload {
    preload_roles(f, &linux_set(), &fast(), &|_| {})
}

#[test]
fn linux_profile_is_the_role_set() {
    let s = linux_set();
    assert_eq!(s.models, vec![EMB.to_string(), CHAT.to_string()]);
    assert_eq!(s.max_resident, 3);
    assert_eq!(s.chat_ctx_size, 32768);
    assert!(s.chat.contains(&CHAT.to_string()));
}

/// 2875-3w9v: on linux-cuda each chat model loads at its own param_set
/// ctx_size, so a reload after an eviction keeps the 4B at 32768 and the main
/// model at 262144 (2917-tgbj); a chat model with no param_set takes chat_ctx_size.
#[test]
fn linux_cuda_loads_each_chat_model_at_its_own_ctx() {
    let s = preload_set(ROLE_MAP_JSON, "linux-cuda").unwrap();
    assert_eq!(s.chat_ctx_size, 262_144);
    let body = |id: &str| -> serde_json::Value {
        serde_json::from_str(&load_body_with(id, &s, None)).unwrap()
    };
    assert_eq!(body(CHAT)["ctx_size"], 32_768);
    assert_eq!(body("Qwen4-35B-A3B-GGUF")["ctx_size"], 262_144);
    assert_eq!(body("Qwen3.6-35B-A3B-MTP-GGUF")["ctx_size"], 262_144);
    // A treatment entry never overrides the default's ctx.
    let json = r#"{"profiles":{"t":{"max_resident":2,"chat_ctx_size":8192,"preload":["m"],
        "roles":{"FAST":["m"]},"param_sets":{"x":{"model":"m","ctx_size":4096},
        "y":{"_treatment":true,"model":"m","ctx_size":65536}}}}}"#;
    let t = preload_set(json, "t").unwrap();
    assert_eq!(t.ctx_for("m"), 4096);
    assert_eq!(t.ctx_for("other"), 8192);
}

/// 2963-qydd: a chat model's llamacpp_args from the role map go into its load; a
/// model with none loads as before.
#[test]
fn a_chat_load_carries_the_profiles_llamacpp_args() {
    let json = r#"{"profiles":{"t":{"max_resident":2,"chat_ctx_size":8192,"preload":["m","n"],
        "roles":{"FAST":["m","n"]},"llamacpp_args":{"m":"--cache-ram 1024"}}}}"#;
    let s = preload_set(json, "t").unwrap();
    let body = |id: &str| -> serde_json::Value {
        serde_json::from_str(&load_body_with(id, &s, None)).unwrap()
    };
    assert_eq!(body("m")["llamacpp_args"], "--cache-ram 1024");
    assert_eq!(body("m")["ctx_size"], 8192);
    assert!(body("n").get("llamacpp_args").is_none(), "{}", body("n"));
}

#[test]
fn gate_flag_off_never_asks_host_mode() {
    let r = gate(None, || panic!("host mode must not be probed"));
    assert_eq!(r, Err(RolePreload::Disabled));
    assert_eq!(gate(Some("0"), || panic!()), Err(RolePreload::Disabled));
}

#[test]
fn gate_requires_host_mode() {
    assert_eq!(
        gate(Some("1"), || HostMode::Off("no lemond".into())),
        Err(RolePreload::NotHostMode("no lemond".into()))
    );
    assert_eq!(gate(Some("on"), || HostMode::On("9".into())), Ok(()));
}

#[test]
fn loads_both_roles_in_order_with_bodies() {
    let f = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[],
        4,
        4,
    );
    let r = run(&f);
    assert_eq!(
        r,
        RolePreload::Done {
            loaded: vec![EMB.into(), CHAT.into()],
            missing: vec![],
            already: vec![],
            capped: vec![]
        }
    );
    let loads = f.loads.borrow();
    assert!(loads[0].contains("llamacpp_args"));
    assert!(loads[1].contains("\"ctx_size\":32768"));
}

#[test]
fn never_pulls_missing_and_leaves_resident_alone() {
    let f = Fake::new(
        models_body(&[(EMB, false, "embedding"), (CHAT, true, "llm")]),
        &[(CHAT, "llm")],
        4,
        4,
    );
    let r = run(&f);
    assert_eq!(
        r,
        RolePreload::Done {
            loaded: vec![],
            missing: vec![EMB.into()],
            already: vec![CHAT.into()],
            capped: vec![]
        }
    );
    assert!(f.loads.borrow().is_empty());
}

#[test]
fn caps_at_max_resident() {
    let f = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[("a", "llm"), ("b", "llm"), ("c", "reranking")],
        8,
        8,
    );
    let RolePreload::Done { capped, loaded, .. } = run(&f) else {
        panic!()
    };
    assert_eq!(capped, vec![EMB.to_string(), CHAT.to_string()]);
    assert!(loaded.is_empty());
    assert!(f.loads.borrow().is_empty());
}

#[test]
fn full_pool_under_max_loaded_models_is_never_loaded_into() {
    let f = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[("other", "llm")],
        1,
        4,
    );
    let r = run(&f);
    assert_eq!(
        r,
        RolePreload::PoolFull {
            model: CHAT.into(),
            pool: "llm".into(),
            resident: 1,
            max: 1
        }
    );
    assert_eq!(f.loaded_ids(), vec![EMB.to_string()]);
}

#[test]
fn absent_pool_limit_is_zero_never_unlimited() {
    let mut f = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[],
        4,
        4,
    );
    f.max_models = serde_json::json!({});
    assert!(matches!(run(&f), RolePreload::PoolFull { .. }));
    assert!(f.loads.borrow().is_empty());
}

#[test]
fn retries_then_succeeds_while_resident_intact() {
    let f = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[],
        4,
        4,
    );
    *f.fail_loads.borrow_mut() = 2;
    assert!(matches!(run(&f), RolePreload::Done { .. }));
    assert_eq!(f.loads.borrow().len(), 4);
}

#[test]
fn failed_load_that_blanks_residents_stops_without_retry() {
    let mut f = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[("keep", "llm")],
        4,
        4,
    );
    f.blank_on_fail = true;
    *f.fail_loads.borrow_mut() = 1;
    assert!(matches!(run(&f), RolePreload::LoadFailed { .. }));
    assert_eq!(f.loads.borrow().len(), 1);
}

#[test]
fn eviction_stops_the_run() {
    let mut f = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[("keep", "llm")],
        4,
        4,
    );
    f.evict_on = Some(EMB.into());
    assert_eq!(
        run(&f),
        RolePreload::Evicted {
            by: EMB.into(),
            lost: vec!["keep".into()]
        }
    );
    assert_eq!(f.loads.borrow().len(), 1);
}

#[test]
fn host_admin_targets_localhost_by_name() {
    let a = HostAdmin::host_default();
    assert_eq!(a.host, "localhost");
    assert_eq!(a.port, 13305);
}

// ── 2799-px3k: the embed preload is on by default, through the residency ──

#[test]
fn mode_unset_is_embed_only_explicit_off_is_off_on_is_full() {
    assert_eq!(mode_from(None), PreloadMode::EmbedOnly);
    assert_eq!(mode_from(Some("")), PreloadMode::EmbedOnly);
    for off in ["0", "off", "FALSE", " no "] {
        assert_eq!(mode_from(Some(off)), PreloadMode::Off, "{off}");
    }
    for on in ["1", "on", "true"] {
        assert_eq!(mode_from(Some(on)), PreloadMode::Full, "{on}");
    }
}

#[test]
fn embed_gate_default_runs_in_host_mode_only() {
    let on = || HostMode::On("t".into());
    assert_eq!(embed_gate(None, on), Ok(PreloadMode::EmbedOnly));
    assert_eq!(
        embed_gate(Some("0"), || panic!()),
        Err(RolePreload::Disabled)
    );
    assert_eq!(
        embed_gate(None, || HostMode::Off("x".into())),
        Err(RolePreload::NotHostMode("x".into()))
    );
    // Warmth keeps the old dark gate: unset is still off there.
    assert_eq!(gate(None, || panic!()), Err(RolePreload::Disabled));
}

#[test]
fn embed_only_set_is_the_profile_embed_models() {
    let s = embed_only_set(ROLE_MAP_JSON, "linux").unwrap();
    assert_eq!(s.models, vec![EMB.to_string()]);
}

fn book(room: u64, main: &[(&str, u64)]) -> std::sync::Mutex<crate::router_residency::Residency> {
    use crate::router_residency::{Residency, ResidentModel};
    std::sync::Mutex::new(Residency {
        room_mib: room,
        residents: main
            .iter()
            .map(|(m, mib)| ResidentModel {
                model: m.to_string(),
                lane: tillandsias_core::experts_rungs::Lane::Main,
                resident_mib: *mib,
            })
            .collect(),
        ..Residency::default()
    })
}

#[test]
fn default_embed_preload_sends_the_batch_args_and_records_experts_lane() {
    let f = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[(CHAT, "llm")],
        1,
        1,
    );
    let set = embed_only_set(ROLE_MAP_JSON, "linux").unwrap();
    let b = book(0, &[]);
    let r = preload_embed_via_residency(&f, &set, &b, &fast(), &|_| {});
    assert!(
        matches!(r, RolePreload::Done { ref loaded, .. } if loaded == &vec![EMB.to_string()]),
        "{r:?}"
    );
    assert_eq!(f.loaded_ids(), vec![EMB.to_string()]);
    let body: serde_json::Value = serde_json::from_str(&f.loads.borrow()[0]).unwrap();
    assert_eq!(body["llamacpp_args"], "--parallel 1 -b 2048 -ub 2048");
    assert_eq!(body["ctx_size"], 2048);
    let bk = b.lock().unwrap();
    let st = bk.status();
    assert_eq!(st["experts"][0]["model"], EMB);
    assert_eq!(st["main"][0]["model"], CHAT, "the resident chat stays main");
}

#[test]
fn embed_preload_never_evicts_the_main_lane() {
    // A plan sized the room: 512 MiB free, the main model holds 6000.
    let f = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[(CHAT, "llm")],
        1,
        1,
    );
    let set = embed_only_set(ROLE_MAP_JSON, "linux").unwrap();
    let b = book(512, &[(CHAT, 6_000)]);
    let r = preload_embed_via_residency(&f, &set, &b, &fast(), &|_| {});
    assert!(
        matches!(r, RolePreload::LoadFailed { ref error, .. } if error.contains("would-evict-main")),
        "{r:?}"
    );
    assert!(f.loads.borrow().is_empty(), "no /load reached lemond");
    assert!(f.resident.borrow().iter().any(|(m, _)| m == CHAT));
    // Room enough: it loads, and the main model stays.
    let f2 = Fake::new(
        models_body(&[(EMB, true, "embedding"), (CHAT, true, "llm")]),
        &[(CHAT, "llm")],
        1,
        1,
    );
    let b2 = book(4_096, &[(CHAT, 6_000)]);
    let r2 = preload_embed_via_residency(&f2, &set, &b2, &fast(), &|_| {});
    assert!(matches!(r2, RolePreload::Done { .. }), "{r2:?}");
    assert_eq!(b2.lock().unwrap().room_mib, 4_096 - 1_024);
}
