# Tasks: context-metered-local-experts-router

## Lane A — tray/Rust (memo, doris)
- [ ] A1 `capability.rs`: CapabilityComputer(host_profile, probe doc, residency) -> CAP;
      write /run/tillandsias/capability.lua atomically into each forge mount; unit
      fixtures for linux-cpu, linux, linux-cuda, windows, macos. Litmus E1.
- [ ] A2 Serve `forge-plan://capability` over the MCP socket (mcp_socket.rs) and emit
      `cap_changed`. Depends on A1.
- [ ] A3 `warmth.rs`: state machine (WARM-1..3), eviction order, ROUTE-4 headroom,
      quarantine (ROUTE-3); driven by forge_open, project_switch, PSI and power
      events; 15-min reconcile only. It extends lemonade_role_preload.rs. Litmus E7, E8.
- [ ] A4 Metrics socket + curated events (ctx.first_turn, experts.answer,
      delegate.result, warmth.*, metrics.digest) per the forge-log-visibility ruling.
- [ ] A5 Index freshness: mirror ref-update event -> STALE -> incremental re-embed
      request to expert-serve; content-addressed keys (WARM-4). Peer reuse waits
      for operator approval.

## Lane B — router and experts (yoga, yolanda)
- [ ] B1 `images/default/render-surfaces.lua`: render opencode/claude/copilot/
      antigravity MCP+agents and the AGENTS.md Local Experts block from CAP; replace
      the jq merge for these keys in lib-common.sh. Litmus E2.
- [ ] B2 Progressive disclosure: `tools_index` + `tool_schema` in forge-plan.sh,
      project-info.sh and the host-browser stub; pinned core per lane. Litmus E3, E4.
- [ ] B3 opencode-router.mjs: read CAP (drop the env-hint profile guess), ROUTE-6
      budget enforcement, `/v1/delegate` (excerpt-id expansion through :11436,
      no egress, over_budget). Builds on #2069. Litmus E6.
- [ ] B4 expert-serve: cites always, per-embedder floor table (nomic 0.70 per #2062),
      `experts_feedback` event. Builds on #2066/#2081. Litmus E5.
- [ ] B5 Minimal local core prompt (<= 1.2k tok) and the CAP-driven AGENTS.md lines;
      remove embedded docs from the local lane.

## Lane C — metering and accuracy harness (macbookair or lenovinha)
- [ ] C1 `images/default/context-budgets.lua` + `scripts/lua/check-context-budget.lua`
      + `openspec/litmus-tests/litmus-context-budget.yaml` (measures by rendering
      each profile fixture; trailer rule for budget raises).
- [ ] C2 Groundtruth corpus `openspec/groundtruth/local-experts/` (40 present,
      20 absent) + `scripts/lua/check-experts-accuracy.lua` + baselines per profile.
      Litmus E9.
- [ ] C3 Litmus YAMLs for E1, E2, E4, E5, E6, E7, E8 with fixtures, bound in
      openspec/litmus-bindings.yaml.
- [ ] C4 Digest -> `plan/metrics/<host>/<date>.lua` and a weekly generator for
      `cheatsheets/runtime/local-experts-fleet-metrics.md` with provenance. Litmus E10.

Sequencing: A1 -> (A2, B1, C1) in parallel; B2 after C1 so it can measure itself;
B3 after A1 + A4; A3 before the warm-hit budgets are enforced; C2 before B4 and B5
merge.
