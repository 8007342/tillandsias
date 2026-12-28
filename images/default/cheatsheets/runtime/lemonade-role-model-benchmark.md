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

@trace order:2553-lxbn, order:2557-qemb, spec:inference-policy-router (FORGE-ROUTER-2, req 4b8d0f6e)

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

### Embedding retrieval quality (order 2557-qemb)

Retrieval over the project's own corpus, not throughput alone. Two hosts agree.

Provenance: local measurement, doris-windows (Radeon 890M, Lemonade, Vulkan), 2026-12-01 — 749 requirement chunks, 300 heading queries.
Provenance: local measurement, memo (Radeon 780M gfx1103, Lemonade, Vulkan), 2026-12-01 — 9,300 chunks including 4,000 distractors, 745 queries plus 3 spec-rung1 ground-truth cases.

| Host | Model | R@5 | R@10 | MRR | docs/s | Notes |
|---|---|---|---|---|---|---|
| doris | Qwen3-Embedding-0.6B-GGUF | .903 | .930 | .806 | 12.9 | 52 ms/query |
| doris | Qwen3-Embedding-4B-GGUF | .953 | — | .841 | 2.2 | |
| doris | nomic-embed-text-v1-GGUF | .850 | — | .731 | — | previous default |
| memo | Qwen3-Embedding-0.6B-GGUF | .892 | .928 | .766 | 18.4 | 3/3 ground truth |
| memo | Qwen3-Embedding-4B-GGUF | — | +.004–.012 | — | — | 5x slower than 0.6B |
| memo | nomic-embed-text-v1-GGUF | .849 | — | — | — | 2/3 ground truth on GPU |

- Default: **Qwen3-Embedding-0.6B-GGUF** (the knee: 4B buys +.05 R@5 on the small corpus and almost nothing on the large one, at 5-6x the cost). Quality override: `TILLANDSIAS_EMBED_MODEL=Qwen3-Embedding-4B-GGUF`.
- Vectors are 1024-d (nomic: 768). An index is keyed by its `.model` marker: a nomic index is rebuilt, never queried with a Qwen embedder.
- Queries carry `Instruct: Given a question about this project, retrieve the relevant spec, code or documentation passage
Query: `; documents carry no prefix. nomic keeps `search_query:` / `search_document:`.
- The host does this, never the forge (FORGE-ROUTER-8, order 2799-px3k): on Linux the tray pre-loads the profile's EMBED model by default with these args (`lemonade_role_preload.rs`, through the residency book, never evicting the main lane); the forge's `lemonade_embed_prepare` only picks a downloaded model (4B, then nomic v1, then any embeddings model, never downloading) and checks `/health`, noting `host-preload-pending` when it is not loaded yet. On Windows the tray pre-loads it host-side too (ruling (b), 2026-12-02); the relay still denies `/load`, and a failed preload withholds the embedding models so the forge runs without retrieval rather than hitting a 500. Load the embedding model with ctx_size 8192 and llamacpp_args `--parallel 1 -b 2048 -ub 2048`: the longest text a producer sends is 5455 tokens (6000 characters at most), a longer input than the context is refused with HTTP 400, and at the model maximum (32768) it held 4950 MB instead of 2099 MB on a 15 GB host, where the NPU chat model beside it then could not start (0xc01e0200). The default n_ubatch 512 returns HTTP 500 on long chunks. Example body for `POST /api/v1/load`: `{"model_name":"Qwen3-Embedding-0.6B-GGUF","ctx_size":8192,"llamacpp_args":"--parallel 1 -b 2048 -ub 2048"}`.
- Refusal floor for Qwen3-Embedding-0.6B: **0.55, provisional** (coverage and per-hit, `spec::EMBEDDER_FLOORS`, order 2693-masq; chosen on the scored n=52 set, needs a held-out set; 0.48 from n=16 accepted 8/26 off-topic near misses at n=52, 0.55 keeps 23/26 on and refuses 25/26 off). With the instruction, on-topic best 0.46-0.78 and off-topic best 0.29-0.40 on memo's CPU run; doris's live off-topic hit was 0.46 and her lowest on-topic top-1 0.505. Without the instruction off-topic rose to 0.47, so keep it. Data: `openspec/groundtruth/local-experts/floor-calibration-qwen3-embedding.jsonl`.
  Provenance: local measurement, memo (CPU only, Qwen3-Embedding-0.6B-Q8_0, llama.cpp), 2026-12-10 — qr-project-docs corpus, 8 on-topic and 8 off-topic questions.
