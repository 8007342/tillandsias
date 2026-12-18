# Tasks — local-model-resource-forecast (2568-tj5m)

## Rulings
- [x] Q1 direction recorded (always-on non-intrusive monitor + real-time checks, OTel); [ ] mechanism pending sourced research
- [x] Q2 iGPU display reserve — RATIFIED max(2 GiB, 10%) 2026-12-18
- [ ] Q3 load floor and churn breaker — not ratified; 20 s provisional pending research

## Research follow-ups (coordinator research, 2026-12-18)
- [ ] M0: check whether Lemonade auto_evict is active at 2026.50.5
- [ ] M1, M2, M4, M5 per the report (gpu-monitor-and-swap-pacing-2026-12-18.md)
- [ ] M3: eviction-gap sweep on the 780M with compositor stalls and PSI
- [ ] Event tier: PSI/cgroup triggers, Windows budget notifications, macOS pressure source
- [ ] Admission tier: replace nvidia-smi spawn with a held NVML handle
- [ ] Continuous tier: 60 s OTel sampler (hw.gpu.memory.*, system.memory.linux.pressure.*)
- [ ] Operator: approve or reject 1 s load bursts, Lemonade auto_evict, the 15 s memory_stall_watch loop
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
