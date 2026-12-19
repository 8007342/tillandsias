//! ORDER 2918-ciqi: room for a GPU job on unified memory. The big chat model
//! is unloaded for the job and a small one stays loaded, so a forge always has
//! a chat model (operator, 2026-12-18). Nothing here is shown to anyone: the
//! state goes into `/health` (`tillandsias_gpu_job`) and the router acts on it.
//!
//! Measured on doris 2026-12-18, three 1024x1024 Flux-2-Klein-4B images: the
//! NPU 4B kept its first word at about 4 s, the GPU 4B took up to 93 s.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

use super::{ChatGuard, chat_load_body_with_args};
use crate::LoadBusy;

/// How long the big model stays out after a job, for the next one to follow:
/// a round trip costs about 45 s on doris.
const LINGER: Duration = Duration::from_secs(30);
/// How long a job waits for the big model's current turn.
const TURN_WAIT: Duration = Duration::from_secs(600);

pub(super) struct GpuJobs {
    /// Small chat models that may stand in, best first.
    stand_ins: Vec<String>,
    /// One displacement or restore at a time.
    swap: tokio::sync::Mutex<()>,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    running: usize,
    /// Counts the jobs begun, so a pending restore sees that one followed.
    begun: u64,
    /// The models taken out, each with the context it had.
    displaced: BTreeMap<String, Option<u32>>,
    since: Option<SystemTime>,
    job_models: BTreeSet<String>,
}

impl GpuJobs {
    pub(super) fn new(stand_ins: Vec<String>) -> Self {
        Self {
            stand_ins,
            swap: tokio::sync::Mutex::new(()),
            state: Mutex::new(State::default()),
        }
    }

    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub(super) fn is_displaced(&self, model: &str) -> bool {
        self.state().displaced.contains_key(model)
    }
}

/// Held while a GPU job runs. The last one to end brings the big model back.
pub struct GpuJobPermit {
    guard: Arc<ChatGuard>,
    jobs: Arc<GpuJobs>,
}

impl Drop for GpuJobPermit {
    fn drop(&mut self) {
        let begun = {
            let mut s = self.jobs.state();
            s.running = s.running.saturating_sub(1);
            if s.running > 0 || s.displaced.is_empty() {
                return;
            }
            s.begun
        };
        let (guard, jobs) = (self.guard.clone(), self.jobs.clone());
        if let Ok(rt) = tokio::runtime::Handle::try_current() {
            rt.spawn(async move { guard.restore(&jobs, begun).await });
        }
    }
}

/// Whether `model` is on this host: a load of one that is not would pull it.
fn is_downloaded(models: &[u8], model: &str) -> bool {
    let v: Value = serde_json::from_slice(models).unwrap_or_default();
    v["data"].as_array().is_some_and(|a| {
        a.iter()
            .any(|m| m["id"] == model && m["downloaded"] != false)
    })
}

/// Whether a job on `model` is short of room: its size, plus a tenth for the
/// work buffers, against `free_mib`. None when either is unknown.
fn is_short(models: &[u8], model: &str, free_mib: Option<u64>) -> Option<bool> {
    let v: Value = serde_json::from_slice(models).ok()?;
    let gb = v["data"]
        .as_array()?
        .iter()
        .find(|m| m["id"] == model)?
        .get("size")?
        .as_f64()?;
    Some(gb * 1024.0 * 1.1 > free_mib? as f64)
}

/// The context `model` is loaded with, from Lemonade's `/health`.
fn loaded_ctx(health: &[u8], model: &str) -> Option<u32> {
    let v: Value = serde_json::from_slice(health).ok()?;
    v["all_models_loaded"]
        .as_array()?
        .iter()
        .find(|m| m["model_name"] == model)?
        .pointer("/recipe_options/ctx_size")?
        .as_u64()
        .and_then(|c| u32::try_from(c).ok())
}

impl ChatGuard {
    /// Make room for GPU jobs, keeping one of `stand_ins` loaded. With none
    /// named, GPU jobs run as before.
    pub fn with_gpu_jobs(mut self, stand_ins: Vec<String>) -> Self {
        self.gpu_jobs = (!stand_ins.is_empty()).then(|| Arc::new(GpuJobs::new(stand_ins)));
        self
    }

