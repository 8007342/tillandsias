# Design — hybrid-cloud-frontier-local-experts

## Component diagram

```
 HOST (yoga: Silverblue CPU | yolanda: Windows + WSL2)
 ┌──────────────────────────────────────────────────────────────────────────┐
 │ tray ── preloads EMBED (+ optional SYNTH) ──► Lemonade                    │
 │         (POST /api/v1/load host-side only)     linux: images/inference     │
 │                                                  enclave-only :13305       │
 │ cloud door (host-side; holds OpenCode/Claude/   windows: host lemond,      │
 │ Codex auth; forges never see creds)              relay :13305 denies       │
 │                                                  load/unload/pull/delete   │
 └────────▲──────────────────────────────────────────────────▲────────────────┘
          │ cloud model traffic                              │ /api/v1 (embed, chat)
 FORGE    │ (existing door)                                  │ inference:13305 (linux)
 ┌────────┴──────────────────────────────────────────────────┴────────────────┐
 │  Harnesses (cloud reasoning)          Local Experts (grounding)            │
 │  ┌──────────────────────────┐        ┌─────────────────────────────────┐  │
 │  │ OpenCode TUI / Web       │──MCP──►│ forge-plan MCP                  │  │
 │  │  Build/Plan (Zen cloud)  │        │  experts_retrieve  (NEW)        │  │
 │  │  Router Cloud+Local      │        │  spec_answer  (lazy embed EP)   │  │
 │  │  Router LemonadeLocal    │        │  expert_capability              │  │
 │  │  Local Experts tab       │        └──────────────┬──────────────────┘  │
 │  │ Claude Code              │──MCP──►        same binary, same index      │
 │  │ Codex / Copilot / AG     │──MCP──►               │                      │
 │  └───────┬──────────┬───────┘        ┌──────────────▼──────────────────┐  │
 │          │ bash     │ OpenAI HTTP    │ tillandsias-plan expert-serve   │  │
 │          ▼          ▼                │ localhost:11436                 │  │
 │   tellme howto|about  opencode-router│  models: all|spec|code|         │  │
 │   (--sources NEW)     localhost:13306│  methodology|cheatsheet|        │  │
 │          │            /v1/route      │  retrieve (NEW)                 │  │
 │          │            tillandsias-   │  floor per embedder (NEW)       │  │
 │          │            experts/* ─────►                                 │  │
 │          └───────────────────────────►  retrieval: index keyed .model  │  │
 │                                      │  synthesis: SYNTH role or none  │  │
 │                                      └──────────────┬──────────────────┘  │
 │  AGENTS.md "Local Experts" block (NEW) ── read by every harness            │
 │  corpus: forge-expert-corpus.sh (c4fdb61c3) = checkout + cheatsheets       │
 │          + openspec/specs → spec-index layout                              │
 └────────────────────────────────────────────────────────────────────────────┘
```

## D1 — The cloud model synthesises; the expert retrieves

A frontier model is a better synthesiser than any local small model, and on a
CPU host local synthesis is the slowest step. The default answer for cloud
harnesses is therefore **retrieve-only**: the top-k chunks, each with
`path`, `line_start-line_end`, `score`, and the excerpt, plus `freshness` and
`rag_source_commit`, capped at about 6k chars. It uses the same retrieval as
`run_grounded`, R2 still applies, and the refusal floor is unchanged. An
answer below the floor is still the typed `unsupported:` refusal (R3 holds:
answer or typed refusal, no third state). Synthesised answers (`spec_answer`,
the `all|spec|...` models) stay available for the local lanes and for any
agent that wants one.

## D2 — Who reaches the experts, and how

| Harness | tellme | MCP (forge-plan) | AGENTS.md block | Router 13306 |
|---|---|---|---|---|
| OpenCode TUI, Build/Plan on Zen cloud | via bash tool | yes, `experts_retrieve` first | yes | n/a (cloud provider path) |
| OpenCode Router Cloud + LemonadeLocal | via bash | yes | yes | `/v1/route`; may task `lemon-experts` |
| OpenCode Router LemonadeLocal (lemon-*) | via bash | yes, `spec_answer` / `methodology_ask` | yes | `lemon-experts` leaf; `tillandsias-experts/*` passthrough |
| OpenCode Local Experts tab | n/a | n/a | n/a | the tab itself is expert-serve (11436) |
| OpenCode Web | via bash | yes, same config.json | yes | same as TUI |
| Claude Code | via Bash | yes (claude/mcp.json) | yes, CLAUDE.md points to AGENTS.md | n/a |
| Codex | via shell | yes (register-codex-experts) | yes (native AGENTS.md) | optional: `tillandsias-experts/retrieve` as an OpenAI model |
| Copilot / Antigravity | via shell | yes (their mcp configs) | yes | n/a |
| Any OpenAI-only harness | via shell | no | yes | `tillandsias-experts/*` through 13306 |

