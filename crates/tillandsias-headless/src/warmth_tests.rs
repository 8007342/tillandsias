//! Tests for warmth (order 2689-b2tf). Fixtures only: a fake Lemonade, fake
//! PSI and power signals, an in-memory event sink. No network, no real
//! Lemonade, no model is loaded.
//!
//! @trace order:2689-b2tf, order:2686-wvip

use super::*;
use crate::lemonade_role_preload::{DEFAULT_EVICT_ORDER, preload_set, warmth_policy};
use crate::load_admission::Policy;
use std::cell::RefCell;

const EMB: &str = "emb";
const RTR: &str = "rtr";
const CODE: &str = "code";

struct Fake {
    downloaded: Vec<String>,
    /// (name, type, busy)
    resident: RefCell<Vec<(String, String, bool)>>,
    llm_max: i64,
    loads: RefCell<Vec<String>>,
    unloads: RefCell<Vec<String>>,
    /// Every /load body, verbatim (2737-a5zp).
    bodies: RefCell<Vec<String>>,
}

fn kind(id: &str) -> &'static str {
    if id == EMB { "embedding" } else { "llm" }
}

impl Fake {
    fn new(resident: &[&str], downloaded: &[&str], llm_max: i64) -> Self {
        Self {
            downloaded: downloaded.iter().map(|s| s.to_string()).collect(),
            resident: RefCell::new(
                resident
                    .iter()
                    .map(|m| (m.to_string(), kind(m).to_string(), false))
                    .collect(),
            ),
            llm_max,
            loads: RefCell::new(Vec::new()),
            unloads: RefCell::new(Vec::new()),
            bodies: RefCell::new(Vec::new()),
        }
    }
    fn names(&self) -> Vec<String> {
        self.resident.borrow().iter().map(|r| r.0.clone()).collect()
    }
}

fn model_of(body: &str) -> String {
    serde_json::from_str::<serde_json::Value>(body).unwrap()["model_name"]
        .as_str()
        .unwrap()
        .to_string()
}

impl PreloadAdmin for Fake {
    fn models_raw(&self) -> Result<String, String> {
        let data: Vec<_> = self
            .downloaded
            .iter()
            .map(|id| serde_json::json!({"id": id, "downloaded": true, "type": kind(id)}))
            .collect();
        Ok(serde_json::json!({ "data": data }).to_string())
    }
    fn health_raw(&self) -> Result<String, String> {
        let loaded: Vec<_> = self
            .resident
            .borrow()
            .iter()
            .map(|(n, t, b)| serde_json::json!({"model_name": n, "type": t, "is_busy": b}))
            .collect();
        Ok(
            serde_json::json!({"status": "ok", "all_models_loaded": loaded,
            "max_models": {"llm": self.llm_max, "embedding": 1}})
            .to_string(),
        )
    }
    fn load(&self, body: &str) -> Result<(), String> {
        let m = model_of(body);
        self.loads.borrow_mut().push(m.clone());
        self.bodies.borrow_mut().push(body.to_string());
        self.resident
            .borrow_mut()
            .push((m.clone(), kind(&m).to_string(), false));
        Ok(())
    }
    fn unload(&self, body: &str) -> Result<(), String> {
        let m = model_of(body);
        self.unloads.borrow_mut().push(m.clone());
        self.resident.borrow_mut().retain(|r| r.0 != m);
        Ok(())
    }
}

struct Signals {
    psi: Option<f64>,
    battery: bool,
}
impl HostSignals for Signals {
    fn psi_some_avg10(&self) -> Option<f64> {
        self.psi
    }
    fn on_battery(&self) -> bool {
        self.battery
    }
}
const CALM: Signals = Signals {
    psi: Some(0.0),
    battery: false,
};

#[derive(Default)]
struct VecSink(RefCell<Vec<WarmthEvent>>);
impl WarmthSink for VecSink {
    fn emit(&self, e: &WarmthEvent) {
        self.0.borrow_mut().push(e.clone());
    }
}
impl VecSink {
    fn names(&self) -> Vec<&'static str> {
        self.0.borrow().iter().map(|e| e.name()).collect()
    }
}

/// A role map with one model per role; `extra` is spliced into the profile.
fn map(preload: &[&str], max_resident: usize, extra: &str) -> String {
    format!(
        r#"{{"profiles":{{"t":{{"max_resident":{max_resident},"chat_ctx_size":8192,
        "preload":{},
        "roles":{{"EMBED":["emb"],"ROUTER":["rtr"],"CODE":["code"],"VISION":["vis"],
                 "TTS":["tts"],"IMAGE":["img"],"MUSIC":["mus"]}}{extra}}}}}}}"#,
        serde_json::to_string(preload).unwrap()
    )
}

const PINNED: &str =
    r#","pin":["emb"],"evict_order":["MUSIC","IMAGE","TTS","VISION","CODE","ROUTER"]"#;

fn warmth(json: &str) -> Warmth {
    Warmth::new(
        preload_set(json, "t").unwrap(),
        warmth_policy(json, "t").unwrap(),
    )
}

fn adm() -> Mutex<Admission> {
    Mutex::new(Admission::new(Policy::default()))
}

const ALL: [&str; 7] = ["emb", "rtr", "code", "vis", "tts", "img", "mus"];

// (a) ---------------------------------------------------------------------

#[test]
fn a_the_pinned_embed_is_never_evicted_when_max_loaded_is_at_least_2() {
    let mut w = warmth(&map(&[EMB, RTR], 3, PINNED));
    let fake = Fake::new(&[EMB, RTR, "vis"], &ALL, 8);
    let sink = VecSink::default();
    let t0 = Instant::now();
    // On battery every evictable model goes; the pin stays.
    let out = w.handle(
        Trigger::Power { on_battery: true },
        &fake,
        &adm(),
        &CALM,
        &sink,
        t0,
    );
    assert_eq!(out.evicted, vec!["vis".to_string(), RTR.to_string()]);
    assert_eq!(fake.names(), vec![EMB.to_string()]);
    // Under pressure with only the pin left, nothing is evicted.
    let out = w.handle(Trigger::Pressure(90.0), &fake, &adm(), &CALM, &sink, t0);
    assert!(out.evicted.is_empty());
    assert!(fake.unloads.borrow().iter().all(|m| m != EMB));
}

