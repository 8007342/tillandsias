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

## Research folded in (coordinator research agent, 2026-12-18)

Source: `/home/tlatoani/claudia/research/gpu-monitor-and-swap-pacing-2026-12-18.md` (on macuahuitl; coordinator research agent, 2026-12-18). Not readable from memo; values below are tagged
**[cited]** (from the report's sources), **[derived]** (reasoned from cited
precedent) or **[measure-pending]** (needs M0-M5).

### Q1 — monitor, per the operator's direction (always-on non-intrusive + real-time checks + OTel trends)

Three tiers:

1. **Events (primary, about zero cost).** [cited]
   - Linux/WSL: PSI triggers on `/proc/pressure/memory` and the container
     cgroup's `memory.pressure` (unprivileged triggers need a window of at
     least 2 s); inotify on `memory.events`.
   - Windows: `RegisterVideoMemoryBudgetChangeNotificationEvent`,
     `CreateMemoryResourceNotification`.
   - macOS: a dispatch memory-pressure source.
   - The tray's own load/unload spans.
2. **Admission (one read per load).** [cited] amdgpu `mem_info_*` sysfs;
   NVML through a **held** handle (never spawn `nvidia-smi` — note
   `HostVram::free_bytes` spawns it today and must change); DXGI
   `QueryVideoMemoryInfo`; Metal `recommendedMaxWorkingSetSize`.
3. **Continuous.** A 60 s sampler [cited: the OTel hostmetrics/SDK default;
   PSI totals are cumulative so 60 s loses nothing], emitting OTel
   `hw.gpu.memory.*` and `system.memory.linux.pressure.*`.

**Operator-approved 2026-12-19 (operator, coordinator session; order
2953-a6cq ratifies, implementation in separate rows):**
- **1 s bursts of memory readings during model loads.** Only while a load is
  in flight; the 60 s continuous tier is unchanged outside a load.
- **Lemonade's own `auto_evict` is disabled** (it polls `nvidia-smi` every
  2 s plus a 5 s tick; the tray's admission decides eviction instead). The
  key is `auto_evict` (with `auto_evict_threshold_pct`, 0.9) in lemond's
  `resources/defaults.json`; it ships `false` at 2026.48.3 (cached on memo),
  so the lane sets it explicitly with `config set auto_evict=false` beside its
  other `config set` calls in `images/inference/lemonade-lane.sh`, whatever a
  later default is. Order 2954-yszu. This is belt-and-braces: the 22:41Z
  "Evicting all models (2 total)" on macuahuitl, right after a failed load,
  was NOT auto_evict but lemond's load-failure path (evict every model, retry
  the load once; the binary calls it the "nuclear retry"). The real protection
  is #2554's fit guard: the lane never issues a load that will not fit. lemond
  2026.48.3 has no config key to disable that retry; it skips it only on a
  configuration error, a file-not-found error or a cancelled load (strings in
  the cached lemond binary and resources/defaults.json, memo, 2026-12-19).
- **PSI triggers replace the existing 15 s `memory_stall_watch` loop**
  (`crates/tillandsias-headless/src/memory_stall_watch.rs`): the same
  notification fires from a `/proc/pressure/memory` trigger (window >= 2 s,
  unprivileged), not a poll. Order 2955-2itx.

### Q3 — swap pacing

- No published minimum interval between model swaps exists (Ollama,
  Lemonade, llama-swap, vLLM, Triton) [cited]. The 20 s floor stays
  **unmeasured and provisional**.
- Proposed policy (all values provisional until M3 and M5):
  - **Dwell** = k × measured load time for that model on that device
    [derived; k measure-pending].
  - **Thrash rule:** an A-B-A eviction within 300 s stops evicting; the
    request is queued or falls back [cited: Denning load control; 300 s
    derived].
  - **Back-off** 10 s doubling to 300 s, reset after 10 min [cited: k8s
    CrashLoopBackOff precedent]. (Today: 2 s to 120 s in `load_admission.rs`.)
  - **Idle unload** after 300 s [cited: Ollama keep_alive / Lemonade / HPA
    precedent].
- **Freeze mechanism unresolved** (2557-9tjn). Candidates: TTM swapping out
  half of RAM; `amdgpu.lockup_timeout` 2000 ms (llama.cpp #21724, on a 780M);
  plain RAM exhaustion. [measure-pending: M3]

### Measurements M0-M5

M0 and M3 are named here; M1, M2, M4 and M5 are defined in the report.
- **M0:** is Lemonade's `auto_evict` active at 2026.50.5? No: on macuahuitl
  the running 2026.50.5 (`/home/ollama/.ollama/models/.tools/lemonade/2026.50.5`)
  `lemonade config` prints auto_evict false, auto_evict_threshold_pct 0.9,
  max_loaded_models 3 (coordinator, 2026-12-19).
- **M3:** eviction-gap sweep on memo's 780M, recording compositor stalls and
  PSI, to set the floor/dwell and pin the freeze mechanism.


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
