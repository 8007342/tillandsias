# Shell-to-Lua: migrate now, or migrate when you touch the module (2026-12-01)

@trace order:2524-mbnd

Produced by the coordinator (macuahuitl-fedora) on operator request, 2026-12-01,
after v56.11.30.1 was promoted to stable. 503 tracked `.sh` files remain.

## The rule this ledger serves (RULED by the operator, 2026-12-01)

- **MIGRATE-NOW** rows are scheduled work. Each is its own packet, picked by capability.
- **MODULE-BOUND** scripts are not scheduled. If your change touches a module in the
  table below, migrate AT LEAST ONE script from that module's list in the same PR, or
  carry a `Carried-Waiver:` naming why none was in reach. Migrating the whole bundle is
  welcome: the cleanup may matter more than the originally intended work. Scripts in other modules are never
  owed. This replaces the current push-time obligation, which offers ports unrelated
  to the diff (yoga: 71 waivers in two weeks; #1804, a capture fix, had to port an
  unrelated test).
- **KEEP-SHELL** scripts are not owed at all; the reason is listed.
- **DELETE** candidates go in one packet (2534-dlsh) after a caller check.

The classification below is heuristic: size, churn since 2026-10-15, and caller counts,
with manual overrides. Verify callers before deleting anything.

---

Method: churn = touches since 2026-10-15 (git log --name-only); refs = other files in build.sh/scripts/.github/skills/.claude/crates/images/methodology/openspec/tests mentioning the basename (generous: comments count). Classification is heuristic: size/churn/ref rules plus manual overrides. Verify before deleting.

## Summary

| class | scripts | lines |
|---|---|---|
| MIGRATE-NOW | 21 | 27446 |
| MODULE-BOUND | 311 | 70707 |
| KEEP-SHELL | 163 | 32664 |
| DELETE | 8 | 985 |

Notes: ~131k shell lines total. Already-migrated tests (test-land-queue, test-preflight-front-door) show high churn in git log but are no longer tracked as .sh. Only 4 .sh have a same-named .lua (check-gate-memory-floor, wsl-plan-expert-ensure, local-delegate, pre-push-main-branch-affordance); plus merge-floor-driver and remote-probe-judge are thin shims; all KEEP-SHELL (candidate: one generic shim). Lua runtime provides fs/env/proc/json/yaml/time plus common.fixture, listed_read, cargotest, cargosites, preflight_judge, argv_batch, gitimage.

## MIGRATE-NOW (top 15 by churn x size)

| script | lines | churn | refs | rationale |
|---|---|---|---|---|
| build.sh | 7785 | 202 | 721 | entry stays shell bootstrap; move subcommands (--check/--test/--ci-full/--install) behind lua deciders incrementally |
| scripts/land-queue.sh | 1888 | 37 | 41 | hot; its tests already migrated; gate/queue state machine is Lua territory |
| scripts/run-litmus-test.sh | 3553 | 21 | 174 | 21 jq + 18 awk sites; litmus-run-one/litmus-decide .lua already exist, finish the port |
| scripts/local-ci.sh | 1962 | 21 | 105 | 54 lua mentions already; remainder is orchestration glue |
| scripts/hooks/pre-push-local-gate.sh | 2487 | 16 | 95 | 2487 lines; follow pre-push-main-branch-affordance shim+lua pattern |
| scripts/gate-changed.sh | 899 | 16 | 20 | 33 awk sites; change classification, overlaps change-class logic |
| scripts/relay-preflight.sh | 827 | 15 | 17 | 15 touches, 13 lua mentions; port with test-relay-preflight |
| scripts/cycle-metrics.sh | 1707 | 7 | 70 | 16 jq sites; pure data munging, ideal Lua |
| scripts/with-tillandsias-builder.sh | 688 | 11 | 72 | 11 touches; duplicated logic with with-wsl2-builder |
| scripts/build-image.sh | 927 | 7 | 207 | 927 lines, 7 touches; image build driver |
| scripts/promote-stable.sh | 523 | 8 | 36 | release gate; 5 jq sites |
| scripts/with-wsl2-builder.sh | 501 | 8 | 66 | duplicate of with-tillandsias-builder logic |
| scripts/test-check-credential-channel.sh | 755 | 6 | 11 | hot test; port alongside its subject (test-*.lua + common.fixture) |
| scripts/test-relay-preflight.sh | 523 | 6 | 5 | hot test; port alongside its subject (test-*.lua + common.fixture) |
| scripts/test-portability-idioms.sh | 292 | 8 | 4 | hot test; guards the idioms the Lua port removes |

Remaining MIGRATE-NOW (hot small tests; port with their subject): scripts/test-preflight-fixtures-default-target.sh, scripts/hooks/pre-commit-openspec.sh, scripts/test-plan-only-lane-structural.sh, scripts/test-change-class.sh, scripts/test-host-slug-resolution.sh, scripts/test-running-image-freshness.sh

## DELETE candidates

- build-all-images.sh (79 lines, refs=1) only a litmus grep references it; delete and fix openspec/litmus-tests/litmus-image-build-convergence-shape.yaml
- run-tillandsia.sh (4 lines, refs=2) 4-line dev helper exec cargo on src-tauri (stale path?)
- run_smoke.sh (53 lines, refs=4) 53-line ad hoc script
- scripts/bench-hot-path-placement.sh (92 lines, refs=1) bench; only in scripts/portability/pipe-site-floor.txt ratchet (lower the floor)
- scripts/measure-forge-memory-budget.sh (260 lines, refs=0) 260 lines, 2 incidental refs
- scripts/measure-forge-spill.sh (99 lines, refs=1) only in pipe-site-floor.txt ratchet
- scripts/research-warp-sidecar-rootless.sh (313 lines, refs=1) research spike; only an unticked openspec task mentions it
- tests/test-dashboard-refresh-detection.sh (85 lines, refs=0) unreferenced test

Not deleted: install-cycle-timer.sh and install-release-tier-timer.sh (0-1 shell refs but named as remedy / under test by Lua). Low-ref tests to check are still run: test-build-image-network-isolation.sh, test-claude-forge-remote-control-args.sh.

## Per-module table

