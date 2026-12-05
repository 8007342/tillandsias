---
tags: [lemonade, inference, embeddings, benchmark, linux, amd, vulkan, rocm]
languages: []
since: 2026-12-01
last_verified: 2026-12-02
sources:
  - https://github.com/lemonade-sdk/lemonade/releases/tag/v2026.48.3
  - local measurement, memo (AMD Radeon 780M gfx1103, 59 GB RAM, Fedora Silverblue 45), 2026-12-01/02
authority: medium
status: current
tier: pull-on-demand
pull_recipe: see-section-pull-on-demand
summary_generated_by: hand-curated
bundled_into_image: false
committed_for_project: false
---

# Lemonade on a Linux iGPU: backend and embedding-model choice

@trace order:2556-3w7t, order:2555-xx2m, order:2557-9tjn

**Use when**: choosing the llama.cpp backend or the Local Experts embedding model
for the enclave Lemonade (`http://inference:13305/api/v1`) on an AMD iGPU host.
Companion to doris-windows' HX 370 / 890M table (order 2553-lxbn).

## Provenance

- Lemonade 2026.48.3 "embeddable" build, inside the inference image.
- Each backend was pinned with `llamacpp_backend` in `/load` and ran in a fresh
  container, one run at a time. Embedding loads used
  `llamacpp_args: "--parallel 1 -b 2048 -ub 2048"`.
- Corpus: every chunk of `openspec/specs/**`, every chunk of the three files cited by
  `spec-rung1.yaml`, and 4,000 random distractor chunks from the rest of the
  `tillandsias-plan spec-index` output (seed 7). 9,300 chunks in all, each cut to
  1,800 characters.
- Queries: 745 `### Requirement:` headings, each stripped from its chunk, plus the 3
  retrieval cases of `spec-rung1.yaml`. A hit means the correct file is in the top k.
- Each model used the query/document prefixes from its model card.

## Embeddings (780M)

| model | backend | docs/s | query ms | dim | R@5 | R@10 | MRR@10 | gt 3 cases |
|---|---|---|---|---|---|---|---|---|
| nomic-embed-text v1 | cpu | 17.8 | 7 | 768 | .841 | .893 | .722 | 3/3 |
| nomic-embed-text v1 | vulkan | 42.6 | 14 | 768 | .849 | .894 | .726 | 2/3 |
| nomic-embed-text v1 | rocm | 42.4 | 11 | 768 | .850 | .894 | .726 | 2/3 |
| nomic-embed-text v2-moe † | vulkan | 31.3 | 15 | 768 | .885 | .924 | .757 | 3/3 |
| nomic-embed-text v2-moe † | rocm | 30.1 | 14 | 768 | .885 | .922 | .759 | 3/3 |
| Qwen3-Embedding 0.6B | cpu | 5.7 | 37 | 1024 | .888 | .924 | .765 | 3/3 |
| **Qwen3-Embedding 0.6B** | **vulkan** | **18.4** | **20** | 1024 | **.892** | **.928** | **.766** | 3/3 |
| Qwen3-Embedding 0.6B | rocm | 20.6 | 24 | 1024 | .885 | .924 | .763 | 3/3 |
| Qwen3-Embedding 4B | cpu | 0.8 | 260 | 2560 | .893 | .936 | .778 | 3/3 |
| Qwen3-Embedding 4B | vulkan | 3.4 | 91 | 2560 | .893 | .932 | .778 | 3/3 |
| Qwen3-Embedding 4B | rocm | 4.2 | 125 | 2560 | .893 | .936 | .777 | 3/3 |

† Context is only 512 tokens. 887 inputs had to be halved until they fit, so the
scores are not comparable to the other rows.

## Chat (780M)

The prompt was about 300 tokens, with 200 generated tokens. One warm-up run, then the mean of 3 runs. TTFT is measured with the prompt cache warm.

| model | backend | load s | TTFT s | tok/s |
|---|---|---|---|---|
| Qwen3-4B-Instruct-2507 | cpu | 13.3 | 0.05 | 20.5 |
| Qwen3-4B-Instruct-2507 | vulkan | 7.8 | 0.04 | 25.6 |
| Qwen3-4B-Instruct-2507 | rocm | 5.1 | 0.05 | 23.3 |
| gpt-oss-20b-mxfp4 | cpu | 9.1 | 0.20 | 20.2 |
| gpt-oss-20b-mxfp4 | vulkan | 3.1 | 0.17 | 24.8 |
| gpt-oss-20b-mxfp4 | rocm | 2.8 | 0.19 | 22.4 |

