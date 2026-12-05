# Proposal — enclave-lemonade-linux

Packets: `2555-xx2m` (Lemonade lane in the inference container),
`2556-3w7t` (embedding model for Local Experts, chosen by measurement),
`2557-9tjn` (guard against load/evict churn on a shared GPU).

## Why

Operator direction, 2026-12-01: Lemonade runs well on Windows and macOS as an
abstraction layer over several backends. Linux should get the same layer, by
turning the ollama inference container into a Lemonade container that keeps
ollama and adds the llama.cpp backends (CPU, Vulkan, ROCm). The forge routers
(OpenCode's hybrid router, from 2550-lrtr) and Local Experts should wire to it
with no Linux-specific code, because they already read `TILLANDSIAS_LEMONADE_URL`.

Further operator rulings from the same session:

- Pi and OhMyPi stay local-only. Only OpenCode has the hybrid local+cloud router.
- Addresses are names: `localhost`, `inference`. A user-facing default never
  names `127.0.0.1`.
- Local model servers are reachable on the private enclave only. The host
  reaches them only over socket channels (`podman exec`, unix socket, vsock),
  never over a published TCP port.

## What changes

- The inference image ships Lemonade Server 2026.48.3. It is the "embeddable"
  build, pinned by sha256. lemond runs beside ollama, listens on the enclave at
  `inference:13305` and publishes nothing to the host. It installs its backends
  into the model volume on demand, and verifies each one against its own sha256
  table.
- The launcher sets `TILLANDSIAS_LEMONADE_URL=http://inference:13305/api/v1` on
  every forge, unless a tray has dialed the host Lemonade relay. A dialed relay
  means Windows with its host NPU and GPU lanes; that forge keeps its relay.
- The Local Experts embedding model is chosen by recall measured on this
  project's spec corpus. The table is recorded in the benchmark cheatsheet.

## Not changed

- ollama stays on `inference:11434`, with every current consumer.
- The Windows relay path (2456-lrly) is unchanged.
