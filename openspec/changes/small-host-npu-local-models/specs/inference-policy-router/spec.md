<!-- @trace spec:inference-policy-router -->

## MODIFIED Requirements

### Requirement: FORGE-ROUTER-6 — Local Models role map, busy back-off and bounded residency

The in-forge router MUST read its roles from DATA,
`images/default/local-models-roles.json`, with one profile per host class
(`windows`, `windows-small`, `linux`, `linux-cuda`, `macos`,
`macos-large`). Each role is an ordered list of Lemonade model ids. The router
MUST use the first id that Lemonade lists as downloaded and that fits the turn,
and MUST then fall back to capability scoring. `OPENCODE_ROUTER_MODEL_<ROLE>`
MUST override a role on one host. Every other clause of FORGE-ROUTER-6 is
unchanged, with one exception: on a profile that declares `llm_swap`, the
clause "MUST serve the turn on a loaded model that fits, or answer busy" does
not apply to a CODE or THINK candidate, which is governed by SMALL-HOST-3. The
router MUST still have no load or unload path.

#### Scenario: A small Windows host resolves every chat role

- **WHEN** the profile is `windows-small` and Lemonade lists `Qwen3-1.7B-GGUF`, `Qwen3-4B-GGUF`, `Bonsai-8B-gguf` and `embed-gemma-300m-FLM` as downloaded
- **THEN** ROUTER, FAST and DELEGATE resolve to `Qwen3-1.7B-GGUF`, CODE resolves to a downloaded CODE candidate, and EMBED resolves to `embed-gemma-300m-FLM`

#### Scenario: The large profile on a small host is a counted failure

- **WHEN** the same inventory is read under the `windows` profile
- **THEN** zero chat roles resolve, and the test asserts that count

## ADDED Requirements

### Requirement: SMALL-HOST-1 — A small-host profile lists the power-efficient backend first

<!-- @trace spec:inference-policy-router -->

A profile for a low-power host MUST list, for every role it fills, an NPU
(`flm`) model id before any llama.cpp id, and MUST end each filled chat role
with a llama.cpp id. ROUTER, FAST and DELEGATE MUST share one candidate list
(the HOME model). A model with no measured role in
`small_model_capability` or the capability cheatsheet MUST NOT lead a role
list, except where the profile's `_why` names it as operator-directed and
unmeasured. An id Lemonade does not list as downloaded MUST be skipped and
MUST NOT be pulled. No agent, tray or router MAY accept a model licence; a
model whose terms the operator has not accepted in person is not pulled.

#### Scenario: NPU first, fallback serves until the operator pulls

- **WHEN** no `flm` chat model is downloaded
- **THEN** the home model is the first downloaded llama.cpp candidate and no request names an `flm` id

#### Scenario: The NPU model takes over without a profile edit

- **WHEN** the operator has pulled `qwen3-1.7b-FLM`
- **THEN** ROUTER, FAST and DELEGATE resolve to it on the next inventory read

### Requirement: SMALL-HOST-2 — Windows selects its profile by memory, once, for tray and forge

<!-- @trace spec:inference-policy-router -->

On a Windows host the role-map profile MUST come from one selector: an
explicit `OPENCODE_ROUTER_HOST_PROFILE` wins; otherwise `windows` at 48 GB or
more of physical memory and `windows-small` below it, including when the
memory read fails. The tray's role preload and the relay's chat policy MUST
read that answer and MUST NOT name a profile as a literal. The tray MUST publish
the profile name to the forge, and the forge's router MUST run under the same
name; when the forge cannot read it, it MUST NOT fall back to `windows`. Preload on a
profile that declares `llm_swap` MUST load at most one model per Lemonade pool: the embedder and the home model, never a CODE or
THINK candidate.

#### Scenario: A 16 GB host

- **WHEN** the host reports 15.2 GB of physical memory and no explicit profile
- **THEN** the tray's preload, the relay's chat policy and the forge's router all name `windows-small`

