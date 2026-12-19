<!-- @trace spec:inference-policy-router -->
# inference-policy-router Specification

## Status

status: active
authored-by: order 479 (`heterogeneous-inference-specs`), spec-before-implementation
derived-from: `plan/issues/heterogeneous-inference-cpu-gpu-npu-research-2026-07-24.md`
gates: order 484 (`inference-policy-router`)

## Purpose

Decide, transparently and without operator configuration, which device, which
engine slot, and which model tier serve a given inference request — and revise
that decision when the machine's power and thermal situation changes.

The operator intent behind order 478 was "auto-detect and run what's best for
every scenario (long-running low-energy vs quick interactions vs max results)
and support CPU/GPU/NPU transparently out of the box." This spec is that
layer. It routes only on measured facts from `spec:accel-capability-probe`, it
places work only on slots declared by `spec:inference-engine-slots`, and it
carries the research's non-goals as binding prohibitions rather than as advice.

Nothing in this spec may be implemented in Python — neither the router nor its
routing table nor its test fixtures.

## Requirements

### Requirement: CLASS-1 — Four workload classes with declared objectives
<!-- req-id: 629c7598 -->

The router MUST recognise exactly four workload classes, each with a single
declared objective:

| Class | Objective | Preemptible |
|---|---|---|
| `background` | minimise joules per token | yes |
| `interactive` | minimise time to first token | no |
| `quality` | maximise capability of the largest model that fits | no |
| `sustained` | maximise steady-state tokens/second under thermal load | no |

Every routed request MUST carry exactly one class. A request that does not
declare a class MUST be routed as `interactive`. Additional classes MUST NOT
be introduced without a change to this spec.

@trace spec:inference-policy-router

#### Scenario: Unclassified request defaults to interactive
- **WHEN** a request arrives with no declared workload class
- **THEN** the router MUST route it as `interactive`

#### Scenario: Background prefers energy over speed
- **WHEN** a `background` request has two viable placements, one faster and
  one with lower measured joules per token
- **THEN** the router MUST select the lower-energy placement
- **AND** the decision reason MUST name the energy measurement it used

#### Scenario: Sustained prefers throttle-resistant placement
- **WHEN** a `sustained` request has a placement whose measured throughput is
  stable under load and one whose throughput degrades
- **THEN** the router MUST select the stable placement

### Requirement: ROUTE-1 — The routing table is data and route() is a pure function
<!-- req-id: ccce240e -->

The routing table MUST be a declarative data file (TOML), not code. Adding,
reordering, or removing a placement preference MUST NOT require recompiling
the runtime.

The routing decision MUST be expressed as a pure function of (capability
document, current power/thermal signals, workload class, model catalogue).
It MUST perform no I/O, so it is exhaustively testable over serialized
fixtures.

Neither the table nor the decision function may be Python, and neither may
require a Python interpreter.

@trace spec:inference-policy-router

#### Scenario: Routing is testable over fixtures
- **WHEN** a serialized capability document and a serialized signal snapshot
  are supplied to the decision function
- **THEN** it MUST produce a placement with no filesystem, D-Bus, or network
  access
- **AND** the same inputs MUST always produce the same placement

#### Scenario: Preference change is a data change
- **WHEN** an operator reorders a preference in the routing table
- **THEN** the new order MUST take effect without recompiling

### Requirement: ROUTE-2 — Placements are ordered fallback chains terminating in CPU tier-S
<!-- req-id: 7bd254bf -->

Every placement MUST be an ordered list of candidate (device, slot,
model-tier) triples.

Every chain MUST terminate in the **CPU tier-S terminal**: execution of the
T0 model on the CPU lane, as defined by `spec:inference-container`. Tier-S is
always available on every host and MUST NOT be removed from, or reordered out
of, any chain.

A chain that does not terminate in tier-S MUST be rejected when the routing
table is loaded — a configuration error at load time, never a surprise at
request time.

