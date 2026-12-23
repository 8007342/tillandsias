# Small discrete CUDA tier (8 GB VRAM, 13 GB RAM): what it serves — measurement (2940-tey7)

Requested by the coordinator (macuahuitl) on 2026-12-17: lenovinha is the fleet's only 8 GB
discrete-CUDA host. Raw output, the driver and the prompt script are in
`plan/evidence/2940-tey7-linux-cuda-small-2026-12-17/`.

## Setup

- **Host:** lenovinha, RTX 3070 Laptop (8 GB, driver 620.85.02, CUDA 13.5), 16 threads, 13.5 GB RAM, 8 GB swap.
- **Server:** Lemonade 2026.50.5 in the inference container, llama.cpp **cuda** b12973. This needs
  2933-f9n7 (#2524): before it this host served everything with the vulkan build, and the GPU sat idle.
- **Load:** one model at a time through `/api/v1/load`, `-b 2048 -ub 512 -fa on -ctk q8_0 -ctv q8_0 --parallel 1`.
- **Tasks:** `scripts/lua/bench-small-models.lua` unchanged (edit, test, diff, toolcall, grounded),
  3 runs, temperature 0, `BENCH_OUTPUT_CAP=4096`. A capped row hit the cap while thinking and is not scored.
- **Latency:** a TTFT probe (script not kept: no Python in the tree; logs kept), 10 prompts of ~2k tokens (p50/p90 of the server's prompt_ms, prompt cache off),
  then 2 prompts of ~21k tokens.
- **Memory:** `nvidia-smi` memory.used and the server process's RSS.

## Results

| model | ctx | layers | bench | toolcall | decode tok/s | TTFT p90, 2k | TTFT, 21k | GPU |
|---|---|---|---|---|---|---|---|---|
| Qwen3-4B-Instruct-2507 Q4_K_M | 32768 | auto | 4/5 (edit 1/3) | 3/3 | 110 | 0.51 s | 9.1 s | 5.8 GB |
| Qwen3.5-4B-MTP UD-Q4_K_XL | 32768 | auto | 4/4, 1 capped | 3/3 | 175-195 | 0.64 s | 7.2 s | 5.5 GB |
| **Qwen3.5-4B-MTP** | **131072** | **-ngl 99** | **4/4, 1 capped** | **3/3** | **174-196** | **0.64 s** | **7.2 s** | **6.8 GB** |
| Qwen3.5-4B-MTP | 131072 | auto | 3/3, 2 capped | 3/3 | 71-84 | 1.12 s | 11.9 s | 6.7 GB + RAM |
| Qwen3.5-4B-MTP | 262144 | auto | 2/2, 3 capped | 3/3 | 34-40 | 1.99 s | 20.9 s | 6.6 GB + 6.8 GB RAM |
| Qwen3.5-4B-MTP | 262144 | -ngl 99 | does not load | | | | | |
| Qwen3.5-9B UD-Q4_K_XL | 32768 | auto | 4/4, 1 capped | 3/3 | 19 | 1.79 s | 18.5 s | 6.7 GB |
| Qwen3.5-9B | 32768 | -ngl 99 | 4/5 (edit 0/3) | 3/3 | 60-64 | 1.29 s | 10.4-12.8 s | 6.2 GB |
| Qwen3.5-9B | 65536 | -ngl 99 | 4/5 (edit 0/3) | 3/3 | 60-62 | 0.98 s | 10.4 s | 6.9 GB |
| Qwen3.5-9B | 131072 | -ngl 99 | does not load | | | | | |
| Qwen3-14B Q4_0 (spills) | 32768 | auto | 4/5 (edit 0/3) | 3/3 | 8.4 | 3.66 s | 46.7 s | 6.8 GB + 3.2 GB RAM |

The -ngl 99 runs also pass `--no-mmproj-offload`, so the vision projector stays in RAM.

**Beside the embedder** (Qwen3-Embedding-0.6B Q8_0, ctx 8192, loaded after the coder):

| coder | embedder | both resident | GPU | embed p50 / p90 |
|---|---|---|---|---|
| 4B-MTP @131072, -ngl 99 | -ngl 0 (RAM) | yes | 7.0 GB | 38 / 47 ms |
| 4B-MTP @131072, -ngl 99 | -ngl 99 | no: OOM, lemond evicts the coder | 1.9 GB | 8 / 9 ms |
| 4B-MTP @163840, -ngl 99 | -ngl 0 (RAM) | no: OOM, lemond evicts the coder | 0.4 GB | 34 / 38 ms |

## Findings

1. **Pin the layers.** Left to llama.cpp's automatic fit, layers move to RAM without warning, even
   when the model fits: the 9B ran at 19 tok/s instead of 61, and 4B-MTP at 128k ran at 71 instead
   of 175. With `-ngl 99`, a context that does not fit fails to load, so the failure is visible.
2. **Qwen3.5-4B-MTP holds 128k context on 8 GB with no loss:** the same tok/s, TTFT and bench as at
   32k. It passes edit, test, diff and toolcall 3/3; grounded runs past the 4096 cap while thinking.
   It is the best measured model on this tier: about 1.6x the 4B-Instruct's decode speed, and it
   passes the edit task that the 4B-Instruct and the 9B fail.
3. **The 9B is not worth its cost here:** about a third of the 4B-MTP's speed, a 64k context
   ceiling (against 128k), and edit 0/3.
4. **Spilling into RAM works but is slow:** the 14B, partly in RAM, decodes at 8 tok/s and takes
   47 s to first token on 21k tokens. Not usable for an agent loop with 13 GB of RAM.
5. **"Small models to RAM" holds for the embedder on this tier:** 47 ms p90 in RAM, under the 100 ms
   SLO in the 2918-exrb design, and it is what lets 128k context fit beside it. A separate 4B router
   is not needed: the 4B-MTP serves every role.
6. **A failed load evicts everything.** lemond answers a CUDA OOM with "evicting all models and
   retrying", so one oversized load empties the server (memo's 2935-w5e4 addresses this).
7. **`--parallel 4 --kv-unified` at ctx 65536** (linux-cuda's 4B args) measured about 25 tok/s on
   one stream, against 110 with `--parallel 1`. Measured once and not like for like; it needs a
   controlled run before linux-cuda's args are reused on small cards.

## Limits

- **One host, one session.** No thermal or power-limit control: the laptop drew about 112 W at
  1.9 GHz under load.
- **Swap was in use from other work**, once up to 4 GB during a 9B run.
- **Every request had one stream.** Agents in parallel would share one 128k pool, which is not measured.
- **The ~21k-token prompts are synthetic** (random words), not OpenCode's first turn.
