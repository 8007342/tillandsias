//! `expert-serve` — the OpenAI-compatible loopback front-end over
//! [`crate::pipeline::run_grounded`].
//!
//! @trace spec:expert-serve-grounded-pipeline
//! @trace order:920-pxg6
//! @trace order:1819-njan
//!
//! Hand-rolled HTTP/1.1 on a tokio `TcpListener` bound 127.0.0.1 — the
//! `crates/tillandsias-static-server` precedent, no new dependencies. The
//! model id IS the domain selector (all|spec|code|methodology|cheatsheet),
//! so an OpenCode agent picks its expert by picking a model. Refusal
//! envelopes are rendered VERBATIM as completion content with HTTP 200 and
//! `finish_reason: stop`: to the consumer a refusal is a successful
//! completion whose text is the typed refusal — never a 5xx, never a third
//! state.
//!
//! Lifetime: serves until stdin EOF (`</dev/null` exits immediately, which
//! keeps litmus:expert-capability-skew-honesty's invoke-every-token sweep
//! fast). One pinned line on stderr at start; NOTHING on stdout — stdout
//! stays clean for callers that pipe this binary.

use crate::answer::{Envelope, Freshness};
use crate::lua_runtime::SharedLuaRuntime;
use crate::pipeline::{self, GroundedConfig};
use crate::spec_index::SpecIndexEntry;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::SystemTime;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};

/// The five servable model ids — each id selects a retrieval domain.
pub const MODEL_IDS: &[&str] = &[
    "all",
    "spec",
    "code",
    "methodology",
    "cheatsheet",
    "retrieve",
];

/// Default loopback port: one above the inference container's 11434 and the
/// conventional 11435 embed alias, so the three never collide on a dev host.
pub const DEFAULT_PORT: u16 = 11436;

/// Bodies past this are refused with a 400 — the endpoint takes questions,
/// not corpora.
const MAX_BODY: usize = 1 << 20;

#[derive(Clone)]
pub struct ServeConfig {
    pub port: u16,
    /// Checkout root: citations are validated against it, and the Lua
    /// tier/trim/collect scripts load from
    /// `<root>/crates/tillandsias-plan/lua`.
    pub root: PathBuf,
    pub grounded: GroundedConfig,
    /// Exact entry directory override (tests and pinned deployments);
    /// None = the 879-gidx resolution ladder, re-run per request.
    pub index_dir: Option<PathBuf>,
}

struct CachedEntry {
    dir: PathBuf,
    mtime: Option<SystemTime>,
    entry: Arc<SpecIndexEntry>,
}

/// Default answer-cache cap (entries). Orientation questions repeat; a long
/// lived server must not grow without bound.
///
/// @trace order:1819-njan
pub const ANSWER_CACHE_CAP: usize = 64;

/// The identity of the index an answer was computed against. An answer is
/// only ever served under the revision that produced it, so its freshness
/// frame can never claim a newer index than it was computed on.
#[derive(Clone, PartialEq, Eq, Debug)]
struct IndexRevision {
    dir: PathBuf,
    mtime: Option<SystemTime>,
    commit: Option<String>,
}

#[derive(Clone, PartialEq, Eq, Hash, Debug)]
struct AnswerKey {
    /// Model id = retrieval domain.
    model: String,
    query: String,
    /// Digest of the context pack when one exists (0 = none).
    pack: u64,
}

/// Lowercase, collapse whitespace, strip trailing punctuation.
pub fn normalize_query(q: &str) -> String {
    let joined = q
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase();
    joined
        .trim_end_matches(|c: char| c.is_ascii_punctuation() || c.is_whitespace())
        .to_string()
}

/// Whether an envelope is a deterministic outcome worth caching: any answer
/// (grounded or a cited retrieval-only digest), or a refusal that is a
/// property of the corpus/query. Refusals carry only a pinned
/// `unsupported: <reason>` rendering (no typed code), so classification is an
/// ALLOWLIST of the two corpus-bound reasons (`spec::out_of_coverage_reason`
/// and the empty-domain refusal in `pipeline::run_grounded`); every other
/// refusal (embed endpoint unreachable, synthesis/decompose timeout, model
/// not loaded, Lua or producer error) is treated as transient and never
/// cached, so a failure cannot outlive the condition that caused it.
///
/// @trace order:1819-njan
fn is_deterministic(env: &Envelope) -> bool {
    // ORDER 2768-hdq8 (R11): a timed-out, endpoint-failed or uncited-prose
    // fallback is never cached, so an identical repeat re-attempts synthesis.
    // Keyed on the typed field, never on the digest's text.
    if env.degraded().is_some() {
        return false;
    }
    if env.confidence() != crate::answer::Confidence::Unsupported {
        return true;
    }
    let a = env.answer();
    (a.starts_with("unsupported: nothing in the ")
        && a.contains(" corpus is similar enough to this question"))
        || (a.contains(" holds no chunks in domain ")
            && a.contains("retrieval cannot ground an answer"))
}

/// Digest of `<root>/.forge-expert-context.md` (the context pack), 0 when absent.
fn pack_digest(root: &std::path::Path) -> u64 {
    use std::hash::{Hash, Hasher};
    match std::fs::read(root.join(".forge-expert-context.md")) {
        Ok(bytes) => {
            let mut h = std::collections::hash_map::DefaultHasher::new();
            bytes.hash(&mut h);
            h.finish()
        }
        Err(_) => 0,
    }
}

/// Bounded LRU of finished envelopes, valid for exactly one [`IndexRevision`];
/// a different revision clears it wholesale. Deterministic refusals are cached
/// (they are answers); degraded fallbacks are not (2768-hdq8, R11).
struct AnswerCache {
    cap: usize,
    revision: Option<IndexRevision>,
    map: std::collections::HashMap<AnswerKey, Envelope>,
    /// Least recently used first.
    order: std::collections::VecDeque<AnswerKey>,
}

impl AnswerCache {
    fn new(cap: usize) -> Self {
        Self {
            cap,
            revision: None,
            map: Default::default(),
            order: Default::default(),
        }
    }

    fn adopt(&mut self, rev: &IndexRevision) {
        if self.revision.as_ref() != Some(rev) {
            self.map.clear();
            self.order.clear();
            self.revision = Some(rev.clone());
        }
    }

    fn get(&mut self, rev: &IndexRevision, key: &AnswerKey) -> Option<Envelope> {
        self.adopt(rev);
        let hit = self.map.get(key).cloned()?;
        self.order.retain(|k| k != key);
        self.order.push_back(key.clone());
        Some(hit)
    }

    fn put(&mut self, rev: &IndexRevision, key: AnswerKey, env: Envelope) {
        self.adopt(rev);
        if self.cap == 0 {
            return;
        }
        self.order.retain(|k| k != &key);
        self.map.insert(key.clone(), env);
        self.order.push_back(key);
        while self.order.len() > self.cap {
            if let Some(old) = self.order.pop_front() {
                self.map.remove(&old);
            }
        }
    }
}