#[test]
fn a_the_embed_is_not_pinned_when_max_loaded_is_1() {
    let mut w = warmth(&map(&[RTR], 1, PINNED));
    let fake = Fake::new(&[EMB], &ALL, 8);
    let sink = VecSink::default();
    let out = w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    assert_eq!(out.evicted, vec![EMB.to_string()]);
    assert_eq!(out.loaded, vec![RTR.to_string()]);
    assert_eq!(sink.names(), vec!["warmth.evicted", "warmth.loaded"]);
}

// (b) ---------------------------------------------------------------------

#[test]
fn b_the_eviction_order_is_followed() {
    let mut w = warmth(&map(&[EMB], 8, PINNED));
    let fake = Fake::new(&["rtr", "vis", "mus", "tts", "img", EMB], &ALL, 8);
    let out = w.handle(
        Trigger::Power { on_battery: true },
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        Instant::now(),
    );
    assert_eq!(out.evicted, vec!["mus", "img", "tts", "vis", "rtr"]);
}

#[test]
fn b_pressure_evicts_one_model_the_earliest_in_the_order() {
    let mut w = warmth(&map(&[EMB], 8, PINNED));
    let fake = Fake::new(&["rtr", "tts", "vis"], &ALL, 8);
    let out = w.handle(
        Trigger::Pressure(50.0),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        Instant::now(),
    );
    assert_eq!(out.evicted, vec!["tts"]);
}

// (c) ---------------------------------------------------------------------

#[test]
fn c_code_is_not_evicted_before_10_minutes_idle() {
    let mut w = warmth(&map(&[EMB], 4, PINNED));
    let fake = Fake::new(&[CODE, RTR], &ALL, 8);
    let t0 = Instant::now();
    // CODE comes before ROUTER in the order, but is fresh: ROUTER goes.
    let out = w.handle(
        Trigger::Pressure(50.0),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        t0,
    );
    assert_eq!(out.evicted, vec![RTR.to_string()]);
    // Still fresh at exactly 10 minutes: nothing left to evict.
    let out = w.handle(
        Trigger::Pressure(50.0),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        t0 + CODE_IDLE,
    );
    assert!(out.evicted.is_empty());
    // Past 10 minutes idle: CODE goes.
    let out = w.handle(
        Trigger::Pressure(50.0),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        t0 + CODE_IDLE + Duration::from_secs(1),
    );
    assert_eq!(out.evicted, vec![CODE.to_string()]);
}

#[test]
fn c_a_busy_code_model_resets_its_idle_clock() {
    let mut w = warmth(&map(&[EMB], 4, PINNED));
    let fake = Fake::new(&[CODE], &ALL, 8);
    let t0 = Instant::now();
    w.handle(
        Trigger::Pressure(0.0),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        t0,
    );
    fake.resident.borrow_mut()[0].2 = true;
    let t1 = t0 + Duration::from_secs(9 * 60);
    w.handle(
        Trigger::Pressure(0.0),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        t1,
    );
    fake.resident.borrow_mut()[0].2 = false;
    let out = w.handle(
        Trigger::Pressure(50.0),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        t0 + Duration::from_secs(11 * 60),
    );
    assert!(out.evicted.is_empty(), "used 2 minutes ago");
}

// (d) ---------------------------------------------------------------------

#[test]
fn d_psi_and_battery_only_unload_never_load() {
    // Room for everything and the whole preload missing: a load trigger
    // would load. PSI and power triggers must not.
    let mut w = warmth(&map(&[EMB, RTR, CODE], 4, PINNED));
    let fake = Fake::new(&["vis"], &ALL, 8);
    let a = adm();
    let t0 = Instant::now();
    for t in [
        Trigger::Pressure(90.0),
        Trigger::Pressure(0.0),
        Trigger::Power { on_battery: true },
        Trigger::Power { on_battery: false },
    ] {
        w.handle(t, &fake, &a, &CALM, &VecSink::default(), t0);
    }
    assert!(
        fake.loads.borrow().is_empty(),
        "a PSI or power event sent /load"
    );
    assert_eq!(*fake.unloads.borrow(), vec!["vis".to_string()]);
}

#[test]
fn d_while_pressured_or_on_battery_nothing_loads_even_on_forge_open() {
    let mut w = warmth(&map(&[EMB, RTR], 4, PINNED));
    let fake = Fake::new(&[], &ALL, 8);
    let hot = Signals {
        psi: Some(40.0),
        battery: false,
    };
    let battery = Signals {
        psi: Some(0.0),
        battery: true,
    };
    for s in [&hot, &battery] {
        w.handle(
            Trigger::ForgeOpen("p".into()),
            &fake,
            &adm(),
            s,
            &VecSink::default(),
            Instant::now(),
        );
        w.handle(
            Trigger::Reconcile,
            &fake,
            &adm(),
            s,
            &VecSink::default(),
            Instant::now(),
        );
    }
    assert!(fake.loads.borrow().is_empty());
}

// (e) ---------------------------------------------------------------------

#[test]
fn e_a_churn_busy_means_no_load_and_no_unload() {
    // llm pool of 1 holds ROUTER: loading CODE would evict, so admission is
    // asked and records it. A second evicting load inside the floor is Busy.
    let mut w = warmth(&map(&[RTR, CODE], 1, PINNED));
    let fake = Fake::new(&["vis"], &ALL, 1);
    let a = adm();
    let t0 = Instant::now();
    // Admission already saw an evicting load on this GPU a moment ago.
    let slots = [Slot {
        name: "x".into(),
        pool: "standard/llm".into(),
        busy: false,
    }];
    assert!(matches!(
        a.lock()
            .unwrap()
            .advise("relay", "y", "standard/llm", 1, &slots, t0),
        Advice::Admit { evicts: Some(_) }
    ));
    let sink = VecSink::default();
    let out = w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &a,
        &CALM,
        &sink,
        t0 + Duration::from_secs(1),
    );
    assert!(fake.loads.borrow().is_empty(), "Busy must mean no /load");
    assert!(fake.unloads.borrow().is_empty(), "Busy must mean no unload");
    assert!(out.loaded.is_empty());
    assert_eq!(sink.names(), vec!["warmth.refused"]);
}