@trace spec:inference-policy-router

#### Scenario: Every chain ends at tier-S
- **WHEN** the routing table is loaded
- **THEN** every chain MUST have the CPU tier-S terminal as its final
  candidate

#### Scenario: A chain without tier-S is rejected at load
- **WHEN** a routing table contains a chain whose last candidate is not the
  CPU tier-S terminal
- **THEN** loading MUST fail with a configuration error
- **AND** the previously valid table MUST remain in effect

#### Scenario: Total accelerator failure still serves
- **WHEN** every accelerator candidate in a chain fails
- **THEN** the request MUST still be served by CPU tier-S

### Requirement: ROUTE-3 — Failures advance the chain; three strikes quarantine the device
<!-- req-id: 2218beec -->

A placement failure — engine error, out-of-memory, device unavailable, or
readiness timeout — MUST advance the request to the next candidate in its
chain.

Three consecutive failures on the same (device, slot) pair MUST quarantine
that pair until the next capability re-probe. Quarantine MUST be observable
through the status surface of ADAPT-4 and MUST NOT be silent. A quarantined
pair MUST NOT be retried by later requests in the same session.

@trace spec:inference-policy-router

#### Scenario: Single failure advances
- **WHEN** the preferred candidate returns an engine error
- **THEN** the router MUST retry on the next candidate in the chain
- **AND** the request MUST still be served if any candidate succeeds

#### Scenario: Third consecutive failure quarantines
- **WHEN** the same (device, slot) pair fails three times consecutively
- **THEN** it MUST be quarantined until the next re-probe
- **AND** the quarantine and its reason MUST appear in the status surface

#### Scenario: Quarantine survives until re-probe
- **WHEN** a later request in the same session would prefer a quarantined pair
- **THEN** the router MUST skip it without attempting it

### Requirement: ROUTE-4 — A model must fit device-visible memory with at least 10% headroom
<!-- req-id: 1a1bf9f9 -->

The router MUST NOT place a model whose resident size exceeds 90% of the
memory the chosen device can actually address — dedicated VRAM for a discrete
GPU, and the probe's device-visible pool for unified-memory systems.

NPU placements MUST additionally respect the engine's declared parameter and
context ceilings; a model or context exceeding them MUST NOT be placed on that
NPU.

A headroom or ceiling violation MUST advance the chain rather than attempt the
placement and fail on out-of-memory.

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

### Requirement: ROUTE-5 — First request is served from a resident small model while the preferred model loads
<!-- req-id: 9791d3b9 -->

When the preferred placement requires loading a model that is not yet
resident, the router MUST serve the first request from an already-resident
small model (tier-S, T0, or T1) and MUST switch to the preferred placement
only once it is ready.

The switch MUST NOT interrupt an in-flight response. Which model actually
answered MUST be observable to the caller.

@trace spec:inference-policy-router

#### Scenario: Cold preferred model does not stall the first answer
- **WHEN** the preferred placement's model is not yet loaded
- **THEN** the first request MUST be answered by a resident small model
- **AND** the preferred model MUST load concurrently

#### Scenario: Switch does not truncate a response
- **WHEN** the preferred model becomes ready while a response is streaming
- **THEN** the in-flight response MUST complete on the model that started it

### Requirement: ADAPT-1 — Power and thermal signals are subscribed, not polled-only
<!-- req-id: 60ae593a -->

On Linux the router MUST subscribe to UPower and PowerProfiles D-Bus
`PropertiesChanged` signals, and the subscription MUST work with both
`power-profiles-daemon` and Fedora's `tuned-ppd`.

On macOS it MUST use `NSProcessInfo` power and thermal notifications; on
Windows it MUST use `EffectivePowerMode`.

Polled sources — battery state, thermal trip points, GPU busy percentage —
MAY supplement the subscription but MUST NOT be the only source of truth.