#### Scenario: Unknown memory cannot over-commit

- **WHEN** the memory read fails
- **THEN** the profile is `windows-small`

#### Scenario: Preload on one LLM slot

- **WHEN** the embedder and two home candidates are downloaded
- **THEN** the preload loads the embedder and the first home candidate and stops, with zero evictions

### Requirement: SMALL-HOST-3 — One resident LLM: a home model, idle-gated swap-ins, and a return

<!-- @trace spec:inference-policy-router -->

On a profile that declares `llm_swap: "idle"`, the relay MUST decide every
load that would evict the resident LLM. It MUST admit a request for an
unresident CODE or THINK candidate only when no LLM request is in flight on
the host, loading it with the profile's context bound; otherwise it MUST
answer 503 with Retry-After. The router MUST forward such a pick and MUST NOT
issue a load. While a swap-in is resident, `/v1/delegate` MUST answer the
typed `not-resident` refusal with a retry time and MUST NOT load, wait
silently or fall back to the cloud; `/v1/expand` and the retrieve-only expert
MUST keep answering. After the swap-in has been idle for
`swap_idle_return_secs`, the tray MUST reload the home model, from one
event-armed timer and without polling. This holds for every caller alike:
a cloud agent's delegated call and a local model's are admitted and refused by
the same rules.

#### Scenario: A coding turn swaps in

- **WHEN** the home model is resident and idle and a CODE turn arrives
- **THEN** the relay loads the CODE candidate with the profile ctx and serves the turn

#### Scenario: A swap never interrupts a call

- **WHEN** a delegated call is in flight on the home model and a CODE turn arrives
- **THEN** the CODE turn gets 503 with Retry-After and the delegated call completes

#### Scenario: A cloud agent delegates during a swap

- **WHEN** a swap-in is resident and a cloud agent calls `/v1/delegate`
- **THEN** it receives `not-resident:<role>:<model>` with a retry time, and `/v1/expand` for the same excerpt ids still answers

#### Scenario: The home model returns

- **WHEN** the swap-in has had no request for `swap_idle_return_secs`
- **THEN** the tray loads the home model and the next `/v1/delegate` is served

### Requirement: SMALL-HOST-4 — Residency limits follow the RAM measured now, with margin and hysteresis

On a host whose profile declares `llm_swap`, the tray SHALL choose the resident
home model from the RAM available at decision time, not from a profile constant.
The budget and the room margin SHALL come from the experts planner's functions in
`tillandsias-core` (`2845-fkc3`); the tray SHALL NOT define a second margin or
subtract the floor itself. The embedder SHALL be admitted before the home model.
A rung SHALL be admitted only at its need plus the margin. The tray SHALL keep the
resident model until room falls below its need without the margin, and then step
down at once. It SHALL step up only to a strictly better rung that has fit at need
plus margin for the shared dwell period.
No model SHALL be pulled to satisfy a rung.

#### Scenario: A 15 GB host keeps the best present model beside the embedder

- **WHEN** a 15 GB Windows host has 7.8 GB available and the downloaded ladder is the 1.7B, Bonsai-8B and 4B GGUF models
- **THEN** the embedder and the highest-fitting rung are resident, and the rejected larger rungs are logged with their working sets

#### Scenario: A budget wobble changes nothing

- **WHEN** available memory moves by a few hundred MiB around the current fit
- **THEN** the home model and the embedder stay resident

#### Scenario: Memory pressure steps down immediately

- **WHEN** available memory falls so the resident home model no longer fits (without margin)
- **THEN** the tray loads the next smaller downloaded rung, and if none fits it keeps only the embedder

#### Scenario: A swap-in that does not fit is refused, not sent to the cloud

- **WHEN** a CODE turn needs a swap-in whose working set exceeds the budget measured now
- **THEN** the relay answers `pool_busy:low-memory` with Retry-After and the turn stays local
