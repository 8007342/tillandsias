# Proposal — hybrid-cloud-frontier-local-experts

- **Direction:** operator, 2026-12-07. Two lanes in parallel:
  - GPU lane (doris, memo): local Qwen4 + Local Experts. Under way on
    `work/2657-393q` (c4fdb61c3). Not changed here except where noted.
  - Hybrid lane (yoga = Linux Silverblue, CPU-only, low-end; yolanda =
    Windows/WSL2): cloud frontier models + Local Experts. This change.
- **Related:** 2657-2i7f (c4fdb61c3), 2557-qemb, 2574-lmrc, 2575-lmxd,
  2551-rclc, 967-xq5e, 712-r5x8, 1813-54df.

## Why

Local Experts are the grounding layer: embeddings over cheatsheets, the
project checkout and specs, plus small-model synthesis with citations. Cloud
frontier models do the heavy reasoning. On hosts without a GPU the experts are
the only local inference worth running. Today a cloud agent in a forge cannot
use them reliably:

1. `spec_answer` in the forge-plan MCP refuses with "no embedding endpoint".
   `TILLANDSIAS_EMBED_ENDPOINT` is missing from the MCP's environment.
   forge-plan.sh's environment hook is a no-op in the forge runtime, and the
   launch-time probe in lib-common.sh is exported once. The spec-index
   re-probe (lib-common.sh ~L1880) runs in a background subshell that no
   harness inherits.
2. The only way to reach the experts is a synthesised answer. On a CPU-only
   host that answer is the slow part, and a frontier model would rather read
   the cited chunks and reason itself.
3. Nothing tells a cloud agent when to ask the experts. The guidance in
   startup-context-addendum.md describes the plan expert and is aimed at
   Tillandsias work, not at any project.
4. The router on 13306 serves only Lemonade chat models. A harness that
   speaks OpenAI but not MCP cannot reach the experts.
5. OpenCode's first turn measured 25k chars of messages and 95k chars of tool
   schemas. About 70k of those are host-browser tools. On a low-end host that
   prompt alone fills the context of every local model.
6. The 0.62 refusal floor was calibrated on nomic. It is applied unchanged to
   Qwen3-Embedding indexes.
7. No role profile fits a CPU-only host. The `linux` profile preloads a 4B
   router that a low-end CPU host cannot keep resident alongside the embedder.

## What changes

1. **A retrieval-only expert mode.** It returns cited chunks with no
   synthesis. It becomes the default for cloud harnesses and is exposed as
   `experts_retrieve` (MCP), `tellme howto --sources`, and the
   `tillandsias-experts/retrieve` model id.
2. **The forge-plan MCP resolves the embed endpoint lazily, on every call.**
   It uses `lib-embed-endpoint.sh` from the image: probe, don't assume.
3. **A lean expert surface.** Three expert tools carry descriptions that say
   when to use them. Host-browser is off by default in the local-model and
   router lanes (mcp-on-demand).
4. **One AGENTS.md block, "Local Experts".** Forge launch injects it for every
   harness and every project.
5. **The router (13306) passes `tillandsias-experts/*` through** to
   expert-serve (11436). inference:13305 stays untouched and transparent.
6. **A `linux-cpu` role profile** and a CPU embedder sizing rule.
7. **A refusal floor per embedder**, keyed by the index's `.model` marker.

## Out of scope

- Cloud credentials in forges, `HF_TOKEN` in forges, and `/load` `/pull`
  `/unload` `/delete` through the relay. All stay forbidden.
- Delegating inference to a peer host. Deferred (design D6, open question 1).
- The GPU lane's model choices (`linux-cuda`).
