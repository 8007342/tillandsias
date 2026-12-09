<!-- @trace spec:inference-container -->
# inference-container Specification

## Status

status: active

## Purpose

Shared ollama inference container on the enclave network. Forge containers query it via OLLAMA_HOST. Models persist in a host-mounted cache volume. Downloads route through the proxy.
## Requirements
### Requirement: Local LLM inference via ollama
<!-- req-id: 696141ee -->
The system SHALL run an inference container with ollama on the enclave network. Forge containers SHALL access it via `OLLAMA_HOST=http://inference:11434`. The inference container SHALL use the proxy for model downloads.

@trace spec:inference-container

#### Scenario: Forge queries local model
- **WHEN** a forge container runs an ollama query via `OLLAMA_HOST`
- **THEN** the request SHALL reach the inference container over the enclave network
- **AND** the response SHALL be returned to the forge container

#### Scenario: Model download through proxy
- **WHEN** ollama needs to download a model
- **THEN** it SHALL use `HTTP_PROXY`/`HTTPS_PROXY` to route through the proxy container
- **AND** the proxy SHALL allow traffic to ollama.com

### Requirement: Shared model cache
<!-- req-id: d4397d01 -->
Models SHALL be stored in a HOST DIRECTORY (a bind mount, NOT a named Podman volume) at `~/.tillandsias/downloads/models/` (`TILLANDSIAS_HOME/downloads/models`; the legacy `~/.cache/tillandsias/models/` is migrated there once — 2026-09-27, order 1438-pk9j, `host-state-lifecycle`), mounted into the inference container at `/home/ollama/.ollama/models/`.

The distinction is the entire answer to whether `podman system reset` destroys the cache: it does not, because the reset clears Podman's own storage and named volumes and never touches an arbitrary host path. Calling this a "volume" cost an agent a wrong assertion to the operator (803-su4n, secondary finding); the mount is `-v "$HOME/.cache/tillandsias/models:/home/ollama/.ollama/models:rw"` in `scripts/orchestrate-enclave.sh`.

@trace spec:inference-container

#### Scenario: Model persists across restarts
- **WHEN** the inference container is stopped and restarted
- **THEN** previously downloaded models SHALL be available immediately

#### Scenario: Models survive every destructive reset on every platform; only uninstall removes them
- **WHEN** `--reset-state` (SOFT) or, on Linux, `--reset-guest` runs (2026-09-27, `host-state-lifecycle`); on macOS and Windows a HARD `--reset-guest` also keeps them because they are host-side
- **THEN** every downloaded model and the self-installed engine under the model directory SHALL still be present afterwards, with no keep-models variable required
- **AND** on macOS and Windows the model directory SHALL therefore live on the host side at `~/.tillandsias/downloads/models` (`%USERPROFILE%\.tillandsias\downloads\models`), shared into the guest at `/root/.tillandsias/downloads/models` (macOS: the existing virtiofs model-cache share, re-pointed; Windows: the share 1437-3iux measures), never only inside the guest disk
- **AND** `tillandsias --uninstall` SHALL remove the model directory and SHALL say so before doing it
- Pre-fix result: FAILS on macOS `--reset-state` (removed unless `TILLANDSIAS_RESET_KEEP_MODELS=1`) and on Windows (models live inside the distro VHDX, 1182-2vaz); passes on Linux (positive control, pinned by `reset_guest_wipe_paths_exclude_model_cache`).

