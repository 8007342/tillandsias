# Proposal: context-metered-local-experts-router

## Why
A forge's first OpenCode turn costs ~42k tokens (25k chars of messages + 95.6k chars
of tool schemas for 125 tools; host-browser alone ~70k chars). That does not fit
the 32768 chat_ctx_size of the linux and windows profiles. linux-cuda only fits
because PR #2077 raised its ctx to 65536 (7.9 GB VRAM for the router alone).
Every harness gets every MCP server from static overlay files
(images/default/config-overlay/{opencode/config.json, claude/mcp.json,
copilot/mcp-config.json, antigravity/mcp_config.json}), on every host. So a CPU-only
host like yoga is offered local-Qwen, image and host-browser tools that cannot run.
Nobody measures context, so a change can grow it without anyone noticing.

The biggest velocity gain is Local Experts (retrieve-only: 108-125 ms warm on CPU)
guiding cloud frontier models. That needs three things: experts that are always warm,
offered surfaces that are honest, and a bounded protocol among three parties:
CloudModels, LocalExperts and LocalFatQwen (where the hardware has it).

## What changes
1. **Capability record (CAP).** One record per host and per forge. The tray computes it
   from host_profile.rs (the single Rust selector from #2067/#2079) plus the accel
   capability probe plus live residency. It is written read-only into the forge as
   `/run/tillandsias/capability.lua` (a Lua table, no jq) and is also served as the
   MCP resource `forge-plan://capability`. Every surface (MCP servers, tools, agents,
   AGENTS.md lines, router roles) is rendered from CAP by one Lua renderer.
   Nothing that cannot run is offered.
2. **Context metering (METER).** Defined metrics, curated tray events (following the
   forge-log-visibility ruling), budgets per profile in a data file, and litmus checks
   that fail when a budget grows.
3. **Progressive disclosure.** A tiny tool index ships at startup, and schemas load on
   demand (extends mcp-on-demand).
4. **Three-party protocol (TRI).** The cloud synthesizes and the experts retrieve (D1).
   The cloud may delegate bounded long-context chores to the local-delegate role
   through the router. It sends excerpts, never whole files, and checks the result.
   Calls go only from cloud to local (FORGE-ROUTER-3).
5. **Warmth orchestration (WARM).** A tray state machine keeps the embedder and the
   retrieval index warm on every profile and brings in fat models when it is
   pre-warming. Eviction follows a fixed order and never polls (it is event-driven).
   Preloading and eviction stay in the tray (ruling b).
6. **Minimal local core (CORE).** The local lane's system prompt and AGENTS.md are
   a measured minimal core plus `experts_retrieve`. Embedded docs are gone. A
   groundtruth accuracy harness guards this.
7. **Improvement loop.** Each host reports a metrics digest daily into the plan
   ledger, and a cheatsheet with provenance aggregates it. Floors and ranking change
   only through a PR that passes a litmus.

## Compatibility
D1, D4, D5, D8, D9, D10 and D11 of hybrid-cloud-frontier-local-experts stay intact.
This change makes D4, D5 and D8 concrete: the AGENTS.md block, the matrix and the
on-demand host-browser are rendered from CAP. Builds on #2066, #2069, #2076, #2081,
#2067/#2079, #2062 and #2077.
Rulings that still hold: ruling (b); no credentials or HF_TOKEN in forges; the
cloud reaches forges only through the host door; FORGE-ROUTER-3 and FORGE-ROUTER-5;
no new jq; no polling faster than minutes.

## Out of scope
Training or fine-tuning; automatic tuning of floors or ranking; new model downloads
(the tray's pull path does not change); a macOS inference lane (macos is
cloud plus CPU experts only until it is measured).

## Impact
Specs: new `forge-capability-surfaces`, `context-metering`, `local-experts-protocol`,
`local-experts-warmth`; modified `mcp-on-demand`, `inference-policy-router`.
Code: crates/tillandsias-headless (host_profile, capability, warmth, events),
images/default (renderer, router, forge-plan MCP, AGENTS.md block),
scripts/lua (checks), openspec/litmus-tests.
