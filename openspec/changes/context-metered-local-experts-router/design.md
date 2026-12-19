# Design: context-metered-local-experts-router

## Context
- Measured: OpenCode first turn = 25,246 msg chars + 95,638 schema chars (125 tools)
  ~= 42.3k tokens at the router's chars/3 + 2048 rule. host-browser ~70k chars of it.
- macuahuitl (linux-cuda, A5000 24.5 GB): embed-4B 5.8 GB + router-4B@65536 7.9 GB +
  Qwen4-35B-A3B (--n-cpu-moe 99) 5.6 GB @ 32.5 tok/s = 20.6 GB incl. 1.4 GB desktop.
- yoga: CPU only, XDNA NPU with the engine absent -> linux-cpu class.
- yolanda/doris: Lemonade on the Windows host behind the relay (ChatGuard).
- Retrieve-only experts: 108-125 ms warm on CPU vs ~3 s with synthesis (#2066).
- Refusal floor: nomic at 0.62 falsely accepts 9 of 10 absent questions; ~0.70 is better (#2062).

## Components and flow

```
                         HOST (tray binary: the intersection)
 +-------------------------------------------------------------------------------+
 |  host_profile.rs --+                                                         |
 |  accel probe  -----+--> CapabilityComputer --> CAP(host) --+--> CAP(forge)  |
 |  residency events -+        (pure fn)                      |    per forge    |
 |                                                            v                |
 |  WarmthOrchestrator <---- events: forge_open, project_switch,               |
 |   (state machine)          index_stale, mem_pressure, power,                |
 |   | preload/evict           load_done/load_failed                           |
 |   v (ruling b: tray only)                                                   |
 |  Lemonade / llama.cpp (enclave-only, FORGE-ROUTER-5)                        |
 |   [EMBED] [ROUTER/DELEGATE 4B] [FAT Qwen 35B-A3B where available]           |
 |                                                                             |
 |  Relay ChatGuard (role-set only, denies /load /unload /pull /delete)        |
 |  Curated event sink --> metrics digest --> plan ledger (daily)              |
 +---------------------------+---------------------------------------------------+
                             | ro mount /run/tillandsias/capability.lua
                             | MCP socket (forge-plan://capability)
 FORGE                       v
 +-------------------------------------------------------------------------------+
 | render-surfaces.lua (at entrypoint and on cap_changed)                       |
 |   -> opencode config.json mcp/agents, claude mcp.json, copilot, antigravity   |
 |   -> AGENTS.md "Local Experts" block (D4), tool index                         |
 |                                                                             |
 | Cloud harness (OpenCode/Claude/...)          Local lane (Router tab)         |
 |      |  experts_retrieve / delegate_local          |                         |
 |      v                                             v                         |
 | opencode-router.mjs :13306 --- tillandsias-experts/* ---> expert-serve :11436 |
 |      |   (D9 passthrough)          local-delegate role                       |
 |      +--> relay :13305 --> host Lemonade                                    |
 +-------------------------------------------------------------------------------+
```

Sequence: a cloud turn that uses experts and then delegates.

```
Cloud      Harness     Router:13306   expert-serve:11436   Relay/Lemonade   Tray
  |  tool idx  |             |               |                   |            |
  |----------->| experts_retrieve(q, k<=6)   |                   |            |
  |            |------------>|-------------->| embed (warm)      |            |
  |            |             |<--------------| excerpts+cites+score / REFUSE  |
  |<-----------| (<=1.5k tok, cites)         |                   |            |
  | decides: answer itself | delegate chore  |                   |            |
  |----------->| delegate_local(task, excerpt_ids, budget)       |            |
  |            |------------>| fit check vs CAP + budget         |            |
  |            |             |----------------------------------->| chat(DELEGATE)
  |            |             |<-----------------------------------| draft      |
  |            |<------------| draft + excerpt_ids used + tokens  |            |
  |<-----------| cloud VERIFIES vs cites, may mark useful(excerpt_id)          |
  |            |  feedback -> router -> curated event --------------------------> |
```

## Decisions

### D1 Capability record (CAP) is computed in the tray and rendered in the forge
Source of truth: `host_profile.rs` (profile selector, #2067/#2079) + accel-capability-probe
(PROBE-1..9 document: tier, devices, NPU vendor, engine inventory) + the
WarmthOrchestrator's live residency. The CapabilityComputer is a pure function of
those three inputs. Schema (Lua table, schema=1):

```
{ schema=1, host="macuahuitl", profile="linux-cuda", tier="gpu-cuda",
  npu={vendor="amd-xdna", engine=false},
  ram_gb=62, vram_gb=24.5,
  roles={ EMBED={model="Qwen3-Embedding-4B-GGUF", state="warm"},
          ROUTER={...}, DELEGATE={...}, CODE={...,state="cold"}, IMAGE={...} },
  experts={ ready=true, index_digest="sha256:...", floor=0.70, p50_ms=120 },
  host_browser=true, image_gen=true, local_chat=true, local_fat=true,
  chat_ctx_size=65536, budgets_ref="linux-cuda" }
```
Delivery: the tray writes `/run/tillandsias/capability.lua` read-only into each forge,
regenerated atomically on change. The same record is served as the MCP resource
`forge-plan://capability` (it reaches the forge only through the host door; it carries
no credentials). Booleans are derived and never set by hand:
- `local_chat` = the ROUTER role is resolvable and ChatGuard accepts it.
- `local_fat` = CODE is resolvable AND it fits the ROUTE-4 headroom.
- `image_gen` = IMAGE is resolvable and loadable within the profile.
- `host_browser` = a browser MCP launcher is present on the host and enabled.

The forge-side `render-surfaces.lua` is the only writer of the harness MCP and agent
configs. It replaces the jq merge in lib-common.sh (~L4306) for these keys.

### D2 Capability matrix to surfaces
| Surface \ class        | linux-cpu (yoga) | linux iGPU (memo) | linux-cuda (macuahuitl) | windows (doris/yolanda) | macos |
|---|---|---|---|---|---|
| experts_retrieve tool (CPU embed OK) | yes | yes | yes | yes | yes (CPU) |
| experts synth (tellme)               | no (retrieve-only) | lua-host only | yes | yes | no |
| Router tab / lemonade-router provider| no | yes (4B) | yes | yes | no |
| delegate_local tool / lemon-delegate | no | yes (4B, 32k) | yes (4B 64k; FAT 35B) | yes (FAT 35B) | no |
| lemon-coder agent (CODE role)        | no | no (CODE unset) | yes | yes | no |
| image tools / IMAGE role             | no | no | yes (Flux-2-Klein-9B) | yes (SD-Turbo) | no |
| TTS/TRANSCRIBE/MUSIC                 | no | no | yes | yes | no |
| host-browser MCP                     | index-only, on demand (D8) | same | same | same | same |
| AGENTS.md Local Experts lines        | retrieve | retrieve+delegate | full | full | retrieve |

Rule: a row is "yes" only if CAP says so at render time. "On demand" means the server
appears in the tool index (a name plus a 1-line description) and its schemas load
only on first use.

### D3 Progressive disclosure
- At startup each MCP server exposes only `tools_index` (a name plus a description of
  at most 80 chars for each tool) and `tool_schema(name)`. Full schemas are fetched
  on first call, extending mcp-on-demand's lazy *spawn* to lazy *schema*.
- Harnesses that cannot lazy-load schemas (static tools/list) instead get a pinned
  "core set" per lane: forge-plan core, project-info core and experts_retrieve.
  host-browser becomes a single `browser_open_session` stub that, when called,
  restarts the MCP with its full schema set (D8).
- Target: local-lane schema chars <= 8k; cloud-lane <= 30k (from 95.6k).

### D4 Context metering
Metrics are defined in the spec delta context-metering (METER-1). Emission: the tray's
curated event stream only (the forge-log-visibility ruling). The router and
expert-serve write structured lines to the forge's metrics socket. The tray curates
them into events `ctx.first_turn`, `experts.answer`, `delegate.result`,
`warmth.transition`, `warmth.evict`. Forges never write to the ledger directly.

Budgets are data: `images/default/context-budgets.lua`.

| profile | chat_ctx_size | local 1st turn max | local schema chars | cloud 1st turn | cloud schema chars | expert answer | delegate in / out | retrieve p95 warm | warm-hit min |
|---|---|---|---|---|---|---|---|---|---|
| linux-cpu  | n/a (no local chat) | n/a | n/a | <= 20k tok | <= 30k | <= 1.5k tok, k<=6 | n/a | <= 400 ms | 95% |
| linux iGPU | 32768 | <= 25% (8.2k tok) | <= 8k | <= 20k tok | <= 30k | <= 1.5k tok | <= 12k / <= 2k tok | <= 250 ms | 95% |
| linux-cuda | 65536 | <= 20% (13.1k tok) | <= 8k | <= 20k tok | <= 30k | <= 2k tok | <= 40k / <= 4k tok | <= 150 ms | 98% |
| windows    | 32768 | <= 25% (8.2k tok) | <= 8k | <= 20k tok | <= 30k | <= 1.5k tok | <= 20k / <= 3k tok | <= 250 ms | 95% |
| macos      | n/a | n/a | n/a | <= 20k tok | <= 30k | <= 1.5k tok | n/a | <= 400 ms | 90% |

Token counting uses the router's chars/3 + 2048 rule (the same rule as fitsFor), so
the budget and the fit check agree. When linux-cuda measures <= 25% first-turn,
it may go back to ctx 32768 and give ~3.9 GB of VRAM to the fat model (open question 2).

### D5 Three-party protocol
Order of preference for a cloud model on each sub-task:
1. **Do it itself** when the answer needs synthesis, judgment or code edits, and
   the context it needs is already in the window.
2. **experts_retrieve** (D1 of the hybrid change) when it needs facts it does not
   hold about the project, its specs, cheatsheets, methodology or plan. This is always
   cheaper than reading files. It returns excerpts with `{id, path, line range,
   score, sha}`, or `REFUSE(below_floor)`.
3. **delegate_local** (only if CAP.local_chat) when the chore is bounded and
   long-context with low judgment: summarizing a diff over 2k lines, triaging logs,
   extracting from many excerpts, a first-pass classification. The delegate prompt
   holds the task, the excerpt ids it may read (the router expands them through
   expert-serve, never whole files unless the cloud passes a file slice explicitly)
   and an output schema. The router picks DELEGATE (or CODE when CAP.local_fat and
   the size needs it), enforces the profile budget, and answers `busy` or
   `over_budget` instead of truncating.
4. Local models never call cloud (FORGE-ROUTER-3). The delegate has no tools beyond
   a read-only `experts_retrieve`.

Quality gates:
- An expert answer without cites is invalid.
- A score below the per-model floor (#2062, default 0.70 for nomic, measured per
  embedder) gives REFUSE.
- Delegate output names the excerpt ids it used. The cloud model must check the claims
  that drive an edit against those cites. The tool description says so, and the
  accuracy harness tests it.

Feedback: the cloud may call `experts_feedback(excerpt_id, useful|not_useful|wrong)`.
This is recorded as a curated event and is never applied automatically. Floor and
ranking changes come only through a PR whose litmus (accuracy harness) is green.

The router as broker gains the routes `/v1/experts/*` (D9 passthrough, #2069) and
`/v1/delegate` (role local-delegate). Both read CAP and context-budgets.lua and
emit metric lines.

### D6 Warmth orchestration (tray)
Residency classes:
- PINNED: EMBED, plus a retrieval index mmap. Always warm when the tray runs on every
  profile (on CPU the embed model runs on CPU).
- RESIDENT: ROUTER/DELEGATE.
- SWAP: CODE/FAT, IMAGE, TTS, ...

Eviction order (first evicted first): MUSIC > IMAGE > TTS/TRANSCRIBE > VISION >
CODE/FAT (only if idle > 10 min) > ROUTER. EMBED is never evicted. Bound:
`max_resident` and ROUTE-4's 10% headroom against CAP's vram/ram.

States for each role/model:
```
ABSENT -(store has it)-> COLD -(prewarm evt)-> LOADING -(load_done)-> WARM
WARM -(request)-> BUSY -(done)-> WARM
WARM -(evict evt: pressure|swap-in|power-save)-> COLD
LOADING -(load_failed x3)-> QUARANTINED (ROUTE-3) -(operator/next tray start)-> COLD
```
The index has its own states: `MISSING -> BUILDING -> FRESH -(content change evt)-> STALE
-> REEMBEDDING(incremental) -> FRESH`.

Triggers, all events (no polling under minutes):
- `forge_open`: ensure EMBED is WARM and the index is FRESH for the project, then
  prewarm ROUTER (and FAT on linux-cuda/windows if the profile preloads it).
- `project_switch`: the same, for the new project index.
- `git mirror push`/`fetch` event: mark the index STALE.
- `mem_pressure` (PSI/cgroup), `power` (ADAPT-1/2): evict per order.
- A safety reconcile every 15 min is the only timer.

Index freshness: content-addressed chunks (sha256 of normalized chunk + embedder id).
Re-embedding is incremental over changed blobs only. Peer reuse: an index built on a
peer can be pulled through the project's git mirror as a notes/ref artifact keyed by
(embedder id, chunker version, tree sha). Pulling it needs operator approval (open
question 3). An index whose embedder id differs is never reused.

### D7 Minimal local core
The local lane's system prompt is the core only: role, enclave rules (3 lines), the
tool index and an "ask experts before assuming" line. This is <= 1.2k tokens and is
measured by `ctx.first_turn`. AGENTS.md (D4 block) is rendered from CAP: one line per
available capability and nothing else. Embedded cheatsheet and methodology text is
replaced by experts_retrieve. The accuracy harness (below) guards the cut.

### D8 Accuracy harness
Corpus: `openspec/groundtruth/local-experts/*.yaml`. Each item has a question, the
expected cites (path#range) and an expected answer key, or `absent: true`. Seed it
with 60 items: 40 present, 20 absent (from #2062's absent set).

Measures, for each embedder and profile:
- cite recall@k
- answer accuracy, for the local lane with the core prompt
- false-accept rate on absent items
- refusal rate on present items
- tokens per answer

Regression litmus: fails if any of these is worse than the committed baseline
(`openspec/groundtruth/local-experts/baseline-<profile>.lua`) by more than its
tolerance (recall -2pt, false-accept +1 item, tokens +10%).

### D9 Improvement loop
Each fleet host emits a daily `metrics.digest` curated event: p50/p95 for each metric,
counts, warm-hit, evictions, feedback tallies, profile and CAP digest. The tray
writes it to the plan ledger as `plan/metrics/<host>/<date>.lua` through the normal
work-ref flow. A weekly job (minutes-scale cadence is not needed) regenerates
`cheatsheets/runtime/local-experts-fleet-metrics.md` with provenance: host, date,
commit and CAP digest. Floor, ranking and budget changes are always a PR with the
accuracy and budget litmus checks green.

## Risks
- A harness that cannot lazy-load schemas keeps a larger core. This is mitigated by the
  per-lane pinned core and is measured anyway.
- CAP goes stale while a forge runs. Mitigation: regenerate atomically on
  `cap_changed`, and the router rechecks CAP on every request (stat of mtime).
- The delegate hallucinates. Mitigation: the output must carry cites, and the cloud
  verifies them.