struct ServerState {
    cfg: ServeConfig,
    /// Bounded answer cache (1819-njan); see [`AnswerCache`].
    answers: tokio::sync::Mutex<AnswerCache>,
    /// None when the Lua scripts failed to load; every request then refuses
    /// typed with the recorded reason (fail-soft, still OpenAI-shaped).
    lua: Option<SharedLuaRuntime>,
    lua_error: Option<String>,
    /// `current` moves under long-lived servers, so the entry is re-resolved
    /// per request; the cache only skips re-parsing an unchanged file.
    entry_cache: tokio::sync::Mutex<Option<CachedEntry>>,
    counter: AtomicU64,
}

impl ServerState {
    /// ORDER 2812-hm9s: the typed not-ready token while the spec index this
    /// server would serve is still being built; `None` when ready (or when a
    /// leftover progress file is stale).
    fn not_ready(&self) -> Option<crate::spec_index::BuildProgress> {
        let dir = match &self.cfg.index_dir {
            Some(d) => Some(d.to_string_lossy().into_owned()),
            None => crate::spec_index::resolve_dir(),
        };
        crate::spec_index::not_ready_for(dir.as_deref())
    }

    /// Re-resolve and (re)load the served entry. Cheap when nothing moved:
    /// the cache is keyed on the resolved dir + chunks.jsonl mtime.
    async fn entry(&self) -> Result<(Arc<SpecIndexEntry>, IndexRevision), String> {
        let dir = match &self.cfg.index_dir {
            Some(d) => d.clone(),
            None => PathBuf::from(crate::spec_index::resolve_dir().ok_or_else(|| {
                format!(
                    "no rung of the spec-index resolution ladder names a usable index (vectors.jsonl) (801-a2by) — {}",
                    crate::spec_index::no_index_remedy()
                )
            })?),
        };
        let stamp = |p: std::path::PathBuf| std::fs::metadata(p).and_then(|m| m.modified()).ok();
        // ORDER 2937-xdxy: a project segment published in the background
        // (or a progress step) is a new revision, so the cache reloads.
        let mtime = [
            stamp(dir.join("chunks.jsonl")),
            stamp(dir.join(crate::project_embed::SEGMENTS)),
            stamp(dir.join(crate::project_embed::PROGRESS)),
        ]
        .into_iter()
        .flatten()
        .max();
        let mut cache = self.entry_cache.lock().await;
        if let Some(c) = cache.as_ref()
            && c.dir == dir
            && c.mtime == mtime
        {
            let rev = IndexRevision {
                dir: c.dir.clone(),
                mtime: c.mtime,
                commit: c.entry.commit.clone(),
            };
            return Ok((c.entry.clone(), rev));
        }
        let entry = Arc::new(SpecIndexEntry::load_dir(&dir)?);
        let rev = IndexRevision {
            dir: dir.clone(),
            mtime,
            commit: entry.commit.clone(),
        };
        *cache = Some(CachedEntry {
            dir,
            mtime,
            entry: entry.clone(),
        });
        Ok((entry, rev))
    }

    /// Answer-cache seam: a hit returns the stored envelope without calling
    /// `compute` (no embed, decompose or synthesis); a miss computes and
    /// stores. Two concurrent identical misses may both compute — correct,
    /// merely not deduplicated.
    ///
    /// @trace order:1819-njan
    async fn cached_answer<F, Fut>(
        &self,
        rev: &IndexRevision,
        model: &str,
        query: &str,
        compute: F,
    ) -> Envelope
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = Envelope>,
    {
        let key = AnswerKey {
            model: model.to_string(),
            query: normalize_query(query),
            pack: pack_digest(&self.cfg.root),
        };
        if let Some(hit) = self.answers.lock().await.get(rev, &key) {
            return hit;
        }
        let env = compute().await;
        if is_deterministic(&env) {
            self.answers.lock().await.put(rev, key, env.clone());
        }
        env
    }
}

// ── response builders (pure, unit-tested) ───────────────────────────────────

