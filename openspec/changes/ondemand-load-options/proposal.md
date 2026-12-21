# Proposal — ondemand-load-options

<!-- @trace spec:inference-policy-router, order:3020-2es6, order:3019-w9zn, order:3012-zenj -->

## Why

Ruling b (FORGE-ROUTER-6, linux-cuda) saves `ctx_size` and `llamacpp_args`
only for RESIDENT models. Any other downloaded chat model loads on demand
when a request names it, and it gets lemond's global defaults: ctx 32768,
`-b 2048 -ub 2048`, and no `-ngl`. On lenovinha (RTX 3070 Laptop, 8 GB) on
2026-12-20, a direct on-demand load put Qwen3-14B next to Qwen3.5-4B, and
both spilled layers to RAM.

## What changes

At preload, the inference lane saves options for every downloaded chat
model it does not keep resident. It only fills in missing fields, and it
never changes or lowers a value that is already saved. `-ngl 99` is set
only when the model's need plus headroom is known to fit the free VRAM. It
does this once, and adds no timer. The fit rule is one lane function,
`_tll_need_mib`, which the relay guard planned under 3012-zenj will reuse.

Agreed with doris under 3012-zenj on 2026-12-20.
