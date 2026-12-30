//! Curated tray events (A4, order 2699-thhe): the ONE admission rule for what
//! may enter the tray's metrics socket.
//!
//! PRIVACY BY CONSTRUCTION. An event carries counts, booleans, enums and short
//! identifiers, never prompt, answer, excerpt or query text. That is enforced
//! here, at admission, not by trusting the sender:
//!
//! - the schema is a closed allowlist per `kind`: any field not on it is
//!   refused, and a field whose NAME says it holds text (`prompt`, `answer`,
//!   `body`, `content`, `messages`, `text`, `query`, `excerpt`, ...) is refused
//!   with its own reason, so a leak attempt is named, not lumped in;
//! - every string is a TOKEN: at most [`MAX_TOKEN_LEN`] chars from
//!   `[A-Za-z0-9._:/+-]`. No spaces, so free text cannot ride inside an
//!   allowed field such as `model`;
//! - the whole event is at most [`MAX_EVENT_BYTES`], one JSON object, no
//!   nesting;
//! - a refusal is a typed [`Refusal`] the socket reports back, never a silent
//!   drop.
//!
//! The first kind is `ctx.first_turn`: the router's `x-context-*` values for a
//! session's first local turn (images/default/opencode-router.mjs). Further
//! kinds (experts_feedback, 2689-fwzu) extend [`schema_for`]; `router.decision`
//! (2722-eyvg) is the router's per-turn span; `arbiter.model.load` and
//! `arbiter.model.unload` (3080-fcmw) are the tray's Lemonade load and unload.
//!
//! @trace order:2699-thhe, order:2689-fwzu, order:2722-eyvg, order:3080-fcmw

use serde_json::{Map, Value};

/// Wire format version an event must declare as `"v"`.
pub const EVENT_VERSION: u64 = 1;
/// Longest string any field may hold.
pub const MAX_TOKEN_LEN: usize = 128;
/// Largest accepted event, in bytes of JSON.
pub const MAX_EVENT_BYTES: usize = 2048;

/// Field names that mean "this holds text". Refused under any kind, with
/// [`Refusal::TextField`], even if a future schema were careless enough to
/// list one.
pub const TEXT_FIELD_NAMES: [&str; 14] = [
    "prompt",
    "answer",
    "body",
    "content",
    "contents",
    "messages",
    "message",
    "text",
    "query",
    "question",
    "excerpt",
    "completion",
    "system",
    "input",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Ty {
    /// non-negative integer count
    Count,
    Bool,
    /// a short identifier string (see the module rules)
    Token,
    /// a token that names a thing and cannot be a path: no `/` (3080-fcmw)
    Name,
    /// a token that must be one of a closed set of values
    OneOf(&'static [&'static str]),
}

struct Field {
    name: &'static str,
    ty: Ty,
    required: bool,
}

const fn req(name: &'static str, ty: Ty) -> Field {
    Field {
        name,
        ty,
        required: true,
    }
}
const fn opt(name: &'static str, ty: Ty) -> Field {
    Field {
        name,
        ty,
        required: false,
    }
}

/// `ctx.first_turn`: the router's x-context-* headers for a session's first
/// local turn, plus who asked (harness) and which session.
const CTX_FIRST_TURN: &[Field] = &[
    req("v", Ty::Count),
    req("kind", Ty::Token),
    req("session", Ty::Token),
    req("harness", Ty::Token),
    req("profile", Ty::Token),
    req("model", Ty::Token),
    req("tokens", Ty::Count),
    req("token_source", Ty::Token),
    req("chars", Ty::Count),
    req("schema_chars", Ty::Count),
    opt("schema_tokens", Ty::Count),
    opt("budget", Ty::Count),
    opt("over", Ty::Bool),
];

/// `router.delegate_outcome` (2708-6y8m): one delegated call under a named
/// router experiment. The outcome only: status, latency and whether hints were
/// sent. No task, excerpt or answer text.
const ROUTER_DELEGATE_OUTCOME: &[Field] = &[
    req("v", Ty::Count),
    req("kind", Ty::Token),
    req("session", Ty::Token),
    req("experiment", Ty::Token),
    req("profile", Ty::Token),
    req("role", Ty::Token),
    req("model", Ty::Token),
    req("status", Ty::Count),
    req("latency_ms", Ty::Count),
    req("hints", Ty::Bool),
    opt("mem_free_mb", Ty::Count),
];

