---
title: Lemonade Role Model Benchmark (doris-windows, 2026-12-01)
tags: [inference, lemonade, benchmark, npu, router, embeddings, model-choice]
languages: []
since: "2026-12-01"
last_verified: "2026-12-01"
sources:
  - https://lemonade-server.ai/docs/
  - https://github.com/lemonade-sdk/lemonade
  - https://github.com/FastFlowLM/FastFlowLM
authority: medium
status: current
tier: pull-on-demand
pull_recipe: see-section-pull-on-demand
summary_generated_by: hand-curated
bundled_into_image: false
committed_for_project: true
---

# Lemonade Role Model Benchmark (doris-windows, 2026-12-01)

@trace order:2553-lxbn, spec:inference-policy-router (FORGE-ROUTER-2, req 4b8d0f6e)

**Version baseline**: Lemonade Server on the doris-windows host (AMD Ryzen AI, NPU + iGPU), models already downloaded; nothing was pulled for the run.
**Use when**: choosing or changing the default model for a router role (classifier, FAST, CODE, THINK, vision) or for embeddings; `images/default/opencode-router.mjs` and `images/default/lib-embed-endpoint.sh` cite this sheet.

Provenance: the numbers are a LOCAL MEASUREMENT on one host (derived, not upstream
claims). The sources above document the servers and recipes; they do not vouch
for these figures. Re-run before trusting them on another host.

## Provenance

- **Local measurement:** benchmark run by doris-windows on 2026-12-01 (AMD Ryzen AI 9 HX 370, Radeon 890M gfx1150, XDNA2 NPU, 64 GB, Windows 11, Lemonade 2026.48.3) through the Lemonade OpenAI-compatible API; raw results.jsonl kept host-side, numbers transcribed in Results above.
- <https://lemonade-server.ai/docs/> — Lemonade server API, `/models` fields and recipes.
- <https://github.com/lemonade-sdk/lemonade> — Lemonade source; llamacpp, ryzenai-llm and flm recipes.
- <https://github.com/FastFlowLM/FastFlowLM> — FastFlowLM, the NPU runtime behind the `flm` recipe.
- **Last updated:** 2026-12-01

## Method

- ~300-token prompt, `max_tokens` 200, 1 warm-up then 3 runs, streamed through Lemonade's OpenAI-compatible `/chat/completions`.
- TTFT is measured on a repeated prompt, so Lemonade's prompt caching may lower it.
- `cls_acc`: share of 10 labelled turns the model classified correctly as FAST/CODE/COMPLEX; `cls_total_s`: wall time for those 10.
- Embeddings: 64 docs, throughput and vector size.
- Device by recipe/suffix: `-GGUF` = llama.cpp Vulkan (iGPU); `-FLM` = NPU via FastFlowLM; `-NPU` / `-Hybrid` = ryzenai-llm (NPU / NPU+iGPU).

## Results (mean of 3 runs)

| Model | Device | Load s | TTFT s | tok/s | cls acc | cls 10 turns s |
|---|---|---|---|---|---|---|
| Qwen3-4B-Instruct-2507-GGUF | Vulkan iGPU | 5.2 | 0.074 | 24.5 | 0.8 | 3.77 |
| Qwen3.5-4B-MTP-GGUF | Vulkan iGPU | 6.4 | 0.122 | 31.4 | 0.0 | 8.38 |
| gpt-oss-20b-mxfp4-GGUF | Vulkan iGPU | 9.1 | 0.197 | 22.6 | 1.0 | 24.47 |
| Qwen3-14B-GGUF | Vulkan iGPU | 9.0 | 0.422 | 7.7 | 0.6 | 276.89 |
| gemma4-it-e4b-FLM | NPU (FastFlowLM) | 13.8 | 0.61 | 12.2 | 0.9 | 8.16 |
| qwen3.5-9b-FLM | NPU (FastFlowLM) | 30.4 | 1.799 | 8.4 | 1.0 | 18.28 |
| qwen3.6-moe-35b-a3b-FLM | NPU (FastFlowLM) | 34.1 | 5.606 | 17.0 | 1.0 | 35.2 |
| Qwen2.5-Coder-7B-Instruct-NPU | NPU (ryzenai-llm) | 13.5 | 1.284 | 4.0 | 0.8 | 7.74 |
| gpt-oss-20b-NPU | NPU (ryzenai-llm) | 16.4 | 1.286 | 4.3 | 0.9 | 208.09 |
| Qwen3-14B-Hybrid | NPU+iGPU (ryzenai-llm) | 16.8 | 2.998 | 2.4 | 0.0 | 0.56 |

