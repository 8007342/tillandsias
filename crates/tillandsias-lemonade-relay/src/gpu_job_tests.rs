use super::*;
use crate::BoxFuture;
use crate::chat::{AdmitError, ChatPolicy};
use std::io;

const BIG: &str = "big-35b";
const NPU: &str = "npu-4b";
const IMAGE: &str = "image-15gb";
/// Less than the image model needs, as on doris with Qwen4 loaded.
const TIGHT: Option<u64> = Some(3_000);

/// Lemonade, with every load and unload in order.
#[derive(Default)]
struct Fake {
    loaded: Mutex<Vec<String>>,
    log: Mutex<Vec<String>>,
    broken: BTreeSet<&'static str>,
    no_stand_in: bool,
}

impl Fake {
    fn with(loaded: &[&str]) -> Self {
        Self {
            loaded: Mutex::new(loaded.iter().map(|m| m.to_string()).collect()),
            ..Default::default()
        }
    }
    fn log(&self) -> Vec<String> {
        self.log.lock().unwrap().clone()
    }
    fn job_loads(&self, model: &str) {
        self.loaded.lock().unwrap().push(model.to_string());
    }
}

impl crate::embed::EmbedAdmin for Fake {
    fn models_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        let v = json!({"data": [
            {"id": IMAGE, "size": 15.0},
            {"id": BIG, "size": 34.6},
            {"id": NPU, "size": 3.1, "downloaded": !self.no_stand_in}]});
        Box::pin(async move { Ok(v.to_string().into_bytes()) })
    }
    fn load(&self, body: String) -> BoxFuture<'_, io::Result<()>> {
        Box::pin(async move {
            let v: Value = serde_json::from_str(&body).unwrap();
            let m = v["model_name"].as_str().unwrap().to_string();
            if self.broken.contains(m.as_str()) {
                return Err(io::Error::other("load failed"));
            }
            self.log
                .lock()
                .unwrap()
                .push(format!("load {m} {}", v["ctx_size"]));
            self.loaded.lock().unwrap().push(m);
            Ok(())
        })
    }
    fn unload(&self, model: &str) -> BoxFuture<'_, io::Result<()>> {
        let m = model.to_string();
        Box::pin(async move {
            self.loaded.lock().unwrap().retain(|l| *l != m);
            self.log.lock().unwrap().push(format!("unload {m}"));
            Ok(())
        })
    }
    fn loaded_models(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        Box::pin(async { Ok(self.loaded.lock().unwrap().clone()) })
    }
    fn health_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        let v = json!({"all_models_loaded": [
            {"model_name": BIG, "recipe_options": {"ctx_size": 131_072}}]});
        Box::pin(async move { Ok(v.to_string().into_bytes()) })
    }
}

fn guard(fake: &Arc<Fake>) -> Arc<ChatGuard> {
    let roles = [BIG, NPU].map(String::from).into();
    let policy = ChatPolicy::from_profile(roles, Some(65_536), [BIG.to_string()].into());
    Arc::new(ChatGuard::new(fake.clone(), policy).with_gpu_jobs(vec![NPU.into()]))
}

async fn displaced(g: &ChatGuard) -> bool {
    match g.admit(BIG).await {
        Err(AdmitError::Busy(b)) => {
            assert_eq!(b.reason, format!("pool_busy:displaced-by-gpu-job:{BIG}"));
            true
        }
        Err(e) => panic!("{e:?}"),
        Ok(_) => false,
    }
}

