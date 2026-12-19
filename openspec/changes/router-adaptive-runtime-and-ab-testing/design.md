## Context

- Router: `images/default/opencode-router.mjs`. `pick()` scores role models
  (`local-models-roles.json`, profile per host), `pickResident()` keeps to a
  loaded model under `max_resident`, `meter()` sets `x-context-*` headers,
  `emitFirstTurn()` sends one `ctx.first_turn` event per session to the A4
  socket (`OPENCODE_ROUTER_METRICS_SOCKET`).
- A4 (`crates/tillandsias-metrics`, PRs #2120/#2126): `curated::admit()` is a
  closed per-kind allowlist; tokens only (`[A-Za-z0-9._:/+-]`, <=128 chars),
  no nesting, <=2048 bytes, text-named fields refused. `curated_digest`
  appends admitted lines to a per-day file in the state dir;
  `curated_rollup` produces the weekly counts-only rollup, the only thing
  that enters the repo (`tillandsias metrics-rollup <YYYY-Www>`).
- CAP (`capability.rs`): static host record, epoch-cached. Warmth
  (`warmth.rs`): tray-owned residency state machine, every load through
  `load_admission`, event-driven, one 15-minute reconcile.
- Params live today in `lemonade-lane.sh`
  (`TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT`: model|ctx|llamacpp_args, all
  `--parallel 1`) and the role map (`chat_ctx_size`, `preload`).
- Order 2708-6y8m (router runtime hints, yolanda, ready) is folded into lane
  B of this change; its exit criteria are kept verbatim.

## Goals / Non-Goals

Goals: make every routing decision observable; make every runtime parameter
attributable; let parameters change per session/project/host; let the
coordinator run honest A/B tests and promote only verdicts.

Non-goals: an external OTel collector; router-owned loads; sub-minute
sampling; redesigning media/tool routing (image/music/SFX/TTS/STT via
Lemonade, ComfyUI, Studio, headless Blender) — that is yoga's separate row,
and this change only reserves `lane=media` in the span so it can join later.

## Hard constraints (binding)

1. **Privacy.** No prompt, answer, excerpt or tool-argument text in any span,
   event, metric, tuning or experiment record. Spans carry counts, ids,
   params, timings, enums. Enforced at `curated::admit()` (new kinds get
   closed allowlists; the text-name refusal applies) and by a litmus arm that
   feeds a span with a `prompt` field and expects `refused:curated-event:text-field`.
2. **Local-only export.** Spans go to the A4 socket (tray) or, when the
   socket is absent, a local NDJSON file in the forge state dir. No OTLP
   exporter, no network endpoint by default; an external collector would
   need a separate change and operator approval.
3. **One load owner.** The router never calls `/load`, `/unload` or
   `config set`. Hints are advisory. Only the tray (warmth +
   `load_admission`) applies a param set, and only one that is pinned in a
   running arm or a durable verdict.
4. **No polling faster than minutes.** Resource sampling is event-driven
   (warmth events, PSI, power) plus at most one sample per 5 minutes. The
   router reads the latest sample; it never wakes on its own sub-minute.
5. **Statistical honesty.** Unit, metric, minimum sample, bootstrap CI, and
   pinned arms are declared before an experiment starts (see A/B design).
6. **Session tunings never write durable state.** They live in router memory
   and die with the router process.
7. **Durable state outside git.** Project and Host tunings and experiment
   assignments live in the tray state dir beside the digest; only the A4
   weekly counts-only rollup lands in the repo.
8. **Reuse.** A4 socket/admit/digest/rollup, CAP, `x-context-*`, warmth,
   `load_admission`, the role map. No parallel pipeline.

## What is new vs reused

| Piece | Status |
|---|---|
| Transport (socket, admit, digest, rollup) | reused (A4) |
| `router.decision` curated kind + schema | NEW (in `curated.rs`) |
| `param_set` canonical form + digest | NEW (role map field + Rust/JS twin) |
| Tuning layers + store | NEW (state dir, small JSON) |
| Hint envelope (`x-tillandsias-hint-*`) | NEW (2708-6y8m) |
| Experiment registry + arm assignment | NEW |
| Verdict computation (bootstrap) | NEW, in `tillandsias-metrics` over the digest |
| Cold/warm signal | reused (warmth residency stream) |
| Host resource facts | reused (CAP) + one minutes-scale sample |
| Classifier slot | reuses role `ROUTER` (existing classify path) |

## Decision 1: decision span as a curated event

OpenTelemetry *semantics* (trace_id, span_id, parent, start, duration,
attributes, status) mapped onto a flat A4 event; no OTel SDK in the forge
image. Rationale: the A4 admit rule already gives privacy by construction;
adding an SDK adds an export surface we would then have to disable. A tray
exporter can later translate digest lines to OTLP-file for local tools.

`kind: router.decision`, fields (all tokens/counts/bools):

- ids: `session`, `trace` (per turn), `span`, `parent` (delegate/expert
  calls are child spans), `harness`, `profile`, `host_class`.
- choice: `role`, `model`, `model_digest`, `candidates` (count),
  `rejected_fit`, `rejected_busy` (counts), `pinned_role`, `lane`
  (`chat|expert|delegate|embed|media|cloud`).
- context: `tokens`, `budget`, `over` (from `meter()`).
- params: `param_set` (digest), `np`, `ctx`, `kv_unified`, `batch`,
  `ubatch` — the values the backend reported or the pinned arm declared;
  `params_source` (`reported|declared|unknown`).
- tuning: `tune_session`, `tune_project`, `tune_host` (layer digests or `-`).
- experiment: `exp` (id or `-`), `arm`.
- warmth: `warm` (bool), `cold_load_ms`.
- timings (ms): `queue_wait`, `ttft`, `total`; `tok_out`, `tok_s_x100`.
- `outcome`: `ok|busy|fit_fail|upstream_err|timeout|cancelled|fallback`.

`ctx.first_turn` stays (its consumers exist); `router.decision` is emitted
every turn. Field count stays under 2048 bytes; a size test pins it.
Emission is fire-and-forget on the same connection pattern as
`emitFirstTurn()`, never on the response's critical path.

## Decision 2: every runtime parameter is a `param_set`

A `param_set` is the canonical, sorted `key=value` list of everything a local
model runs with: `ctx_size`, `np`, `kv_unified`, `b`, `ub`, `ctk`, `ctv`,
`fa`, `n_cpu_moe`, `spec_type`, backend (`llamacpp:cuda|vulkan|flm|...`),
and `model_digest`. Its id is the first 12 hex of sha256 over the canonical
form. The role map gains `param_sets: {id: {...}}` and each preload entry
names one; `lemonade-lane.sh`'s resident list is generated from (or checked
against) it, so the lane and the router cannot disagree silently. Any param
change is a new id, so A/B attribution is by id, never by inference.