### Requirement: An operator's existing Lemonade store mounts in place
<!-- req-id: 7c2e9a41 -->
When the host sets `TILLANDSIAS_LEMONADE_STORE` to an existing directory, the launcher SHALL bind-mount that directory read-write at `/home/ollama/.ollama/models/.lemonade` (the lemonade lane's `LEMONADE_ROOT`), AFTER the shared model-cache mount so it overlays that subdirectory. The store keeps a bare-metal lemond's layout: `cache/` is lemond's positional cache_dir (`user_models.json`, `bin/<backend>/`), `hf/hub` the Hugging Face cache (`HF_HOME=$LEMONADE_ROOT/hf`); lemond's config_dir is created fresh as `config/` inside it. The weights SHALL be used in place: the launcher SHALL NOT copy them and SHALL NOT chown the store (the operator owns its ownership). On the gpu-cuda tier the lane's single llama.cpp backend is `cuda`, reused from the store's `cache/bin/llamacpp/cuda` when present. Order 2649-fanc.

@trace spec:inference-container

#### Scenario: The store is mounted only when set and present
- **WHEN** `TILLANDSIAS_LEMONADE_STORE` names an existing directory
- **THEN** the inference run args SHALL carry `-v <store>:/home/ollama/.ollama/models/.lemonade:rw` after the model-cache `-v` and before the image
- **AND** when the variable is unset, empty, or names a missing path, no such mount SHALL appear and the args SHALL be exactly today's
- Pinned by `inference_run_args_mount_the_lemonade_store_only_when_set` (crates/tillandsias-headless).

### Requirement: Inference container lifecycle
<!-- req-id: d4afa160 -->
The inference container SHALL be started on-demand and shared across all projects. It SHALL be stopped on app exit.

@trace spec:inference-container

#### Scenario: Inference auto-start
- **WHEN** a forge container is launched and the inference container is not running
- **THEN** the system SHALL start the inference container on the enclave network

#### Scenario: Inference cleanup on exit
- **WHEN** the Tillandsias application exits
- **THEN** the inference container SHALL be stopped

### Requirement: Inference NO_PROXY covers loopback + enclave peers
<!-- req-id: c99f98c8 -->

The inference container SHALL have `NO_PROXY` (and the lowercase `no_proxy`)
env variable set to a value that includes `localhost,127.0.0.1,0.0.0.0,::1`
plus every enclave-internal peer (`inference,proxy,git-service`). Without this,
ollama's own loopback health probes and peer probes hairpin through the Squid
proxy and fail with `TCP_DENIED/403`, causing model load stalls.

#### Scenario: Ollama boot health probe succeeds
- **WHEN** ollama inside the inference container probes its own listen
  address at startup (`HEAD http://0.0.0.0:11434/` or
  `GET http://127.0.0.1:11434/api/version`)
- **THEN** the Go HTTP client sees the destination match `NO_PROXY`
- **AND** the probe connects directly to ollama's socket (does not traverse the
  proxy)
- **AND** the proxy log records no `HEAD http://0.0.0.0:11434/` or
  `GET http://127.0.0.1:11434/*` denial

#### Scenario: Inference profile has NO_PROXY set
- **WHEN** the host constructs the `podman run` args for the inference
  container
- **THEN** the profile includes `NO_PROXY=localhost,127.0.0.1,0.0.0.0,::1,inference,proxy,git-service`
  (or a superset) as an `-e` arg
- **AND** the lowercase `no_proxy` is set to the same value
- **AND** both are passed to ollama alongside the existing `HTTP_PROXY` /
  `HTTPS_PROXY` entries

> ✅ Resolved 2026-05-31: `build_inference_run_args` now sets
> `HTTP_PROXY=http://proxy:3128`, `HTTPS_PROXY=http://proxy:3128`
> (lowercase variants too), `NO_PROXY`, and `no_proxy` using the
> same derived `enclave_no_proxy()` helper that the forge containers
> use (`localhost,127.0.0.1,0.0.0.0,::1,inference,proxy,git-service`
> plus the configured enclave subnet; default `10.0.42.0/24`).
> Ollama model pulls now route through the Squid proxy with SSL-bump.
> The `inference_profile()` env_vars in
> `container_profile.rs` remain declared but unconsumed by the
> launch path — the args-based encoding in `build_inference_run_args`
> is the canonical path.

### Requirement: Tier-tagged tool-capable model pre-pulls
<!-- req-id: 00556b70 -->

The inference container SHALL pre-pull a tier-tagged set of tool-capable
ollama models bucketed by available CPU/GPU capacity. Tinyllama and
other non-tool-call-supporting models MUST NOT appear in any tier.

| Tier | Trigger                | Model              | Approx size |
|------|------------------------|--------------------|-------------|
| T0   | Always                 | `qwen2.5:0.5b`     | 397MB       |
| T1   | Always                 | `llama3.2:3b`      | 2.0GB       |
| T2   | GPU ≥4GB OR RAM ≥16GB  | `qwen2.5:7b`       | 4.7GB       |
| T3   | GPU ≥8GB OR RAM ≥32GB  | `qwen2.5-coder:7b` | 4.7GB       |
| T4   | GPU ≥16GB              | `qwen2.5:14b`      | 9GB         |
| T5   | GPU ≥32GB              | `qwen2.5-coder:32b`| 20GB        |

