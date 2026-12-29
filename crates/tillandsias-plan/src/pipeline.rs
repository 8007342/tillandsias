//! The grounded expert pipeline — ONE function, two front-ends.
//!
//! @trace spec:expert-serve-grounded-pipeline
//! @trace order:920-pxg6
//!
//! [`run_grounded`] is the only path from a natural-language query to an
//! answer envelope for the local-experts surface: tier classify → LLM
//! decomposition (fallback-to-original) → tier trim → per-variant embed /
//! domain-filtered retrieval from the PUBLISHED index entry / synthesis over
//! the retrieved context → per-variant envelope keeping ONLY citations the
//! prose used (cited retrieval-only digest on synthesis failure) → Rust
//! validation → collect merge → best cited envelope, or the typed
//! [`Envelope::unsupported`] refusal. There is NO code path that returns raw
//! model prose without citations — the dichotomy 687eb6d57's facade lacked.
//!
//! Both front-ends — the `pipeline` CLI arm and the `expert-serve` HTTP
//! endpoint — call this function; neither carries grounding logic of its own.
//!
//! All model calls (decomposition and synthesis) converge on ONE HTTP client
//! posting `{base}/chat/completions`; embeddings post `{base}/embeddings` —
//! the in-process twin of forge-plan.sh's spec_answer curl.

use crate::answer::{self, Confidence, Envelope};
use crate::explain_verify::{self, ExplainOutcome};
use crate::lua_runtime::{AdversarialPrompt, LatencyTier, SharedLuaRuntime};
use crate::spec::{self, Chunk, ScoredChunk};
use crate::spec_index::SpecIndexEntry;
use std::path::PathBuf;
use std::time::Duration;

/// Retrieval width per variant — THE ONE the grader must also use.
///
/// ORDER 917-6iwv, 2026-09-04. This was `6`, and groundtruth.rs carried its own
/// literal `6` at its `spec::top_k` call. Two independent constants for one
/// property, and nothing compared them: the grader could certify a retrieval
/// width the product does not serve, in either direction, silently. That is the
/// same two-carriers-that-drift shape as the spec-index resolution ladder
/// (1003-v3dc), where the shell block was pinned across three files and a fourth
/// carrier in Rust was invisible to the guard. It is now one constant, exported,
/// and groundtruth.rs consumes it.
///
/// WHY 8 AND NOT 6, measured rather than tuned. Two committed groundtruth cases
/// failed at k=6 — the two JOIN questions, whose `why` says no single spec
/// answers them. For BOTH, the authoritative chunk was retrieved and ranked
/// SEVENTH: openspec/specs/forge-offline/spec.md at 0.69702 against a sixth
/// place of 0.69793, and crates/tillandsias-headless/src/main.rs:4447-4458 (the
/// chunk holding `fn effective_inference_tier`) at 0.68981. Neither was a
/// retrieval failure and neither was a stale expectation — both expected spans
/// were verified present in the tree and present in the index. The cutoff was
/// one short. Graded over the whole committed corpus: k=6 -> 31/33, k=7 ->
/// 31/33, k=8 -> 33/33, k=12 -> 33/33.
///
/// The scores are FLAT — 0.727 down to 0.671 across the top twelve — so a
/// cutoff at six is not separating signal from noise, it is cutting a
/// continuum. That is the argument for widening; "it makes the tests pass" is
/// not, and would be tuning to the instrument.
///
/// NOT MEASURED, and it is the cost side: more retrieved context means more
/// prompt at synthesis time, and yolanda measured on the WSL2 floor that at a
/// weak model tier the DANGEROUS outcome is synthesis SUCCEEDING — a confident
/// wrong answer carrying real citations — rather than timing out. This change
/// widens retrieval on every host including that one. I did not measure answer
/// QUALITY at k=8 on a floor host, only the graded corpus on this one.
pub const RETRIEVE_K: usize = 8;

/// The measured floor, enforced at COMPILE time rather than by a test.
///
/// A test can be skipped, filtered, or deleted; this cannot — lowering
/// `RETRIEVE_K` below 8 fails the build with the reason attached. That is the
/// right strength for this particular number, because the cost of getting it
/// wrong is two committed groundtruth cases going red and the daily release
/// blocking, which is exactly what happened on 2026-09-04.
///
/// It pins the FLOOR, not the value: raising k needs no permission from here,
/// lowering it past the measured evidence has to be a deliberate edit to this
/// line.
const _: () = assert!(
    RETRIEVE_K >= 8,
    "RETRIEVE_K is below the measured floor of 8. The two committed JOIN \
     groundtruth cases rank their authoritative chunk SEVENTH, so the corpus \
     grades 31/33 at k<=7 and 33/33 at k>=8 (lenovinha 2026-09-04, \
     nomic-embed-text). Lowering this re-reds litmus:expert-groundtruth-harness \
     and blocks the release."
);

/// Endpoint + model configuration for the converged OpenAI-compatible
/// protocol (D6). Bases are `/v1` bases, exactly as the endpoint envs are
/// documented ("set TILLANDSIAS_EMBED_ENDPOINT to a /v1 base").
#[derive(Debug, Clone)]
pub struct InferenceConfig {
    /// Chat-completions base for decomposition AND synthesis.
    /// TILLANDSIAS_SPEC_EXPERT_ENDPOINT, defaulting to the embed base, then
    /// to TILLANDSIAS_INFERENCE_ENDPOINT + "/v1", then to the enclave DNS
    /// default `http://inference:11434/v1` (the `inference` host restored —
    /// 687eb6d57 had rewritten it to 127.0.0.1, killing the enclave path).
    pub synth_base: String,
    /// Embeddings base. None = the grounded pipeline refuses typed:
    /// retrieval is impossible and the raw model is not a fallback.
    pub embed_base: Option<String>,
    /// Synthesis/decomposition model. Empty = omit the field and let the
    /// endpoint's default answer (forge-plan.sh's synth_model behavior).
    pub model: String,
    /// Embedding-model FALLBACK. The index entry's `.model` marker is
    /// preferred — embedding a query with a different model than wrote the
    /// vectors compares apples to hashes (order 552's model-key lesson).
    pub embed_model: Option<String>,
    /// Socket-level budget per request. The tier budget (enforced with
    /// `tokio::time::timeout` around dispatch) is usually tighter.
    pub timeout: Duration,
    /// Domain filter: "cheatsheet" | "methodology" | "code" | "spec";
    /// None or "all" = the whole corpus.
    pub domain: Option<String>,
}

impl Default for InferenceConfig {
    fn default() -> Self {
        let embed_base = std::env::var("TILLANDSIAS_EMBED_ENDPOINT")
            .ok()
            .map(|s| s.trim_end_matches('/').to_string())
            .filter(|s| !s.is_empty());
        let synth_base = std::env::var("TILLANDSIAS_SPEC_EXPERT_ENDPOINT")
            .ok()
            .map(|s| s.trim_end_matches('/').to_string())
            .filter(|s| !s.is_empty())
            .or_else(|| embed_base.clone())
            .or_else(|| {
                std::env::var("TILLANDSIAS_INFERENCE_ENDPOINT")
                    .ok()
                    .map(|ep| format!("{}/v1", ep.trim_end_matches('/')))
            })
            .unwrap_or_else(|| "http://inference:11434/v1".to_string());
        Self {
            synth_base,
            embed_base,
            model: std::env::var("TILLANDSIAS_INFERENCE_MODEL")
                .unwrap_or_else(|_| "qwen2.5:0.5b".to_string()),
            embed_model: std::env::var("TILLANDSIAS_EMBED_MODEL")
                .ok()
                .filter(|s| !s.is_empty()),
            timeout: Duration::from_secs(120),
            domain: std::env::var("TILLANDSIAS_EXPERT_DOMAIN").ok(),
        }
    }
}

/// [`run_grounded`]'s full configuration: the endpoints plus the checkout
/// root citations are validated against (D3 — validation is Rust).
#[derive(Debug, Clone)]
pub struct GroundedConfig {
    pub inference: InferenceConfig,
    pub root: PathBuf,
    /// ORDER 1415-89bs. An injected synth-budget override for TESTS. `None`
    /// (production) keeps the operator override env-driven: the
    /// TILLANDSIAS_SYNTH_BUDGET_MS read still happens per request. A test that
    /// set_var'd it instead gave every sibling test calling run_grounded a
    /// 1500ms budget for as long as it ran.
    pub synth_budget_override_ms: Option<u64>,
    /// ORDER 2778-rds6 (R11) — whether a larger explainer rung can take an
    /// escalation without evicting the main lane's model. A stub capability
    /// until the router reports residency; the default never escalates.
    pub escalation: crate::explain_verify::Escalation,
    /// ORDER 2778-rds6 (R12) — the main rung's device and engine as far as
    /// anything reports them; unknown by default.
    pub serving: crate::explain_verify::Serving,
    /// ORDER 2778-zczq — whether the model calls go through the Local
    /// Router. `Off` (the default: CLI paths and tests) keeps the configured
    /// endpoints; expert-serve sets `Auto`.
    pub router: RouterPolicy,
}

/// ORDER 2778-zczq — how [`GroundedConfig::routed`] finds the Local Router.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum RouterPolicy {
    /// Never route; the configured endpoints are used as they are.
    #[default]
    Off,
    /// The router at [`default_router_base`] when it answers `/health`.
    Auto,
    /// The router at this `/v1` base when it answers `/health` (tests, and
    /// a caller that already resolved it).
    At(String),
}

/// The Experts model prefix the router hands to expert-serve
/// (opencode-router.mjs EXPERTS_PREFIX). A model call that names it would
/// come straight back here, so it is never sent through the router.
pub const EXPERTS_MODEL_PREFIX: &str = "tillandsias-experts/";

/// The Local Router's `/v1` base with no configuration: the same port the
/// forge starts it on (lib-local-models.sh, `OPENCODE_ROUTER_PORT`, default
/// 13306), by name.
pub fn default_router_base() -> String {
    let port = std::env::var("OPENCODE_ROUTER_PORT")
        .ok()
        .and_then(|p| p.trim().parse::<u16>().ok())
        .unwrap_or(13306);
    format!("http://localhost:{port}/v1")
}

impl GroundedConfig {
    pub fn from_env(root: PathBuf) -> Self {
        Self {
            inference: InferenceConfig::default(),
            root,
            synth_budget_override_ms: None,
            escalation: Default::default(),
            serving: Default::default(),
            router: Default::default(),
        }
    }

    /// ORDER 2778-zczq — the configuration the model calls actually use,
    /// and the typed route note. With a router answering `/health`, the
    /// embedder, the explainer and every rung go through it (each call is
    /// tagged lane=expert by [`http_post_json`]), so its admission — never
    /// evict the main lane's model, never wait in the busy back-off —
    /// governs them. With none, the configured endpoints, noted
    /// `direct-no-router`. A `tillandsias-experts/*` model is never routed:
    /// the router would hand it back to expert-serve.
    pub fn routed(&self) -> (GroundedConfig, Option<answer::ModelRoute>) {
        let base = match &self.router {
            RouterPolicy::Off => return (self.clone(), None),
            RouterPolicy::Auto => default_router_base(),
            RouterPolicy::At(b) => b.trim_end_matches('/').to_string(),
        };
        let loops = |m: &str| m.starts_with(EXPERTS_MODEL_PREFIX);
        let rung_loops = match &self.escalation {
            explain_verify::Escalation::Available(r) => loops(&r.model),
            _ => false,
        };
        if loops(&self.inference.model) || rung_loops {
            eprintln!(
                "[grounded] note: direct-loop-guard — the model names {EXPERTS_MODEL_PREFIX}*, which the router hands back to expert-serve; calling the configured endpoint"
            );
            return (self.clone(), Some(answer::ModelRoute::DirectLoopGuard));
        }
        let root = base.strip_suffix("/v1").unwrap_or(&base);
        if !http_get_ok(root, "/health", Duration::from_millis(800)) {
            eprintln!(
                "[grounded] note: direct-no-router — no Local Router answered {root}/health; calling the configured endpoint"
            );
            return (self.clone(), Some(answer::ModelRoute::DirectNoRouter));
        }
        let mut cfg = self.clone();
        cfg.inference.synth_base = base.clone();
        cfg.inference.embed_base = Some(base.clone());
        if let explain_verify::Escalation::Available(r) = &mut cfg.escalation {
            r.base = base;
        }
        (cfg, Some(answer::ModelRoute::Router))
    }
}

// ── the ONE http client (D6) ────────────────────────────────────────────────

/// Parse an `http://host[:port][/path]` base into (host, port, path).
/// Only plain http: the endpoints are loopback or enclave-internal.
pub fn parse_base(url: &str) -> Option<(String, u16, String)> {
    let rest = url.strip_prefix("http://")?;
    let (hostport, path) = match rest.find('/') {
        Some(i) => (&rest[..i], rest[i..].trim_end_matches('/').to_string()),
        None => (rest, String::new()),
    };
    let (host, port) = match hostport.rsplit_once(':') {
        Some((h, p)) => (h.to_string(), p.parse().ok()?),
        None => (hostport.to_string(), 80),
    };
    if host.is_empty() {
        return None;
    }
    Some((host, port, path))
}

/// The one raw HTTP POST every model call goes through. Resolves HOSTNAMES,
/// not just numeric IPs (the enclave default `inference:11434` — the exact
/// defect that made the 706-f7mq synthesis path dead code until 718-nkm2
/// flagged it), sets read/write timeouts, `Connection: close`. Synchronous —
/// call from `spawn_blocking`.
/// 2778-zczq (FORGE-ROUTER-7): the header every Experts call carries, so the
/// one Local Router serves it on the Experts lane (no busy back-off, never a
/// load that evicts the main model). Anything untagged is the main lane.
pub const EXPERT_LANE_HEADER: &str = "X-Tillandsias-Lane: expert";

/// 2778-zczq: the hop marker on every call expert-serve makes. The router
/// refuses (508) a call carrying it that names a `tillandsias-experts/*`
/// model, so expert-serve's own calls can never be handed back to it.
pub const EXPERT_HOP_HEADER: &str = "X-Tillandsias-Hop: expert-serve";

/// ORDER 2778-zczq — why a model call returned no usable body.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PostError {
    /// No connection, no reply, or an unparsable one.
    Failed,
    /// The Local Router refused the Experts call; the reason is typed.
    Refused(answer::SkipReason),
    /// The relay already runs as many requests as this lane may have (429,
    /// `lane-concurrency-cap`, a plain-text body). Nothing ran: ask again later.
    LaneBusy,
}

/// A router refusal from the status and body: 503/429 with
/// `error.type` `would_evict_main` or `busy` (opencode-router.mjs
/// `refuseExpert`). Anything else is not a refusal.
fn router_refusal(status: u16, body: &serde_json::Value) -> Option<answer::SkipReason> {
    if status != 503 && status != 429 {
        return None;
    }
    match body.pointer("/error/type").and_then(|t| t.as_str())? {
        "would_evict_main" => Some(answer::SkipReason::WouldEvictMain),
        "busy" => Some(answer::SkipReason::RouterBusy),
        _ => None,
    }
}

pub fn http_post_json(
    base: &str,
    route: &str,
    body: &serde_json::Value,
    timeout: Duration,
) -> Option<serde_json::Value> {
    http_post_json_typed(base, route, body, timeout).ok()
}

/// [`http_post_json`] that keeps a router refusal typed (2778-zczq).
pub fn http_post_json_typed(
    base: &str,
    route: &str,
    body: &serde_json::Value,
    timeout: Duration,
) -> Result<serde_json::Value, PostError> {
    use std::io::{Read, Write};
    use std::net::{TcpStream, ToSocketAddrs};
    let failed = PostError::Failed;

    let (host, port, path) = parse_base(base).ok_or(failed)?;
    let addr = format!("{host}:{port}");
    let resolved = (host.as_str(), port)
        .to_socket_addrs()
        .map_err(|_| failed)?;
    let mut stream = resolved
        .into_iter()
        .find_map(|a| TcpStream::connect_timeout(&a, timeout).ok())
        .ok_or(failed)?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));

    let body_str = serde_json::to_string(body).map_err(|_| failed)?;
    let request = format!(
        "POST {path}{route} HTTP/1.1\r\n\
         Host: {addr}\r\n\
         Content-Type: application/json\r\n\
         {EXPERT_LANE_HEADER}\r\n\
         {EXPERT_HOP_HEADER}\r\n\
         Content-Length: {}\r\n\
         Connection: close\r\n\r\n{body_str}",
        body_str.len()
    );
    stream.write_all(request.as_bytes()).map_err(|_| failed)?;
    let mut resp = String::new();
    stream.read_to_string(&mut resp).map_err(|_| failed)?;

    let status = resp
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|c| c.parse::<u16>().ok())
        .unwrap_or(0);
    let (_, payload) = resp.split_once("\r\n\r\n").ok_or(failed)?;
    if status == 429 && payload.contains("lane-concurrency-cap") {
        return Err(PostError::LaneBusy);
    }
    let parsed: Option<serde_json::Value> = serde_json::from_str(payload).ok().or_else(|| {
        // Chunked transfer framing survives a naive read; the JSON object is
        // still contiguous between its outermost braces.
        let start = payload.find('{')?;
        let end = payload.rfind('}')?;
        if start > end {
            return None;
        }
        serde_json::from_str(&payload[start..=end]).ok()
    });
    let v = parsed.ok_or(failed)?;
    if let Some(reason) = router_refusal(status, &v) {
        return Err(PostError::Refused(reason));
    }
    Ok(v)
}

/// ORDER 927-2q4w — the synthesis budget a tier actually gets.
///
/// THE DECISION, and the measurements behind it are on the packet.
///
/// The packet offered three options: (a) classify the tier from measured
/// endpoint latency, (b) raise or env-tune the budgets, (c) make retrieval-only
/// the documented normal mode where the contract-satisfying model is too slow.
/// The measurements say the honest answer is (b) as an EXPLICIT operator knob
/// plus (c) as the documented default, and NOT (a) as an auto-tune.
///
/// WHY NOT AUTO-TUNE FROM MEASURED LATENCY. It is the seductive option and it
/// is wrong here for two reasons. First, it silently trades the user's
/// interactive latency for answer quality without asking — a host that
/// deliberately runs a tiny model to stay snappy would find its quick tier
/// quietly stretched to 20s because one synthesis was slow, which is exactly
/// the class of silent behaviour this repo keeps repairing. Second, it does not
/// even help the host it was proposed for: MEASURED on lenovinha 2026-08-29,
/// the CPU floor's constraint is not latency at all. qwen2.5:0.5b answers in
/// 927/2231/2885 ms — inside the 3000 ms quick budget — but across four
/// identical prompts it echoed 2/2, 0/2, 1/2 and 2/2 of the retrieved keys, and
/// one run FABRICATED a source key ("host-tool-disPATCH-SWEETS.md"). On the CPU
/// floor the binding constraint is MODEL CAPABILITY, and no budget change
/// touches it. Raising budgets fleet-wide would regress the snappy hosts to fix
/// a problem the slow hosts have.
///
/// SO: the default is UNCHANGED, which is what makes this safe to land. Hosts
/// whose model already fits — every CPU-floor host — see byte-identical
/// behaviour. A host whose contract-satisfying model needs longer (the darwin
/// 7b case: 10-24 s per synthesis against a 3000 ms quick budget) sets
/// `TILLANDSIAS_SYNTH_BUDGET_MS` deliberately, accepting the wait it is buying.
/// Everywhere else, retrieval-only is the documented normal mode and already
/// says so: the timed-out producer carries its own message naming the budget
/// rather than blaming the endpoint.
///
/// THE CEILING IS NOT NEGOTIABLE. An override is clamped to
/// [`SYNTH_BUDGET_CEILING_MS`] because a budget is a promise to the user that
/// the wait ends. An operator who sets 10 minutes has not configured patience,
/// they have configured a hang.
///
/// AND THE CITATION BAR DOES NOT MOVE. It would be easy to read "0/6 keys
/// echoed" as a filter that is too strict. It is the opposite: the fabricated
/// key above matched no retrieved chunk, so the only-if-used filter refused it
/// and fell back to the cited digest. On the CPU floor that filter is the thing
/// standing between the user and an invented source. Retrieval-only is not a
/// degraded answer there — it is the more accurate one.
pub const SYNTH_BUDGET_CEILING_MS: u64 = 60_000;

/// Read the deliberate override, if any. Separated from the clamp so the
/// policy is testable without touching process env.
pub fn synth_budget_override_ms() -> Option<u64> {
    std::env::var("TILLANDSIAS_SYNTH_BUDGET_MS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|v| *v > 0)
}

/// Pure policy: tier budget, unless an override says otherwise, clamped.
pub fn resolve_synth_budget_ms(tier_budget_ms: u64, override_ms: Option<u64>) -> u64 {
    match override_ms {
        Some(v) => v.min(SYNTH_BUDGET_CEILING_MS),
        None => tier_budget_ms,
    }
}

fn effective_synth_budget(tier: LatencyTier, injected_ms: Option<u64>) -> Duration {
    Duration::from_millis(resolve_synth_budget_ms(
        tier.budget_ms(),
        injected_ms.or_else(synth_budget_override_ms),
    ))
}

/// A bounded GET used only for LIVENESS (order 718-ja7g). Same socket
/// discipline as `http_post_json` — hostname-resolving, both timeouts set,
/// `Connection: close` — so the probe cannot report a reachability the real
/// dispatch path would not get. Returns true only on a 2xx status line.
///
/// Beside the POST rather than in a new module: D6 says one HTTP client, and a
/// probe that reached the endpoint by some other route would be a second
/// client with a second set of failure modes, which is exactly how a
/// diagnostic starts disagreeing with the thing it diagnoses.
pub fn http_get_ok(base: &str, route: &str, timeout: Duration) -> bool {
    use std::io::{Read, Write};
    use std::net::{TcpStream, ToSocketAddrs};

    let Some((host, port, path)) = parse_base(base) else {
        return false;
    };
    let addr = format!("{host}:{port}");
    let Ok(resolved) = (host.as_str(), port).to_socket_addrs() else {
        return false;
    };
    let Some(mut stream) = resolved
        .into_iter()
        .find_map(|a| TcpStream::connect_timeout(&a, timeout).ok())
    else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));

    let request = format!(
        "GET {path}{route} HTTP/1.1\r\n\
         Host: {addr}\r\n\
         Connection: close\r\n\r\n"
    );
    if stream.write_all(request.as_bytes()).is_err() {
        return false;
    }
    let mut resp = String::new();
    if stream.read_to_string(&mut resp).is_err() {
        return false;
    }
    // Status line only. A 2xx is the whole question; the body is the
    // endpoint's business.
    resp.lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|c| c.parse::<u16>().ok())
        .is_some_and(|c| (200..300).contains(&c))
}

/// One chat completion over `{base}/chat/completions`. `model` empty = omit
/// the field. Returns the assistant content, None on any failure or an empty
/// answer — the caller owns the typed degradation.
pub fn chat_completion(
    base: &str,
    model: &str,
    system: Option<&str>,
    user: &str,
    max_tokens: Option<u32>,
    timeout: Duration,
) -> Option<String> {
    chat_completion_seeded(base, model, system, user, max_tokens, None, timeout).ok()
}

