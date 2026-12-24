# local-resource-telemetry delta

@trace order:3073-rarb

## ADDED Requirements

### Requirement: loads, unloads, leases and admissions emit OpenTelemetry spans

The host runtime SHALL emit one span for each of: an admission
(`arbiter.admission`, request received to granted or refused), a lease
(`arbiter.lease`, grant to end), a model load (`arbiter.model.load`), a
model unload (`arbiter.model.unload`) and a restore (`arbiter.restore`). A
load or unload span SHALL carry the model's name token, the `ctx_size`, the
device, the duration, and the GPU memory free and the RAM available before
and after. A lease span SHALL carry its class, kind, minutes asked, time
held, renewals and end reason. An admission span SHALL carry its class,
kind, outcome, queue position at entry, wait and reason. Loads and unloads
that the arbiter did not cause (the role preload, the Local Router) SHALL
emit the same load and unload spans. (order 3073-rarb)

#### Scenario: a window is visible afterwards

- **WHEN** a lease displaces one model, loads another, is held and is
  released
- **THEN** one admission span, one lease span, two unload spans, two load
  spans and one restore span exist, each with its duration
- **AND** the load spans carry memory figures before and after

#### Scenario: a preload is measured too

- **WHEN** the host preload loads a profile model at start
- **THEN** an `arbiter.model.load` span records the model, `ctx_size` and
  load time

### Requirement: throughput, memory, queue wait and lease duration are metrics

The host runtime SHALL record: decode throughput in tokens per second by
model, `ctx_size` and device; load time by model, `ctx_size` and device; GPU
memory free and RAM available before and after each load and unload; queue
wait by class and kind; lease duration by class, kind and end reason; and
studio time per image by workflow digest and step count. `ctx_size` SHALL
take only the step values of the policy file. A figure that could not be
read SHALL be absent with a reason, never zero. Measured rows SHALL be
usable by `gpu.forecast`, whose table SHALL gain a context column.

> Measured 2026-12-23 on the coordinator host, by hand: 2.3 tokens per
> second for an 8B Q8 model loaded into a full GPU; about 7 against about 19
> for one 14B Q8 model at contexts 32768 and 8192; 423 s per final image.
> None of these was recorded by the system.

#### Scenario: the same model at two contexts

- **WHEN** one model has served turns at `ctx_size` 8192 and at 32768
- **THEN** the throughput metric has two series for it, one per context
- **AND** `gpu.forecast` for that model answers a different speed for each

#### Scenario: a model called directly

- **WHEN** a leased model is called by its holder without the forge router
- **THEN** its throughput is still recorded against the lease's model and
  `ctx_size`

### Requirement: telemetry carries no prompt content

No span, metric or event of this capability SHALL carry a prompt, a reply,
workflow text, or a file name from a checkout. Every event SHALL pass the
closed allowlist of `tillandsias-metrics::curated`: counts, booleans, enums
and short tokens only. A model SHALL be named by its token and a workflow by
its digest. An event with a field outside its allowlist SHALL be refused
with a typed reason, never dropped silently and never passed on.

#### Scenario: a text field is refused by name

- **WHEN** an `arbiter.lease` event arrives with a `prompt` field
- **THEN** it is refused with the text-field reason and nothing is recorded

#### Scenario: a studio job is named by digest

- **WHEN** a studio job's time per image is recorded
- **THEN** the record carries the workflow's digest and step count, and not
  its path or its prompt text

### Requirement: policy values are data with a recorded basis

Every value the arbiter decides by (context steps and margin, class order,
longest lease, `starve_after`, `fair_window`, backoff base and cap) SHALL be
read from one policy file beside `job_classes.toml`, and each SHALL carry
its basis: `ratified` with the ruling's date, `measured` with the roll-up it
came from, or `proposed`. The arbiter SHALL NOT use a `proposed` value for
preemption or fairness before the telemetry of this capability is being
recorded on that host.

#### Scenario: a proposed value is visible as such

- **WHEN** an agent reads the `leases` block of `gpu.status` on a host whose
  fairness values are not ratified
- **THEN** the block marks those values `proposed`

### Requirement: a local model may propose policy changes and may not apply them

In a later phase a local model MAY read the roll-ups of this capability, and
never raw events, and propose a change to the policy file. A proposal SHALL
name the parameter, its present and proposed value, the roll-up rows it
rests on and the effect it expects. A proposal SHALL be a record on the
host, counted in `gpu.status`, and SHALL expire when not accepted. No
proposal SHALL change the policy file, a lease or a queue without the
operator's approval (open: question 5). The arbiter's decisions SHALL remain
deterministic code reading the policy file.

#### Scenario: a proposal is recorded, not applied

- **WHEN** the local model proposes a smaller context step from a week of
  roll-ups
- **THEN** the proposal is recorded with its evidence
- **AND** the policy file is byte for byte what it was

#### Scenario: a proposal without evidence

- **WHEN** a proposal names no roll-up rows
- **THEN** it is refused and not recorded
