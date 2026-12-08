---
title: Local Small Models Capability (measured, per host x engine x model)
tags: [inference, local-models, benchmark, bonsai, qwen3, igpu, npu, model-choice]
languages: []
since: "2026-12-07"
last_verified: "2026-12-08"
sources:
  - https://huggingface.co/prism-ml/Bonsai-8B-gguf
  - https://huggingface.co/prism-ml/Ternary-Bonsai-8B-gguf
  - https://huggingface.co/prism-ml/Ternary-Bonsai-2-4B-gguf
  - https://huggingface.co/prism-ml/Ternary-Bonsai-2-2B-gguf
  - https://huggingface.co/Qwen/Qwen3-4B-GGUF
  - https://github.com/ggml-org/llama.cpp/releases/tag/b13056
  - https://github.com/PrismML-Eng/llama.cpp/releases/tag/prism-b12303-ba8becb
authority: medium
status: current
tier: pull-on-demand
pull_recipe: see-section-pull-on-demand
summary_generated_by: hand-curated
bundled_into_image: false
committed_for_project: true
---

# Local Small Models Capability (measured)

@trace order:2685-3eji, spec:inference-policy-router

**Version baseline**: one row per host x engine x model, each measured with
`scripts/lua/bench-small-models.lua` (the shared task set, unchanged across hosts).
**Use when**: deciding what a small local model may be trusted with (which router
roles, what AGENTS.md and `tellme` may claim) on a modest host. Claim only what a
row here shows; a model with no row has no measured capability.

Provenance: the numbers are a LOCAL MEASUREMENT (derived, not upstream claims).
The sources above are the model cards and engine releases; they do not vouch for
these figures. Re-run the task set before trusting a row on another host.

## Quick reference — yoga (2026-12-07)

Host: AMD Ryzen AI (Krackan, Radeon 840M iGPU via RADV, XDNA NPU), 14 GiB, Fedora
Silverblue. Engines run inside a toolbox (prebuilt ubuntu-vulkan-x64 binaries).
`-c 8192 --jinja -np 1`, temperature 0, seed 42, 3 runs per task, majority pass.

| Model (quant) | Engine | Device | edit | test | diff* | toolcall | grounded | Score | Decode tok/s | GPU mem |
|---|---|---|---|---|---|---|---|---|---|---|
| Ternary-Bonsai-8B (PQ2_0) | fork:ba8becb | iGPU | 3/3 | 3/3 | 3/3 | 3/3 | 3/3 | **5/5** | 23-25 | +3.3 GiB |
| Ternary-Bonsai-8B (PQ2_0) | fork:ba8becb | CPU | 3/3 | 3/3 | 3/3 | 3/3 | 3/3 | **5/5** | 10-13 | — |
| Bonsai-8B (Q1_0) | upstream b13056 | iGPU | 0/3 | 3/3 | 3/3 | 3/3 | 3/3 | 4/5 | 15-16 | +2.3 GiB |
| Bonsai-8B (Q1_0) | upstream b13056 | CPU | 0/3 | 3/3 | 3/3 | 3/3 | 3/3 | 4/5 | 10-19 | — |
| Bonsai-8B (Q1_0) | fork:ba8becb | iGPU | 0/3 | 3/3 | 3/3 | 3/3 | 3/3 | 4/5 | 13-15 | +2.3 GiB |
| Bonsai-8B (Q1_0) | fork:ba8becb | CPU | 0/3 | 3/3 | 3/3 | 3/3 | 3/3 | 4/5 | 8-10 | — |
| Qwen3-4B (Q4_K_M) | upstream b13056 | iGPU | 0/3 | 2/3 | 3/3 | 3/3 | 3/3 | 4/5 | 22-23 | +3.9 GiB |
| Qwen3-4B (Q4_K_M) | upstream b13056 | CPU | 0/3 | 0/3 | 3/3 | 3/3 | 3/3 | 3/5 | 9 | — |
| Qwen3-1.7B (Q8_0) | upstream b13056 | iGPU | 0/3 | 3/3 | 3/3 | 3/3 | 3/3 | 4/5 | 36 | +3.0 GiB |
| Qwen3-1.7B (Q8_0) | upstream b13056 | CPU | 0/3 | 1/3 | 3/3 | 3/3 | 3/3 | 3/5 | 30 | — |
| Ternary-Bonsai-2-4B (PQ2_0) | fork:ba8becb | iGPU | 0/3 | 1/3 | 3/3 | 3/3 | 3/3 | 3/5 | 28-30 | +1.6 GiB |
| Ternary-Bonsai-2-4B (PQ2_0) | fork:ba8becb | CPU | 0/3 | 0/3 | 0/3 | 3/3 | 3/3 | 2/5 | 12-14 | — |
| Ternary-Bonsai-2-2B (PQ2_0) | fork:ba8becb | iGPU | 0/3 | 3/3 | 0/3 | 3/3 | 3/3 | 3/5 | 59-60 | +0.8 GiB |
| Ternary-Bonsai-2-2B (PQ2_0) | fork:ba8becb | CPU | 0/3 | 3/3 | 3/3 | 3/3 | 3/3 | 4/5 | 56-60 | — |
| Qwen3-0.6B (Q8_0) | upstream b13056 | iGPU | 0/3 | 0/3 | 3/3 | 0/3 | 3/3 | 2/5 | 86 | +1.7 GiB |
| Qwen3-0.6B (Q8_0) | upstream b13056 | CPU | 0/3 | 0/3 | 3/3 | 0/3 | 3/3 | 2/5 | 70-78 | — |
| any | FLM | NPU | — | — | — | — | — | pending: FLM licence | — | — |