/// [`chat_completion`] with an optional sampling seed (2778-rds6: the R11
/// retry uses the same prompt and a different seed). `None` leaves the body
/// exactly as before.
fn chat_completion_seeded(
    base: &str,
    model: &str,
    system: Option<&str>,
    user: &str,
    max_tokens: Option<u32>,
    seed: Option<u64>,
    timeout: Duration,
) -> Result<String, PostError> {
    let mut messages: Vec<serde_json::Value> = Vec::new();
    if let Some(s) = system {
        messages.push(serde_json::json!({"role": "system", "content": s}));
    }
    messages.push(serde_json::json!({"role": "user", "content": user}));
    let mut payload = serde_json::json!({"messages": messages, "temperature": 0.2});
    if !model.is_empty() {
        payload["model"] = serde_json::json!(model);
    }
    if let Some(mt) = max_tokens {
        payload["max_tokens"] = serde_json::json!(mt);
    }
    if let Some(seed) = seed {
        payload["seed"] = serde_json::json!(seed);
    }
    let resp = http_post_json_typed(base, "/chat/completions", &payload, timeout)?;
    resp.pointer("/choices/0/message/content")
        .and_then(|c| c.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .ok_or(PostError::Failed)
}

/// The native-ollama body for a synthesis request with an EXPLICIT context
/// window. @trace order:1818-uiar
///
/// ollama's OpenAI-compatible `/v1/chat/completions` IGNORES
/// `options.num_ctx` (measured on ollama 0.33.1: a 16.9k-token prompt sent
/// with `options.num_ctx=16384` reported all 16926 prompt tokens, i.e. no
/// window was applied), while the native `/api/chat` honours it (same prompt,
/// same num_ctx: `prompt_eval_count` 8194, the window visibly applied). So a
/// synthesis request that must carry a window goes to `/api/chat`.
pub fn native_chat_body(
    model: &str,
    system: Option<&str>,
    user: &str,
    max_tokens: Option<u32>,
    num_ctx: u32,
) -> serde_json::Value {
    let mut messages: Vec<serde_json::Value> = Vec::new();
    if let Some(s) = system {
        messages.push(serde_json::json!({"role": "system", "content": s}));
    }
    messages.push(serde_json::json!({"role": "user", "content": user}));
    let mut options = serde_json::json!({"temperature": 0.2, "num_ctx": num_ctx});
    if let Some(mt) = max_tokens {
        options["num_predict"] = serde_json::json!(mt);
    }
    let mut payload =
        serde_json::json!({"messages": messages, "stream": false, "options": options});
    if !model.is_empty() {
        payload["model"] = serde_json::json!(model);
    }
    payload
}

/// One synthesis completion that carries `num_ctx`. The base is the
/// OpenAI-compatible `…/v1` root every config holds; the native route is the
/// same host at `/api/chat`. A server without that route (not ollama, or the
/// expert-serve facade) answers non-2xx / unparsable, and the request falls
/// back to the OpenAI route — without a window, which is all that route can
/// express — rather than losing the synthesis. @trace order:1818-uiar
pub fn chat_completion_ctx(
    base: &str,
    model: &str,
    system: Option<&str>,
    user: &str,
    max_tokens: Option<u32>,
    num_ctx: u32,
    timeout: Duration,
) -> Option<String> {
    chat_completion_ctx_seeded(
        base, model, system, user, max_tokens, num_ctx, None, timeout,
    )
}

/// [`chat_completion_ctx`] with an optional seed on both routes (2778-rds6).
#[allow(clippy::too_many_arguments)]
pub fn chat_completion_ctx_seeded(
    base: &str,
    model: &str,
    system: Option<&str>,
    user: &str,
    max_tokens: Option<u32>,
    num_ctx: u32,
    seed: Option<u64>,
    timeout: Duration,
) -> Option<String> {
    chat_completion_ctx_typed(
        base, model, system, user, max_tokens, num_ctx, seed, timeout,
    )
    .ok()
}

/// [`chat_completion_ctx_seeded`] that keeps a router refusal typed
/// (2778-zczq): a refusal on either route ends the call — it is the router's
/// admission speaking, and retrying the other route would ask it twice.
#[allow(clippy::too_many_arguments)]
pub fn chat_completion_ctx_typed(
    base: &str,
    model: &str,
    system: Option<&str>,
    user: &str,
    max_tokens: Option<u32>,
    num_ctx: u32,
    seed: Option<u64>,
    timeout: Duration,
) -> Result<String, PostError> {
    if let Some(root) = base.trim_end_matches('/').strip_suffix("/v1") {
        let mut payload = native_chat_body(model, system, user, max_tokens, num_ctx);
        if let Some(seed) = seed {
            payload["options"]["seed"] = serde_json::json!(seed);
        }
        match http_post_json_typed(root, "/api/chat", &payload, timeout) {
            Err(PostError::Refused(r)) => return Err(PostError::Refused(r)),
            Ok(resp) => {
                if let Some(a) = resp
                    .pointer("/message/content")
                    .and_then(|c| c.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                {
                    return Ok(a);
                }
            }
            Err(PostError::Failed | PostError::LaneBusy) => {}
        }
    }
    chat_completion_seeded(base, model, system, user, max_tokens, seed, timeout)
}

// ── ORDER 1818-uiar: context window and token budget per model size ────────

/// Completion tokens every synthesis request asks for (`max_tokens`).
pub const SYNTH_MAX_TOKENS: u32 = 320;

/// The context window and retrieval cap for one model size class.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SynthBudget {
    /// `num_ctx` the request carries.
    pub num_ctx: u32,
    /// Most retrieved chunks that follow the pack.
    pub max_chunks: usize,
}

/// Parameter count in billions read from a model id (`qwen2.5:0.5b` → 0.5,
/// `qwen3-coder:30b` → 30). None when the id names no size.
fn model_billions(model: &str) -> Option<f32> {
    let m = model.to_ascii_lowercase();
    let b = m.as_bytes();
    for i in 0..b.len() {
        if b[i] != b'b' || i == 0 || !b[i - 1].is_ascii_digit() {
            continue;
        }
        // `b` must end the number token (not start a word like `4bit`).
        if b.get(i + 1).is_some_and(|c| c.is_ascii_alphabetic()) {
            continue;
        }
        let mut s = i;
        while s > 0 && (b[s - 1].is_ascii_digit() || b[s - 1] == b'.') {
            s -= 1;
        }
        if s > 0 && b[s - 1].is_ascii_alphabetic() {
            continue;
        }
        if let Ok(v) = m[s..i].parse::<f32>() {
            return Some(v);
        }
    }
    None
}

/// The budget for a model id: under 7b (0.5b, 1.5b, 3b — and an id that names
/// no size, the conservative reading) a 4096 window and the pack plus at most
/// 4 chunks; 7b and up (7b/14b/30b) an 8192 window and the pack plus at most 8.
pub fn synth_budget(model: &str) -> SynthBudget {
    match model_billions(model) {
        Some(b) if b >= 7.0 => SynthBudget {
            num_ctx: 8192,
            max_chunks: 8,
        },
        _ => SynthBudget {
            num_ctx: 4096,
            max_chunks: 4,
        },
    }
}

/// A token estimate: one token per 3 characters. Deliberately pessimistic
/// (English prose runs near 4 chars/token, code and YAML below 3.5), because
/// an over-estimate costs a dropped chunk and an under-estimate costs the
/// window silently truncating the head of the prompt — the pack.
pub fn est_tokens(s: &str) -> usize {
    s.chars().count().div_ceil(3)
}

/// Render the retrieved chunks that fit the window. `fixed_tokens` is
/// everything already committed (pack, separator, instructions, the question).
/// Chunks are taken in rank order while they fit under
/// `num_ctx - SYNTH_MAX_TOKENS - fixed_tokens` and `max_chunks`; a first chunk
/// that alone overflows is cut to the remaining budget (never dropped to
/// nothing). Returns the context text and the keys that made it in.
pub fn budgeted_context(
    scored: &[ScoredChunk],
    fixed_tokens: usize,
    budget: SynthBudget,
) -> (String, Vec<String>) {
    let avail = (budget.num_ctx as usize)
        .saturating_sub(SYNTH_MAX_TOKENS as usize)
        .saturating_sub(fixed_tokens);
    // Selection is by score (the input order); RENDERING is by path, then
    // line, then key, so one excerpt set is one byte string whatever order
    // the question ranked it in, and the server's prefix cache holds across
    // questions (ORDER 2778-224q, R13).
    let mut used = 0usize;
    let mut picked: Vec<(&Chunk, Option<String>)> = Vec::new();
    for sc in scored.iter().take(budget.max_chunks) {
        let block = format!(
            "=== {} ({}) ===\n{}\n",
            sc.chunk.key, sc.chunk.path, sc.chunk.text
        );
        // + the key again: a conservative margin kept from the key-echo line
        // 2778-rds6 removed, so the selection is unchanged by that removal
        let cost = est_tokens(&block) + est_tokens(&sc.chunk.key) + 2;
        if used + cost <= avail {
            used += cost;
            picked.push((&sc.chunk, None));
            continue;
        }
        if picked.is_empty() {
            let room_chars = avail.saturating_sub(est_tokens(&sc.chunk.key) + 2) * 3;
            let head = format!("=== {} ({}) ===\n", sc.chunk.key, sc.chunk.path);
            let body_chars = room_chars.saturating_sub(head.chars().count());
            if body_chars > 0 {
                picked.push((&sc.chunk, Some(truncate_chars(&sc.chunk.text, body_chars))));
            }
        }
        break;
    }
    picked.sort_by(|(a, _), (b, _)| {
        (a.path.as_str(), a.line_start, a.line_end, a.key.as_str()).cmp(&(
            b.path.as_str(),
            b.line_start,
            b.line_end,
            b.key.as_str(),
        ))
    });
    let mut ctx = String::new();
    let mut keys: Vec<String> = Vec::new();
    for (c, cut) in picked {
        let text = cut.as_deref().unwrap_or(&c.text);
        ctx.push_str(&format!("=== {} ({}) ===\n{}\n", c.key, c.path, text));
        keys.push(c.key.clone());
    }
    (ctx, keys)
}

/// One query embedding over `{base}/embeddings` — the in-process twin of
/// forge-plan.sh's spec_answer curl (same payload shape: `{model, input}`).
pub fn embed_query(base: &str, model: &str, input: &str, timeout: Duration) -> Option<Vec<f32>> {
    embed_query_typed(base, model, input, timeout).ok()
}

/// [`embed_query`] that keeps a router refusal typed (2778-zczq).
pub fn embed_query_typed(
    base: &str,
    model: &str,
    input: &str,
    timeout: Duration,
) -> Result<Vec<f32>, PostError> {
    let payload = serde_json::json!({"model": model, "input": input});
    let resp = http_post_json_typed(base, "/embeddings", &payload, timeout)?;
    resp.pointer("/data/0/embedding")
        .and_then(|e| e.as_array())
        .and_then(|a| {
            a.iter()
                .map(|v| v.as_f64().map(|f| f as f32))
                .collect::<Option<Vec<f32>>>()
        })
        .ok_or(PostError::Failed)
}

/// The refusal reason in an embedding failure's message, if the router
/// refused (2778-zczq): retrieval cannot run without the query vector, so
/// the refusal is named rather than reported as a dead endpoint.
fn refusal_note(refused: Option<answer::SkipReason>) -> String {
    match refused {
        Some(answer::SkipReason::WouldEvictMain) => {
            " — the Local Router refused it (would-evict-main: loading the embedder would evict the main lane's model)".to_string()
        }
        Some(r) => format!(" — the Local Router refused it ({r:?})"),
        None => String::new(),
    }
}

// ── decomposition ───────────────────────────────────────────────────────────

/// LLM-based decomposition: ask the model to generate adversarial variants.
/// Falls back to the original query as the only variant on ANY failure —
/// decomposition adds recall, never availability risk.
pub fn decompose_with_llm(config: &InferenceConfig, query: &str) -> Vec<AdversarialPrompt> {
    let domain_context = match config.domain.as_deref() {
        Some("cheatsheet") => {
            "You are decomposing a query about cheatsheets and reference documentation. "
        }
        Some("methodology") => {
            "You are decomposing a query about project methodology and discipline rules. "
        }
        Some("code") => {
            "You are decomposing a query about source code and implementation details. "
        }
        Some("spec") => {
            "You are decomposing a query about OpenSpec specifications and design decisions. "
        }
        _ => "",
    };
    let decompose_prompt = format!(
        "{domain_context}You are a query decomposition engine. Given a user query about a software project, \
         generate adversarial variants to reduce hallucination through cross-validation.\n\n\
         User query: \"{query}\"\n\n\
         Generate exactly these variants as a JSON array (no markdown, just JSON):\n\
         [\n\
           {{\"prompt\": \"<the original query>\", \"kind\": \"original\"}},\n\
           {{\"prompt\": \"<the OPPOSITE claim about the same topic>\", \"kind\": \"negation\"}},\n\
           {{\"prompt\": \"<alternative approaches to the same question>\", \"kind\": \"alternative\"}}\n\
         ]\n\n\
         Rules:\n\
         - The original must be the exact user query\n\
         - The negation must be a plausible opposite claim (not just 'not X')\n\
         - The alternative must explore a different angle or approach\n\
         - All prompts should be answerable from the same codebase\n\
         - Return ONLY the JSON array, no other text"
    );

    let original_only = || {
        vec![AdversarialPrompt {
            prompt: query.to_string(),
            kind: "original".to_string(),
        }]
    };

    let Some(raw) = chat_completion(
        &config.synth_base,
        &config.model,
        None,
        &decompose_prompt,
        None,
        config.timeout,
    ) else {
        return original_only();
    };

    // Find the JSON array in the response (may have surrounding text). The
    // pre-920-pxg6 form sliced unguarded and PANICKED when the model emitted
    // `]` before `[` (e.g. prose containing "] and [") — checked now.
    let cleaned = raw.trim();
    let json_str = match (cleaned.find('['), cleaned.rfind(']')) {
        (Some(s), Some(e)) if s <= e => &cleaned[s..=e],
        _ => cleaned,
    };

    match serde_json::from_str::<Vec<AdversarialPrompt>>(json_str) {
        Ok(prompts) if !prompts.is_empty() => prompts,
        _ => original_only(),
    }
}

// ── the grounded pipeline (D5) ──────────────────────────────────────────────

/// Char-boundary-safe truncation for log lines. The pre-920-pxg6 form sliced
/// `&query[..50]` and panicked on a multi-byte character at the boundary.
fn truncate_chars(s: &str, n: usize) -> String {
    if s.chars().count() <= n {
        return s.to_string();
    }
    s.chars().take(n).collect()
}

/// The indices of the entry's chunks that belong to `domain` (None/"all" =
/// every chunk). Chunk kinds and domain ids share one vocabulary:
/// spec | cheatsheet | methodology | code.
pub fn domain_indices(chunks: &[Chunk], domain: Option<&str>) -> Vec<usize> {
    let filter = domain.filter(|d| *d != "all");
    chunks
        .iter()
        .enumerate()
        .filter(|(_, c)| filter.is_none_or(|d| c.kind == d))
        .map(|(i, _)| i)
        .collect()
}

// The similarity floors — the per-chunk inclusion floor and the best-score
// coverage floor (one scalar cannot answer both questions; the darwin n=30
// calibration and the sourdough finding are recorded on 920-pxg6) — moved to
// `spec::retrieve_min_score` / `spec::refusal_floor` under order 821-73es, so
// this pipeline and the shell spec_answer path (`spec-floor`) read the same
// knobs and defaults.

/// D3 — validation is Rust. Re-verifies a candidate envelope's citations
/// against the checkout root (the same `answer::verify` the CLI's emit path
/// runs) and downgrades failures to the typed refusal. Deterministic and
/// testable — the role the dead `validate.lua` only claimed.
fn rust_validated(envelope: Envelope, root: &std::path::Path) -> Envelope {
    if envelope.confidence() == Confidence::Unsupported {
        return envelope;
    }
    let envelope = envelope.with_citation_root(root);
    let violations = answer::verify(&envelope, root);
    if violations.is_empty() {
        return envelope;
    }
    let freshness = envelope.freshness().clone();
    Envelope::unsupported(
        format!(
            "this answer FAILED its citation check against {} and was withheld ({} violation(s)): {}",
            root.display(),
            violations.len(),
            violations.join("; ")
        ),
        freshness,
    )
}

/// One variant's surviving, validated envelope plus its provenance.
struct VariantOutcome {
    envelope: Envelope,
    kind: String,
    prompt: String,
}

/// The grounded pipeline (D5): used by BOTH the `expert-serve` endpoint and
/// the `pipeline` CLI arm. Returns an envelope that either carries citations
/// that verifiably support it, or is the typed refusal — no third state.
///
/// Freshness and the citation frame come from the ENTRY (D2/801-g9nn): its
/// `.commit` + `chunks.jsonl` mtime, completed with
/// `with_default_citation_commit` here, BEFORE any emit-path HEAD stamp.
pub async fn run_grounded(
    runtime: &SharedLuaRuntime,
    entry: &SpecIndexEntry,
    cfg: &GroundedConfig,
    query: &str,
) -> Envelope {
    // 2870-3339: the entry's frame, aged against the forge's HEAD.
    let freshness = entry.freshness().aged_against(&cfg.root);
    // 2778-zczq: through the Local Router when one answers.
    let (routed_cfg, route) = cfg.routed();
    let cfg = &routed_cfg;

    // ── preflight refusals: every one fires BEFORE any model request ──────
    let Some(embed_base) = cfg.inference.embed_base.clone() else {
        let reason = "no embedding endpoint — set TILLANDSIAS_EMBED_ENDPOINT to a /v1 base; the grounded pipeline cannot retrieve, and the raw model is not a fallback";
        eprintln!("[grounded] refuse-before-dispatch: {reason}");
        return Envelope::unsupported(reason, freshness);
    };
    let Some(embed_model) = entry
        .model
        .clone()
        .or_else(|| cfg.inference.embed_model.clone())
    else {
        let reason = format!(
            "no embedding model — the index entry at {} records no .model marker and TILLANDSIAS_EMBED_MODEL is unset",
            entry.dir.display()
        );
        eprintln!("[grounded] refuse-before-dispatch: {reason}");
        return Envelope::unsupported(reason, freshness);
    };
    let domain = cfg.inference.domain.clone().filter(|d| d != "all");
    let selected = domain_indices(&entry.chunks, domain.as_deref());
    if selected.is_empty() {
        let reason = format!(
            "the index at {} holds no chunks in domain {} — retrieval cannot ground an answer, and the raw model is not a fallback",
            entry.dir.display(),
            domain.as_deref().unwrap_or("all"),
        );
        eprintln!("[grounded] refuse-before-dispatch: {reason}");
        return Envelope::unsupported(reason, freshness);
    }

    // ── tier classify (Lua, deterministic) ────────────────────────────────
    let tier_name = {
        let rt = runtime.lock().await;
        match rt.classify_tier(query) {
            Ok(t) => t,
            Err(e) => {
                let reason = format!("the Lua tier classifier failed: {e}");
                eprintln!("[grounded] refuse-before-dispatch: {reason}");
                return Envelope::unsupported(reason, freshness);
            }
        }
    };
    let tier = match tier_name.as_str() {
        "immediate" => LatencyTier::Immediate,
        "quick" => LatencyTier::Quick,
        "fine" => LatencyTier::Fine,
        "non_usable" => LatencyTier::NonUsable,
        _ => LatencyTier::Fine,
    };
    let budget = effective_synth_budget(tier, cfg.synth_budget_override_ms);
    // ORDER 939-jxgz. The budget is a REQUEST deadline over the model-prose
    // phases (decomposition + synthesis), not a per-phase allowance. Before
    // this, decomposition ran under raw 120s socket timeouts OUTSIDE the
    // budget, so a stalled model produced ~124s requests against a 60s
    // ceiling (measured on both twin hosts, 937-68n4 ladder) — the budget
    // bounded synthesis and not the wait. Retrieval keeps its own transport
    // timeout: the floor answer requires embeddings, so the request bound is
    // budget + retrieval transport + a small constant, and that is the
    // promise the knob's docs make.
    let prose_deadline = std::time::Instant::now() + budget;
    let remaining = move || prose_deadline.saturating_duration_since(std::time::Instant::now());

    // ── decompose (skipped on the immediate AND quick tiers; Fine keeps
    //    it). Immediate: its budget is the deterministic floor, and a
    //    decompose round-trip would blow it before dispatch even starts.
    //    Quick: since 939-jxgz decomposition runs INSIDE the prose deadline,
    //    and warm 7b/14b Quick queries measured 3960–4051 ms against the
    //    3000 ms budget on macuahuitl — operator ruling 2026-10-23 (965-hz3f
    //    criterion 1): skip it, do not re-base the budget.
    //    @trace order:1817-wq7y ─────────────────────────────────────────────
    let original_only = vec![AdversarialPrompt {
        prompt: query.to_string(),
        kind: "original".to_string(),
    }];
    let all_prompts = if matches!(tier, LatencyTier::Immediate | LatencyTier::Quick) {
        original_only.clone()
    } else {
        let mut inference = cfg.inference.clone();
        // The socket timeout IS the cancellation mechanism for the blocking
        // thread: tokio::time::timeout below frees the CALLER at the
        // deadline, but dropping the JoinHandle detaches the thread rather
        // than cancelling it — only its own socket deadline ends the WORK
        // (939-jxgz; yoga's leaked-generation mechanism).
        inference.timeout = inference
            .timeout
            .min(remaining().max(Duration::from_millis(1)));
        let q = query.to_string();
        let decompose_task =
            tokio::task::spawn_blocking(move || decompose_with_llm(&inference, &q));
        match tokio::time::timeout(remaining(), decompose_task).await {
            Ok(Ok(v)) => v,
            Ok(Err(e)) => {
                eprintln!("[grounded] decompose task failed: {e}");
                original_only.clone()
            }
            Err(_) => {
                eprintln!(
                    "[grounded] decomposition exceeded the request budget; dispatching the original only (939-jxgz)"
                );
                original_only.clone()
            }
        }
    };

    // ── trim to the tier's variant budget (Lua, deterministic CPU floor) ──
    let trimmed = {
        let rt = runtime.lock().await;
        rt.trim_variants(&all_prompts, &tier_name)
            .unwrap_or_else(|e| {
                eprintln!("[grounded] tier_trim failed ({e}); dispatching the original only");
                original_only.clone()
            })
    };
    let trimmed = if trimmed.is_empty() {
        original_only
    } else {
        trimmed
    };

    eprintln!(
        "[grounded] query={} tier={} variants={}/{} domain={}",
        truncate_chars(query, 50),
        tier_name,
        trimmed.len(),
        all_prompts.len(),
        domain.as_deref().unwrap_or("all"),
    );

    // ── per-variant embed (concurrent, bounded) ───────────────────────────
    let mut embed_tasks = tokio::task::JoinSet::new();
    for (i, p) in trimmed.iter().enumerate() {
        let base = embed_base.clone();
        let model = embed_model.clone();
        // 864-p2rk: the matching query prefix iff the entry was embedded
        // with a doc prefix. (Divergence-from-history recorded in the
        // change's design.md: the shell harness applied no query prefix.)
        // 2557-qemb: the prefix follows the index's embedder (Qwen3-Embedding
        // takes an instruction, nomic takes `search_query: `).
        let input = format!(
            "{}{}",
            crate::spec_index::query_prefix_for(&model, entry.prefix.as_deref()),
            p.prompt
        );
        let timeout = cfg.inference.timeout;
        embed_tasks.spawn_blocking(move || (i, embed_query_typed(&base, &model, &input, timeout)));
    }
    let mut qvecs: Vec<Option<Vec<f32>>> = (0..trimmed.len()).map(|_| None).collect();
    let mut embed_refused: Option<answer::SkipReason> = None;
    while let Some(res) = embed_tasks.join_next().await {
        if let Ok((i, v)) = res {
            match v {
                Ok(v) => qvecs[i] = Some(v),
                Err(PostError::Refused(r)) => embed_refused = Some(r),
                Err(PostError::Failed | PostError::LaneBusy) => {}
            }
        }
    }
    if qvecs.iter().all(Option::is_none) {
        let refused = refusal_note(embed_refused);
        return Envelope::unsupported(
            format!(
                "the embedding endpoint {embed_base} did not answer for model {embed_model}{refused} — the grounded pipeline cannot retrieve (if that is an ollama ROOT url, use its OpenAI-compatible /v1 base: TILLANDSIAS_EMBED_ENDPOINT=http://host:11434/v1)"
            ),
            freshness,
        );
    }

    // ── per-variant retrieve + synthesize (concurrent; the tier budget is
    //    REAL: tokio::time::timeout around each synthesis dispatch) ─────────
    let mut synth_tasks = tokio::task::JoinSet::new();
    let mut retrieved: Vec<Option<Vec<ScoredChunk>>> = (0..trimmed.len()).map(|_| None).collect();
    let mut seen_by: Vec<Option<Vec<ScoredChunk>>> = (0..trimmed.len()).map(|_| None).collect();
    // 2685-ggf3: synthesis gates on the floor measured for THIS index's
    // embedder (spec::EMBEDDER_FLOORS); retrieve never gates (run_retrieve).
    let (thresholds, _floor_source) = spec::RefusalThresholds::for_embedder(&embed_model);
    let mut best_floored: f32 = 0.0;
    let mut floored_rule = spec::RefusalRule::BelowFloor;
    // ORDER 1815-tei4: the forge's context pack, read once per request (the
    // file is written at launch, possibly after this server started); absent
    // or unreadable leaves every prompt unchanged.
    let pack = crate::context_pack::load_pack(&cfg.root);
    for (i, p) in trimmed.iter().enumerate() {
        let Some(qv) = &qvecs[i] else { continue };
        // ORDER 1822-dmwz: dense cosine fused with BM25 over the variant's
        // own words by RRF; the carried score is still the cosine, so the
        // floors below keep their calibrated meaning. RETRIEVE_K unchanged.
        // 2692-afz3: project chunks first; cheatsheets only when the
        // project tier is under its floor.
        let (top, _coverage_by_domain) = tiered_top_k(
            &p.prompt,
            qv,
            entry,
            &selected,
            RETRIEVE_K,
            &thresholds,
            domain.is_some(),
        );
        // 2948-3spn: near-duplicate copies reach synthesis once, as their
        // most authoritative member; no new text enters the prompt.
        let (top, _also_in) = collapse_near_duplicates(entry, &top);
        // Coverage is decided by the BEST score; citation-worthiness per
        // chunk. A variant whose best hit is under the refusal floor is
        // out of coverage and never reaches synthesis. ONE implementation
        // of that decision — spec::apply_retrieval_floors — shared with
        // the `spec-floor` arm the shell spec_answer path calls (821-73es).
        let all_scored: Vec<ScoredChunk> = top
            .iter()
            .map(|(idx, score)| ScoredChunk {
                chunk: entry.chunks[*idx].clone(),
                score: *score,
            })
            .collect();
        // 1820-m2kq: the margin and lexical signals ride inside the
        // absolute floor; the variant's own prompt is the lexical query.
        let scored = match spec::apply_refusal_rule(all_scored, Some(&p.prompt), &thresholds) {
            spec::FloorDecision::Keep(kept) => kept,
            spec::FloorDecision::OutOfCoverage { best, rule } => {
                if best >= best_floored {
                    best_floored = best;
                    floored_rule = rule;
                }
                continue;
            }
        };
        // ORDER 1818-uiar: the window is explicit and the prompt is built to
        // fit it. Retrieval ranks K=8 (the measured floor) but synthesis sees
        // only the chunks that fit the model's token budget, after the pack.
        let budget = synth_budget(&cfg.inference.model);
        let fixed_tokens = pack.as_deref().map_or(0, est_tokens)
            + est_tokens(crate::context_pack::PACK_SEPARATOR)
            + est_tokens(&domain_synthesis_body(domain.as_deref().unwrap_or(""), ""))
            + est_tokens(&p.prompt);
        let (ctx, used_keys) = budgeted_context(&scored, fixed_tokens, budget);
        // ORDER 2778-rds6 (R10): no key list and no cite instruction; the
        // verifier checks against exactly the excerpts the explainer saw.
        let system =
            domain_synthesis_prompt(pack.as_deref(), domain.as_deref().unwrap_or(""), &ctx);
        let seen: Vec<ScoredChunk> = scored
            .iter()
            .filter(|sc| used_keys.contains(&sc.chunk.key))
            .cloned()
            .collect();
        retrieved[i] = Some(scored);
        seen_by[i] = Some(seen.clone());

        let small = explain_verify::Rung {
            name: explain_verify::RUNG_SMALL.to_string(),
            model: cfg.inference.model.clone(),
            base: cfg.inference.synth_base.clone(),
        };
        let escalation = cfg.escalation.clone();
        let serving = cfg.serving;
        let question = p.prompt.clone();
        let cfg_timeout = cfg.inference.timeout;
        // What decomposition left of the request budget bounds BOTH layers:
        // each call's socket timeout ends the detached blocking thread's work
        // at the deadline (dropping the JoinHandle only detaches), and the
        // tokio timeout below frees this task at the same instant (939-jxgz).
        // The R11 retry and escalation spend the SAME deadline.
        let synth_remaining = remaining().max(Duration::from_millis(1));
        let attempts = std::sync::Arc::new(std::sync::atomic::AtomicU8::new(0));
        let attempts_seen = attempts.clone();
        synth_tasks.spawn(async move {
            let dispatched = tokio::task::spawn_blocking(move || {
                let left =
                    move || prose_deadline.saturating_duration_since(std::time::Instant::now());
                let mut call = |rung: &explain_verify::Rung, attempt: u8| {
                    attempts.store(attempt, std::sync::atomic::Ordering::SeqCst);
                    let now_left = left();
                    if now_left.is_zero() {
                        return ExplainOutcome::TimedOut;
                    }
                    // Attempt 1 sends no seed, so its body is unchanged; the
                    // retry is the same prompt with a different seed.
                    let seed = (attempt > 1).then_some(u64::from(attempt));
                    match chat_completion_ctx_typed(
                        &rung.base,
                        &rung.model,
                        Some(&system),
                        &question,
                        Some(SYNTH_MAX_TOKENS),
                        budget.num_ctx,
                        seed,
                        cfg_timeout.min(now_left),
                    ) {
                        Ok(a) => ExplainOutcome::Answered(a),
                        Err(PostError::Refused(r)) => ExplainOutcome::RouterRefused(r),
                        Err(PostError::Failed | PostError::LaneBusy) if left().is_zero() => {
                            ExplainOutcome::TimedOut
                        }
                        Err(PostError::Failed | PostError::LaneBusy) => {
                            ExplainOutcome::EndpointFailed
                        }
                    }
                };
                explain_verify::run_ladder(
                    &question.clone(),
                    &seen,
                    &small,
                    &escalation,
                    serving,
                    &mut call,
                    &left,
                )
            });
            // The tier budget is enforced HERE — an overrun degrades to the
            // cited retrieval-only digest, NAMED as a timeout (927-2q4w).
            let tried = || attempts_seen.load(std::sync::atomic::Ordering::SeqCst);
            let result = match tokio::time::timeout(synth_remaining, dispatched).await {
                Ok(Ok(r)) => r,
                Ok(Err(_)) => {
                    explain_verify::cut_short(answer::Degraded::SynthesisUnavailable, tried())
                }
                Err(_) => explain_verify::cut_short(answer::Degraded::SynthesisTimedOut, tried()),
            };
            (i, result)
        });
    }
    let mut ladders: Vec<Option<explain_verify::LadderResult>> =
        (0..trimmed.len()).map(|_| None).collect();
    while let Some(res) = synth_tasks.join_next().await {
        if let Ok((i, r)) = res {
            ladders[i] = Some(r);
        }
    }

    // ── per-variant envelope: only-if-used citations, cited fallback,
    //    entry frame, then Rust validation ─────────────────────────────────
    let mut outcomes: Vec<VariantOutcome> = Vec::new();
    let mut withheld: Vec<String> = Vec::new();
    for (i, p) in trimmed.iter().enumerate() {
        let Some(scored) = &retrieved[i] else {
            continue;
        };
        let ladder = ladders[i].take().unwrap_or_else(|| {
            explain_verify::cut_short(answer::Degraded::SynthesisUnavailable, 0)
        });
        let mut answered_by = ladder.answered_by.clone();
        answered_by.route = route;
        let chunks: Vec<Chunk> = scored.iter().map(|sc| sc.chunk.clone()).collect();
        // ORDER 2778-rds6 (R10/R11). A verified explanation carries ONLY the
        // citations code attached. Everything else is the cited
        // retrieval-only digest (keys present by construction, so good
        // retrieval still yields a verifiable answer), typed degraded so the
        // answer cache refuses it (2768-hdq8). Model prose that failed
        // verification is DISCARDED here, never shipped. The digest's first
        // line names a timeout or a refusal; a dead endpoint and a rejected
        // explanation are told apart by `degraded`/`answered_by`.
        let mut env = match ladder.verdict {
            explain_verify::Verdict::Verified {
                explanation,
                citations,
            } => explain_verify::verified_envelope(
                &explanation,
                citations,
                seen_by[i].as_deref().unwrap_or(scored),
                freshness.clone(),
                Some(&cfg.root),
            ),
            explain_verify::Verdict::Refused => spec::build_envelope_scored_with_freshness(
                &format!(
                    "don't know: the explainer found no answer in the retrieved excerpts\n{}",
                    spec::retrieval_only_answer(&chunks)
                ),
                scored,
                freshness.clone(),
            )
            .with_degraded(answer::Degraded::ModelRefused),
            explain_verify::Verdict::Fallback(reason) => {
                let digest = match reason {
                    answer::Degraded::SynthesisTimedOut => format!(
                        "synthesis timed out inside the tier budget — the model is slower than the budget allows, not missing (927-2q4w)\n{}",
                        spec::retrieval_only_answer(&chunks)
                    ),
                    _ => spec::retrieval_only_answer(&chunks),
                };
                spec::build_envelope_scored_with_freshness(&digest, scored, freshness.clone())
                    .with_degraded(reason)
            }
        };
        env = env.with_answered_by(answered_by);
        // D2: the entry's frame on every citation BEFORE any HEAD stamp.
        if let Some(c) = &entry.commit {
            env = env.with_default_citation_commit(c);
        }
        let env = rust_validated(env, &cfg.root);
        if env.confidence() == Confidence::Unsupported {
            withheld.push(env.answer().to_string());
            continue;
        }
        outcomes.push(VariantOutcome {
            envelope: env,
            kind: p.kind.clone(),
            prompt: p.prompt.clone(),
        });
    }

    if outcomes.is_empty() {
        // Distinguish out-of-coverage (retrieval ran, nothing reached the
        // floor) from every other empty outcome — this is the third refusal
        // the local-experts contract promises, previously unreachable.
        if withheld.is_empty() && best_floored > 0.0 {
            return Envelope::unsupported(
                spec::refusal_reason(
                    domain.as_deref().unwrap_or("full"),
                    best_floored,
                    floored_rule,
                    &thresholds,
                ),
                freshness,
            )
            .with_answered_by(explain_verify::below_floor());
        }
        let detail = withheld
            .first()
            .cloned()
            .unwrap_or_else(|| "no variant produced a retrievable, verifiable answer".to_string());
        return Envelope::unsupported(
            format!("the grounded pipeline produced no cited answer: {detail}"),
            freshness,
        );
    }

    // ── collect merge (the retained Lua dedup), then best-cited pick ──────
    let records: Vec<serde_json::Value> = outcomes
        .iter()
        .map(|o| {
            let best_score = o
                .envelope
                .citations()
                .iter()
                .filter_map(|c| serde_json::to_value(c).ok())
                .filter_map(|v| v.get("score").and_then(|s| s.as_f64()))
                .fold(0.0f64, f64::max);
            serde_json::json!({
                "answer": o.envelope.answer(),
                "citations": o.envelope.citations().iter().map(|c| serde_json::json!({
                    "path": c.path(),
                    "line_start": c.line_start(),
                    "line_end": c.line_end(),
                    "claimed_text": "",
                })).collect::<Vec<_>>(),
                // Earned, not hardcoded: only envelopes that PASSED the Rust
                // validation above reach this record set.
                "validated": true,
                "confidence": best_score,
                "query_kind": o.kind,
                "source_prompt": o.prompt,
                "why": "", "affordances": [], "why_not": "",
            })
        })
        .collect();
    let surviving_answers: Vec<String> = {
        let records_json = serde_json::to_string(&records).unwrap_or_else(|_| "[]".to_string());
        let rt = runtime.lock().await;
        match rt.call_collect("collect", &records_json) {
            Ok(collected) => collected.iter().map(|r| r.answer.clone()).collect(),
            Err(e) => {
                // Fail-soft: dedup is an optimization, the cited work is not
                // discarded over it.
                eprintln!("[grounded] collect failed ({e}); keeping all validated variants");
                outcomes
                    .iter()
                    .map(|o| o.envelope.answer().to_string())
                    .collect()
            }
        }
    };

    // Best cited response among the survivors: most citations, then best
    // retrieval score, then trim order (the original variant leads).
    let mut best: Option<&VariantOutcome> = None;
    let mut best_rank = (false, 0usize, f32::MIN);
    for o in &outcomes {
        if !surviving_answers.iter().any(|a| a == o.envelope.answer()) {
            continue;
        }
        let score = o
            .envelope
            .citations()
            .iter()
            .filter_map(|c| serde_json::to_value(c).ok())
            .filter_map(|v| v.get("score").and_then(|s| s.as_f64()))
            .fold(f32::MIN as f64, f64::max) as f32;
        // ORDER 2778-rds6: a verified explanation outranks any digest, then
        // most citations, then best score.
        let rank = (
            o.envelope.degraded().is_none(),
            o.envelope.citations().len(),
            score,
        );
        if best.is_none()
            || (rank.0, rank.1) > (best_rank.0, best_rank.1)
            || ((rank.0, rank.1) == (best_rank.0, best_rank.1) && rank.2 > best_rank.2)
        {
            best = Some(o);
            best_rank = rank;
        }
    }
    match best.or_else(|| outcomes.first()) {
        Some(o) => o.envelope.clone(),
        None => Envelope::unsupported(
            "the grounded pipeline produced no cited answer after collection",
            freshness,
        ),
    }
}

/// Domain-specific synthesis system prompts.
///
/// ORDER 2778-rds6 (R10): the explainer is NEVER asked to cite and the
/// prompt carries no per-query source keys. Code attaches citations after the
/// fact ([`crate::explain_verify`]); small models collapse under a citation
/// instruction (2772-mp9f: Qwen3.5-0.8B 12/12 plain, 5/12 asked to cite).
///
/// ORDER 1815-tei4: when the forge's context pack is present (`pack`, from
/// [`crate::context_pack::load_pack`]) the prompt begins with its exact bytes
/// and [`crate::context_pack::PACK_SEPARATOR`], identical for every domain and
/// question, so the inference server's prompt-prefix cache is reused; the
/// domain text and the retrieved chunks follow. `None` leaves the prompt
/// exactly as before (fail-soft).
pub fn domain_synthesis_prompt(pack: Option<&str>, domain: &str, retrieved_ctx: &str) -> String {
    let body = domain_synthesis_body(domain, retrieved_ctx);
    match pack {
        Some(p) if !p.trim().is_empty() => {
            format!("{p}{}{body}", crate::context_pack::PACK_SEPARATOR)
        }
        _ => body,
    }
}

/// The refusal the explainer is told to give; [`crate::explain_verify::is_refusal`]
/// recognises it (design 1.2: a refusal is "don't know", never escalated).
pub const EXPLAINER_REFUSAL: &str = "NOT IN EXCERPT";

fn domain_synthesis_body(domain: &str, retrieved_ctx: &str) -> String {
    // ORDER 2778-224q (R13): most static first. The instruction is
    // byte-identical per domain (no per-query bytes), then the excerpts
    // (deterministic order, see `budgeted_context`); the question follows as
    // the user message. ORDER 2778-rds6 (R10) removed the `Sources:` key-echo
    // instruction and the trailing `Section names:` line: the last per-query
    // bytes before the question are gone, and no instruction asks to cite.
    let instruction = match domain {
        "cheatsheet" => {
            "You are the cheatsheet expert. Answer using ONLY the retrieved cheatsheet sections below."
        }
        "methodology" => {
            "You are the methodology expert. Answer using ONLY the retrieved methodology sections below."
        }
        "code" => "You are the code expert. Answer using ONLY the retrieved code sections below.",
        "spec" => "You are the spec expert. Answer using ONLY the retrieved spec sections below.",
        _ => "You are the Tillandsias expert. Answer using ONLY the retrieved sections below.",
    };
    format!(
        "{instruction} Be concise and answer in plain sentences. \
         {AGREEMENT_NOT_AMBIGUITY} \
         If the sections do not contain the answer, reply exactly: {EXPLAINER_REFUSAL}\n\n\
         {retrieved_ctx}"
    )
}

/// ORDER 2953-a6cq: the synthesis-prompt sentence #2551 drafted, approved
/// verbatim by the operator 2026-12-19 (operator, coordinator session). The
/// local model read three agreeing copies as ambiguity and never answered.
pub const AGREEMENT_NOT_AMBIGUITY: &str = "When several excerpts, or one excerpt's `also_in` sources, say the same thing, that is agreement, not ambiguity: answer from them.";

/// Get the human-readable domain label for display in metadata.
pub fn domain_label(domain: Option<&str>) -> &'static str {
    match domain {
        Some("cheatsheet") => "Cheatsheets",
        Some("methodology") => "Methodology",
        Some("code") => "Code",
        Some("spec") => "Specs",
        _ => "All Domains",
    }
}