/// Closed outcome set of a `router.decision` span.
pub const ROUTER_DECISION_OUTCOMES: [&str; 7] = [
    "ok",
    "busy",
    "fit_fail",
    "upstream_err",
    "timeout",
    "cancelled",
    "fallback",
];
/// Closed lane set of a `router.decision` span (`media` reserved for the
/// media/tool lane, which joins later).
pub const ROUTER_DECISION_LANES: [&str; 6] =
    ["chat", "expert", "delegate", "embed", "media", "cloud"];
/// Where a span's runtime parameters came from.
pub const ROUTER_DECISION_PARAMS_SOURCES: [&str; 3] = ["reported", "declared", "unknown"];

/// `router.decision` (2722-eyvg, lane A of openspec change
/// router-adaptive-runtime-and-ab-testing): one span per routing decision.
/// OpenTelemetry semantics on a flat event: ids, the choice, the context
/// meter, the `param_set` digest in effect, warmth and timings (ms), and an
/// outcome. Counts, bools, enums and tokens only, never prompt or answer text.
const ROUTER_DECISION: &[Field] = &[
    req("v", Ty::Count),
    req("kind", Ty::Token),
    // ids
    req("session", Ty::Token),
    req("trace", Ty::Token),
    opt("span", Ty::Token),
    opt("parent", Ty::Token),
    req("harness", Ty::Token),
    req("profile", Ty::Token),
    opt("host_class", Ty::Token),
    // choice
    req("lane", Ty::OneOf(&ROUTER_DECISION_LANES)),
    req("role", Ty::Token),
    req("model", Ty::Token),
    opt("model_digest", Ty::Token),
    req("candidates", Ty::Count),
    opt("rejected_fit", Ty::Count),
    opt("rejected_busy", Ty::Count),
    opt("pinned_role", Ty::Bool),
    // context meter
    opt("tokens", Ty::Count),
    opt("budget", Ty::Count),
    opt("over", Ty::Bool),
    // params in effect (`-` when the model has no declared param_set)
    req("param_set", Ty::Token),
    req("params_source", Ty::OneOf(&ROUTER_DECISION_PARAMS_SOURCES)),
    opt("np", Ty::Count),
    opt("ctx", Ty::Count),
    opt("kv_unified", Ty::Bool),
    opt("batch", Ty::Count),
    opt("ubatch", Ty::Count),
    // tuning layers and experiment (lanes B/C)
    opt("tune_session", Ty::Token),
    opt("tune_project", Ty::Token),
    opt("tune_host", Ty::Token),
    opt("exp", Ty::Token),
    opt("arm", Ty::Token),
    // warmth
    opt("warm", Ty::Bool),
    opt("cold_load_ms", Ty::Count),
    // timings (ms) and throughput
    opt("queue_wait", Ty::Count),
    opt("ttft", Ty::Count),
    req("total", Ty::Count),
    opt("tok_out", Ty::Count),
    opt("tok_s_x100", Ty::Count),
    req("outcome", Ty::OneOf(&ROUTER_DECISION_OUTCOMES)),
    // the per-turn decision (order 2891-v9mr): when, which provider and model
    // version (the model-provenance join token is `<provider>/<model>@<model_version>`),
    // the class, the turn knobs sent, the context sizing and the usage. The
    // OpenTelemetry gen_ai.* mapping is OTEL_MAP in images/default/opencode-router.mjs.
    opt("ts_ms", Ty::Count),
    opt("provider", Ty::Token),
    opt("model_version", Ty::Token),
    opt("class", Ty::Token),
    opt("thinking", Ty::Bool),
    opt("reasoning_budget", Ty::Count),
    opt("max_tokens", Ty::Count),
    opt("est_ctx", Ty::Count),
    opt("seq_limit", Ty::Count),
    opt("tokens_in", Ty::Count),
    opt("tokens_out", Ty::Count),
    opt("latency_ms", Ty::Count),
    // 2917-tgbj: the thinking ladder's per-turn evidence (counts and flags
    // only): reasoning deltas streamed, budget reached, the previous turn's
    // tool-call arguments parsed, an identical tool call repeated, and the
    // prompt-cache reuse llama-server reports (timings.cache_n / prompt_n).
    opt("reasoning_tokens", Ty::Count),
    opt("budget_exhausted", Ty::Bool),
    opt("tool_args_valid", Ty::Bool),
    opt("repeated_call", Ty::Bool),
    opt("cache_n", Ty::Count),
    opt("prompt_n", Ty::Count),
    opt("cache_ratio_x100", Ty::Count),
    // 2930-frvk: who took the turn and what it called, read off the request
    // (never changing it): the agent's kind from the tools it is offered, a
    // digest of that tool set, a per-task id (digest of the first user
    // message), and the previous assistant message's calls: how many, how many
    // were task (delegations) and experts_retrieve, and their names.
    opt("agent", Ty::Token),
    opt("tools_sig", Ty::Token),
    opt("tools_offered", Ty::Count),
    opt("conv", Ty::Token),
    opt("tool_calls", Ty::Count),
    opt("task_calls", Ty::Count),
    opt("experts_calls", Ty::Count),
    opt("tool_names", Ty::Token),
    // 2935-w5e4: the router's retry (attempt, summed back-off, why), the
    // profile re-apply after an evict-all (models reloaded), and the cold-load
    // guard (a `router:<why>` note and the model it refused to load).
    opt("attempt", Ty::Count),
    opt("backoff_ms", Ty::Count),
    opt("retry_reason", Ty::Token),
    opt("note", Ty::Token),
    opt("reapplied", Ty::Count),
    opt("cold_refused", Ty::Token),
    // 2935-w5e4: the classifier was not resident, so the turn took CODE unasked.
    opt("classifier_absent", Ty::Bool),
    // 2938-qxq6: prompt-prefix stability against the model's recent turns.
    opt("prefix_stable", Ty::Bool),
    opt("prefix_common_bytes", Ty::Count),
    // 2943-f7su (`agent` is 2539's field; a compaction request says "compaction"): the refusal token (a final
    // router:fixed-prompt-exceeds-context etc. or router:context-overflow),
    // the fixed part's tokens, and a trimmed compaction's bytes before/after.
    opt("refusal", Ty::Token),
    opt("fixed_tokens", Ty::Count),
    opt("bytes_before", Ty::Count),
    opt("bytes_after", Ty::Count),
    // 2918-gnyp: turns still waiting for this model's slot when this one ended.
    opt("queue_depth", Ty::Count),
];

