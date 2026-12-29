---
title: Lemonade Parallelism Benchmark (doris-windows, 2026-12-10)
tags: [inference, lemonade, llamacpp, parallelism, benchmark, router, embeddings]
languages: []
since: "2026-12-10"
last_verified: "2026-12-10"
# Staleness (operator rule 2026-12-07): weekly while new, then monthly, then
# quarterly. Past refresh_after, treat every number below as unverified.
stability: new
refresh_cadence: weekly
refresh_after: "2026-12-17"
sources:
  - https://github.com/ggml-org/llama.cpp/blob/b12973/tools/server/README.md
  - https://lemonade-server.ai/docs/
authority: medium
status: current
tier: pull-on-demand
pull_recipe: see-section-pull-on-demand
summary_generated_by: hand-curated
bundled_into_image: false
committed_for_project: true
---

# Lemonade Parallelism Benchmark (doris-windows, 2026-12-10)

@trace order:2753-8ngw

**Use when**: choosing `--parallel` (`-np`) for a local model, or deciding which models the router may send concurrent requests.

## Quick reference

- **Qwen3-4B, `--parallel 4`: about 2.5x aggregate throughput** (23.7 to 58-61 tok/s at 4 concurrent) with no single-request cost.
- **`--kv-unified` did not change throughput.** Every difference is within about 5%, the noise level of these runs. Choose it for context handling, not speed.
- **Embedder: no gain.** About 16 inputs/s whatever the batch size or slot count.
- **NPU (FLM) gemma4: no gain** at 2 concurrent.
- **35B: unknown.** One short rep, so do not cite it as a parallelism result.

## Provenance

- **Local measurement** by doris-windows on one host; not upstream claims. Re-run before trusting the numbers elsewhere.
- <https://github.com/ggml-org/llama.cpp/blob/b12973/tools/server/README.md> — `-np` defaults to auto, continuous batching defaults to on, and `--kv-unified` is one KV buffer shared by all sequences, on by default only when the slot count is auto. Read 2026-12-10.
- <https://lemonade-server.ai/docs/> — Lemonade server API.
- **Last updated:** 2026-12-10

## Hardware and versions

| Item | Value |
|---|---|
| CPU | AMD Ryzen AI 9 HX 370, 12 cores / 24 threads |
| GPU | Radeon 890M iGPU (gfx1150); Lemonade reports 1.8 GB dedicated + 45.6 GB shared memory |
| NPU | XDNA2 |
| RAM | 64 GB, shared with the iGPU |
| OS | Windows 11 Home, build 26300 |
| Lemonade | 2026.50.10 for the 2026-12-10 runs; 2026.50.7 was installed on 2026-12-07, and the version was not re-read on 2026-12-08 |
| llama.cpp / FLM | b12973 / v1.0.14 |

## Qwen3-4B-Instruct-2507-GGUF (Q4_K_M), 2026-12-10

One session, 08:11 to 08:14 UTC, ctx_size 32768, no other model loaded.
Cells are aggregate tok/s, with the p50 request latency in parentheses.

| llamacpp_args | 1 concurrent | 2 concurrent | 4 concurrent |
|---|---|---|---|
| `--parallel 1` | 22.1 (2.88 s) | 23.7 (4.02 s) | 23.7 (6.74 s) |
| `--parallel 2` | 23.0 (2.82 s) | 40.2 (3.18 s) | 41.0 (4.67 s) |
| `--parallel 2 --kv-unified` | 22.9 (2.80 s) | 39.8 (3.19 s) | 40.4 (4.74 s) |
| `--parallel 4` | 22.7 (2.84 s) | 39.3 (3.23 s) | 58.2 (4.37 s) |
| `--parallel 4 --kv-unified` | 22.5 (2.84 s) | 39.7 (3.20 s) | 61.3 (4.17 s) |

The 2026-12-08 session agrees at 4 concurrent: 21.7 (`-np 1`), 37.6 (`-np 2 --kv-unified`), 57.0 (`-np 4 --kv-unified`).

## Qwen3-Embedding-0.6B-GGUF, 2026-12-08

ctx_size 32768, `-b 2048 -ub 2048`. Cells are inputs/s, with p50 in parentheses.

| Request shape | `--parallel 1` | `--parallel 2 --kv-unified` |
|---|---|---|
| 1 input, 1 concurrent | 15.1 (0.06 s) | 11.9 (0.07 s) |
| 1 input, 4 concurrent | 16.4 (0.15 s) | 16.8 (0.18 s) |
| 32 inputs, 1 concurrent | 16.4 (1.95 s) | 15.3 (2.04 s) |
| 32 inputs, 2 concurrent | 16.3 (2.87 s) | 15.1 (3.13 s) |