## Decisions

- **Backend: Vulkan by default. ROCm only on request** (`TILLANDSIAS_LEMONADE_BACKEND=rocm`).
  ROCm is no faster on gfx1103, and its backend is 1.5 GB against Vulkan's 96 MB.
- **Embedding default: Qwen3-Embedding-0.6B.** With distractors, the 4B model adds
  only +0.004 to +0.012 R@10, at 5× slower indexing. doris-windows' 890M table
  reaches the same choice.
- **Chat on an iGPU is memory-bandwidth-bound.** The GPU is only about 1.2× faster
  than the CPU for chat, while embeddings run 2.5–4× faster on the GPU.

## Contention: Lemonade never says "busy" (measured 2026-12-05)

This was measured on CPU, with `max_loaded_models=1` and two embedders (Qwen3-Embedding-0.6B and
nomic v1), each request about 0.2 s apart.
- Every request returned **200**. lemond never sent a 503 or a `Retry-After`.
- It serialises loads. A request for another model waits, then the router logs
  `Slot limit reached for pool standard/embedding, evicting LRU`. Each eviction pauses about 2 s
  for "GPU driver cleanup", then reloads the model. Four alternating requests took 7.3 s.
- A request that arrives while a load is in flight also waits (6.8 s here), then succeeds.
- Slots are counted **per pool** (embedding, chat and so on), so `max_loaded_models=3`
  means three per type, not three in all.

So the "resource busy, try again" answer (operator ruling 2026-12-04) must come from
our routing layer (the tray, 2568-ghcn, and opencode-router.mjs). Lemonade itself queues
and evicts silently.

## Context size: never leave it on auto (measured 2026-12-05)

With `ctx_size` at its default of -1, lemond sizes a chat model's context to the
model's maximum. For Qwen3-4B-Instruct-2507 that is 194,438 tokens, and llama-server
was killed with exit 137 under a 16 GB cap. The KV cache grows about 0.15 GB per 1k tokens:

| ctx_size | resident (CPU) |
|---|---|
| 8,192 | 3.1 GB |
| 32,768 | 6.7 GB |
| 65,536 | 11.6 GB |

On an iGPU that memory is GTT, the same RAM the display uses. The lane sets
`ctx_size=32768` (`TILLANDSIAS_LEMONADE_CTX`). A load that needs more context passes `ctx_size` itself.

## Hazard: never churn models on the iGPU that drives the display

On 2026-12-01, two clients took turns on Lemonade's single embedding slot. That
forced a load and an eviction every 3–6 s, alternating ROCm and Vulkan on the
same 780M, and the host hard-froze within a minute. The lane now pins one backend
per container (`llamacpp.backend`, then `no_fetch_executables=true`, so a request for another backend fails), and keeps three models resident (`max_loaded_models=3`). A fourth concurrent model would still evict; a load-rate floor (lemond has none) is open in 2557-9tjn.

## Pull on Demand

### Source

Compact anchor sheet. The measurements are project-local; pull the upstream
references when adding a backend or a model family, not to read the numbers.

- **Upstream URL(s):**
  - `https://lemonade-server.ai/docs/`
  - `https://github.com/lemonade-sdk/lemonade`
- **Archive type:** single-page references
- **Expected size:** `<1 MB`
- **Cache target:** `~/.cache/tillandsias/cheatsheets-pulled/$PROJECT/runtime/lemonade-linux-igpu-benchmark`
- **License:** reference-docs
- **License URL:** `https://opensource.org/license/mit`

### Materialize recipe (agent runs this)

```bash
set -euo pipefail
TARGET="$HOME/.cache/tillandsias/cheatsheets-pulled/$PROJECT/runtime/lemonade-linux-igpu-benchmark"
mkdir -p "$TARGET"
cp cheatsheets/runtime/lemonade-linux-igpu-benchmark.md "$TARGET/index.md"
```

### Generation guidelines (after pull)

1. Re-measure one backend at a time, in a fresh container each, with nothing else on the GPU.
2. Never alternate models or backends on an iGPU that drives the display (2557-9tjn).
3. Pass `-b 2048 -ub 2048` to embedding loads, or chunks over 512 tokens fail.
