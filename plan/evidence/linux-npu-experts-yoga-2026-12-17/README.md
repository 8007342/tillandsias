# Small models answering project questions on yoga, with and without Local Experts

Host: yoga, Ryzen AI 5 340 (XDNA2 NPU), Radeon 840M, 14 GiB RAM, kernel 7.3.8.
NPU engine: FastFlowLM 1.0.16 (release tarball, sha256 checked) in a plain rootless
container. GPU and CPU: llama.cpp b13056 on the host. One run per row, temperature 0.
15 answerable questions plus 3 with no answer. Every model read the same frozen excerpts.

| model | device | right, with excerpts | right, alone | declined | first token p90 | whole answer p90 |
|---|---|---|---|---|---|---|
| qwen3 0.6b | NPU | 12/15 | 1/15 | 0/3 | 0.67 s | 1.53 s |
| qwen3 1.7b | NPU | 12/15 | 1/15 | 2/3 | 1.04 s | 1.81 s |
| qwen3.5 0.8b | NPU | 13/15 | 1/15 | 0/3 | 0.69 s | 0.99 s |
| qwen3.5 2b | NPU | 12/15 | 2/15 | 3/3 | 0.99 s | 1.48 s |
| qwen3-it 4b | NPU | 13/15 | 1/15 | 3/3 | 2.11 s | 2.45 s |
| qwen3 0.6b Q8_0 | GPU | 10/15 | 1/15 | 2/3 | 0.65 s | 0.88 s |
| qwen3 0.6b Q8_0 | CPU | 10/15 | 1/15 | 1/3 | 2.52 s | 2.76 s |
| qwen3 1.7b Q8_0 | GPU | 12/15 | 1/15 | 3/3 | 1.68 s | 1.92 s |
| qwen3 4b Q4_K_M | GPU | 11/15 | 0/15 | 3/3 | 4.28 s | 4.86 s |

Limits:
- 13/15 is the ceiling for a model that only uses its excerpts: q08 and q11 were not in them.
- Small set written by one author; a gap of one or two answers is noise.
- Scoring is by text match. qwen3.5-0.8b's u03 says the contact is "not explicitly named"
  and still scores as not declined.
- "declined" is the with-excerpts run. The NPU and GPU builds are quantised differently.
- Retrieval time, the embedder, tool calling and a chat inside a forge were not measured.

Licence text seen in the FastFlowLM 1.0.16 Linux tarball, recorded for the operator:
LICENSE_BINARY.txt says the NPU kernels and prebuilt engine libraries "are not open
source" and grants permission "to use, copy, and redistribute the Binaries for any
purpose, including commercial use, provided that the Binaries are redistributed
unmodified and this license is included with them". LICENSE_RUNTIME.txt is MIT.
Order 543 stays fetch-only with a sha256 pin; vendoring is the operator's decision.

## Embedder placement while the NPU serves chat (order 2939-fubk)

Inference image built from work/2936-rsgq, with the NPU flags from 2932-v7kd.
Lemonade 2026.50.5 inside it held qwen3.5-2b-FLM on the NPU and
Qwen3-Embedding-0.6B-GGUF on llamacpp:vulkan. Each row is 80 requests
(20 runs x the 4 experts-probe-v1 prompts), timed by curl (`embedder/emb.sh`).
"NPU busy" means `embedder/chatload.sh` kept the NPU answering
experts-sized prompts the whole time (35 and 36 chat requests in 60 s).

| embedder on | NPU | p50 | p90 | max |
|---|---|---|---|---|
| GPU (840M, Vulkan) | idle | 25 ms | 27 ms | 106 ms |
| GPU (840M, Vulkan) | busy | 29 ms | 34 ms | 35 ms |
| CPU | idle | 39 ms | 57 ms | 71 ms |
| CPU | busy | 50 ms | 71 ms | 80 ms |

Every row meets the design's embed p90 <= 100 ms. The GPU is faster and hardly
slows down while the NPU works.
Limits:
- The CPU rows come from per-model options with `-ngl 0`. The image has no `ps`,
  so the running server's arguments were not read back.
- Cosine agreement with the CPU was not computed here.
- One host, one session.