The flat ceiling suggests the iGPU is the limit; GPU utilisation was not sampled. `-np 2` without `--kv-unified` was not measured.

## Other models at `--parallel 1` or no setting, 2026-12-08

| Model | Device | 1 concurrent | 2 concurrent | Rounds |
|---|---|---|---|---|
| gemma4-it-e4b-FLM | NPU | 12.0 tok/s (5.32 s) | 12.0 tok/s (8.07 s) | 2 |
| Qwen3.6-35B-A3B-MTP-GGUF, 32 tokens | iGPU | 14.9 tok/s (2.15 s) | 26.8 tok/s (1.72 s) | 1 |

## In a forge, before and after 2753-q6mt, 2026-12-10

Qwen3-4B at `--parallel 4 --kv-unified`, ctx_size 65536, Lemonade 2026.50.10, llama.cpp b12973. One Local Models forge, distinct prompts, 64 tokens, 4 rounds. Aggregate tok/s, p50 in parentheses.

| Path | 1 concurrent | 2 concurrent | 4 concurrent |
|---|---|---|---|
| **Before**, 08:49-08:52 UTC: router + relay | 20.1 (3.15 s) | 20.5 (6.19 s) | 20.6 (9.22 s) |
| Before: relay only | 21.1 | 37.1 | 36.6, 8 of 16 refused 429 |
| Before: host direct | 21.9 (2.96 s) | 38.4 (3.34 s) | 55.9 (4.59 s) |
| **After**, 09:50-09:54 UTC: router + relay, run 1 | 15.2 (4.21 s) | 26.7 (4.88 s) | 50.6 (5.07 s) |
| After: router + relay, run 2 | 21.4 (3.02 s) | not run | 50.7 (5.05 s) |
| After: relay only | 22.1 (2.92 s) | 36.4 (3.51 s) | 55.0 (4.69 s) |
| After: host direct | 22.7 (2.85 s) | 35.6 (3.60 s) | 53.7 (4.83 s) |

- **4 against 1 concurrent:** 2.4x in run 2. Every After request was answered.
- **Run 1 is not clean:** the embedder was in use at its start, for the forge's experts index.
- **/embeddings keeps the cap of 2.** That index build drew three 429s, 09:51:27 to 09:51:37 UTC.
- **Re-run, in a forge:** `node scripts/bench-forge-parallelism.mjs router http://localhost:13306/v1/chat/completions delegate 1,2,4`

## Method

- **Transport:** non-streamed HTTP straight to Lemonade on loopback. The forge router and the relay are not in the path.
- **Chat:** the prompt "Write a short paragraph about rivers." with `max_tokens` 64 and temperature 0. Each cell is 3 rounds of N simultaneous identical requests, 8 to 20 s of load.
- **Embeddings:** one repeated sentence of about 930 characters per input, 3 rounds per cell.
- **Aggregate tok/s:** completion tokens over wall time, so it includes prompt processing and queueing.
- **Settings:** each row is a fresh `/api/v1/load`, without `save_options`.

## Limits

- **Short identical prompts.** Prompt caching flatters them, and long agent turns (about 42k tokens) were not tested.
- **No contention test.** Models were not run against each other for the iGPU.
- **Not measured:** time to first token, memory per setting, power, and the context each slot gets with and without `--kv-unified`.
- **In a forge,** 4 slots need 2753-q6mt: without it the router runs one request at a time and the relay allows 2 per lane.
- **Not measured in a forge:** two forges at once, and the fat models' limit of one (unit tests cover it).

## Pull on Demand

> This cheatsheet is committed for the project and is not bundled into forge images.

### Source

- **Upstream URL(s):**
  - `https://github.com/ggml-org/llama.cpp/blob/b12973/tools/server/README.md`
- **Archive type:** `single-html`
- **Expected size:** `~1 MB extracted`
- **Cache target:** `~/.cache/tillandsias/cheatsheets-pulled/$PROJECT/runtime/lemonade-parallelism-benchmark`
- **License:** see-license-allowlist

### Materialize recipe (agent runs this)

```bash
set -euo pipefail
TARGET="$HOME/.cache/tillandsias/cheatsheets-pulled/$PROJECT/runtime/lemonade-parallelism-benchmark"
mkdir -p "$TARGET"
cp cheatsheets/runtime/lemonade-parallelism-benchmark.md "$TARGET/index.md"
```

### Generation guidelines (after pull)

1. Re-run the matrix after a Lemonade or llama.cpp upgrade, or past `refresh_after`.
2. Record the version, date and full setting with every number.