// ── retrieve-only (hybrid lane Y2, order 2677-iicq) ──────────────────
//
// A cloud agent asks for cited EXCERPTS and does its own reading (operator
// ruling 2026-12-07: experts_retrieve first, delegate more to local models as
// quality proves out). Measured on yoga, CPU only: ~3 s of every grounded call
// was a synthesis attempt that cannot fit the 927-2q4w budget, so this path
// embeds, ranks and applies the floors and makes ZERO chat calls.
//
// The scores are ALWAYS returned, above the floor or not: memo's 2677-2pps
// measurement shows nomic at 0.62 accepting 9 of 10 out-of-corpus questions,
// so the floor alone cannot be trusted and the caller judges relevance from
// the numbers. `confidence` still says what the floor decided.

/// Total excerpt characters one retrieve answer may carry.
pub const RETRIEVE_EXCERPT_BUDGET: usize = 6000;
/// Excerpt characters any single hit may take of that budget.
const RETRIEVE_EXCERPT_PER_HIT: usize = 1200;

fn excerpt_of(text: &str, max_chars: usize) -> String {
    if max_chars == 0 {
        return String::new();
    }
    let t = text.trim();
    if t.chars().count() <= max_chars {
        return t.to_string();
    }
    let mut s: String = t.chars().take(max_chars.saturating_sub(1)).collect();
    s.push('…');
    s
}

/// @trace order:2692-afz3. Project-first retrieval. With no domain filter,
/// the project's own chunks (every kind except the bundled `cheatsheet`) are
/// ranked first. When their best hit clears the refusal rule, the answer is
/// project-only and the cheatsheets are not consulted. When it does not, the
/// top k/2 project hits come first, then the top cheatsheet hits fill the
/// rest, so the bundle can still answer a tool question without drowning the
/// project. A domain filter keeps the old single ranking.
///
/// Why tiers and not a score boost: doris 2026-12-08 (tlatoani.net,
/// Qwen3-Embedding-0.6B) measured the best project chunk at .516, 7th behind
/// cheatsheet chunks at .530-.550. A boost would need a measured margin per
/// embedder; the tier needs none.
///
/// Returns the ordered hits and the per-domain coverage the answer reports.
pub fn tiered_top_k(
    query: &str,
    qv: &[f32],
    entry: &SpecIndexEntry,
    selected: &[usize],
    k: usize,
    thresholds: &spec::RefusalThresholds,
    domain_filtered: bool,
) -> (Vec<(usize, f32)>, serde_json::Value) {
    let rank = |idx: &[usize], k: usize| {
        spec::hybrid_top_k(query, qv, &entry.vectors, entry.lexical(), idx, k)
    };
    let best_of = |hits: &[(usize, f32)]| hits.iter().map(|(_, s)| *s).fold(0.0f32, f32::max);
    let clears = |hits: &[(usize, f32)]| {
        let scored: Vec<ScoredChunk> = hits
            .iter()
            .map(|(i, s)| ScoredChunk {
                chunk: entry.chunks[*i].clone(),
                score: *s,
            })
            .collect();
        matches!(
            spec::apply_refusal_rule(scored, Some(query), thresholds),
            spec::FloorDecision::Keep(_)
        )
    };
    let (project, bundle): (Vec<usize>, Vec<usize>) = selected
        .iter()
        .partition(|&&i| entry.chunks[i].kind != "cheatsheet");
    if domain_filtered || project.is_empty() || bundle.is_empty() {
        let hits = rank(selected, k);
        let cov = serde_json::json!({
            "tiered": false,
            "project": {"chunks": project.len()},
            "cheatsheet": {"chunks": bundle.len()},
        });
        return (hits, cov);
    }
    let p_hits = rank(&project, k);
    let p_ok = clears(&p_hits);
    if p_ok {
        let cov = serde_json::json!({
            "tiered": true,
            "project": {"chunks": project.len(), "best": best_of(&p_hits), "above_refusal_floor": true},
            "cheatsheet": {"chunks": bundle.len(), "consulted": false},
        });
        return (p_hits, cov);
    }
    let c_hits = rank(&bundle, k);
    let c_ok = clears(&c_hits);
    let keep_p = (k / 2).min(p_hits.len());
    let mut hits: Vec<(usize, f32)> = p_hits[..keep_p].to_vec();
    hits.extend(c_hits.iter().take(k - keep_p).copied());
    let cov = serde_json::json!({
        "tiered": true,
        "project": {"chunks": project.len(), "best": best_of(&p_hits), "above_refusal_floor": false},
        "cheatsheet": {"chunks": bundle.len(), "consulted": true, "best": best_of(&c_hits), "above_refusal_floor": c_ok},
    });
    (hits, cov)
}

// ── ORDER 2886-v3eh: targeted queries ("exactly this one, full detail") ──
//
// Operator direction 2026-12-16. A survey answer is up to RETRIEVE_K scored
// excerpts in 6000 chars; macuahuitl's live trial asked "where does the land
// queue decide a PR is too small for a train" and got 8 hits and ~6000 chars
// when the first was exact. `mode=exact` returns the ONE best above-floor
// span, expanded to its full section, or `ambiguous:` with at most
// EXACT_MAX_CANDIDATES names when the top sections score within
// EXACT_AMBIGUITY_MARGIN of each other. It never returns a long list.

/// How a retrieve answer is shaped.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetrieveMode {
    /// Up to `max_results` scored excerpts (the default).
    Survey,
    /// One span in full, or `ambiguous:` with at most 3 names.
    Exact,
}

/// How much text an exact answer carries.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetrieveExpand {
    /// Every indexed chunk of the hit's section (same path and key), merged in
    /// line order (the default for exact).
    Section,
    /// The hit's own chunk, uncut.
    Chunk,
}

/// Options for [`run_retrieve_with`]. `Default` is the survey answer
/// `run_retrieve` has always given.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetrieveOptions {
    pub mode: RetrieveMode,
    /// Survey only: at most this many results, 1..=RETRIEVE_K.
    pub max_results: usize,
    pub expand: RetrieveExpand,
}

impl Default for RetrieveOptions {
    fn default() -> Self {
        Self {
            mode: RetrieveMode::Survey,
            max_results: RETRIEVE_K,
            expand: RetrieveExpand::Section,
        }
    }
}

impl RetrieveOptions {
    /// Parse the CLI/MCP spellings. Unknown values are an error naming the
    /// accepted ones, never a silent default.
    pub fn parse(
        mode: Option<&str>,
        max_results: Option<&str>,
        expand: Option<&str>,
    ) -> Result<Self, String> {
        let mut o = Self::default();
        match mode.unwrap_or("survey") {
            "survey" => {}
            "exact" => o.mode = RetrieveMode::Exact,
            m => return Err(format!("--mode {m}: expected exact or survey")),
        }
        if let Some(n) = max_results {
            match n.parse::<usize>() {
                Ok(n) if (1..=RETRIEVE_K).contains(&n) => o.max_results = n,
                _ => return Err(format!("--max-results {n}: expected 1..={RETRIEVE_K}")),
            }
        }
        match expand.unwrap_or("section") {
            "section" => {}
            "chunk" => o.expand = RetrieveExpand::Chunk,
            e => return Err(format!("--expand {e}: expected section or chunk")),
        }
        Ok(o)
    }
}

/// Top sections closer than this to the best one make an exact query
/// ambiguous. Hybrid scores of distinct sections in the live 2026-12-16 trial
/// were 0.77 vs 0.72 for a clear winner; 0.02 keeps that a single answer.
pub const EXACT_AMBIGUITY_MARGIN: f32 = 0.02;
/// The most names an `ambiguous:` answer lists.
pub const EXACT_MAX_CANDIDATES: usize = 3;
/// Characters an exact answer's text may carry before it is cut (and marked
/// `truncated: true`).
pub const EXACT_TEXT_BUDGET: usize = 16000;

/// What an exact query picked from the ranked hits.
#[derive(Debug, Clone, PartialEq)]
pub enum ExactPick {
    One(usize, f32),
    /// 2..=EXACT_MAX_CANDIDATES distinct sections, best first.
    Ambiguous(Vec<(usize, f32)>),
    NoHit,
}

/// Choose from `top` (any order): only above-floor hits count; hits of the
/// same section (path and key) collapse to their best; the best one wins
/// unless another section is within [`EXACT_AMBIGUITY_MARGIN`].
pub fn exact_pick(entry: &SpecIndexEntry, top: &[(usize, f32)], min_score: f32) -> ExactPick {
    let mut above: Vec<(usize, f32)> = top
        .iter()
        .copied()
        .filter(|(_, s)| *s >= min_score)
        .collect();
    above.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
    let mut seen: Vec<(&str, &str)> = Vec::new();
    let mut sections: Vec<(usize, f32)> = Vec::new();
    for (i, s) in above {
        let c = &entry.chunks[i];
        if seen.contains(&(c.path.as_str(), c.key.as_str())) {
            continue;
        }
        seen.push((c.path.as_str(), c.key.as_str()));
        sections.push((i, s));
    }
    let Some(&(best, best_s)) = sections.first() else {
        return ExactPick::NoHit;
    };
    let close: Vec<(usize, f32)> = sections
        .iter()
        .copied()
        .filter(|(_, s)| best_s - *s <= EXACT_AMBIGUITY_MARGIN)
        .take(EXACT_MAX_CANDIDATES)
        .collect();
    if close.len() >= 2 {
        ExactPick::Ambiguous(close)
    } else {
        ExactPick::One(best, best_s)
    }
}

/// The text an exact answer returns for chunk `idx`, with its line span and
/// whether it was cut: the whole section (every chunk sharing its path and
/// key, in line order, overlaps dropped) or the chunk alone.
pub fn exact_text(
    entry: &SpecIndexEntry,
    idx: usize,
    expand: RetrieveExpand,
) -> (String, usize, usize, bool) {
    let hit = &entry.chunks[idx];
    let mut parts: Vec<&crate::spec::Chunk> = match expand {
        RetrieveExpand::Chunk => vec![hit],
        RetrieveExpand::Section => entry
            .chunks
            .iter()
            .filter(|c| c.path == hit.path && c.key == hit.key)
            .collect(),
    };
    parts.sort_by_key(|c| (c.line_start, c.line_end));
    let mut text = String::new();
    let mut last_end = 0usize;
    for c in &parts {
        if c.line_end <= last_end {
            continue;
        }
        if !text.is_empty() {
            text.push('\n');
        }
        text.push_str(c.text.trim_end());
        last_end = c.line_end;
    }
    let start = parts.first().map_or(hit.line_start, |c| c.line_start);
    let end = last_end.max(hit.line_end);
    let truncated = text.chars().count() > EXACT_TEXT_BUDGET;
    if truncated {
        text = excerpt_of(&text, EXACT_TEXT_BUDGET);
    }
    (text, start, end, truncated)
}

/// Retrieve-only answer for `query` over `entry` in the default survey shape:
/// the top hits with path, lines, key, kind, score, whether each clears the
/// per-chunk floor, and an excerpt, inside [`RETRIEVE_EXCERPT_BUDGET`]. Never
/// calls a chat endpoint.
pub fn run_retrieve(
    entry: &SpecIndexEntry,
    cfg: &GroundedConfig,
    query: &str,
) -> serde_json::Value {
    run_retrieve_with(entry, cfg, query, &RetrieveOptions::default())
}

/// [`run_retrieve`] with a mode: `Survey` (up to `max_results` excerpts) or
/// `Exact` (one section in full, `ambiguous:` with at most 3 names, or a
/// typed `unsupported:` when nothing clears the floor).
/// ORDER 2937-xdxy: the optional `index_coverage` line, present only while
/// the entry's project queue is still embedding in the background
/// (`lib partial 412/1290, test pending`), so the agent knows what is not
/// indexed yet. Absent once complete: the envelope is then byte-identical to
/// the pre-2937 one.
pub fn with_index_coverage(mut v: serde_json::Value, entry: &SpecIndexEntry) -> serde_json::Value {
    if let (Some(c), Some(obj)) = (entry.index_coverage.as_ref(), v.as_object_mut()) {
        obj.insert("index_coverage".into(), serde_json::json!(c));
    }
    v
}