### misc/build-install (82): MODULE-BOUND=68, MIGRATE-NOW=5, KEEP-SHELL=9

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/uninstall.sh | 524 | 1 | 49 | KEEP-SHELL |
| scripts/install.sh | 435 | 3 | 136 | KEEP-SHELL |
| scripts/common.sh | 387 | 0 | 310 | KEEP-SHELL |
| scripts/lib/tool-materialize.sh | 170 | 0 | 7 | KEEP-SHELL |
| scripts/lib/no-tool-path.sh | 137 | 0 | 5 | KEEP-SHELL |
| scripts/lib/tool-dispatch.sh | 122 | 0 | 46 | KEEP-SHELL |
| scripts/lib-build-version.sh | 69 | 0 | 7 | KEEP-SHELL |
| scripts/lib-freeze-paths.sh | 54 | 0 | 14 | KEEP-SHELL |
| scripts/remote-probe-judge.sh | 31 | 1 | 8 | KEEP-SHELL |
| scripts/build-image.sh | 927 | 7 | 207 | MIGRATE-NOW |
| scripts/test-plan-only-lane-structural.sh | 530 | 5 | 10 | MIGRATE-NOW |
| scripts/test-change-class.sh | 340 | 5 | 3 | MIGRATE-NOW |
| scripts/test-host-slug-resolution.sh | 261 | 5 | 3 | MIGRATE-NOW |
| scripts/test-running-image-freshness.sh | 168 | 5 | 6 | MIGRATE-NOW |
| scripts/test-fragment-status-loss.sh | 656 | 2 | 7 | MODULE-BOUND |
| scripts/test-host-tools.sh | 588 | 4 | 9 | MODULE-BOUND |
| scripts/freshness-inventory.sh | 570 | 1 | 12 | MODULE-BOUND |
| scripts/build-guest-binaries.sh | 471 | 0 | 21 | MODULE-BOUND |
| scripts/test-groundtruth-corpus-declaration.sh | 444 | 1 | 5 | MODULE-BOUND |
| scripts/check-archive-answerability.sh | 440 | 2 | 15 | MODULE-BOUND |
| scripts/test-tool-materialize.sh | 413 | 1 | 5 | MODULE-BOUND |
| scripts/install-chromium.sh | 411 | 0 | 4 | MODULE-BOUND |
| scripts/build-sidecar.sh | 369 | 6 | 44 | MODULE-BOUND |
| scripts/generate-evidence-bundle.sh | 361 | 1 | 10 | MODULE-BOUND |
| scripts/change-class.sh | 346 | 3 | 15 | MODULE-BOUND |
| scripts/test-selector-drops-cross-branch-claims.sh | 323 | 2 | 5 | MODULE-BOUND |
| scripts/run-observatorium.sh | 312 | 1 | 9 | MODULE-BOUND |
| scripts/test-pending-capability-row-does-not-wedge.sh | 290 | 4 | 6 | MODULE-BOUND |
| scripts/generate-repo-key.sh | 286 | 0 | 6 | MODULE-BOUND |
| scripts/test-script-exec-bits.sh | 270 | 1 | 3 | MODULE-BOUND |
| scripts/test-pre-push-plan-lane-fails-closed-without-binary.sh | 269 | 4 | 4 | MODULE-BOUND |
| scripts/test-pretooluse-command-policy.sh | 264 | 1 | 5 | MODULE-BOUND |
| scripts/openspec-pin.sh | 261 | 1 | 11 | MODULE-BOUND |
| scripts/verify-closure.sh | 242 | 0 | 7 | MODULE-BOUND |
| scripts/test-pre-push-work-ref-lane.sh | 238 | 4 | 4 | MODULE-BOUND |
| scripts/test-fragment-status-loss-row-boundary.sh | 236 | 2 | 2 | MODULE-BOUND |
| scripts/test-skill-canonicalization-remedy.sh | 231 | 0 | 3 | MODULE-BOUND |
| scripts/test-token-instrument.sh | 231 | 2 | 6 | MODULE-BOUND |
| scripts/test-sigpipe-verdict-pipelines.sh | 221 | 0 | 5 | MODULE-BOUND |
| scripts/test-reset-state-contract.sh | 208 | 1 | 6 | MODULE-BOUND |
| scripts/test-set-field-refuses-unknown-flags.sh | 204 | 1 | 4 | MODULE-BOUND |
| scripts/test-provider-device-auth.sh | 203 | 1 | 4 | MODULE-BOUND |
| scripts/test-awk-float-lc-numeric.sh | 200 | 1 | 9 | MODULE-BOUND |
| scripts/test-pre-push-empty-ref-list.sh | 199 | 2 | 8 | MODULE-BOUND |
| scripts/test-reopen-is-history-not-loss.sh | 187 | 2 | 3 | MODULE-BOUND |
| scripts/test-seam-writers-canonical.sh | 178 | 1 | 3 | MODULE-BOUND |
| scripts/test-refusal-affordance-added.sh | 173 | 2 | 2 | MODULE-BOUND |
| scripts/test-plan-orders-fragment-fold.sh | 172 | 1 | 4 | MODULE-BOUND |
| scripts/launch-chromium.sh | 163 | 0 | 8 | MODULE-BOUND |
| scripts/test-build-image-installed-version-alias.sh | 162 | 2 | 10 | MODULE-BOUND |
| scripts/test-shipped-diagnostic-tool-dispatch.sh | 160 | 1 | 11 | MODULE-BOUND |
| scripts/check-groundtruth-regime-invariance.sh | 159 | 0 | 5 | MODULE-BOUND |
| scripts/test-capture-helper.sh | 157 | 0 | 6 | MODULE-BOUND |
| scripts/capture.sh | 156 | 0 | 10 | MODULE-BOUND |
| scripts/hash-image-sources.sh | 148 | 0 | 16 | MODULE-BOUND |
| scripts/test-scorable-closure-quoting.sh | 148 | 2 | 3 | MODULE-BOUND |
| scripts/test-uninstall-matcher-spares-bystanders.sh | 147 | 0 | 4 | MODULE-BOUND |
| scripts/centicolon-grade.sh | 142 | 1 | 7 | MODULE-BOUND |
| scripts/native-scratch-dir.sh | 132 | 0 | 5 | MODULE-BOUND |
| scripts/test-fragment-batch-never-collapses-verdicts.sh | 125 | 0 | 4 | MODULE-BOUND |
| scripts/test-order-citations-resolve.sh | 125 | 2 | 3 | MODULE-BOUND |
| scripts/summarize-pubspec.sh | 124 | 2 | 9 | MODULE-BOUND |
| scripts/test-guest-staging-refuses-a-wireless-binary.sh | 124 | 0 | 3 | MODULE-BOUND |
| scripts/probe-silverblue-update-skew.sh | 123 | 1 | 5 | MODULE-BOUND |
| scripts/test-hook-mover-enumeration-is-batched.sh | 118 | 0 | 4 | MODULE-BOUND |
| scripts/freshness-regime-budget.sh | 110 | 0 | 3 | MODULE-BOUND |
| scripts/test-timing-clock-resolution.sh | 109 | 0 | 3 | MODULE-BOUND |
| scripts/test-exec-bits-guard-end-to-end.sh | 96 | 0 | 3 | MODULE-BOUND |
| scripts/test-plan-field-get.sh | 93 | 1 | 4 | MODULE-BOUND |
| scripts/test-plan-lane-agreeing-deletion.sh | 90 | 0 | 2 | MODULE-BOUND |
| scripts/probe-complement-selfcheck.sh | 82 | 0 | 3 | MODULE-BOUND |
| scripts/test-if-not-pipeline-guard.sh | 76 | 0 | 2 | MODULE-BOUND |
| scripts/fetch-debug-source.sh | 74 | 0 | 6 | MODULE-BOUND |
| scripts/test-spawn-failure-names-program.sh | 71 | 1 | 3 | MODULE-BOUND |
| scripts/test-headless-env-lock-is-single.sh | 70 | 0 | 3 | MODULE-BOUND |
| scripts/summarize-package-json.sh | 69 | 0 | 10 | MODULE-BOUND |
| scripts/summarize-pyproject.sh | 64 | 1 | 7 | MODULE-BOUND |
| scripts/summarize-cargo.sh | 52 | 0 | 12 | MODULE-BOUND |
| scripts/run-safe-browser.sh | 48 | 0 | 4 | MODULE-BOUND |
| scripts/summarize-go-mod.sh | 47 | 0 | 8 | MODULE-BOUND |
| scripts/test-build-image-network-isolation.sh | 46 | 1 | 1 | MODULE-BOUND |
| scripts/session-tokens.sh | 41 | 0 | 6 | MODULE-BOUND |

