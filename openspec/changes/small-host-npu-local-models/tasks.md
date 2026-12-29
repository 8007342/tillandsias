# Tasks — small-host-npu-local-models [orders TBD]

<!-- @trace spec:inference-policy-router -->

Rows are drafted in `plan-rows.yaml`. Nothing here pulls a model, accepts a
licence or signs in; those are the operator's, in person.

## 1. Profile (row a)

- [ ] 1.1 Add `windows-small` to `images/default/local-models-roles.json` from `profile-windows-small.json`; update `_doc` to name the profile and the `llm_swap`, `swap_idle_return_secs` fields
- [ ] 1.2 `scripts/lua/test-local-models-role-map.lua`: an arm with yolanda's downloaded inventory as `FAKE_MODELS` and `OPENCODE_ROUTER_HOST_PROFILE=windows-small`; every chat role resolves to a downloaded id; with only GGUF ids listed no `flm` id is ever sent
- [ ] 1.3 Positive control for 1.2: the same inventory under `windows` resolves no role (the defect this change fixes), asserted by count, not by non-emptiness

## 2. Selection (row a)

- [ ] 2.1 Tray selector `windows_profile_for(explicit, ram_gb)` (already in the working tree, uncommitted): 48 GB boundary; unknown memory is the small profile; unit tests for 16, 32, 48, 64 GB, unknown, and explicit
- [ ] 2.2 `role_preload.rs:446` and `lemonade_relay.rs:82` read the selector; no `"windows"` literal names a profile in the tray (comment-stripped source scan)
- [ ] 2.3 Preload stops after one model per Lemonade pool on a profile with `llm_swap`
- [ ] 2.4 The forge learns the profile from the relay `/health` field `tillandsias_profile` (in the working tree, uncommitted); a failed read falls to `windows-small` or the built-in defaults with a named log line, never silently to `windows`; note on `2685-jycj` that Windows is covered
- [ ] 2.5 `every_selected_profile_exists_in_the_role_map` covers `windows-small`
- [ ] 2.6 Litmus `windows-small-host-profile`: tray profile == forge profile on one launch fixture

## 3. Single-LLM swap (row c1)

- [ ] 3.1 Router: with `llm_swap: "idle"`, an unresident CODE/THINK candidate is forwarded; every other unresident pick is unchanged; zero load calls (count taken before the run)
- [ ] 3.2 ChatGuard: an evicting load is admitted only with no LLM request in flight host-wide; else 503 `pool_busy:` with Retry-After
- [ ] 3.3 `/v1/delegate` during a swap: `not-resident` with `retry_after` and the swap named; `/v1/expand` and `retrieve` still answer
- [ ] 3.4 Tray: one timer returns the home model after `swap_idle_return_secs`; re-armed by a new swap-in request; no polling
- [ ] 3.5 Hint envelope (2708-6y8m): `home_model`, `swap_in_resident`, each with source and sample time
- [ ] 3.6 Litmus `single-llm-swap-home-return` against a fake Lemonade with `max_models.llm = 1`; sabotage arm removes the idle gate and must go red

## 4. Relay upstream port (row c2)

- [ ] 4.1 Confirm how yolanda's tray reaches Lemonade on 8000 today (grep before implementing)
- [ ] 4.2 Host-only tray setting for the port, default 13305, loopback-only, never read from the guest
- [ ] 4.3 Unit test: a non-loopback resolution is refused; the guest cannot set it

## 5. Capability claims (row c3)

- [ ] 5.1 `small_model_capability.*.lemonade_ids`; CAP renderer matches on them
- [ ] 5.2 No claim crosses backend class (llama.cpp measurement, `flm` id)
- [ ] 5.3 CAP states the 8192 context and "Local Experts and short chat" for this profile

## 6. Benchmark (row b, OPERATOR-GATED)

- [ ] 6.1 Show the operator each candidate's id, size and licence text; the operator accepts and pulls, or declines, per model
- [ ] 6.2 NPU co-residency: `flm` LLM with the `flm` embedder loaded
- [ ] 6.3 Validate the energy method on an already-measured llama.cpp row
- [ ] 6.4 Run the task set per model x backend; record score, tok/s, TTFT, working set, minimum free, J/token, idle W
- [ ] 6.5 Swap cost: home -> swap-in -> home
- [ ] 6.6 Rows with provenance in `cheatsheets/runtime/local-small-models-capability.md`; reorder the profile's lists from them in a follow-up commit
