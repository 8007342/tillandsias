# Design — small-host-npu-local-models

<!-- @trace spec:inference-policy-router -->

## 1. The profile

`profile-windows-small.json` is the proposed entry. Rules behind it:

| Role | Candidates, in order | Backend |
|---|---|---|
| ROUTER, FAST, DELEGATE (the HOME model) | `qwen3-1.7b-FLM` | NPU, not downloaded |
| | `Qwen3-1.7B-GGUF` | llama.cpp, downloaded, 4/5 measured |
| | `Bonsai-8B-gguf` | llama.cpp, downloaded, 4/5 measured |
| CODE, THINK (fat swap-ins) | `Ternary-Bonsai-2.5-27B-GGUF-Ternary-Bonsai-2.5-27B-Q2_0` | llama.cpp, downloaded, unmeasured |
| | `qwen3-4b-FLM` | NPU, not downloaded |
| | `Qwen3-4B-GGUF` | llama.cpp, downloaded, edit 3/3 before the reap |
| | `Bonsai-4B-gguf` (CODE only) | llama.cpp, pull failed twice on 2026-12-08 |
| EMBED | `embed-gemma-300m-FLM` | NPU, downloaded |
| | `Qwen3-Embedding-0.6B-GGUF` | llama.cpp, not downloaded |

- The three home lists are identical on purpose. With one LLM slot, a
  different first candidate per role would make ROUTER evict DELEGATE.
- `qwen3-0.6b-FLM` is downloaded and on the NPU, and is left out: the 0.6B
  holds no role by measurement (2/5, no valid tool call).
- The Ryzen AI hybrid ids (`Qwen3-1.7B-Hybrid`, `Qwen3-4B-Hybrid`) and the
  `qwen3.5` FLM ids are benchmark candidates only. doris measured `ryzenai-llm`
  at 2-4 tok/s; nothing here is measured. They enter a role list only from a
  benchmark row.
- `chat_ctx_size` 8192: the only context measured on this host. Qwen3-4B at
  8192 with a 4096-token output cap drove free memory to the ~2.5 GB floor
  where the host reaps background work. `context_budget` 4096 keeps the input
  half so a CODE answer has its 4096 output tokens.
- Consequence, stated to agents by the CAP renderer: on this profile local
  models serve the Local Experts and short chat. OpenCode's first forge turn
  (~42k tokens with 125 tool schemas) does not fit and is refused by the
  context meter once calibrated, not silently truncated.
- The 27B ternary Bonsai leads CODE/THINK at the operator's direction. Its
  8.01 GB of weights exceed the 7.7-8.0 GB this host has free before a load
  with WSL and the tray up. Whether it loads at all on Lemonade's bundled
  llama.cpp (the 8B PQ2_0 needs the PrismML fork) is unknown. If the benchmark
  shows it does not fit, it is removed from the list, not left as a dead first
  candidate: a first candidate that always fails costs a load attempt and an
  eviction of the home model on every CODE turn.

## 2. What preload means with one LLM

`preload` is `[embed-gemma-300m-FLM, qwen3-1.7b-FLM, Qwen3-1.7B-GGUF]` with
`max_resident` 2. The tray's run (2585-lmpl) is sequential, skips ids that are
not downloaded and stops at the cap, so it loads the embedder plus the FIRST
downloaded home candidate and stops. Today that is `embed-gemma-300m-FLM` and
`Qwen3-1.7B-GGUF`.

So on this profile preload means: the embedder, and the home LLM. Never a
CODE/THINK model. The list is literal, not role-resolved; task 2.3 makes the
tray stop after one model per Lemonade pool so a missing embedder can never
make the run load two LLMs in a row (the second would evict the first).

`max_resident` 2 is a ceiling for the router's arithmetic. Lemonade's own
per-pool bound (`llm: 1`, `embedding: 1`) binds first, and the router already
reads it from `/health` before `max_resident`.

## 3. How NPU (flm) and llama.cpp residency interact

Known (read from `/api/v1/health`, not assumed):

- Lemonade bounds residency per TYPE, not per backend. An `flm` LLM and a
  `llamacpp` LLM share the one `llm` slot. Loading either evicts the other.
- The embedder is in the `embedding` pool. It does not compete with the LLM
  slot in Lemonade's count.

Unknown, and named as unknown rather than filled in:

- Whether the NPU itself admits an `flm` LLM while the `flm` embedder is
  loaded. If the NPU is exclusive, loading `qwen3-1.7b-FLM` evicts
  `embed-gemma-300m-FLM` although the pools differ, and the profile must pair an
  NPU LLM with the GGUF embedder (or the reverse). The benchmark row measures
  this first, before any score.