fn epoch_now() -> u64 {
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// The static model listing: exactly the five domain ids.
pub fn models_json() -> serde_json::Value {
    let created = epoch_now();
    serde_json::json!({
        "object": "list",
        "data": MODEL_IDS.iter().map(|id| serde_json::json!({
            "id": id,
            "object": "model",
            "created": created,
            "owned_by": "tillandsias-plan",
        })).collect::<Vec<_>>(),
    })
}

/// The served model id for retrieve-only answers (hybrid lane Y2): cited,
/// scored excerpts over every domain, zero chat calls.
pub const RETRIEVE_MODEL_ID: &str = "retrieve";

/// One retrieve-only request: the cached index entry, the blocking embed and
/// rank on a worker thread, and a typed `unsupported:` when no index loads.
async fn retrieve_query(state: &ServerState, query: &str) -> serde_json::Value {
    let (entry, _rev) = match state.entry().await {
        Ok(e) => e,
        Err(e) => {
            return serde_json::json!({
                "confidence": "unsupported",
                "answer": format!("unsupported: {e}"),
                "query": query,
                "results": [],
            });
        }
    };
    let cfg = state.cfg.grounded.clone();
    let q = query.to_string();
    match tokio::task::spawn_blocking(move || pipeline::run_retrieve(&entry, &cfg, &q)).await {
        Ok(v) => v,
        Err(e) => serde_json::json!({
            "confidence": "unsupported",
            "answer": format!("unsupported: the retrieve worker failed: {e}"),
            "query": query,
            "results": [],
        }),
    }
}

/// The retrieve completion: OpenAI-shaped, the retrieve JSON as the message
/// content (so any chat client can read it), and the same object under
/// `tillandsias_retrieve` with `rag_source_commit` lifted for callers.
pub fn retrieve_completion_json(id: u64, v: &serde_json::Value) -> serde_json::Value {
    serde_json::json!({
        "id": format!("expert-serve-{id}"),
        "object": "chat.completion",
        "created": epoch_now(),
        "model": RETRIEVE_MODEL_ID,
        "choices": [{
            "index": 0,
            "message": {"role": "assistant", "content": v.to_string()},
            "finish_reason": "stop",
        }],
        "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
        "rag_source_commit": v.get("rag_source_commit").cloned().unwrap_or(serde_json::Value::Null),
        "tillandsias_retrieve": v,
    })
}

/// ORDER 2812-hm9s: the not-ready completion. The message content is the
/// not-ready JSON (its `answer` is the token), never empty; the same object
/// rides under `tillandsias_not_ready`.
pub fn not_ready_completion_json(id: u64, model: &str, v: &serde_json::Value) -> serde_json::Value {
    serde_json::json!({
        "id": format!("expert-serve-{id}"),
        "object": "chat.completion",
        "created": epoch_now(),
        "model": model,
        "choices": [{
            "index": 0,
            "message": {"role": "assistant", "content": v.to_string()},
            "finish_reason": "stop",
        }],
        "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
        "tillandsias_not_ready": v,
    })
}

/// The non-streaming completion. `rag_source_commit` is the served entry's
/// own frame (the envelope's freshness commit — 801-g9nn), NEVER this
/// process's HEAD; `tillandsias_envelope` carries the full ratified envelope
/// so a caller can pipe it straight into `verify-answer`.
pub fn completion_json(id: u64, model: &str, envelope: &Envelope) -> serde_json::Value {
    let mut v = serde_json::json!({
        "id": format!("expert-serve-{id}"),
        "object": "chat.completion",
        "created": epoch_now(),
        "model": model,
        "choices": [{
            "index": 0,
            "message": {"role": "assistant", "content": envelope.answer()},
            "finish_reason": "stop",
        }],
        "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
        "rag_source_commit": envelope.freshness().source_commit(),
        "verify": envelope.verify_line(),
        "tillandsias_envelope": envelope,
    });
    // ORDER 2778-rds6 (R12): one answer, and metadata saying who answered,
    // also at the top level so a caller need not open the envelope.
    if let Some(by) = envelope.answered_by() {
        v["answered_by"] = serde_json::json!(by);
    }
    v
}

/// The SSE stream body: role delta, one content delta carrying the whole
/// answer (the pipeline completes before framing — see the module doc's
/// non-goal), the stop chunk with `rag_source_commit`, then the pinned
/// `data: [DONE]` terminator.
pub fn sse_body(id: u64, model: &str, envelope: &Envelope) -> String {
    let created = epoch_now();
    let base = |delta: serde_json::Value, finish: serde_json::Value| {
        serde_json::json!({
            "id": format!("expert-serve-{id}"),
            "object": "chat.completion.chunk",
            "created": created,
            "model": model,
            "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
        })
    };
    let role = base(
        serde_json::json!({"role": "assistant"}),
        serde_json::Value::Null,
    );
    let content = base(
        serde_json::json!({"content": envelope.answer()}),
        serde_json::Value::Null,
    );
    let mut stop = base(serde_json::json!({}), serde_json::json!("stop"));
    stop["rag_source_commit"] = serde_json::json!(envelope.freshness().source_commit());
    stop["verify"] = serde_json::json!(envelope.verify_line());
    if let Some(by) = envelope.answered_by() {
        stop["answered_by"] = serde_json::json!(by);
    }
    format!("data: {role}\n\ndata: {content}\n\ndata: {stop}\n\ndata: [DONE]\n\n")
}

fn error_json(message: &str) -> String {
    serde_json::json!({
        "error": {"message": message, "type": "invalid_request_error"}
    })
    .to_string()
}

/// The user text a chat request asks about: the LAST user message, with
/// OpenAI's string and content-part forms both accepted.
pub fn last_user_content(body: &serde_json::Value) -> Option<String> {
    user_turns(body).pop()
}

/// Every non-empty user turn of a chat request, oldest first.
fn user_turns(body: &serde_json::Value) -> Vec<String> {
    let Some(messages) = body.get("messages").and_then(|m| m.as_array()) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for m in messages {
        if m.get("role").and_then(|r| r.as_str()) != Some("user") {
            continue;
        }
        let text = match m.get("content") {
            Some(serde_json::Value::String(s)) => s.trim().to_string(),
            Some(serde_json::Value::Array(parts)) => parts
                .iter()
                .filter_map(|p| p.get("text").and_then(|t| t.as_str()))
                .collect::<Vec<_>>()
                .join("\n")
                .trim()
                .to_string(),
            _ => String::new(),
        };
        if !text.is_empty() {
            out.push(text);
        }
    }
    out
}

/// The query a chat request retrieves on (R14, order 2778-q569). A request
/// with more than one user turn whose last turn is a bare follow-up
/// ([`is_bare_follow_up`]) retrieves on the previous user question and the
/// follow-up concatenated; anything else retrieves on the last user turn
/// unchanged. Deterministic: no model rewrites the query (session test
/// 2766-76ha: a 1.7B rewrite added nothing over concatenation).
pub fn retrieval_query(body: &serde_json::Value) -> Option<String> {
    let mut turns = user_turns(body);
    let last = turns.pop()?;
    match turns.pop() {
        Some(prev) if is_bare_follow_up(&last) => Some(format!("{prev}\n{last}")),
        _ => Some(last),
    }
}

/// Words that point back at an earlier turn instead of naming the thing.
const ANAPHORA: &[&str] = &[
    "it", "its", "that", "this", "those", "these", "they", "them", "their", "there", "same",
    "above", "previous", "former", "latter",
];

/// Openers that continue an earlier question rather than stand alone.
const CONTINUATIONS: &[&str] = &["and", "also", "but", "so", "then", "or"];

/// True when `q` is a bare follow-up: it names no file, symbol, requirement
/// or order (no token carrying `/ . _ : ( \``, a digit, an inner capital, or
/// a hyphen), and it is short (four words or fewer), opens with a
/// continuation word, or leans on an anaphoric word ([`ANAPHORA`]).
pub fn is_bare_follow_up(q: &str) -> bool {
    let words: Vec<&str> = q.split_whitespace().collect();
    if words.is_empty() {
        return false;
    }
    let names_something = words.iter().any(|w| {
        let w = w.trim_matches(|c: char| !c.is_alphanumeric() && c != '`' && c != '_');
        w.chars().skip(1).any(|c| c.is_uppercase())
            || w.chars()
                .any(|c| c.is_ascii_digit() || "/._:(`-".contains(c))
    });
    if names_something {
        return false;
    }
    let bare = |w: &str| {
        w.trim_matches(|c: char| !c.is_alphanumeric())
            .to_lowercase()
    };
    words.len() <= 4
        || CONTINUATIONS.contains(&bare(words[0]).as_str())
        || words.iter().any(|w| ANAPHORA.contains(&bare(w).as_str()))
}

// ── the server ──────────────────────────────────────────────────────────────

async fn write_response(
    stream: &mut TcpStream,
    status: u16,
    content_type: &str,
    body: &str,
) -> std::io::Result<()> {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        _ => "Error",
    };
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body.as_bytes()).await?;
    stream.flush().await
}

async fn handle_connection(mut stream: TcpStream, state: Arc<ServerState>) -> std::io::Result<()> {
    let mut request_line = String::new();
    let mut content_length: usize = 0;
    {
        let mut reader = BufReader::new(&mut stream);
        reader.read_line(&mut request_line).await?;
        loop {
            let mut header = String::new();
            let n = reader.read_line(&mut header).await?;
            if n == 0 || header == "\r\n" || header == "\n" {
                break;
            }
            if let Some((name, value)) = header.split_once(':')
                && name.eq_ignore_ascii_case("content-length")
            {
                content_length = value.trim().parse().unwrap_or(0);
            }
        }
        if content_length > MAX_BODY {
            drop(reader);
            return write_response(
                &mut stream,
                400,
                "application/json",
                &error_json("request body too large"),
            )
            .await;
        }
        if content_length > 0 {
            let mut body = vec![0u8; content_length];
            reader.read_exact(&mut body).await?;
            drop(reader);
            let body_str = String::from_utf8_lossy(&body).into_owned();
            return route(&mut stream, &request_line, Some(body_str), state).await;
        }
    }
    route(&mut stream, &request_line, None, state).await
}

