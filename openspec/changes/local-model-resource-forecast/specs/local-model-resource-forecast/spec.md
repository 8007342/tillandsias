## ADDED Requirements

### Requirement: The tray keeps one residents ledger across local engines

`gpu.status` SHALL list every model resident on the host's GPU across ollama,
Lemonade and the warm image engine, each with its engine and kind.
`gpu.unload_model` SHALL unload a resident of either LLM engine through the
GPU ticket queue, and SHALL refuse a forge caller's unload of a Lemonade
model with `host_only`.

@trace order:2568-w65c

#### Scenario: Both engines hold a model
- **WHEN** an embedder is loaded in Lemonade and a chat model in ollama
- **THEN** `gpu.status` lists both, with engine `lemonade` and `ollama`

#### Scenario: A forge asks to unload a Lemonade model
- **WHEN** a forge calls `gpu.unload_model` for a Lemonade resident
- **THEN** the call is refused with `host_only` and the model stays loaded

### Requirement: An integrated GPU's free memory counts shared memory less a display reserve

On an integrated GPU the free figure SHALL be carveout left plus GTT left,
the GTT share capped by `MemAvailable`, less a display reserve. A discrete GPU
SHALL report VRAM total minus used. The display reserve SHALL be the larger
of 2 GiB and 10% of carveout + GTT (Q2 of 2568-tj5m, ratified 2026-12-18,
operator, coordinator session).

@trace order:2568-rnzy

#### Scenario: A model loads on an iGPU
- **WHEN** a model loads into GTT on an integrated GPU
- **THEN** the reported free memory falls by about the model's size
- **AND** it never exceeds `MemAvailable` minus the display reserve

### Requirement: A model load that would evict is spaced and can be held

An evicting load (model not resident, pool full) SHALL wait for the
per-device floor and SHALL be held while the churn breaker is tripped. A held load SHALL be answered with a reason and
`retry_after_seconds`. A load that fits free memory, or of a resident model,
SHALL NOT be limited. Floor and breaker values are provisional (20 s,
3 in 60 s) pending research (Q3 of 2568-tj5m, not ratified).

@trace order:2568-ghcn

#### Scenario: Two clients alternate models on one slot
- **WHEN** two clients alternate two models on a single-slot pool
- **THEN** evicting loads are at least the floor apart
- **AND** after the churn threshold the newest lane is answered busy with a retry time

#### Scenario: A load that fits
- **WHEN** a load fits a free slot
- **THEN** it is admitted at once and not counted toward the floor

### Requirement: The babysitter only holds or spaces model requests

The babysitter SHALL act on model requests only by holding or spacing them.
It SHALL NOT kill work and SHALL NOT route a local request to the cloud.

@trace order:2568-ghcn

#### Scenario: The device is churning
- **WHEN** the churn breaker is tripped and a lane sends another evicting load
- **THEN** the request is held with a retry time and no running work is stopped

### Requirement: An agent can ask for a forecast before a heavy model job

`gpu.forecast` SHALL answer, without changing host state, whether a model
fits, which residents it would evict, how long it would wait, the expected
load time and throughput, a confidence of measured, interpolated or unknown,
and the table rows it used. It SHALL sample on the call.

@trace order:2568-tyqn

#### Scenario: Forecast with a full slot
- **WHEN** an agent forecasts a model while another model fills the slot
- **THEN** the answer names the resident it would evict and the expected load time with its basis
- **AND** a following `gpu.load_advice` sees the same admission state as before the forecast

### Requirement: The tray shows per-device model resources and why it held a request

The tray SHALL show, per GPU device, the resident models, used and free
memory against its budget, and the recent load/evict rate, and SHALL say
when it held a request and why. Per the operator's Q1 direction
(2026-12-18) monitoring combines a non-intrusive always-on monitor with
real-time checks, exported over OpenTelemetry for long-term patterns; the
mechanism is pending sourced research, and until it is designed the tray
SHALL NOT poll on a timer.

@trace order:2568-fb9c

#### Scenario: A request is held
- **WHEN** the load admission holds a request
- **THEN** the tray shows the device, the reason and the retry time
