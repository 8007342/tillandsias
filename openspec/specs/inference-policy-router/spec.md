<!-- @trace spec:inference-policy-router -->
# inference-policy-router Specification

## Status

status: active
authored-by: order 479 (`heterogeneous-inference-specs`), spec-before-implementation
derived-from: `plan/issues/heterogeneous-inference-cpu-gpu-npu-research-2026-07-24.md`

## Purpose

State how local models are chosen and served in a forge: the in-forge router and its role map, the
backends a forge may rely on, and the memory a model must leave free.

The first version of this spec also described a policy router that placed work by workload class and
paused it on battery. It was never connected to anything and was retired; see Retired Requirements.

Nothing in this spec may be implemented in Python — neither the router nor its
routing table nor its test fixtures.

## Requirements

### Requirement: ROUTE-4 — A model must fit device-visible memory with at least 10% headroom
<!-- req-id: 1a1bf9f9 -->

The router MUST NOT place a model whose resident size exceeds 90% of the
memory the chosen device can actually address — dedicated VRAM for a discrete
GPU, and the probe's device-visible pool for unified-memory systems.

NPU placements MUST additionally respect the engine's declared parameter and
context ceilings; a model or context exceeding them MUST NOT be placed on that
NPU.

A headroom or ceiling violation MUST move on to the next candidate rather than
attempt the placement and fail on out-of-memory.

@trace spec:inference-policy-router

#### Scenario: Model too large for the device is skipped, not attempted
- **WHEN** the preferred model's resident size exceeds 90% of the candidate
  device's addressable memory
- **THEN** the router MUST advance to the next candidate
- **AND** MUST NOT start a load that would out-of-memory

#### Scenario: NPU context ceiling is respected
- **WHEN** a request's context exceeds the NPU engine's declared context
  ceiling
- **THEN** the NPU candidate MUST be skipped

### Requirement: A forge can rely on a stable local-inference contract served by host Lemonade
<!-- req-id: 670f192b -->

On a host that runs Lemonade (Windows with the relay flag on, order 2466-lflg), every forge SHALL
reach one OpenAI-compatible base URL, `http://localhost:13305/api/v1`, through its per-forge relay
(2456-lrly). It SHALL NOT go through the egress proxy. The contract has to hold after a forge
relaunch with no per-project setup, so that projects ship pipelines against it instead of
workarounds. Order 2490-dalc; the first consumer is the demon_attack boss-art pipeline.

- Workloads are placed by device so they don't contend:
  - image generation, edits and upscaling run on the GPU (sd-cpp / TheNoise backends);
  - vision review and bulk text run on the NPU (FLM / ryzenai);
  - CPU rendering stays inside the forge.
- The endpoints the forge can rely on are `/models`, `/chat/completions` (including image input),
  `/images/generations`, `/images/edits` (multiple reference images, mask, seed) and `/images/upscale`. The relay allowlists `POST /api/v1/images/upscale` as a serialised media route with a 600 s response wait (2512-rups, 2514-ridl; the coordinator approved it on 2026-12-01 as an extension of the media allowlist ruled under 2456-lrly).
- A forge SHALL decide its backend from the answer to `GET /models` at start: lemonade if it answers,
  otherwise the project's own fallback.
- A forge SHALL NOT download models. Downloads go through the tray's consent flow (2477-lgrt,
  2478-lcal), or through the operator directly.
- Lemonade exposes no ControlNet conditioning. The contract offers reference-conditioned edits instead,
  and a project that needs pixel-locked conditioning SHALL make silhouette fidelity a property of its
  own bake step, not assume the model provides it.

#### Scenario: A relaunched forge finds the contract with no setup
- **WHEN** a forge starts on a host with Lemonade up and the relay on
- **THEN** `GET http://localhost:13305/api/v1/models` SHALL answer from inside the forge
- **AND** `/images/edits` with several `image[]` references and a `seed` SHALL return images

#### Scenario: No Lemonade
- **WHEN** the probe gets no answer
- **THEN** the forge SHALL use its fallback backend and print one note: line naming the cause (2480-pilr)

### Requirement: FORGE-ROUTER-1 — OpenCode in a forge ships a local router and two router modes
<!-- req-id: 7c3e91a2 -->

Every forge MUST ship, out of the box, a local OpenCode router modelled on the
host router (`~/.config/lemonade/opencode-router.mjs`): a node process on
`localhost:13306` that reads Lemonade `/models`, asks a fast non-reasoning model
(the benchmark-selected classifier, FORGE-ROUTER-2) to
classify each request as FAST, CODE, or COMPLEX, picks a downloaded chat model
by vision, tool-calling, and context needs, serialises requests, and proxies
`/chat/completions`. The forge reaches Lemonade through the relay at
`localhost:13305/api/v1` on Windows and, on Linux, through the enclave-only
Lemonade in `images/inference` at `inference:13305` (FORGE-ROUTER-5).

