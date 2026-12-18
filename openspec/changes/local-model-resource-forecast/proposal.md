# Proposal — the tray watches local-model resources, forecasts evictions, and spaces loads (2568-tj5m)

Status: **design; three operator rulings pending (Q1-Q3).** Much of the
mechanism has already landed with provisional figures; this change records
it, names what is missing, and asks the operator for the three numbers and
the one cadence it depends on.

@trace order:2568-tj5m, order:2568-w65c, order:2568-rnzy, order:2568-ghcn, order:2568-tyqn, order:2568-fb9c

Amends `openspec/changes/job-admission-and-host-watch` (2094-65yz), which by
design does not arbitrate the GPU and does not treat a model load as a job.
Sits beside `openspec/changes/resource-aware-agents` (2918-wpqb), whose
`resources_now` view and GPU-job room strategies consume the same residents
ledger and device budget.

## Why

Operator, 2026-12-04: "we should have plans for monitoring resources from the
tray and allowing the babysitter watchdog to limit some concurrent requests;
it can apply heuristics at the tray/monitoring level, so agents can have
educated guesses of how the system host will respond to new workloads, which
might evict previous work."

Local models collide in three ways (packet 2568-tj5m):

1. Two clients alternate models on one slot. Lemonade never refuses a load;
   it evicts the least-recently-used model and answers 200 (measured
   2026-12-05, `crates/tillandsias-headless/src/load_admission.rs` header).
   On memo's Radeon 780M the churn froze the display on 2026-12-01 (2557-9tjn).
2. An image job evicts a resident LLM. This was handled for ollama only
   (1957-emar).
3. Too many concurrent requests on an iGPU starve the desktop of shared RAM,
   because an iGPU's model memory is GTT carved from system RAM.

## What Changes

- **Residents ledger across engines (2568-w65c).** `gpu.status` lists ollama
  (`/api/ps`) and Lemonade (`/api/v1/health`) residents and the warm image
  engine; `gpu.unload_model` unloads either, through the GPU ticket queue; a
  forge may never unload a Lemonade model. *Landed* in `gpu_queue.rs`
  (`Arbiter::status`, `Arbiter::unload_model_as`).
- **One device budget (2568-rnzy).** On an iGPU, free memory is carveout left
  plus GTT left, capped by `MemAvailable`, less a display reserve; a discrete
  card keeps VRAM total minus used. *Landed* as `gpu_queue::free_bytes_at`
  with the reserve **provisional** (`DISPLAY_RESERVE_MIN` 2 GiB,
  `DISPLAY_RESERVE_PERCENT` 10) pending **Q2**.
- **Load admission (2568-ghcn).** A load that would evict is spaced by a
  per-device floor, held by a churn breaker (3 evicting loads in 60 s), and
  answered "busy, retry after N s" with per-lane exponential back-off (2 s to
  120 s). *Landed* in `load_admission.rs` as `gpu.load_advice`, floor
  **provisional 20 s** pending **Q3**. The in-container half (PR #2545, open)
  uses the same provisional 20 s behind a `flock` in
  `images/inference/lemonade-lane.sh`. **Missing:** the per-lane, per-device
  concurrent-request limit named in the packet; and the heuristics are Rust
  constants, not the TOML file beside `job_classes.toml` the packet asks for.
- **Forecast (2568-tyqn).** `gpu.forecast` is a dry run of the load advice
  plus the measured table `forecast_table.toml`: fits, would-evict, wait,
  expected load time and throughput, confidence, basis. *Landed*
  (`forecast.rs`); sampled on the call, nothing polls.
- **Tray view (2568-fb9c).** *Missing.* The tray registers the `gpu.*` tools
  (`tray/mod.rs`) but shows no per-device residents, budget, load/evict rate,
  or "held a request because ..." line. Whether that view is live depends on
  **Q1**.
- **Router refusal already in place.** PR #2531 (2935-w5e4, merged): the
  router never cold-loads a large model beside a resident one. PR #2538
  (2941-5cc6, merged): the lane re-applies the profile after a Lemonade
  evict-all. This change does not alter either.

## Operator rulings 2026-12-18 (operator, coordinator session)

Q2 ratified (max(2 GiB, 10%)). Q1: direction given (always-on non-intrusive
monitor plus real-time checks, OpenTelemetry), mechanism pending sourced
research. Q3: not ratified; 20 s stays provisional pending research. Details
in design.md.

## Open questions as put to the operator

- **Q1 — sampling cadence.** May the tray sample GPU/GTT meters on a timer
  while a model is resident? See design.md.
- **Q2 — display reserve on an iGPU.** How much shared memory to keep back
  for the screen. See design.md.
- **Q3 — load floor and churn breaker.** Minimum spacing between loads that
  evict, and the churn threshold. See design.md.

## Impact

- Code: `crates/tillandsias-headless/src/{gpu_queue,load_admission,forecast}.rs`,
  `tray/mod.rs` (fb9c), `images/inference/lemonade-lane.sh` (#2545).
- Specs: new capability `local-model-resource-forecast`.
- Ruling respected: `polling-cadence-needs-operator-approval` — no timer is
  added unless Q1 approves one.
- Never: kill work, route local to cloud, reduce a model's context.