### plan-ledger/spec-guards (48): MODULE-BOUND=45, KEEP-SHELL=3

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/plan-binary-probe.sh | 513 | 8 | 593 | KEEP-SHELL |
| scripts/build-forge-plan-bin.sh | 190 | 8 | 11 | KEEP-SHELL |
| scripts/lib-sigpipe-verdict.sh | 180 | 3 | 10 | KEEP-SHELL |
| scripts/spec-index-ensure.sh | 1006 | 3 | 52 | MODULE-BOUND |
| scripts/check-capability-row.sh | 927 | 0 | 13 | MODULE-BOUND |
| scripts/archive-plan-packets.sh | 622 | 1 | 33 | MODULE-BOUND |
| scripts/check-scorable-obligation-added.sh | 530 | 1 | 20 | MODULE-BOUND |
| scripts/check-dead-env-branches.sh | 362 | 1 | 7 | MODULE-BOUND |
| scripts/check-sigpipe-verdict-pipelines-added.sh | 356 | 4 | 14 | MODULE-BOUND |
| scripts/check-plan-binary-probe-usage.sh | 337 | 0 | 10 | MODULE-BOUND |
| scripts/trace-coverage.sh | 333 | 0 | 23 | MODULE-BOUND |
| scripts/validate-traces.sh | 332 | 1 | 14 | MODULE-BOUND |
| scripts/check-plan-binary-current.sh | 294 | 2 | 43 | MODULE-BOUND |
| scripts/test-spec-index-endpoint-classification.sh | 269 | 0 | 3 | MODULE-BOUND |
| scripts/agent-identity.sh | 268 | 1 | 45 | MODULE-BOUND |
| scripts/check-skill-canonicalization.sh | 260 | 2 | 9 | MODULE-BOUND |
| scripts/check-pickup-role-grammar.sh | 255 | 0 | 8 | MODULE-BOUND |
| scripts/check-append-vs-origin-fold.sh | 254 | 2 | 13 | MODULE-BOUND |
| scripts/check-arrival-routing.sh | 251 | 1 | 7 | MODULE-BOUND |
| scripts/check-skills-single-source.sh | 245 | 2 | 11 | MODULE-BOUND |
| scripts/stage-image-cheatsheets.sh | 234 | 1 | 18 | MODULE-BOUND |
| scripts/check-added-test-is-referenced.sh | 218 | 1 | 18 | MODULE-BOUND |
| scripts/check-jq-callsite-ratchet.sh | 208 | 3 | 8 | MODULE-BOUND |
| scripts/test-plan-binary-probe.sh | 177 | 0 | 3 | MODULE-BOUND |
| scripts/check-script-exec-bits.sh | 176 | 0 | 21 | MODULE-BOUND |
| scripts/check-carry-forward.sh | 172 | 0 | 10 | MODULE-BOUND |
| scripts/test-plan-binary-runnability-precondition.sh | 165 | 3 | 3 | MODULE-BOUND |
| scripts/regenerate-readme.sh | 163 | 0 | 14 | MODULE-BOUND |
| scripts/check-refusal-affordance-added.sh | 162 | 0 | 14 | MODULE-BOUND |
| scripts/test-plan-binary-copy-refresh.sh | 159 | 3 | 3 | MODULE-BOUND |
| scripts/check-issue-citation-convention.sh | 141 | 1 | 24 | MODULE-BOUND |
| scripts/refusal-calibration/measure-recall-at-k.sh | 141 | 1 | 3 | MODULE-BOUND |
| scripts/validate-spec-cheatsheet-binding.sh | 137 | 0 | 4 | MODULE-BOUND |
| scripts/refusal-calibration/measure-margin-bands.sh | 135 | 1 | 2 | MODULE-BOUND |
| scripts/test-check-carry-forward.sh | 124 | 0 | 4 | MODULE-BOUND |
| scripts/stamp-requirement-ids.sh | 121 | 1 | 4 | MODULE-BOUND |
| scripts/refusal-calibration/inject-negatives.sh | 116 | 0 | 3 | MODULE-BOUND |
| scripts/refusal-calibration/apply-relabelled-561.sh | 114 | 0 | 3 | MODULE-BOUND |
| scripts/archiver-check-memo.sh | 107 | 3 | 4 | MODULE-BOUND |
| scripts/rank-refusal-hits.sh | 99 | 0 | 5 | MODULE-BOUND |
| scripts/terminology-check-memo.sh | 88 | 1 | 3 | MODULE-BOUND |
| scripts/refusal-calibration/measure-bands.sh | 86 | 0 | 6 | MODULE-BOUND |
| scripts/sync-image-cheatsheets-for-commit.sh | 85 | 0 | 2 | MODULE-BOUND |
| scripts/check-yaml-reader-availability.sh | 79 | 1 | 6 | MODULE-BOUND |
| scripts/refusal-calibration/analyze-bands.sh | 76 | 0 | 11 | MODULE-BOUND |
| scripts/fetch-cheatsheet-source.sh | 28 | 0 | 14 | MODULE-BOUND |
| scripts/regenerate-cheatsheet-index.sh | 28 | 0 | 39 | MODULE-BOUND |
| scripts/validate-spec-cheatsheet-binding-fast.sh | 11 | 0 | 2 | MODULE-BOUND |

