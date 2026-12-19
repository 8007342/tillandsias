# Proposal — retire-ollama-from-inference-image

Packet: `2719-psdf` (p3, debt). **Status: DRAFT for the operator to rule on. No code.**
The shelved code draft is on `work/2719-psdf` (887f6a63f). This change does not touch it.

## Why

`images/inference/entrypoint.sh` still starts `ollama serve` as the supervised main
process, and Lemonade (`lemond`) runs beside it. Two supervised servers make it
harder to tell which one answered a request, or which one died.

### What we gain

- **Clarity.** One server answers inference requests, so diagnosis is simpler.
- **One fewer supervised process** in the inference container.
- **Memory: almost nothing.** Measured by the coordinator on macuahuitl inside
  `tillandsias-inference` v56.12.7.4 (Lemonade 2026.50.5 CUDA, three models resident,
  idle): `ollama serve` VmRSS **22.9 MB**, lemond 30.9 MB, llama-server ×3 at
  1.00, 1.34 and 7.58 GB. Removing ollama saves about 23 MB next to roughly 10 GB of
  resident models. Memory is not a reason to do this.

### What breaks — first and foremost

**Forges still ask for ollama model names on `inference:11434`, and Lemonade's model
ids are different.** OpenCode's provider (`config-overlay/opencode/config.json`,
`baseURL http://inference:11434/v1`), `OLLAMA_HOST=http://inference:11434` in the
forge profile (`container_profile.rs`), the forge model CLIs and Local Experts all
resolve models by ollama names such as `qwen3:4b`. If the ollama daemon goes away,
model lookup in the forge breaks, even if lemond answers the ollama-compatible routes.
(Those routes were only seen in lemond's route table. They have not been tested on a
live image or GPU.)

The second break: the GPU-residency checks (`accel_probe` `/api/ps`, the gpu_queue
arbiter's ollama listing, the forge-experts-teardown litmus steps,
`gpu-stall-watchdog.sh`) read ollama's `/api/ps`. Nothing replaces them yet.

**This is NOT a port.** The contract on :11434 changes, and many consumers have to
move before the daemon can go. The shelved draft was a -4714-line change. It deleted
6 inference litmus files and 3 fixtures, and dropped the GPU-residency steps with no
replacement. That is why it was shelved.

## What changes (if approved)

1. **Change the forge model-name contract on :11434 first.** Either a name map
   (ollama name → Lemonade id) served on :11434, or forges ask for Lemonade ids
   directly. The operator chooses which (see the open questions).
2. **Replace the GPU-residency checks with Lemonade equivalents** (Lemonade's
   loaded-models/health view) in accel_probe, gpu_queue, the watchdog and the litmus.
3. **Move each :11434 / ollama consumer over**, one at a time (list in design.md).
4. **Remove ollama last:** the binary, `ollama serve` in entrypoint.sh, `OLLAMA_*`
   env, and the specs `inference-container` and `inference-engine-slots`.

## Impact

- Specs: `inference-container`, `inference-engine-slots`, `forge-environment-discoverability`,
  `reverse-proxy-internal` (each mentions ollama or :11434).
- Code and scripts: see the consumer inventory in design.md.
- Litmus: the inference family, forge-experts-teardown, macos-vsock closure,
  zen-default-with-ollama.
- Platforms: the macOS vsock forwarder relays `inference:11434`. Windows Local
  Experts already went through ollama-vs-Lemonade resolution (`lemonade_lane.rs`).

## Open questions for the operator

1. Is clarity plus about 23 MB worth a multi-PR migration across tray, forge, macOS
   and litmus? Or should the packet be parked (p3) until Lemonade is the only engine
   anyway?
2. Contract: a name map on :11434, or do forges switch to Lemonade ids (and to
   :13305)? Does :11434 stay as a port at all?
3. Model pulls: who does what `ollama pull` does today (`tillandsias-models`,
   `configure-ollama.sh`, model preload policy)? Lemonade's pull, with which pins?
4. Is lemond's ollama-compatible surface (`/api/tags`, `/api/ps`, `/api/chat`,
   embeddings) good enough to rely on? It needs a live image + GPU run to confirm.
5. Embeddings: Local Experts (`semantic_expert.rs`, `lib-embed-endpoint.sh`) default
   to `inference:11434`. Do they move in the same change or a separate one?
6. Can 6 litmus files be deleted, or must each be rewritten to the Lemonade-only shape
   (what the packet's exit criteria ask for)?