When no signal source is available the router MUST degrade to "on AC, thermal
nominal" defaults with a logged warning. Missing signals MUST NOT be a hard
failure and MUST NOT suspend work.

@trace spec:inference-policy-router

#### Scenario: Both power daemons are supported
- **WHEN** the host runs `tuned-ppd` instead of `power-profiles-daemon`
- **THEN** profile changes MUST still reach the router

#### Scenario: No signal source degrades safely
- **WHEN** neither power daemon nor battery information is available
- **THEN** the router MUST assume AC power and nominal thermals
- **AND** MUST log a warning rather than fail

### Requirement: ADAPT-2 — On battery or power-saver, background work suspends within 5 seconds
<!-- req-id: 9522be76 -->

On a transition to battery power or to a power-saver profile, the router MUST,
within 5 seconds of receiving the signal:

1. Checkpoint and suspend all `background`-class work, losing no completed
   work;
2. Downgrade `interactive` placements to a smaller model tier or a
   lower-power device;
3. Cap context lengths.

Background engine processes MUST self-tag as low priority: `SCHED_IDLE` on
Linux, EcoQoS on Windows, background QoS on macOS.

@trace spec:inference-policy-router

#### Scenario: Unplugging suspends background work promptly
- **WHEN** the host transitions from AC to battery
- **THEN** background-class work MUST be checkpointed and suspended within
  5 seconds
- **AND** no completed background work may be lost

#### Scenario: Interactive degrades rather than stops
- **WHEN** the host is on battery
- **THEN** interactive requests MUST still be served, at a smaller tier or on
  a lower-power device

#### Scenario: Background engines run at idle priority
- **WHEN** a background-class engine process is started on Linux
- **THEN** it MUST self-tag `SCHED_IDLE`

### Requirement: ADAPT-3 — Background work resumes only on AC and thermal-nominal and idle
<!-- req-id: a7efdddf -->

Suspended background work MUST resume only when all three of the following
hold simultaneously: the host is on AC power, thermals are nominal, and there
has been no interactive request for at least 60 seconds.

Any one condition failing MUST keep background work suspended.

@trace spec:inference-policy-router

#### Scenario: AC alone does not resume
- **WHEN** the host returns to AC power but an interactive request arrived
  10 seconds ago
- **THEN** background work MUST remain suspended

#### Scenario: All three conditions resume
- **WHEN** the host is on AC, thermals are nominal, and no interactive request
  has arrived for 60 seconds
- **THEN** background work MUST resume from its checkpoint

### Requirement: ADAPT-4 — Status surface and pin override with auto-release
<!-- req-id: 58cbec0c -->

The router MUST expose a `policy status` surface reporting, at minimum: the
current placement per workload class with the reason it was chosen, all
quarantined (device, slot) pairs with their reasons, the current power and
thermal signal values, and any active pin.

An operator MUST be able to pin a placement. A pin MUST have auto-release hold
semantics — it expires — and MUST NOT survive an application restart. A pin
MUST NOT be able to select a device the capability probe reports
`usable: false`.

@trace spec:inference-policy-router

#### Scenario: Status explains the choice
- **WHEN** an operator queries `policy status`
- **THEN** the output MUST name the chosen device, slot, and model tier per
  class, and the reason each was chosen

#### Scenario: Pin expires on its own
- **WHEN** an operator pins a placement and then takes no further action
- **THEN** the pin MUST auto-release after its hold expires

#### Scenario: Pin cannot select an unusable device
- **WHEN** an operator pins a device whose capability record is
  `usable: false`
- **THEN** the pin MUST be refused with the device's `unusable_reason`

#### Scenario: Pin does not survive restart
- **WHEN** the application restarts with a pin previously active
- **THEN** no pin may be in effect after restart

### Requirement: NEG-1 — Non-goals are binding prohibitions
<!-- req-id: 04f9da2f -->

The following are prohibited, not merely deprioritised:

