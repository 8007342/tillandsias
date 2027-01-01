# Proposal — transparent-model-backends

<!-- @trace spec:inference-policy-router, order:2999-w5cj -->

Builds on `2656-qc8s` (Intel NPU signal and the N placement row), `2778-47r5`
(Local Experts' own model pair), `2844-7aax` (the embed model belongs to its
backend), `2810-m76n` (chunk store keys) and `2891-v9mr` (router spans).

## Why

Operator direction, relayed by the coordinator on 2026-12-20: requests route
transparently across model backends. Lemonade models go to Lemonade, OpenVINO
models go to an OpenVINO server, and neither agents nor users need to know that
there is more than one. Embeddings for Local Experts should run on the NPU.

Measured on macuahuitl, 2026-12-20 (read-only):

- Core Ultra 200 Series with an Intel NPU. The host driver works and
  `/dev/accel/accel0` is read-write inside `tillandsias-inference`.
- Lemonade 2026.50.5 lists no OpenVINO recipe on Linux. Its NPU recipes are for
  AMD. So the N placement row can never apply through Lemonade as it is today.
- The embedder is Qwen3-Embedding-4B on the NVIDIA GPU, where it takes memory
  from the chat models.

## What changes

1. **A second backend.** A request goes to the backend that has its model, in
   the router and in the Local Experts endpoint resolution.
2. **An OpenVINO backend.** OpenVINO Model Server in its own enclave container,
   with the NPU device and nothing else it does not need.
3. **The Local Experts embedder moves to it** on a host with an Intel NPU, if it
   retrieves as well as the one it replaces.
4. **The N placement row** takes its signal from that backend.
5. **Spans name the backend.**
6. **A backend may be on another host of the fleet** (order 3006-bqxi). First use: doris serves one model
   to the Lean forge on macuahuitl. design.md, "A backend on another host".

The reranker follows as a separate step: no code calls one today, and OpenVINO
Model Server does not document reranking on an NPU (design.md, "The reranker").

## Non-goals

- No chat model on the Intel NPU. The table allows one later.
- No change to a host without an Intel NPU, or to the AMD NPU (NF) row.
- No new text for agents or users.

## Needs the operator's OK before anything is installed

| What | Version | Licence | Source |
|---|---|---|---|
| OpenVINO Model Server image | `openvino/model_server:2026.5.1`, pinned by digest | Apache-2.0 | Docker Hub, published by Intel |
| Intel NPU user-space driver, in that image | to be read from the pulled image | MIT | github.com/intel/linux-npu-driver |
| Level Zero loader, in that image | to be read from the pulled image | MIT | github.com/oneapi-src/level-zero |
| `OpenVINO/Qwen3-Embedding-0.6B-int8-ov` | pinned by revision | Apache-2.0 | Hugging Face |
| `OpenVINO/bge-reranker-v2-m3-int8-ov` (later step) | pinned by revision | Apache-2.0 | Hugging Face |

The image also carries Ubuntu packages and, possibly, compiler components under
other licences. Its full package list goes into the licence register before the
image is used in a launch.