T0 and T1 SHALL be pulled at container startup (entrypoint time, not image
build time) so image build stays fast (<30s). The entrypoint pulls them on
first container start; subsequent starts load them from the host directory
bind-mounted at ~/.cache/tillandsias/models/ with zero network latency. T2+ MAY be
pulled at runtime if the host has sufficient capacity; failures SHALL log
"[inference] T<N> pull failed" and continue (not fatal).

This deferred-pull design avoids blocking build on 2-3GB downloads and
sidesteps Squid SSL-bump EOF issues (see: project_squid_ollama_eof.md).

#### Scenario: T0 + T1 pulled on first container start
- **WHEN** the inference container starts for the first time
- **THEN** the entrypoint SHALL pull `qwen2.5:0.5b` (T0) and `llama3.2:3b` (T1)
- **AND** the entrypoint SHALL log "[inference] Pulling T0 ..." and "[inference] T0 ready"
- **AND** after completion, `ollama list` SHALL show both models
- **AND** total startup time SHALL be ≤3 min (typical ~90s on 100 Mbps internet)

#### Scenario: T0 + T1 cached on subsequent starts
- **WHEN** the inference container starts with models already in the cache volume
- **THEN** the entrypoint SHALL skip network pulls
- **AND** the entrypoint SHALL log "[inference] T0 ready (cached)" and "[inference] T1 ready (cached)"
- **AND** startup time SHALL be <5s (no network, pure cache load)

#### Scenario: Higher tiers pulled in background
- **WHEN** the host has GPU detected with ≥8GB VRAM
- **THEN** the entrypoint SHALL pull `qwen2.5:7b` and `qwen2.5-coder:7b`
  in the background
- **AND** ollama SHALL be available for inference while these pull

#### Scenario: Squid manifest-pull EOF is non-fatal
- **WHEN** runtime tier pulls hit the Squid SSL-bump EOF
- **THEN** the entrypoint SHALL log the failure with tier label and
  continue
- **AND** the inference container SHALL stay up serving whatever models
  ARE present (T0 + T1 minimum)

### Requirement: CPU tier-S is the always-available terminal
<!-- req-id: 728d1628 -->

The CPU lane running the T0 model (`qwen2.5:0.5b`) is designated **tier-S**,
the safety terminal. Tier-S SHALL be available on every host regardless of
GPU, NPU, driver, or engine availability, and SHALL NOT be gated on any
device probe.

`spec:inference-policy-router` terminates every fallback chain here. No
change to this spec may remove tier-S or make it conditional.

@trace spec:inference-container

#### Scenario: Tier-S serves when every accelerator is unavailable
- **WHEN** the host has no usable GPU and no usable NPU
- **THEN** the inference container SHALL still serve the T0 model on the CPU
  lane
- **AND** the tier line SHALL still be logged

### Requirement: NPU tier rows are additive and engine-gated
<!-- req-id: fcfdcc61 -->

NPU execution SHALL be described by additional rows that supplement, and never
replace, the T0–T5 rows above. A host with a usable NPU still resolves a
T-row for its container-resident CPU/GPU lane.

| Row | Trigger | Model class | Ceiling |
|-----|---------|-------------|---------|
| N1  | `spec:accel-capability-probe` reports an NPU with `usable: true` AND device-visible memory ≥8GB | ≤4B-parameter instruct model, graph-compiled, INT4/INT8 | engine-declared context ceiling |
| N2  | `usable: true` NPU AND device-visible memory ≥16GB | ≤8B-parameter instruct model, graph-compiled, INT4 | engine-declared context ceiling |

Binding rules for the N rows:

1. An N row SHALL only be selected when the capability probe reports that NPU
   `usable: true`. A present-but-unusable NPU SHALL select no N row.
2. N rows name a **model class** (parameter ceiling plus quantization), not an
   ollama tag, because NPU engines consume graph-compiled artifacts rather
   than ollama manifests.
3. N rows SHALL NOT be attempted on the `ollama` engine kind. Ollama cannot
   use any NPU; the N rows belong to the `llama-server` or
   `host-native-sidecar` kinds of `spec:inference-engine-slots`.