### images/forge (41): KEEP-SHELL=41

All KEEP-SHELL. Files: brew-shim-exec.sh, claude-approvals-vault.sh, codex-device-auth.sh, codex-oauth-session.sh, codex-oauth-vault.sh, codex-safe-state.sh, entrypoint-forge-antigravity.sh, entrypoint-forge-claude.sh, entrypoint-forge-codex.sh, entrypoint-forge-copilot.sh, entrypoint-forge-omp.sh, entrypoint-forge-opencode-web.sh, entrypoint-forge-opencode.sh, entrypoint-forge-pi.sh, entrypoint-terminal.sh, entrypoint.sh, forge-welcome.sh, harness-supervisor.sh, help-de.sh, help-es.sh, help-fr.sh, help-ja.sh, help.sh, lib-common.sh, lib-embed-endpoint.sh, lib-expert-capability.sh, lib-experts-probe.sh, lib-flaky-installs.sh, lib-inference-state.sh, lib-lane.sh, lib-ledger-freshness.sh, lib-local-models.sh, lib-localized-errors.sh, lib-mcp-build-id.sh, lib-project-engine-capability.sh, lib-provider-limit.sh, lib-push-capability.sh, opencode-tool-start-follower.sh, provider-device-auth.sh, provider-oauth-vault.sh, vault-cli.sh

### enclave/podman/credentials (30): MODULE-BOUND=24, KEEP-SHELL=4, DELETE=1, MIGRATE-NOW=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/research-warp-sidecar-rootless.sh | 313 | 0 | 1 | DELETE |
| scripts/lib-dispatch-reap.sh | 197 | 2 | 10 | KEEP-SHELL |
| scripts/lib/enclave-proxy.sh | 68 | 2 | 4 | KEEP-SHELL |
| scripts/lib-ca-path.sh | 57 | 0 | 21 | KEEP-SHELL |
| scripts/lib-env-forward.sh | 56 | 0 | 14 | KEEP-SHELL |
| scripts/test-check-credential-channel.sh | 755 | 6 | 11 | MIGRATE-NOW |
| scripts/check-credential-channel.sh | 1552 | 2 | 52 | MODULE-BOUND |
| scripts/check-enclave-service-health.sh | 540 | 0 | 11 | MODULE-BOUND |
| scripts/orchestrate-enclave.sh | 490 | 2 | 19 | MODULE-BOUND |
| scripts/test-git-mirror-vault-agent-auto-auth.sh | 348 | 1 | 6 | MODULE-BOUND |
| scripts/test-podman-mock-refusal.sh | 341 | 4 | 5 | MODULE-BOUND |
| scripts/test-vault-shutdown-forwards-sigterm.sh | 289 | 4 | 9 | MODULE-BOUND |
| scripts/check-build-cache-sweep.sh | 277 | 0 | 7 | MODULE-BOUND |
| scripts/manage-cache.sh | 257 | 0 | 19 | MODULE-BOUND |
| scripts/test-enclave-network-internal-discovery.sh | 246 | 0 | 4 | MODULE-BOUND |
| scripts/check-enclave-network-internal.sh | 238 | 0 | 5 | MODULE-BOUND |
| scripts/check-containers-conf-proxy-env.sh | 236 | 0 | 6 | MODULE-BOUND |
| scripts/clamp-ca-material.sh | 224 | 2 | 5 | MODULE-BOUND |
| scripts/check-running-image-freshness.sh | 216 | 1 | 5 | MODULE-BOUND |
| scripts/test-opencode-vault-auth-content.sh | 203 | 3 | 6 | MODULE-BOUND |
| scripts/test-podman-sync-budgets.sh | 176 | 0 | 3 | MODULE-BOUND |
| scripts/selective-tillandsias-reset.sh | 162 | 0 | 3 | MODULE-BOUND |
| scripts/tillandsias-host-push-cert.sh | 151 | 0 | 3 | MODULE-BOUND |
| scripts/clear-vault-host-credentials.sh | 143 | 0 | 10 | MODULE-BOUND |
| scripts/diagnose-proxy.sh | 132 | 0 | 7 | MODULE-BOUND |
| scripts/check-enclave-ca-consistency.sh | 114 | 0 | 5 | MODULE-BOUND |
| scripts/cleanup-secrets.sh | 109 | 0 | 2 | MODULE-BOUND |
| scripts/container-teardown-straggler-probe.sh | 104 | 0 | 4 | MODULE-BOUND |
| scripts/setup-podman-registries.sh | 78 | 0 | 5 | MODULE-BOUND |
| scripts/podman-neutralize-proxy.sh | 42 | 0 | 23 | MODULE-BOUND |

### forge/inference/delegate (29): MODULE-BOUND=26, DELETE=3

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/measure-forge-memory-budget.sh | 260 | 2 | 0 | DELETE |
| scripts/measure-forge-spill.sh | 99 | 0 | 1 | DELETE |
| scripts/bench-hot-path-placement.sh | 92 | 0 | 1 | DELETE |
| scripts/check-mcp-expert-health.sh | 806 | 0 | 23 | MODULE-BOUND |
| scripts/dev-inference-ensure.sh | 523 | 3 | 28 | MODULE-BOUND |
| scripts/bench-inference-floor.sh | 491 | 3 | 11 | MODULE-BOUND |
| scripts/bench-accel-lane.sh | 437 | 0 | 7 | MODULE-BOUND |
| scripts/check-mcp-live-build.sh | 436 | 1 | 8 | MODULE-BOUND |
| scripts/check-mcp-surface.sh | 352 | 0 | 10 | MODULE-BOUND |
| scripts/check-forge-findings-persisted.sh | 303 | 0 | 13 | MODULE-BOUND |
| scripts/record-expert-accuracy.sh | 297 | 0 | 6 | MODULE-BOUND |
| scripts/configure-ollama.sh | 242 | 2 | 5 | MODULE-BOUND |
| scripts/test-forge-swap-service.sh | 238 | 1 | 4 | MODULE-BOUND |
| scripts/test-concurrent-forge-shared-stack.sh | 222 | 0 | 5 | MODULE-BOUND |
| scripts/run-forge-project.sh | 183 | 1 | 11 | MODULE-BOUND |
| scripts/forge-validate.sh | 160 | 0 | 9 | MODULE-BOUND |
| scripts/ensure-nvidia-cdi.sh | 147 | 0 | 2 | MODULE-BOUND |
| scripts/forge-diagnostics-annex.sh | 146 | 0 | 3 | MODULE-BOUND |
| scripts/nvidia-cdi-ensure.sh | 136 | 0 | 20 | MODULE-BOUND |
| scripts/dev-host-experts.sh | 128 | 0 | 6 | MODULE-BOUND |
| scripts/configure-codex.sh | 91 | 0 | 2 | MODULE-BOUND |
| scripts/test-forge-src-budget-report.sh | 71 | 0 | 3 | MODULE-BOUND |
| scripts/install-forge-swap-service.sh | 64 | 0 | 5 | MODULE-BOUND |
| scripts/test-codex-oauth-restore.sh | 53 | 0 | 9 | MODULE-BOUND |
| scripts/test-claude-forge-remote-control-args.sh | 52 | 1 | 1 | MODULE-BOUND |
| scripts/inference-tier-probe.sh | 49 | 0 | 3 | MODULE-BOUND |
| scripts/test-forge-localization-staged.sh | 49 | 0 | 2 | MODULE-BOUND |
| scripts/distill-forge-diagnostics.sh | 39 | 0 | 5 | MODULE-BOUND |
| scripts/test-forge-findings-persisted.sh | 23 | 1 | 2 | MODULE-BOUND |