| Embedding model | Load s | docs/s | dims |
|---|---|---|---|
| nomic-embed-text-v1-GGUF | 1.7 | 36.3 | 768 |

## Role picks (largest before the speed knee)

| Role | Default | Why (knee) | Override |
|---|---|---|---|
| Router classifier | Qwen3-4B-Instruct-2507-GGUF | only fast non-reasoning model: 0.07 s TTFT, 10 turns in 3.8 s; reasoning models spend the token budget thinking (cls_acc 0.0 for MTP) | `OPENCODE_ROUTER_MODEL_ROUTER` |
| FAST | Qwen3.5-4B-MTP-GGUF | fastest decode, 31.4 tok/s | `OPENCODE_ROUTER_MODEL_FAST` |
| CODE, THINK | gpt-oss-20b-mxfp4-GGUF | 20B at 22.6 tok/s, 0.2 s TTFT; Qwen3-14B drops to 7.7 tok/s; the 35B FLM MoE is bigger but 5.6 s TTFT | `OPENCODE_ROUTER_MODEL_CODE`, `OPENCODE_ROUTER_MODEL_THINK` |
| Vision | gemma4-it-e4b-FLM | NPU, 12.2 tok/s, 0.6 s TTFT; qwen3.5-9b-FLM is larger but 8.4 tok/s. **Ranked on text speed only — no image prompt was run.** | `OPENCODE_ROUTER_MODEL_VISION` |
| Local Experts chat | Qwen3-4B-Instruct-2507-GGUF | same knee as the classifier | `TILLANDSIAS_INFERENCE_MODEL` |
| Embeddings | nomic-embed-text-v1-GGUF | the only embedding model downloaded; 36 docs/s | `TILLANDSIAS_EMBED_MODEL` |

A default is used only when Lemonade lists it as downloaded; otherwise the
router's capability scoring picks, as before.

## Pitfalls

- NPU ryzenai-llm models (`-NPU`, `-Hybrid`) ran at 2-4 tok/s and lost to Vulkan GGUF in every role, so the router no longer prefers an NPU judge.
- Reasoning models make poor classifiers: with an 8-token budget they emit thinking, not a label.
- Load times (5-34 s) are paid once per model swap; serialising requests in the router keeps swaps from overlapping.

## Pull on Demand

### Source

Compact anchor sheet. The measurements are project-local; pull the upstream
references when adding a backend or a model family, not to read the numbers.

- **Upstream URL(s):**
  - `https://lemonade-server.ai/docs/`
  - `https://github.com/lemonade-sdk/lemonade`
  - `https://github.com/FastFlowLM/FastFlowLM`
- **Archive type:** single-page references
- **Expected size:** `<1 MB`
- **Cache target:** `~/.cache/tillandsias/cheatsheets-pulled/$PROJECT/runtime/lemonade-role-model-benchmark`
- **License:** reference-docs
- **License URL:** `https://opensource.org/license/mit`

### Materialize recipe (agent runs this)

```bash
set -euo pipefail
TARGET="$HOME/.cache/tillandsias/cheatsheets-pulled/$PROJECT/runtime/lemonade-role-model-benchmark"
mkdir -p "$TARGET"
cp cheatsheets/runtime/lemonade-role-model-benchmark.md "$TARGET/index.md"
```

### Generation guidelines (after pull)

1. Re-measure on the target host before changing a default; NPU and iGPU speeds differ by silicon and driver.
2. Use a non-reasoning model for the classifier; check `cls_acc`, not only tok/s.
3. Send an image prompt before trusting a vision default (this run did not).
