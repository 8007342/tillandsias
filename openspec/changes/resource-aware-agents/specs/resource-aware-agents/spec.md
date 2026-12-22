# resource-aware-agents delta

@trace order:2918-wpqb, order:2918-gnyp, order:2918-ciqi, order:2918-hy7e

## ADDED Requirements

### Requirement: Agents can read the host's resources in one small call

The host MUST offer this as the read-only MCP tool `gpu.status`, written
`resources_now` below; there MUST NOT be a second tool for it. For each device
(cpu, gpu per index, npu), it MUST report:

- total and free memory in MiB;
- the memory kind (`discrete` or `unified`);
- each resident model with its ctx, lane and whether it is fat;
- the router's queue depth;
- GPU jobs running and waiting, with the GB each needs.

The answer MUST fit in 1024 tokens. A value the host cannot read MUST be
`null` with a named reason, never a guess.

> Delta: on 2026-12-17 the router saw only "busy", and a cold load on
> macuahuitl ran out of memory without anything having read free VRAM first.

#### Scenario: A full GPU is visible before a load
- **WHEN** an agent calls `resources_now` on macuahuitl with Qwen4, the 4B and the embedder resident
- **THEN** the gpu entry reports free memory under 2.5 GB and lists the three models with their ctx

On `unified` memory a GPU's free figure MUST be the smaller of the GPU
counter's free figure and the host's free RAM, less the display reserve of
2568-tj5m (the larger of 2 GiB and 10% of the memory the GPU can use). A host whose free RAM is not
known MUST report that GPU's free memory as `null`.

> Delta: on doris, 2026-12-18, with Qwen4 on the GPU and a 4B on the NPU, the
> GPU counter implied 20 GB free while Windows had 8.6 GB of RAM free. The
> counter does not see the NPU model.

#### Scenario: Unified memory is not counted twice
- **WHEN** the GPU counter leaves 20 GB and the host has 8.6 GB of RAM free
- **THEN** the gpu entry reports 8.6 GB less the display reserve

#### Scenario: A VM guest reports the host, not itself
- **WHEN** an agent in the Windows guest calls `resources_now`
- **THEN** the RAM and GPU figures are the ones the tray measured on the host
- **AND** the guest's own memory size is not reported as the host's

#### Scenario: An unreadable counter is null, not zero
- **WHEN** the GPU memory counter cannot be read
- **THEN** that field is `null` with a reason
- **AND** the rest of the answer is still returned

### Requirement: A GPU job gets room by the host's strategy, never by shrinking context

A GPU job MUST declare its need in GB through the admission queue of
2094-65yz. When the room is short, the broker MUST pick the strategy that
fits the device's memory kind:

- on `discrete` memory, demote placement by reloading the big model with
  more MoE expert layers on the CPU;
- on `unified` memory, unload the big model between turns, after a small
  chat model from the profile's `gpu_job_chat` is resident.

Under either strategy the broker MUST restore the big model after the job
ends. It MUST NOT reduce any model's context size. It MUST NOT start the job
until the room is free: read back from `resources_now` after a demote, or
Lemonade's answer that the unload is done. Every demote, unload and restore
MUST be logged with the time it took.

A chat model MUST stay loaded throughout. When no small one can be loaded,
the big model stays and the job runs beside it. The host reports the state
only as data, in the relay's `/health` (`tillandsias_gpu_job`), for the
router to act on. The app MUST NOT show text about it.

#### Scenario: A render on a discrete GPU demotes Qwen4
- **WHEN** a 6 GB render is submitted on macuahuitl with 2.1 GB free
- **THEN** Qwen4 is reloaded with more `--n-cpu-moe` layers at the same ctx
- **AND** the render starts only after `resources_now` shows 6 GB free
- **AND** Qwen4 is restored to its param_set after the render ends

#### Scenario: A render on unified memory leaves the small model loaded
- **WHEN** an image generation that does not fit is submitted on doris while Qwen4 is resident
- **THEN** the NPU 4B is resident before Qwen4 is unloaded
- **AND** Qwen4 is unloaded between turns, never mid-turn
- **AND** it is reloaded after the job, at the ctx it had or its param_set's, whichever is larger

#### Scenario: No small chat model can be loaded
- **WHEN** a GPU job needs room and no `gpu_job_chat` model is on the host
- **THEN** Qwen4 stays loaded
- **AND** nothing is downloaded

#### Scenario: Context is never the lever
- **WHEN** any demote or unload is planned
- **THEN** no load request carries a ctx_size below the model's param_set ctx_size

### Requirement: A busy fat model is waited for, never replaced by another fat model

When a request's role model is fat and busy, the router MUST wait (back off
and retry) and MUST NOT load another fat model in its place. It MUST NOT
load any model whose declared size exceeds the free memory that
`resources_now` reports.

> Delta: on doris, 2026-12-17 21:00Z, Qwen4 was at its one-request cap.
> The router loaded Qwen3.6-35B, Lemonade evicted Qwen4, and a 400 s turn
> produced nothing.

#### Scenario: Qwen4 busy, Qwen3.6 not loaded
- **WHEN** a CODE turn arrives while Qwen4 serves another request
- **THEN** the turn waits for Qwen4
- **AND** no other fat model is loaded

### Requirement: The orchestrator delegates by resource and yields the GPU

The forge instructions and the role map MUST name an orchestrator role (the
big model) and sub-agent roles (DELEGATE, FAST) homed on the NPU or CPU.

A sub-agent turn MUST use a slim prompt that fits the sub-agent model's
context:

- 8192 tokens for the NPU 4B (yolanda: it does not load at 32768);
- measured, not estimated: the first turn is counted with the router's
  token counter.

While a GPU job has the big model unloaded, the router MUST send its turns
to the small chat model that stayed loaded, when they fit its context.
Turns that do not fit wait.

#### Scenario: A sub-agent turn fits the NPU 4B
- **WHEN** the orchestrator delegates a task to a DELEGATE sub-agent on doris
- **THEN** the sub-agent's first turn is at most 8192 tokens, counted by the router
- **AND** it is served by qwen3-it-4b-FLM, not by Qwen4

#### Scenario: Chat continues during a render
- **WHEN** a chat turn arrives while a render has Qwen4 unloaded on doris
- **THEN** the NPU 4B answers it
- **AND** Qwen4 answers the turns after it is loaded again