OpenCode MUST show Build and Plan plus two modes named exactly
`Router LemonadeLocal` (picks among local Lemonade models only) and
`Router Cloud + LemonadeLocal` (picks among local models and cloud models:
Big Pickle always; Luna, Terra, Sol, and Astra only when signed in). The
operator approved these names on 2026-12-01. Cloud credentials MUST NOT be
held by the router; for cloud picks it MUST hand the choice back to OpenCode's
own provider path. This supersedes the order 2508-ocln direction.

`Router Cloud + LemonadeLocal` (order 2551-rclc; the operator approved the design
on 2026-12-01) is a primary agent on `opencode/big-pickle`. For each turn it asks
the router for a pick with `GET` or `POST /v1/route`. The router answers JSON
(`target`, `agent`, `model`, `class`, `reason`, `cloud`) and proxies nothing.
The primary agent then hands the turn to that model's subagent with OpenCode's
`task` tool: `lemon-router` for local Lemonade, or `cloud-big-pickle` /
`cloud-<openai model id>` for cloud. Big Pickle is always offered. The latest
Luna, Terra, Sol, and Astra, and their `-fast` variants, are offered only when
an OpenCode OpenAI login exists. "Latest" comes from `opencode models openai`
of the OpenCode installed in the forge. The login is detected by its presence
in `opencode auth list`, and no credential is read.

@trace spec:inference-policy-router

#### Scenario: Lemonade unreachable
- **WHEN** the forge cannot reach Lemonade
- **THEN** both router modes MUST stay visible in OpenCode
- **AND** selecting one MUST say why it cannot route, not fail silently

#### Scenario: Cloud mode without sign-in
- **WHEN** the user is not signed in
- **THEN** `Router Cloud + LemonadeLocal` MUST offer only local models and Big Pickle

### Requirement: FORGE-ROUTER-2 — Local Experts use host Lemonade on Windows and macOS, with benchmark-selected models
<!-- req-id: 4b8d0f6e -->

Local Experts MUST keep its own dedicated tab. On Windows and macOS it MUST use
the host Lemonade server instead of ollama; Linux MAY keep ollama until host
Lemonade is reachable from Linux forges. The model for each role (router
classifier, each expert, embeddings) MUST be the largest model before the
speed knee in a recorded benchmark on the host, and the benchmark record MUST
name the model, device, and measured latency. Embedding models MUST be fast
enough that the router and experts are not slowed by them.

@trace spec:inference-policy-router

#### Scenario: Model choice is recorded
- **WHEN** a role's model is chosen
- **THEN** the choice MUST cite the benchmark row showing it is the largest before the knee

#### Scenario: Lemonade embedding default (order 2557-qemb)
- **WHEN** Local Experts embeds on the Lemonade backend (Windows, macOS, or Linux with `TILLANDSIAS_LEMONADE_URL` set) and no operator model is set
- **THEN** the embedding model MUST be `Qwen3-Embedding-0.6B-GGUF`, with `Qwen3-Embedding-4B-GGUF` as the documented quality override
- **AND** queries MUST carry the Qwen3-Embedding instruction prefix while documents carry none, and nomic models MUST keep `search_query:` / `search_document:`
- **AND** a spec index built with another embedding model MUST NOT be queried with this one (the index is keyed by its model)

#### Scenario: Windows tray pre-loads the embed model (order 2557-qemb, ruling (b))
Ruled by the coordinator on 2026-12-02 (the operator may override).
- **WHEN** a forge launches on Windows with the Lemonade relay
- **THEN** the tray MUST load the embed model host-side through `POST /api/v1/load` with ctx_size 8192 and llamacpp_args `--parallel 1 -b 2048 -ub 2048`, falling back to the first downloaded of Qwen3-Embedding-4B-GGUF, nomic-embed-text-v1-GGUF, then any embeddings model, and MUST never pull
- **AND** the relay MUST keep denying `/load`, `/pull`, `/unload` and `/delete`, and the forge MUST NOT POST `/load` through it
- **AND** if the host-side load fails, the relay MUST withhold the embedding models from its approved set, so the forge sees no embed model and experts degrade as they do without an embed endpoint, never with an HTTP 500

### Requirement: FORGE-ROUTER-3 — Agent call graph
<!-- req-id: e5a27c19 -->

