# Small resident models off the GPU, placed by measurement — design and slice 1 measurement (2918-exrb)

Operator direction (2026-12-16, via coordinator macuahuitl): system RAM is plentiful and
cheap, and VRAM is scarce. Small resident models, meaning the 4B router/classifier and the
embedder, should run on the NPU or CPU out of system RAM. That leaves VRAM for the agent
model and its context. Placement and load/unload decisions are driven by measurements and
OpenTelemetry signals, not by guesswork.

## (a) Measurement, 2026-12-17, doris (Windows 11, Ryzen AI with Radeon 890M iGPU and XDNA NPU, Lemonade 2026.50.10)

- **Method:** `scripts/lua/measure-small-model-placement.lua` (a port of the Python script that produced these numbers; a 3-repeat rerun of the port matched them. The port times each request with curl's own time_total, so its embedder latencies read about 10 ms lower than the Python client's).
  Raw results are in `placement.json` in the same folder.
- **Prompts:** the experts-probe-v1 prompt set, from
  `crates/tillandsias-core/src/experts_probe.rs`, run 20 times, so 80 requests per row.
  Each config was loaded alone, after unloading everything else.
- **Agreement rules:** these follow `experts_probe`:
  - chat: the first 16 greedy tokens must match the CPU's exactly, at temperature 0;
  - embeddings: cosine at least 0.99 against the CPU's vector.
- **Latency:** per request wall time, including a 16-token completion for chat.

| class | model | device (backend) | load s | p50 s | p90 s | agrees with CPU |
|---|---|---|---|---|---|---|
| classifier | Qwen3-4B-Instruct-2507 Q4_K_M | CPU (llama.cpp cpu) | 4.99 | 0.629 | 0.658 | reference, self-stable |
| classifier | Qwen3-4B-Instruct-2507 Q4_K_M | iGPU (llama.cpp vulkan) | 4.81 | 0.618 | 0.660 | yes |
| classifier | Qwen3-4B-Instruct-2507-NPU (amd int4, rai 1.9.0) | NPU (ryzenai-llm) | 9.59 | 1.533 | 1.577 | **no** (self-stable) |
| embedder | Qwen3-Embedding-0.6B | CPU (llama.cpp cpu) | 1.95 | 0.0433 | 0.0575 | reference |
| embedder | Qwen3-Embedding-0.6B | iGPU (llama.cpp vulkan) | 2.58 | 0.0364 | 0.0522 | yes (min cosine 0.999577) |

Checked:
- The CPU row really ran on the CPU. Lemonade's health reported
  `device: cpu, llamacpp_backend: cpu` for that load.

Findings on this host:

1. **Classifier on the CPU.** The CPU serves the 4B classifier as fast as the iGPU
   (p90 0.658 s vs 0.660 s) and agrees exactly. It uses no VRAM and takes about 2.5 GB
   of system RAM.
2. **Classifier on the NPU.** The NPU build is 2.4x slower at p90 and fails agreement.
   Every answer starts with a newline and is worded differently ("One, two, three…" vs
   "1, 2, 3…"). It is a different quantisation and runtime, so it is not the same model
   for the probe. Under the probe rule, the NPU is refused for this model, and the CPU
   serves.
3. **Embedder on the CPU.** p90 is 58 ms against 52 ms on the iGPU, exact agreement.
4. **No permissive NPU embedder exists in the Lemonade catalog.** The only one is
   `embed-gemma-300m-FLM`, which is under the Gemma terms. It is not on the permissive
   list (`PERMISSIVE_LICENCES`), so it was not pulled.
5. **Pull record.** One model was pulled under the permissive auto-download approval
   (2825-pfzq): `Qwen3-4B-Instruct-2507-NPU`. Its source is HF
   `amd/Qwen3-4B-Instruct-2507_rai_1.9.0_npu`, sha
   `eb94420b016d35c74f4db1875db5eb986d9037fc`, licence apache-2.0, not gated.
   It is not added to `images/models/lemonade-catalog.tsv`, because it failed agreement.

**Limits:**
- One host and one run.
- On this APU, "VRAM" is a carve-out of the same system RAM. A discrete-GPU host saves
  real VRAM, and its CPU/GPU ratio will differ, so it must be measured there.
- The NPU's own preferred models (the FLM builds) were not compared, because the probe
  needs the same model on both devices.

## (b) Placement rule in the role map

The rule: a small resident model goes to the device that uses the **least GPU memory**
and meets two conditions:

1. its measured p90 is at or below the class's latency SLO;
2. it passed the agreement probe for that model.

Devices are preferred in the order NPU, then CPU, then iGPU, then GPU. Only the GPU-class
devices cost VRAM.

- **SLOs per class**, proposed:
  - classifier p90 ≤ 1.0 s per routing decision, with a 16-token answer;
  - embedder p90 ≤ 100 ms per query.
  Both are operator-tunable. With them, this host places both models on the CPU.
- **Where results live:** in the existing probe record (`experts-probe.json`,
  `MeasuredSpeed`). No new store is needed.
  - The record gains a `p90_ms` per (device, model).
  - The rule is an extension of `AgreementProbe::speed_admits`: admit when
    `p90_ms <= slo(class)`.
- **No hand pins.** A role-map row cites the probe record, never a typed device.
- **No measurement yet:** a model that hasn't been measured stays where
  `UnprobedDefault` puts it today.

## (c) Unload/reload driven by gen_ai.* usage (design; wiring waits for #2472)

This builds on memo's #2472 (2891-v9mr). It adds `router.decision` events with an
OpenTelemetry mapping (`OTEL_MAP` in `images/default/opencode-router.mjs`):

- `gen_ai.request.model` and `tillandsias.model.version`;
- `gen_ai.usage.input_tokens` and `output_tokens`;
- `ts_ms`, `queue_wait`, `ttft`, `total` and `warm`.

From those, per model over a sliding window:

- **idle_s:** now minus the last `ts_ms` for the model.
- **queue p90:** the p90 of `queue_wait` for the model.
- **cold-start cost:** the measured `load_s` from (a). It is in the probe record next to
  `p90_ms`.

Rules:

1. **Unload** a model when:
   - idle_s is greater than k × load_s, with k = 20 as the start value, so a model that
     reloads in 5 s is unloaded after 100 s idle;
   - and another load needs its memory.
   A small resident model on the CPU never forces an unload of the agent model. RAM is
   cheap, so CPU-resident small models stay loaded unless the RAM budget is exceeded.
2. **Reload or pre-warm** a model when its requests arrive with `warm=false` and the
   queue p90 is above its SLO. Repeated cold starts mean it was unloaded too eagerly, so
   k doubles for that model, up to a cap.
3. **Every action is logged** as an event that cites the numbers that triggered it.
   Nothing unloads on a timer alone.

The provenance join key (2886-qv5i, the commit sha) ties a commit's landing outcome to
the decisions and placements that served it. Placement changes can then be judged on
accuracy as well as latency.

## Slices

1. This PR: the design, the (a) measurement with its evidence, and this row.
2. Code for (b): `p90_ms` and `load_s` in the probe record, the `speed_admits` SLO rule,
   and a red-first fixture.
3. Code for (c): after #2472 lands.
4. A measurement on a discrete-GPU host, where VRAM is actually separate.
