# Proposal — small-host-npu-local-models

<!-- @trace spec:inference-policy-router -->

Packets: 2717-yus2, 2717-62kd, 2717-px7p, 2717-t4d6, 2717-c77j, 2848-iybw (drafted in `plan-rows.yaml`; the ledger rows are authoritative
orders). Builds on `2574-lmrc` (role map), `2585-lmpl` (tray preload),
`2683-g4e6` (ChatGuard), `2609-kncz` (the one profile selector), `2685-jycj`
(guests learn the profile from the tray), `2686-m2v7` (yolanda's small-model
benchmark), `2685-3eji` (the `small_model_capability` block), `2700-jake`
(`/v1/delegate`), `2708-6y8m` (runtime hints) and `2709-rphq` (the macOS
small/large split, the same shape on darwin).

## Why

Operator direction, 2026-12-08: a forge on a LOW-POWER host runs local chat and
coding models, preferring the NPU and power-efficient backends over raw speed,
and the Local Experts (expert-serve, `/v1/expand`, the router's `/v1/delegate`)
serve cloud agents (Claude, Codex, Antigravity, OpenCode) and local models
alike.

Measured on yolanda, 2026-12-08:

- Ryzen AI 7 350, Radeon 860M, XDNA2 NPU, 15.2 GB visible. Lemonade 2026.47.1
  on `localhost:8000`; `/api/v1/health` reports `max_models` `llm: 1`,
  `embedding: 1`.
- The Windows tray names the `windows` profile as a literal in two places
  (`crates/tillandsias-windows-tray/src/role_preload.rs:446`,
  `lemonade_relay.rs:82`). That profile is sized for doris (64 GB, a 35B coder,
  gemma4 FLM, ~28 GB preloaded, `max_resident` 5). yolanda has none of its
  models, so every role is unresolved: ChatGuard may load only role models, so
  it refuses to load any model this host has (`not-a-role`), and the preload loads
  nothing.
- The forge's router falls back to `windows` as well (a VM guest exports no
  profile; `lib-local-models.sh` maps relay transport to `windows`).
- The relay's upstream is the constant `127.0.0.1:13305`
  (`tillandsias-lemonade-relay/src/lib.rs:85`); this host's Lemonade listens on
  8000.
- With `llm: 1`, the router's `admits()` never sends a pick that would evict.
  Once a small model is resident, the fat coder can never be reached; once the
  fat coder is resident, `/v1/delegate` (resident-only) refuses every call.

## What changes

1. **A `windows-small` profile** in `images/default/local-models-roles.json`
   (`profile-windows-small.json` here). Every role lists an NPU (`flm`) id
   first and a llama.cpp fallback after it. One HOME model holds
   ROUTER/FAST/DELEGATE; CODE/THINK are fat swap-ins.
2. **Windows selects its profile like darwin does**: an explicit
   `OPENCODE_ROUTER_HOST_PROFILE` wins, else physical memory (48 GB boundary,
   unknown memory is the small profile). The tray's two literals read that one
   answer, and the relay publishes it so the forge's router agrees (covers
   `2685-jycj` for Windows; no second derivation). An uncommitted edit in the
   yolanda checkout already carries a `windows-small` profile and this
   selector; design.md 5a lists where this proposal differs from it.
3. **Single-LLM residency is a declared mode** (`llm_swap: "idle"`). The relay,
   which owns the in-flight count, decides a swap: a CODE/THINK request may
   evict the home model only when no LLM request is in flight; the tray reloads
   the home model after the swap-in has been idle for
   `swap_idle_return_secs`. The router stops refusing that pick and forwards it
   to the relay, which answers or says busy.
4. **The tray relay dials the port Lemonade actually listens on**, from tray
   configuration, still loopback-only.
5. **Capability claims use the ids Lemonade lists.** `small_model_capability`
   is keyed by quant names (`Qwen3-4B-Q4_K_M`) that match no Lemonade id on
   this host, so no claim reaches AGENTS.md or tellme here.
6. **Residency follows the RAM measured now** (design.md 9, SMALL-HOST-4): the tray picks the best downloaded home model beside the embedder from available memory, with `2845-fkc3`'s margin and hysteresis.
7. **An NPU power/performance benchmark row**, operator-gated: FLM and
   Ryzen AI hybrid models against the llama.cpp rows already measured, with
   energy per token and swap cost. Its results reorder the candidate lists.

## What does not change

- Relay ruling (b): a forge never loads, unloads, pulls or deletes.
- Nothing is pulled by the tray or the router. An undownloaded id is skipped.
- No licence is accepted by an agent. FastFlowLM (`flm`) and Ryzen AI model
  terms are read and accepted by the operator personally, per model, before
  any pull; until then the GGUF fallbacks serve.
- `windows`, `linux`, `linux-cuda`, `macos`, `macos-large` are untouched.
- Busy never turns a local turn into a cloud one.

## Impact

- `images/default/local-models-roles.json`, `opencode-router.mjs`
- `crates/tillandsias-windows-tray` (`role_preload.rs`, `lemonade_relay.rs`, a
  selector), `crates/tillandsias-lemonade-relay` (`chat.rs`, upstream)
- `crates/tillandsias-headless/src/host_profile.rs`, `capability.rs`
- `openspec/specs/inference-policy-router` (FORGE-ROUTER-6 modified, three
  requirements added)
- `cheatsheets/runtime/local-small-models-capability.md` (benchmark rows)