- A reranker (bge-reranker-v2-m3) did not help (R@1 .730 -> .713 on memo). Do not add one.
- Linux: the inference image's lemond (order 2555-xx2m) serves the same default whenever `TILLANDSIAS_LEMONADE_URL` is set; without it Linux keeps ollama `nomic-embed-text`. The memo numbers above are summarised from `cheatsheets/runtime/lemonade-linux-igpu-benchmark.md` (memo's sheet, the full Linux/gfx1103 record); read that sheet for detail rather than this summary.

## Role picks (largest before the speed knee)

| Role | Default | Why (knee) | Override |
|---|---|---|---|
| Router classifier | Qwen3-4B-Instruct-2507-GGUF | only fast non-reasoning model: 0.07 s TTFT, 10 turns in 3.8 s; reasoning models spend the token budget thinking (cls_acc 0.0 for MTP) | `OPENCODE_ROUTER_MODEL_ROUTER` |
| FAST | Qwen3.5-4B-MTP-GGUF | fastest decode, 31.4 tok/s | `OPENCODE_ROUTER_MODEL_FAST` |
| CODE, THINK | gpt-oss-20b-mxfp4-GGUF | 20B at 22.6 tok/s, 0.2 s TTFT; Qwen3-14B drops to 7.7 tok/s; the 35B FLM MoE is bigger but 5.6 s TTFT | `OPENCODE_ROUTER_MODEL_CODE`, `OPENCODE_ROUTER_MODEL_THINK` |
| Vision | gemma4-it-e4b-FLM | NPU, 12.2 tok/s, 0.6 s TTFT; qwen3.5-9b-FLM is larger but 8.4 tok/s. **Ranked on text speed only — no image prompt was run.** | `OPENCODE_ROUTER_MODEL_VISION` |
| Local Experts chat | Qwen3-4B-Instruct-2507-GGUF | same knee as the classifier | `TILLANDSIAS_INFERENCE_MODEL` |
| Embeddings | Qwen3-Embedding-0.6B-GGUF | R@5 .90 vs nomic .85 on two hosts at 13-18 docs/s; 4B is +.05 R@5 at 5-6x slower | `TILLANDSIAS_EMBED_MODEL` (quality: Qwen3-Embedding-4B-GGUF) |

A default is used only when Lemonade lists it as downloaded; otherwise the
router's capability scoring picks, as before.

## Local Models per-host role map (order 2574-lmrc)

The role defaults above apply with no host profile. The Local Models router reads
`images/default/local-models-roles.json` (profiles `windows`, `linux`), where each role is an ordered list:

- **Windows router: gemma4-it-e4b-FLM (NPU).** It is the fastest NPU classifier in Results: 0.61 s TTFT, cls_acc 0.9, 10 turns in 8.16 s (qwen3.5-9b-FLM 18.28 s, qwen3.6-moe-35b-a3b-FLM 35.2 s). Classifying on the NPU uses little power and leaves the iGPU to the coders. Next in the list is Qwen3-4B-Instruct-2507-GGUF (0.074 s TTFT, cls_acc 0.8) for when no FLM model is listed. ryzenai-llm NPU models (2-4 tok/s) are never the router, and neither is gpt-oss, which spends an 8-token budget on reasoning.
- **Heavy roles:** CODE and THINK use Qwen3.6-35B-A3B-MTP-GGUF, then qwen3.6-moe-35b-a3b-FLM (cls_acc 1.0, 17 tok/s, 5.6 s TTFT).
- **Delegators and media:** Qwen3-4B-Instruct-2507-GGUF and Qwen3.5-4B-MTP-GGUF delegate. Media roles go through Lemonade's own routes.
- **Windows preload (~28 GB of 64 GB):** the router, Qwen3-Embedding-0.6B-GGUF, Qwen3-4B-Instruct-2507-GGUF and Qwen3.6-35B-A3B-MTP-GGUF; `max_resident` 5.
- **Linux:** at most 3 resident (embed, router and one coder; memo, iGPU churn). The router is Qwen3-4B-Instruct-2507-GGUF and the coder is unset until measured.
- Checked 2026-12-05 on doris: Lemonade listed no FLM model (only `Llama-3.1-8B-NPU`, ryzenai-llm), so the router used its fallback there.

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
