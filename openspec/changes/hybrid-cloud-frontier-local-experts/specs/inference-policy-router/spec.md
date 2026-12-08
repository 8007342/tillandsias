## MODIFIED Requirements

### Requirement: FORGE-ROUTER-6 — (addition)
The role map SHALL carry a `linux-cpu` profile, chosen when
`TILLANDSIAS_INFERENCE_TIER` is CPU-only: EMBED Qwen3-Embedding-0.6B-GGUF,
preload [EMBED], max_resident 2, no SYNTH/CODE/THINK ids. The router SHALL
list `tillandsias-experts/{all,spec,code,methodology,cheatsheet,retrieve}`
in `/v1/models` and forward their completions verbatim to expert-serve on
`localhost:11436`, with no load path. The Lemonade endpoint at :13305 SHALL
NOT change.

#### Scenario: OpenAI-only client asks the experts
- **WHEN** a client POSTs `/v1/chat/completions` on 13306 with
  `model: "tillandsias-experts/retrieve"`
- **THEN** the body returned is expert-serve's reply, byte for byte