#[test]
fn e_an_admitted_evicting_load_is_recorded_by_admission() {
    let mut w = warmth(&map(&[RTR], 1, PINNED));
    let fake = Fake::new(&["vis"], &ALL, 1);
    let a = adm();
    let t0 = Instant::now();
    let out = w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &a,
        &CALM,
        &VecSink::default(),
        t0,
    );
    assert_eq!(out.loaded, vec![RTR.to_string()]);
    // The swap warmth made counts toward the floor for the next client.
    let slots = [Slot {
        name: RTR.into(),
        pool: "standard/llm".into(),
        busy: false,
    }];
    assert!(matches!(
        a.lock().unwrap().advise(
            "relay",
            CODE,
            "standard/llm",
            1,
            &slots,
            t0 + Duration::from_secs(1)
        ),
        Advice::Busy { .. }
    ));
}

// (f) ---------------------------------------------------------------------

#[test]
fn f_the_reconcile_is_a_silent_no_op_when_states_match() {
    let mut w = warmth(&map(&[EMB, RTR], 3, PINNED));
    let fake = Fake::new(&[EMB, RTR], &ALL, 8);
    let sink = VecSink::default();
    let out = w.handle(
        Trigger::Reconcile,
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    assert_eq!(out, Outcome::default());
    assert!(sink.0.borrow().is_empty());
    assert!(fake.loads.borrow().is_empty() && fake.unloads.borrow().is_empty());
}

#[test]
fn f_the_reconcile_logs_and_repairs_when_states_differ() {
    let mut w = warmth(&map(&[EMB, RTR], 3, PINNED));
    let fake = Fake::new(&[EMB], &ALL, 8);
    let out = w.handle(
        Trigger::Reconcile,
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        Instant::now(),
    );
    assert!(out.logged);
    assert_eq!(out.loaded, vec![RTR.to_string()]);
}

// (g) ---------------------------------------------------------------------

#[test]
fn g_a_non_role_model_is_never_loaded() {
    let mut w = warmth(&map(&["rogue", RTR], 3, PINNED));
    let fake = Fake::new(&[], &["rogue", EMB, RTR], 8);
    let sink = VecSink::default();
    w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    w.handle(
        Trigger::Reconcile,
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    assert!(!fake.loads.borrow().iter().any(|m| m == "rogue"));
    assert!(
        sink.0.borrow().iter().any(|e| matches!(e,
        WarmthEvent::Refused { model, reason } if model == "rogue" && reason == "not_in_role_set"))
    );
}

#[test]
fn g_a_non_role_resident_is_never_unloaded_and_nothing_is_pulled() {
    let mut w = warmth(&map(&[EMB, RTR], 3, PINNED));
    // RTR is not downloaded: refused, never pulled.
    let fake = Fake::new(&["someone-elses"], &[EMB], 8);
    let sink = VecSink::default();
    w.handle(
        Trigger::Power { on_battery: true },
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    assert!(fake.unloads.borrow().is_empty());
    assert_eq!(*fake.loads.borrow(), vec![EMB.to_string()]);
    assert!(sink.0.borrow().iter().any(|e| matches!(e,
        WarmthEvent::Refused { model, reason } if model == RTR && reason == "not_downloaded")));
}

// (h) ---------------------------------------------------------------------

#[test]
fn h_warmth_never_writes_the_cap_record() {
    let src = include_str!("warmth.rs");
    let code = src.split("#[cfg(test)]").next().unwrap();
    for banned in [
        "capability",
        "CapabilityDocument",
        "write_capability_cache",
        "record_measurement",
        "accel_probe",
    ] {
        assert!(!code.contains(banned), "warmth.rs names {banned}");
    }
}

// Plumbing ---------------------------------------------------------------

#[test]
fn forge_open_for_a_new_project_is_a_project_switch_and_both_load() {
    let mut w = warmth(&map(&[EMB, RTR], 3, PINNED));
    let fake = Fake::new(&[], &ALL, 8);
    let out = w.handle(
        Trigger::ForgeOpen("a".into()),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        Instant::now(),
    );
    assert_eq!(out.loaded, vec![EMB.to_string(), RTR.to_string()]);
    fake.resident.borrow_mut().clear();
    let out = w.handle(
        Trigger::ForgeOpen("b".into()),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        Instant::now(),
    );
    assert_eq!(out.loaded.len(), 2);
}

#[test]
fn none_loadable_when_every_resident_is_protected() {
    let mut w = warmth(&map(&[EMB, CODE, RTR], 2, PINNED));
    let fake = Fake::new(&[EMB, CODE], &ALL, 8);
    let sink = VecSink::default();
    w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    assert_eq!(
        sink.names(),
        Vec::<&str>::new(),
        "desired is capped at max_loaded: emb+code"
    );
    let mut w = warmth(&map(&[EMB, RTR], 2, PINNED));
    let sink = VecSink::default();
    w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    assert_eq!(sink.names(), vec!["warmth.none_loadable"]);
    assert!(fake.loads.borrow().is_empty());
}

#[test]
fn a_profile_without_pin_or_order_gets_the_design_defaults() {
    let p = warmth_policy(&map(&[EMB], 3, ""), "t").unwrap();
    assert_eq!(p.pin, vec![EMB.to_string()]);
    assert_eq!(
        p.evict_order,
        DEFAULT_EVICT_ORDER.map(String::from).to_vec()
    );
    assert_eq!(p.defaulted, vec!["pin", "evict_order"]);
    let p = warmth_policy(&map(&[EMB], 3, PINNED), "t").unwrap();
    assert!(p.defaulted.is_empty());
}

#[test]
fn the_linux_profiles_pin_their_embed_and_carry_the_order() {
    let json = crate::lemonade_role_preload::ROLE_MAP_JSON;
    for profile in ["linux", "linux-cuda"] {
        let p = warmth_policy(json, profile).unwrap();
        assert!(p.defaulted.is_empty(), "{profile}");
        let embeds: Vec<&String> = p
            .roles
            .iter()
            .filter(|(r, _)| r == "EMBED")
            .map(|(_, m)| m)
            .collect();
        assert!(
            !p.pin.is_empty() && p.pin.iter().all(|m| embeds.contains(&m)),
            "{profile}"
        );
        assert_eq!(
            p.evict_order,
            DEFAULT_EVICT_ORDER.map(String::from).to_vec()
        );
    }
}

#[test]
fn psi_and_power_parsers() {
    let psi = "some avg10=12.50 avg60=3.00 avg300=1.00 total=1\nfull avg10=1.00 avg60=0 avg300=0 total=0\n";
    assert_eq!(parse_psi_some_avg10(psi), Some(12.5));
    assert_eq!(parse_psi_some_avg10("garbage"), None);
    let s = |v: &[(&str, &str)]| {
        v.iter()
            .map(|(a, b)| (a.to_string(), b.to_string()))
            .collect::<Vec<_>>()
    };
    assert!(on_battery_from(&s(&[("Mains", "0"), ("Battery", "")])));
    assert!(!on_battery_from(&s(&[("Mains", "1"), ("Battery", "")])));
    assert!(
        !on_battery_from(&s(&[("USB", "0")])),
        "a desktop is never on battery"
    );
}

#[test]
fn warmth_talks_to_localhost_never_127() {
    let src = include_str!("warmth.rs");
    assert!(!src.contains("127.0.0.1"));
    assert_eq!(crate::lemonade_host::PROBE_HOST, "localhost");
}

#[test]
fn the_psi_threshold_is_marked_unmeasured() {
    // 2690-7wh8: the number must not look calibrated until it is measured.
    let src = include_str!("warmth.rs");
    let at = src.find("pub(crate) const PSI_THRESHOLD").unwrap();
    let doc = &src[src[..at].rfind("pub(crate) const").unwrap_or(0)..at];
    assert!(
        doc.contains("unmeasured:"), // source-pin-ok: the doc marker on the const is itself the contract (2690-7wh8)
        "PSI_THRESHOLD lost its unmeasured: marker"
    );
}

// Pins on Lemonade >= 2026.48.3 (doris's API note, upstream docs/api/lemonade.md
// and src/cpp/server/eviction_engine.cpp) --------------------------------

struct R {
    name: String,
    pinned: bool,
    status: &'static str,
    idle: u64,
}

/// A fake upstream with the eviction engine: an unpinned model is downsized
/// after 60 s idle and evicted after 300 s; a pinned one is skipped.
struct PinFake {
    version: &'static str,
    resident: RefCell<Vec<R>>,
    calls: RefCell<Vec<String>>,
    bodies: RefCell<Vec<String>>,
    slots_pinned: bool,
}

impl PinFake {
    fn new(version: &'static str, resident: &[(&str, bool)]) -> Self {
        Self {
            version,
            resident: RefCell::new(
                resident
                    .iter()
                    .map(|(n, p)| R {
                        name: n.to_string(),
                        pinned: *p,
                        status: "ready",
                        idle: 0,
                    })
                    .collect(),
            ),
            calls: RefCell::new(Vec::new()),
            bodies: RefCell::new(Vec::new()),
            slots_pinned: false,
        }
    }
    fn advance(&self, secs: u64) {
        let mut r = self.resident.borrow_mut();
        for m in r.iter_mut().filter(|m| !m.pinned) {
            m.idle += secs;
            if m.idle >= 60 {
                m.status = "downsized";
            }
        }
        r.retain(|m| m.pinned || m.idle < 300);
    }
    fn status(&self, name: &str) -> Option<&'static str> {
        self.resident
            .borrow()
            .iter()
            .find(|m| m.name == name)
            .map(|m| m.status)
    }
}

impl PreloadAdmin for PinFake {
    fn models_raw(&self) -> Result<String, String> {
        let data: Vec<_> = ALL
            .iter()
            .map(|id| serde_json::json!({"id": id, "downloaded": true, "type": kind(id)}))
            .collect();
        Ok(serde_json::json!({ "data": data }).to_string())
    }
    fn health_raw(&self) -> Result<String, String> {
        let loaded: Vec<_> = self
            .resident
            .borrow()
            .iter()
            .map(|m| {
                serde_json::json!({"model_name": m.name, "type": kind(&m.name),
                "pinned": m.pinned, "status": m.status})
            })
            .collect();
        Ok(serde_json::json!({"status": "ok", "version": self.version,
            "all_models_loaded": loaded, "max_models": {"llm": 8, "embedding": 1}})
        .to_string())
    }
    fn load(&self, body: &str) -> Result<(), String> {
        self.bodies.borrow_mut().push(body.to_string());
        let v: serde_json::Value = serde_json::from_str(body).unwrap();
        let m = v["model_name"].as_str().unwrap().to_string();
        let pinned = v.get("pinned").and_then(|p| p.as_bool());
        self.calls.borrow_mut().push(format!(
            "load:{m}:pinned={}",
            pinned.map_or("-".into(), |p| p.to_string())
        ));
        let mut r = self.resident.borrow_mut();
        if let Some(x) = r.iter_mut().find(|x| x.name == m) {
            if let Some(p) = pinned {
                x.pinned = p;
            }
            return Ok(());
        }
        if self.slots_pinned {
            return Err(r#"host Lemonade answered HTTP 409 on /api/v1/load: {"error":{"type":"slots_pinned_error"}}"#.into());
        }
        r.push(R {
            name: m,
            pinned: pinned.unwrap_or(false),
            status: "ready",
            idle: 0,
        });
        Ok(())
    }
    fn unload(&self, body: &str) -> Result<(), String> {
        let m = model_of(body);
        self.calls.borrow_mut().push(format!("unload:{m}"));
        self.resident.borrow_mut().retain(|x| x.name != m);
        Ok(())
    }
}

fn no_save_options(f: &PinFake) {
    assert!(
        f.bodies
            .borrow()
            .iter()
            .all(|b| !b.contains("save_options")),
        "save_options was sent"
    );
}

#[test]
fn pin_a_pinned_role_survives_300s_idle_and_an_unpinned_one_is_downsized() {
    let mut w = warmth(&map(&[EMB, RTR], 3, PINNED));
    let fake = PinFake::new("2026.50.7", &[]);
    let out = w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        Instant::now(),
    );
    assert_eq!(out.loaded, vec![EMB.to_string(), RTR.to_string()]);
    assert_eq!(
        *fake.calls.borrow(),
        vec![
            "load:emb:pinned=true".to_string(),
            "load:rtr:pinned=-".to_string()
        ]
    );
    fake.advance(60);
    assert_eq!(fake.status(RTR), Some("downsized"));
    assert_eq!(fake.status(EMB), Some("ready"));
    // Downsized still counts as resident: the reconcile is a silent no-op.
    let sink = VecSink::default();
    let out = w.handle(
        Trigger::Reconcile,
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    assert_eq!(out, Outcome::default());
    assert!(sink.0.borrow().is_empty());
    fake.advance(240);
    assert_eq!(
        fake.status(EMB),
        Some("ready"),
        "the pin survives 300 s idle"
    );
    assert_eq!(
        fake.status(RTR),
        None,
        "the unpinned role is evicted at 300 s"
    );
    no_save_options(&fake);
}

#[test]
fn pin_the_unpin_comes_before_the_unload_on_a_swap() {
    let mut w = warmth(&map(&[EMB, RTR], 2, PINNED));
    let fake = PinFake::new("2026.50.7", &[(EMB, true), ("vis", true)]);
    let out = w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        Instant::now(),
    );
    assert_eq!(out.evicted, vec!["vis".to_string()]);
    let calls = fake.calls.borrow();
    let unpin = calls
        .iter()
        .position(|c| c == "load:vis:pinned=false")
        .expect("unpinned");
    let unload = calls
        .iter()
        .position(|c| c == "unload:vis")
        .expect("unloaded");
    assert_eq!(unload, unpin + 1, "unpin right before unload: {calls:?}");
    no_save_options(&fake);
}

#[test]
fn pin_a_409_slots_pinned_error_is_busy_not_a_crash() {
    let mut w = warmth(&map(&[EMB, RTR], 3, PINNED));
    let mut fake = PinFake::new("2026.50.7", &[(EMB, true)]);
    fake.slots_pinned = true;
    let sink = VecSink::default();
    let out = w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    assert!(out.loaded.is_empty());
    assert!(sink.0.borrow().iter().any(|e| matches!(e,
        WarmthEvent::Refused { model, reason } if model == RTR && reason == "busy: slots_pinned_error")));
}

#[test]
fn pin_a_resident_unpinned_pin_is_pinned_and_nothing_new_loads() {
    let mut w = warmth(&map(&[EMB], 3, PINNED));
    let fake = PinFake::new("2026.50.7", &[(EMB, false)]);
    w.handle(
        Trigger::Reconcile,
        &fake,
        &adm(),
        &CALM,
        &VecSink::default(),
        Instant::now(),
    );
    assert_eq!(
        *fake.calls.borrow(),
        vec!["load:emb:pinned=true".to_string()]
    );
    no_save_options(&fake);
}

#[test]
fn pin_an_old_or_unknown_lemonade_gets_no_pinned_field_and_no_unpin() {
    for v in ["2026.47.9", "unknown"] {
        let mut w = warmth(&map(&[EMB, RTR], 2, PINNED));
        let fake = PinFake::new(v, &[("vis", false)]);
        w.handle(
            Trigger::ForgeOpen("p".into()),
            &fake,
            &adm(),
            &CALM,
            &VecSink::default(),
            Instant::now(),
        );
        assert!(
            fake.bodies.borrow().iter().all(|b| !b.contains("pinned")),
            "{v}"
        );
    }
}

#[test]
fn pin_the_version_check() {
    use crate::lemonade_role_preload::supports_pin;
    assert!(supports_pin(Some("2026.48.3")));
    assert!(supports_pin(Some("v2026.50.7")));
    assert!(!supports_pin(Some("2026.48.2")));
    assert!(!supports_pin(Some("unknown")));
    assert!(!supports_pin(None));
}

#[test]
fn pin_the_role_preload_pins_the_profiles_pinned_roles() {
    use crate::lemonade_role_preload::{Backoff, preload_roles};
    let set = preload_set(&map(&[EMB, RTR], 3, PINNED), "t").unwrap();
    let fake = PinFake::new("2026.50.7", &[]);
    let b = Backoff {
        gap: Duration::ZERO,
        retry_delays: vec![],
    };
    preload_roles(&fake, &set, &b, &|_| {});
    assert_eq!(
        *fake.calls.borrow(),
        vec![
            "load:emb:pinned=true".to_string(),
            "load:rtr:pinned=-".to_string()
        ]
    );
    no_save_options(&fake);
}

#[test]
fn pin_no_save_options_in_the_source() {
    for src in [
        include_str!("warmth.rs"),
        include_str!("lemonade_role_preload.rs"),
    ] {
        assert!(!src.contains("\"save_options\""));
    }
}

/// 2727-w6xp: warmth feeds a span's cold_load_ms: every `warmth.loaded`
/// event carries the measured `/load` time on the warmth stream.
#[test]
fn h_warmth_loaded_events_carry_the_measured_load_time() {
    let mut w = warmth(&map(&[EMB, RTR], 3, PINNED));
    let fake = Fake::new(&[], &ALL, 8);
    let sink = VecSink::default();
    w.handle(
        Trigger::ForgeOpen("p".into()),
        &fake,
        &adm(),
        &CALM,
        &sink,
        Instant::now(),
    );
    let loads: Vec<u64> = sink
        .0
        .borrow()
        .iter()
        .filter_map(|e| match e {
            WarmthEvent::Loaded { load_ms, .. } => Some(*load_ms),
            _ => None,
        })
        .collect();
    assert!(!loads.is_empty(), "forge open loads the preload set");
    assert!(
        loads.iter().all(|ms| *ms < 60_000),
        "a fake load is fast: {loads:?}"
    );
}

// 2727-w6xp (task C.4): the first caller of the param_set gate -------------

mod host_tuning_arms {
    use super::*;
    use chrono::TimeZone as _;
    use serde_json::{Value, json};
    use tillandsias_metrics::ab_verdict::{Experiment, verdict_id};
    use tillandsias_metrics::tuning_store::{Store, pinned_param_sets};

    const CTL: &str = "aaaaaaaaaaaa";
    const TRT: &str = "bbbbbbbbbbbb";

    fn now() -> chrono::DateTime<chrono::Utc> {
        chrono::Utc
            .with_ymd_and_hms(2026, 12, 20, 12, 0, 0)
            .unwrap()
    }

    /// The role map with `rtr`'s default param_set = the verdict's control.
    fn tuned_map() -> String {
        map(
            &[RTR],
            3,
            &format!(r#","param_sets":{{"{CTL}":{{"model":"rtr","np":1}}}}"#),
        )
    }

    fn verdict(expires: &str) -> Value {
        let mut v = json!({"v":1,"kind":"router.verdict","exp":"np4-kvu-qwen3-4b",
            "verdict":"promote","reason":"ci-better","metric":"tok_s","seed":7,
            "resamples":10000,"sessions_control":30,"sessions_treatment":30,"spans":120,
            "contaminated":0,"days":8,"control_param_set":CTL,"treatment_param_set":TRT,
            "scope":"host","computed_at":"2026-12-10T12:00:00Z","expires_at":expires});
        v["verdict_id"] = json!(verdict_id(&v));
        v
    }

    /// A store holding a host tuning promoted from `verdict(expires)`.
    fn store(expires: &str) -> (tempfile::TempDir, Store, String) {
        let t = tempfile::tempdir().unwrap();
        let s = Store::open(&t.path().join("router")).unwrap();
        let v = verdict(expires);
        s.write_verdict(&v).unwrap();
        let id = v["verdict_id"].as_str().unwrap().to_string();
        // promote while it is live; expiry is judged again at load time
        let at = chrono::Utc
            .with_ymd_and_hms(2026, 12, 10, 12, 0, 0)
            .unwrap();
        s.promote(&id, at).unwrap();
        (t, s, id)
    }

    fn defaults() -> std::collections::BTreeMap<String, String> {
        role_map_param_sets(&tuned_map(), "t")
    }

    fn run(w: &mut Warmth) -> Outcome {
        let fake = Fake::new(&[], &ALL, 8);
        w.handle(
            Trigger::ForgeOpen("p".into()),
            &fake,
            &adm(),
            &CALM,
            &VecSink::default(),
            Instant::now(),
        )
    }

    #[test]
    fn a_a_valid_host_tuning_is_pinned_and_admitted() {
        let (_t, s, _) = store("2027-01-19T12:00:00Z");
        let ht = host_tuning(&s, &defaults(), now());
        assert_eq!(
            ht,
            Some(HostTuning {
                model: RTR.into(),
                param_set: TRT.into()
            })
        );
        let mut w = warmth(&tuned_map());
        w.set_host_tuning(ht);
        assert_eq!(w.host_pins().into_iter().collect::<Vec<_>>(), vec![TRT]);
        let out = run(&mut w);
        assert!(out.loaded.contains(&RTR.to_string()), "{:?}", out.loaded);
        // 2737-a5zp: TRT is pinned, but this map declares no fields for it,
        // so the load is refused as unknown and the default runs (None). The
        // declared-treatment path is `treatment_load_body`'s arms.
        assert!(out.param_sets.is_empty(), "{:?}", out.param_sets);
    }

    /// Negative control for the gate itself: `Some(id)` with an empty pin set
    /// is refused with why/remedy and nothing loads.
    #[test]
    fn a_negative_control_an_unpinned_set_is_refused_by_the_gate() {
        let r = adm()
            .lock()
            .unwrap()
            .advise_param_set(
                LANE,
                RTR,
                Some(TRT),
                &Default::default(),
                "standard/llm",
                1,
                &[],
                now_instant(),
            )
            .unwrap_err()
            .to_string();
        assert!(r.starts_with(&format!("refused:load-admission:unpinned-param-set:{TRT}")));
        assert!(r.contains("\n  why: ") && r.contains("\n  remedy: "));
    }

    fn now_instant() -> Instant {
        Instant::now()
    }

    #[test]
    fn b_an_expired_verdict_is_never_pinned() {
        let (_t, s, _) = store("2026-12-15T12:00:00Z");
        assert_eq!(host_tuning(&s, &defaults(), now()), None);
    }

    #[test]
    fn c_an_edited_verdict_is_never_pinned() {
        let (t, s, id) = store("2027-01-19T12:00:00Z");
        let p = t.path().join("router/verdicts").join(format!("{id}.json"));
        let body = std::fs::read_to_string(&p)
            .unwrap()
            .replace("\"seed\": 7", "\"seed\": 8");
        std::fs::write(&p, body).unwrap();
        assert_eq!(host_tuning(&s, &defaults(), now()), None);
    }

    #[test]
    fn d_no_tuning_leaves_the_role_map_default_unchanged() {
        let t = tempfile::tempdir().unwrap();
        let s = Store::open(&t.path().join("router")).unwrap();
        assert_eq!(host_tuning(&s, &defaults(), now()), None);
        let mut w = warmth(&tuned_map());
        w.set_host_tuning(None);
        assert!(w.host_pins().is_empty());
        let out = run(&mut w);
        assert!(out.loaded.contains(&RTR.to_string()), "{:?}", out.loaded);
        assert!(out.param_sets.is_empty(), "the default runs as None");
        // a tuning for another model leaves this one on its default too
        w.set_host_tuning(Some(HostTuning {
            model: "code".into(),
            param_set: TRT.into(),
        }));
        assert_eq!(w.tuned_param_set(RTR), None);
    }

    #[test]
    fn e_a_set_experiments_flag_does_not_make_warmth_pin_an_arm() {
        let t = tempfile::tempdir().unwrap();
        let s = Store::open(&t.path().join("router")).unwrap();
        let e = Experiment::from_json(&json!({"id":"exp2","metric":"tok_s",
            "arms":{"control":{"param_set":CTL},"treatment":{"param_set":TRT}}}))
        .unwrap();
        std::fs::write(
            t.path().join("router/experiments.json"),
            json!({"experiments":[{"id":"exp2","metric":"tok_s",
                "arms":{"control":{"param_set":CTL},"treatment":{"param_set":TRT}}}]})
            .to_string(),
        )
        .unwrap();
        // the flag enables the arm for the store's pin set ...
        let on = pinned_param_sets(&s, &[e], Some("exp2"), now());
        assert!(on.contains(TRT), "positive control: the flag pins the arm");
        // ... but warmth's host-only resolver never pins it
        assert_eq!(host_tuning(&s, &defaults(), now()), None);
        let mut w = warmth(&tuned_map());
        w.set_host_tuning(host_tuning(&s, &defaults(), now()));
        let out = run(&mut w);
        assert!(out.param_sets.is_empty());
    }
}

// 2737-a5zp: a promoted tuning reaches the /load body -----------------------

mod treatment_load_body {
    use super::*;
    use crate::lemonade_role_preload::load_body_with;
    use serde_json::{Value, json};

    /// The treatment's declared fields (llama.cpp args + ctx for `rtr`).
    fn treatment() -> serde_json::Map<String, Value> {
        json!({"model":"rtr","backend":"llamacpp:cuda","ctx_size":4096,
               "b":1024,"ub":256,"np":2,"kv_unified":1})
        .as_object()
        .unwrap()
        .clone()
    }

    fn trt_id() -> String {
        tillandsias_metrics::param_set::id(&treatment()).unwrap()
    }

    /// A role map declaring `fields` under `key` as a treatment of `rtr`.
    fn map_with(key: &str, fields: &serde_json::Map<String, Value>) -> String {
        let mut f = fields.clone();
        f.insert("_treatment".into(), json!(true));
        let sets = json!({ key: f });
        map(&[RTR], 3, &format!(r#","param_sets":{sets}"#))
    }

    fn run(json: &str, tuned: Option<&str>) -> (Fake, VecSink, Warmth) {
        let mut w = warmth(json);
        w.set_host_tuning(tuned.map(|p| HostTuning {
            model: RTR.into(),
            param_set: p.into(),
        }));
        let fake = Fake::new(&[], &ALL, 8);
        let sink = VecSink::default();
        w.handle(
            Trigger::ForgeOpen("p".into()),
            &fake,
            &adm(),
            &CALM,
            &sink,
            Instant::now(),
        );
        (fake, sink, w)
    }

    fn rtr_body(fake: &Fake) -> Value {
        let b = fake
            .bodies
            .borrow()
            .iter()
            .find(|b| model_of(b) == RTR)
            .cloned()
            .expect("rtr was loaded");
        serde_json::from_str(&b).unwrap()
    }

    fn refusals(sink: &VecSink) -> Vec<String> {
        sink.0
            .borrow()
            .iter()
            .filter_map(|e| match e {
                WarmthEvent::Refused { reason, .. } => Some(reason.clone()),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn pinned_treatment_args_reach_the_load_body() {
        let id = trt_id();
        let (fake, sink, _) = run(&map_with(&id, &treatment()), Some(&id));
        let b = rtr_body(&fake);
        assert_eq!(b["ctx_size"], json!(4096), "{b}");
        assert_eq!(
            b["llamacpp_args"],
            json!("-b 1024 -ub 256 --parallel 2 --kv-unified"),
            "{b}"
        );
        assert!(refusals(&sink).is_empty(), "{:?}", refusals(&sink));
    }

    /// 2944-w9ms: `ngl` renders `-ngl <n>`; `mmproj_offload` 0 renders
    /// `--no-mmproj-offload` and 1 renders nothing; 2 is refused.
    #[test]
    fn ngl_and_mmproj_offload_render_as_llama_cpp_flags() {
        let mut f = treatment();
        f.insert("ngl".into(), json!(99));
        f.insert("mmproj_offload".into(), json!(0));
        let id = tillandsias_metrics::param_set::id(&f).unwrap();
        let (fake, sink, _) = run(&map_with(&id, &f), Some(&id));
        assert_eq!(
            rtr_body(&fake)["llamacpp_args"],
            json!("-b 1024 -ub 256 -ngl 99 --parallel 2 --kv-unified --no-mmproj-offload")
        );
        assert!(refusals(&sink).is_empty(), "{:?}", refusals(&sink));

        f.insert("mmproj_offload".into(), json!(1));
        let id = tillandsias_metrics::param_set::id(&f).unwrap();
        let (fake, _, _) = run(&map_with(&id, &f), Some(&id));
        assert_eq!(
            rtr_body(&fake)["llamacpp_args"],
            json!("-b 1024 -ub 256 -ngl 99 --parallel 2 --kv-unified")
        );

        f.insert("mmproj_offload".into(), json!(2));
        let id = tillandsias_metrics::param_set::id(&f).unwrap();
        let (_, sink, _) = run(&map_with(&id, &f), Some(&id));
        assert!(
            refusals(&sink)
                .iter()
                .any(|r| r.contains("param-set-bad-value")),
            "{:?}",
            refusals(&sink)
        );
    }

    #[test]
    fn no_pin_leaves_the_load_body_byte_identical() {
        let id = trt_id();
        let json = map_with(&id, &treatment());
        let (fake, _, _) = run(&json, None);
        let want = load_body_with(RTR, &preload_set(&json, "t").unwrap(), None);
        let got = fake
            .bodies
            .borrow()
            .iter()
            .find(|b| model_of(b) == RTR)
            .cloned()
            .unwrap();
        assert_eq!(got, want);
    }

    #[test]
    fn a_tampered_declaration_is_refused_and_the_default_loads() {
        let id = trt_id();
        let mut edited = treatment();
        edited.insert("np".into(), json!(3)); // the key no longer re-derives
        let json = map_with(&id, &edited);
        let (fake, sink, _) = run(&json, Some(&id));
        let r = refusals(&sink);
        assert!(
            r.iter().any(
                |s| s.starts_with(&format!("refused:warmth:param-set-tampered:{id}"))
                    && s.contains("\n  why: ")
                    && s.contains("\n  remedy: ")
            ),
            "{r:?}"
        );
        let want = load_body_with(RTR, &preload_set(&json, "t").unwrap(), None);
        assert_eq!(
            rtr_body(&fake),
            serde_json::from_str::<Value>(&want).unwrap()
        );
    }

    #[test]
    fn an_unknown_id_is_refused_and_the_default_loads() {
        let json = map_with(&trt_id(), &treatment());
        let (fake, sink, _) = run(&json, Some("ffffffffffff"));
        let r = refusals(&sink);
        assert!(
            r.iter().any(
                |s| s.starts_with("refused:warmth:unknown-param-set:ffffffffffff")
                    && s.contains("\n  why: ")
                    && s.contains("\n  remedy: ")
            ),
            "{r:?}"
        );
        let want = load_body_with(RTR, &preload_set(&json, "t").unwrap(), None);
        assert_eq!(
            rtr_body(&fake),
            serde_json::from_str::<Value>(&want).unwrap()
        );
    }
}

// 2918-exrb: the routers' reports decide between models of one rank --------

mod usage_arms {
    use super::*;

    const NOW_MS: u64 = 10_000_000;

    /// Three slots, `emb` pinned, `vis` and `vis2` of one rank; `rtr` needs a
    /// slot. Warmth loaded both VISION models `loaded_ago` s ago in 5 s each.
    fn arm(loaded_ago: u64) -> (Warmth, Fake, Instant) {
        let json = map(&[EMB, RTR], 3, PINNED).replace(r#"["vis"]"#, r#"["vis","vis2"]"#);
        let mut w = warmth(&json);
        let t0 = Instant::now();
        for m in ["vis", "vis2"] {
            w.loads.insert(m.into(), (t0, 5.0));
        }
        let fake = Fake::new(&[EMB, "vis", "vis2"], &ALL, 8);
        (w, fake, t0 + Duration::from_secs(loaded_ago))
    }

    fn used(idle_s: &[(&str, u64)]) -> Option<(Usage, u64)> {
        let mut u = Usage::default();
        for (m, idle) in idle_s {
            assert!(u.observe(&serde_json::json!({"kind": "router.decision",
                "outcome": "ok", "model": m, "ts_ms": NOW_MS - idle * 1000})));
        }
        Some((u, NOW_MS))
    }

    fn run(w: &mut Warmth, fake: &Fake, t: Trigger, now: Instant) -> (Outcome, VecSink) {
        let sink = VecSink::default();
        let out = w.handle(t, fake, &adm(), &CALM, &sink, now);
        (out, sink)
    }

    fn basis(sink: &VecSink) -> Option<UsageBasis> {
        sink.0.borrow().iter().find_map(|e| match e {
            WarmthEvent::Evicted { usage, .. } => *usage,
            _ => None,
        })
    }

    #[test]
    fn the_reports_choose_between_models_of_one_rank_and_the_event_says_why() {
        let (mut w, fake, now) = arm(1000);
        w.set_usage(used(&[("vis", 50), ("vis2", 400)]));
        let (out, sink) = run(&mut w, &fake, Trigger::ForgeOpen("p".into()), now);
        assert_eq!(out.evicted, ["vis2"]);
        assert_eq!(out.loaded, [RTR]);
        let want = UsageBasis {
            idle_s: 400.0,
            load_s: 5.0,
            k: router_usage::DWELL_K_START,
        };
        assert_eq!(basis(&sink), Some(want));
    }

    /// Off, or on with no report or no measured load: today's choice.
    #[test]
    fn without_the_flag_or_the_numbers_the_choice_is_as_before() {
        for case in ["off", "no report", "no load time"] {
            let (mut w, fake, now) = arm(1000);
            match case {
                "no report" => w.set_usage(used(&[])),
                "no load time" => {
                    w.set_usage(used(&[("vis", 50), ("vis2", 400)]));
                    w.loads.clear();
                }
                _ => {}
            }
            let (out, sink) = run(&mut w, &fake, Trigger::ForgeOpen("p".into()), now);
            assert_eq!(out.evicted, ["vis"], "{case}");
            assert_eq!(basis(&sink), None, "{case}");
        }
    }

    /// The reports reach warmth from the process that collects them.
    #[test]
    fn the_reports_another_process_collected_choose_too() {
        use crate::router_residency::tests::{REPORTS, finished};
        let _l = crate::imagegen_warm::test_seam::LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let _g = crate::imagegen_tool::SEAM_TEST_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let digest = tillandsias_metrics::curated_digest::Digest::open(dir.path()).unwrap();
        for line in [
            finished("chat", "vis", 0, 50),
            finished("chat", "vis2", 0, 400),
        ] {
            assert_eq!(
                digest.handle_line(&line),
                "ok:curated-event:router.decision"
            );
        }
        *REPORTS.lock().unwrap_or_else(|e| e.into_inner()) = Some(dir.path().to_path_buf());
        let usage = reported_usage();
        *REPORTS.lock().unwrap_or_else(|e| e.into_inner()) = None;
        let (mut w, fake, now) = arm(1000);
        w.set_usage(Some(usage));
        let (out, sink) = run(&mut w, &fake, Trigger::ForgeOpen("p".into()), now);
        assert_eq!(out.evicted, ["vis2"]);
        let idle_s = basis(&sink).unwrap().idle_s;
        assert!((399.0..430.0).contains(&idle_s), "{idle_s}");
    }

    #[test]
    fn the_rank_still_decides_before_the_reports() {
        let (mut w, _, now) = arm(1000);
        w.set_usage(used(&[("vis2", 400)]));
        let fake = Fake::new(&[EMB, "mus", "vis2"], &ALL, 8);
        let (out, _) = run(&mut w, &fake, Trigger::ForgeOpen("p".into()), now);
        assert_eq!(out.evicted, ["mus"]);
    }

    /// Only with the flag on, and only for room: pressure still unloads.
    #[test]
    fn a_model_loaded_within_the_thrash_window_is_not_evicted_for_room() {
        let (mut w, fake, now) = arm(299);
        w.set_usage(used(&[]));
        let (out, sink) = run(&mut w, &fake, Trigger::ForgeOpen("p".into()), now);
        assert!(out.evicted.is_empty() && out.loaded.is_empty());
        assert_eq!(sink.names(), ["warmth.none_loadable"]);
        let (out, _) = run(&mut w, &fake, Trigger::Pressure(90.0), now);
        assert_eq!(out.evicted, ["vis"]);

        let (mut w, fake, now) = arm(300);
        w.set_usage(used(&[]));
        let (out, _) = run(&mut w, &fake, Trigger::ForgeOpen("p".into()), now);
        assert_eq!(out.evicted, ["vis"]);

        let (mut w, fake, now) = arm(299);
        let (out, _) = run(&mut w, &fake, Trigger::ForgeOpen("p".into()), now);
        assert_eq!(out.evicted, ["vis"], "flag off");
    }
}