1. **No per-operator graph splitting across devices.** Splitting an inference
   graph operator-by-operator between CPU, GPU, and NPU belongs inside
   engines, is research-grade today, and MUST NOT be implemented in the
   router.
2. **No vendor-TOPS-based routing.** Vendor-published TOPS figures and
   marketing throughput numbers MUST NOT be routing inputs. Independent
   measurement showed vendor multiples are not reproduced in practice. Only
   measured values from `spec:accel-capability-probe` may be routed on.
3. **No idle model residency on battery.** A model MUST NOT be kept resident
   on an accelerator while idle and on battery power.

Additionally, hybrid phase-splitting (NPU prefill handed to iGPU decode) ships
only on Windows vendor stacks. The router MUST NOT assume phase-split
availability on Linux, where NPU-only flows are the supported shape.

@trace spec:inference-policy-router

#### Scenario: TOPS is not a routing input
- **WHEN** a device advertises a large TOPS figure and has no measured score
- **THEN** the router MUST NOT prefer it over a device with a measured score

#### Scenario: Idle on battery evicts residency
- **WHEN** the host is on battery and no request has been routed for the idle
  threshold
- **THEN** any accelerator-resident model MUST be released

#### Scenario: No phase-split assumption on Linux
- **WHEN** routing on a Linux host with both an NPU and an iGPU
- **THEN** the router MUST place the whole request on one device
- **AND** MUST NOT attempt to run prefill and decode on different devices

### Requirement: NEG-2 — Degraded lanes never outrank healthy ones
<!-- req-id: fe0d605c -->

A (device, engine) lane the capability probe marked `degraded: true` — a
measured decode below 30% of its bandwidth roofline — MUST NOT be preferred
over a non-degraded lane, regardless of the nominal capability of the
underlying silicon.

@trace spec:inference-policy-router

#### Scenario: Immature NPU loses to healthy Vulkan
- **WHEN** an NPU lane is marked degraded and a Vulkan GPU lane is not
- **THEN** the router MUST prefer the Vulkan lane for every workload class,
  including `background`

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
- **THEN** the tray MUST load the embed model host-side through `POST /api/v1/load` with llamacpp_args `--parallel 1 -b 2048 -ub 2048`, falling back to the first downloaded of Qwen3-Embedding-4B-GGUF, nomic-embed-text-v1-GGUF, then any embeddings model, and MUST never pull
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

## Gating for dependent packets

- **Order 484 (`inference-policy-router`)** is gated on this spec in full.
  Its separable checkpoints map as follows: classes and table → CLASS-1,
  ROUTE-1, ROUTE-2; signal watcher → ADAPT-1; preemption → ADAPT-2, ADAPT-3;
  observability surface → ADAPT-4. ROUTE-3, ROUTE-4, and ROUTE-5 are
  required before the router may be made the default decision path. NEG-1 and
  NEG-2 are pass/fail scope guards on every checkpoint.
- Order 484 additionally depends on `spec:accel-capability-probe` (it may
  route only on that document) and on `spec:inference-engine-slots` (it may
  place work only on declared slots).

## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus:inference-policy-router-invariants-shape` — pins the CPU tier-S
  terminal, the 10% headroom rule, the three-strike quarantine, the 5-second
  suspend and 60-second resume thresholds, the three NEG prohibitions, and the
  no-Python constraint

Gating points:
- Exactly four workload classes; unclassified requests route as `interactive`
- Routing table is TOML data; `route()` is pure and fixture-testable
- Every chain terminates in the CPU tier-S terminal or the table fails to load
- Failures advance the chain; three strikes quarantine until re-probe
- Models fit device-visible memory with at least 10% headroom
- Background suspends within 5 s of a battery/power-saver signal and resumes
  only on AC and thermal-nominal and 60 s interactive idle
- No per-op splitting, no vendor-TOPS routing, no idle residency on battery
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