async fn route(
    stream: &mut TcpStream,
    request_line: &str,
    body: Option<String>,
    state: Arc<ServerState>,
) -> std::io::Result<()> {
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let target = parts.next().unwrap_or("/");
    let path = target.split('?').next().unwrap_or("/");

    match (method, path) {
        ("GET", "/v1/models") => {
            write_response(stream, 200, "application/json", &models_json().to_string()).await
        }
        ("POST", "/v1/chat/completions") => {
            let parsed: Option<serde_json::Value> =
                body.as_deref().and_then(|b| serde_json::from_str(b).ok());
            let Some(req) = parsed else {
                return write_response(
                    stream,
                    400,
                    "application/json",
                    &error_json("body is not a JSON chat-completions request"),
                )
                .await;
            };
            let model = req
                .get("model")
                .and_then(|m| m.as_str())
                .unwrap_or("all")
                .to_string();
            if !MODEL_IDS.contains(&model.as_str()) {
                return write_response(
                    stream,
                    404,
                    "application/json",
                    &error_json(&format!(
                        "unknown model {model:?} — the served ids are the retrieval domains: all, spec, code, methodology, cheatsheet, and retrieve (scored excerpts, no synthesis)"
                    )),
                )
                .await;
            }
            let stream_requested = req.get("stream").and_then(|s| s.as_bool()).unwrap_or(false);
            let Some(query) = retrieval_query(&req) else {
                return write_response(
                    stream,
                    400,
                    "application/json",
                    &error_json("no user message content to answer"),
                )
                .await;
            };

            // ORDER 2812-hm9s: a build in progress answers the typed
            // not-ready on every model, never a ready-looking empty result.
            if let Some(progress) = state.not_ready() {
                let id = state.counter.fetch_add(1, Ordering::SeqCst);
                let v = crate::spec_index::not_ready_json(&progress, &query);
                return write_response(
                    stream,
                    200,
                    "application/json",
                    &not_ready_completion_json(id, &model, &v).to_string(),
                )
                .await;
            }

            // Hybrid lane Y2 (order 2677-iicq): `retrieve` answers with
            // the scored excerpts themselves and never reaches a chat model.
            if model == RETRIEVE_MODEL_ID {
                let v = retrieve_query(&state, &query).await;
                let id = state.counter.fetch_add(1, Ordering::SeqCst);
                return write_response(
                    stream,
                    200,
                    "application/json",
                    &retrieve_completion_json(id, &v).to_string(),
                )
                .await;
            }

            // 2870-3339: every served answer states its age against HEAD.
            let envelope = answer_query(&state, &model, &query)
                .await
                .with_age_against(&state.cfg.root);
            let id = state.counter.fetch_add(1, Ordering::SeqCst);
            if stream_requested {
                write_response(
                    stream,
                    200,
                    "text/event-stream",
                    &sse_body(id, &model, &envelope),
                )
                .await
            } else {
                write_response(
                    stream,
                    200,
                    "application/json",
                    &completion_json(id, &model, &envelope).to_string(),
                )
                .await
            }
        }
        // B3 (order 2685-jvp6): expand an excerpt id handed out by `retrieve`,
        // from the index this server serves NOW. An id bound to another
        // commit is refused as stale (409), never expanded to whatever lines
        // sit at that range today. Body: {"id": "x1:<commit>:<a>-<b>:<path>"}.
        ("POST", "/v1/expand") => {
            let id = body
                .as_deref()
                .and_then(|b| serde_json::from_str::<serde_json::Value>(b).ok())
                .and_then(|v| v.get("id").and_then(|i| i.as_str()).map(str::to_string));
            let Some(id) = id else {
                return write_response(
                    stream,
                    400,
                    "application/json",
                    &error_json("body must be JSON {\"id\": \"x1:<commit>:<start>-<end>:<path>\"}"),
                )
                .await;
            };
            let (entry, _rev) = match state.entry().await {
                Ok(e) => e,
                Err(e) => {
                    return write_response(stream, 503, "application/json", &error_json(&e)).await;
                }
            };
            let v = pipeline::expand_excerpt(&entry, &id);
            write_response(
                stream,
                expand_status(&v),
                "application/json",
                &v.to_string(),
            )
            .await
        }
        _ => {
            write_response(
                stream,
                404,
                "application/json",
                &error_json(&format!("no route for {method} {path}")),
            )
            .await
        }
    }
}

/// The HTTP status of an expand answer; the body carries the typed answer
/// either way: 200 retrieved, 409 stale, 400 malformed, 503 unbound (the
/// index records no commit), 404 no chunk at those lines.
fn expand_status(v: &serde_json::Value) -> u16 {
    if v["confidence"] == "retrieved" {
        return 200;
    }
    if v["stale"] == true {
        return 409;
    }
    let answer = v["answer"].as_str().unwrap_or("");
    if answer.starts_with("unsupported: malformed") {
        400
    } else if answer.starts_with("unsupported: unbound") {
        503
    } else {
        404
    }
}

/// One request through the ONE pipeline. Every failure shape is an envelope:
/// the refusal grammar is the contract, HTTP errors are only for malformed
/// requests.
async fn answer_query(state: &ServerState, model: &str, query: &str) -> Envelope {
    let unknown = || Freshness::new("unknown".to_string(), "unknown".to_string());
    let Some(lua) = &state.lua else {
        return Envelope::unsupported(
            format!(
                "the Lua tier/trim/collect scripts failed to load: {}",
                state.lua_error.as_deref().unwrap_or("unknown error")
            ),
            unknown(),
        );
    };
    let (entry, rev) = match state.entry().await {
        Ok(e) => e,
        Err(e) => return Envelope::unsupported(e, unknown()),
    };
    let mut cfg = state.cfg.grounded.clone();
    cfg.inference.domain = if model == "all" {
        None
    } else {
        Some(model.to_string())
    };
    state
        .cached_answer(&rev, model, query, || {
            pipeline::run_grounded(lua, &entry, &cfg, query)
        })
        .await
}

/// Serve until `shutdown` fires. `bound` (when supplied) receives the port
/// actually bound — the port-0 seam the integration tests use.
pub async fn serve(
    cfg: ServeConfig,
    bound: Option<std::sync::mpsc::Sender<u16>>,
    mut shutdown: tokio::sync::oneshot::Receiver<()>,
) -> Result<(), String> {
    let listener = TcpListener::bind(("127.0.0.1", cfg.port))
        .await
        .map_err(|e| format!("failed to bind 127.0.0.1:{}: {e}", cfg.port))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("no local addr: {e}"))?
        .port();

    let (lua, lua_error) = match crate::lua_runtime::create_shared_runtime(&cfg.root) {
        Ok(rt) => (Some(rt), None),
        Err(e) => (None, Some(e.to_string())),
    };
    if let Some(e) = &lua_error {
        eprintln!("expert-serve: lua unavailable ({e}) — every request will refuse typed");
    }

    // THE PINNED LINE — and the only startup output. stdout stays silent.
    eprintln!(
        "expert-serve: listening on http://127.0.0.1:{port} root={} domains=all|spec|code|methodology|cheatsheet|retrieve",
        cfg.root.display()
    );
    if let Some(tx) = bound {
        let _ = tx.send(port);
    }

    let state = Arc::new(ServerState {
        cfg,
        lua,
        lua_error,
        entry_cache: tokio::sync::Mutex::new(None),
        answers: tokio::sync::Mutex::new(AnswerCache::new(ANSWER_CACHE_CAP)),
        counter: AtomicU64::new(0),
    });

    loop {
        tokio::select! {
            _ = &mut shutdown => break,
            accepted = listener.accept() => {
                match accepted {
                    Ok((stream, _)) => {
                        let state = state.clone();
                        tokio::spawn(async move {
                            if let Err(e) = handle_connection(stream, state).await {
                                eprintln!("expert-serve: request failed: {e}");
                            }
                        });
                    }
                    Err(e) => eprintln!("expert-serve: accept failed: {e}"),
                }
            }
        }
    }
    Ok(())
}

