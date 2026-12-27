//! The embed-model contract the relay's embed guard needs (moved from the
//! Windows tray's `lemonade_models`, order 2609-kncz 1.1).

use std::io;

use crate::BoxFuture;

/// PINNED: Lemonade's default n_ubatch 512 answers HTTP 500 on long chunks.
pub const EMBED_LLAMACPP_ARGS: &str = "--parallel 1 -b 2048 -ub 2048";

/// The context an embedding model is loaded with. Every producer caps a text at
/// 6000 characters, and the longest real one is 5455 tokens (8007342/lean,
/// 2026-12-24; tillandsias 3432), so 8192 holds them all: a longer input is
/// refused with HTTP 400, never cut. `-ub 2048` is not that limit (7902 tokens
/// embed whole). Without this Lemonade takes the model's maximum, 32768:
/// Qwen3-Embedding-0.6B then held 4950 MB on yolanda (15 GB) against 2099 MB at
/// 8192, and the NPU chat model beside it could not start (0xc01e0200).
pub const EMBED_CTX_SIZE: u32 = 8192;

/// The `/api/v1/load` body for an embedding model.
pub fn embed_load_body(id: &str) -> String {
    serde_json::json!({
        "model_name": id,
        "ctx_size": EMBED_CTX_SIZE,
        "llamacpp_args": EMBED_LLAMACPP_ARGS,
    })
    .to_string()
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
    /// Unload one resident model (`POST /api/v1/unload`). Host-side only:
    /// order 2848-iybw steps the small-profile home model down. The relay
    /// never forwards a forge unload (ruling (b)).
    fn unload(&self, _model: &str) -> BoxFuture<'_, io::Result<()>> {
        Box::pin(async { Err(io::Error::other("unload unsupported")) })
    }
}

/// `all_models_loaded[].model_name` from a Lemonade `/health` body.
pub fn parse_loaded_models(body: &[u8]) -> Result<Vec<String>, String> {
    let v: serde_json::Value =
        serde_json::from_slice(body).map_err(|e| format!("bad /health json: {e}"))?;
    let all = v
        .get("all_models_loaded")
        .and_then(|d| d.as_array())
        .ok_or("no all_models_loaded array in /health")?;
    Ok(all
        .iter()
        .filter_map(|m| {
            m.get("model_name")
                .and_then(|i| i.as_str())
                .map(str::to_string)
        })
        .collect())
}

/// ORDER 2677-abfu: a generic [`EmbedAdmin`] over plain HTTP on a loopback
/// Lemonade, for the Linux host relay (2609-kncz 2.2). Built from the resolved
/// address, as [`crate::RelayConfig::with_upstream`] is, and refuses off-host.
pub struct HttpEmbedAdmin {
    pub upstream: std::net::SocketAddr,
    pub timeout: std::time::Duration,
    /// How long a `/load` may take (2685-jycj). Longer than the guards' own
    /// load waits, so a slow load ends on their bound and not on `timeout`.
    pub load_timeout: std::time::Duration,
}

impl HttpEmbedAdmin {
    pub fn at(upstream: std::net::SocketAddr) -> Result<Self, String> {
        crate::pick_loopback(&upstream.to_string(), &[upstream])?;
        Ok(Self {
            upstream,
            timeout: std::time::Duration::from_secs(10),
            load_timeout: std::time::Duration::from_secs(120),
        })
    }

    async fn call(&self, method: &str, path: &str, body: Option<&str>) -> io::Result<Vec<u8>> {
        self.call_within(self.timeout, method, path, body).await
    }

    /// [`Self::call`] with its own bound on the answer; connecting keeps `timeout`.
    async fn call_within(
        &self,
        t: std::time::Duration,
        method: &str,
        path: &str,
        body: Option<&str>,
    ) -> io::Result<Vec<u8>> {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let mut sock =
            tokio::time::timeout(self.timeout, tokio::net::TcpStream::connect(self.upstream))
                .await
                .map_err(|_| {
                    io::Error::new(io::ErrorKind::TimedOut, "lemonade connect timeout")
                })??;
        let host = crate::upstream_host_header(self.upstream);
        let req = match body {
            Some(b) => format!(
                "{method} {path} HTTP/1.1\r\nHost: {host}\r\nAccept: application/json\r\n\
                 Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{b}",
                b.len()
            ),
            None => format!(
                "{method} {path} HTTP/1.1\r\nHost: {host}\r\nAccept: application/json\r\n\
                 Connection: close\r\n\r\n"
            ),
        };
        sock.write_all(req.as_bytes()).await?;
        let mut raw = Vec::new();
        tokio::time::timeout(t, async {
            let mut chunk = [0u8; 16 * 1024];
            loop {
                let n = sock.read(&mut chunk).await?;
                if n == 0 {
                    return Ok::<(), io::Error>(());
                }
                raw.extend_from_slice(&chunk[..n]);
                if raw.len() > 16 * 1024 * 1024 {
                    return Err(io::Error::other("lemonade response too large"));
                }
            }
        })
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "lemonade read timeout"))??;
        crate::response_body(&raw).map_err(io::Error::other)
    }
}

impl EmbedAdmin for HttpEmbedAdmin {
    fn models_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        Box::pin(async move { self.call("GET", "/api/v1/models", None).await })
    }
    fn load(&self, body: String) -> BoxFuture<'_, io::Result<()>> {
        Box::pin(async move {
            self.call_within(self.load_timeout, "POST", "/api/v1/load", Some(&body))
                .await?;
            Ok(())
        })
    }
    fn loaded_models(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        Box::pin(async move {
            let body = self.call("GET", "/api/v1/health", None).await?;
            parse_loaded_models(&body).map_err(io::Error::other)
        })
    }
    fn health_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        Box::pin(async move { self.call("GET", "/api/v1/health", None).await })
    }
}
