# Router agreement on yoga, 2026-12-17 (order 2941-pm9q)

Read against READING-RULE.md, committed before any measurement (0db5d236e).
Inference image from work/2936-rsgq, Lemonade 2026.50.5, the NPU flags from
2932-v7kd. One run per model at temperature 0, with the router's own classify()
messages and knobs (`classify.sh`). The latency is curl's time for the whole
8-token call, not first-token time.

| model | device | same label as the reference | matches the intended label | call p50 | call p90 | verdict |
|---|---|---|---|---|---|---|
| Qwen3-4B-Instruct-2507-GGUF (reference) | GPU, Vulkan | 36/36 | 30/36 | 0.29 s | 0.37 s | reference |
| qwen3.5-2b-FLM | NPU | 26/36 | 30/36 | 0.61 s | 0.64 s | **FAILS** (needs 33) |
| qwen3-it-4b-FLM | NPU | 35/36 | 29/36 | 1.16 s | 1.20 s | passes |

## What this means

- qwen3.5-2b, the default candidate for answering Local Experts questions, should
  not replace the router's classifier. It leans to FAST: 16 of 36 labels against the
  reference's 8. It sent x04 (a slow-app diagnosis) to FAST, and x05 and x07 to CODE.
  Sending COMPLEX work to a small local model is the costly direction.
- qwen3-it-4b on the NPU agrees with the current judge (it differs only on "Say
  hello.", which it calls COMPLEX). But each call takes about 1.2 s, against 0.37 s
  for the same-family 4B on the 840M GPU. It is likely the same model in another
  build; that was not checked.
- So on this host the classifier stays on the GPU, and the NPU is the place for
  answer synthesis, where the experts bench found qwen3.5-2b accurate and willing to
  decline. The placement row decides.
- "Intended" labels are mine. The reference and qwen3.5-2b both miss 6 of them,
  but different ones, so neither is more right by this set.

Limits: 36 prompts by one author, one run, one host. Tool-call validity was not
measured here.