pub fn run_retrieve_with(
    entry: &SpecIndexEntry,
    cfg: &GroundedConfig,
    query: &str,
    opts: &RetrieveOptions,
) -> serde_json::Value {
    let v = with_index_coverage(run_retrieve_inner(entry, cfg, query, opts), entry);
    with_mathlib_tier(v, &cfg.root, query)
}

/// ORDER 3024-zimc: a Lean project's answer gains a `mathlib` object from its
/// lemma-finder service (see [`crate::mathlib_tier`]). Any other project's
/// answer is unchanged.
pub fn with_mathlib_tier(
    mut v: serde_json::Value,
    root: &std::path::Path,
    query: &str,
) -> serde_json::Value {
    if let (Some(t), Some(obj)) = (crate::mathlib_tier::tier(root, query), v.as_object_mut()) {
        obj.insert("mathlib".into(), t);
    }
    v
}

fn run_retrieve_inner(
    entry: &SpecIndexEntry,
    cfg: &GroundedConfig,
    query: &str,
    opts: &RetrieveOptions,
) -> serde_json::Value {
    // 2870-3339: the entry's frame, aged against the forge's HEAD.
    let freshness = entry.freshness().aged_against(&cfg.root);
    // 2778-zczq: the embedder goes through the Local Router when one answers.
    let (routed_cfg, route) = cfg.routed();
    let cfg = &routed_cfg;
    let fresh = freshness.to_json();
    let unsupported = |reason: String, results: Vec<serde_json::Value>| {
        serde_json::json!({
            "confidence": "unsupported",
            "answer": format!("unsupported: {reason}"),
            "query": query,
            "results": results,
            "freshness": fresh.clone(),
            "rag_source_commit": freshness.source_commit(),
            "verify": crate::answer::VERIFY_REFUSAL_LINE,
        })
    };
    let Some(embed_base) = cfg.inference.embed_base.clone() else {
        return unsupported(
            "no embedding endpoint — set TILLANDSIAS_EMBED_ENDPOINT to a /v1 base".to_string(),
            Vec::new(),
        );
    };
    let Some(embed_model) = entry
        .model
        .clone()
        .or_else(|| cfg.inference.embed_model.clone())
    else {
        return unsupported(
            format!(
                "no embedding model — the index entry at {} records no .model marker",
                entry.dir.display()
            ),
            Vec::new(),
        );
    };
    let domain = cfg.inference.domain.clone().filter(|d| d != "all");
    let selected = domain_indices(&entry.chunks, domain.as_deref());
    if selected.is_empty() {
        return unsupported(
            format!(
                "the index at {} holds no chunks in domain {}",
                entry.dir.display(),
                domain.as_deref().unwrap_or("all")
            ),
            Vec::new(),
        );
    }
    let input = format!(
        "{}{}",
        crate::spec_index::query_prefix_for(&embed_model, entry.prefix.as_deref()),
        query
    );
    let qv = match embed_query_typed(&embed_base, &embed_model, &input, cfg.inference.timeout) {
        Ok(qv) => qv,
        Err(e) => {
            let refused = refusal_note(match e {
                PostError::Refused(r) => Some(r),
                PostError::Failed | PostError::LaneBusy => None,
            });
            let mut v = unsupported(
                format!(
                    "the embedding endpoint {embed_base} did not answer for model {embed_model}{refused}"
                ),
                Vec::new(),
            );
            if let Some(r) = route {
                v["route"] = serde_json::json!(r);
            }
            return v;
        }
    };
    let (thresholds, floor_source) = spec::RefusalThresholds::for_embedder(&embed_model);
    let (top, coverage_by_domain) = tiered_top_k(
        query,
        &qv,
        entry,
        &selected,
        RETRIEVE_K,
        &thresholds,
        domain.is_some(),
    );
    // 2948-3spn: near-duplicate copies collapse to one hit, and authority
    // orders near-ties; scores and floors stay raw.
    let (top, also_in) = collapse_near_duplicates(entry, &top);
    let authority = |i: usize| source_authority(&entry.chunks[i].path, &entry.chunks[i].kind);
    let (mut top, ordering) =
        above_floor_first_weighted(top, thresholds.min_score, |i| authority(i).1);
    let also_paths = |i: usize| -> Option<Vec<String>> {
        also_in
            .get(&i)
            .map(|v| v.iter().map(|o| entry.chunks[*o].path.clone()).collect())
    };
    if opts.mode == RetrieveMode::Exact {
        let mut v = exact_answer(
            entry,
            query,
            &top,
            &thresholds,
            &embed_model,
            &floor_source,
            opts.expand,
            &freshness,
        );
        let picked = top.iter().map(|(i, _)| *i).find(|i| {
            let c = &entry.chunks[*i];
            v["result"]["path"] == c.path.as_str() && v["result"]["key"] == c.key.as_str()
        });
        if let Some(also) = picked.and_then(also_paths) {
            v["result"]["also_in"] = serde_json::json!(also);
            v["results"][0]["also_in"] = serde_json::json!(also);
        }
        if let Some(r) = route {
            v["route"] = serde_json::json!(r);
        }
        return v;
    }
    top.truncate(opts.max_results);
    let mut left = RETRIEVE_EXCERPT_BUDGET;
    let results: Vec<serde_json::Value> = top
        .iter()
        .map(|(idx, score)| {
            let c = &entry.chunks[*idx];
            let ex = excerpt_of(&c.text, left.min(RETRIEVE_EXCERPT_PER_HIT));
            left = left.saturating_sub(ex.chars().count());
            let mut r = serde_json::json!({
                "path": c.path,
                "line_start": c.line_start,
                "line_end": c.line_end,
                "id": excerpt_id(freshness.source_commit(), c),
                "key": c.key,
                "kind": c.kind,
                "tier": crate::project_corpus::tier_of(&c.kind),
                "authority": authority(*idx).0,
                "score": score,
                // 2964-b9pq (from 2960-yzyf): the ordering value, score x
                // authority; `score` stays the raw similarity the floors read.
                "rank_score": score * authority(*idx).1,
                "above_floor": *score >= thresholds.min_score,
                "excerpt": ex,
            });
            if let Some(also) = also_paths(*idx) {
                r["also_in"] = serde_json::json!(also);
            }
            r
        })
        .collect();
    let scored: Vec<ScoredChunk> = top
        .iter()
        .map(|(idx, score)| ScoredChunk {
            chunk: entry.chunks[*idx].clone(),
            score: *score,
        })
        .collect();
    // 2685-ggf3: retrieve NEVER refuses on the floor. The floor is weak for
    // some embedders (nomic at 0.62 still answered 11/70 far questions), and
    // a cloud caller judging excerpts itself is better served by every
    // scored excerpt than by a refusal. The floor's verdict is reported as
    // `coverage`, with which floor was applied and where it came from;
    // only synthesis (run_grounded) is gated by it.
    let best = top.iter().map(|(_, s)| *s).fold(f32::MIN, f32::max);
    let decision = spec::apply_refusal_rule(scored, Some(query), &thresholds);
    let relevance = retrieve_relevance(&decision, &embed_model, &thresholds, &floor_source);
    let coverage = match decision {
        spec::FloorDecision::Keep(_) => serde_json::json!({
            "above_refusal_floor": true,
            "rule": serde_json::Value::Null,
            "best": best,
            "refusal_floor": thresholds.refusal,
            "floor_source": floor_source.label(),
        }),
        spec::FloorDecision::OutOfCoverage { best, rule } => serde_json::json!({
            "above_refusal_floor": false,
            "rule": rule.as_str(),
            "best": best,
            "refusal_floor": thresholds.refusal,
            "floor_source": floor_source.label(),
        }),
    };
    let mut v = serde_json::json!({
        "confidence": "retrieved",
        "query": query,
        "results": results,
        "ordering": ordering,
        "coverage": coverage,
        "relevance": relevance,
        "coverage_by_domain": coverage_by_domain,
        "freshness": fresh,
        "rag_source_commit": freshness.source_commit(),
        "verify": crate::answer::VERIFY_ANSWER_LINE,
    });
    if let Some(r) = route {
        v["route"] = serde_json::json!(r);
    }
    v
}
/// The exact-mode envelope (2886-v3eh): one `result` (also as the single
/// entry of `results`, so a survey reader still finds it), an `ambiguous:`
/// answer with `candidates`, or a typed `unsupported:`.
#[allow(clippy::too_many_arguments)]
fn exact_answer(
    entry: &SpecIndexEntry,
    query: &str,
    top: &[(usize, f32)],
    thresholds: &spec::RefusalThresholds,
    embed_model: &str,
    floor_source: &spec::FloorSource,
    expand: RetrieveExpand,
    freshness: &crate::answer::Freshness,
) -> serde_json::Value {
    let commit = freshness.source_commit();
    let base = |confidence: &str| {
        serde_json::json!({
            "confidence": confidence,
            "mode": "exact",
            "query": query,
            "freshness": freshness.to_json(),
            "rag_source_commit": commit,
        })
    };
    let name = |c: &crate::spec::Chunk| format!("{}#{}", c.path, c.key);
    // 2966-kgdw: close sections are ambiguous only when no one of them states
    // the answer (or the ones that do disagree); see `stated_answer`.
    let mut stated: Option<StatedAnswer> = None;
    let pick = match exact_pick(entry, top, thresholds.min_score) {
        ExactPick::Ambiguous(hits) => match stated_answer(entry, query, &hits) {
            Some(s) => {
                let one = ExactPick::One(s.idx, s.score);
                stated = Some(s);
                one
            }
            None => ExactPick::Ambiguous(hits),
        },
        p => p,
    };
    match pick {
        ExactPick::NoHit => {
            let best = top.iter().map(|(_, s)| *s).fold(0.0f32, f32::max);
            let mut v = base("unsupported");
            v["answer"] = serde_json::json!(format!(
                "unsupported: no section clears {embed_model}'s per-hit floor {:.2} (best {best:.2}, {}) — ask again naming the file, function or rule, or use mode=survey to see the nearest chunks",
                thresholds.min_score,
                floor_source.label()
            ));
            v["results"] = serde_json::json!([]);
            v["verify"] = serde_json::json!(crate::answer::VERIFY_REFUSAL_LINE);
            v
        }
        ExactPick::Ambiguous(hits) => {
            let names: Vec<String> = hits.iter().map(|(i, _)| name(&entry.chunks[*i])).collect();
            let mut v = base("ambiguous");
            v["answer"] = serde_json::json!(format!(
                "ambiguous: {} — ask again naming one of these",
                names.join(" | ")
            ));
            v["candidates"] = serde_json::json!(
                hits.iter()
                    .map(|(i, s)| {
                        let c = &entry.chunks[*i];
                        serde_json::json!({
                            "name": name(c),
                            "path": c.path,
                            "key": c.key,
                            "line_start": c.line_start,
                            "line_end": c.line_end,
                            "id": excerpt_id(commit, c),
                            "score": s,
                        })
                    })
                    .collect::<Vec<_>>()
            );
            v["results"] = serde_json::json!([]);
            v
        }
        ExactPick::One(i, score) => {
            let c = &entry.chunks[i];
            let (text, start, end, truncated) = exact_text(entry, i, expand);
            let result = serde_json::json!({
                "name": name(c),
                "path": c.path,
                "line_start": start,
                "line_end": end,
                "id": excerpt_id(commit, c),
                "key": c.key,
                "kind": c.kind,
                "tier": crate::project_corpus::tier_of(&c.kind),
                "score": score,
                "above_floor": true,
                "expand": match expand { RetrieveExpand::Section => "section", RetrieveExpand::Chunk => "chunk" },
                "text": text,
                "truncated": truncated,
            });
            let mut result = result;
            let (tier, _) = source_authority(&c.path, &c.kind);
            result["authority"] = serde_json::json!(tier);
            let canonical = (tier == "pointer")
                .then(|| canonical_named(&text))
                .flatten();
            if let Some(src) = &canonical {
                result["canonical_source"] = serde_json::json!(src);
            }
            let mut v = base("retrieved");
            if let Some(s) = &stated {
                result["stated"] = serde_json::json!({ "line": s.line, "text": s.text });
                let from = match (tier, &canonical) {
                    ("pointer", Some(src)) => {
                        format!("from a pointer file; the canonical source is {src}")
                    }
                    ("pointer", None) => "from a pointer file; no canonical source named".into(),
                    (t, _) => format!("from a {t} source"),
                };
                v["answer"] =
                    serde_json::json!(format!("{} — {}:{} ({from})", s.text, c.path, s.line));
            }
            v["result"] = result.clone();
            v["results"] = serde_json::json!([result]);
            v["relevance"] = serde_json::json!({ "verdict": "relevant" });
            v["verify"] = serde_json::json!(crate::answer::VERIFY_ANSWER_LINE);
            v
        }
    }
}

// ── ORDER 2966-kgdw: a span that states the answer beats `ambiguous:` ─────
//
// yoga 2026-12-19: "which branch do Linux hosts checkpoint to" ranked the
// AGENTS.md section saying "Linux checkpoints to `linux-next`" first, but two
// methodology sections scored within EXACT_AMBIGUITY_MARGIN, so the exact
// answer was `ambiguous:` although only one close section states anything.
// Deterministic rule over the close sections only (scores are untouched):
//   - a STATING unit is a line (or a sentence of one) that carries a value
//     (a `code span`, a "quoted" string, or a token like linux-next, a/b, x_y)
//     and covers at least two, and at least half, of the query's content
//     words (light plural stemming, stopwords dropped);
//   - each section's best unit is its widest-covering one, earliest first;
//   - the best units of ALL stating sections must share a value: they agree
//     and the best-ranked stating section is answered, cited with its line.
//     Different values stay `ambiguous:`, as do sections that state nothing.

/// The unit of a close section that states the answer to an exact query.
#[derive(Debug, Clone, PartialEq)]
pub struct StatedAnswer {
    pub idx: usize,
    pub score: f32,
    pub line: usize,
    pub text: String,
}

const STATED_STOPWORDS: &[&str] = &[
    "a", "an", "and", "are", "be", "by", "can", "could", "did", "do", "doe", "does", "for", "how",
    "i", "in", "into", "is", "it", "my", "of", "on", "or", "our", "should", "that", "the", "this",
    "to", "wa", "was", "we", "what", "when", "where", "which", "who", "why", "will", "with",
    "would",
];

fn stated_stem(w: &str) -> String {
    let w = w.to_ascii_lowercase();
    let es = ["ches", "shes", "sses", "xes"];
    if w.len() > 5 && es.iter().any(|e| w.ends_with(e)) {
        return w[..w.len() - 2].to_string();
    }
    if w.len() > 3 && w.ends_with('s') && !w.ends_with("ss") {
        return w[..w.len() - 1].to_string();
    }
    w
}

fn stated_words(text: &str) -> std::collections::BTreeSet<String> {
    text.split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(stated_stem)
        .filter(|w| !STATED_STOPWORDS.contains(&w.as_str()))
        .collect()
}

/// The values a unit states: code spans, quoted strings and identifier-like
/// tokens (an inner `-`, `/`, `_` or `.` between letters or digits).
fn stated_values(unit: &str) -> std::collections::BTreeSet<String> {
    let mut out = std::collections::BTreeSet::new();
    for q in ['`', '"'] {
        for (n, part) in unit.split(q).enumerate() {
            if n % 2 == 1 && !part.trim().is_empty() && n < unit.split(q).count() - 1 {
                out.insert(part.trim().to_ascii_lowercase());
            }
        }
    }
    for tok in unit.split(|c: char| c.is_whitespace() || ",;:()[]{}`\"'".contains(c)) {
        let t = tok.trim_matches(|c: char| !c.is_ascii_alphanumeric());
        let inner = t
            .char_indices()
            .any(|(k, c)| "-/_.".contains(c) && k > 0 && k + 1 < t.len());
        if inner && t.chars().any(|c| c.is_ascii_alphabetic()) {
            out.insert(t.to_ascii_lowercase());
        }
    }
    out
}

/// Pick the close section that states the answer, or `None` (keep
/// `ambiguous:`). `hits` are the close sections, best first.
pub fn stated_answer(
    entry: &SpecIndexEntry,
    query: &str,
    hits: &[(usize, f32)],
) -> Option<StatedAnswer> {
    let terms = stated_words(query);
    let need = 2.max(terms.len().div_ceil(2));
    // (coverage, unit, values) of each stating section's best unit.
    let mut best: Vec<(usize, StatedAnswer, std::collections::BTreeSet<String>)> = Vec::new();
    for &(i, score) in hits {
        let hit = &entry.chunks[i];
        let mut parts: Vec<&crate::spec::Chunk> = entry
            .chunks
            .iter()
            .filter(|c| c.path == hit.path && c.key == hit.key)
            .collect();
        parts.sort_by_key(|c| (c.line_start, c.line_end));
        let mut top: Option<(usize, StatedAnswer, std::collections::BTreeSet<String>)> = None;
        for c in parts {
            // A `§ path > key` breadcrumb heads some chunks: it is not a line
            // of the file, and its path and key words state nothing.
            let crumb = usize::from(c.text.starts_with("§ "));
            for (n, line) in c.text.lines().enumerate().skip(crumb) {
                for unit in line.split(". ") {
                    let unit = unit.trim().trim_start_matches(['-', '*', ' ']).trim();
                    let cover = stated_words(unit).intersection(&terms).count();
                    let values = stated_values(unit);
                    if cover < need || values.is_empty() {
                        continue;
                    }
                    if top.as_ref().is_none_or(|(k, _, _)| cover > *k) {
                        let text = unit.to_string();
                        let line = c.line_start + n - crumb;
                        top = Some((
                            cover,
                            StatedAnswer {
                                idx: i,
                                score,
                                line,
                                text,
                            },
                            values,
                        ));
                    }
                }
            }
        }
        best.extend(top);
    }
    // Every stating section must agree: one disagreeing statement, however
    // weakly worded, keeps the answer `ambiguous:`.
    let mut at = best;
    if at.is_empty() {
        return None;
    }
    let shared = at.iter().skip(1).fold(at[0].2.clone(), |acc, (_, _, v)| {
        acc.intersection(v).cloned().collect()
    });
    if shared.is_empty() {
        return None;
    }
    Some(at.remove(0).1)
}

/// The canonical source a pointer section names ("Canonical details:
/// `methodology/x.yaml`"), if it names one.
fn canonical_named(text: &str) -> Option<String> {
    text.lines()
        .filter(|l| l.to_ascii_lowercase().contains("canonical"))
        .find_map(|l| {
            l.split('`')
                .nth(1)
                .filter(|s| s.contains('/') || s.contains('.'))
        })
        .map(str::to_string)
}

/// ORDER 2761-kb3f. The order a retrieve answer lists its hits in. The tiers
/// (`tiered_top_k`) decide WHICH chunks are returned; once any of them clears
/// the per-hit floor, the caller reads them above-floor first, by score
/// descending across tiers, then the below-floor ones, also by score. doris's
/// live replay (2026-12-10) listed four below-floor project hits before the
/// 0.657 cheatsheet hit, so an agent reading from the top met four unusable
/// results first. Below-floor hits are KEPT, after, marked `above_floor:
/// false`: retrieve never drops a scored excerpt (2685-ggf3), coverage and
/// relevance are read off the same set, and an agent judging excerpts itself
/// may still want the nearest chunks. When nothing clears the floor the tier
/// order is kept unchanged. Scores and floors are never touched.
#[cfg(test)]
pub(crate) fn above_floor_first(
    top: Vec<(usize, f32)>,
    min_score: f32,
) -> (Vec<(usize, f32)>, &'static str) {
    above_floor_first_weighted(top, min_score, |_| 1.0)
}

/// [`above_floor_first`] with a per-chunk ordering factor (2948-3spn source
/// authority): within each side of the floor, hits sort by score x factor.
/// The floor test and the carried scores stay raw. With every factor 1.0
/// this is exactly [`above_floor_first`] (the sort is stable).
pub(crate) fn above_floor_first_weighted(
    mut top: Vec<(usize, f32)>,
    min_score: f32,
    factor: impl Fn(usize) -> f32,
) -> (Vec<(usize, f32)>, &'static str) {
    if !top.iter().any(|(_, s)| *s >= min_score) {
        return (top, "tier");
    }
    top.sort_by(|a, b| {
        (b.1 >= min_score).cmp(&(a.1 >= min_score)).then(
            (b.1 * factor(b.0))
                .partial_cmp(&(a.1 * factor(a.0)))
                .unwrap_or(std::cmp::Ordering::Equal),
        )
    });
    (top, "above_floor_first_by_score")
}

// ── ORDER 2948-3spn: source authority and near-duplicate collapse ──────────
//
// yoga's e2e run (#2549, 2026-12-18) asked "which branch does Linux
// checkpoint to" and got the same "Platform Branch Coordination" section
// from AGENTS.md, CODEX.md and GEMINI.md: three root agent-instruction files
// that declare themselves non-authoritative pointers to methodology.yaml.
// The local model read three agreeing copies as ambiguity and never
// answered. Two retrieval-side fixes, both deterministic:
//
// 1. AUTHORITY. Each chunk's path maps to a tier with an ORDERING factor:
//    canonical (methodology/, openspec/specs/) 1.06, curated (cheatsheets,
//    plan) 1.03, code and everything else 1.00, pointer (root agent files)
//    0.94. The factor multiplies the score ONLY to order hits; the reported
//    `score`, the floors and coverage all keep the raw score, so their
//    calibration is unchanged. Why these values: canonical over pointer is
//    1.06/0.94 = 1.128, i.e. at a typical on-topic score of 0.65 a pointer
//    hit must lead by ~0.08 to stay ahead. That is 4x EXACT_AMBIGUITY_MARGIN
//    (0.02, "the same relevance"), so a near-tie always goes to the
//    authoritative source, yet well under the ~0.15-0.25 spread between an
//    on-topic and an off-topic hit in the qwen3/nomic calibrations, so a
//    pointer that is clearly the better match still wins. Adjacent tiers
//    differ by ~3%, a tie-break more than a re-rank.
// 2. COLLAPSE. Hits from different files whose normalized text (lowercase
//    alphanumeric word sets) has Jaccard >= NEAR_DUPLICATE_JACCARD collapse
//    to one result: the highest-authority member (then highest score, then
//    path) represents the group and the others are listed in `also_in`.

/// Ordering factor for a canonical source (methodology/, openspec/specs/).
pub const AUTHORITY_CANONICAL: f32 = 1.06;
/// Ordering factor for curated knowledge (cheatsheets, plan).
pub const AUTHORITY_CURATED: f32 = 1.03;
/// Ordering factor for code and every other path.
pub const AUTHORITY_CODE: f32 = 1.00;
/// Ordering factor for root agent-instruction pointer files.
pub const AUTHORITY_POINTER: f32 = 0.94;
/// Word-set Jaccard at or above which two hits are one passage.
pub const NEAR_DUPLICATE_JACCARD: f32 = 0.9;

/// Root agent-instruction files: they declare themselves pointers.
const POINTER_FILES: &[&str] = &[
    ".clinerules",
    ".cursorrules",
    ".windsurfrules",
    "agent.md",
    "agents.md",
    "claude.md",
    "codex.md",
    "copilot.md",
    "cursor.md",
    "gemini.md",
    "opencode.md",
];

/// The authority tier and ordering factor of a chunk's source.
pub fn source_authority(path: &str, kind: &str) -> (&'static str, f32) {
    let p = path.trim_start_matches("./");
    let root_file = !p.contains('/');
    if (root_file && POINTER_FILES.contains(&p.to_ascii_lowercase().as_str()))
        || p == ".github/copilot-instructions.md"
    {
        return ("pointer", AUTHORITY_POINTER);
    }
    if p == "methodology.yaml" || p.starts_with("methodology/") || p.starts_with("openspec/specs/")
    {
        return ("canonical", AUTHORITY_CANONICAL);
    }
    if kind == "cheatsheet"
        || p.starts_with("cheatsheets/")
        || p.starts_with("docs/cheatsheets/")
        || p == "plan.yaml"
        || p.starts_with("plan/")
    {
        return ("curated", AUTHORITY_CURATED);
    }
    ("code", AUTHORITY_CODE)
}

fn word_set(text: &str) -> std::collections::BTreeSet<String> {
    text.split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
        .collect()
}

fn near_duplicate(
    a: &std::collections::BTreeSet<String>,
    b: &std::collections::BTreeSet<String>,
) -> bool {
    if a.is_empty() || b.is_empty() {
        return false;
    }
    let inter = a.intersection(b).count() as f32;
    let union = (a.len() + b.len()) as f32 - inter;
    inter / union >= NEAR_DUPLICATE_JACCARD
}

/// Representative chunk index -> the chunk indices it absorbed.
pub type AlsoIn = std::collections::BTreeMap<usize, Vec<usize>>;

/// Collapse near-duplicate hits (2948-3spn). Returns the surviving hits in
/// their input order, each group represented by its most authoritative
/// member, and for each representative the chunk indices it absorbed, in
/// path order. A hit with no duplicate is untouched.
pub fn collapse_near_duplicates(
    entry: &SpecIndexEntry,
    top: &[(usize, f32)],
) -> (Vec<(usize, f32)>, AlsoIn) {
    let sets: Vec<_> = top
        .iter()
        .map(|(i, _)| word_set(&entry.chunks[*i].text))
        .collect();
    let mut groups: Vec<Vec<usize>> = Vec::new();
    for (pos, (idx, _)) in top.iter().enumerate() {
        let path = &entry.chunks[*idx].path;
        let home = groups.iter_mut().find(|g| {
            g.iter().all(|&o| entry.chunks[top[o].0].path != *path)
                && near_duplicate(&sets[g[0]], &sets[pos])
        });
        match home {
            Some(g) => g.push(pos),
            None => groups.push(vec![pos]),
        }
    }
    let mut out = Vec::with_capacity(groups.len());
    let mut also = std::collections::BTreeMap::new();
    for g in groups {
        let key = |&pos: &usize| {
            let c = &entry.chunks[top[pos].0];
            (
                source_authority(&c.path, &c.kind).1,
                top[pos].1,
                c.path.clone(),
            )
        };
        let rep = *g
            .iter()
            .max_by(|a, b| {
                let (fa, sa, pa) = key(a);
                let (fb, sb, pb) = key(b);
                fa.total_cmp(&fb).then(sa.total_cmp(&sb)).then(pb.cmp(&pa))
            })
            .expect("a group is never empty");
        out.push(top[rep]);
        if g.len() > 1 {
            let mut others: Vec<usize> =
                g.iter().filter(|&&p| p != rep).map(|&p| top[p].0).collect();
            others.sort_by(|a, b| entry.chunks[*a].path.cmp(&entry.chunks[*b].path));
            also.insert(top[rep].0, others);
        }
    }
    (out, also)
}