### gate/ci (25): MODULE-BOUND=18, KEEP-SHELL=3, MIGRATE-NOW=4

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/check-gate-memory-floor.sh | 72 | 4 | 10 | KEEP-SHELL |
| scripts/local-delegate.sh | 71 | 1 | 9 | KEEP-SHELL |
| scripts/merge-floor-driver.sh | 24 | 1 | 5 | KEEP-SHELL |
| scripts/local-ci.sh | 1962 | 21 | 105 | MIGRATE-NOW |
| scripts/gate-changed.sh | 899 | 16 | 20 | MIGRATE-NOW |
| scripts/test-preflight-fixtures-default-target.sh | 297 | 7 | 4 | MIGRATE-NOW |
| scripts/test-portability-idioms.sh | 292 | 8 | 4 | MIGRATE-NOW |
| scripts/gate-stamp.sh | 1133 | 3 | 75 | MODULE-BOUND |
| scripts/test-gate-stamp-memoization.sh | 463 | 2 | 13 | MODULE-BOUND |
| scripts/delegate-outcome.sh | 367 | 1 | 13 | MODULE-BOUND |
| scripts/test-no-competing-gate.sh | 354 | 4 | 6 | MODULE-BOUND |
| scripts/check-no-competing-gate.sh | 323 | 2 | 13 | MODULE-BOUND |
| scripts/check-test-baseline.sh | 275 | 2 | 14 | MODULE-BOUND |
| scripts/preflight-fixtures-default-target.sh | 269 | 6 | 14 | MODULE-BOUND |
| scripts/check-native-lint-attested.sh | 222 | 4 | 13 | MODULE-BOUND |
| scripts/allocate-gate-step-prefix.sh | 212 | 3 | 17 | MODULE-BOUND |
| scripts/test-gate-step-skip-exit.sh | 169 | 2 | 6 | MODULE-BOUND |
| scripts/attest-native-lint.sh | 167 | 3 | 18 | MODULE-BOUND |
| scripts/test-tray-surface-parity-gate.sh | 146 | 1 | 9 | MODULE-BOUND |
| scripts/local-delegate-replay/verify-set.sh | 124 | 3 | 4 | MODULE-BOUND |
| scripts/shared-target.sh | 121 | 5 | 4 | MODULE-BOUND |
| scripts/record-ci-phase-result.sh | 108 | 1 | 6 | MODULE-BOUND |
| scripts/gate-tree-hygiene.sh | 94 | 1 | 3 | MODULE-BOUND |
| scripts/verify.sh | 85 | 0 | 10 | MODULE-BOUND |
| scripts/claude-delegate.sh | 70 | 0 | 8 | MODULE-BOUND |

### cycle/fleet-metrics (24): MODULE-BOUND=23, MIGRATE-NOW=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/cycle-metrics.sh | 1707 | 7 | 70 | MIGRATE-NOW |
| scripts/mo-full-attest.sh | 745 | 1 | 40 | MODULE-BOUND |
| scripts/check-deslop-due.sh | 612 | 0 | 12 | MODULE-BOUND |
| scripts/update-convergence-dashboard.sh | 585 | 1 | 25 | MODULE-BOUND |
| scripts/test-claims-fleet-visible.sh | 564 | 4 | 7 | MODULE-BOUND |
| scripts/cycle-checkout-lock.sh | 525 | 1 | 12 | MODULE-BOUND |
| scripts/fleet-heartbeat.sh | 458 | 0 | 3 | MODULE-BOUND |
| scripts/cycle-preflight.sh | 452 | 4 | 39 | MODULE-BOUND |
| scripts/check-mo-full-attestations.sh | 393 | 2 | 17 | MODULE-BOUND |
| scripts/meta-orchestration-worktree-guard.sh | 337 | 2 | 14 | MODULE-BOUND |
| scripts/timing-log.sh | 304 | 0 | 27 | MODULE-BOUND |
| scripts/check-daily-maintenance.sh | 277 | 1 | 12 | MODULE-BOUND |
| scripts/test-fleet-heartbeat-sees-a-ledger-filed-blocker.sh | 230 | 2 | 4 | MODULE-BOUND |
| scripts/metrics-log-path.sh | 217 | 2 | 27 | MODULE-BOUND |
| scripts/finalize-cycle.sh | 216 | 1 | 7 | MODULE-BOUND |
| scripts/test-image-build-convergence.sh | 213 | 0 | 12 | MODULE-BOUND |
| scripts/tillandsias-cycle-driver.sh | 188 | 2 | 6 | MODULE-BOUND |
| scripts/fleet-activity.sh | 170 | 1 | 11 | MODULE-BOUND |
| scripts/record-nix-cache-metrics.sh | 129 | 0 | 2 | MODULE-BOUND |
| scripts/generate-dashboard.sh | 118 | 0 | 5 | MODULE-BOUND |
| scripts/gate-step-metrics-attribution.sh | 84 | 3 | 4 | MODULE-BOUND |
| scripts/convergence-log-path.sh | 77 | 1 | 12 | MODULE-BOUND |
| scripts/install-cycle-timer.sh | 76 | 0 | 1 | MODULE-BOUND |
| scripts/test-mo-full-attest.sh | 22 | 0 | 5 | MODULE-BOUND |

