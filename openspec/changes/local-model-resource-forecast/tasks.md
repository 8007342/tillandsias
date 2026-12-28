# Tasks — local-model-resource-forecast (2568-tj5m)

## Rulings
- [x] Q1 direction recorded (always-on non-intrusive monitor + real-time checks, OTel); [ ] mechanism pending sourced research
- [x] Q2 iGPU display reserve — RATIFIED max(2 GiB, 10%) 2026-12-18
- [ ] Q3 load floor and churn breaker — not ratified; 20 s provisional pending research

## Research follow-ups (coordinator research, 2026-12-18)
- [x] M0: check whether Lemonade auto_evict is active at 2026.50.5 — not active: verified 2026-12-19 by the coordinator on macuahuitl, running lemond 2026.50.5 at /home/ollama/.ollama/models/.tools/lemonade/2026.50.5; `<dir>/lemonade config` (no subcommand) prints auto_evict false, auto_evict_threshold_pct 0.9, max_loaded_models 3. 2954-yszu sets it explicitly anyway
- [ ] M1, M2, M4, M5 per the report (gpu-monitor-and-swap-pacing-2026-12-18.md)
- [ ] M3: eviction-gap sweep on the 780M with compositor stalls and PSI
- [ ] Event tier: PSI/cgroup triggers, Windows budget notifications, macOS pressure source
- [ ] Admission tier: replace nvidia-smi spawn with a held NVML handle
- [ ] Continuous tier: 60 s OTel sampler (hw.gpu.memory.*, system.memory.linux.pressure.*)
- [x] Operator: 1 s load bursts, Lemonade auto_evict off, PSI replacing the 15 s memory_stall_watch loop — APPROVED 2026-12-19 (operator, coordinator session; ratified in 2953-a6cq)
- [ ] 1 s bursts of memory readings while a model load is in flight (admission tier), back to the 60 s sampler after it; litmus with a fixture load
- [x] 2954-yszu: lemonade-lane.sh sends `config set auto_evict=false` (its own request, after the backend lock) for every profile; an unknown key logs `note:lane:auto-evict-unsupported`, any other failure `note:lane:auto-evict-set-failed`, never fatal under set -e. Hermetic: `litmus:inference-lemonade-auto-evict-off`
- [ ] 2955-2itx: replace memory_stall_watch's 15 s poll with a PSI trigger on /proc/pressure/memory (window >= 2 s), same notify_memory_stall callback; poll stays only where PSI is absent; litmus arm with a fixture trigger
- [ ] Thrash rule (A-B-A in 300 s), dwell = k x load time, back-off 10 s->300 s, idle unload 300 s — values after M3/M5

## 2568-w65c — residents across engines
- [x] gpu.status lists ollama, Lemonade and image-engine residents (gpu_queue.rs)
- [x] gpu.unload_model unloads either through the queue; Lemonade host-only
- [ ] Litmus gpu-status-two-engines with a fixture engine per engine

## 2568-rnzy — iGPU budget
- [x] free_bytes_at: carveout + GTT, capped by MemAvailable, less reserve
- [ ] Drop the PROVISIONAL note on DISPLAY_RESERVE_MIN / _PERCENT (values already match Q2)
- [ ] Litmus igpu-budget-fixture (780M and A5000 sysfs fixtures)

## 2568-ghcn — load admission
- [x] Floor, churn breaker and back-off in load_admission.rs; gpu.load_advice
- [ ] Apply the Q3 ruling; align TILLANDSIAS_LANE_LOAD_FLOOR_S (#2545)
- [ ] Move heuristics to load_admission.toml beside job_classes.toml
- [ ] Per-lane, per-device concurrent-request limit
- [ ] Litmus lemonade-load-churn-rate-floor, fixtures first, then GPU on memo

## 2568-tyqn — forecast
- [x] gpu.forecast dry run + forecast_table.toml with basis and confidence
- [ ] Litmus resources-forecast-affordance (descriptions state cost, basis, limits)

## 2568-fb9c — tray view
- [ ] Per-device residents, used/free vs budget, recent load/evict rate
- [ ] "Held a request because ..." line
- [ ] Refresh per the Q1 ruling