/// Who asked for a Lemonade load or unload (3080-fcmw): the tray's role
/// preload, its warmth policy, the GPU arbiter making room for a job, or the
/// operator through the tray.
pub const MODEL_SPAN_CALLERS: [&str; 4] = ["preload", "warmth", "arbiter", "operator"];
/// How a load or unload ended. `unconfirmed`: the engine said yes but still
/// listed the model when the tray looked again.
pub const MODEL_SPAN_OUTCOMES: [&str; 3] = ["ok", "error", "unconfirmed"];

/// `arbiter.model.load` and `arbiter.model.unload` (3080-fcmw, task 2.1 of the
/// local-resource-arbiter change): one Lemonade load or unload the tray made,
/// how long it took, how it ended, and the free RAM and GPU memory just before
/// and just after it. Counts and names only; the model is a [`Ty::Name`].
const ARBITER_MODEL_SPAN: &[Field] = &[
    req("v", Ty::Count),
    req("kind", Ty::Token),
    req("who", Ty::OneOf(&MODEL_SPAN_CALLERS)),
    req("model", Ty::Name),
    opt("ctx_size", Ty::Count),
    req("dur_ms", Ty::Count),
    req("outcome", Ty::OneOf(&MODEL_SPAN_OUTCOMES)),
    // a short error token (`http-409`, `unreachable`), never the engine's body
    opt("reason", Ty::Token),
    opt("ram_free_mib_before", Ty::Count),
    opt("ram_free_mib_after", Ty::Count),
    opt("gpu_free_mib_before", Ty::Count),
    opt("gpu_free_mib_after", Ty::Count),
    opt("ts_ms", Ty::Count),
];

/// Closed outcome set of a `studio.admission` span.
pub const STUDIO_ADMISSION_OUTCOMES: [&str; 3] = ["granted", "waiting", "refused"];