- Whether `flm` honours `ctx_size` in `/api/v1/load`. If it does not, an FLM
  model's context is its own fixed value and the profile needs a per-model
  `ctx_size` entry (capability.rs already reads one).
- Whether an NPU model serves more than one request at a time.

Design rule until measured: an FLM LLM and the FLM embedder are assumed to
co-reside only after the benchmark says so. The tray's existing rule already
protects the unknown case: if a load makes Lemonade drop a resident model, the
preload run stops and logs it.

## 4. Single-LLM swap (`llm_swap: "idle"`)

Today, on a pool of 1:

- `opencode-router.mjs` `admits()` refuses any pick that is not loaded when the
  pool is full, and serves the turn on the loaded model. A CODE turn is
  answered by the 1.7B home model. The fat model is unreachable.
- If the fat model is resident instead, `/v1/delegate` answers `not-resident`
  for every delegated call, so cloud agents lose the Local Experts' synthesis.

The relay is the authority here: it holds the in-flight count and owns loads.
The router can only observe `/health`. So:

1. **Router.** With `llm_swap: "idle"` in the profile, a pick that is a
   CODE/THINK candidate and is not resident is forwarded instead of replaced.
   The router still issues zero load calls. Any other unresident pick keeps
   today's behaviour.
2. **Relay (ChatGuard).** A request for an unresident role model whose load
   would evict (llm pool full) is admitted only when no LLM request is in
   flight host-wide. Otherwise 503 `pool_busy:` with Retry-After, which the
   router already waits out at 2, 4, 8, 16 s. The load carries the profile ctx.
3. **Delegate during a swap.** `admit_resident_only` is unchanged: the home
   model is not resident, so the answer is the existing typed
   `not-resident:<role>:<model>`. The router adds a `retry_after` derived from
   `swap_idle_return_secs` and names the swap as the reason. A cloud agent
   reads a typed refusal with a time, never a hang and never a cloud fallback.
   `/v1/expand` and `tillandsias-experts/retrieve` need only the embedder and
   keep working throughout.
4. **Return home.** When the swap-in's last permit drops, the tray arms one
   timer for `swap_idle_return_secs` (300). A new request for the swap-in
   re-arms it. On expiry with nothing in flight the tray loads the home model
   (which evicts the swap-in). Event-driven, one timer, no polling.
5. **Runtime hints (2708-6y8m).** The delegate hint envelope gains
   `home_model` and `swap_in_resident`, each with its `/health` source and
   sample time. Advisory, as that row requires.

Rejected: raising `max_loaded_models` to hold both. A 1.7B (3.2 GB) plus a 4B
(4.8-6.1 GB) leaves under the 2.5 GB floor on this host. Also rejected: a
tray-menu "coding mode" toggle as the only path to the fat model. It keeps the
router untouched, but an agent cannot press a tray button. It remains the
fallback if the swap proves unstable.

## 5. Selection

An uncommitted edit in this checkout (seen 2026-12-08, author not this design
pass) already implements most of this and the design adopts its mechanism
rather than a second one:

- **Tray (host).** `role_preload::windows_profile_for(explicit, ram_gb)`: an
  explicit `OPENCODE_ROUTER_HOST_PROFILE` wins; else `windows` at
  `WINDOWS_LARGE_MIN_GB` (48, the darwin boundary of 2709-rphq) and
  `windows-small` below it, including when the read fails. The relay's chat
  policy reads it instead of the `"windows"` literal.
- **Forge.** The relay adds `tillandsias_profile` to its projected `/health`;
  `opencode_router_start` reads it when the transport is relay and no profile
  is exported. One source, no control-wire change. `2685-jycj` (guests learn
  the profile from the tray) is then satisfied for Windows by this read and
  should say so, not be duplicated.
- **CAP.** `capability.rs` must take the same name; check that the guest's CAP
  record does not still say `windows`.

Gaps this design adds to that edit:

- The `/health` read fails soft to `windows`. On a small host that is the
  wrong profile, silently. It should fail to `windows-small` (the profile that
  cannot over-commit), or to the router's built-in defaults with a named log
  line.
- A disagreement between tray and forge profiles is the dangerous state: the
  relay refuses (`not-a-role`) what the router picks. The litmus asserts the
  two names are equal on one launch, not that each is individually valid.
- The selector keys on memory only. A small Windows host without an NPU lists
  no `flm` id, so every role must end in a llama.cpp id it can resolve.

### 5a. Where the proposed profile differs from the in-flight `windows-small`

`profile-windows-small.json` is this design's proposal. The working tree
carries another entry of the same name. Differences, each checked against
yolanda's inventory of 2026-12-08:

