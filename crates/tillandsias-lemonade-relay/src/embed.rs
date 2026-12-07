//! The embed-model contract the relay's embed guard needs (moved from the
//! Windows tray's `lemonade_models`, order 2609-kncz 1.1).

use std::io;

use crate::BoxFuture;

/// PINNED: Lemonade's default n_ubatch 512 answers HTTP 500 on long chunks.
pub const EMBED_LLAMACPP_ARGS: &str = "--parallel 1 -b 2048 -ub 2048";

/// The `/api/v1/load` body for an embedding model.
pub fn embed_load_body(id: &str) -> String {
    serde_json::json!({ "model_name": id, "llamacpp_args": EMBED_LLAMACPP_ARGS }).to_string()
}

/// What the preload needs from Lemonade: the raw model list and a load. No pull.
pub trait EmbedAdmin: Send + Sync {
    fn models_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>>;
    fn load(&self, body: String) -> BoxFuture<'_, io::Result<()>>;
    /// Model ids Lemonade has resident now (`GET /api/v1/health`,
    /// `all_models_loaded[].model_name`). Order 2560-erpl.
    fn loaded_models(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        Box::pin(async { Err(io::Error::other("loaded_models unsupported")) })
    }
    /// The raw `GET /api/v1/health` body (`all_models_loaded[].type`,
    /// `max_models` per pool). Order 2585-lmpl.
    fn health_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        Box::pin(async { Err(io::Error::other("health unsupported")) })
    }
}