Every row reaches one binary and one index, so a fix lands everywhere at once.
Cloud agents never get a local chat model through the router. Under
FORGE-ROUTER-3 cloud may call local and local may not call cloud, and that
rule is unchanged.

## D3 — The forge-plan MCP resolves the embed endpoint on every call

`forge-plan.sh`'s `spec_answer` and the new `experts_retrieve` resolve the
endpoint when they are called, not only at server start:

- If `TILLANDSIAS_EMBED_ENDPOINT` is unset, source
  `/usr/local/lib/tillandsias/lib-embed-endpoint.sh` (already installed by
  the Containerfile) and call `resolve_embed_endpoint`. It probes
  `TILLANDSIAS_LEMONADE_URL`: inference:13305 on Linux, localhost:13305 on
  the Windows relay.
- Cache a success for the server's lifetime. Re-probe a failure at most once
  every 30 s, so the background spec-index build is picked up without a
  restart.
- Take the embed model from the index's `.model` marker, never from the
  hardcoded `nomic-embed-text-v1-GGUF` default. This is the existing 768
  rule, enforced in the MCP too.

No second derivation is added (967-xq5e). The MCP calls the one helper.

## D4 — How cloud agents decide when to ask

The AGENTS.md block below goes into every project forge. Forge launch injects
it into `.forge-startup-context.md` and into a generated `AGENTS.md`
include. It never overwrites a project's own AGENTS.md: if the project has
one, the block is appended under a marked fence.

```
## Local Experts (grounding, free, local)

This forge has Local Experts: a search index over THIS project's checkout,
its openspec/specs, and the forge cheatsheets, answered with file:line
citations. They are cheaper and more current than your training data about
this forge and this project. Use them to ground, then reason yourself.

Ask them BEFORE you:
- run a tool, package manager, container or network command you have not
  used in this forge (`tellme howto "<task>"`: the forge has no docker, no
  sudo, egress through a proxy);
- assert what a spec, requirement or convention in this repo says
  (`experts_retrieve` MCP tool, domain=spec);
- search the codebase by keyword for "where is X handled"
  (`experts_retrieve`, domain=code), then open the cited lines.

Do NOT ask them to: write code, plan, or decide. That is your job.
A reply starting `unsupported:` is a typed refusal: the corpus does not cover
it. Say so and proceed on your own reasoning; do not re-ask in other words.
If every expert call refuses, call `expert_capability` once.
```

MCP tool descriptions, ordered so the cheapest tool is listed first:

- **`experts_retrieve`** (new): "LOCAL EXPERTS, retrieval only. Returns up to
  k cited excerpts (path:lines, score) from this project's checkout, its
  specs and the forge cheatsheets. It does not synthesise; you reason over
  the excerpts. Use it before asserting what this repo or forge does, and
  before keyword-grepping. domain: all|spec|code|cheatsheet|methodology.
  Below the coverage floor it returns `unsupported: <reason>`, which means
  'not in the corpus', not an error."
- **`spec_answer`**: keep the current text. Prepend: "Synthesised by a local
  small model. Prefer experts_retrieve if you can reason over excerpts
  yourself."
- **`expert_capability`**: unchanged.

The `tellme` help text gains `--sources`, which prints `experts_retrieve`
output, for agents that only have a shell.

## D5 — Capability detection matrix

