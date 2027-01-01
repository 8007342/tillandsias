# Tasks — hybrid-cloud-frontier-local-experts

Shared prerequisite: rows Y1 and W1 both depend on R9 (Y1 implements it).

## Lane Y — Yoga (Linux Silverblue, CPU-only, low-end)

- [ ] **Y1 — MCP resolves the embed endpoint lazily (R9).** forge-plan.sh:
      call `resolve_embed_endpoint` when the variable is unset, cache success,
      re-probe failure at 30 s, use the index `.model`.
      Litmus `litmus:forge-mcp-embed-endpoint-lazy`.
      Fails today: start forge-plan.sh with the variable unset and a stub
      endpoint that answers. `spec_answer` returns "no embedding endpoint".
- [ ] **Y2 — Retrieve-only mode (R7).** Embedded Lua plus
      `expert-serve` model `retrieve`, MCP `experts_retrieve`, and
      `tellme howto --sources`. Litmus `litmus:experts-retrieve-only-envelope`
      (a stub embed endpoint and NO synth endpoint, asserting excerpts and
      zero chat calls).
      Fails today: `retrieve` is not among the five ids, so expert-serve
      answers 404, and the tool is absent from tools/list.
- [ ] **Y3 — `linux-cpu` profile and CPU embedder (D5/D6).** Add it to
      local-models-roles.json, select it by tier in the router and
      lib-embed-endpoint.sh, and add `synth=declined:cpu-profile` to
      experts_probe. Litmus `litmus:cpu-only-forge-experts-retrieve` (tier
      cpu: profile is linux-cpu, preload is the embedder only,
      experts_retrieve answers).
      Fails today: there is no linux-cpu profile. A CPU host gets `linux`
      and preloads the 4B router.
- [ ] **Y4 — Floor per embedder (R8) and the 0.6B calibration.** Add the
      Lua floor table. Measure the 0.6B floor on yoga with the groundtruth
      harness; the 4B row comes from memo. Litmus
      `litmus:expert-refusal-floor-per-embedder`.
      Fails today: the floor is one constant, 0.62, whatever the `.model`.
- [ ] **Y5 — AGENTS.md block and tool-schema budget (D4/D8).** Inject the
      block through inject_startup_context and a fenced AGENTS.md section.
      Set host-browser `enabled:false` in the local and router lanes. Update
      the tool descriptions. Litmus `litmus:experts-affordance-every-harness`
      (the block is present for opencode/claude/codex/copilot/antigravity in
      a non-tillandsias fixture project) and
      `litmus:first-turn-tool-schema-budget` (at most 40k chars in Router
      LemonadeLocal).
      Fails today: the block does not exist, and the first turn carries
      95.6k chars of tool schemas.

## Lane W — Yolanda (Windows / WSL2)

- [ ] **W1 — Experts through the relay end to end.** In a WSL2 forge:
      the tray-preloaded Qwen3-Embedding-0.6B, the in-forge index build
      against localhost:13305, then spec_answer and experts_retrieve
      answering. No POST to /load from the forge. Litmus
      `litmus:wsl-forge-experts-via-relay`.
      Fails today: spec_answer refuses (the R9 gap) and experts_retrieve
      does not exist.
- [ ] **W2 — Router passthrough of `tillandsias-experts/*` (D9).**
      opencode-router.mjs: add the models to `/v1/models` and forward
      completions to 11436. Litmus `litmus:router-experts-passthrough`.
      Fails today: the router answers 404 or tries to route a model
      Lemonade does not list.
- [ ] **W3 — Cloud harnesses on Windows reach the experts.** Codex
      (register-codex-experts), Claude Code, and OpenCode Web in a
      yolanda forge, each calling experts_retrieve once on a cloud model
      through the host door. Assert that no credential or HF_TOKEN is in
      the forge env. Litmus `litmus:cloud-harness-grounds-on-local-experts`.
      Fails today: experts_retrieve is absent, and OpenCode Web has never
      been verified to load forge-plan.
- [ ] **W4 — Tray SYNTH preload is optional and honest on low-end
      Windows.** If the host has no room for a SYNTH model, the tray
      preloads EMBED only and experts_probe reports
      `synth=declined:host-budget`. Litmus
      `litmus:windows-embed-only-preload-honest`.
      Fails today: there is no "declined" vocabulary, so a missing synth
      reads as `l2=unreachable`.