\* `diff` is keyword-scored (the one task not executed); the others are executed or
parsed. Prefill on these ~80-token prompts is 13-120 ms everywhere, so time to
first token is not the constraint at this size; decode speed is. Every server
loaded `n_ctx` 8192. GPU memory is the change in the amdgpu VRAM+GTT counters
from before load to after (system-wide, so meaningful on iGPU rows only).
Server RSS: ~130-200 MiB on iGPU rows, 0.3-1.3 GiB on CPU rows.

## Output cap: 768 vs 4096 (Qwen3, thinking on) — yoga iGPU, 2026-12-08

The rows above ran at a 768-token output cap, which cut thinking models off
mid-thought on `edit`. This run sets `BENCH_OUTPUT_CAP` and records each run as
pass, fail or **capped** (it hit the cap with no final answer). A capped run
never counts as a fail, and a capped row is left out of the score.
`think_tokens` is the median reasoning length, counted with the model's own
tokenizer.

| Model | Cap | edit | test | diff* | toolcall | grounded | Score | edit think_tokens | Decode tok/s |
|---|---|---|---|---|---|---|---|---|---|
| Qwen3-4B Q4_K_M | 768 | capped | 2/3 | 3/3 | 3/3 | 3/3 | 4/4 +1 capped | 766 (cap) | 22.5 |
| Qwen3-4B Q4_K_M | **4096** | **3/3** | 3/3 | 3/3 | 3/3 | 3/3 | **5/5** | 1339 | 21-22 |
| Qwen3-1.7B Q8_0 | 768 | capped | 3/3 | 3/3 | 3/3 | 3/3 | 4/4 +1 capped | 766 (cap) | 37 |
| Qwen3-1.7B Q8_0 | 4096 | 0/3 | 3/3 | 3/3 | 3/3 | 3/3 | 4/5 | 1921 | 32-35 |
| Qwen3-0.6B Q8_0 | 768 | capped | 0/3 | 3/3 | 0/3 | 3/3 | 2/4 +1 capped | 766 (cap) | 90-93 |
| Qwen3-0.6B Q8_0 | 4096 | capped | 0/3 | 3/3 | 0/3 | 3/3 | 2/4 +1 capped | 4094 (cap) | 55-83 |

- **Qwen3-4B fixes the bug when it may think for about 1.3k tokens**: 5/5, the
  second small model to do so after Ternary-Bonsai-8B. The price is time: at
  about 21 tok/s on the 840M, that edit takes roughly a minute before the
  answer starts.
- **Qwen3-1.7B's edit failure is real.** With room to finish, it reasons for
  about 1.9k tokens and still answers wrong.
- **Qwen3-0.6B never finishes the edit**: it reasons until any cap runs out.

## What the rows mean

- **Only Ternary-Bonsai-8B fixed the bug.** `edit` (make `median` correct for
  even-length tables) failed for every other model, 0/3. Checked: the failing
  answers are genuinely wrong (Bonsai-8B averages `t[n/2-1]` and `t[n/2]`), and
  the runner's own path passes a correct answer and fails that one.
- **Tool calls and grounded citation are the floor everyone above 0.6B clears.**
  Every model from 1.7B up made a valid OpenCode `read` call and cited only the
  excerpt it used. Qwen3-0.6B never produced a valid tool call.
- **Qwen3's thinking mode costs it `edit` at 768 tokens** (see the cap section: Qwen3-4B passes at 4096). The first answer ran into the
  768-token cap while still thinking. The task set is shared and unchanged, so
  this is measured as is, not tuned away.
- **The iGPU is worth it from 1.7B up**: about 2x decode over CPU for the 4B-8B
  models, at 1.6-3.9 GiB of GTT. For the 2B models CPU and iGPU decode equally.
- **Backend changes answers at temperature 0.** Ternary-Bonsai-2-2B passes `diff`
  on CPU and fails it on the iGPU, 3/3 each way. Do not read one device's
  pass/fail as the other's.

## Common pitfalls