### toolbox/nix/builders (21): MODULE-BOUND=16, KEEP-SHELL=4, MIGRATE-NOW=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/nix-toolbox.sh | 666 | 2 | 35 | KEEP-SHELL |
| scripts/ensure-cosign.sh | 270 | 0 | 3 | KEEP-SHELL |
| scripts/ensure_toolbox.sh | 49 | 0 | 21 | KEEP-SHELL |
| scripts/lib/build-network.sh | 19 | 1 | 2 | KEEP-SHELL |
| scripts/with-tillandsias-builder.sh | 688 | 11 | 72 | MIGRATE-NOW |
| scripts/nix-cache-service.sh | 551 | 1 | 33 | MODULE-BOUND |
| scripts/test-nix-toolbox.sh | 468 | 2 | 5 | MODULE-BOUND |
| scripts/with-nix-builder.sh | 453 | 1 | 22 | MODULE-BOUND |
| scripts/test-guest-binaries-nix-lane.sh | 350 | 1 | 4 | MODULE-BOUND |
| scripts/check-host-tools.sh | 343 | 2 | 16 | MODULE-BOUND |
| scripts/hardware-fingerprint.sh | 290 | 0 | 6 | MODULE-BOUND |
| scripts/check-nix-deps-stability.sh | 269 | 2 | 13 | MODULE-BOUND |
| scripts/host-capability-probe.sh | 260 | 2 | 20 | MODULE-BOUND |
| scripts/test-nix-cache-service.sh | 228 | 1 | 7 | MODULE-BOUND |
| scripts/derive-host-identity.sh | 196 | 0 | 16 | MODULE-BOUND |
| scripts/probe-nix-capability.sh | 176 | 0 | 2 | MODULE-BOUND |
| scripts/nix-push-cache.sh | 138 | 0 | 4 | MODULE-BOUND |
| scripts/nix-build-container.sh | 108 | 0 | 8 | MODULE-BOUND |
| scripts/nix-deps-drv-paths.sh | 82 | 0 | 6 | MODULE-BOUND |
| scripts/summarize-nix.sh | 54 | 0 | 8 | MODULE-BOUND |
| scripts/sccache-wrapper.sh | 52 | 3 | 5 | MODULE-BOUND |

### smoke/e2e (20): MODULE-BOUND=19, KEEP-SHELL=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/lib-e2e-mode.sh | 66 | 0 | 5 | KEEP-SHELL |
| scripts/inference-engine-parity-smoke.sh | 360 | 0 | 2 | MODULE-BOUND |
| scripts/e2e-preflight.sh | 341 | 0 | 20 | MODULE-BOUND |
| scripts/tray-diagnose.sh | 231 | 1 | 15 | MODULE-BOUND |
| scripts/check-nix-builder-e2e.sh | 224 | 0 | 10 | MODULE-BOUND |
| scripts/provider-limit-relay.sh | 216 | 2 | 8 | MODULE-BOUND |
| scripts/forge-liveness-probe.sh | 205 | 0 | 17 | MODULE-BOUND |
| scripts/test-smoke-verifies-a-signature.sh | 203 | 1 | 4 | MODULE-BOUND |
| scripts/loop-success-probe.sh | 183 | 0 | 5 | MODULE-BOUND |
| scripts/smoke-agent-watch.sh | 159 | 0 | 4 | MODULE-BOUND |
| scripts/loop-status-metrics-audit.sh | 148 | 1 | 5 | MODULE-BOUND |
| scripts/test-smoke-evidence-dir-is-fresh.sh | 144 | 0 | 2 | MODULE-BOUND |
| scripts/test-smoke-forge-lane-cold-host-outcome.sh | 132 | 0 | 2 | MODULE-BOUND |
| scripts/with-smoke-lock.sh | 132 | 0 | 6 | MODULE-BOUND |
| scripts/litmus-opencode-e2e-launch.sh | 120 | 0 | 10 | MODULE-BOUND |
| scripts/test-e2e-preflight-live-runtime.sh | 113 | 1 | 3 | MODULE-BOUND |
| scripts/litmus-codex-e2e-launch.sh | 91 | 0 | 2 | MODULE-BOUND |
| scripts/smoke-consecutive-lanes.sh | 90 | 0 | 3 | MODULE-BOUND |
| scripts/forge-e2e-rate-limit.sh | 80 | 0 | 21 | MODULE-BOUND |
| scripts/e2e-step2-linux.sh | 52 | 1 | 5 | MODULE-BOUND |

### images/git-mirror (18): KEEP-SHELL=18

All KEEP-SHELL. Files: ensure-mirror-head.sh, entrypoint.sh, git-credential-tillandsias.sh, healthcheck.sh, post-receive-hook.sh, pre-receive-hook.sh, probe-upstream-auth.sh, publish-discipline.sh, publish-relay-state.sh, publish-sync-state.sh, reconcile-exported-heads.sh, relay-refs.sh, seed-mirror.sh, ssh-lane-sidecar.sh, sshd-identity.sh, tillandsias-receive.sh, vault-agent-bootstrap.sh, vault-cli.sh

### land-queue/claims (18): MODULE-BOUND=15, MIGRATE-NOW=3

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/land-queue.sh | 1888 | 37 | 41 | MIGRATE-NOW |
| scripts/relay-preflight.sh | 827 | 15 | 17 | MIGRATE-NOW |
| scripts/test-relay-preflight.sh | 523 | 6 | 5 | MIGRATE-NOW |
| scripts/select-work-batch.sh | 1380 | 4 | 46 | MODULE-BOUND |
| scripts/land-on-platform-branch.sh | 992 | 5 | 54 | MODULE-BOUND |
| scripts/push-plan-fragments-to-trunk.sh | 538 | 3 | 18 | MODULE-BOUND |
| scripts/test-salvage-net.sh | 532 | 1 | 5 | MODULE-BOUND |
| scripts/salvage-dirty-worktree.sh | 409 | 2 | 28 | MODULE-BOUND |
| scripts/check-stranded-in-progress.sh | 290 | 0 | 24 | MODULE-BOUND |
| scripts/claim-ledger-node.sh | 277 | 0 | 15 | MODULE-BOUND |
| scripts/check-salvage-refs-ledger.sh | 260 | 1 | 7 | MODULE-BOUND |
| scripts/drain-queue.sh | 221 | 0 | 8 | MODULE-BOUND |
| scripts/sweep-salvage-refs.sh | 198 | 0 | 10 | MODULE-BOUND |
| scripts/reclaim-stranded-claims.sh | 190 | 0 | 5 | MODULE-BOUND |
| scripts/check-resumable-claim-dirt.sh | 184 | 1 | 23 | MODULE-BOUND |
| scripts/salvage-audit.sh | 148 | 0 | 6 | MODULE-BOUND |
| scripts/report-held-claims.sh | 79 | 0 | 5 | MODULE-BOUND |
| scripts/resolve-open-pr.sh | 66 | 1 | 8 | MODULE-BOUND |