## Decision 3: tuning layers

Three layers, merged in fixed precedence **Session > Project > Host >
role-map default**, field by field:

- **PerformanceTuningsPerSession** — router memory, keyed by `SESSION_ID`.
  Written by the router from observed outcomes in this session (e.g. a role
  that timed out twice falls back earlier). Never persisted.
- **PerProject** — `<state>/tunings/project/<project-id>.json`.
- **PerHost** — `<state>/tunings/host.json`.

Durable layers are written ONLY by the tray, ONLY from a promoted verdict
(Decision 5), carrying `verdict_id`, `param_set`, `promoted_at`, `expires_at`
(default 30 days, then re-test). The router reads them via the CAP/forge-plan
resource path it already trusts (mounted read-only into the forge). Each
span carries all three layer digests so a layer's effect is separable.

## Decision 4: runtime hints (absorbs 2708-6y8m)

Envelope per hint: `name`, `value`, `source` (measurement id: a digest
event, a CAP field, or a warmth event), `sampled_at`. Sent as
`x-tillandsias-hint-<name>: <value>;src=<id>;at=<unix>` on delegated calls.
Initial hints: `parallelism`, `ctx`, `priority` (from workload class
CLASS-1), `cold_penalty_ms` (from warmth + measured cold loads).
Rules: a hint without a source is never emitted; a backend ignoring hints is
served byte-identically; the tray MAY act on `parallelism` only by selecting
an already-pinned `param_set` through `load_admission`, never by editing
args from a header. Per-turn "expected workload" = (lane, CLASS-1 class,
concurrent in-flight count, ctx tokens) and is what the hints and the
classifier condition on.

Classifier slot: an experiment arm may set `chooser=classifier:<model>`;
the router asks the `ROUTER` role model (Bonsai 1.7B/4B are the candidates,
pinned by digest) for a (role, param_set) choice from a closed menu, using
counts/class features only in the span. Its latency is charged to the arm's
TTFT. It is never the default without a verdict.

## Decision 5: A/B design

- **Owner.** The coordinator registers experiments; hosts run them. Registry
  `<state>/experiments.json`, distributed like tunings; enabled only when the
  host's `TILLANDSIAS_ROUTER_EXPERIMENTS` flag lists the experiment id.
- **Unit of randomisation: the session** (not the turn: turns in one session
  share KV cache and warmth, so they are not independent). Assignment =
  hash(session, exp) mod arms; sticky for the session. Spans are analysed
  per session (session mean), never pooled per turn.