- **`Ternary-Bonsai-8B-Q2_0.gguf` from prism-ml does not load anywhere current.**
  It is the legacy group-128 layout; upstream b13056 and the PrismML fork both
  refuse it ("use the PQ2_0 version of this model (ggml type id 142) or download
  the group-64 Q2_0 file"). Use `PQ2_0` on the fork.
- **`PQ2_0` / `PTQ1_0` need the PrismML fork**; mark those rows `fork:<sha>` so
  nobody reads them as stock Lemonade. `Q1_0` (Bonsai-8B) loads on upstream
  b13056 too, on CPU and on Vulkan (memo saw the same on a 780M).
- **The model cards list CUDA/Metal/CPU kernels only**, but Vulkan (RADV) ran
  every Bonsai file measured here.
- **Building llama.cpp's Vulkan backend with Fedora 45's glslc fails**
  ("Invalid capability operand: 5447"); the release's prebuilt
  `ubuntu-vulkan-x64` works. The prebuilt needs `libssl.so.3` and RADV
  (`mesa-vulkan-drivers`), which the Silverblue host does not have: run it in a
  toolbox.
- **NPU rows need FLM**, an AMD binary-licensed engine; installing it is an
  operator licence decision, pending at the time of this run.

## Pull on Demand

### Source

Compact anchor sheet. The measurements are project-local; pull the upstream
model cards and engine releases when adding a model or an engine, not to read
the numbers.

- **Upstream URL(s):**
  - `https://huggingface.co/prism-ml/Ternary-Bonsai-2-4B-gguf`
  - `https://github.com/PrismML-Eng/llama.cpp/releases/tag/prism-b12303-ba8becb`
  - `https://github.com/ggml-org/llama.cpp/releases/tag/b13056`
- **Archive type:** single-page references
- **Expected size:** `<1 MB`
- **Cache target:** `~/.cache/tillandsias/cheatsheets-pulled/$PROJECT/runtime/local-small-models-capability`
- **License:** reference-docs
- **License URL:** `https://opensource.org/license/mit`

### Materialize recipe (agent runs this)

```bash
set -euo pipefail
TARGET="$HOME/.cache/tillandsias/cheatsheets-pulled/$PROJECT/runtime/local-small-models-capability"
mkdir -p "$TARGET"
cp cheatsheets/runtime/local-small-models-capability.md "$TARGET/index.md"
```

### Generation guidelines (after pull)

1. Re-run `scripts/lua/bench-small-models.lua` unchanged on the target host before claiming a capability there.
2. Name the quant and the engine build in every row; a fork row is `fork:<sha>`.
3. Put each host's rows in its own section; never average across hosts.

## Provenance

- **Local measurement:** yoga-silverblue, 2026-12-07, order 2685-3eji. Driver: one
  `llama-server` per (model, device) inside the `tillandsias-builder` toolbox, the
  task set run against it with `BENCH_URL BENCH_MODEL BENCH_HOST=yoga BENCH_ENGINE
  BENCH_SERVER_PID tillandsias-plan script run scripts/lua/bench-small-models.lua`.
- **Engines:** upstream llama.cpp b13056, `llama-b13056-bin-ubuntu-vulkan-x64.tar.gz`
  sha256 8ae0a8c0fade506ed1a33785a7de10662dc323a23b7d61be66a5f01f79e5b186.
  PrismML fork release prism-b12303-ba8becb (commit ba8becbe83fc),
  `llama-prism-b12303-ba8becb-bin-ubuntu-vulkan-x64.tar.gz` sha256
  7cca9443c0093e86f3fb424586ddf032a651874c0ccb3328eed3cd3c673aa482.
- **Weights** (all Apache-2.0, ungated, checked before download; qwen2.5-3B was
  excluded for its Qwen Research licence): sha256 of each file —
  Bonsai-8B-Q1_0 284a335a…, Ternary-Bonsai-8B-PQ2_0 1376f942…,
  Ternary-Bonsai-2-4B-PQ2_0 d406b1e9…, Ternary-Bonsai-2-2B-PQ2_0 d5f01a4e…,
  Qwen3-4B-Q4_K_M 7485fe6f…, Qwen3-1.7B-Q8_0 061b54da…, Qwen3-0.6B-Q8_0 9465e63a….
- <https://huggingface.co/prism-ml/Ternary-Bonsai-2-4B-gguf> — states which formats
  run on upstream (Q2_0, b11556+) and which need the fork (PQ2_0, PTQ1_0).
- <https://github.com/PrismML-Eng/llama.cpp/releases/tag/prism-b12303-ba8becb> — the
  fork release whose prebuilt was measured.
- **Other hosts:** yolanda (Ryzen AI 7 350, 860M, Lemonade, row 2686-m2v7) and memo
  (780M) run the same task set; their rows go in their own sections when they land.
- **Last updated:** 2026-12-07