Status: the operator approved this on 2026-12-01 (order 2554-acgr). Cloud agents MAY call local agents. Local agents
MAY call sibling local agents and answer their parent. Local agents MUST NOT
call cloud agents. The goal is frontier cloud models orchestrating local
models that do file reading and busy work.

OpenCode per-agent `permission.task` rules MUST enforce this. The router
primary may task only `cloud-*` and `lemon-*` agents. Every `cloud-*` subagent
may task only `lemon-*` agents, and every `lemon-*` subagent may task only
`lemon-*` agents. `subagent_depth: 3` MUST cap nesting. OpenCode 1.19.6 counts
depth from the root session, so a local agent serving a cloud subagent may call
one sibling local agent (primary, cloud, local, sibling), and that sibling
cannot spawn anything further.

@trace spec:inference-policy-router

#### Scenario: Local agent tries to call a cloud agent
- **WHEN** a local agent attempts to invoke a cloud agent
- **THEN** the call MUST be refused and the refusal reported to its parent

### Requirement: FORGE-ROUTER-4 — Local endpoints are named, never numeric loopback
<!-- req-id: aecd4221 -->

Every default for a local inference endpoint MUST use a readable host name,
never `127.0.0.1`. The forge's Lemonade default is
`http://localhost:13305/api/v1` (the router, `lib-local-models.sh`,
`lib-embed-endpoint.sh`, and their tests), the in-forge router listens on
`localhost:13306`, and OpenCode's `lemonade-router` provider uses
`http://localhost:13306/v1`. Because `localhost` may resolve to `::1`, `127.0.0.1`,
or both, the router MUST listen on every loopback address `localhost` resolves to,
so IPv4-only and IPv6 clients both reach it. It MUST NOT listen on a
non-loopback address. The operator approved this on 2026-12-01 (order 2556-lhrn,
R1).

@trace spec:inference-policy-router

#### Scenario: IPv4 client reaches the router by name
- **WHEN** the router starts with no host override and a client runs `curl -4 http://localhost:13306/health`
- **THEN** the client MUST get `{"status":"ok",...}`
- **AND** `curl -6` to the same URL MUST also answer when the host has `::1`

#### Scenario: No numeric loopback default
- **WHEN** the forge's Lemonade and router defaults are read
- **THEN** none of them MUST name `127.0.0.1:13305` or `127.0.0.1:13306`

### Requirement: FORGE-ROUTER-5 — Local model servers live on the private enclave only
<!-- req-id: f3df3ecd -->

Local model servers MUST be reachable only on the private enclave network. The
host MUST reach them only through socket channels (a unix socket or vsock), never
through a published TCP port. On Linux, `images/inference` runs Lemonade
(`lemond`) enclave-only at `http://inference:13305/api/v1`, and the forge profile
sets `TILLANDSIAS_LEMONADE_URL` to that URL; the forge defaults stay unchanged,
so Linux behaviour changes only through that variable. This replaces the order
2490-dalc idea of reaching host Lemonade via `host.containers.internal`. The
operator approved this on 2026-12-01 (order 2556-lhrn, R2); the Linux container
is implemented by memo-silverblue, not here.

@trace spec:inference-policy-router

#### Scenario: No published port
- **WHEN** a local model server runs for forges
- **THEN** it MUST NOT be published on a host TCP port
- **AND** the host MUST reach it only through a unix socket or vsock

#### Scenario: Linux forge finds enclave Lemonade
- **WHEN** a Linux forge starts with the inference container running Lemonade
- **THEN** `TILLANDSIAS_LEMONADE_URL` MUST be `http://inference:13305/api/v1`

### Requirement: FORGE-ROUTER-6 — Local Models role map, busy back-off and bounded residency
<!-- req-id: 2574a1c6 -->

Status: operator direction 2026-12-04 (order 2574-lmrc). The in-forge router
MUST read its roles from DATA, `images/default/local-models-roles.json`, with
one profile per host class (`windows`, `linux`). Each role is an ordered list
of Lemonade model ids. The router MUST use the first id that Lemonade lists as
downloaded and that fits the turn, and MUST then fall back to capability
scoring. `OPENCODE_ROUTER_MODEL_<ROLE>` MUST override a role on one host.

- The Windows router MUST be an NPU (FLM) model chosen from
  `cheatsheets/runtime/lemonade-role-model-benchmark.md`, falling back to
  Qwen3-4B-Instruct-2507-GGUF. gpt-oss MUST NOT be the router or the fallback
  judge.
- The Linux profile MUST keep at most 3 resident models (embed, router and
  one coder). When `max_resident` models are loaded and the pick is not one of
  them, the router MUST serve the turn on a loaded model that fits, or answer
  busy. It MUST NOT load a model that evicts another.