#[tokio::test(start_paused = true)]
async fn a_short_job_swaps_the_big_model_for_the_small_one_and_back() {
    let fake = Arc::new(Fake::with(&[BIG]));
    let g = guard(&fake);
    let job = g.begin_gpu_job(IMAGE, TIGHT).await.unwrap();
    // The small model first, so there is never no chat model.
    assert_eq!(fake.log(), ["load npu-4b 65536", "unload big-35b"]);
    fake.job_loads(IMAGE);
    assert!(displaced(&g).await);
    assert!(g.admit(NPU).await.is_ok());
    let s = g.gpu_job_state().unwrap();
    assert_eq!(
        (&s["active"], &s["displaced"]),
        (&json!(true), &json!([BIG]))
    );
    assert!(s["since_ms"].is_u64() && s["until_hint_ms"].is_null());
    drop(job);
    assert!(displaced(&g).await, "out until it is loaded again");
    tokio::time::sleep(LINGER + Duration::from_secs(1)).await;
    // At the context it had, not the profile's smaller one.
    assert_eq!(
        fake.log()[2..],
        ["unload image-15gb", "load big-35b 131072"]
    );
    assert!(!displaced(&g).await);
    let s = g.gpu_job_state().unwrap();
    assert_eq!((&s["active"], &s["displaced"]), (&json!(false), &json!([])));
    assert!(s["since_ms"].is_null());
}

#[tokio::test(start_paused = true)]
async fn the_big_model_finishes_its_turn_first() {
    let fake = Arc::new(Fake::with(&[BIG, NPU]));
    let g = guard(&fake);
    let turn = g.admit(BIG).await.unwrap();
    let (g2, f2) = (g.clone(), fake.clone());
    let job = tokio::spawn(async move {
        let job = g2.begin_gpu_job(IMAGE, TIGHT).await.unwrap();
        (job, f2.log())
    });
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert!(fake.log().is_empty(), "never mid-turn: {:?}", fake.log());
    assert!(displaced(&g).await, "no new turn starts meanwhile");
    drop(turn);
    let (_job, log) = job.await.unwrap();
    assert_eq!(log, ["unload big-35b"]);
}

#[tokio::test(start_paused = true)]
async fn a_job_that_follows_soon_costs_no_second_round_trip() {
    let fake = Arc::new(Fake::with(&[BIG, NPU]));
    let g = guard(&fake);
    drop(g.begin_gpu_job(IMAGE, TIGHT).await.unwrap());
    tokio::time::sleep(LINGER / 2).await;
    let second = g.begin_gpu_job(IMAGE, TIGHT).await.unwrap();
    tokio::time::sleep(LINGER * 4).await;
    assert_eq!(fake.log(), ["unload big-35b"]);
    drop(second);
    tokio::time::sleep(LINGER * 2).await;
    assert_eq!(fake.log(), ["unload big-35b", "load big-35b 131072"]);
}

#[tokio::test(start_paused = true)]
async fn models_stay_when_the_job_fits_or_nothing_is_known_or_it_is_off() {
    let fake = Arc::new(Fake::with(&[BIG, NPU]));
    let g = guard(&fake);
    for (model, free) in [(IMAGE, Some(20_000)), (IMAGE, None), ("unlisted", TIGHT)] {
        let job = g.begin_gpu_job(model, free).await.unwrap();
        assert!(job.is_some() && !displaced(&g).await, "{model} {free:?}");
    }
    let off = Arc::new(ChatGuard::new(fake.clone(), g.policy.clone()).with_gpu_jobs(vec![]));
    assert!(off.begin_gpu_job(IMAGE, TIGHT).await.unwrap().is_none());
    assert!(off.gpu_job_state().is_none());
    tokio::time::sleep(LINGER * 2).await;
    assert!(fake.log().is_empty(), "{:?}", fake.log());
}

#[tokio::test(start_paused = true)]
async fn the_big_model_stays_when_no_small_one_can_be_loaded() {
    let mut broken = Fake::with(&[BIG]);
    broken.broken.insert(NPU);
    // Not on this host: a load would pull it.
    let mut absent = Fake::with(&[BIG]);
    absent.no_stand_in = true;
    for fake in [broken, absent].map(Arc::new) {
        let g = guard(&fake);
        let job = g.begin_gpu_job(IMAGE, TIGHT).await.unwrap();
        assert!(job.is_some(), "the job still runs");
        assert!(fake.log().is_empty() && !displaced(&g).await);
    }
}
