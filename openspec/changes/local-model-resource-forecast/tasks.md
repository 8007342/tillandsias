# Tasks — local-model-resource-forecast (2568-tj5m)

## Rulings
- [x] Q1 direction recorded (always-on non-intrusive monitor + real-time checks, OTel); [ ] mechanism pending sourced research
- [x] Q2 iGPU display reserve — RATIFIED max(2 GiB, 10%) 2026-12-18
- [ ] Q3 load floor and churn breaker — not ratified; 20 s provisional pending research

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
