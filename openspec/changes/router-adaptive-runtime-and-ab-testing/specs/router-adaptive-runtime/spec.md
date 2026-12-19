## ADDED Requirements

### Requirement: SPAN-1 — Every routing decision emits a local, text-free span
The router SHALL emit one `router.decision` curated event per routing decision through the A4 metrics socket (or a local NDJSON file when the socket is absent), carrying ids, chosen model and digest, candidate counts, param_set, tuning layer digests, experiment arm, warm/cold, queue wait, TTFT, tok/s and outcome. It MUST NOT carry prompt, answer, excerpt or tool-argument text, and MUST NOT be exported to any network endpoint by default.

#### Scenario: A turn produces a span
- **WHEN** a chat turn is routed to a local model
- **THEN** the day digest gains one `router.decision` line naming `model`, `param_set`, `ttft` and `outcome`

#### Scenario: Text is refused at admission
- **WHEN** a `router.decision` event carries a `prompt` field
- **THEN** the socket answers `refused:curated-event:text-field` and nothing is written

### Requirement: PARAM-1 — Every runtime parameter is part of a digested param_set
Each local model's runtime parameters (ctx_size, parallelism, kv mode, batch sizes, KV types, flash-attention, MoE offload, speculative mode, backend, model digest) SHALL be declared as a canonical `param_set` with a stable id, and every span SHALL name the id in effect and whether it was reported or declared.

#### Scenario: A parameter change is attributable
- **WHEN** one llamacpp argument changes in the role map
- **THEN** the next span carries a different `param_set` id

#### Scenario: Lane and role map agree
- **WHEN** the inference lane's resident list differs from the role map's param_sets
- **THEN** the consistency check fails

### Requirement: TUNE-1 — Tunings are layered Session > Project > Host and observed separately
The router SHALL merge PerformanceTuningsPerSession (router memory only), PerProject and PerHost (tray state dir, outside git) in that precedence into the decision context, and every span SHALL carry each layer's digest. Session tunings MUST NOT write durable state. A durable tuning MUST carry a `verdict_id` and an expiry, and MUST be written only by the tray from a promote verdict.

#### Scenario: Session tuning dies with the session
- **WHEN** the router restarts
- **THEN** no session tuning persists and no file was written for it

#### Scenario: Unverified durable tuning is refused
- **WHEN** a project or host tuning file lacks `verdict_id`
- **THEN** the loader refuses it and the layer digest is `-`

### Requirement: HINT-1 — Runtime hints are advisory and sourced
The router SHALL attach runtime hints (parallelism, ctx, priority, cold penalty) to delegated calls, each naming its source measurement and sample time. A hint without a source MUST NOT be emitted; a backend that ignores hints MUST be served byte-identically; the router MUST NOT issue load, unload or config calls; sampling MUST NOT wake more than once per minute.

#### Scenario: Unsourced hint is dropped
- **WHEN** a hint value has no source measurement
- **THEN** no header for it is sent

#### Scenario: Router never loads
- **WHEN** a hint suggests a parallelism the loaded model lacks
- **THEN** the router issues zero load calls and the tray decides via load_admission

### Requirement: AB-1 — Experiments are flagged, session-randomised, pinned and verdict-gated
An experiment SHALL run only when its id is listed in the host's experiments flag, SHALL randomise by session (sticky), SHALL pin model digest, profile, param_set and chooser per arm, and SHALL declare one primary metric, guardrails and a minimum sample (at least 30 sessions per arm). A verdict SHALL be a percentile bootstrap 95% CI over session-level metrics with a recorded seed; only `promote` may create a durable tuning.

#### Scenario: Under-sampled experiment is inconclusive
- **WHEN** an arm has fewer sessions than the declared minimum
- **THEN** the verdict is `inconclusive:min-sample` and no tuning is written

#### Scenario: Contaminated spans are excluded
- **WHEN** a span's reported params differ from its arm's pin
- **THEN** it is counted as contaminated and excluded, and over 5% contamination voids the run

#### Scenario: Only counts land in the repo
- **WHEN** the weekly rollup runs
- **THEN** it contains experiment and verdict counts and CI bounds, and no session ids or text