4. No row above 8B parameters SHALL be added until an engine lane demonstrates
   it. The 8B parameter and 8K context ceilings reflect what the Intel NPU
   OpenVINO GenAI lane supports today; an engine that declares a larger
   context (for example the XDNA2 FastFlowLM lane) may exceed the context
   ceiling but not the parameter ceiling.
5. N-row selection SHALL be a no-op that logs and continues when no NPU is
   present, exactly as the T-row logic degrades.

@trace spec:inference-container

#### Scenario: Usable NPU with 16GB unified memory selects N2
- **WHEN** the capability probe reports an NPU with `usable: true` and a
  device-visible pool of 16GB
- **AND** the active slot is a `llama-server` or host-native sidecar kind
- **THEN** the N2 row SHALL be eligible
- **AND** the T-row for the CPU/GPU lane SHALL remain resolved unchanged

#### Scenario: Present-but-unusable NPU selects no N row
- **WHEN** an accel device is enumerated but reported `usable: false`
- **THEN** no N row SHALL be selected
- **AND** the container SHALL start normally on its T row

#### Scenario: N rows are never attempted on ollama
- **WHEN** the active engine kind is `ollama`
- **THEN** no N row SHALL be attempted

### Requirement: Tier classification logged once at boot
<!-- req-id: 5eb4ae46 -->

On startup the inference entrypoint SHALL log a single line summarizing
which tier was selected for runtime pulls based on detected CPU/GPU/RAM,
e.g. `[inference] tier=T1 (CPU only, 16GB RAM)` or
`[inference] tier=T3 (GPU 8GB)`. The tier label SHALL match the T0–T5
table above.

The entrypoint SHALL additionally log exactly one `npu=` line next to the
`tier=` line on every boot, whether or not an NPU is present, so an operator
reading `podman logs` can tell the difference between "no NPU", "NPU present
but not passed through", and "NPU present and usable". The line SHALL name
the resolved driver and device node when one is visible, and the
`unusable_reason` when the device is present but unusable, e.g.
`[inference] npu=none`, `[inference] npu=amdxdna:/dev/accel/accel0 usable=false reason=engine-missing`,
or `[inference] npu=intel_vpu:/dev/accel/accel0 usable=true`.

@trace spec:inference-container

#### Scenario: User reading the log knows what got pulled
- **WHEN** an operator runs `podman logs tillandsias-inference | head`
- **THEN** they SHALL see one `tier=` line that maps to the table
- **AND** subsequent `[inference] T<N> ...` lines correspond to that
  tier or below

#### Scenario: NPU state is legible on every boot
- **WHEN** an operator runs `podman logs tillandsias-inference | head`
- **THEN** they SHALL see exactly one `npu=` line
- **AND** on a host with no accel device that line SHALL read
  `[inference] npu=none`
- **AND** on a host with a device passed through it SHALL name the driver and
  device node

### Requirement: The engine behind the endpoint is a slot
<!-- req-id: b08a752e -->

The inference container is one engine slot behind the enclave inference
endpoint, not the endpoint itself. `spec:inference-engine-slots` governs which
engine is bound, the descriptor a slot declares, and the host-native sidecar
lane. `spec:accel-capability-probe` governs what devices exist and whether
they are usable. `spec:inference-policy-router` governs which slot and tier
serve a given request.

The `OLLAMA_HOST=http://inference:11434` consumer contract stated above
SHALL remain valid regardless of which slot is bound.

@trace spec:inference-container

#### Scenario: Consumer contract survives an engine change
- **WHEN** the active engine slot changes
- **THEN** `OLLAMA_HOST=http://inference:11434` SHALL still resolve for forge
  containers

