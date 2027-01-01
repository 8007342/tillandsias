# Tasks — retire-ollama-from-inference-image

Draft only. Nothing here starts until the operator rules on the proposal's open questions.

## 0. Ruling [2719-psdf]

- [ ] 0.1 Operator rules: go / park; name map vs Lemonade ids; fate of :11434
- [ ] 0.2 Live check: lemond's ollama-compatible routes on a built image with a GPU (tags, ps, chat, embeddings)

## 1. Forge model-name contract on :11434 (first)

- [ ] 1.1 Delta spec for the :11434 contract (name map or Lemonade ids)
- [ ] 1.2 Implement it; forge OpenCode provider, `OLLAMA_HOST` profile env, tellme / tillandsias-models / tillandsias-services, lib-local-models, startup-context resolve models through it
- [ ] 1.3 Litmus: a forge asks for a model by its current name and gets the Lemonade-served model

## 2. GPU-residency checks on Lemonade

- [ ] 2.1 accel_probe and the gpu_queue arbiter read Lemonade's loaded-models view, not ollama `/api/ps`
- [ ] 2.2 gpu-stall-watchdog.sh reads the same view
- [ ] 2.3 forge-experts-teardown GPU-residency steps rewritten against Lemonade (not dropped)

## 3. Consumer migration (one PR each, or small groups)

- [ ] 3.1 TILLANDSIAS_INFERENCE_ENGINE (engine_slots + entrypoint.sh)
- [ ] 3.2 OLLAMA_* in build_inference_run_args
- [ ] 3.3 Readiness probe (headless main.rs `/api/version`) and policy hint text
- [ ] 3.4 macOS vsock forwarder (host_vsock_forward.rs, vsock_server.rs, control-wire)
- [ ] 3.5 Local Experts / embeddings (semantic_expert.rs, experts_probe, lib-embed-endpoint.sh, lib-experts-probe.sh)
- [ ] 3.6 llama-server.Caddyfile front on :11434
- [ ] 3.7 Scripts: inference-engine-parity-smoke.sh, orchestrate-enclave.sh, dev-inference-ensure.sh, configure-ollama.sh, local-delegate.sh, bench-*.sh, scripts/lua/test-inference.lua and the other Lua tests
- [ ] 3.8 Inference litmus family rewritten to the Lemonade-only shape and green

## 4. Remove ollama (last)

- [ ] 4.1 Drop `ollama serve` from entrypoint.sh; lemond is the supervised main process
- [ ] 4.2 Drop the ollama binary from images/inference/Containerfile
- [ ] 4.3 Update specs inference-container and inference-engine-slots; cheatsheets with provenance
- [ ] 4.4 Closure: grep for "ollama serve" and OLLAMA_DEBUG under images/inference, crates and scripts returns nothing
