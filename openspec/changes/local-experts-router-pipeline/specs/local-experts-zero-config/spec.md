# local-experts-zero-config

@trace order:2778-66qw, order:2773-wubi, order:2778-ui63, order:2778-47r5, order:2778-a7pq, order:2778-2fby

## ADDED Requirements

### Requirement: ZC-1 — Limits are measured at runtime, never configured per host
At launch, the host-side Local Router SHALL derive model size, quantisation,
context and parallelism for the main lane and for Local Experts from measured
RAM, VRAM, iGPU, NPU, Metal and the models already loaded, and SHALL re-derive
them when any of those change. No host name and no fixed per-host limit SHALL
enter the decision. A floor SHALL refuse any placement that would leave less
than ROUTE-4's headroom, so that no rung causes swap. (2773-wubi R1.)

#### Scenario: two hosts, one binary, different rungs
- **WHEN** the same release starts on a 16 GB CPU-only laptop and on a host with an A5000 and large RAM
- **THEN** each derives its own rung and limits from measurement, and neither reads a host name

#### Scenario: memory changes
- **WHEN** the main lane loads a larger model after Experts started
- **THEN** the Experts rung is re-derived and drops, by name, rather than the main model being refused

### Requirement: ZC-2 — The main model comes first
Local Experts SHALL take only the resources that remain after the main lane's
model, and SHALL never block or evict it. (2773-wubi R2.)

#### Scenario: Experts give way
- **WHEN** the main lane needs memory an Experts model holds
- **THEN** the Experts model is unloaded and the Experts rung drops by name

### Requirement: ZC-3 — Placement by measured speed, behind the output-agreement probe, with one engine per vendor
On a host with several devices, each model SHALL be placed on the device with
the best measured speed for its role, after the main model's placement. A device
SHALL be used only after the output-agreement probe passes: several repeated
inferences compared with the CPU (cosine for embeddings, exact match at
temperature 0 for chat), falling back by name on NaN, mismatch or device-lost.
The engine SHALL follow the vendor: Intel NPU through OpenVINO, AMD NPU through
FastFlowLM, Apple through Metal llama.cpp, NVIDIA through CUDA, other GPUs
through Vulkan llama.cpp, CPU through llama.cpp. Devices SHALL be delivered to
the inference container according to the device found, not only a ROCm tier.
(2773-wubi R3; 2656-qc8s.)

#### Scenario: iGPU+dGPU
- **WHEN** a host has an NVIDIA dGPU and an AMD iGPU (lenovinha's class)
- **THEN** the main model goes to the dGPU, the embedder to the faster of iGPU and CPU as measured, and the iGPU is used only after its probe passes

#### Scenario: a device that fails late
- **WHEN** an NPU passes its first two probe inferences and returns NaN on the third
- **THEN** the NPU is not used, and the rung reports `probe-failed` naming the NPU and falls back to the CPU

### Requirement: ZC-4 — Always working: a named rung on every host
Every hardware class SHALL have a rung, down to `excerpts` (embedder-only cited
excerpts on the CPU), and the active rung SHALL be reported by name in the
answer metadata and the tray status. Ladder, highest first: `explain-large`,
`explain-small`, `excerpts`, `excerpts-lexical`. A rung that is unavailable
SHALL carry a typed reason from the closed set `needs-download`,
`licence-not-accepted`, `does-not-fit`, `would-evict-main`,
`device-not-delivered`, `engine-missing`, `probe-failed`, `probe-pending`,
`busy`, `embedder-unavailable`, each with a remedy. (2773-wubi R4.)

#### Scenario: the smallest host
- **WHEN** a host can hold the embedder but no explainer beside the main model
- **THEN** Experts answer at rung `excerpts`, and `explain-small` is reported unavailable with `does-not-fit`

#### Scenario: a rung's reason is typed
- **WHEN** a Mac's host Lemonade serves no embedder
- **THEN** the status names `embedder-unavailable` with a remedy, never an untyped error

### Requirement: ZC-5 — The benchmark guard is not a product limit
The one-benchmark-agent-per-host rule of 2772-mp9f SHALL apply to measurement
runs only, and SHALL NOT limit parallelism or model count in the product.
(2773-wubi R5.)

#### Scenario: a large host runs in parallel
- **WHEN** a host's measurement admits two Experts requests in parallel beside the main model
- **THEN** both run, unconstrained by the benchmark rule

### Requirement: ZC-6 — Acceptance runs
The change SHALL be accepted on three recorded runs:
(a) a tiny coding model on a fixed set of small real repo tasks judged by
their tests, in three arms (alone; with Experts; a larger local model alone),
the set and margins fixed before the run;
(b) 2772-mp9f's set through the whole pipeline against that host's best single
model, reporting v1/v2 scores, latency (new-excerpt and follow-up apart) and
peak RAM;
(c) a stock tray launch with zero settings per host class (16 GB laptop, Mac,
Windows, iGPU+dGPU, A5000/large RAM), each reporting its active rung, with no
swap and the main model not evicted.

#### Scenario: pipeline vs best single model
- **WHEN** run (b) completes on a host
- **THEN** its record shows the pipeline's v2 score at least the best single model's, and the latency and RAM of both

#### Scenario: zero-settings launch
- **WHEN** run (c) launches the released tray on a host class with no settings changed
- **THEN** Local Experts answer, the active rung is named, and no swap or main-model eviction is recorded