- **Pinned arms.** Each arm pins `model_digest`, `profile`, `param_set`, and
  chooser. A span whose reported params differ from its arm's pin is
  counted as `contaminated` and excluded; >5% contamination voids the run.
- **One primary metric, declared up front.** e.g. session-mean TTFT p50,
  aggregate tok/s, or `ok`-outcome rate. Guardrails (outcome rate, p95 TTFT,
  cold loads) must not regress beyond a declared margin.
- **Minimum sample** before any verdict: >=30 sessions per arm and >=7 days
  or the declared count, whichever is later; no peeking-based early stop
  (verdicts computed only at the declared horizon).
- **Statistic.** Difference of arm means of session-level metric with a
  10,000-resample percentile bootstrap 95% CI, fixed seed recorded.
  Verdict `promote` only if the CI excludes 0 in the good direction and no
  guardrail CI crosses its margin; otherwise `keep-control` or
  `inconclusive`. Computed by a `tillandsias metrics-verdict <exp>` command
  over the digest (no network, no repo write).
- **Promotion.** Only a `promote` verdict writes a durable tuning, at the
  scope the experiment declared (project or host). The verdict record
  (counts, CI bounds, seed, arms) goes into the weekly rollup, counts-only.
- **Regime.** Every verdict is tagged with host_class and profile; a host
  verdict does not transfer to another host class without its own run.

Seed experiment (doris numbers as the prior, not the verdict):
`exp np4-kvu-qwen3-4b`: control `np=1`, treatment `np=4 kv_unified=1`, same
digest/ctx; primary = aggregate tok/s under >=2 concurrent sessions;
guardrail = single-request TTFT. Not run for the embedder or NPU FLM lanes,
where the seed showed no gain.

## Lanes

| Lane | Owner | Scope | PR bundle |
|---|---|---|---|
| A — spans + param trace | yoga (Rust), yolanda (router) | `router.decision` schema in `curated.rs`; `param_sets` in role map + digest twin; router emits per turn | PR 1 |
| B — hints + session layer | yolanda | 2708-6y8m hints, session tunings, workload descriptor, classifier slot (flag-off) | PR 2 |
| C — tray: durable layers, warmth, verdict | memo (tray/linux), yoga (metrics) | tuning store, `metrics-verdict`, load_admission honours pinned param sets, warm/cold into spans | PR 3 |
| D — live measurement | doris | run seed experiment on Windows; record regime | evidence, no code PR |

A and B may land together (both touch the router) if review allows.

## Exit criteria (each fails on today's code)

- A1: a turn through the router yields a `router.decision` line in the day
  digest with `model`, `param_set`, `ttft`, `outcome`; today no such kind
  exists and `admit()` refuses it as unknown-kind.
- A2: a `router.decision` carrying a `prompt` field is refused
  `text-field`; one with an unknown field is refused.
- A3: changing one llamacpp arg in the role map changes `param_set` in the
  next span; `lemonade-lane.sh`'s resident list disagreeing with the role
  map fails a check.
- B1–B4: 2708-6y8m's four exit criteria, verbatim.
- B5: two sessions with the session layer set produce different
  `tune_session` digests; restarting the router leaves no file behind.
- C1: `metrics-verdict` on a fixture digest with 29 sessions in one arm
  returns `inconclusive:min-sample`; with a known effect returns `promote`
  and CI bounds matching a fixed-seed expectation.
- C2: a durable tuning file without a `verdict_id` is refused by the
  loader; a session-layer write path to the state dir does not exist (grep
  guard over the router).
- C3: the weekly rollup contains experiment verdict counts and no field
  outside the counts allowlist.
- D1: seed experiment reaches a verdict on doris with regime attached.

## Risks / Trade-offs

- Per-turn events raise digest volume (~1 line/turn); bounded by the day
  file and the existing rollup. Acceptable.
- Lemonade may not report effective args; then `params_source=declared` and
  the arm pin is the source of truth. Flagged in spans, not hidden.
- Small fleets make 30 sessions/arm slow; we accept slow verdicts over false
  ones.
- Classifier latency could erase its gain; that is exactly what its arm
  measures.

## Open questions (operator)

1. Default tuning expiry: 30 days then re-test, or indefinite?
2. May experiments run on the operator's own sessions by default, or only on
   forge/agent sessions?
3. Should a later tray exporter write OTLP-JSON files for local tools
   (Jaeger/Grafana on loopback), or stay digest-only?
4. Classifier candidates: approve pulling Bonsai 1.7B/4B (licence check
   via accept-licence if needed)?