/// ORDER 2693-masq. The retrieve envelope's one-word verdict for the caller,
/// with why and remedy when nothing is relevant. Retrieve still returns every
/// scored excerpt (2685-ggf3); this says whether to TRUST them. doris's live
/// case: an off-topic hit at 0.46 was marked above_floor and the agent had to
/// discover by hand that it answered nothing.
fn retrieve_relevance(
    decision: &spec::FloorDecision,
    embed_model: &str,
    thresholds: &spec::RefusalThresholds,
    source: &spec::FloorSource,
) -> serde_json::Value {
    match decision {
        spec::FloorDecision::Keep(_) => serde_json::json!({ "verdict": "relevant" }),
        spec::FloorDecision::OutOfCoverage { best, rule } => serde_json::json!({
            "verdict": "no_relevant_hit",
            "why": format!(
                "no excerpt is relevant enough to trust: best score {best:.2} is under {embed_model}'s refusal floor {:.2} ({}; rule {}), so the excerpts are the nearest chunks, not answers",
                thresholds.refusal,
                source.label(),
                rule.as_str()
            ),
            "remedy": "do not cite these excerpts; fall back deliberately to search_code/grep_code and read the files, or ask again in the project's own terms (TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR overrides the floor)",
        }),
    }
}

// ── ORDER 2685-jvp6 (B3, ids half): excerpt ids bound to the source commit ──
//
// A retrieve result's lines are true only at the commit the index was built
// from. An id that a caller holds and expands later must therefore carry
// that commit, and expansion must REFUSE when the index has moved on rather
// than hand back whatever now sits at those line numbers (shifted lines are
// a well-formed wrong answer). Shape: `x1:<commit>:<start>-<end>:<path>`,
// the path last so a ':' inside it cannot break parsing.

/// The id of `chunk` as served from an index at `commit`.
pub fn excerpt_id(commit: &str, chunk: &crate::spec::Chunk) -> String {
    format!(
        "x1:{commit}:{}-{}:{}",
        chunk.line_start, chunk.line_end, chunk.path
    )
}

/// A parsed excerpt id: (commit, line_start, line_end, path).
pub fn parse_excerpt_id(id: &str) -> Option<(String, usize, usize, String)> {
    let rest = id.strip_prefix("x1:")?;
    let (commit, rest) = rest.split_once(':')?;
    let (range, path) = rest.split_once(':')?;
    let (a, b) = range.split_once('-')?;
    let (a, b) = (a.parse().ok()?, b.parse().ok()?);
    if commit.is_empty() || path.is_empty() || a == 0 || b < a {
        return None;
    }
    Some((commit.to_string(), a, b, path.to_string()))
}

/// Expand an excerpt id to its full chunk text, from `entry` only.
/// Typed answers, never other lines:
///   `retrieved`              the chunk, with its full text
///   `unsupported: stale: …`  the id names another commit than the index's
///   `unsupported: unbound: …` the index records no commit, so no id can be
///                            proved current
///   `unsupported: …`         malformed id, or no chunk at those lines
pub fn expand_excerpt(entry: &SpecIndexEntry, id: &str) -> serde_json::Value {
    let freshness = entry.freshness();
    let now = freshness.source_commit().to_string();
    let refuse = |answer: String, stale: bool| {
        serde_json::json!({
            "confidence": "unsupported",
            "answer": format!("unsupported: {answer}"),
            "id": id,
            "stale": stale,
            "rag_source_commit": now,
        })
    };
    let Some((commit, a, b, path)) = parse_excerpt_id(id) else {
        return refuse(
            "malformed excerpt id — expected x1:<commit>:<start>-<end>:<path>".to_string(),
            false,
        );
    };
    if now == "unknown" {
        return refuse(
            format!(
                "unbound: the index at {} records no source commit, so no excerpt id can be proved current — rebuild the index",
                entry.dir.display()
            ),
            false,
        );
    }
    if commit != now {
        return refuse(
            format!(
                "stale: this id is bound to {commit} but the index now serves {now}; lines may have shifted, so it is not expanded — retrieve again for a current id"
            ),
            true,
        );
    }
    match entry
        .chunks
        .iter()
        .find(|c| c.path == path && c.line_start == a && c.line_end == b)
    {
        Some(c) => serde_json::json!({
            "confidence": "retrieved",
            "id": id,
            "path": c.path,
            "line_start": c.line_start,
            "line_end": c.line_end,
            "key": c.key,
            "kind": c.kind,
            "text": c.text,
            "rag_source_commit": now,
        }),
        None => refuse(
            format!("no chunk at {path}:{a}-{b} in the index at {now}"),
            false,
        ),
    }
}

#[cfg(test)]
mod tests {

    // ── ORDER 927-2q4w: the synthesis budget policy ──────────────────────

    /// THE NO-REGRESSION GUARANTEE, and it is the reason this was safe to land.
    /// With no override every tier gets exactly what it got before, so a
    /// CPU-floor host — measured at 927/2231/2885 ms against a 3000 ms quick
    /// budget — is byte-identical after this change.
    #[test]
    fn without_an_override_every_tier_budget_is_unchanged() {
        for tier in [
            crate::lua_runtime::LatencyTier::Immediate,
            crate::lua_runtime::LatencyTier::Quick,
            crate::lua_runtime::LatencyTier::Fine,
            crate::lua_runtime::LatencyTier::NonUsable,
        ] {
            assert_eq!(
                resolve_synth_budget_ms(tier.budget_ms(), None),
                tier.budget_ms(),
                "tier {tier:?} must be untouched without an explicit override"
            );
        }
    }

    /// The darwin case the packet was filed from: a 7b model taking 10-24 s
    /// against a 3000 ms quick budget. The operator opts in and gets it.
    #[test]
    fn an_explicit_override_replaces_the_tier_budget() {
        assert_eq!(resolve_synth_budget_ms(3_000, Some(30_000)), 30_000);
        // Also downward: a host that wants to be snappier than the tier.
        assert_eq!(resolve_synth_budget_ms(12_000, Some(1_500)), 1_500);
    }

    /// A budget is a promise that the wait ENDS. An operator who sets ten
    /// minutes has configured a hang, not patience.
    #[test]
    fn an_override_is_clamped_to_the_ceiling() {
        assert_eq!(
            resolve_synth_budget_ms(3_000, Some(600_000)),
            SYNTH_BUDGET_CEILING_MS
        );
        // The ceiling itself is allowed — clamping must not be off by one.
        assert_eq!(
            resolve_synth_budget_ms(3_000, Some(SYNTH_BUDGET_CEILING_MS)),
            SYNTH_BUDGET_CEILING_MS
        );
    }

    /// Zero and garbage are NOT an override. A zero budget would time out
    /// every synthesis instantly and report it as a slow model, which is the
    /// misattribution this packet family exists to remove.
    #[test]
    fn a_zero_override_is_dropped_upstream_not_clamped_here() {
        // WHERE THE ZERO GUARD LIVES, asserted so a refactor cannot move it
        // silently. A zero budget times out every synthesis instantly and the
        // pipeline reports it as a model slower than its budget — the exact
        // misattribution this packet family exists to remove.
        //
        // resolve_synth_budget_ms is a PURE clamp and does not second-guess its
        // input: given Some(0) it returns 0. The guard is in
        // synth_budget_override_ms, which drops a non-positive or unparseable
        // value so None reaches the policy. Both halves are asserted because
        // the safety property is the COMPOSITION — a reader checking one half
        // would conclude the wrong thing about the other.
        assert_eq!(
            resolve_synth_budget_ms(3_000, Some(0)),
            0,
            "the policy is a pure clamp — the zero guard belongs upstream"
        );
        assert!(
            resolve_synth_budget_ms(3_000, None) > 0,
            "and with that guard doing its job, the tier budget stands"
        );
    }
    use super::*;
    use crate::lua_runtime::LuaRuntime;
    use std::path::{Path, PathBuf};
    use std::sync::Arc;

    /// ORDER 1815-tei4: with a pack, every synthesis system prompt — any
    /// domain, any retrieved context — starts with the pack's exact bytes and
    /// the fixed separator; without one, the prompt is byte-for-byte the old
    /// domain prompt (fail-soft).
    #[test]
    fn synthesis_prompt_leads_with_the_context_pack_byte_identically() {
        let pack = "# Forge context (generated at forge launch)\n\nPACK-BODY ünïcode\n";
        let a = domain_synthesis_prompt(Some(pack), "cheatsheet", "=== a ===\nalpha\n");
        let b = domain_synthesis_prompt(Some(pack), "code", "=== b ===\nbeta\n");
        let c = domain_synthesis_prompt(Some(pack), "", "=== c ===\n");
        for p in [&a, &b, &c] {
            assert_eq!(&p.as_bytes()[..pack.len()], pack.as_bytes());
            assert!(p[pack.len()..].starts_with(crate::context_pack::PACK_SEPARATOR));
        }
        let lead = pack.len() + crate::context_pack::PACK_SEPARATOR.len();
        assert_eq!(&a.as_bytes()[..lead], &b.as_bytes()[..lead]);
        // The retrieved chunks come AFTER the pack.
        assert!(a.find("alpha").unwrap() > lead);

        let bare = domain_synthesis_prompt(None, "cheatsheet", "=== a ===\nalpha\n");
        assert_eq!(
            bare,
            domain_synthesis_body("cheatsheet", "=== a ===\nalpha\n")
        );
        assert!(bare.starts_with("You are the cheatsheet expert."));
        assert_eq!(
            domain_synthesis_prompt(Some("  \n"), "cheatsheet", "x"),
            domain_synthesis_body("cheatsheet", "x"),
            "a blank pack must not change the prompt"
        );
    }

    /// ORDER 2953-a6cq: every domain's synthesis prompt carries the
    /// operator-approved agreement sentence verbatim (2026-12-19).
    #[test]
    fn synthesis_prompt_reads_agreement_as_agreement() {
        const VERBATIM: &str = "When several excerpts, or one excerpt's `also_in` sources, say the same thing, that is agreement, not ambiguity: answer from them.";
        assert_eq!(AGREEMENT_NOT_AMBIGUITY, VERBATIM);
        for d in ["cheatsheet", "methodology", "code", "spec", ""] {
            assert!(
                domain_synthesis_body(d, "x").contains(VERBATIM),
                "domain {d:?}"
            );
            assert!(domain_synthesis_prompt(Some("PACK\n"), d, "x").contains(VERBATIM));
        }
    }

    /// ORDER 2778-rds6, R10 "the explainer is never asked to cite": no
    /// domain's prompt instructs citing or carries a key list. Red before
    /// 2778-rds6: every prompt ended "write 'Sources:' ... Section names: <keys>",
    /// and three domains said "Cite ...". This replaces the pin the old
    /// prompt tests held on that instruction.
    #[test]
    fn r10_the_explainer_prompt_never_asks_to_cite() {
        for d in ["cheatsheet", "methodology", "code", "spec", ""] {
            let p = domain_synthesis_prompt(Some("PACK\n"), d, "=== k (a.md) ===\nbody\n");
            let l = p.to_lowercase();
            for banned in ["cite", "sources:", "section names", "reference specific"] {
                assert!(
                    !l.contains(banned),
                    "{d}: prompt still says {banned:?}: {p}"
                );
            }
            assert!(
                p.ends_with("=== k (a.md) ===\nbody\n"),
                "excerpts are the last bytes"
            );
            assert!(p.contains(EXPLAINER_REFUSAL));
        }
    }

    /// ORDER 2778-224q (R13): two different questions over the SAME excerpt
    /// set — ranked in different score orders, as two questions do — share a
    /// byte-identical prompt prefix covering the pack, the static instruction
    /// AND every excerpt; only the question follows (2778-rds6 removed the
    /// per-query key echo that used to sit between them). The prompt as the server sees it is system then user.
    /// @trace order:2778-224q
    #[test]
    fn static_first_prompt_shares_prefix_through_the_excerpts() {
        let mk = |key: &str, path: &str, line: usize, score: f32| ScoredChunk {
            chunk: Chunk {
                line_start: line,
                line_end: line + 3,
                ..chunk(0, key, "spec", path)
            },
            score,
        };
        let q1 = vec![
            mk("Zeta", "openspec/specs/b/spec.md", 40, 0.9),
            mk("Alpha", "openspec/specs/a/spec.md", 10, 0.8),
            mk("Mid", "openspec/specs/a/spec.md", 90, 0.7),
        ];
        let q2 = vec![
            mk("Mid", "openspec/specs/a/spec.md", 90, 0.95),
            mk("Zeta", "openspec/specs/b/spec.md", 40, 0.6),
            mk("Alpha", "openspec/specs/a/spec.md", 10, 0.5),
        ];
        let pack = "# Forge context\n\nPACK-BODY\n";
        let b = synth_budget("qwen2.5:7b");
        let render = |scored: &[ScoredChunk], question: &str| {
            let (ctx, _keys) = budgeted_context(scored, 1500, b);
            let system = domain_synthesis_prompt(Some(pack), "spec", &ctx);
            (format!("{system}\n{question}"), ctx)
        };
        let (p1, ctx1) = render(&q1, "Which requirement covers alpha?");
        let (p2, _) = render(&q2, "How is mid ordered after zeta?");
        let static_len = pack.len()
            + crate::context_pack::PACK_SEPARATOR.len()
            + domain_synthesis_body("spec", "").find("\n\n").unwrap()
            + 2;
        let common = p1
            .bytes()
            .zip(p2.bytes())
            .take_while(|(a, b)| a == b)
            .count();
        assert!(
            common >= static_len + ctx1.len(),
            "shared prefix {common} < static {static_len} + excerpts {}",
            ctx1.len()
        );
        // the static part is exactly what an empty context renders
        assert_eq!(
            &p1[..static_len],
            &domain_synthesis_prompt(Some(pack), "spec", "")[..static_len]
        );
    }

    /// ORDER 2778-224q: the same excerpts retrieved in a different score order
    /// render identical excerpt bytes (and key order): deterministic by path,
    /// then line, never by score. Selection under the budget is still by score.
    /// @trace order:2778-224q
    #[test]
    fn excerpt_bytes_do_not_depend_on_score_order() {
        let mk = |key: &str, path: &str, line: usize, score: f32| ScoredChunk {
            chunk: Chunk {
                line_start: line,
                line_end: line + 1,
                ..chunk(0, key, "code", path)
            },
            score,
        };
        let a = vec![
            mk("c", "src/b.rs", 5, 0.9),
            mk("a", "src/a.rs", 50, 0.8),
            mk("b", "src/a.rs", 7, 0.7),
        ];
        let mut rev = a.clone();
        rev.reverse();
        let b = synth_budget("qwen2.5:7b");
        let (ctx_a, keys_a) = budgeted_context(&a, 1500, b);
        let (ctx_r, keys_r) = budgeted_context(&rev, 1500, b);
        assert_eq!(ctx_a, ctx_r);
        assert_eq!(keys_a, keys_r);
        assert_eq!(keys_a, vec!["b", "a", "c"]);
    }

    fn big_chunks(n: usize, chars: usize) -> Vec<ScoredChunk> {
        (0..n)
            .map(|i| ScoredChunk {
                chunk: Chunk {
                    text: "x".repeat(chars),
                    ..chunk(i, &format!("k{i}"), "spec", "openspec/specs/x/spec.md")
                },
                score: 0.9,
            })
            .collect()
    }

    /// ORDER 1818-uiar: the window and chunk cap are a function of the model
    /// size class, and an over-long chunk set is cut at the token budget with
    /// the pack kept first and intact. @trace order:1818-uiar
    #[test]
    fn synth_context_budget_by_model_size() {
        for small in ["qwen2.5:0.5b", "qwen2.5:3b", "llama3.2:1.5b", "", "mystery"] {
            let b = synth_budget(small);
            assert_eq!((b.num_ctx, b.max_chunks), (4096, 4), "{small}");
        }
        for big in ["qwen2.5:7b", "qwen2.5:14b", "qwen3-coder:30b", "llama3:8B"] {
            let b = synth_budget(big);
            assert_eq!((b.num_ctx, b.max_chunks), (8192, 8), "{big}");
            assert!(b.num_ctx >= 8192);
        }

        // Short chunks: the CHUNK cap binds (4 on 0.5b, 8 on 7b).
        let short = big_chunks(8, 200);
        assert_eq!(
            budgeted_context(&short, 1500, synth_budget("qwen2.5:0.5b"))
                .1
                .len(),
            4
        );
        assert_eq!(
            budgeted_context(&short, 1500, synth_budget("qwen2.5:7b"))
                .1
                .len(),
            8
        );

        // Long chunks: the TOKEN budget binds, below the chunk cap, and the
        // rendered context never exceeds window - max_tokens - fixed.
        let long = big_chunks(8, 3000);
        for model in ["qwen2.5:0.5b", "qwen2.5:14b"] {
            let b = synth_budget(model);
            let fixed = 1500usize;
            let (ctx, keys) = budgeted_context(&long, fixed, b);
            assert!(keys.len() < b.max_chunks, "{model}: token budget must bind");
            assert!(!keys.is_empty());
            assert!(
                est_tokens(&ctx) + fixed + SYNTH_MAX_TOKENS as usize <= b.num_ctx as usize,
                "{model}: {} tokens overflow the window",
                est_tokens(&ctx)
            );
            // highest-ranked chunks are the ones kept
            assert_eq!(keys[0], "k0");
        }

        // One chunk bigger than the whole budget is cut, not dropped.
        let huge = big_chunks(1, 60_000);
        let (ctx, keys) = budgeted_context(&huge, 1500, synth_budget("qwen2.5:0.5b"));
        assert_eq!(keys, vec!["k0".to_string()]);
        assert!(est_tokens(&ctx) + 1500 + SYNTH_MAX_TOKENS as usize <= 4096);

        // The pack stays first and byte-intact in the final prompt.
        let pack = "# Forge context\n\nPACK-BODY\n";
        let (ctx, _keys) = budgeted_context(&long, 1500, synth_budget("qwen2.5:0.5b"));
        let prompt = domain_synthesis_prompt(Some(pack), "", &ctx);
        assert_eq!(&prompt.as_bytes()[..pack.len()], pack.as_bytes());
    }

    /// The request body carries the model-appropriate `num_ctx`, on the
    /// native route (the OpenAI route cannot carry it). @trace order:1818-uiar
    #[test]
    fn synthesis_request_body_carries_num_ctx() {
        let b7 = synth_budget("qwen2.5:7b");
        let body = native_chat_body(
            "qwen2.5:7b",
            Some("sys"),
            "q",
            Some(SYNTH_MAX_TOKENS),
            b7.num_ctx,
        );
        assert_eq!(body["options"]["num_ctx"], 8192);
        assert_eq!(body["options"]["num_predict"], 320);
        assert_eq!(body["stream"], false);
        let b05 = synth_budget("qwen2.5:0.5b");
        let body = native_chat_body("qwen2.5:0.5b", None, "q", None, b05.num_ctx);
        assert_eq!(body["options"]["num_ctx"], 4096);
    }

    /// chat_completion_ctx posts to the host's native `/api/chat` with the
    /// window, and falls back to `/v1/chat/completions` when that route is
    /// absent. @trace order:1818-uiar
    #[test]
    fn chat_completion_ctx_uses_native_route_then_falls_back() {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        let seen = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let seen2 = seen.clone();
        std::thread::spawn(move || {
            for s in listener.incoming() {
                let mut s = s.unwrap();
                let mut buf = vec![0u8; 65536];
                let n = s.read(&mut buf).unwrap_or(0);
                let head = String::from_utf8_lossy(&buf[..n]).to_string();
                seen2.lock().unwrap().push(head.clone());
                let (status, body) = if head.starts_with("POST /api/chat") {
                    ("404 Not Found", String::new())
                } else {
                    (
                        "200 OK",
                        r#"{"choices":[{"message":{"content":"fell back"}}]}"#.to_string(),
                    )
                };
                let _ = s.write_all(
                    format!(
                        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    )
                    .as_bytes(),
                );
            }
        });
        let base = format!("http://127.0.0.1:{port}/v1");
        let out = chat_completion_ctx(
            &base,
            "qwen2.5:7b",
            Some("s"),
            "q",
            Some(5),
            8192,
            Duration::from_secs(5),
        );
        assert_eq!(out.as_deref(), Some("fell back"));
        let seen = seen.lock().unwrap();
        assert!(seen[0].starts_with("POST /api/chat"));
        assert!(seen[0].contains("\"num_ctx\":8192"));
        assert!(seen[1].starts_with("POST /v1/chat/completions"));
        // 2778-zczq (FORGE-ROUTER-7): every Experts call is tagged lane=expert,
        // on the native and the /v1 shape alike.
        for head in seen.iter() {
            assert!(
                head.contains("\r\nX-Tillandsias-Lane: expert\r\n"),
                "untagged Experts call: {head}"
            );
        }
    }

    /// The generated pack, loaded the way run_grounded loads it, leads the prompt.
    #[test]
    fn a_written_pack_loaded_from_the_root_leads_the_prompt() {
        let t = tempfile::tempdir().unwrap();
        let out = t.path().join(crate::context_pack::PACK_FILE);
        crate::context_pack::write_pack(t.path(), &out).unwrap();
        let pack = crate::context_pack::load_pack_from(&out).expect("pack loads");
        let p = domain_synthesis_prompt(Some(&pack), "spec", "ctx");
        assert!(p.as_bytes().starts_with(&std::fs::read(&out).unwrap()));
        assert_eq!(
            crate::context_pack::load_pack_from(&t.path().join("absent.md")),
            None
        );
    }

    /// tellme's fallback seam prints the same separator literal.
    #[test]
    fn tellme_prints_the_same_pack_separator() {
        let tellme = include_str!("../../../images/default/cli/tellme");
        let sep = crate::context_pack::PACK_SEPARATOR.replace('\n', "\\n");
        assert!(
            tellme.contains(&format!("local PACK_SEPARATOR = \"{sep}\"")),
            "tellme_context_pack must append the separator {sep:?}"
        );
    }

    fn chunk(id: usize, key: &str, kind: &str, path: &str) -> Chunk {
        Chunk {
            id,
            path: path.to_string(),
            line_start: 1,
            line_end: 2,
            kind: kind.to_string(),
            key: key.to_string(),
            content_hash: "0".to_string(),
            text: format!("{key} body"),
        }
    }

    #[test]
    fn inference_config_default_is_complete() {
        let config = InferenceConfig::default();
        assert!(!config.synth_base.is_empty());
        assert!(config.synth_base.starts_with("http://"));
        assert!(!config.model.is_empty());
    }

    #[test]
    fn parse_base_handles_host_port_and_path() {
        assert_eq!(
            parse_base("http://inference:11434/v1"),
            Some(("inference".to_string(), 11434, "/v1".to_string()))
        );
        assert_eq!(
            parse_base("http://127.0.0.1:9"),
            Some(("127.0.0.1".to_string(), 9, String::new()))
        );
        assert_eq!(parse_base("https://x/v1"), None);
        assert_eq!(parse_base("http://"), None);
    }

    #[test]
    fn domain_indices_filters_by_kind_and_all_passes_everything() {
        let chunks = vec![
            chunk(0, "a", "spec", "openspec/specs/x/spec.md"),
            chunk(1, "b", "code", "crates/x/src/lib.rs"),
            chunk(2, "c", "spec", "openspec/specs/y/spec.md"),
            chunk(3, "d", "methodology", "methodology/x.yaml"),
        ];
        assert_eq!(domain_indices(&chunks, Some("spec")), vec![0, 2]);
        assert_eq!(domain_indices(&chunks, Some("code")), vec![1]);
        assert_eq!(
            domain_indices(&chunks, Some("cheatsheet")),
            Vec::<usize>::new()
        );
        assert_eq!(domain_indices(&chunks, None), vec![0, 1, 2, 3]);
        assert_eq!(domain_indices(&chunks, Some("all")), vec![0, 1, 2, 3]);
    }

    // ── run_grounded fixtures ───────────────────────────────────────────────