- A busy upstream reply (503, 429, or an error typed busy) MUST be waited out
  at 2, 4, 8 and 16 s. Each wait MUST be the reply's `retry_after` when it
  gives one, capped at 16 s. After the last wait the turn MUST get a plain
  "resource busy, try again" answer. Busy MUST NOT turn a local turn into a
  cloud one, and the router MUST have no load or unload path.
- When `OPENCODE_ROUTER_FORECAST_URL` is set, the router MUST ask it before
  each pick and treat a refusal as busy. This is the hook for the tray's
  `resources.forecast` (memo's tray load forecast, not yet on trunk). The
  forecast itself is not built here.
- Subagents: `lemon-delegate` (a tiny fast model) MAY task `lemon-coder` (the
  big coder) and other `lemon-*` agents, within FORGE-ROUTER-3 and
  `subagent_depth: 3`.
- Local Experts context (order 2575-lmxd): the read-only leaf subagent
  `lemon-experts` MUST run on the in-forge grounded experts
  (`tillandsias-experts/*`, expert-serve on loopback), so a local agent calling
  it stays local. The `lemon-*` agents MUST be told to ask it, or the
  forge-plan MCP's `spec_answer` and `methodology_ask`, for targeted context
  before they write code. Those tools MUST be enabled for `lemon-coder` and
  `lemon-delegate`. Measured by `litmus:local-models-experts-context`.

@trace spec:inference-policy-router

- linux-cuda (order 2657-2i7f): a dGPU host on the gpu-cuda tier MUST load
  its chat models with a context that fits an OpenCode turn
  (`chat_ctx_size` 65536; measured first turn ~42.3k tokens by the router's
  chars/3 + 2048 rule: 25,246 chars of messages + 95,638 chars of tool
  schemas). The inference container MUST save each resident model's
  `ctx_size` and `llamacpp_args` with Lemonade's
  `POST /api/v1/models/<id>/options` and preload them host-side (ruling b),
  so the router, the embedder and the coder fit the card together: a
  `-ub 512` q8_0-KV router, a `-ub 2048` embedder (an embedding input must
  fit one micro-batch) and an MoE coder with its experts in RAM
  (`--n-cpu-moe`). The measured VRAM per model MUST be recorded in the
  profile's `_why`.
- When no downloaded model fits, the router MUST still refuse, and the
  refusal MUST name the turn's estimated need and the largest context a
  model advertises.

#### Scenario: Always busy
- **WHEN** Lemonade answers busy to every try
- **THEN** the router MUST make 1 + 4 tries and answer "resource busy, try again"
- **AND** it MUST NOT call `/load` or pick a cloud model
- Measured by `litmus:local-models-role-map`

#### Scenario: Host relay lane cap and stalled probes (2956-pgqh)
- **WHEN** a chat send answers 429 `refused:lemonade-relay:lane-concurrency-cap`
- **THEN** the router MUST NOT surface it: the turn gives up its model slot,
  waits (its Retry-After, else the busy schedule, each wait at most 16 s),
  queues again for the slot and retries, noting
  `router:upstream-busy-wait:<ms>`
- **AND** past 120 s of waiting it MUST answer one non-retryable 400
  `router_refused_final` with `refused:router:upstream-busy:<n>`, never a 503
- **WHEN** a `/health` or `/models` probe times out, cannot connect or answers
  busy, and a good answer at most 30 s old exists
- **THEN** the router MUST route on that answer, noting
  `router:probe-stale:<age_s>`, and MUST NOT call Lemonade unreachable unless
  the chat send itself fails or no fresh answer exists
- **AND** at most one `/health` and one `/models` probe MUST be in flight per
  upstream; concurrent callers share it
- **WHEN** the chat send's connection closes with no status line (the host
  relay past its 60 s stale bound)
- **THEN** the router MUST retry within the same bounds and then answer one
  400 `router_refused_final` with `refused:router:upstream-unreachable:<n>`,
  never a 503
- Measured by `litmus:router-upstream-busy-queue`

## Retired Requirements

Retired by order 2769-a2wv on 2026-12-20 (operator ruling, reported by the coordinator). The
module that held this policy, `policy_router.rs`, was written for order 484 and nothing ever called
it. The live router is `images/default/opencode-router.mjs` with
`images/default/local-models-roles.json`. The identifiers are not reused.