### Requirement: The WSL2 Vulkan opt-in keeps small models' decode on the CPU
<!-- req-id: 80b3dfd5 -->
<!-- order: 1647-fb52 (793-a8e7 S3) -->
On the WSL2 Vulkan opt-in lane (`TILLANDSIAS_INFERENCE_TIER=gpu-vulkan`), the
inference container SHALL pin every local model below the decode floor to the
CPU at start (`PARAMETER num_gpu 0`, re-created under the model's own name) and
SHALL record each pin. ollama cannot split a model by phase (measured on
yolanda 2026-10-12: with `num_gpu=0` prefill falls to CPU speed), so the
per-phase policy is applied per model. The floor is the host's measured decode
crossover, `all` when the CPU won at every size, else 3 billion parameters,
PROVISIONAL until a host measures. On any other tier the container SHALL
restore every recorded pin and remove the record, so an opt-out leaves no
residue. A model already carrying the operator's own `num_gpu` SHALL be left
alone. A model pulled while the container runs is pinned at the next start.
The capability envelope SHALL state the floor the engine enforces
(`accel_decode_floor_b`, `accel_decode_floor_source`, with
`accel_decode_dev=gpu`) on that lane, so agents choosing models read what
the engine does; `accel_decode_crossover_b` keeps reporting only what was
measured.

@trace spec:inference-container

#### Scenario: Opting out leaves no residual pin
- **WHEN** the container starts on any tier other than `gpu-vulkan` after a
  `gpu-vulkan` start pinned models
- **THEN** every pinned model SHALL be restored from its own modelfile minus
  `num_gpu`, with no `num_gpu 0` left and its other parameters intact
- **AND** the pin record SHALL be removed
- RETIRED by 2719-psdf: the ollama daemon and its decode-floor pin are gone
  from the inference image (Lemonade is its only server); the fixture and gate
  step 840-1647-fb52 were removed with it. A Lemonade-shaped replacement is open
  spec debt.

#### Scenario: A stalled GPU runner is ended and its model quarantined to the CPU
<!-- order: 1648-gy9z (793-a8e7 S4) -->
- **WHEN** on the `gpu-vulkan` lane a llama-server runner's `/slots` reports
  `is_processing` with no change in progress for the stall threshold (120 s)
  and exactly one model is GPU-resident
- **THEN** the in-container watchdog SHALL kill that runner (the request fails
  with an error instead of hanging), pin the model `num_gpu 0` in the same pin
  record, and log one `gpu-stall:` line; an opt-out restores it like any pin
- **AND** a runner whose `/slots` cannot be fetched or parsed, or a stall that
  cannot be attributed to one GPU model, SHALL be logged `watchdog blind:` and
  left alone, never killed
- **AND** `OLLAMA_LOAD_TIMEOUT=2m` bounds a stalled model load on that lane
- RETIRED by 2719-psdf with the ollama daemon (the watchdog read its runners);
  the fixture and gate step 850-1648-gy9z were removed with it. The measured hang (793-a8e7: a cold qwen2.5:3b load stuck
  at 40% prefill for over 9 minutes) was not reproduced in 8 cold loads on
  yolanda 2026-10-12.


## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus:enclave-isolation` — Verify inference container is enclave-only with no external network access
- `litmus:inference-readiness-probe-shape` — Verify the stack uses container health plus a forge-side `/api/version` probe
- `litmus:inference-engine-slot-boundary-shape` — Verify the NPU tier rows, the tier-S terminal, and the host-native sidecar isolation clauses have not been weakened

Gating points:
- CPU tier-S (T0 on CPU) is unconditional and present in the spec
- NPU rows N1/N2 are additive, probe-gated, and never attempted on the ollama engine kind
- Exactly one `npu=` line is logged at boot alongside `tier=`
- Container named `tillandsias-inference` starts from `tillandsias-inference` image
- Container attaches to `tillandsias-enclave` network only; no default bridge access
- Container exposes the friendly alias `inference` on the enclave network
- ollama listens on `http://127.0.0.1:11434` (localhost only, not accessible from forge)
- Forge containers reach ollama via proxy at `http://ollama-proxy:3128` with `OLLAMA_HOST=http://inference:11434`
- GPU tier detection runs on startup and logs `tier=<none|low|mid|high|ultra>`
- T0 models baked into image; T1+ models pulled on demand
- No outbound network access to ollama.ai or huggingface (air-gapped)

## Sources of Truth

- `cheatsheets/runtime/local-inference.md` — Local Inference reference and patterns
- `cheatsheets/runtime/container-gpu.md` — Container GPU reference and patterns
- `docs/memory/project_squid_ollama_eof.md` — Squid 6.x SSL-bump EOF workaround justification (deferred model pulls avoid EOF)

## Observability

Annotations referencing this spec can be found by:
```bash
grep -rn "@trace spec:inference-container" src-tauri/ scripts/ crates/ images/ --include="*.rs" --include="*.sh"
```