/// The binary entry point: builds the runtime, wires stdin EOF to shutdown
/// (a reader thread — `</dev/null` fires immediately), and serves. Returns
/// the process exit code.
pub fn run_blocking(cfg: ServeConfig) -> i32 {
    let rt = match tokio::runtime::Runtime::new() {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("expert-serve: tokio runtime init failed: {e}");
            return 1;
        }
    };
    let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel();
    std::thread::spawn(move || {
        use std::io::Read;
        let mut buf = [0u8; 4096];
        let mut stdin = std::io::stdin();
        loop {
            match stdin.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
        }
        let _ = shutdown_tx.send(());
    });
    match rt.block_on(serve(cfg, None, shutdown_rx)) {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("expert-serve: {e}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::answer::Confidence;
    use crate::pipeline::InferenceConfig;
    use std::io::{Read, Write};
    use std::path::Path;
    use std::time::Duration;

    fn sample_envelope() -> Envelope {
        use crate::answer::{Citation, CitationKind};
        use std::collections::BTreeMap;
        let mut authority = BTreeMap::new();
        authority.insert("key".to_string(), "the-key".to_string());
        Envelope::supported(
            "the-key answer",
            vec![Citation::new(
                "openspec/specs/x/spec.md".to_string(),
                1,
                2,
                CitationKind::Spec,
                authority,
            )],
            Confidence::Retrieved,
            Freshness::new(
                "abcdef1234567890abcdef1234567890abcdef12".to_string(),
                "2026-08-28T00:00:00Z".to_string(),
            ),
        )
    }

    #[test]
    fn completion_json_is_openai_shaped_with_the_entry_frame() {
        let v = completion_json(7, "spec", &sample_envelope());
        assert_eq!(v["object"], "chat.completion");
        assert_eq!(v["model"], "spec");
        assert_eq!(v["choices"][0]["message"]["role"], "assistant");
        assert_eq!(v["choices"][0]["message"]["content"], "the-key answer");
        assert_eq!(v["choices"][0]["finish_reason"], "stop");
        assert_eq!(
            v["rag_source_commit"],
            "abcdef1234567890abcdef1234567890abcdef12"
        );
        // The full envelope rides along for verify-answer.
        assert_eq!(v["tillandsias_envelope"]["confidence"], "retrieved");
    }

    #[test]
    fn sse_body_frames_chunks_and_terminates_with_done() {
        let body = sse_body(1, "all", &sample_envelope());
        assert!(body.starts_with("data: "));
        assert!(body.contains("chat.completion.chunk"));
        assert!(body.contains("\"content\":\"the-key answer\""));
        assert!(body.contains("\"finish_reason\":\"stop\""));
        assert!(body.trim_end().ends_with("data: [DONE]"));
        // SSE events are blank-line separated.
        assert!(body.contains("}\n\ndata: "));
    }

    #[test]
    /// Five retrieval domains plus `retrieve` (scored excerpts, no synthesis;
    /// hybrid lane Y2, order 2677-iicq).
    fn models_json_lists_the_five_domains_and_retrieve() {
        let v = models_json();
        let ids: Vec<&str> = v["data"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["id"].as_str().unwrap())
            .collect();
        assert_eq!(
            ids,
            vec![
                "all",
                "spec",
                "code",
                "methodology",
                "cheatsheet",
                "retrieve"
            ]
        );
    }

    #[test]
    fn last_user_content_handles_string_and_part_forms() {
        let req = serde_json::json!({"messages": [
            {"role": "system", "content": "s"},
            {"role": "user", "content": "first"},
            {"role": "assistant", "content": "a"},
            {"role": "user", "content": [{"type": "text", "text": "second"}]},
        ]});
        assert_eq!(last_user_content(&req).as_deref(), Some("second"));
        assert_eq!(
            last_user_content(&serde_json::json!({"messages": []})),
            None
        );
    }

    // ── R14 standalone questions / bare follow-ups (2778-q569) ─────────────
    fn two_turns(first: &str, second: &str) -> serde_json::Value {
        serde_json::json!({"model": "retrieve", "messages": [
            {"role": "user", "content": first},
            {"role": "assistant", "content": "an answer"},
            {"role": "user", "content": second},
        ]})
    }

    #[test]
    fn bare_follow_up_retrieves_on_previous_question_and_follow_up() {
        let req = two_turns(
            "How does the router back off when busy?",
            "and where is that set?",
        );
        assert_eq!(
            retrieval_query(&req).as_deref(),
            Some("How does the router back off when busy?\nand where is that set?")
        );
    }

    #[test]
    fn standalone_second_question_is_not_altered() {
        let req = two_turns(
            "How does the router back off when busy?",
            "Where does expert_serve.rs decide when to shut down?",
        );
        assert_eq!(
            retrieval_query(&req).as_deref(),
            Some("Where does expert_serve.rs decide when to shut down?")
        );
    }

    #[test]
    fn single_turn_request_is_unchanged() {
        let req = serde_json::json!({"messages": [
            {"role": "system", "content": "s"},
            {"role": "user", "content": "and where is that set?"},
        ]});
        assert_eq!(
            retrieval_query(&req).as_deref(),
            Some("and where is that set?")
        );
        assert_eq!(retrieval_query(&serde_json::json!({"messages": []})), None);
    }

    #[test]
    fn follow_up_heuristic_is_deterministic_on_fixtures() {
        for q in [
            "and where is that set?",
            "what about it?",
            "why?",
            "how is this tested",
            "also the default",
        ] {
            assert!(is_bare_follow_up(q), "{q:?} should be a bare follow-up");
        }
        for q in [
            "How does the router back off when busy?",
            "what does pipeline.rs do with it?",
            "is that R14?",
            "where is retrieve_query called",
            "and what about crates/tillandsias-plan?",
            "",
        ] {
            assert!(!is_bare_follow_up(q), "{q:?} should be standalone");
        }
    }

    // ── not-ready while building (2812-hm9s) ────────────────────────────────

    fn nr_root(tag: &str) -> tempfile::TempDir {
        let d = tempfile::Builder::new()
            .prefix(&format!("es-nr-{tag}-"))
            .tempdir()
            .unwrap();
        std::fs::create_dir_all(d.path().join("fp1")).unwrap();
        d
    }

    #[test]
    fn expert_serve_answers_typed_not_ready_while_a_build_runs() {
        let t = nr_root("live");
        let r = t.path();
        std::fs::write(r.join(".build.progress"), "128 4096 32850\n").unwrap();
        std::fs::create_dir(r.join(".build.lock")).unwrap();
        std::fs::write(r.join(".build.lock/pid"), std::process::id().to_string()).unwrap();
        let mut st = cache_state(1);
        st.cfg.index_dir = Some(r.join("fp1"));
        let progress = st.not_ready().expect("a live build is not ready");
        assert_eq!(
            crate::spec_index::not_ready_token(progress.done, progress.todo),
            "not-ready:spec-index:building:128/4096"
        );
        let v = crate::spec_index::not_ready_json(&progress, "q");
        let c = not_ready_completion_json(7, "retrieve", &v);
        let content = c["choices"][0]["message"]["content"].as_str().unwrap();
        assert!(
            content.contains("not-ready:spec-index:building:128/4096"),
            "{content}"
        );
        assert_eq!(c["tillandsias_not_ready"]["confidence"], "not-ready");
    }

    #[test]
    fn expert_serve_finished_index_is_ready() {
        let t = nr_root("done");
        let r = t.path();
        std::fs::write(r.join("current"), "fp1\n").unwrap();
        let mut st = cache_state(1);
        st.cfg.index_dir = Some(r.join("fp1"));
        assert_eq!(st.not_ready(), None);
    }

    #[test]
    fn expert_serve_ignores_a_stale_progress_with_no_lock() {
        let t = nr_root("stale");
        let r = t.path();
        std::fs::write(r.join(".build.progress"), "1 2 3\n").unwrap();
        std::fs::write(r.join("current"), "fp1\n").unwrap();
        let mut st = cache_state(1);
        st.cfg.index_dir = Some(r.join("fp1"));
        assert_eq!(st.not_ready(), None);
    }

    // ── answer cache (1819-njan) ────────────────────────────────────────────

    fn cache_state(cap: usize) -> ServerState {
        ServerState {
            cfg: ServeConfig {
                port: 0,
                root: std::env::temp_dir().join("tilland-no-pack-root"),
                grounded: GroundedConfig {
                    inference: InferenceConfig {
                        synth_base: "http://127.0.0.1:9/v1".to_string(),
                        embed_base: None,
                        model: "stub".to_string(),
                        embed_model: None,
                        timeout: Duration::from_millis(100),
                        domain: None,
                    },
                    root: std::env::temp_dir(),
                    synth_budget_override_ms: None,
                    escalation: Default::default(),
                    serving: Default::default(),
                    router: Default::default(),
                },
                index_dir: None,
            },
            answers: tokio::sync::Mutex::new(AnswerCache::new(cap)),
            lua: None,
            lua_error: None,
            entry_cache: tokio::sync::Mutex::new(None),
            counter: AtomicU64::new(0),
        }
    }

    fn rev(commit: &str) -> IndexRevision {
        IndexRevision {
            dir: PathBuf::from("/idx"),
            mtime: None,
            commit: Some(commit.to_string()),
        }
    }

    /// Counting stand-in for run_grounded (embed + synthesis).
    async fn ask(
        st: &ServerState,
        r: &IndexRevision,
        model: &str,
        q: &str,
        calls: &std::sync::atomic::AtomicUsize,
    ) -> Envelope {
        st.cached_answer(r, model, q, || async {
            calls.fetch_add(1, Ordering::SeqCst);
            sample_envelope()
        })
        .await
    }

    #[test]
    fn expert_serve_answer_cache_hits_then_invalidates_on_revision_change() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let st = cache_state(8);
            let calls = std::sync::atomic::AtomicUsize::new(0);
            let r1 = rev("aaaa");
            let first = ask(&st, &r1, "spec", "What governs the forge?", &calls).await;
            // Same question, normalised differently: a hit, one synthesis.
            let second = ask(&st, &r1, "spec", "  what  governs the FORGE?? ", &calls).await;
            assert_eq!(calls.load(Ordering::SeqCst), 1, "identical query must hit");
            assert_eq!(first, second);
            // The index moved: never serve the old answer.
            ask(&st, &rev("bbbb"), "spec", "what governs the forge?", &calls).await;
            assert_eq!(calls.load(Ordering::SeqCst), 2, "revision change must miss");
            // mtime-only change also invalidates.
            let mut r3 = rev("bbbb");
            r3.mtime = Some(SystemTime::UNIX_EPOCH + Duration::from_secs(5));
            ask(&st, &r3, "spec", "what governs the forge?", &calls).await;
            assert_eq!(calls.load(Ordering::SeqCst), 3);
        });
    }

    #[test]
    fn expert_serve_answer_cache_misses_on_other_domain_or_query() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let st = cache_state(8);
            let calls = std::sync::atomic::AtomicUsize::new(0);
            let r = rev("aaaa");
            ask(&st, &r, "spec", "q one", &calls).await;
            ask(&st, &r, "code", "q one", &calls).await;
            ask(&st, &r, "spec", "q two", &calls).await;
            assert_eq!(calls.load(Ordering::SeqCst), 3);
            ask(&st, &r, "code", "q one", &calls).await;
            assert_eq!(calls.load(Ordering::SeqCst), 3);
        });
    }

    #[test]
    fn expert_serve_answer_cache_is_capped_lru() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let st = cache_state(2);
            let calls = std::sync::atomic::AtomicUsize::new(0);
            let r = rev("aaaa");
            ask(&st, &r, "all", "a", &calls).await;
            ask(&st, &r, "all", "b", &calls).await;
            ask(&st, &r, "all", "a", &calls).await; // touch a; b is now LRU
            ask(&st, &r, "all", "c", &calls).await; // evicts b
            assert_eq!(st.answers.lock().await.map.len(), 2, "cap holds");
            assert_eq!(calls.load(Ordering::SeqCst), 3);
            ask(&st, &r, "all", "a", &calls).await; // still cached
            assert_eq!(calls.load(Ordering::SeqCst), 3);
            ask(&st, &r, "all", "b", &calls).await; // evicted -> recompute
            assert_eq!(calls.load(Ordering::SeqCst), 4);
            assert!(st.answers.lock().await.map.len() <= 2);
        });
    }

    #[test]
    fn expert_serve_answer_cache_never_pins_a_transient_refusal() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let st = cache_state(8);
            let r = rev("aaaa");
            let fresh = || Freshness::new("abcdef".to_string(), "t".to_string());
            let calls = std::sync::atomic::AtomicUsize::new(0);
            // Transient: embed endpoint down, then healthy.
            for transient in [
                "the embedding endpoint http://x/v1 did not answer for model m — the grounded pipeline cannot retrieve",
                "the grounded pipeline produced no cited answer: synthesis timed out",
            ] {
                let q = transient;
                let first = st
                    .cached_answer(&r, "spec", q, || async {
                        calls.fetch_add(1, Ordering::SeqCst);
                        Envelope::unsupported(transient, fresh())
                    })
                    .await;
                assert!(first.answer().starts_with("unsupported: "));
                let second = ask(&st, &r, "spec", q, &calls).await;
                assert_eq!(second.answer(), "the-key answer", "healthy call must answer");
            }
            assert_eq!(calls.load(Ordering::SeqCst), 4, "each pair computes twice");
            // Corpus-bound refusals ARE cached.
            let cov = crate::spec::out_of_coverage_reason("spec", 0.1, 0.3);
            let n = std::sync::atomic::AtomicUsize::new(0);
            for _ in 0..2 {
                st.cached_answer(&r, "spec", "far afield", || async {
                    n.fetch_add(1, Ordering::SeqCst);
                    Envelope::unsupported(&cov, fresh())
                })
                .await;
            }
            assert_eq!(n.load(Ordering::SeqCst), 1, "out-of-coverage is deterministic");
        });
    }

    /// ORDER 2768-hdq8 (R11): a stub synthesizer slow the first time, then
    /// fast. The budget-missed first answer is the cited retrieval-only
    /// digest, typed degraded; the identical repeat must call the stub again
    /// and return the full answer, which is then served from cache.
    #[test]
    fn expert_serve_answer_cache_never_caches_a_degraded_synthesis() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let st = cache_state(8);
            let r = rev("aaaa");
            let budget = Duration::from_millis(50);
            let calls = std::sync::atomic::AtomicUsize::new(0);
            let q = "what governs the forge?";
            let synth = || async {
                let n = calls.fetch_add(1, Ordering::SeqCst);
                let delay = if n == 0 { 200 } else { 1 };
                let stub = tokio::time::sleep(Duration::from_millis(delay));
                match tokio::time::timeout(budget, stub).await {
                    Ok(()) => sample_envelope(),
                    Err(_) => {
                        sample_envelope().with_degraded(crate::answer::Degraded::SynthesisTimedOut)
                    }
                }
            };
            let first = st.cached_answer(&r, "spec", q, synth).await;
            assert_eq!(
                first.degraded(),
                Some(crate::answer::Degraded::SynthesisTimedOut)
            );
            let second = st.cached_answer(&r, "spec", q, synth).await;
            assert_eq!(calls.load(Ordering::SeqCst), 2, "repeat must re-attempt");
            assert_eq!(second.degraded(), None, "the repeat is the full answer");
            let third = st.cached_answer(&r, "spec", q, synth).await;
            assert_eq!(calls.load(Ordering::SeqCst), 2, "a full answer is cached");
            assert_eq!(third, second);
        });
    }

    /// ORDER 2778-rds6, R11 scenario "a degraded answer is not cached": the
    /// verifier's fallbacks (every explanation rejected, or the model
    /// refused) reuse #2292's typed field, so an identical repeat re-runs the
    /// pipeline; the verified repeat is then cached and carries answered_by.
    #[test]
    fn expert_serve_answer_cache_never_caches_a_verifier_fallback() {
        use crate::answer::{AnswerStage, Degraded};
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            for reason in [Degraded::VerificationFailed, Degraded::ModelRefused] {
                let st = cache_state(8);
                let r = rev("aaaa");
                let calls = std::sync::atomic::AtomicUsize::new(0);
                let q = "which port does inference use?";
                let synth = || async {
                    let n = calls.fetch_add(1, Ordering::SeqCst);
                    let by = |stage| crate::answer::AnsweredBy {
                        stage,
                        rung: None,
                        model: None,
                        device: Default::default(),
                        engine: Default::default(),
                        attempts: 2,
                        verified: stage == AnswerStage::Explainer,
                        skipped: Vec::new(),
                        rejections: Vec::new(),
                        route: None,
                    };
                    if n == 0 {
                        sample_envelope()
                            .with_degraded(reason)
                            .with_answered_by(by(AnswerStage::Excerpts))
                    } else {
                        sample_envelope().with_answered_by(by(AnswerStage::Explainer))
                    }
                };
                let first = st.cached_answer(&r, "spec", q, synth).await;
                assert_eq!(first.degraded(), Some(reason));
                let second = st.cached_answer(&r, "spec", q, synth).await;
                assert_eq!(
                    calls.load(Ordering::SeqCst),
                    2,
                    "{reason:?}: repeat re-runs"
                );
                assert_eq!(
                    second.answered_by().map(|b| b.stage),
                    Some(AnswerStage::Explainer)
                );
                let third = st.cached_answer(&r, "spec", q, synth).await;
                assert_eq!(
                    calls.load(Ordering::SeqCst),
                    2,
                    "a verified answer is cached"
                );
                assert_eq!(third, second);
                let v = completion_json(1, "spec", &third);
                assert_eq!(v["answered_by"]["stage"], "explainer");
                assert_eq!(v["tillandsias_envelope"]["answered_by"]["verified"], true);
            }
        });
    }

    /// Control: a good answer is served from cache; the stub runs once.
    #[test]
    fn expert_serve_answer_cache_serves_a_good_answer_from_cache() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let st = cache_state(8);
            let r = rev("aaaa");
            let calls = std::sync::atomic::AtomicUsize::new(0);
            for _ in 0..3 {
                let env = ask(&st, &r, "spec", "what governs the forge?", &calls).await;
                assert_eq!(env.degraded(), None);
            }
            assert_eq!(calls.load(Ordering::SeqCst), 1);
        });
    }

    #[test]
    fn expert_serve_answer_cache_normalizes_queries() {
        assert_eq!(normalize_query("  Hello\n  World?! "), "hello world");
    }

    // ── integration on port 0 ───────────────────────────────────────────────

    fn repo_root() -> PathBuf {
        // CARGO_MANIFEST_DIR = <repo>/crates/tillandsias-plan; the Lua
        // scripts resolve from the repo root.
        // Runtime read (1590-j20f, 1609-nay5): a compile-time env! path names the
        // checkout that compiled this binary, which a shared target may reuse.
        Path::new(&std::env::var("CARGO_MANIFEST_DIR").expect("cargo test sets CARGO_MANIFEST_DIR"))
            .ancestors()
            .nth(2)
            .expect("repo root")
            .to_path_buf()
    }

    fn fixture_entry(tag: &str) -> PathBuf {
        let dir = crate::test_scratch::path(format!("tilland-serve-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("entry dir");
        let chunk = serde_json::json!({
            "id": 0, "path": "README.md", "line_start": 1, "line_end": 2,
            "kind": "spec", "key": "fixture-key", "content_hash": "0",
            "text": "fixture-key body",
        });
        std::fs::write(dir.join("chunks.jsonl"), format!("{chunk}\n")).unwrap();
        std::fs::write(dir.join("vectors.jsonl"), "[1.0,0.0]\n").unwrap();
        std::fs::write(
            dir.join(".commit"),
            "abcdef1234567890abcdef1234567890abcdef12\n",
        )
        .unwrap();
        dir
    }

    fn http(port: u16, request: &str) -> String {
        let mut s = std::net::TcpStream::connect(("127.0.0.1", port)).expect("connect");
        s.write_all(request.as_bytes()).unwrap();
        let mut out = String::new();
        let _ = s.read_to_string(&mut out);
        out
    }

    fn post(port: u16, path: &str, body: &str) -> String {
        http(
            port,
            &format!(
                "POST {path} HTTP/1.1\r\nHost: t\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            ),
        )
    }

    /// End-to-end on port 0: /v1/models, 404, the typed refusal as a 200
    /// completion (no embed endpoint configured), SSE framing, and the
    /// fast shutdown seam the stdin-EOF thread drives in production.
    #[test]
    fn integration_refusal_models_404_and_shutdown() {
        let entry_dir = fixture_entry("integration");
        let cfg = ServeConfig {
            port: 0,
            root: repo_root(),
            grounded: GroundedConfig {
                inference: InferenceConfig {
                    synth_base: "http://127.0.0.1:9/v1".to_string(),
                    embed_base: None,
                    model: "stub".to_string(),
                    embed_model: Some("stub".to_string()),
                    timeout: Duration::from_millis(300),
                    domain: None,
                },
                root: repo_root(),
                synth_budget_override_ms: None,
                escalation: Default::default(),
                serving: Default::default(),
                router: Default::default(),
            },
            index_dir: Some(entry_dir.clone()),
        };
        let (btx, brx) = std::sync::mpsc::channel();
        let (stx, srx) = tokio::sync::oneshot::channel();
        let handle = std::thread::spawn(move || {
            let rt = tokio::runtime::Runtime::new().unwrap();
            rt.block_on(serve(cfg, Some(btx), srx)).unwrap();
        });
        let port = brx
            .recv_timeout(Duration::from_secs(30))
            .expect("server binds and reports its port");

        // GET /v1/models — the five ids.
        let models = http(
            port,
            "GET /v1/models HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n",
        );
        assert!(models.starts_with("HTTP/1.1 200"), "{models}");
        for id in MODEL_IDS {
            assert!(models.contains(&format!("\"id\":\"{id}\"")), "{models}");
        }

        // Unknown route — 404 JSON.
        let missing = http(
            port,
            "GET /nope HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n",
        );
        assert!(missing.starts_with("HTTP/1.1 404"), "{missing}");
        assert!(missing.contains("\"error\""));

        // Typed refusal end-to-end: no embed endpoint => HTTP 200 whose
        // content is the pinned refusal, finish_reason stop, and the
        // rag_source_commit is the ENTRY's commit.
        let refusal = post(
            port,
            "/v1/chat/completions",
            r#"{"model":"spec","messages":[{"role":"user","content":"what governs the forge?"}]}"#,
        );
        assert!(refusal.starts_with("HTTP/1.1 200"), "{refusal}");
        let json_start = refusal.find("\r\n\r\n").unwrap() + 4;
        let v: serde_json::Value = serde_json::from_str(&refusal[json_start..]).unwrap();
        let content = v["choices"][0]["message"]["content"].as_str().unwrap();
        assert!(content.starts_with("unsupported: "), "{content}");
        assert_eq!(v["choices"][0]["finish_reason"], "stop");
        assert_eq!(
            v["rag_source_commit"],
            "abcdef1234567890abcdef1234567890abcdef12"
        );
        assert_eq!(v["tillandsias_envelope"]["confidence"], "unsupported");
        assert_eq!(
            v["tillandsias_envelope"]["citations"]
                .as_array()
                .unwrap()
                .len(),
            0
        );

        // stream:true — SSE ending with [DONE].
        let sse = post(
            port,
            "/v1/chat/completions",
            r#"{"model":"all","stream":true,"messages":[{"role":"user","content":"anything"}]}"#,
        );
        assert!(sse.contains("text/event-stream"), "{sse}");
        assert!(sse.contains("chat.completion.chunk"));
        assert!(sse.trim_end().ends_with("data: [DONE]"), "{sse}");

        // Shutdown must complete promptly — the stdin-EOF contract.
        let begun = std::time::Instant::now();
        stx.send(()).unwrap();
        handle.join().expect("server thread joins");
        assert!(
            begun.elapsed() < Duration::from_secs(10),
            "shutdown took {:?}",
            begun.elapsed()
        );
        let _ = std::fs::remove_dir_all(&entry_dir);
    }

    /// B3 (2685-jvp6): POST /v1/expand over HTTP. A current id returns its
    /// chunk; an id bound to another commit, AT THE SAME RANGE AND PATH that
    /// exists now, is refused 409 stale and never returns those lines.
    #[test]
    fn expand_route_returns_current_and_refuses_stale_ids() {
        let entry_dir = fixture_entry("expand");
        let cfg = ServeConfig {
            port: 0,
            root: repo_root(),
            grounded: GroundedConfig {
                inference: InferenceConfig {
                    synth_base: "http://127.0.0.1:9/v1".to_string(),
                    embed_base: None,
                    model: "stub".to_string(),
                    embed_model: Some("stub".to_string()),
                    timeout: Duration::from_millis(300),
                    domain: None,
                },
                root: repo_root(),
                synth_budget_override_ms: None,
                escalation: Default::default(),
                serving: Default::default(),
                router: Default::default(),
            },
            index_dir: Some(entry_dir.clone()),
        };
        let (btx, brx) = std::sync::mpsc::channel();
        let (stx, srx) = tokio::sync::oneshot::channel();
        let handle = std::thread::spawn(move || {
            let rt = tokio::runtime::Runtime::new().unwrap();
            rt.block_on(serve(cfg, Some(btx), srx)).unwrap();
        });
        let port = brx.recv_timeout(Duration::from_secs(30)).expect("port");
        let body_of = |resp: &str| -> serde_json::Value {
            serde_json::from_str(&resp[resp.find("\r\n\r\n").unwrap() + 4..]).unwrap()
        };
        let now = "abcdef1234567890abcdef1234567890abcdef12";

        let ok = post(
            port,
            "/v1/expand",
            &format!(r#"{{"id":"x1:{now}:1-2:README.md"}}"#),
        );
        assert!(ok.starts_with("HTTP/1.1 200"), "{ok}");
        let v = body_of(&ok);
        assert_eq!(v["confidence"], "retrieved");
        assert_eq!(v["text"], "fixture-key body");

        let old = "0000000000000000000000000000000000000000";
        let stale = post(
            port,
            "/v1/expand",
            &format!(r#"{{"id":"x1:{old}:1-2:README.md"}}"#),
        );
        assert!(stale.starts_with("HTTP/1.1 409"), "{stale}");
        let v = body_of(&stale);
        assert_eq!(v["confidence"], "unsupported");
        assert_eq!(v["stale"], true);
        assert!(
            v["answer"]
                .as_str()
                .unwrap()
                .starts_with("unsupported: stale:"),
            "{v}"
        );
        assert_eq!(v["rag_source_commit"], now);
        assert!(
            v.get("text").is_none(),
            "a stale id must not carry lines: {v}"
        );
        assert!(!stale.contains("fixture-key body"), "{stale}");

        let bad = post(port, "/v1/expand", r#"{"id":"README.md:1-2"}"#);
        assert!(bad.starts_with("HTTP/1.1 400"), "{bad}");
        let none = post(
            port,
            "/v1/expand",
            &format!(r#"{{"id":"x1:{now}:5-9:README.md"}}"#),
        );
        assert!(none.starts_with("HTTP/1.1 404"), "{none}");
        let nobody = post(port, "/v1/expand", "not json");
        assert!(nobody.starts_with("HTTP/1.1 400"), "{nobody}");

        stx.send(()).unwrap();
        handle.join().expect("server thread joins");
        let _ = std::fs::remove_dir_all(&entry_dir);
    }
}
