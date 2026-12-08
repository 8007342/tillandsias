## Why

The in-forge ModelRouter (`images/default/opencode-router.mjs`) sits at the
critical intersection: every local turn passes through one `pick()`, and a
poor choice (wrong model, `--parallel 1` where 4 slots would serve, a cold
model chosen over a warm one) is amplified across every round of every
session. Today the router's choices are invisible after the fact (only
`ctx.first_turn` reaches the A4 socket), runtime parameters are fixed
constants in `lemonade-lane.sh` and the role map, and no mechanism exists to
change a parameter and learn honestly whether it helped.

Seed measurements (doris, RTX-class Windows host) show the stakes: Qwen3-4B
`-np 4 --kv-unified` serves 57.0 tok/s aggregate at 4 concurrent requests vs
21.7 at `-np 1`, with no single-request regression; embedder `-np 2`, batch
32 vs 16, and NPU FLM parallelism gave nothing. Wins are model- and
lane-specific, so they must be measured per arm, not assumed globally.

Operator directive 2026-12-08: the router should wire a mix of models, tools
and parallelism matching each round's expected workload, adapt over time,
and the coordinator owns A/B testing with Local Models and LocalExperts.

## What Changes

- **Decision spans.** The router emits one OpenTelemetry-shaped span per
  routing decision (chosen model, candidate count, ctx, params-in-effect
  digest, cold/warm, queue wait, TTFT, tok/s, outcome) through the existing
  A4 metrics socket as a new curated kind `router.decision`. Local only.
- **Runtime parameter trace.** Every parameter a local model runs with
  (ctx_size, llamacpp_args, parallelism, kv mode, batch) is recorded as a
  canonical `param_set` with a stable digest, so each change is attributable.
- **Layered tunings.** Session (ephemeral, in router memory), Project and
  Host (durable, state dir outside git) layers, merged in a fixed order into
  the decision context; each layer's contribution is observed separately.
- **Advisory runtime hints** router→backend (parallelism, ctx, priority,
  cold/warm penalty), each carrying its source measurement (absorbs order
  2708-6y8m). The tray stays the only load owner.
- **A/B experiments** owned by the coordinator: named flag, unit of
  randomisation = session, pinned arms, minimum sample, bootstrap CIs, and
  a verdict before any tuning becomes durable.
- **Optional classifier slot** (Bonsai 1.7B/4B candidates) proposing
  model+params per prompt, run only as an experiment arm.

Not changed: load ownership (tray, `load_admission`), the media/tool lane
(yoga's row, referenced not redesigned), ROUTE-1..5 semantics.

## Capabilities

### New Capabilities
- `router-adaptive-runtime`: decision spans, param-set trace, tuning layers,
  runtime hints, and the A/B experiment contract.

### Modified Capabilities
- None. `inference-policy-router` ROUTE-1 is honoured as written: tunings and
  hints enter the pure `route()` as data; no delta is needed.

## Impact

- `images/default/opencode-router.mjs` (span emission, hints, session layer,
  arm assignment), `images/default/local-models-roles.json` (param sets).
- `crates/tillandsias-metrics` (`curated.rs` schemas, digest, rollup).
- `crates/tillandsias-headless` (`warmth.rs` cold/warm signal, CAP fields,
  host tuning store, load_admission honouring a verdict's param set).
- Litmus: `litmus-router-runtime-hints.yaml` (2708-6y8m), new
  `litmus-router-decision-span.yaml`, `litmus-router-ab-verdict.yaml`.