### images/forge-locales (17): KEEP-SHELL=17

All KEEP-SHELL. Files: ar.sh, de.sh, en.sh, es.sh, fr.sh, hi.sh, it.sh, ja.sh, ko.sh, nah.sh, pt.sh, ro.sh, ru.sh, ta.sh, te.sh, zh-Hans.sh, zh-Hant.sh

### litmus-fixtures (16): KEEP-SHELL=16

All KEEP-SHELL. Files: codex-mcp-stub.sh, ignore-term-and-sleep.sh, dev-ensure-model-b.sh, dev-hook-missing.sh, dev-hook-model-a.sh, inference-script-missing.sh, inference-script-prose-only.sh, inference-script-renamed.sh, spawn-grandchild.sh, write-both-fds.sh, github-login-fake.sh, litmus-fake-podman-guard.sh, podman-mock.sh, private-session-bus.sh, scratch-git.sh, secret-tool-fake.sh

### release (15): MODULE-BOUND=14, MIGRATE-NOW=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/promote-stable.sh | 523 | 8 | 36 | MIGRATE-NOW |
| scripts/release-preflight.sh | 426 | 4 | 28 | MODULE-BOUND |
| scripts/release-freeze.sh | 411 | 3 | 21 | MODULE-BOUND |
| scripts/check-release-asset-integrity.sh | 238 | 0 | 6 | MODULE-BOUND |
| scripts/test-release-asset-integrity.sh | 195 | 1 | 4 | MODULE-BOUND |
| scripts/verify-version-monotonic.sh | 194 | 0 | 19 | MODULE-BOUND |
| scripts/release-preflight-local.sh | 167 | 1 | 10 | MODULE-BOUND |
| scripts/stage-unstable-installers.sh | 159 | 0 | 6 | MODULE-BOUND |
| scripts/bump-version.sh | 146 | 1 | 41 | MODULE-BOUND |
| scripts/build-macos-dmg.sh | 145 | 1 | 19 | MODULE-BOUND |
| scripts/install-release-tier-timer.sh | 116 | 1 | 1 | MODULE-BOUND |
| scripts/resolve-release-run.sh | 81 | 2 | 9 | MODULE-BOUND |
| scripts/resolve-smoke-release.sh | 70 | 1 | 3 | MODULE-BOUND |
| scripts/checksum.sh | 45 | 0 | 3 | MODULE-BOUND |
| scripts/release-website-marker.sh | 38 | 1 | 3 | MODULE-BOUND |

### litmus (15): MODULE-BOUND=13, KEEP-SHELL=1, MIGRATE-NOW=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/litmus-stdlib.sh | 341 | 0 | 22 | KEEP-SHELL |
| scripts/run-litmus-test.sh | 3553 | 21 | 174 | MIGRATE-NOW |
| scripts/litmus-covering-specs.sh | 652 | 1 | 20 | MODULE-BOUND |
| scripts/test-tool-materialize-litmus-surfaces-arm.sh | 316 | 3 | 5 | MODULE-BOUND |
| scripts/census-litmus-layer-classification.sh | 311 | 0 | 4 | MODULE-BOUND |
| scripts/census-admitted-missing-evidence.sh | 236 | 1 | 3 | MODULE-BOUND |
| scripts/census-litmus-step-enforcement.sh | 181 | 1 | 4 | MODULE-BOUND |
| scripts/check-litmus-pin-claims.sh | 181 | 0 | 28 | MODULE-BOUND |
| scripts/scan-litmus-expression-pinning.sh | 141 | 1 | 3 | MODULE-BOUND |
| scripts/litmus-helper-storage-isolation.sh | 134 | 1 | 2 | MODULE-BOUND |
| scripts/litmus-git-delta-wait.sh | 131 | 0 | 2 | MODULE-BOUND |
| scripts/scan-litmus-false-pass.sh | 114 | 1 | 4 | MODULE-BOUND |
| scripts/litmus-helper-event-driven.sh | 73 | 0 | 2 | MODULE-BOUND |
| scripts/litmus-helper-tray-network-bootstrap.sh | 68 | 2 | 2 | MODULE-BOUND |
| scripts/litmus-helper-browser-isolation.sh | 28 | 0 | 2 | MODULE-BOUND |

### root-entry (build/launch/run) (12): DELETE=3, MODULE-BOUND=8, MIGRATE-NOW=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| build-all-images.sh | 79 | 0 | 1 | DELETE |
| run_smoke.sh | 53 | 3 | 4 | DELETE |
| run-tillandsia.sh | 4 | 0 | 2 | DELETE |
| build.sh | 7785 | 202 | 721 | MIGRATE-NOW |
| run-forge-standalone.sh | 148 | 0 | 23 | MODULE-BOUND |
| build-forge.sh | 114 | 0 | 15 | MODULE-BOUND |
| launch.sh | 75 | 0 | 28 | MODULE-BOUND |
| observatorium.sh | 52 | 1 | 11 | MODULE-BOUND |
| build-git.sh | 8 | 0 | 6 | MODULE-BOUND |
| build-inference.sh | 8 | 0 | 4 | MODULE-BOUND |
| build-proxy.sh | 8 | 0 | 3 | MODULE-BOUND |
| run-safe-browser.sh | 5 | 0 | 5 | MODULE-BOUND |

### images/other (12): KEEP-SHELL=12

All KEEP-SHELL. Files: browser-audio-start.sh, chromium-framework-launch.sh, entrypoint.sh, squid-supervisor.sh, entrypoint.sh, router-reload.sh, entrypoint.sh, entrypoint.sh, entrypoint.sh, entrypoint.sh, browser-audio-start.sh, webkit-launch.sh

### hooks (12): MODULE-BOUND=9, MIGRATE-NOW=2, KEEP-SHELL=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/hooks/pre-push-main-branch-affordance.sh | 14 | 0 | 7 | KEEP-SHELL |
| scripts/hooks/pre-push-local-gate.sh | 2487 | 16 | 95 | MIGRATE-NOW |
| scripts/hooks/pre-commit-openspec.sh | 533 | 5 | 33 | MIGRATE-NOW |
| scripts/install-hooks.sh | 296 | 3 | 31 | MODULE-BOUND |
| scripts/hooks/pre-push-version-guard.sh | 270 | 0 | 18 | MODULE-BOUND |
| scripts/hooks/post-commit-expert-refresh.sh | 203 | 2 | 19 | MODULE-BOUND |
| scripts/ensure-hooks.sh | 159 | 1 | 14 | MODULE-BOUND |
| scripts/hooks/pre-push-linux-next-merged.sh | 124 | 2 | 11 | MODULE-BOUND |
| scripts/hooks/pre-push-no-stale-base-revert.sh | 97 | 0 | 4 | MODULE-BOUND |
| scripts/install-readme-pre-push-hook.sh | 70 | 0 | 4 | MODULE-BOUND |
| scripts/hooks/claude-pretooluse-command-policy.sh | 59 | 0 | 9 | MODULE-BOUND |
| scripts/hooks/post-commit-dashboard-refresh.sh | 38 | 0 | 8 | MODULE-BOUND |