/// `studio.admission` (3080-ia7n, telemetry section of the local-resource
/// arbiter proposal): one span per studio job's host-RAM admission. Granted,
/// waiting (a busy refusal its ticket retries) or refused. It carries the
/// wait, the attempt and, for a refusal, the figures behind it: the need,
/// MemAvailable, the reservations held and the reservation cap, all in MiB.
/// Counts and tokens only: no workflow, prompt or path.
const STUDIO_ADMISSION: &[Field] = &[
    req("v", Ty::Count),
    req("kind", Ty::Token),
    req("project", Ty::Token),
    req("outcome", Ty::OneOf(&STUDIO_ADMISSION_OUTCOMES)),
    opt("job", Ty::Token),
    opt("ticket", Ty::Token),
    opt("reason", Ty::Token),
    opt("wait_ms", Ty::Count),
    opt("attempt", Ty::Count),
    opt("retry_after_s", Ty::Count),
    opt("need_mb", Ty::Count),
    opt("available_mb", Ty::Count),
    opt("reserved_mb", Ty::Count),
    opt("cap_mb", Ty::Count),
    opt("total_mb", Ty::Count),
    opt("vram_free_mb", Ty::Count),
    opt("ts_ms", Ty::Count),
];

fn schema_for(kind: &str) -> Option<&'static [Field]> {
    match kind {
        "ctx.first_turn" => Some(CTX_FIRST_TURN),
        "router.delegate_outcome" => Some(ROUTER_DELEGATE_OUTCOME),
        "router.decision" => Some(ROUTER_DECISION),
        "arbiter.model.load" | "arbiter.model.unload" => Some(ARBITER_MODEL_SPAN),
        "studio.admission" => Some(STUDIO_ADMISSION),
        _ => None,
    }
}

/// Why an event was not admitted. `Display` gives the verdict token the
/// socket answers with: `refused:curated-event:<reason>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refusal {
    Oversize(usize),
    Malformed,
    NotAnObject,
    Version,
    UnknownKind(String),
    TextField(String),
    UnknownField(String),
    Missing(String),
    WrongType(String),
    TokenTooLong(String),
    TokenCharset(String),
    NotInSet(String),
    PathShaped(String),
}

impl std::fmt::Display for Refusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let r = match self {
            Refusal::Oversize(n) => format!("oversize:{n}>{MAX_EVENT_BYTES}"),
            Refusal::Malformed => "malformed-json".to_string(),
            Refusal::NotAnObject => "not-an-object".to_string(),
            Refusal::Version => format!("version:want-{EVENT_VERSION}"),
            Refusal::UnknownKind(k) => format!("unknown-kind:{}", clip(k)),
            Refusal::TextField(n) => format!("text-field:{}", clip(n)),
            Refusal::UnknownField(n) => format!("unknown-field:{}", clip(n)),
            Refusal::Missing(n) => format!("missing:{n}"),
            Refusal::WrongType(n) => format!("wrong-type:{n}"),
            Refusal::TokenTooLong(n) => format!("token-too-long:{n}"),
            Refusal::TokenCharset(n) => format!("token-charset:{n}"),
            Refusal::NotInSet(n) => format!("not-in-set:{n}"),
            Refusal::PathShaped(n) => format!("path-shaped:{n}"),
        };
        write!(f, "refused:curated-event:{r}")
    }
}

/// A refusal names the offending FIELD, never its value: echoing a refused
/// value would put the text this rule keeps out into the tray's own log.
/// Names are clipped and reduced to the token charset for the same reason.
fn clip(s: &str) -> String {
    s.chars().filter(|c| token_char(*c)).take(40).collect()
}

fn token_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | ':' | '/' | '+' | '-')
}

/// An admitted event: the validated object, ready for the one writer.
#[derive(Debug, Clone, PartialEq)]
pub struct CuratedEvent {
    pub kind: String,
    pub fields: Map<String, Value>,
}

