# Design — retire-ollama-from-inference-image

Draft for the operator to rule on. No code.

## Context

Today the inference container runs two servers: `ollama serve` (supervised main
process, enclave `inference:11434`) and lemond (`inference:13305`, unpublished),
which manages llama-server backends. Forges and the tray talk to :11434 with ollama
model names and ollama's API (`/api/ps`, `/api/tags`, `/api/version`).

## Goals / Non-goals

- Goal: one supervised inference server (lemond), so it is clear which server
  answered or died.
- Non-goal: memory savings. Measured on macuahuitl (v56.12.7.4): ollama 22.9 MB RSS
  vs lemond 30.9 MB and llama-server 1.00 / 1.34 / 7.58 GB.
- Non-goal: a mechanical port. The :11434 contract changes, and that change goes first.

## Decision: order of migration

1. **Model-name contract on :11434.** Option A: a name map (ollama name → Lemonade
   id) served on :11434, so forges change nothing at first. Option B: forges ask for
   Lemonade ids, and :11434 is retired or kept only as an alias. A is less disruptive.
   B is simpler in the end. The operator chooses.
2. **GPU-residency checks** move to Lemonade's loaded-models view before anything
   that reads `/api/ps` loses its server.
3. **Consumers** move one at a time. Each move keeps its litmus green.
4. **ollama is removed last**, once a grep shows no reader left.

## Consumer inventory (:11434 and ollama)

The coordinator's list, checked by `grep -rn 11434` and `grep -rni ollama` on
work/2711-dsgn after merging linux-next (2026-12-09):

| Consumer | Where | Reads |
|---|---|---|
| TILLANDSIAS_INFERENCE_ENGINE | `crates/tillandsias-headless/src/engine_slots.rs`, `images/inference/entrypoint.sh` | ollama vs llama-server choice |
| entrypoint | `images/inference/entrypoint.sh` | starts `ollama serve` |
| OLLAMA_* run args | `build_inference_run_args` (headless) | OLLAMA_DEBUG and friends |
| parity smoke | `scripts/inference-engine-parity-smoke.sh` | :11434 |
| Lua test | `scripts/lua/test-inference.lua` | :11434 |
| enclave orchestration | `scripts/orchestrate-enclave.sh` | :11434 |
| accel probe | `crates/tillandsias-headless/src/accel_probe.rs` | `/api/ps` |
| readiness probe | `crates/tillandsias-headless/src/main.rs` | `/api/version` |
| macOS vsock forwarder | `crates/tillandsias-vm-layer/src/host_vsock_forward.rs`, `crates/tillandsias-headless/src/vsock_server.rs`, `crates/tillandsias-control-wire/src/lib.rs` | relays `inference:11434` |
| gpu_queue arbiter | `crates/tillandsias-headless/src/gpu_queue.rs` | ollama model listing |
| inference litmus | `openspec/litmus-tests/litmus-inference-*.yaml` (engine-parity, llama-server-lane, engine-slot-boundary, model-preload-policy, readiness-probe), `litmus-async-inference-launch-entrypoint-shape`, `litmus-forge-experts-teardown-ephemeral` (GPU-residency steps) | :11434, `/api/ps` |

**Missed by the original list (found by the grep):**

| Consumer | Where | Reads |
|---|---|---|
| Forge OpenCode provider | `images/default/config-overlay/opencode/config.json` | `baseURL http://inference:11434/v1`, ollama names |
| Forge profile env | `crates/tillandsias-core/src/container_profile.rs` | `OLLAMA_HOST=http://inference:11434` |
| Forge model CLIs and libs | `images/default/cli/{tellme,tillandsias-models,tillandsias-services}`, `images/default/lib-local-models.sh`, `lib-common.sh`, `lib-inference-state.sh`, `lua/inference-state.lua`, `lua/startup-context.md.tmpl`, `cli/tiers/models.ollama.tsv`, `forge-welcome.sh`, `entrypoint-forge-opencode*.sh`, `config-overlay/mcp/{lib-dev-env,project-info}.sh` | ollama names / :11434 |
| Local Experts and embeddings | `crates/tillandsias-plan/src/{semantic_expert,experts_probe,context_pack,pipeline,spec}.rs`, `images/default/lib-embed-endpoint.sh`, `lib-experts-probe.sh` | default `inference:11434` |
| GPU stall watchdog | `images/inference/gpu-stall-watchdog.sh` | `/api/ps` on loopback 11434 |
| llama-server front | `images/inference/llama-server.Caddyfile` | serves :11434 for the llama-server lane |
| Inference Containerfile | `images/inference/Containerfile` | installs ollama |
| Policy hint | `crates/tillandsias-policy/src/main.rs` | "reachable on inference:11434" |
| Network test | `crates/tillandsias-headless/tests/network_validation.rs` | :11434 |
| Scripts | `scripts/{dev-inference-ensure,configure-ollama,local-delegate,bench-accel-lane,bench-inference-floor,record-expert-accuracy,test-macos-vsock-inference-closure}.sh` and Lua tests under `scripts/lua/` (check-local-expert-health, test-dev-inference-lane, test-embed-endpoint-derivation, test-local-models-launcher, test-warm-tier-model, …) | :11434 / ollama |
| More litmus | `litmus-macos-vsock-inference-closure.yaml`, `litmus-zen-default-with-ollama-shape.yaml` | :11434 / ollama |
| Windows tray | `crates/tillandsias-windows-tray/src/{wsl_lifecycle,wslconfig_ensure}.rs` | ollama mentions (check during migration) |
| Specs and cheatsheets | `openspec/specs/{inference-container,inference-engine-slots,forge-environment-discoverability,reverse-proxy-internal}`, many `cheatsheets/runtime/*` | describe ollama on :11434 |

Note: the Caddyfile already serves :11434 in front of llama-server for the
llama-server lane. That front may be the natural place for the Option A name map.

## Risks

- lemond's ollama-compatible routes have only been seen in its route table, not
  tested live. The plan relies on them only after task 0.2.
- Dropping the GPU-residency checks without a replacement would hide GPU leaks after
  forge teardown. That is why section 2 must come before section 4.
- The work crosses platforms: the macOS vsock relay and Windows Local Experts.