| Host class | Embed (retrieval) | Synthesis | Index build | Profile | Endpoint seen by forge |
|---|---|---|---|---|---|
| Linux GPU (doris/memo, `linux-cuda`/`linux`) | Qwen3-Embedding-4B (cuda) / 0.6B (iGPU) | local SYNTH model | local, about 2 min | linux-cuda / linux | inference:13305 |
| **Linux CPU-only (yoga)** | **Qwen3-Embedding-0.6B Q8 on CPU**, `--parallel 1`, ctx 2048 | **none by default**; tier-S on demand | local, background, incremental; reuse a published index with the same `.model` | **linux-cpu (new)** | inference:13305 |
| **Windows/WSL2 (yolanda)** | 0.6B on host Lemonade (NPU/iGPU/CPU), tray-preloaded | host SYNTH role if preloaded, else none | in forge against the relay | windows | localhost:13305 relay |
| macOS | 0.6B on host Lemonade (Metal) | host SYNTH role | in forge against the relay | windows-shaped relay (future `macos`) | localhost:13305 relay |

How detection works: `TILLANDSIAS_INFERENCE_TIER` from the inference
container's tier line (CPU tier-S is always present), plus the existence of
the relay, picks the profile. `experts_probe` (lib-experts-probe.sh) reports
`l1` (embed) and `l2` (synth) separately. A `l2=unset` with `l1=ready` is the
**normal, healthy state** on linux-cpu: retrieval works and synthesis is
declined. Agents see this as `synth=declined:cpu-profile`, not as a fault.

## D6 — Low-end hosts: a CPU embedder, not delegation to a peer. Why.

Choice: **size a CPU embedder on the host itself.** Delegating to a stronger
peer is deferred.

- **It fits.** Qwen3-Embedding-0.6B Q8 is about 0.7 GB resident. A query
  embedding is a few dozen tokens, which takes tens to low hundreds of ms on
  any x86 CPU. Retrieval latency is dominated by the embedding, and the
  cosine search over the index is negligible. With D1 removing synthesis,
  the whole expert path fits a low-end CPU.
- **Only the index build is expensive.** Measured about 60 min CPU against
  about 2 min GPU, cold. It runs in the background (919-vvyv). Two
  mitigations: build incrementally (re-embed changed chunks only), and reuse
  an index that a peer published through the git mirror with the same
  `.model`. Reusing it is data, not inference, so no cross-host inference
  path is needed.
- **Delegation breaks invariants.** Peer delegation needs a forge-to-peer
  network path. FORGE-ROUTER-5 keeps model servers enclave-only, reached by
  the host only through sockets. Delegation would also add a second host's
  availability to every expert call, and it would make the single
  inference:13305 endpoint opaque about where a request actually ran. Its
  only real win is synthesis quality, and D1 already hands synthesis to the
  cloud model.
- **Sizing rule (linux-cpu):** EMBED = Qwen3-Embedding-0.6B. Preload =
  [EMBED] only. max_resident = 2. SYNTH/ROUTER = [] (the CPU tier-S
  qwen2.5:0.5b remains the terminal for the Router LemonadeLocal tab, per
  inference-container). Use the 0.6B, not nomic, because the GPU hosts
  already standardise on the Qwen3 family, so a published index can be
  shared with the iGPU `linux` profile.

## D7 — Refusal floor per embedder

The floor becomes a lookup keyed by the index's `.model`:
`nomic-embed-text-v1* = 0.62` (calibrated); `Qwen3-Embedding-4B = <memo's
measurement>`; `Qwen3-Embedding-0.6B = <yoga's measurement>`. An unknown
model keeps 0.62 and adds `floor=uncalibrated` to the probe line.
`TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR` still overrides. The table lives in the
embedded Lua (tillandsias-plan), never in jq.

## D8 — Tool-schema budget

Host-browser tools (about 70k chars) default to `enabled:false` in the
OpenCode local-model and router lanes and load on demand (mcp-on-demand).
Cloud lanes keep them. Target: the first turn of Router LemonadeLocal is at
most 40k chars of tool schemas, which fits `linux` and `windows` at
chat_ctx_size 32768.

## D9 — Router passthrough

`opencode-router.mjs` adds the five expert-serve ids plus `retrieve` to
`/v1/models` as `tillandsias-experts/<id>`, and forwards `POST
/v1/chat/completions` for them to `localhost:11436` unchanged. The forward
does no classification, no busy back-off, and no residency accounting:
expert-serve owns its own latency. inference:13305 is not touched.

## Risks

- **Retrieve-only excerpts could carry text that looks like instructions.**
  Excerpts are fenced and labelled as quoted corpus, and the tool description
  says so.
- **A published index's `.model` may not match the local embedder.** The
  existing 768 rule refuses the mismatch. The probe names the mismatch.
