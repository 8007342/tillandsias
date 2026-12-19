---
title: Lemonade host config and backends (doris-windows)
tags: [inference, lemonade, backends, llamacpp, flm, npu, config, staleness]
languages: []
since: "2026-12-07"
last_verified: "2026-12-07"
# Staleness (operator rule 2026-12-07): a new, fast-moving component is
# re-verified weekly; after it holds stable for a month it moves to monthly,
# then quarterly. Past refresh_after, treat every row below as unverified.
stability: new
refresh_cadence: weekly
refresh_after: "2026-12-14"
sources:
  - "local: lemonade.exe --version, backends, config on doris, 2026-12-07T22:10Z"
  - https://github.com/lemonade-sdk/lemonade/releases/latest
  - https://github.com/ggml-org/llama.cpp/releases/tag/b12973
  - https://github.com/FastFlowLM/FastFlowLM/releases/latest
  - https://lemonade-server.ai/docs/
authority: high
status: current
tier: pull-on-demand
summary_generated_by: hand-curated
bundled_into_image: false
committed_for_project: true
---

# Lemonade host config and backends (doris-windows)

Every row comes from a command run on this host or from an upstream release page on 2026-12-07. None comes from training data.

## Versions: installed vs upstream latest (checked 2026-12-07)

| Component | Installed (`lemonade backends`) | Upstream latest (GitHub releases API) | Note |
|---|---|---|---|
| Lemonade Server | 2026.50.7 (winget AMD.LemonadeServer, upgraded 2026-12-07) | v2026.50.7 (2026-12-06) | Current. Adds Qwen4 on llama.cpp. 2026.50.7 still pins the backend versions below and offers no backend update |
| llamacpp cpu/rocm/vulkan | b12973 (2026-12-03) | b13056 | Lemonade picks the llama.cpp build; don't override it by hand |
| flm (npu) | v1.0.14 | v1.0.15 (2026-12-07) | Lemonade 2026.50.7 pins v1.0.14; wait for Lemonade to adopt v1.0.15 |
| ryzenai-llm (npu) | v1.9.0 | — | |
| whispercpp | v1.8.4 | v1.9.6 (2026-11-23) | |
| sd-cpp | master-1106/1117 | master-1204 | |

To upgrade, run `winget upgrade --id AMD.LemonadeServer --exact --silent` (no agreement prompt on 2026-12-07). Lemonade brings its own tested backend builds. Changing the default backend or a setting needs the operator's OK.

## Server config that matters (`lemonade config`, 2026-12-07)

| Key | Value | Consequence |
|---|---|---|
| ctx_size | 32768 (set 2026-12-07 with the operator's OK; was 65536) | The default when a load names no ctx. A request-triggered auto-load was seen at `--ctx-size 0` (the model's full window), which evicted the role set and preceded two llama-server aborts (0xc0000409). The relay's chat guard (#2079) now loads only role models, with the profile's ctx |
| auto_evict / threshold | true / 0.9 | Any large load can evict the role set |
| max_loaded_models | -1 | No count cap; memory is the only bound |
| llamacpp.backend | auto | |
| llamacpp.prefer_system | true | |
| port / host | 13305 / localhost | The relay's upstream |
| global_timeout | 600 | |

## Refresh recipe

`lemonade --version`, `lemonade backends`, `lemonade config`, and
`gh api repos/<owner>/<repo>/releases/latest` for each source above.
Update the tables, set `last_verified`, and set `refresh_after`: +7 days while `stability: new`, +30 when `stable`, +90 when `proven`.
