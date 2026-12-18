# Design — local-model-resource-forecast (2568-tj5m)

@trace order:2568-tj5m

## Context

| Piece | Where | State on linux-next |
|---|---|---|
| GPU ticket queue + arbiter | `crates/tillandsias-headless/src/gpu_queue.rs` (1955-rjv3, 1957-emar, 1972-phye) | landed |
| Lemonade residents in `gpu.status`, host-only unload | `gpu_queue.rs` `Arbiter::status`, `unload_model_as` | landed (w65c) |
| iGPU budget = carveout + GTT, capped by MemAvailable, less reserve | `gpu_queue.rs` `free_bytes_at`; budget origin `host_devices.rs` | landed, reserve provisional (rnzy, Q2) |
| Floor, churn breaker, back-off | `load_admission.rs` `Policy::default` | landed, figures provisional (ghcn, Q3) |
| In-container load gate | `images/inference/lemonade-lane.sh`, PR #2545 | open, 20 s provisional |
| Forecast | `forecast.rs`, `forecast_table.toml`, `gpu.forecast` in `mcp_socket.rs` | landed (tyqn) |
| Per-lane concurrency limit | — | missing (ghcn) |
| Heuristics as data (TOML) | — | missing (ghcn) |
| Tray per-device view | — | missing (fb9c) |

## Cross-OS evidence for the RAM cap (doris, 2026-12-18)

- **Measurement (doris, unified memory, Windows, 2026-12-18, relayed by the
  coordinator).** With Qwen4 on the GPU and a 4B on the NPU, the GPU counter
  implied 20 GB free while host `MemAvailable` was 8.6 GB. A shared-memory
  GPU's own counter therefore overstates room on every OS, not only Linux
  GTT. The free figure for any shared-memory GPU SHALL be capped by host
  available RAM (as `free_bytes_at` already does on Linux), then less the
  ratified display reserve.
- **2918-gnyp (doris).** `gpu.status` gains `memory` and a per-holder `ctx`,
  relayed from the host into Windows guests. These fields are read-only and
  never used for eviction decisions, and the relayed free figure must apply
  the same RAM cap and the ratified reserve (max(2 GiB, 10%)).

## Decisions (made by this design)

1. **One layer, two callers.** The tray owns the ledger, budget and
   admission state; the babysitter judge (2081/2094) and agents both call
   `gpu.forecast` / `gpu.load_advice`. The babysitter holds or spaces a
   request; it never kills work and never routes local to cloud.
2. **Refusal shape.** A held load is answered with `reason` and
   `retry_after_seconds`, the admission queue's one refusal shape.
3. **Loads that fit are never limited.** Only a load that would evict (target
   not resident and the pool full) counts toward floor or churn
   (`load_admission.rs` rule preamble).
4. **Heuristics become data.** Floor, churn window/threshold, back-off, and
   the per-lane concurrency limit move to `load_admission.toml` beside
   `job_classes.toml`, with the Q2/Q3 rulings as the shipped values.
5. **Tray and container agree.** The lane's `TILLANDSIAS_LANE_LOAD_FLOOR_S`
   (#2545) takes the same ruled value as the tray floor.

## Operator rulings (2026-12-18, operator, coordinator session)

- **Q1 — direction given; mechanism pending sourced research.** Verbatim:
  "a good balance of an active all-time monitor plus real-time checks; if the
  measuring is non-intrusive we can keep it running long term and observe
  patterns over time using OpenTelemetry". None of options A-C below was
  chosen. The mechanism is NOT designed here; it is pending sourced research
  (PSI triggers, NVML/sysfs read cost, OS memory-pressure events, OTel
  `hw.gpu` metrics).
- **Q2 — RATIFIED** as recommended: display reserve = max(2 GiB, 10% of
  carveout + GTT).
- **Q3 — NOT ratified.** The operator asked for best practices to be
  researched. 20 s floor / 3-in-60 s breaker stay explicitly PROVISIONAL,
  pending the same research.

## Open questions — as put to the operator (see rulings above)

### Q1 — May the tray sample GPU memory on a timer while a model is loaded?

Constraint: ruling `polling-cadence-needs-operator-approval`. Today nothing
polls; `gpu.forecast` and `gpu.status` read sysfs and Lemonade on the call.

- **A. No timer** (status quo). The tray view (fb9c) refreshes when the menu
  opens or a tool is called. Load/evict rate comes from the admission log,
  not meters. Zero idle cost; the view can be stale between calls.
- **B. 5 s timer, only while any model is resident.** Live view and a true
  recent-rate figure; stops when nothing is loaded. Cost: a sysfs read and a
  Lemonade `/health` call every 5 s during model use.
- **C. Event-driven only** (refresh after each load, unload, or hold the
  tray itself mediates). Fresh after every change the tray sees; misses
  changes made outside the tray.

Recommendation: **C**, with A as fallback — it keeps the no-polling rule
and every change routed through `gpu.load_advice` is already an event.

### Q2 — How much shared memory to reserve for the screen on an iGPU?

Current provisional: larger of 2 GiB and 10% of carveout + GTT
(`DISPLAY_RESERVE_MIN`, `DISPLAY_RESERVE_PERCENT`). On memo (3 GiB
carveout + 30531 MiB GTT, `host_devices.rs` fixture) that is about 3.3 GiB;
on doris (62 GB unified) about 6 GB.

- **A. Keep max(2 GiB, 10%).**
- **B. Flat 2 GiB.** More room for models on large hosts; less margin for a
  4K/multi-monitor desktop.
- **C. Flat 4 GiB.** Safer for the display on small hosts; costs model room.

Ruling: **A, RATIFIED** (2026-12-18, operator, coordinator session). Original reasoning: it scales with the host and memo's 2026-12-01 freeze
argues for margin; revisit with a measured desktop footprint.

### Q3 — Minimum spacing between loads that evict, and the churn breaker

Current provisional: 20 s floor per device; churn breaker at 3 evicting loads
in 60 s; back-off 2 s doubling to 120 s. Not measured (PR #2545 says so).
The 2557 freeze was loads every 3-6 s.

- **A. Keep 20 s / 3-in-60 s.**
- **B. 10 s / 4-in-60 s.** Faster model switching; closer to the freeze rate.
- **C. 30 s / 3-in-120 s.** Most protective; slow interactive switching.
- **D. Keep 20 s now, then replace it with a measured value** from the
  `lemonade-load-churn-rate-floor` live check on memo.

Recommendation: **D** — ship 20 s (well clear of the 3-6 s freeze), then set
it from measurement.

## Risks

- Floor too long makes model switching feel stuck; mitigated by the forecast
  telling the agent the wait up front.
- Reserve too small repeats the display freeze; too large refuses loads that
  would fit.