| Field | In-flight edit | This proposal | Why |
|---|---|---|---|
| `preload` | `Qwen3-Embedding-0.6B-GGUF`, `qwen3-4b-FLM` | `embed-gemma-300m-FLM`, `qwen3-1.7b-FLM`, `Qwen3-1.7B-GGUF` | Neither in-flight id is downloaded here, so that preload loads nothing. |
| ROUTER/FAST vs DELEGATE | 1.7B first vs 4B first | one shared list | With `llm: 1`, two different first candidates evict each other, and `/v1/delegate` is resident-only. |
| 4B GGUF id | `Qwen3-4B-Instruct-2507-GGUF` | `Qwen3-4B-GGUF` | The former is doris's id; yolanda lists the latter. Keeping both is harmless. |
| EMBED | `Qwen3-Embedding-0.6B-GGUF` only (the index's embedder) | `embed-gemma-300m-FLM`, then the GGUF | Operator direction is NPU first, and the GGUF embedder is not downloaded here. The in-flight reason is real: see Risks, embedder switch. Unresolved; an operator call. |
| `chat_ctx_size` | 16384 | 8192 | 8192 is the only measured value; 4B at 8192 already reached the reap floor. 16384 is unmeasured, not wrong. |
| `fat` | the 27B only | every CODE/THINK candidate | A 4B swap-in also evicts the home model. |
| FAST | includes `Bonsai-4B-gguf` | `Bonsai-8B-gguf` | Bonsai-4B's pull failed twice here and it is unmeasured; Bonsai-8B is downloaded and scored 4/5. |

## 6. Relay upstream port

`LEMONADE_UPSTREAM` is `127.0.0.1:13305`. This host's Lemonade is on 8000. The tray takes the port from its own
configuration (a host-only setting, default 13305), still resolved to loopback
and refused otherwise (2609-kncz 1.2). No probing of ports, no value from the
guest. First step of that row is to confirm how yolanda's tray reaches
Lemonade today; the constant may already be overridden somewhere this design
did not find.

## 7. Capability claims

`small_model_capability` keys are quant names from yoga's llama.cpp runs. On
Lemonade the ids are `Qwen3-4B-GGUF`, `Bonsai-8B-gguf`, and so on, so the CAP
renderer finds no claim for any model in this profile. Each entry gains an
optional `lemonade_ids` list; a claim is made only for an id with a measured
row on the same backend class (an `flm` id gets no claim from a llama.cpp
measurement).

## 8. Benchmark (operator-gated)

Extends `2686-m2v7`, whose FLM row reads "pending: FLM licence (operator)".
Same task set (`scripts/lua/bench-small-models.lua`), same columns, plus:

- NPU co-residency (section 3), measured first.
- Energy: joules per output token and idle watts with the model resident, on
  battery, from the battery discharge rate; AC rows are marked "no energy".
  The method is validated on a llama.cpp row already measured before any FLM
  row is trusted.
- Swap cost: seconds and minimum free memory for home -> swap-in -> home.
- Candidates: `qwen3-1.7b-FLM`, `qwen3-4b-FLM`, `qwen3.5-2b-FLM`,
  `qwen3.5-4b-FLM`, `qwen3-it-4b-FLM`, `Qwen3-1.7B-Hybrid`, `Qwen3-4B-Hybrid`,
  the 27B ternary Bonsai, `embed-gemma-300m-FLM` against
  `Qwen3-Embedding-0.6B-GGUF`.

Ordering rule the results apply: among candidates that pass the role's task
set, the lowest joules per token leads; speed breaks ties.

## Risks

- The 27B may never fit; see section 1.
- FLM licence terms may forbid the use; then the profile is GGUF-only and the
  name is misleading.
- Embedder switch: the index must be queried by the embedder that built it
  (2681-apqb reads the index's `.model`). Preferring `embed-gemma-300m-FLM`
  while an index built with Qwen3-Embedding exists means a re-index or a
  mismatch, and the embedding pool holds one model.
- Swap thrash: alternating CODE and DELEGATE calls each pay a load.
  `swap_idle_return_secs` and the idle gate bound it; the benchmark measures it.

## 9. Limits from the RAM measured now (low-RAM hosts)

Coordinator relay, 2026-12-12: on a low-RAM host the limits adjust at runtime
to the RAM measured at that moment, with margin and hysteresis. The PLANNER
side (which rung is main beside the embedder, a minimum room margin after
admission, hysteresis against budget wobble, no download proposed for a role
that would not be admitted now) is memo's `2845-fkc3` and is not restated
here. This section is the Windows tray side that consumes the same rule.

What is static today and should not be:

- `max_resident` and the preload list are profile constants. On yolanda
  (15.2 GB visible) free memory before any load is 7.7-8.0 GB with WSL and
  the tray up, and it moves by gigabytes as the WSL2 guest balloons and as the
  operator opens apps. A constant that fits at 8 GB free over-commits at 5 GB.
- The measured floor is ~2.5 GB host free: below it the host reaps background
  work (memory notes for this host). That floor is the margin's base, not a
  new constant.

The rule, Windows tray:

1. **Measure.** Available physical memory from `GlobalMemoryStatusEx`
   (`ullAvailPhys`), read at the decision, never cached across decisions.
   Lemonade's resident set is added back only for models the plan actually
   evicts, never for a loaded main (`2844-8bbc`); this is the planner's
   `room_mib` (budget minus new residents).
2. **Budget.** The tray calls the planner's budget function in
   `tillandsias-core` (`experts_rungs`), which already subtracts the swap or
   reap floor, and its `room_margin_mib(&Measurement)`, derived from the
   existing swap floor and pool headroom. The tray writes no formula of its
   own: computing `available - floor` locally and then reading the planner
   budget would subtract the floor twice (memo review, 2026-12-12).
3. **Pick.** The embedder is admitted first (Local Experts need it; it is
   small: 0.3-0.9 GB). Then the HOME model is the FIRST downloaded candidate in
   the role list, walking a size-ordered ladder, whose working set fits the
   remaining budget. Working set is the measured figure from the capability
   rows where one exists, else weights x 1.25 plus the ctx KV estimate,
   labelled unmeasured.
4. **Hysteresis; the margin is the band.** Admit or step up at need + margin;
   a step up also needs a strictly better rung that has fit at need + margin
   for the shared dwell (300 s). KEEP the resident home model until room falls
   below its need WITHOUT the margin, then step down at once. Requiring the
   margin on the way down too would leave no band, and a 100 MiB wobble would
   flip the model. This is `2845-fkc3`'s rule, not a copy of it. The planner
   runs per launch, so it persists a "first fit at" timestamp beside its plan
   cache and exposes it; the tray reads that or keeps its own in memory.
5. **When.** Re-evaluated at tray start, on a load refusal, and when the
   return-home timer of section 4 fires. Event-driven: no polling loop.
6. **Swap-ins.** A CODE/THINK swap-in (section 4) is admitted only if it fits
   the budget measured at that moment, else the relay answers
   `pool_busy:low-memory` with Retry-After. Never a cloud turn.
7. **Say it.** Each decision logs the measured available, the budget, the
   picked rung and the rejected larger rungs with their working set, and the
   relay `/health` projection carries `home_model` and `budget_mib` with the
   sample time so `2708-6y8m` hints and `tellme models` can state them.

### 9a. A 15 GB Windows host: the best present model beside the embedder

Worked through on yolanda's inventory (2026-12-08) at 7.8 GB available on
15.2 GB, with the arithmetic that shipped (`2845-fkc3`, bound by `2848-iybw`
at dd5897bb7; `tillandsias_core::experts_rungs`):

- floor: `swap_floor_mib` = max(10% of RAM, 1 GiB) = ~1.5 GB here. This is
  NOT the ~2.5 GB reap floor measured on this host (section 9): the shipped
  budget is ~1 GB more generous than the reap evidence. Named, not resolved.
- budget: `ram_budget_mib` = available - floor = ~6.3 GB.
- margin: `room_margin_mib` = max(10% of the budget, 256 MiB) = ~0.63 GB,
  needed to admit or step up, not to keep (point 4).

| Step | Model | Working set (GB) | Budget left (GB) |
|---|---|---|---|
| budget | | | 6.3 |
| embedder | `embed-gemma-300m-FLM` | ~0.4 (unmeasured) | 5.9 |
| home, rung 1 | `Bonsai-8B-gguf` | measured 4/5; ~1.4 weights | fits with margin |
| home, rung 2 | `Qwen3-4B-GGUF` | 4.8-6.1 at ctx 8192 | fits with margin at 4.8, not at 6.1 |
| CODE swap-in | 27B ternary Bonsai | 8.01 weights | never fits; removed per section 1 |

So "best present" is a ladder over DOWNLOADED ids only (no pull), ordered by
measured score then size, and the tray takes the highest rung that fits after
the embedder. At 10 GB available the same host would step up to
`Qwen3-4B-GGUF` after the dwell; at 5 GB it would drop to `Qwen3-1.7B-GGUF`
and, below the embedder's own fit, keep only the embedder so `/v1/expand`
survives. The ladder replaces a fixed preload second entry; the profile's
candidate order still decides ties.

Unknowns, named: the working set of the FLM ids on the NPU (whether NPU
weights count against host RAM at all), and whether Lemonade reports a
per-model resident size. Until measured, FLM ids are costed at their
download size and labelled unmeasured.