    /// This package's directory in the checkout that RUNS the test, read at
    /// runtime. Compile-time `env!("CARGO_MANIFEST_DIR")` names the checkout
    /// that COMPILED the binary, and with a shared CARGO_TARGET_DIR cargo
    /// reuses that binary from another worktree, because it does not track
    /// the env-dep it set itself (1590-j20f, 1605-42nh).
    fn manifest_dir() -> PathBuf {
        PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo test sets CARGO_MANIFEST_DIR"),
        )
    }

    fn crate_lua_dir() -> PathBuf {
        manifest_dir().join("lua")
    }

    fn shared_runtime(root: &Path) -> SharedLuaRuntime {
        let rt = LuaRuntime::new(&crate_lua_dir(), root).expect("lua runtime loads");
        Arc::new(tokio::sync::Mutex::new(rt))
    }

    fn fixture_root(tag: &str) -> PathBuf {
        let dir =
            crate::test_scratch::path(format!("tilland-grounded-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("fixture root");
        dir
    }

    fn entry_with(dir: &Path, chunks: Vec<Chunk>, commit: Option<&str>) -> SpecIndexEntry {
        std::fs::create_dir_all(dir).expect("entry dir");
        let mut chunk_lines = String::new();
        let mut vec_lines = String::new();
        for c in &chunks {
            chunk_lines.push_str(&serde_json::to_string(c).unwrap());
            chunk_lines.push('\n');
            vec_lines.push_str("[1.0,0.0]\n");
        }
        std::fs::write(dir.join("chunks.jsonl"), chunk_lines).unwrap();
        std::fs::write(dir.join("vectors.jsonl"), vec_lines).unwrap();
        if let Some(c) = commit {
            std::fs::write(dir.join(".commit"), format!("{c}\n")).unwrap();
        }
        std::fs::write(dir.join(".model"), "stub-embed\n").unwrap();
        SpecIndexEntry::load_dir(dir).expect("fixture entry loads")
    }

    /// A listener that answers POST /embeddings with a fixed vector and 404s
    /// everything else — retrieval runs for real, synthesis stays unreachable.
    fn embedding_stub(vector: &'static str) -> String {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            let body = format!("{{\"data\":[{{\"embedding\":{vector}}}]}}");
            for stream in listener.incoming() {
                let Ok(mut s) = stream else { continue };
                let mut buf = [0u8; 8192];
                let _ = s.read(&mut buf);
                let head = String::from_utf8_lossy(&buf);
                let resp = if head.contains("/embeddings") {
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    )
                } else {
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        .to_string()
                };
                let _ = s.write_all(resp.as_bytes());
            }
        });
        format!("http://127.0.0.1:{port}/v1")
    }

    /// A listener that counts CONNECTIONS and answers nothing useful — the
    /// probe that proves a refusal path made zero model requests.
    fn counting_listener() -> (String, Arc<std::sync::atomic::AtomicUsize>) {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        let count = Arc::new(AtomicUsize::new(0));
        let count2 = count.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                count2.fetch_add(1, Ordering::SeqCst);
                drop(stream);
            }
        });
        (format!("http://127.0.0.1:{port}/v1"), count)
    }

    /// ORDER 1415-89bs. Every .rs under this crate's src/ and tests/ that
    /// set_var's or remove_var's `var` by its literal name. Tests run as
    /// parallel threads of one process, so such a call races every sibling
    /// test whose code path reads `var`. The needle is assembled at runtime
    /// so this helper and its callers never match themselves.
    fn crate_sources_mutating(var: &str) -> Vec<String> {
        let root = manifest_dir();
        let mut hits = Vec::new();
        let mut stack = vec![root.join("src"), root.join("tests")];
        while let Some(dir) = stack.pop() {
            let Ok(rd) = std::fs::read_dir(&dir) else {
                continue;
            };
            for e in rd.flatten() {
                let p = e.path();
                if p.is_dir() {
                    stack.push(p);
                } else if p.extension().is_some_and(|x| x == "rs") {
                    let src = std::fs::read_to_string(&p).unwrap_or_default();
                    for verb in ["set_var", "remove_var"] {
                        if src.contains(&format!("{verb}(\"{var}\"")) {
                            hits.push(format!("{} {verb}", p.display()));
                        }
                    }
                }
            }
        }
        hits
    }

    #[test]
    fn no_test_mutates_the_synth_budget_env() {
        let hits = crate_sources_mutating(&format!("TILLANDSIAS_{}", "SYNTH_BUDGET_MS"));
        assert!(
            hits.is_empty(),
            "inject GroundedConfig::synth_budget_override_ms instead: {hits:?}"
        );
    }

    #[test]
    fn no_test_mutates_the_spec_index_dir_env() {
        let hits = crate_sources_mutating(&format!("TILLANDSIAS_{}", "SPEC_INDEX_DIR"));
        assert!(
            hits.is_empty(),
            "inject Harness::with_spec_index_dir instead: {hits:?}"
        );
    }

    // ── retrieve-only (hybrid lane Y2, order 2677-iicq) ─────────────────────

    /// The envelope a cloud agent reads: scored, cited excerpts plus the entry
    /// frame, and ZERO chat calls — the synth endpoint is a counting listener
    /// that must see no connection at all.
    #[test]
    fn retrieve_returns_scored_excerpts_and_makes_no_chat_call() {
        let root = fixture_root("retrieve-shape");
        let entry = entry_with(
            &root.join("entry"),
            vec![
                chunk(0, "alpha", "spec", "openspec/specs/a/spec.md"),
                chunk(1, "beta", "code", "crates/x/src/b.rs"),
            ],
            Some("abc1234"),
        );
        let (synth, chat_calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "where is alpha");
        assert_eq!(v["confidence"], "retrieved", "{v}");
        assert_eq!(v["rag_source_commit"], "abc1234", "{v}");
        let results = v["results"].as_array().expect("results array");
        assert_eq!(results.len(), 2, "{v}");
        for r in results {
            for k in [
                "path",
                "line_start",
                "line_end",
                "key",
                "kind",
                "score",
                "above_floor",
                "excerpt",
            ] {
                assert!(!r[k].is_null(), "result lacks {k}: {r}");
            }
        }
        assert!(results.iter().any(|r| r["excerpt"] == "alpha body"), "{v}");
        assert_eq!(
            chat_calls.load(std::sync::atomic::Ordering::SeqCst),
            0,
            "retrieve-only must never contact the synthesis endpoint"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    // ── ORDER 2692-afz3: project-first retrieval ─────────────────────────

    /// An index whose chunk i carries vectors[i], so a test can make the
    /// bundled cheatsheet the closer match on purpose.
    fn entry_with_vectors(dir: &Path, chunks: Vec<Chunk>, vectors: &[&str]) -> SpecIndexEntry {
        let _ = entry_with(dir, chunks, Some("c0ffee1"));
        std::fs::write(dir.join("vectors.jsonl"), vectors.join("\n") + "\n").unwrap();
        SpecIndexEntry::load_dir(dir).expect("fixture entry reloads")
    }

    /// doris's case (2692-afz3): the cheatsheet is the closer cosine (1.0 vs
    /// 0.30, both chunks name the words). The project tier is under the
    /// floor, so the cheatsheet is consulted and BOTH are returned (the
    /// README surfaces at all, which is what 2692-afz3 fixed). Since
    /// 2761-kb3f the above-floor cheatsheet hit is LISTED first and the
    /// below-floor README after it: an agent reading from the top must meet
    /// a usable hit first. A project tier that clears the floor still answers
    /// alone (a_covered_project_answers_alone).
    #[test]
    fn a_below_floor_project_hit_follows_an_above_floor_cheatsheet_and_coverage_is_per_domain() {
        let root = fixture_root("tier-under");
        let mut readme = chunk(0, "qr dialog", "project", "README.md");
        readme.text = "the qr dialog encodes the page url".to_string();
        let mut sheet = chunk(1, "jq", "cheatsheet", "cheatsheets/utils/jq.md");
        sheet.text = "jq encodes json; the qr dialog is not here".to_string();
        let entry = entry_with_vectors(
            &root.join("entry"),
            vec![readme, sheet],
            &["[0.3,0.954]", "[1.0,0.0]"],
        );
        let (synth, chat_calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "what does the qr dialog encode");
        let r = v["results"].as_array().expect("results");
        assert_eq!(r.len(), 2, "both tiers are returned: {v}");
        assert_eq!(
            r[0]["path"], "cheatsheets/utils/jq.md",
            "above floor first: {v}"
        );
        assert_eq!(r[0]["above_floor"], true, "{v}");
        assert_eq!(r[0]["tier"], "cheatsheet", "{v}");
        assert_eq!(r[1]["path"], "README.md", "{v}");
        assert_eq!(r[1]["above_floor"], false, "{v}");
        assert_eq!(r[1]["tier"], "project", "{v}");
        let cov = &v["coverage_by_domain"];
        assert_eq!(cov["tiered"], true, "{v}");
        assert_eq!(cov["project"]["above_refusal_floor"], false, "{v}");
        assert_eq!(cov["cheatsheet"]["consulted"], true, "{v}");
        assert_eq!(chat_calls.load(std::sync::atomic::Ordering::SeqCst), 0);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// A project tier that clears the floor answers alone: the cheatsheets
    /// are not consulted, however close they are.
    #[test]
    fn a_covered_project_answers_alone() {
        let root = fixture_root("tier-covered");
        let mut readme = chunk(0, "qr dialog", "project", "README.md");
        readme.text = "the qr dialog encodes the page url".to_string();
        let mut sheet = chunk(1, "jq", "cheatsheet", "cheatsheets/utils/jq.md");
        sheet.text = "the qr dialog encodes the page url".to_string();
        let entry = entry_with_vectors(
            &root.join("entry"),
            vec![readme, sheet],
            &["[0.95,0.312]", "[1.0,0.0]"],
        );
        let (synth, _) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "the qr dialog encodes the page url");
        let r = v["results"].as_array().expect("results");
        assert_eq!(r.len(), 1, "project only: {v}");
        assert_eq!(r[0]["path"], "README.md", "{v}");
        assert_eq!(
            v["coverage_by_domain"]["project"]["above_refusal_floor"], true,
            "{v}"
        );
        assert_eq!(
            v["coverage_by_domain"]["cheatsheet"]["consulted"], false,
            "{v}"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    // ── ORDER 2886-v3eh: targeted queries (mode=exact) ───────────────────

    fn sec(id: usize, key: &str, path: &str, a: usize, b: usize, text: &str) -> Chunk {
        let mut c = chunk(id, key, "spec", path);
        c.line_start = a;
        c.line_end = b;
        c.text = text.to_string();
        c
    }

    /// The live trial's shape: a clear winner (0.77 vs 0.72) is ONE answer.
    #[test]
    fn exact_picks_one_clear_winner() {
        let root = fixture_root("exact-one");
        let e = entry_with(
            &root.join("entry"),
            vec![
                sec(0, "queue_rules", "methodology/a.yaml", 1, 9, "a"),
                sec(1, "land", "scripts/land.sh", 1, 9, "b"),
            ],
            Some("c0ffee1"),
        );
        assert_eq!(
            exact_pick(&e, &[(1, 0.72), (0, 0.77)], 0.5),
            ExactPick::One(0, 0.77)
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Sections within the margin are ambiguous, and never more than 3 are
    /// named, however many are close.
    #[test]
    fn exact_close_sections_are_ambiguous_with_at_most_three_names() {
        let root = fixture_root("exact-amb");
        let e = entry_with(
            &root.join("entry"),
            (0..4)
                .map(|i| sec(i, &format!("k{i}"), &format!("f{i}.md"), 1, 2, "t"))
                .collect(),
            Some("c0ffee1"),
        );
        match exact_pick(&e, &[(0, 0.77), (1, 0.765), (2, 0.76), (3, 0.755)], 0.5) {
            ExactPick::Ambiguous(h) => {
                assert_eq!(h.iter().map(|(i, _)| *i).collect::<Vec<_>>(), vec![0, 1, 2]);
            }
            other => panic!("expected ambiguous, got {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Two chunks of ONE section are one candidate, not an ambiguity; a
    /// below-floor hit never counts; nothing above the floor is NoHit.
    #[test]
    fn exact_collapses_one_section_and_ignores_below_floor() {
        let root = fixture_root("exact-collapse");
        let e = entry_with(
            &root.join("entry"),
            vec![
                sec(0, "rules", "m.yaml", 1, 10, "a"),
                sec(1, "rules", "m.yaml", 11, 20, "b"),
                sec(2, "other", "x.md", 1, 2, "c"),
            ],
            Some("c0ffee1"),
        );
        assert_eq!(
            exact_pick(&e, &[(1, 0.765), (0, 0.77), (2, 0.49)], 0.5),
            ExactPick::One(0, 0.77)
        );
        assert_eq!(exact_pick(&e, &[(2, 0.49)], 0.5), ExactPick::NoHit);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// expand=section merges every chunk of the hit's section in line order
    /// (an overlapping chunk is not repeated); expand=chunk is the hit alone.
    #[test]
    fn exact_text_expands_to_the_whole_section_or_the_chunk() {
        let root = fixture_root("exact-text");
        let e = entry_with(
            &root.join("entry"),
            vec![
                sec(0, "rules", "m.yaml", 11, 20, "second half"),
                sec(1, "rules", "m.yaml", 1, 10, "first half"),
                sec(2, "rules", "m.yaml", 5, 9, "overlap"),
                sec(3, "other", "m.yaml", 21, 30, "not mine"),
            ],
            Some("c0ffee1"),
        );
        let (t, a, b, cut) = exact_text(&e, 0, RetrieveExpand::Section);
        assert_eq!(
            (t.as_str(), a, b, cut),
            ("first half\nsecond half", 1, 20, false)
        );
        let (t, a, b, _) = exact_text(&e, 0, RetrieveExpand::Chunk);
        assert_eq!((t.as_str(), a, b), ("second half", 11, 20));
        let _ = std::fs::remove_dir_all(&root);
    }

    /// End to end: mode=exact answers ONE result whose text is uncut (longer
    /// than a survey excerpt may be), names it, and makes no chat call;
    /// survey max_results caps the list.
    #[test]
    fn exact_mode_answers_one_full_section_and_survey_honours_max_results() {
        let root = fixture_root("exact-e2e");
        let long = "x".repeat(RETRIEVE_EXCERPT_PER_HIT * 2);
        let entry = entry_with_vectors(
            &root.join("entry"),
            vec![
                sec(
                    0,
                    "queue_rules",
                    "methodology/distributed-work.yaml",
                    1,
                    40,
                    &long,
                ),
                sec(1, "unrelated", "README.md", 1, 5, "unrelated text"),
            ],
            &["[1.0,0.0]", "[0.0,1.0]"],
        );
        let (synth, chat_calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let exact = RetrieveOptions::parse(Some("exact"), None, None).unwrap();
        let v = run_retrieve_with(&entry, &cfg, "queue rules", &exact);
        assert_eq!(v["confidence"], "retrieved", "{v}");
        assert_eq!(v["mode"], "exact", "{v}");
        assert_eq!(v["results"].as_array().map(Vec::len), Some(1), "{v}");
        assert_eq!(
            v["result"]["name"], "methodology/distributed-work.yaml#queue_rules",
            "{v}"
        );
        assert_eq!(
            v["result"]["text"].as_str().map(str::len),
            Some(long.len()),
            "uncut: {v}"
        );
        let survey = RetrieveOptions::parse(None, Some("1"), None).unwrap();
        let s = run_retrieve_with(&entry, &cfg, "queue rules", &survey);
        assert_eq!(s["results"].as_array().map(Vec::len), Some(1), "{s}");
        assert_eq!(chat_calls.load(std::sync::atomic::Ordering::SeqCst), 0);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn retrieve_options_refuse_unknown_values() {
        assert!(RetrieveOptions::parse(Some("fuzzy"), None, None).is_err());
        assert!(RetrieveOptions::parse(None, Some("0"), None).is_err());
        assert!(RetrieveOptions::parse(None, Some("99"), None).is_err());
        assert!(RetrieveOptions::parse(None, None, Some("file")).is_err());
        assert_eq!(
            RetrieveOptions::parse(None, None, None).unwrap(),
            RetrieveOptions::default()
        );
    }

    // ── ORDER 2685-jvp6: excerpt ids bound to the source commit ──────────

    /// Every retrieve result carries an id that encodes the index's commit,
    /// and that id expands back to the same chunk at that commit.
    #[test]
    fn retrieve_ids_encode_the_commit_and_expand_at_it() {
        let root = fixture_root("ids-bound");
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "alpha", "spec", "openspec/specs/a/spec.md")],
            Some("c0ffee1"),
        );
        let (synth, _) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "alpha");
        let id = v["results"][0]["id"]
            .as_str()
            .expect("result id")
            .to_string();
        assert_eq!(id, "x1:c0ffee1:1-2:openspec/specs/a/spec.md", "{v}");
        let e = expand_excerpt(&entry, &id);
        assert_eq!(e["confidence"], "retrieved", "{e}");
        assert_eq!(e["text"], "alpha body", "{e}");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// The case the ids exist for: the index moved to a new commit, and the
    /// SAME path and lines now hold different text. Expanding the old id is
    /// a typed stale refusal; the new text is never returned under it.
    #[test]
    fn an_id_from_another_commit_is_refused_stale_never_other_lines() {
        let root = fixture_root("ids-stale");
        let mut moved = chunk(0, "alpha", "spec", "openspec/specs/a/spec.md");
        moved.text = "SHIFTED text now at these lines".to_string();
        let entry = entry_with(&root.join("entry"), vec![moved], Some("beef002"));
        let e = expand_excerpt(&entry, "x1:c0ffee1:1-2:openspec/specs/a/spec.md");
        assert_eq!(e["confidence"], "unsupported", "{e}");
        assert_eq!(e["stale"], true, "{e}");
        assert!(
            e["answer"]
                .as_str()
                .unwrap_or("")
                .starts_with("unsupported: stale: "),
            "{e}"
        );
        assert!(
            !e.to_string().contains("SHIFTED"),
            "stale must not leak the new lines: {e}"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// A frameless index (no .commit) cannot prove any id current; malformed
    /// ids and ids naming no chunk are typed refusals too.
    #[test]
    fn unbound_malformed_and_missing_ids_are_typed_refusals() {
        let root = fixture_root("ids-unbound");
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "alpha", "spec", "openspec/specs/a/spec.md")],
            None,
        );
        let e = expand_excerpt(&entry, "x1:unknown:1-2:openspec/specs/a/spec.md");
        assert!(
            e["answer"]
                .as_str()
                .unwrap_or("")
                .starts_with("unsupported: unbound: "),
            "{e}"
        );
        let bound = entry_with(
            &root.join("bound"),
            vec![chunk(0, "alpha", "spec", "openspec/specs/a/spec.md")],
            Some("c0ffee1"),
        );
        for bad in [
            "",
            "x1:c0ffee1",
            "x1:c0ffee1:2-1:p",
            "x2:c0ffee1:1-2:p",
            "x1:c0ffee1:0-2:p",
        ] {
            let e = expand_excerpt(&bound, bad);
            assert!(
                e["answer"]
                    .as_str()
                    .unwrap_or("")
                    .starts_with("unsupported: malformed"),
                "{bad}: {e}"
            );
        }
        let e = expand_excerpt(&bound, "x1:c0ffee1:5-9:openspec/specs/a/spec.md");
        assert!(
            e["answer"]
                .as_str()
                .unwrap_or("")
                .starts_with("unsupported: no chunk"),
            "{e}"
        );
        assert_eq!(e["stale"], false, "{e}");
        // a ':' inside the path survives the round trip
        assert_eq!(
            parse_excerpt_id("x1:abc:3-4:dir/a:b.md"),
            Some(("abc".to_string(), 3, 4, "dir/a:b.md".to_string()))
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// 2685-ggf3: retrieve NEVER refuses on the floor. Under it the answer is
    /// still `retrieved` with every scored excerpt, and the floor's verdict is
    /// reported in `coverage` (which floor, from where), because the floor is
    /// weak for some embedders and a caller reading excerpts can judge.
    #[test]
    fn retrieve_under_the_floor_still_retrieves_and_reports_coverage() {
        let root = fixture_root("retrieve-floor");
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "alpha", "spec", "openspec/specs/a/spec.md")],
            None,
        );
        let (synth, chat_calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[0.1,0.995]")), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "how do I bake a sourdough loaf");
        assert_eq!(v["confidence"], "retrieved", "{v}");
        assert!(v["answer"].is_null(), "no refusal text on a retrieve: {v}");
        let results = v["results"].as_array().expect("results array");
        assert!(!results.is_empty(), "every scored excerpt is returned: {v}");
        assert!(results[0]["score"].as_f64().unwrap_or(1.0) < 0.5, "{v}");
        assert_eq!(results[0]["above_floor"], false, "{v}");
        let cov = &v["coverage"];
        assert_eq!(cov["above_refusal_floor"], false, "{v}");
        assert!(cov["rule"].is_string(), "{v}");
        assert!(cov["refusal_floor"].as_f64().is_some(), "{v}");
        assert!(cov["floor_source"].is_string(), "{v}");
        assert_eq!(chat_calls.load(std::sync::atomic::Ordering::SeqCst), 0);
        let _ = std::fs::remove_dir_all(&root);
    }

    // ── ORDER 2693-masq: Qwen3-Embedding query instruction + floor ──────────

    /// An /embeddings listener that answers `vector` and records every
    /// request body, so a test can see exactly what text was embedded.
    fn recording_embedding_stub(
        vector: &'static str,
    ) -> (String, Arc<std::sync::Mutex<Vec<String>>>) {
        use std::io::{Read, Write};
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = seen.clone();
        let listener = std::net::TcpListener::bind("localhost:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            let body = format!("{{\"data\":[{{\"embedding\":{vector}}}]}}");
            for stream in listener.incoming() {
                let Ok(mut s) = stream else { continue };
                let mut buf = [0u8; 16384];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                if let Some((_, b)) = req.split_once("\r\n\r\n") {
                    log.lock().unwrap().push(b.to_string());
                }
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = s.write_all(resp.as_bytes());
            }
        });
        (format!("http://localhost:{port}/v1"), seen)
    }

    /// A one-chunk entry recorded as embedded by Qwen3-Embedding, whose chunk
    /// sits at cosine `cos` from the stub's query vector [1,0].
    fn qwen3_entry(dir: &Path, path: &str, text: &str, vector: &str) -> SpecIndexEntry {
        let mut c = chunk(0, "k", "spec", path);
        c.text = text.to_string();
        let _ = entry_with_vectors(dir, vec![c], &[vector]);
        std::fs::write(dir.join(".model"), "Qwen3-Embedding-0.6B-GGUF\n").unwrap();
        SpecIndexEntry::load_dir(dir).expect("qwen3 entry reloads")
    }

    /// doris's live case (2026-12-10, tlatoani.net): a ComfyUI-studio
    /// question whose top hit was openspec/specs/link-page/spec.md at 0.46,
    /// reported above_floor under the 0.45 per-hit floor, so the agent could
    /// not tell it was off-topic. Now the hit is not above_floor, and the
    /// answer says no relevant hit, why, and what to do instead.
    #[test]
    fn retrieve_refuses_the_live_off_topic_qwen3_hit_with_why_and_remedy() {
        let root = fixture_root("qwen3-live-offtopic");
        let entry = qwen3_entry(
            &root.join("entry"),
            "openspec/specs/link-page/spec.md",
            "the link page lists entries rendered from links.json",
            "[0.46,0.8879]",
        );
        let (embed, seen) = recording_embedding_stub("[1.0,0.0]");
        let (synth, chat_calls) = counting_listener();
        let cfg = cfg_with(Some(embed), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "how is the ComfyUI studio set up");
        let results = v["results"].as_array().expect("results array");
        assert_eq!(
            results[0]["path"], "openspec/specs/link-page/spec.md",
            "{v}"
        );
        let score = results[0]["score"].as_f64().unwrap();
        assert!((score - 0.46).abs() < 0.01, "{v}");
        assert_eq!(results[0]["above_floor"], false, "{v}");
        assert_eq!(v["coverage"]["above_refusal_floor"], false, "{v}");
        assert_eq!(
            v["coverage"]["floor_source"], "table:qwen3-embedding-0.6b",
            "{v}"
        );
        let rel = &v["relevance"];
        assert_eq!(rel["verdict"], "no_relevant_hit", "{v}");
        assert!(
            rel["why"].as_str().is_some_and(|s| s.contains("0.46")),
            "{v}"
        );
        assert!(rel["remedy"].as_str().is_some_and(|s| !s.is_empty()), "{v}");
        // the query carried the Qwen3 instruction, chosen by the index's
        // .model (cfg names a stub embedder), and nothing else was embedded
        let bodies = seen.lock().unwrap().clone();
        assert_eq!(bodies.len(), 1, "{bodies:?}");
        let sent: serde_json::Value = serde_json::from_str(&bodies[0]).expect("json body");
        assert_eq!(sent["model"], "Qwen3-Embedding-0.6B-GGUF", "{sent}");
        let input = sent["input"].as_str().unwrap_or_default();
        assert!(
            input.starts_with(crate::spec_index::QWEN3_EMBED_QUERY_PREFIX)
                && input.ends_with("how is the ComfyUI studio set up"),
            "{input:?}"
        );
        assert_eq!(chat_calls.load(std::sync::atomic::Ordering::SeqCst), 0);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Recall arm: doris's on-topic link-page answer (0.589, row 2693-masq)
    /// clears the recalibrated Qwen3 floor, which the unmeasured 0.62
    /// default refused.
    #[test]
    fn retrieve_keeps_an_on_topic_qwen3_hit_above_the_new_floor() {
        let root = fixture_root("qwen3-on-topic");
        let entry = qwen3_entry(
            &root.join("entry"),
            "docs/links.md",
            "add a link to the page: each entry in links.json needs a label and an href",
            "[0.589,0.8081]",
        );
        let (embed, _seen) = recording_embedding_stub("[1.0,0.0]");
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embed), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "where do I add a link to the page");
        assert_eq!(v["results"][0]["above_floor"], true, "{v}");
        assert_eq!(v["coverage"]["above_refusal_floor"], true, "{v}");
        assert_eq!(v["relevance"]["verdict"], "relevant", "{v}");
        let _ = std::fs::remove_dir_all(&root);
    }

    // ── ORDER 2761-kb3f: above-floor hits are listed first ─────────────────

    /// A Qwen3-Embedding index of `(kind, path, score)` chunks, each at cosine
    /// `score` from the stub's query vector [1,0].
    fn qwen3_scored_entry(dir: &Path, hits: &[(&str, &str, f32)]) -> SpecIndexEntry {
        let chunks: Vec<Chunk> = hits
            .iter()
            .enumerate()
            .map(|(i, (kind, path, _))| {
                let mut c = chunk(i, &format!("k{i}"), kind, path);
                c.text = format!("comfyui studio setup notes {i}");
                c
            })
            .collect();
        let vectors: Vec<String> = hits
            .iter()
            .map(|(_, _, s)| format!("[{s},{}]", (1.0 - s * s).sqrt()))
            .collect();
        let refs: Vec<&str> = vectors.iter().map(String::as_str).collect();
        let _ = entry_with_vectors(dir, chunks, &refs);
        std::fs::write(dir.join(".model"), "Qwen3-Embedding-0.6B-GGUF\n").unwrap();
        SpecIndexEntry::load_dir(dir).expect("qwen3 entry reloads")
    }

    fn assert_no_below_floor_hit_precedes_an_above_floor_one(v: &serde_json::Value) {
        let mut seen_below = false;
        for r in v["results"].as_array().expect("results") {
            let above = r["above_floor"].as_bool().expect("above_floor");
            assert!(
                !(above && seen_below),
                "a below-floor hit precedes {r}: {v}"
            );
            seen_below |= !above;
        }
    }

    /// doris's live replay (2026-12-10, tlatoani.net, Qwen3-Embedding-0.6B,
    /// floor 0.55): the project tier was under the floor, so four project
    /// hits (0.464, 0.434, 0.413, 0.429) were listed before the cheatsheet
    /// hits (0.657, 0.593, 0.619 above the floor, 0.480 below). Red on
    /// linux-next 1b9cd0af4: result 1 was the 0.464 project hit.
    #[test]
    fn experts_retrieve_lists_above_floor_first() {
        let root = fixture_root("kb3f-doris-shape");
        let entry = qwen3_scored_entry(
            &root.join("entry"),
            &[
                ("project", "README.md", 0.464),
                ("project", "docs/a.md", 0.434),
                ("project", "docs/b.md", 0.413),
                ("project", "docs/c.md", 0.429),
                ("cheatsheet", "cheatsheets/x/comfyui.md", 0.657),
                ("cheatsheet", "cheatsheets/x/b.md", 0.593),
                ("cheatsheet", "cheatsheets/x/c.md", 0.619),
                ("cheatsheet", "cheatsheets/x/d.md", 0.480),
            ],
        );
        let (embed, _seen) = recording_embedding_stub("[1.0,0.0]");
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embed), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "how is the comfyui studio setup");
        let r = v["results"].as_array().expect("results");
        assert_eq!(r.len(), 8, "below-floor hits are kept, after: {v}");
        assert_eq!(r[0]["path"], "cheatsheets/x/comfyui.md", "{v}");
        assert!(
            (r[0]["score"].as_f64().unwrap() - 0.657).abs() < 0.001,
            "{v}"
        );
        assert_eq!(r[0]["above_floor"], true, "{v}");
        assert_no_below_floor_hit_precedes_an_above_floor_one(&v);
        let scores: Vec<f64> = r.iter().map(|h| h["score"].as_f64().unwrap()).collect();
        assert!(scores[..3].windows(2).all(|w| w[0] >= w[1]), "{v}");
        assert!(scores[3..].windows(2).all(|w| w[0] >= w[1]), "{v}");
        let tiers: Vec<&str> = r.iter().map(|h| h["tier"].as_str().unwrap_or("")).collect();
        assert_eq!(tiers.iter().filter(|t| **t == "project").count(), 4, "{v}");
        assert_eq!(v["relevance"]["verdict"], "relevant", "{v}");
        assert_eq!(v["ordering"], "above_floor_first_by_score", "{v}");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// No hit clears the floor: the verdict, why and remedy are what 2693-masq
    /// made them, and the tier order is left as it was.
    #[test]
    fn experts_retrieve_with_no_hit_above_the_floor_keeps_no_relevant_hit() {
        let root = fixture_root("kb3f-none-above");
        let entry = qwen3_scored_entry(
            &root.join("entry"),
            &[
                ("project", "README.md", 0.40),
                ("project", "docs/a.md", 0.38),
                ("cheatsheet", "cheatsheets/x/a.md", 0.46),
                ("cheatsheet", "cheatsheets/x/b.md", 0.44),
            ],
        );
        let (embed, _seen) = recording_embedding_stub("[1.0,0.0]");
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embed), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "how is the comfyui studio setup");
        let r = v["results"].as_array().expect("results");
        assert!(r.iter().all(|h| h["above_floor"] == false), "{v}");
        assert_eq!(r[0]["path"], "README.md", "tier order kept: {v}");
        assert_eq!(v["ordering"], "tier", "{v}");
        let rel = &v["relevance"];
        assert_eq!(rel["verdict"], "no_relevant_hit", "{v}");
        assert!(
            rel["why"].as_str().is_some_and(|s| s.contains("0.46")),
            "{v}"
        );
        assert_eq!(
            rel["remedy"],
            "do not cite these excerpts; fall back deliberately to search_code/grep_code and read the files, or ask again in the project's own terms (TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR overrides the floor)",
            "{v}"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    // ── ORDER 2948-3spn: source authority and near-duplicate collapse ──

    /// A qwen3-scored entry with explicit (kind, path, text, cosine) hits.
    fn authority_entry(dir: &Path, hits: &[(&str, &str, String, f32)]) -> SpecIndexEntry {
        let chunks: Vec<Chunk> = hits
            .iter()
            .enumerate()
            .map(|(i, (kind, path, text, _))| {
                let mut c = chunk(i, &format!("Section {i}"), kind, path);
                c.text = text.clone();
                c
            })
            .collect();
        let vectors: Vec<String> = hits
            .iter()
            .map(|(_, _, _, s)| format!("[{s},{}]", (1.0 - s * s).sqrt()))
            .collect();
        let refs: Vec<&str> = vectors.iter().map(String::as_str).collect();
        let _ = entry_with_vectors(dir, chunks, &refs);
        std::fs::write(dir.join(".model"), "Qwen3-Embedding-0.6B-GGUF\n").unwrap();
        SpecIndexEntry::load_dir(dir).expect("authority entry reloads")
    }

    const PBC: &str = "## Platform Branch Coordination\nLinux checkpoints to linux-next. Windows \
        checkpoints to windows-next. macOS checkpoints to osx-next. Before platform-branch work, \
        fetch and pull the active branch and record sibling heads for main and every platform \
        branch. Before every push merge origin/linux-next into it. AGENT";

    /// yoga #2549: the same section copied into AGENTS/CODEX/GEMINI (scoring
    /// slightly higher) and the methodology rule.
    fn yoga_2549_entry(dir: &Path) -> SpecIndexEntry {
        authority_entry(
            dir,
            &[
                ("project", "AGENTS.md", PBC.replace("AGENT", "Codex agents"), 0.70),
                ("project", "CODEX.md", PBC.replace("AGENT", "Codex"), 0.69),
                ("project", "GEMINI.md", PBC.replace("AGENT", "Gemini"), 0.69),
                (
                    "methodology",
                    "methodology/multi-host-development.yaml",
                    "platform_branches:\n  linux: linux-next\n  windows: windows-next\n  macos: osx-next\ncheckpoint_rule: each host checkpoints to its platform branch".to_string(),
                    0.66,
                ),
                ("code", "crates/x/src/lib.rs", "fn unrelated_helper() {}".to_string(), 0.40),
            ],
        )
    }

    /// The methodology chunk is listed first, and the three copies are ONE
    /// result naming the others in `also_in`.
    #[test]
    fn retrieve_authority_ranks_methodology_over_agent_copies_and_collapses_them() {
        let root = fixture_root("3spn-yoga");
        let entry = yoga_2549_entry(&root.join("entry"));
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "which branch does Linux checkpoint to");
        let r = v["results"].as_array().expect("results");
        assert_eq!(
            r[0]["path"], "methodology/multi-host-development.yaml",
            "{v}"
        );
        assert_eq!(r[0]["authority"], "canonical", "{v}");
        let agent: Vec<&serde_json::Value> = r
            .iter()
            .filter(|h| {
                ["AGENTS.md", "CODEX.md", "GEMINI.md"].contains(&h["path"].as_str().unwrap())
            })
            .collect();
        assert_eq!(agent.len(), 1, "three copies collapse to one: {v}");
        assert_eq!(agent[0]["authority"], "pointer", "{v}");
        let mut named: Vec<String> = vec![agent[0]["path"].as_str().unwrap().to_string()];
        for p in agent[0]["also_in"].as_array().expect("also_in") {
            named.push(p.as_str().unwrap().to_string());
        }
        named.sort();
        assert_eq!(named, ["AGENTS.md", "CODEX.md", "GEMINI.md"], "{v}");
        assert_eq!(r.len(), 3, "{v}");
        assert!(
            r[0]["also_in"].is_null(),
            "a unique hit carries no also_in: {v}"
        );
        // Scores stay raw: the representative keeps its own cosine.
        assert!(
            (agent[0]["score"].as_f64().unwrap() - 0.70).abs() < 0.001,
            "{v}"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn retrieve_authority_exact_mode_is_not_ambiguous_over_agreeing_copies() {
        let root = fixture_root("3spn-exact");
        let entry = yoga_2549_entry(&root.join("entry"));
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let opts = RetrieveOptions {
            mode: RetrieveMode::Exact,
            ..RetrieveOptions::default()
        };
        let v = run_retrieve_with(&entry, &cfg, "which branch does Linux checkpoint to", &opts);
        assert_ne!(v["confidence"], "ambiguous", "{v}");
        assert!(
            !v["result"]["also_in"].is_null() || v["result"]["path"] != "AGENTS.md",
            "{v}"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    // ── ORDER 2966-kgdw: a span that states the answer beats `ambiguous:` ──

    fn exact_opts() -> RetrieveOptions {
        RetrieveOptions {
            mode: RetrieveMode::Exact,
            ..RetrieveOptions::default()
        }
    }

    const YOGA_Q: &str = "which branch do Linux hosts checkpoint to";

    /// yoga 2026-12-19: a pointer-tier section states the answer verbatim,
    /// two close methodology sections only share its words, and no canonical
    /// section states it. The answer is given from the pointer span, cited
    /// with path and line, and its authority is stated, not discarded.
    #[test]
    fn exact_verbatim_pointer_span_is_answered_with_its_authority() {
        let root = fixture_root("kgdw-verbatim");
        let agents = "## Platform Branch Coordination\n\n- Linux checkpoints to `linux-next`.\n\
            - Windows checkpoints to `windows-next`.\n\
            - Before EVERY push of a non-linux-next branch, merge `origin/linux-next` into it.\n\n\
            Canonical details: `methodology/multi-host-development.yaml`.";
        let entry = authority_entry(
            &root.join("entry"),
            &[
                ("project", "AGENTS.md", agents.to_string(), 0.700),
                (
                    "methodology",
                    "methodology/multi-host-development.yaml",
                    "§ methodology/multi-host-development.yaml > multi_host_development > purpose\n\
                     purpose: >\n  Coordinate Linux, Windows, and macOS hosts working on sibling branches"
                        .to_string(),
                    0.695,
                ),
                (
                    "methodology",
                    "methodology/multi-host-development.yaml",
                    "§ methodology/multi-host-development.yaml > pull_merge_cadence > before_checkpoint_push\n\
                     before_checkpoint_push: true"
                        .to_string(),
                    0.690,
                ),
            ],
        );
        let (synth, calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve_with(&entry, &cfg, YOGA_Q, &exact_opts());
        assert_eq!(v["confidence"], "retrieved", "{v}");
        let r = &v["result"];
        assert_eq!(r["path"], "AGENTS.md", "{v}");
        assert_eq!(r["authority"], "pointer", "{v}");
        assert_eq!(
            r["canonical_source"], "methodology/multi-host-development.yaml",
            "{v}"
        );
        assert_eq!(r["stated"]["line"], 3, "{v}");
        assert_eq!(
            r["stated"]["text"], "Linux checkpoints to `linux-next`.",
            "{v}"
        );
        assert_eq!(
            v["answer"],
            "Linux checkpoints to `linux-next`. — AGENTS.md:3 (from a pointer file; the canonical source is methodology/multi-host-development.yaml)",
            "{v}"
        );
        assert_eq!(
            calls.load(std::sync::atomic::Ordering::SeqCst),
            0,
            "no chat call"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// True ambiguity: two close sections state DIFFERENT answers. It stays
    /// `ambiguous:` naming both.
    #[test]
    fn exact_two_spans_stating_different_answers_stay_ambiguous() {
        let root = fixture_root("kgdw-conflict");
        let entry = authority_entry(
            &root.join("entry"),
            &[
                (
                    "project",
                    "docs/a.md",
                    "## Branches\n- Linux checkpoints to `linux-next`.".to_string(),
                    0.700,
                ),
                (
                    "project",
                    "docs/b.md",
                    "## Old branches\n- Linux hosts checkpoint to `main`.".to_string(),
                    0.695,
                ),
            ],
        );
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve_with(&entry, &cfg, YOGA_Q, &exact_opts());
        assert_eq!(v["confidence"], "ambiguous", "{v}");
        assert_eq!(v["candidates"].as_array().map(Vec::len), Some(2), "{v}");
        assert!(v["result"].is_null(), "{v}");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Close sections that state nothing (no value on a covering line) keep
    /// the pre-2966 `ambiguous:` answer.
    #[test]
    fn exact_close_sections_stating_nothing_stay_ambiguous() {
        let root = fixture_root("kgdw-nothing");
        let entry = authority_entry(
            &root.join("entry"),
            &[
                (
                    "project",
                    "docs/a.md",
                    "Linux hosts checkpoint often.".to_string(),
                    0.700,
                ),
                (
                    "project",
                    "docs/b.md",
                    "Every branch has Linux hosts.".to_string(),
                    0.695,
                ),
            ],
        );
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve_with(&entry, &cfg, YOGA_Q, &exact_opts());
        assert_eq!(v["confidence"], "ambiguous", "{v}");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Control: a query whose hits are all code, none duplicated, ranks
    /// exactly as the pre-2948 ordering (raw score, above floor first).
    #[test]
    fn retrieve_authority_control_ranking_is_unchanged() {
        let root = fixture_root("3spn-control");
        let hits = [
            (
                "code",
                "crates/a/src/a.rs",
                "fn alpha_parser() { tokens }".to_string(),
                0.61,
            ),
            (
                "code",
                "crates/b/src/b.rs",
                "fn beta_writer() { bytes }".to_string(),
                0.72,
            ),
            (
                "code",
                "crates/c/src/c.rs",
                "fn gamma_cache() { entries }".to_string(),
                0.40,
            ),
            (
                "code",
                "crates/d/src/d.rs",
                "fn delta_queue() { jobs }".to_string(),
                0.66,
            ),
        ];
        let entry = authority_entry(&root.join("entry"), &hits);
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "where is the parser");
        let r = v["results"].as_array().expect("results");
        let got: Vec<&str> = r.iter().map(|h| h["path"].as_str().unwrap()).collect();
        let (thresholds, _) = spec::RefusalThresholds::for_embedder("Qwen3-Embedding-0.6B-GGUF");
        let mut before: Vec<(usize, f32)> = Vec::new();
        for p in &got {
            let i = hits.iter().position(|h| h.1 == *p).unwrap();
            before.push((i, hits[i].3));
        }
        before.sort_by_key(|(i, _)| *i);
        let (old, _) = above_floor_first(before, thresholds.min_score);
        let want: Vec<&str> = old.iter().map(|(i, _)| hits[*i].1).collect();
        assert_eq!(got, want, "{v}");
        assert_eq!(got.len(), 4, "{v}");
        for h in r {
            assert_eq!(h["authority"], "code", "{v}");
            assert!(h["also_in"].is_null(), "{v}");
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn retrieve_authority_same_query_twice_is_byte_identical() {
        let root = fixture_root("3spn-determinism");
        let entry = yoga_2549_entry(&root.join("entry"));
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let q = "which branch does Linux checkpoint to";
        let a = serde_json::to_string(&run_retrieve(&entry, &cfg, q)).unwrap();
        let b = serde_json::to_string(&run_retrieve(&entry, &cfg, q)).unwrap();
        assert_eq!(a, b);
        assert!(a.contains("\"also_in\""), "{a}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn retrieve_authority_tiers_follow_the_source_path() {
        assert_eq!(
            source_authority("methodology.yaml", "methodology").0,
            "canonical"
        );
        assert_eq!(
            source_authority("openspec/specs/x/spec.md", "spec").0,
            "canonical"
        );
        assert_eq!(
            source_authority("cheatsheets/a.md", "cheatsheet").0,
            "curated"
        );
        assert_eq!(source_authority("plan/issues/x.md", "project").0, "curated");
        assert_eq!(source_authority("crates/x/src/lib.rs", "code").0, "code");
        assert_eq!(source_authority("docs/AGENTS.md", "project").0, "code");
        for f in ["AGENTS.md", "CLAUDE.md", "CODEX.md", "GEMINI.md"] {
            assert_eq!(
                source_authority(f, "project"),
                ("pointer", AUTHORITY_POINTER)
            );
        }
    }

    /// Every hit clears the floor: they are listed by score across tiers and
    /// each keeps its tier label.
    #[test]
    fn experts_retrieve_with_every_hit_above_the_floor_orders_by_score() {
        let mut top = vec![(0, 0.60_f32), (1, 0.58), (2, 0.90), (3, 0.70)];
        let (sorted, how) = above_floor_first(std::mem::take(&mut top), 0.55);
        assert_eq!(how, "above_floor_first_by_score");
        assert_eq!(sorted, vec![(2, 0.90), (3, 0.70), (0, 0.60), (1, 0.58)]);

        let root = fixture_root("kb3f-all-above");
        let entry = qwen3_scored_entry(
            &root.join("entry"),
            &[
                ("project", "README.md", 0.60),
                ("project", "docs/a.md", 0.58),
                ("cheatsheet", "cheatsheets/x/a.md", 0.90),
                ("cheatsheet", "cheatsheets/x/b.md", 0.70),
            ],
        );
        let (embed, _seen) = recording_embedding_stub("[1.0,0.0]");
        let (synth, _calls) = counting_listener();
        let cfg = cfg_with(Some(embed), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "how is the comfyui studio setup");
        let r = v["results"].as_array().expect("results");
        assert!(r.iter().all(|h| h["above_floor"] == true), "{v}");
        let scores: Vec<f64> = r.iter().map(|h| h["score"].as_f64().unwrap()).collect();
        assert!(scores.windows(2).all(|w| w[0] >= w[1]), "by score: {v}");
        for h in r {
            let want = if h["kind"] == "cheatsheet" {
                "cheatsheet"
            } else {
                "project"
            };
            assert_eq!(h["tier"], want, "{h}");
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// ORDER 2870-3339: a retrieve answer carries indexed_at, source_commit,
    /// an age against HEAD (typed token outside a repo) and the verify line,
    /// on the retrieved path and on the refusal path alike.
    #[test]
    fn retrieve_answers_carry_age_and_the_verify_line() {
        let root = fixture_root("retrieve-age-2870");
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "k0", "code", "src/a.rs")],
            None,
        );
        let (synth, _) = counting_listener();
        let cfg = cfg_with(
            Some(embedding_stub("[1.0,0.0]")),
            synth.clone(),
            root.clone(),
        );
        let none = cfg_with(None, synth, root.clone());
        let lines = [
            crate::answer::VERIFY_ANSWER_LINE,
            crate::answer::VERIFY_REFUSAL_LINE,
        ];
        for (v, want) in [
            run_retrieve(&entry, &cfg, "x"),
            run_retrieve(&entry, &none, "x"),
        ]
        .into_iter()
        .zip(lines)
        {
            let want = if v["confidence"] == "unsupported" {
                crate::answer::VERIFY_REFUSAL_LINE
            } else {
                want
            };
            assert!(v["freshness"]["indexed_at"].is_string(), "{v}");
            assert!(v["freshness"]["source_commit"].is_string(), "{v}");
            assert!(
                v["freshness"]["age"]["commits_behind"]
                    .as_str()
                    .is_some_and(|t| t.starts_with("unknown:")),
                "{v}"
            );
            assert_eq!(v["verify"], want, "{v}");
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// The excerpts of one answer never exceed RETRIEVE_EXCERPT_BUDGET chars,
    /// however long the chunks are.
    #[test]
    fn retrieve_excerpts_stay_inside_the_budget() {
        let root = fixture_root("retrieve-budget");
        let chunks: Vec<Chunk> = (0..8)
            .map(|i| {
                let mut c = chunk(i, &format!("k{i}"), "code", &format!("src/f{i}.rs"));
                c.text = "x".repeat(5000);
                c
            })
            .collect();
        let entry = entry_with(&root.join("entry"), chunks, None);
        let (synth, _) = counting_listener();
        let cfg = cfg_with(Some(embedding_stub("[1.0,0.0]")), synth, root.clone());
        let v = run_retrieve(&entry, &cfg, "x");
        let total: usize = v["results"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| r["excerpt"].as_str().unwrap_or("").chars().count())
            .sum();
        assert!(
            total <= RETRIEVE_EXCERPT_BUDGET,
            "excerpts total {total} chars"
        );
        assert!(total > 0);
        let _ = std::fs::remove_dir_all(&root);
    }
    fn cfg_with(embed: Option<String>, synth: String, root: PathBuf) -> GroundedConfig {
        GroundedConfig {
            inference: InferenceConfig {
                synth_base: synth,
                embed_base: embed,
                model: "stub".to_string(),
                embed_model: Some("stub-embed".to_string()),
                timeout: Duration::from_millis(300),
                domain: None,
            },
            root,
            synth_budget_override_ms: None,
            escalation: Default::default(),
            serving: Default::default(),
            router: Default::default(),
        }
    }

    /// R2/R3 + exit criterion 2: an empty-domain miss refuses TYPED, with
    /// zero citations — and provably contacts NO model endpoint. The
    /// dichotomy: confidence!=unsupported implies citations, and the refusal
    /// carries the pinned prefix.
    #[test]
    fn refusal_not_fallback_makes_zero_model_requests() {
        let root = fixture_root("refusal");
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "code-key", "code", "src/x.rs")],
            None,
        );
        let (base, count) = counting_listener();
        let mut cfg = cfg_with(Some(base.clone()), base, root.clone());
        cfg.inference.domain = Some("spec".to_string());
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, "what governs specs?"));
        assert_eq!(env.confidence(), Confidence::Unsupported);
        assert!(
            env.answer().starts_with("unsupported: "),
            "{}",
            env.answer()
        );
        assert!(env.citations().is_empty());
        assert_eq!(
            count.load(std::sync::atomic::Ordering::SeqCst),
            0,
            "a refusal path must never contact a model endpoint"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// The third promised refusal actually fires: retrieval that runs but
    /// falls below the similarity floor returns the typed out-of-coverage
    /// refusal — never irrelevant-but-real citations dressed as an answer
    /// (the darwin sourdough finding, 2026-08-29).
    /// ORDER 939-jxgz. The budget bounds the REQUEST, not the synthesis
    /// attempt alone. Pre-fix, a stalled model endpoint held the caller in
    /// DECOMPOSITION under a raw 120s socket timeout before the budget even
    /// started (measured ~124s against a 60s ceiling on both twin hosts,
    /// 937-68n4 ladder). This pins: with a stalled prose endpoint and a
    /// 1500ms budget, run_grounded returns the retrieval-only floor within
    /// budget + a small constant. Watched RED against the pre-fix code
    /// (wall > 30s) before being made green.
    #[test]
    fn stalled_prose_endpoint_returns_floor_within_budget() {
        let root = fixture_root("stall");
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "k", "spec", "openspec/specs/x/spec.md")],
            None,
        );
        let embed = embedding_stub("[1.0,0.0]");
        // A prose endpoint that ACCEPTS and never responds — the stalled
        // model. Connections are parked, not closed.
        let stall = {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
            let port = listener.local_addr().unwrap().port();
            std::thread::spawn(move || {
                let mut parked = Vec::new();
                for s in listener.incoming().flatten() {
                    parked.push(s);
                }
            });
            format!("http://127.0.0.1:{port}/v1")
        };
        let mut cfg = cfg_with(Some(embed), stall, root.clone());
        // The budget under test; the config's transport timeout stays at its
        // 120s default so the bound can only come from the deadline.
        cfg.inference.timeout = Duration::from_secs(120);
        cfg.synth_budget_override_ms = Some(1500);
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let t0 = std::time::Instant::now();
        // Multi-clause question so the Lua classifier picks a tier that RUNS
        // decomposition — the phase the pre-fix code left unbudgeted.
        let env = rt.block_on(run_grounded(
            &runtime,
            &entry,
            &cfg,
            "compare the k spec's retrieval floors with its refusal grammar and explain how the two interact across tiers",
        ));
        let wall = t0.elapsed();
        assert!(
            wall < Duration::from_millis(1500) + Duration::from_secs(8),
            "request ran {wall:?} against a 1500ms budget — the deadline is not bounding the request"
        );
        // Degradation stays the cited floor, never a raw failure.
        assert!(!env.answer().is_empty());
        let _ = std::fs::remove_dir_all(&root);
    }

    /// A prose+embedding stub: answers POST /embeddings with `vector`, 404s
    /// every /chat/completions, and counts the chat requests whose body is
    /// the DECOMPOSITION prompt (identified by its fixed preamble). Reads the
    /// whole request (headers + Content-Length body) so the marker cannot be
    /// split across reads.
    fn decompose_counting_stub(
        vector: &'static str,
    ) -> (String, Arc<std::sync::atomic::AtomicUsize>) {
        use std::io::{Read, Write};
        use std::sync::atomic::{AtomicUsize, Ordering};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        let count = Arc::new(AtomicUsize::new(0));
        let count2 = count.clone();
        std::thread::spawn(move || {
            let body = format!("{{\"data\":[{{\"embedding\":{vector}}}]}}");
            for stream in listener.incoming() {
                let Ok(mut s) = stream else { continue };
                let mut req = Vec::new();
                let mut buf = [0u8; 8192];
                loop {
                    let n = s.read(&mut buf).unwrap_or(0);
                    if n == 0 {
                        break;
                    }
                    req.extend_from_slice(&buf[..n]);
                    let text = String::from_utf8_lossy(&req);
                    if let Some(h) = text.find("\r\n\r\n") {
                        let len = text[..h]
                            .lines()
                            .find_map(|l| {
                                let (k, v) = l.split_once(':')?;
                                k.eq_ignore_ascii_case("content-length")
                                    .then(|| v.trim().parse::<usize>().ok())?
                            })
                            .unwrap_or(0);
                        if req.len() >= h + 4 + len {
                            break;
                        }
                    }
                }
                let text = String::from_utf8_lossy(&req);
                let resp = if text.contains("/embeddings") {
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    )
                } else {
                    if text.contains("query decomposition engine") {
                        count2.fetch_add(1, Ordering::SeqCst);
                    }
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        .to_string()
                };
                let _ = s.write_all(resp.as_bytes());
            }
        });
        (format!("http://127.0.0.1:{port}/v1"), count)
    }

    /// ORDER 1817-wq7y (operator ruling 2026-10-23 on 965-hz3f criterion 1).
    /// Quick skips the decomposition round-trip exactly as Immediate does —
    /// warm 7b/14b Quick queries measured 3960–4051 ms against the 3000 ms
    /// budget with decomposition inside the deadline (939-jxgz). Fine keeps
    /// it. Each arm first asserts the Lua classifier puts its query in the
    /// tier under test, so a classifier change cannot make the arm vacuous.
    /// Pre-fix: the Quick arm FAILS (one decompose request).
    #[test]
    fn quick_tier_skips_decompose_fine_keeps_it() {
        let quick_q = "how does the k spec define its retrieval floors?";
        let fine_q = "compare the k spec's retrieval floors with its refusal grammar and explain how the two interact across tiers";
        for (tag, query, want_tier, want_decomposes) in [
            ("quick", quick_q, "quick", 0usize),
            ("fine", fine_q, "fine", 1),
        ] {
            let root = fixture_root(&format!("decomp-{tag}"));
            let entry = entry_with(
                &root.join("entry"),
                vec![chunk(0, "k", "spec", "openspec/specs/x/spec.md")],
                None,
            );
            let (base, count) = decompose_counting_stub("[0.999,0.01]");
            let cfg = cfg_with(Some(base.clone()), base, root.clone());
            let runtime = shared_runtime(&root);
            let rt = tokio::runtime::Runtime::new().unwrap();
            let tier = rt.block_on(async { runtime.lock().await.classify_tier(query).unwrap() });
            assert_eq!(
                tier, want_tier,
                "fixture query no longer classifies {want_tier}"
            );
            let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, query));
            assert!(!env.answer().is_empty());
            assert_eq!(
                count.load(std::sync::atomic::Ordering::SeqCst),
                want_decomposes,
                "{tag} tier: decomposition request count"
            );
            let _ = std::fs::remove_dir_all(&root);
        }
    }

    #[test]
    fn below_floor_retrieval_refuses_out_of_coverage() {
        let root = fixture_root("floor");
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "k", "spec", "openspec/specs/x/spec.md")],
            None,
        );
        // Entry vectors are [1,0]; this query embeds nearly orthogonal, so
        // cosine ~0.10 sits under the 0.45 default floor.
        let base = embedding_stub("[0.1,0.995]");
        let cfg = cfg_with(Some(base.clone()), base, root.clone());
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(
            &runtime,
            &entry,
            &cfg,
            "how do I make sourdough starter?",
        ));
        assert_eq!(env.confidence(), Confidence::Unsupported);
        assert!(env.answer().contains("out of coverage"), "{}", env.answer());
        assert!(env.citations().is_empty());
        let _ = std::fs::remove_dir_all(&root);
    }

    /// The sourdough regime measured on darwin: an off-topic probe scoring
    /// ABOVE the per-chunk inclusion floor (0.45) but BELOW the coverage
    /// refusal floor (0.62) must refuse — this is the band the single-knob
    /// design answered wrongly (real probes scored 0.48-0.60).
    #[test]
    fn mid_band_score_refuses_out_of_coverage() {
        let root = fixture_root("midband");
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "k", "spec", "openspec/specs/x/spec.md")],
            None,
        );
        // Entry vectors are [1,0]; cos([0.5,0.866],[1,0]) = 0.5 — between
        // the floors.
        let base = embedding_stub("[0.5,0.8660254]");
        let cfg = cfg_with(Some(base.clone()), base, root.clone());
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(
            &runtime,
            &entry,
            &cfg,
            "how do I make sourdough starter?",
        ));
        assert_eq!(env.confidence(), Confidence::Unsupported);
        assert!(env.answer().contains("out of coverage"), "{}", env.answer());
        assert!(env.citations().is_empty());
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Positive control for the floor: an aligned query passes it, and with
    /// synthesis unreachable the cited digest ships — proving the floor, not
    /// the endpoint, separates coverage from no-coverage.
    #[test]
    fn above_floor_retrieval_yields_cited_digest() {
        let root = fixture_root("floor-pos");
        std::fs::create_dir_all(root.join("openspec/specs/x")).unwrap();
        std::fs::write(root.join("openspec/specs/x/spec.md"), "k body\nline two\n").unwrap();
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "k", "spec", "openspec/specs/x/spec.md")],
            None,
        );
        let base = embedding_stub("[0.999,0.01]");
        let cfg = cfg_with(Some(base.clone()), base, root.clone());
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, "what governs specs?"));
        assert_ne!(
            env.confidence(),
            Confidence::Unsupported,
            "{}",
            env.answer()
        );
        assert!(!env.citations().is_empty());
        assert!(
            env.answer().contains("retrieval-only, no synthesis"),
            "{}",
            env.answer()
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    // ── ORDER 2778-rds6: the ladder end to end, stub explainer ───────────

    /// Embeddings at a fixed vector; `/api/chat` 404s (so synthesis takes
    /// the OpenAI route); `/chat/completions` answers the scripted replies in
    /// order, the last one repeating. Returns the base and the chat count.
    fn scripted_explainer_stub(
        replies: Vec<&'static str>,
    ) -> (String, Arc<std::sync::atomic::AtomicUsize>) {
        use std::io::{Read, Write};
        use std::sync::atomic::{AtomicUsize, Ordering};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        let chats = Arc::new(AtomicUsize::new(0));
        let chats2 = chats.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut s) = stream else { continue };
                // Read the whole request (headers + Content-Length body).
                let mut req: Vec<u8> = Vec::new();
                let mut buf = [0u8; 8192];
                while let Ok(n) = s.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                    req.extend_from_slice(&buf[..n]);
                    let text = String::from_utf8_lossy(&req);
                    if let Some(h) = text.find("\r\n\r\n") {
                        let len = text[..h]
                            .lines()
                            .find_map(|l| {
                                l.to_ascii_lowercase()
                                    .strip_prefix("content-length:")
                                    .map(|v| v.trim().parse::<usize>().unwrap_or(0))
                            })
                            .unwrap_or(0);
                        if req.len() >= h + 4 + len {
                            break;
                        }
                    }
                }
                let head = String::from_utf8_lossy(&req).to_string();
                let body = if head.contains("/embeddings") {
                    Some("{\"data\":[{\"embedding\":[0.999,0.01]}]}".to_string())
                } else if head.contains("/chat/completions") {
                    let n = chats2.fetch_add(1, Ordering::SeqCst);
                    let reply = replies[n.min(replies.len() - 1)];
                    Some(
                        serde_json::json!({"choices": [{"message": {"content": reply}}]})
                            .to_string(),
                    )
                } else {
                    None
                };
                let resp = match body {
                    Some(b) => format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        b.len(),
                        b
                    ),
                    None => {
                        "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                            .to_string()
                    }
                };
                let _ = s.write_all(resp.as_bytes());
            }
        });
        (format!("http://127.0.0.1:{port}/v1"), chats)
    }

    /// A one-chunk index whose text is its file's lines verbatim (1-3).
    fn port_fixture(tag: &str) -> (PathBuf, SpecIndexEntry) {
        let root = fixture_root(tag);
        std::fs::create_dir_all(root.join("openspec/specs/x")).unwrap();
        let text = "### Inference\nThe forge reaches inference on port 11434.\nThe port is never published to the host.";
        std::fs::write(root.join("openspec/specs/x/spec.md"), format!("{text}\n")).unwrap();
        let entry = entry_with(
            &root.join("entry"),
            vec![Chunk {
                line_start: 1,
                line_end: 3,
                text: text.to_string(),
                ..chunk(0, "Inference", "spec", "openspec/specs/x/spec.md")
            }],
            None,
        );
        (root, entry)
    }

    fn ladder_cfg(base: String, root: PathBuf) -> GroundedConfig {
        GroundedConfig {
            synth_budget_override_ms: Some(10_000),
            ..cfg_with(Some(base.clone()), base, root)
        }
    }

    const PORT_Q: &str = "Which TCP port does the forge use to reach inference?";

    /// R10 scenario "a correct answer gets code-attached citations", end to
    /// end: a faithful explanation that names no section key is ACCEPTED
    /// with a code-attached line citation and answered_by explainer/1. Red
    /// before 2778-rds6: the only-if-used key filter discarded it as
    /// ProseUncited and served the digest.
    #[test]
    fn r10_grounded_faithful_keyless_explanation_gets_code_citations() {
        let (root, entry) = port_fixture("rds6-faithful");
        let (base, chats) =
            scripted_explainer_stub(vec!["The forge reaches inference on port 11434."]);
        let cfg = ladder_cfg(base, root.clone());
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, PORT_Q));
        assert_eq!(env.degraded(), None, "{}", env.answer());
        assert!(
            env.answer()
                .starts_with("The forge reaches inference on port 11434."),
            "{}",
            env.answer()
        );
        let c = &env.citations()[0];
        assert_eq!(
            (c.line_start(), c.line_end()),
            (2, 2),
            "the supporting line"
        );
        assert!(answer::verify(&env, &root).is_empty());
        let by = env.answered_by().expect("answered_by");
        assert_eq!(by.stage, answer::AnswerStage::Explainer);
        assert_eq!(by.rung.as_deref(), Some(explain_verify::RUNG_SMALL));
        assert_eq!(by.model.as_deref(), Some("stub"));
        assert_eq!((by.attempts, by.verified), (1, true));
        assert_eq!(chats.load(std::sync::atomic::Ordering::SeqCst), 1);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// R10 "an invented number is rejected" + R11 "two failures and no
    /// larger rung", end to end: port 8080 is rejected, retried ONCE, then
    /// the cited excerpts serve, typed degraded (never cached) with
    /// stage excerpts and a typed skip. Red before 2778-rds6: one call, no
    /// retry, no answered_by.
    #[test]
    fn r11_grounded_invented_number_retries_then_serves_excerpts() {
        let (root, entry) = port_fixture("rds6-invented");
        let (base, chats) =
            scripted_explainer_stub(vec!["The forge reaches inference on port 8080."]);
        let cfg = ladder_cfg(base, root.clone());
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, PORT_Q));
        assert_eq!(
            chats.load(std::sync::atomic::Ordering::SeqCst),
            2,
            "retry once"
        );
        assert_eq!(env.degraded(), Some(answer::Degraded::VerificationFailed));
        assert!(!env.answer().contains("8080"), "{}", env.answer());
        assert!(
            env.answer()
                .starts_with("Relevant spec sections (retrieval-only"),
            "{}",
            env.answer()
        );
        assert!(!env.citations().is_empty());
        let by = env.answered_by().expect("answered_by");
        assert_eq!(by.stage, answer::AnswerStage::Excerpts);
        assert_eq!((by.attempts, by.verified), (2, false));
        assert_eq!(
            by.skipped,
            vec![answer::SkippedStage {
                stage: answer::AnswerStage::Escalated,
                reason: answer::SkipReason::NoLargerRung
            }]
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    /// R11 "escalation succeeds", end to end: two rejections on
    /// explain-small, explain-large available without evicting, the third
    /// call answers faithfully: stage escalated, attempts 3.
    #[test]
    fn r11_grounded_escalates_only_when_a_larger_rung_is_available() {
        let (root, entry) = port_fixture("rds6-escalate");
        let (base, chats) = scripted_explainer_stub(vec![
            "The forge reaches inference on port 8080.",
            "The forge reaches inference on port 8080.",
            "The forge reaches inference on port 11434.",
        ]);
        let mut cfg = ladder_cfg(base.clone(), root.clone());
        cfg.escalation = explain_verify::Escalation::Available(explain_verify::Rung {
            name: explain_verify::RUNG_LARGE.to_string(),
            model: "stub-large".to_string(),
            base,
        });
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, PORT_Q));
        assert_eq!(chats.load(std::sync::atomic::Ordering::SeqCst), 3);
        assert_eq!(env.degraded(), None, "{}", env.answer());
        let by = env.answered_by().expect("answered_by");
        assert_eq!(by.stage, answer::AnswerStage::Escalated);
        assert_eq!(by.rung.as_deref(), Some(explain_verify::RUNG_LARGE));
        assert_eq!(by.model.as_deref(), Some("stub-large"));
        assert_eq!((by.attempts, by.verified), (3, true));
        let _ = std::fs::remove_dir_all(&root);
    }

    /// The unset-embed-endpoint preflight is a typed refusal too.
    #[test]
    fn missing_embed_endpoint_refuses_typed() {
        let root = fixture_root("noembed");
        let entry = entry_with(
            &root.join("entry"),
            vec![chunk(0, "k", "spec", "openspec/specs/x/spec.md")],
            None,
        );
        let cfg = cfg_with(None, "http://127.0.0.1:9/v1".to_string(), root.clone());
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, "anything at all here"));
        assert_eq!(env.confidence(), Confidence::Unsupported);
        assert!(env.answer().contains("TILLANDSIAS_EMBED_ENDPOINT"));
        let _ = std::fs::remove_dir_all(&root);
    }

    /// R5 / freshness honesty: the entry's .commit propagates into the
    /// envelope frame — refusals included — and a frameless entry reports
    /// the literal `unknown`, never this process's HEAD.
    #[test]
    fn freshness_comes_from_the_entry_frame() {
        let root = fixture_root("fresh");
        let sha = "abcdef1234567890abcdef1234567890abcdef12";
        let framed = entry_with(
            &root.join("framed"),
            vec![chunk(0, "k", "code", "src/x.rs")],
            Some(sha),
        );
        let frameless = entry_with(
            &root.join("frameless"),
            vec![chunk(0, "k", "code", "src/x.rs")],
            None,
        );
        let mut cfg = cfg_with(None, "http://127.0.0.1:9/v1".to_string(), root.clone());
        cfg.inference.domain = Some("spec".to_string());
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(&runtime, &framed, &cfg, "q"));
        assert_eq!(env.freshness().source_commit(), sha);
        let env = rt.block_on(run_grounded(&runtime, &frameless, &cfg, "q"));
        assert_eq!(env.freshness().source_commit(), "unknown");
        let _ = std::fs::remove_dir_all(&root);
    }

    // ── ORDER 2778-zczq slice 3: expert-serve's model calls via the router ──

    /// A stub Local Router on a named loopback port: GET /health answers ok,
    /// POST /v1/embeddings a fixed vector, POST /v1/chat/completions either
    /// `reply` or (when `refuse` is set) a 503 typed `refuse`, and anything
    /// else 404 (so `/api/chat` falls through, as on the real router). Every
    /// request's head is recorded.
    fn stub_router(
        reply: &'static str,
        refuse: Option<&'static str>,
    ) -> (String, Arc<std::sync::Mutex<Vec<String>>>) {
        use std::io::{Read, Write};
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = seen.clone();
        let listener = std::net::TcpListener::bind("localhost:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut s) = stream else { continue };
                let mut req: Vec<u8> = Vec::new();
                let mut buf = [0u8; 8192];
                while let Ok(n) = s.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                    req.extend_from_slice(&buf[..n]);
                    let text = String::from_utf8_lossy(&req);
                    if let Some(h) = text.find("\r\n\r\n") {
                        let len = text[..h]
                            .lines()
                            .find_map(|l| {
                                l.to_ascii_lowercase()
                                    .strip_prefix("content-length:")
                                    .map(|v| v.trim().parse::<usize>().unwrap_or(0))
                            })
                            .unwrap_or(0);
                        if req.len() >= h + 4 + len {
                            break;
                        }
                    }
                }
                let text = String::from_utf8_lossy(&req).to_string();
                let head = text.split("\r\n\r\n").next().unwrap_or("").to_string();
                log.lock().unwrap().push(head.clone());
                let ok = |b: String| {
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        b.len(),
                        b
                    )
                };
                let resp = if head.starts_with("GET /health") {
                    ok("{\"status\":\"ok\"}".to_string())
                } else if head.starts_with("POST /v1/embeddings") {
                    ok("{\"data\":[{\"embedding\":[0.999,0.01]}]}".to_string())
                } else if head.starts_with("POST /v1/chat/completions") {
                    match refuse {
                        Some(t) => {
                            let b = serde_json::json!({"error": {"type": t, "message": "refused"}})
                                .to_string();
                            format!(
                                "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                                b.len(),
                                b
                            )
                        }
                        None => ok(
                            serde_json::json!({"choices": [{"message": {"content": reply}}]})
                                .to_string(),
                        ),
                    }
                } else {
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        .to_string()
                };
                let _ = s.write_all(resp.as_bytes());
            }
        });
        (format!("http://localhost:{port}/v1"), seen)
    }

    /// A named loopback port nothing listens on.
    fn dead_base() -> String {
        let l = std::net::TcpListener::bind("localhost:0").expect("bind");
        let port = l.local_addr().unwrap().port();
        drop(l);
        format!("http://localhost:{port}/v1")
    }

    /// The embed and chat calls arrive at the router tagged lane=expert (and
    /// hop=expert-serve), the configured endpoint is never contacted, and the
    /// answer notes route=router.
    #[test]
    fn zczq_expert_serve_model_calls_go_through_the_router_tagged_expert() {
        let (root, entry) = port_fixture("zczq-routed");
        let (router, seen) = stub_router("The forge reaches inference on port 11434.", None);
        let (direct, direct_hits) = counting_listener();
        let mut cfg = ladder_cfg(direct, root.clone());
        cfg.router = RouterPolicy::At(router);
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, PORT_Q));
        assert_eq!(env.degraded(), None, "{}", env.answer());
        let by = env.answered_by().expect("answered_by");
        assert_eq!(by.route, Some(answer::ModelRoute::Router));
        let seen = seen.lock().unwrap().clone();
        let posts: Vec<&String> = seen.iter().filter(|h| h.starts_with("POST")).collect();
        assert!(
            posts.iter().any(|h| h.starts_with("POST /v1/embeddings")),
            "{seen:?}"
        );
        assert!(
            posts
                .iter()
                .any(|h| h.starts_with("POST /v1/chat/completions")),
            "{seen:?}"
        );
        for h in &posts {
            assert!(
                h.contains("\r\nX-Tillandsias-Lane: expert"),
                "untagged: {h}"
            );
            assert!(
                h.contains("\r\nX-Tillandsias-Hop: expert-serve"),
                "no hop: {h}"
            );
        }
        assert_eq!(direct_hits.load(std::sync::atomic::Ordering::SeqCst), 0);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// No router answers /health: the configured endpoint serves, and the
    /// answer carries the typed note direct-no-router.
    #[test]
    fn zczq_no_router_goes_direct_with_a_typed_note() {
        let (root, entry) = port_fixture("zczq-direct");
        let (direct, chats) =
            scripted_explainer_stub(vec!["The forge reaches inference on port 11434."]);
        let mut cfg = ladder_cfg(direct, root.clone());
        cfg.router = RouterPolicy::At(dead_base());
        let runtime = shared_runtime(&root);
        let rt = tokio::runtime::Runtime::new().unwrap();
        let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, PORT_Q));
        assert_eq!(env.degraded(), None, "{}", env.answer());
        let by = env.answered_by().expect("answered_by");
        assert_eq!(by.route, Some(answer::ModelRoute::DirectNoRouter));
        assert_eq!(chats.load(std::sync::atomic::Ordering::SeqCst), 1);
        let json = serde_json::to_string(by).unwrap();
        assert!(json.contains("\"route\":\"direct-no-router\""), "{json}");
        let _ = std::fs::remove_dir_all(&root);
    }

    /// A router refusal of the explainer (would-evict-main, or busy) degrades
    /// to the cited excerpts with the reason in answered_by.skipped, after
    /// ONE call: a refusal is not retried.
    #[test]
    fn zczq_router_refusal_degrades_to_excerpts_with_the_reason() {
        for (t, reason) in [
            ("would_evict_main", answer::SkipReason::WouldEvictMain),
            ("busy", answer::SkipReason::RouterBusy),
        ] {
            let (root, entry) = port_fixture(&format!("zczq-refused-{t}"));
            let (router, seen) = stub_router("unused", Some(t));
            let mut cfg = ladder_cfg(dead_base(), root.clone());
            cfg.router = RouterPolicy::At(router);
            let runtime = shared_runtime(&root);
            let rt = tokio::runtime::Runtime::new().unwrap();
            let env = rt.block_on(run_grounded(&runtime, &entry, &cfg, PORT_Q));
            assert_eq!(env.degraded(), Some(answer::Degraded::SynthesisUnavailable));
            assert!(!env.citations().is_empty(), "the excerpts serve");
            let by = env.answered_by().expect("answered_by");
            assert_eq!(by.stage, answer::AnswerStage::Excerpts);
            assert_eq!(by.attempts, 1, "a refusal is not retried");
            assert_eq!(
                by.skipped,
                vec![answer::SkippedStage {
                    stage: answer::AnswerStage::Explainer,
                    reason
                }]
            );
            let chats = seen
                .lock()
                .unwrap()
                .iter()
                .filter(|h| h.starts_with("POST /v1/chat/completions"))
                .count();
            assert_eq!(chats, 1);
            let _ = std::fs::remove_dir_all(&root);
        }
    }

    /// A refused larger rung is a rung down: the excerpts serve, and the
    /// refusal is the escalation's skip reason.
    #[test]
    fn zczq_router_refusal_of_the_larger_rung_is_a_rung_down() {
        let mut calls = 0u8;
        let small = explain_verify::Rung {
            name: explain_verify::RUNG_SMALL.to_string(),
            model: "s".to_string(),
            base: "http://localhost:1/v1".to_string(),
        };
        let large = explain_verify::Rung {
            name: explain_verify::RUNG_LARGE.to_string(),
            model: "l".to_string(),
            base: "http://localhost:1/v1".to_string(),
        };
        let esc = explain_verify::Escalation::Available(large);
        let mut call = |r: &explain_verify::Rung, _a: u8| {
            calls += 1;
            if r.name == explain_verify::RUNG_LARGE {
                ExplainOutcome::RouterRefused(answer::SkipReason::WouldEvictMain)
            } else {
                ExplainOutcome::Answered("port 8080".to_string())
            }
        };
        let r = explain_verify::run_ladder(
            "which port?",
            &[],
            &small,
            &esc,
            Default::default(),
            &mut call,
            &|| Duration::from_secs(60),
        );
        assert_eq!(r.answered_by.stage, answer::AnswerStage::Excerpts);
        assert_eq!(
            r.answered_by.skipped,
            vec![answer::SkippedStage {
                stage: answer::AnswerStage::Escalated,
                reason: answer::SkipReason::WouldEvictMain
            }]
        );
        assert_eq!(calls, 3);
    }

    /// No loop: a tillandsias-experts/* model (which the router hands back
    /// to expert-serve) is never routed, even with a router answering; and
    /// Off never probes or rewrites anything.
    #[test]
    fn zczq_an_experts_model_is_never_routed_no_loop() {
        let root = fixture_root("zczq-loop");
        let (router, seen) = stub_router("unused", None);
        let mut cfg = cfg_with(Some(dead_base()), dead_base(), root.clone());
        cfg.inference.model = format!("{EXPERTS_MODEL_PREFIX}spec");
        cfg.router = RouterPolicy::At(router.clone());
        let (eff, route) = cfg.routed();
        assert_eq!(route, Some(answer::ModelRoute::DirectLoopGuard));
        assert_eq!(eff.inference.synth_base, cfg.inference.synth_base);
        assert_ne!(eff.inference.synth_base, router);
        assert!(
            seen.lock().unwrap().is_empty(),
            "the router was not contacted"
        );
        cfg.router = RouterPolicy::Off;
        let (eff, route) = cfg.routed();
        assert_eq!(route, None);
        assert_eq!(eff.inference.synth_base, cfg.inference.synth_base);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// The router's typed refusal body is read as a refusal; any other error
    /// body is not.
    #[test]
    fn zczq_router_refusal_parsing() {
        let b = |t: &str| serde_json::json!({"error": {"type": t}});
        assert_eq!(
            router_refusal(503, &b("would_evict_main")),
            Some(answer::SkipReason::WouldEvictMain)
        );
        assert_eq!(
            router_refusal(503, &b("busy")),
            Some(answer::SkipReason::RouterBusy)
        );
        assert_eq!(router_refusal(502, &b("busy")), None);
        assert_eq!(router_refusal(503, &b("router_error")), None);
    }
}
