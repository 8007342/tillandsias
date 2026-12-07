//! ORDER 2683-g4e6: chat models are loaded by the host, bounded, and a fat
//! model serves one request at a time.
//!
//! Measured on doris 2026-12-07: a forge chat request for an unresident model
//! made Lemonade auto-load it with its default context (`--ctx-size 0`, the
//! model's full window). That load evicted the bounded role set, and
//! llama-server aborted twice (0xc0000409) while four OpenCode sub-agents hit
//! the 35B coder at once. The relay now owns both decisions, host-side, so
//! "forges never load" still holds:
//!   1. an unresident chat model is loaded HERE with the role map's ctx
//!      (32768) before the request is forwarded, once, with concurrent first
//!      requests waiting on that one load; residency that cannot be read is a
//!      busy answer, never an unbounded auto-load;
//!   2. a model flagged fat takes one request in flight; a second one is a
//!      503 with Retry-After (`pool_busy:`), which opencode-router.mjs retries.

use std::collections::{BTreeSet, HashMap};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use crate::LoadBusy;
use crate::embed::EmbedAdmin;

/// What the host decided for chat models (from the role map).
#[derive(Debug, Clone)]
pub struct ChatPolicy {
    /// The ctx_size every host-side chat load carries (role map `chat_ctx_size`).
    pub ctx_size: u32,
    /// Models that take one in-flight request.
    pub fat: BTreeSet<String>,
    /// Retry-After for a busy answer.
    pub retry_after_secs: u64,
    /// How long a request waits for the model's load before answering busy.
    pub load_wait: Duration,
}

impl ChatPolicy {
    /// doris-class defaults: ctx 32768, the 35B coder is fat.
    pub fn host_default() -> Self {
        Self {
            ctx_size: 32768,
            fat: [
                "Qwen3.6-35B-A3B-MTP-GGUF",
                "Qwen3.6-35B-A3B-GGUF",
                "Qwen3.8-27B-GGUF",
            ]
            .iter()
            .map(|s| s.to_string())
            .collect(),
            retry_after_secs: 5,
            load_wait: Duration::from_secs(110),
        }
    }
}

/// The `/api/v1/load` body for a chat model.
pub fn chat_load_body(model: &str, ctx_size: u32) -> String {
    serde_json::json!({ "model_name": model, "ctx_size": ctx_size }).to_string()
}

pub struct ChatGuard {
    admin: Arc<dyn EmbedAdmin>,
    policy: ChatPolicy,
    inflight: Arc<Mutex<HashMap<String, usize>>>,
    loading: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
}

/// Held while a request to `model` is in flight; releases the slot on drop.
pub struct ChatPermit {
    model: String,
    inflight: Arc<Mutex<HashMap<String, usize>>>,
}

impl Drop for ChatPermit {
    fn drop(&mut self) {
        let mut m = self.inflight.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(n) = m.get_mut(&self.model) {
            *n = n.saturating_sub(1);
        }
    }
}

impl ChatGuard {
    pub fn new(admin: Arc<dyn EmbedAdmin>, policy: ChatPolicy) -> Self {
        Self {
            admin,
            policy,
            inflight: Arc::new(Mutex::new(HashMap::new())),
            loading: Mutex::new(HashMap::new()),
        }
    }

    fn busy(&self, reason: String) -> LoadBusy {
        LoadBusy {
            reason,
            retry_after_secs: self.policy.retry_after_secs.max(1),
        }
    }

    /// Admit one request for `model`: the in-flight cap first (cheap, no I/O),
    /// then residency, loading bounded when absent.
    pub async fn admit(&self, model: &str) -> Result<ChatPermit, LoadBusy> {
        let permit = {
            let mut m = self.inflight.lock().unwrap_or_else(|e| e.into_inner());
            let n = m.entry(model.to_string()).or_insert(0);
            if self.policy.fat.contains(model) && *n >= 1 {
                return Err(self.busy(format!("pool_busy:inflight:{model}")));
            }
            *n += 1;
            ChatPermit {
                model: model.to_string(),
                inflight: self.inflight.clone(),
            }
        };
        self.ensure_resident(model).await?;
        Ok(permit)
    }

    async fn ensure_resident(&self, model: &str) -> Result<(), LoadBusy> {
        if self.resident(model).await? {
            return Ok(());
        }
        let lock = {
            let mut l = self.loading.lock().unwrap_or_else(|e| e.into_inner());
            l.entry(model.to_string()).or_default().clone()
        };
        let wait = self.policy.load_wait;
        let r = tokio::time::timeout(wait, async {
            let _one = lock.lock().await;
            // A concurrent first request may have loaded it while we waited.
            if self.resident(model).await? {
                return Ok(());
            }
            tracing::info!(%model, ctx = self.policy.ctx_size, "lemonade relay: preloading chat model bounded");
            self.admin
                .load(chat_load_body(model, self.policy.ctx_size))
                .await
                .map_err(|e| self.busy(format!("load_floor:preload-failed:{model}: {e}")))
        })
        .await;
        match r {
            Ok(r) => r,
            Err(_) => Err(self.busy(format!("load_floor:preloading:{model}"))),
        }
    }

    async fn resident(&self, model: &str) -> Result<bool, LoadBusy> {
        match self.admin.loaded_models().await {
            Ok(l) => Ok(l.iter().any(|m| m == model)),
            Err(e) => Err(self.busy(format!("load_floor:residency-unknown: {e}"))),
        }
    }
}