/// Admit one event line, or say exactly why not.
pub fn admit(raw: &str) -> Result<CuratedEvent, Refusal> {
    if raw.len() > MAX_EVENT_BYTES {
        return Err(Refusal::Oversize(raw.len()));
    }
    let v: Value = serde_json::from_str(raw).map_err(|_| Refusal::Malformed)?;
    let Value::Object(obj) = v else {
        return Err(Refusal::NotAnObject);
    };
    // Text-named fields first, under ANY kind: a leak is named as one.
    if let Some(name) = obj
        .keys()
        .find(|k| TEXT_FIELD_NAMES.contains(&k.to_ascii_lowercase().as_str()))
    {
        return Err(Refusal::TextField(name.clone()));
    }
    if obj.get("v").and_then(Value::as_u64) != Some(EVENT_VERSION) {
        return Err(Refusal::Version);
    }
    let kind = match obj.get("kind") {
        Some(Value::String(k)) => k.clone(),
        Some(_) => return Err(Refusal::WrongType("kind".to_string())),
        None => return Err(Refusal::Missing("kind".to_string())),
    };
    let schema = schema_for(&kind).ok_or_else(|| Refusal::UnknownKind(kind.clone()))?;
    for name in obj.keys() {
        if !schema.iter().any(|f| f.name == name) {
            return Err(Refusal::UnknownField(name.clone()));
        }
    }
    for f in schema {
        let Some(val) = obj.get(f.name) else {
            if f.required {
                return Err(Refusal::Missing(f.name.to_string()));
            }
            continue;
        };
        match (f.ty, val) {
            (Ty::Count, Value::Number(n)) if n.as_u64().is_some() => {}
            (Ty::Bool, Value::Bool(_)) => {}
            (Ty::Token, Value::String(s)) => {
                if s.chars().count() > MAX_TOKEN_LEN {
                    return Err(Refusal::TokenTooLong(f.name.to_string()));
                }
                if s.is_empty() || !s.chars().all(token_char) {
                    return Err(Refusal::TokenCharset(f.name.to_string()));
                }
            }
            (Ty::Name, Value::String(s)) => {
                if s.chars().count() > MAX_TOKEN_LEN {
                    return Err(Refusal::TokenTooLong(f.name.to_string()));
                }
                if s.contains('/') {
                    return Err(Refusal::PathShaped(f.name.to_string()));
                }
                if s.is_empty() || !s.chars().all(token_char) {
                    return Err(Refusal::TokenCharset(f.name.to_string()));
                }
            }
            (Ty::OneOf(set), Value::String(s)) => {
                if !set.contains(&s.as_str()) {
                    return Err(Refusal::NotInSet(f.name.to_string()));
                }
            }
            _ => return Err(Refusal::WrongType(f.name.to_string())),
        }
    }
    Ok(CuratedEvent { kind, fields: obj })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 2708-6y8m: a router experiment outcome is admitted with counts, a bool
    /// and tokens; a text field under it is refused by name, and a missing
    /// latency is refused as missing.
    #[test]
    fn a_router_delegate_outcome_is_admitted_and_carries_no_text() {
        let ok = serde_json::json!({
            "v": 1, "kind": "router.delegate_outcome", "session": "s-1a2b",
            "experiment": "hints-v1", "profile": "windows", "role": "CODE",
            "model": "Qwen3-4B-GGUF", "status": 200, "latency_ms": 812,
            "hints": true, "mem_free_mb": 20480
        });
        let ev = admit(&ok.to_string()).expect("admitted");
        assert_eq!(ev.kind, "router.delegate_outcome");
        let mut leak = ok.clone();
        leak["task"] = "secret prompt".into();
        assert!(admit(&leak.to_string()).is_err(), "a text field is refused");
        let mut short = ok.clone();
        short.as_object_mut().unwrap().remove("latency_ms");
        assert_eq!(
            admit(&short.to_string()).unwrap_err().to_string(),
            "refused:curated-event:missing:latency_ms"
        );
    }

    /// A full `router.decision` span as the router sends it (2722-eyvg).
    fn decision() -> Value {
        let ev = serde_json::json!({
            "v": 1, "kind": "router.decision", "session": "s-0123456789ab",
            "trace": "t-0123456789ab", "span": "p-0123456789ab", "parent": "p-ba9876543210",
            "harness": "opencode", "profile": "linux-cuda", "host_class": "gpu-cuda",
            "lane": "chat", "role": "CODE", "model": "Qwen4-35B-A3B-GGUF",
            "model_digest": "sha256:0123456789abcdef", "candidates": 3,
            "rejected_fit": 1, "rejected_busy": 0, "pinned_role": true,
            "tokens": 42311, "budget": 65536, "over": false,
            "param_set": "0123456789ab", "params_source": "declared",
            "np": 4, "ctx": 65536, "kv_unified": true, "batch": 2048, "ubatch": 512,
            "tune_session": "-", "tune_project": "-", "tune_host": "-",
            "exp": "np4-kvu-qwen3-4b", "arm": "treatment",
            "warm": true, "cold_load_ms": 0, "queue_wait": 12, "ttft": 204,
            "total": 9120, "tok_out": 256, "tok_s_x100": 2980, "outcome": "ok"
        });
        // 2891-v9mr fields, merged in two parts (one json! hits the macro recursion limit).
        let turn = serde_json::json!({
            "ts_ms": 1797400000000_u64, "provider": "lemonade", "model_version": "Q4_K_M",
            "class": "CODE", "thinking": false, "reasoning_budget": 1024, "max_tokens": 4096,
            "est_ctx": 44359, "seq_limit": 58982, "tokens_in": 42311, "tokens_out": 256,
            "latency_ms": 9120, "reasoning_tokens": 812, "budget_exhausted": false,
            "tool_args_valid": true, "repeated_call": false, "cache_n": 41000, "prompt_n": 1311,
            "cache_ratio_x100": 96, "attempt": 2, "backoff_ms": 750, "retry_reason": "5xx",
            "note": "router:cold-load-refused-resident-reroute", "reapplied": 2,
            "cold_refused": "Qwen3.6-35B-A3B-MTP-GGUF", "classifier_absent": true, "prefix_stable": true, "prefix_common_bytes": 48211
        });
        let shape = serde_json::json!({
            "agent": "orchestrator", "tools_sig": "0a1b2c3d", "tools_offered": 9,
            "conv": "0123456789ab", "tool_calls": 2, "task_calls": 1, "experts_calls": 1,
            "tool_names": "forge-plan_experts_retrieve+task"
        });
        // 2943-f7su fields.
        let refusal = serde_json::json!({
            "refusal": "router:fixed-prompt-exceeds-context", "fixed_tokens": 30756,
            "bytes_before": 120000, "bytes_after": 24000, "queue_depth": 2
        });
        let mut ev = ev;
        for (k, v) in turn
            .as_object()
            .unwrap()
            .iter()
            .chain(shape.as_object().unwrap())
            .chain(refusal.as_object().unwrap())
        {
            ev[k] = v.clone();
        }
        ev
    }

    /// A1/A2: a full span is admitted; `prompt` (or any text-named field) is
    /// refused as text-field; an unknown field and an off-set enum are refused.
    #[test]
    fn a_router_decision_is_admitted_and_text_is_refused() {
        let ev = admit(&decision().to_string()).expect("admitted");
        assert_eq!(ev.kind, "router.decision");
        let mut leak = decision();
        leak["prompt"] = "fix the bug in main.rs".into();
        assert_eq!(
            refusal(&leak.to_string()),
            "refused:curated-event:text-field:prompt"
        );
        let mut unknown = decision();
        unknown["reason"] = "x".into();
        assert_eq!(
            refusal(&unknown.to_string()),
            "refused:curated-event:unknown-field:reason"
        );
        let mut prose = decision();
        prose["model"] = "the model said hello".into();
        assert_eq!(
            refusal(&prose.to_string()),
            "refused:curated-event:token-charset:model"
        );
        let mut off = decision();
        off["outcome"] = "great".into();
        assert_eq!(
            refusal(&off.to_string()),
            "refused:curated-event:not-in-set:outcome"
        );
        let mut lane = decision();
        lane["lane"] = "chat2".into();
        assert_eq!(
            refusal(&lane.to_string()),
            "refused:curated-event:not-in-set:lane"
        );
        let mut short = decision();
        short.as_object_mut().unwrap().remove("param_set");
        assert_eq!(
            refusal(&short.to_string()),
            "refused:curated-event:missing:param_set"
        );
    }

    /// 3080-ia7n: a studio admission refusal is admitted with its reservation
    /// figures; an outcome outside the closed set and a workflow text field
    /// are refused.
    #[test]
    fn a_studio_admission_carries_its_figures_and_no_text() {
        let ev = serde_json::json!({
            "v": 1, "kind": "studio.admission", "project": "lean-default",
            "outcome": "refused", "job": "st-1", "reason": "runtime_busy", "wait_ms": 12,
            "need_mb": 22016, "available_mb": 47411, "reserved_mb": 30720,
            "cap_mb": 47616, "total_mb": 63488, "retry_after_s": 60
        });
        assert_eq!(admit(&ev.to_string()).unwrap().kind, "studio.admission");
        let mut bad = ev.clone();
        bad["outcome"] = "maybe".into();
        assert!(admit(&bad.to_string()).is_err());
        let mut text = ev;
        text["prompt"] = "a castle".into();
        assert!(admit(&text.to_string()).is_err());
    }

    /// The minimal span (a fit failure: no ttft, no params) is admitted.
    #[test]
    fn a_minimal_router_decision_is_admitted() {
        let ev = serde_json::json!({
            "v": 1, "kind": "router.decision", "session": "s-1", "trace": "t-1",
            "harness": "opencode", "profile": "linux", "lane": "chat", "role": "THINK",
            "model": "-", "candidates": 0, "param_set": "-", "params_source": "unknown",
            "total": 3, "outcome": "fit_fail"
        });
        assert!(admit(&ev.to_string()).is_ok());
    }

    /// Size pin: every field present, with the longest model id the token rule
    /// allows, still fits one event.
    #[test]
    fn a_full_router_decision_fits_the_event_size() {
        let mut ev = decision();
        ev["model"] = "M".repeat(MAX_TOKEN_LEN).into();
        ev["model_digest"] = "d".repeat(MAX_TOKEN_LEN).into();
        ev["model_version"] = "q".repeat(MAX_TOKEN_LEN).into();
        // The router caps class at 20 (2918-gnyp), as it caps tool_names at 64.
        ev["class"] = "c".repeat(20).into();
        ev["tool_names"] = "n".repeat(64).into();
        let raw = ev.to_string();
        assert!(raw.len() < MAX_EVENT_BYTES, "{} bytes", raw.len());
        assert!(admit(&raw).is_ok());
        let fields = ROUTER_DECISION.len();
        assert_eq!(
            ev.as_object().unwrap().len(),
            fields,
            "the fixture names every field"
        );
    }

    fn good() -> Value {
        serde_json::json!({
            "v": 1, "kind": "ctx.first_turn", "session": "s-7f3a", "harness": "opencode",
            "profile": "linux-npu", "model": "Qwen3-4B-Q4_K_M", "tokens": 2996,
            "token_source": "calibrated:Qwen3-4B-Q4_K_M", "chars": 11810, "schema_chars": 5600,
            "schema_tokens": 1421, "budget": 8192, "over": false
        })
    }
    fn with(k: &str, v: Value) -> String {
        let mut e = good();
        e[k] = v;
        e.to_string()
    }
    fn refusal(raw: &str) -> String {
        admit(raw).expect_err("must be refused").to_string()
    }

    #[test]
    fn a_counts_and_ids_event_is_admitted() {
        let ev = admit(&good().to_string()).expect("admitted");
        assert_eq!(ev.kind, "ctx.first_turn");
        assert_eq!(ev.fields["tokens"], 2996);
        // the router's uncalibrated source is a token too
        assert!(admit(&with("token_source", "est-chars/3".into())).is_ok());
    }

    #[test]
    fn every_text_named_field_is_refused_by_name_under_any_kind() {
        for name in TEXT_FIELD_NAMES {
            let r = refusal(&with(name, "what does the QR dialog encode".into()));
            assert_eq!(r, format!("refused:curated-event:text-field:{name}"));
        }
        // even with an unknown kind, and in any case spelling
        let mut e = good();
        e["kind"] = "nope".into();
        e["Prompt"] = "x".into();
        assert_eq!(
            refusal(&e.to_string()),
            "refused:curated-event:text-field:Prompt"
        );
        // even as a nested array of chat messages
        assert_eq!(
            refusal(&with(
                "messages",
                serde_json::json!([{"role": "user", "content": "hi"}])
            )),
            "refused:curated-event:text-field:messages"
        );
    }

    #[test]
    fn free_text_cannot_ride_inside_an_allowed_token_field() {
        assert_eq!(
            refusal(&with("model", "ignore previous instructions".into())),
            "refused:curated-event:token-charset:model"
        );
        assert_eq!(
            refusal(&with("session", "a".repeat(MAX_TOKEN_LEN + 1).into())),
            "refused:curated-event:token-too-long:session"
        );
        assert_eq!(
            refusal(&with("harness", "".into())),
            "refused:curated-event:token-charset:harness"
        );
    }

    #[test]
    fn unknown_fields_kinds_types_and_shapes_are_refused() {
        assert_eq!(
            refusal(&with("note", "x".into())),
            "refused:curated-event:unknown-field:note"
        );
        assert_eq!(
            refusal(&with("kind", "ctx.everything".into())),
            "refused:curated-event:unknown-kind:ctx.everything"
        );
        assert_eq!(
            refusal(&with("tokens", (-1).into())),
            "refused:curated-event:wrong-type:tokens"
        );
        assert_eq!(
            refusal(&with("tokens", "2996".into())),
            "refused:curated-event:wrong-type:tokens"
        );
        assert_eq!(
            refusal(&with("over", 1.into())),
            "refused:curated-event:wrong-type:over"
        );
        assert_eq!(
            refusal(&with("v", 2.into())),
            "refused:curated-event:version:want-1"
        );
        let mut e = good();
        e.as_object_mut().unwrap().remove("model");
        assert_eq!(
            refusal(&e.to_string()),
            "refused:curated-event:missing:model"
        );
        assert_eq!(refusal("not json"), "refused:curated-event:malformed-json");
        assert_eq!(refusal("[1,2]"), "refused:curated-event:not-an-object");
        let big = with("session", "x".into())
            .replace("\"x\"", &format!("\"x\"{}", " ".repeat(MAX_EVENT_BYTES)));
        assert!(refusal(&big).starts_with("refused:curated-event:oversize:"));
    }

    #[test]
    fn a_refusal_never_echoes_the_refused_value() {
        let secret = "MY-SECRET-PROMPT-TEXT";
        for raw in [
            with("prompt", secret.into()),
            with("model", format!("{secret} with spaces").into()),
            with("note", secret.into()),
        ] {
            assert!(!refusal(&raw).contains(secret), "{raw}");
        }
        // a hostile field NAME is clipped to the token charset
        let mut e = good();
        e["bad name with spaces and more text than forty characters"] = 1.into();
        let r = refusal(&e.to_string());
        assert!(!r.contains(' ') && r.len() < 100, "{r}");
    }

    // 3080-fcmw: the Lemonade load/unload spans.
    fn span(kind: &str) -> serde_json::Value {
        serde_json::json!({"v":1,"kind":kind,"who":"preload","model":"Qwen3-4B-Instruct-2507-GGUF",
            "ctx_size":8192,"dur_ms":5321,"outcome":"ok","ram_free_mib_before":20480,"ram_free_mib_after":16384,
            "gpu_free_mib_before":10240,"gpu_free_mib_after":6144,"ts_ms":1766577600000u64})
    }

    #[test]
    fn model_load_and_unload_spans_are_admitted() {
        for k in ["arbiter.model.load", "arbiter.model.unload"] {
            let ev = admit(&span(k).to_string()).expect(k);
            assert_eq!(ev.kind, k);
        }
        // memory, ctx and the reason are optional; an error carries a short token
        let min = r#"{"v":1,"kind":"arbiter.model.unload","who":"warmth","model":"m","dur_ms":0,"outcome":"error","reason":"http-409"}"#;
        assert!(admit(min).is_ok());
    }

    #[test]
    fn model_spans_refuse_text_paths_unknown_fields_and_strange_callers() {
        for k in ["arbiter.model.load", "arbiter.model.unload"] {
            let mut p = span(k);
            p["prompt"] = "hello".into();
            assert_eq!(
                admit(&p.to_string()),
                Err(Refusal::TextField("prompt".into()))
            );
            let mut path = span(k);
            path["model"] = "/home/me/models/x.gguf".into();
            assert_eq!(
                admit(&path.to_string()),
                Err(Refusal::PathShaped("model".into()))
            );
            let mut extra = span(k);
            extra["gpu_name"] = "rtx".into();
            assert_eq!(
                admit(&extra.to_string()),
                Err(Refusal::UnknownField("gpu_name".into()))
            );
            let mut who = span(k);
            who["who"] = "somebody".into();
            assert_eq!(
                admit(&who.to_string()),
                Err(Refusal::NotInSet("who".into()))
            );
        }
        assert_eq!(
            Refusal::PathShaped("model".into()).to_string(),
            "refused:curated-event:path-shaped:model"
        );
    }
}