    /// `tillandsias_gpu_job` for `/health`; None when jobs get no room here.
    /// `since_ms` is Unix time. A displaced model may outlast `active`: it is
    /// listed until it is loaded again.
    pub fn gpu_job_state(&self) -> Option<Value> {
        let s = self.gpu_jobs.as_ref()?.state();
        Some(json!({
            "active": s.running > 0,
            "displaced": s.displaced.keys().collect::<Vec<_>>(),
            "since_ms": s.since
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_millis() as u64),
            "until_hint_ms": null,
        }))
    }

    /// Begin a GPU job on `model`, with `free_mib` free now. When it is short
    /// of room, a small chat model is made resident, the big one finishes its
    /// turn and is unloaded. Hold the permit until the job ends.
    pub async fn begin_gpu_job(
        self: &Arc<Self>,
        model: &str,
        free_mib: Option<u64>,
    ) -> Result<Option<GpuJobPermit>, LoadBusy> {
        let Some(jobs) = self.gpu_jobs.clone() else {
            return Ok(None);
        };
        {
            let mut s = jobs.state();
            s.running += 1;
            s.begun += 1;
        }
        let permit = GpuJobPermit {
            guard: self.clone(),
            jobs: jobs.clone(),
        };
        let _one = jobs.swap.lock().await;
        self.make_room(&jobs, model, free_mib).await?;
        Ok(Some(permit))
    }

    async fn make_room(
        &self,
        jobs: &GpuJobs,
        model: &str,
        free_mib: Option<u64>,
    ) -> Result<(), LoadBusy> {
        if !jobs.state().displaced.is_empty() {
            jobs.state().job_models.insert(model.to_string());
            return Ok(());
        }
        // Anything that cannot be read leaves the models as they are.
        let Ok(loaded) = self.admin.loaded_models().await else {
            return Ok(());
        };
        let big: Vec<String> = loaded
            .iter()
            .filter(|m| self.policy.fat.contains(*m))
            .cloned()
            .collect();
        if big.is_empty() || loaded.iter().any(|m| m == model) {
            return Ok(());
        }
        let models = self.admin.models_raw().await.unwrap_or_default();
        if is_short(&models, model, free_mib) != Some(true) {
            return Ok(());
        }
        let mut stand_in = None;
        for m in jobs.stand_ins.iter().filter(|m| is_downloaded(&models, m)) {
            match self.ensure_resident(m).await {
                Ok(()) => {
                    stand_in = Some(m);
                    break;
                }
                Err(e) => {
                    tracing::warn!(model = %m, error = ?e, "lemonade relay: stand-in not loaded")
                }
            }
        }
        let Some(stand_in) = stand_in else {
            // Never without a chat model: the job runs beside the big one.
            return Ok(());
        };
        let health = self.admin.health_raw().await.unwrap_or_default();
        {
            let mut s = jobs.state();
            s.displaced = big
                .iter()
                .map(|m| {
                    (
                        m.clone(),
                        loaded_ctx(&health, m).max(self.policy.ctx_for(m)),
                    )
                })
                .collect();
            s.since = Some(SystemTime::now());
        }
        let began = tokio::time::Instant::now();
        let out = async {
            for m in &big {
                if tokio::time::timeout(TURN_WAIT, self.idle(m)).await.is_err() {
                    return Err(format!("pool_busy:inflight:{m}"));
                }
                self.admin
                    .unload(m)
                    .await
                    .map_err(|e| format!("pool_busy:unload-failed:{m}: {e}"))?;
            }
            Ok(())
        }
        .await;
        if let Err(reason) = out {
            // Served again, or loaded again by the next turn that asks.
            let mut s = jobs.state();
            s.displaced.clear();
            s.since = None;
            return Err(self.busy(reason));
        }
        jobs.state().job_models.insert(model.to_string());
        tracing::info!(displaced = ?big, %stand_in, job = %model, took = ?began.elapsed(), "lemonade relay: room made for a GPU job");
        Ok(())
    }

    /// Wait until no request to `model` is in flight.
    async fn idle(&self, model: &str) {
        loop {
            let ended = self.turn_ended.notified();
            tokio::pin!(ended);
            ended.as_mut().enable();
            let busy = {
                let m = self.inflight.lock().unwrap_or_else(|e| e.into_inner());
                m.get(model).is_some_and(|n| *n > 0)
            };
            if !busy {
                return;
            }
            ended.await;
        }
    }

    /// After the last job: unload its model and load the big one again, at no
    /// less context than it had. A job that followed meanwhile keeps it out.
    async fn restore(&self, jobs: &GpuJobs, begun: u64) {
        tokio::time::sleep(LINGER).await;
        let _one = jobs.swap.lock().await;
        let (displaced, job_models) = {
            let mut s = jobs.state();
            if s.begun != begun || s.displaced.is_empty() {
                return;
            }
            (s.displaced.clone(), std::mem::take(&mut s.job_models))
        };
        let began = tokio::time::Instant::now();
        let loaded = self.admin.loaded_models().await.unwrap_or_default();
        for m in job_models.iter().filter(|m| loaded.contains(m)) {
            if let Err(e) = self.admin.unload(m).await {
                tracing::warn!(model = %m, error = %e, "lemonade relay: job model not unloaded");
            }
        }
        for (m, ctx) in &displaced {
            let args = self.policy.llamacpp_args.get(m).map(String::as_str);
            if let Err(e) = self
                .admin
                .load(chat_load_body_with_args(m, *ctx, args))
                .await
            {
                tracing::warn!(model = %m, error = %e, "lemonade relay: not loaded again; the next turn loads it");
            }
        }
        let mut s = jobs.state();
        s.displaced.clear();
        s.since = None;
        tracing::info!(restored = ?displaced, took = ?began.elapsed(), "lemonade relay: GPU job over");
    }
}

#[cfg(test)]
#[path = "gpu_job_tests.rs"]
mod tests;