<!-- @tombstone obsolete:inference-policy-router/629c7598 "CLASS-1 — Four workload classes with declared objectives" order:2769-a2wv 2026-12-20 replaced-by:2574a1c6 -->
<!-- @tombstone obsolete:inference-policy-router/ccce240e "ROUTE-1 — The routing table is data and route() is a pure function" order:2769-a2wv 2026-12-20 replaced-by:2574a1c6 -->
<!-- @tombstone obsolete:inference-policy-router/7bd254bf "ROUTE-2 — Placements are ordered fallback chains terminating in CPU tier-S" order:2769-a2wv 2026-12-20 replaced-by:2574a1c6 -->
<!-- @tombstone obsolete:inference-policy-router/2218beec "ROUTE-3 — Failures advance the chain; three strikes quarantine the device" order:2769-a2wv 2026-12-20 replaced-by:none -->
<!-- @tombstone obsolete:inference-policy-router/9791d3b9 "ROUTE-5 — First request is served from a resident small model while the preferred model loads" order:2769-a2wv 2026-12-20 replaced-by:none -->
<!-- @tombstone obsolete:inference-policy-router/60ae593a "ADAPT-1 — Power and thermal signals are subscribed, not polled-only" order:2769-a2wv 2026-12-20 replaced-by:none -->
<!-- @tombstone obsolete:inference-policy-router/9522be76 "ADAPT-2 — On battery or power-saver, background work suspends within 5 seconds" order:2769-a2wv 2026-12-20 replaced-by:none -->
<!-- @tombstone obsolete:inference-policy-router/a7efdddf "ADAPT-3 — Background work resumes only on AC and thermal-nominal and idle" order:2769-a2wv 2026-12-20 replaced-by:none -->
<!-- @tombstone obsolete:inference-policy-router/58cbec0c "ADAPT-4 — Status surface and pin override with auto-release" order:2769-a2wv 2026-12-20 replaced-by:none -->
<!-- @tombstone obsolete:inference-policy-router/04f9da2f "NEG-1 — Non-goals are binding prohibitions" order:2769-a2wv 2026-12-20 replaced-by:none -->
<!-- @tombstone obsolete:inference-policy-router/fe0d605c "NEG-2 — Degraded lanes never outrank healthy ones" order:2769-a2wv 2026-12-20 replaced-by:accel-capability-probe/8190ccf9 -->

| retired id | requirement | why | replaced by |
|---|---|---|---|
| 629c7598 | CLASS-1 — Four workload classes with declared objectives | the live router uses the role map (FORGE-ROUTER-6) | 2574a1c6 |
| ccce240e | ROUTE-1 — The routing table is data and route() is a pure function | the table had no reader; the roles are data in `local-models-roles.json` | 2574a1c6 |
| 7bd254bf | ROUTE-2 — Placements are ordered fallback chains terminating in CPU tier-S | each role has an ordered model list, and a turn that fits none is refused | 2574a1c6 |
| 2218beec | ROUTE-3 — Failures advance the chain; three strikes quarantine the device | never built | none |
| 9791d3b9 | ROUTE-5 — First request is served from a resident small model while the preferred model loads | never built in this form | none |
| 60ae593a | ADAPT-1 — Power and thermal signals are subscribed, not polled-only | never built; dropped by the operator | none |
| 9522be76 | ADAPT-2 — On battery or power-saver, background work suspends within 5 seconds | never built; dropped by the operator | none |
| a7efdddf | ADAPT-3 — Background work resumes only on AC and thermal-nominal and idle | never built; dropped by the operator | none |
| 58cbec0c | ADAPT-4 — Status surface and pin override with auto-release | never built | none |
| 04f9da2f | NEG-1 — Non-goals are binding prohibitions | limits on a router that was never built | none |
| fe0d605c | NEG-2 — Degraded lanes never outrank healthy ones | the probe still states the rule | accel-capability-probe/8190ccf9 |

## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus:inference-policy-router-invariants-shape` — pins the 10% headroom rule and the
  no-Python constraint

Gating points:
- Models fit device-visible memory with at least 10% headroom
- No Python in the router, the table, or the fixtures

## Sources of Truth

- `plan/issues/heterogeneous-inference-cpu-gpu-npu-research-2026-07-24.md` —
  order 478 research deliverable; policy prior art, energy measurements, and
  the CLASS/ROUTE/ADAPT/NEG requirement seeds
- `cheatsheets/runtime/local-inference.md` — Local Inference reference and
  patterns
- `cheatsheets/runtime/async-patterns-rust.md` — task lifecycle and
  fire-and-forget patterns for the signal watcher

## Observability

Annotations referencing this spec can be found by:
```bash
grep -rn "@trace spec:inference-policy-router" crates/ scripts/ images/ --include="*.rs" --include="*.sh"
```