### images/forge-overlay (9): KEEP-SHELL=9

All KEEP-SHELL. Files: register-experts.sh, agent-profile.sh, forge-plan.sh, git-tools.sh, host-browser.sh, lib-dev-env.sh, mcp-usage-log.sh, project-info.sh, shell-helpers.sh

### images/inference (9): KEEP-SHELL=9

All KEEP-SHELL. Files: decode-floor-pin.sh, engine-integrity.sh, engine-tuning.sh, entrypoint.sh, gpu-stall-watchdog.sh, llama-server-lane.sh, preload-policy.sh, supervise.sh, tiers.sh

### windows/wsl (9): KEEP-SHELL=3, MODULE-BOUND=5, MIGRATE-NOW=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/lib-wsl-exec.sh | 98 | 0 | 5 | KEEP-SHELL |
| scripts/lib-wsl-capture.sh | 70 | 0 | 6 | KEEP-SHELL |
| scripts/wsl-plan-expert-ensure.sh | 63 | 1 | 16 | KEEP-SHELL |
| scripts/with-wsl2-builder.sh | 501 | 8 | 66 | MIGRATE-NOW |
| scripts/test-wsl-builder-kill-reaches-guest.sh | 222 | 0 | 2 | MODULE-BOUND |
| scripts/wsl-guest-session.sh | 209 | 1 | 7 | MODULE-BOUND |
| scripts/wsl2-src-mirror.sh | 161 | 3 | 2 | MODULE-BOUND |
| scripts/wsl2-build-target-prune.sh | 57 | 1 | 4 | MODULE-BOUND |
| scripts/wsl2-build-memory-cap.sh | 51 | 1 | 5 | MODULE-BOUND |

### macos (8): MODULE-BOUND=7, KEEP-SHELL=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| scripts/install-macos.sh | 450 | 3 | 70 | KEEP-SHELL |
| scripts/build-macos-tray.sh | 326 | 3 | 56 | MODULE-BOUND |
| scripts/test-macos-vsock-inference-closure.sh | 305 | 2 | 5 | MODULE-BOUND |
| scripts/diagnose-macos-provision.sh | 184 | 1 | 11 | MODULE-BOUND |
| scripts/macos-tray-ax-smoke.sh | 155 | 0 | 3 | MODULE-BOUND |
| scripts/materialize-macos-tar-to-img.sh | 150 | 0 | 4 | MODULE-BOUND |
| scripts/diagnose-macos-enclave.sh | 146 | 0 | 2 | MODULE-BOUND |
| scripts/e2e-step2-macos.sh | 114 | 0 | 5 | MODULE-BOUND |

### evidence-frozen (7): KEEP-SHELL=7

All KEEP-SHELL. Files: in-forge-check.sh, measure-image.sh, measure.sh, probe.sh, timer-sampler.sh, reproduce.sh, host-capability-probe.pre-fix.sh

### images/vm-bootstrap (3): KEEP-SHELL=3

All KEEP-SHELL. Files: 10-systemd.sh, 20-tillandsias.sh, 30-enclave.sh

### misc (2): MODULE-BOUND=1, DELETE=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| tests/test-dashboard-refresh-detection.sh | 85 | 1 | 0 | DELETE |
| skills/start-a-new-project/scaffold.sh | 221 | 4 | 7 | MODULE-BOUND |

### launcher-profile (1): KEEP-SHELL=1

| script | lines | churn | refs | class |
|---|---|---|---|---|
| .codex/tillandsias.profile.sh | 21 | 0 | 0 | KEEP-SHELL |

## KEEP-SHELL reasons
- Container/guest scripts (images/**, ~109 files): minimal bases, run without a host plan binary; entrypoints and sourced libs. images/default/lib-common.sh is the hottest file after build.sh (37 touches, 6152 lines): shrink it by pushing logic into the forge Lua helpers (/usr/local/lib/tillandsias/lua/, run via tillandsias-plan script run --helper) rather than porting the file wholesale.
- Bootstrap: plan-binary-probe.sh, build-forge-plan-bin.sh, ensure_toolbox.sh, nix-toolbox.sh, ensure-cosign.sh, install.sh/uninstall.sh/install-macos.sh (end-user curl, no binary yet), common.sh, scripts/lib*, litmus-stdlib.sh (sourced by shell callers).
- POSIX entry shims: git hooks stay executable shell; the existing .lua decider shims.
- Fixtures (scripts/fixtures/**, test-support): exist to be shell children.
- plan/**/evidence scripts: frozen artifacts. .codex/tillandsias.profile.sh: sourced by external launcher.

## Shared idioms a Lua module should own (files containing it, of 503)
- plan-binary probe/resolve (plan-binary-probe.sh sourced by 107; tillandsias-plan invoked in 105; PLAN_BIN 63) -> common.planbin (resolve, could-not-run:no-plan-binary verdict).
- Verdict-line grammar (ok: 236, refused: 105, could-not-run 49, "verdict" 241) -> common.verdict (print + exit-code map, SIGPIPE-safe; replaces lib-sigpipe-verdict.sh).
- set -euo pipefail 133, trap 186, mktemp 194 -> common.scratch (tempdir with guaranteed cleanup; never bare mktemp).
- repo root / worktree / git-common-dir / origin/linux-next (show-toplevel 39, linux-next 48, git-common-dir 10) -> common.git (root, branch, ancestry, merge-base).
- jq glue 81 (ratcheted by check-jq-callsite-ratchet), awk 163 -> native json/yaml.
- arg parsing/--help 64; timeout 67; uname -s portability branches 40; BSD/GNU forks: stat 22, sha256sum/shasum 48, readlink -f 13, date 75 -> common.host (os, stat, sha256, now, timeout).
- podman 133, toolbox run 28, ensure_toolbox 5, with-*-builder 23 callers -> common.toolbox.
- _afford refusal-affordance text 33; gate-stamp 23; agent-identity 17; timing-log 13; metrics-log-path 11; lib-ca-path 12; flock 10 -> common.refusal, common.stamp, common.identity, common.metrics_log, common.lock.
- gh 232 mentions, curl 60 -> common.github (PR list/open, release/run resolve; resolve-open-pr, resolve-release-run, resolve-smoke-release are siblings).
