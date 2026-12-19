# Tasks — resource-aware-agents (2918-wpqb)

Measure before code. Each packet's first task is its probe.

## 2918-gnyp — resources_now (S-M)
- [x] Windows slice: the tray's relay adds host RAM and per-GPU memory to /health; gpu.status and gpu.forecast in the guest read it through a forge lane's socket; ctx per Lemonade resident
- [x] Linux slice: the same `memory` block from nvidia-smi and amdgpu sysfs; fixture recorded on macuahuitl (`0, 24564, 23097, 1030`)
- [x] GPU job queue: how many jobs run and wait
- [x] The GB each running and waiting GPU job needs (null with a reason when a job does not say)
- [x] The router's own queue depth, as last told with a finished turn
- [x] Probe: list the readable sources on doris (Lemonade /health, Windows GPU shared-memory counters, WSL meminfo) and on macuahuitl (nvidia-smi, /proc/meminfo); note which fields are null on which host
- [x] Pure function: sources -> the per-device answer, with a size test (at most 1024 tokens)
- [x] Expose it through `gpu.status`; red-first fixture with a recorded /health and a recorded nvidia-smi line

## 2918-ciqi — GPU job room by host strategy (M-L)
- [ ] Probe A (macuahuitl, coordinator): CUDA demote/restore. --n-cpu-moe 36 -> 40 -> 44 -> N -> 36 at the param_set ctx. Time unload_ms and load_ms; record VRAM, RSS, TTFT and tok/s for each
- [x] Probe B (doris, 2026-12-17, vulkan, ctx 65536, 3 cycles): load 40.9 / 36.0 / 38.9 s, first token 3.98 / 0.83 / 0.84 s, unload 3.98 / 4.06 / 4.02 s, about 37 GB freed. A pause round trip costs about 45 s, so it only pays for a GPU job well over 2 minutes, or when nobody is waiting on the chat
- [x] The plan, read-only: `gpu.forecast` with `need_gb` says whether a job fits and which strategy the memory kind calls for, with the ctx to restore; it carries nothing out
- [ ] Broker: GPU-need branch on the 2094-65yz admission queue. Strategy chosen by memory kind; restore after the job; demote/pause/restore events carry the cost and the freed room
- [ ] Broker on unified memory: size the room by `gpu.status` free_mib (the smaller of the GPU figure and free RAM, less the display reserve), never by the GPU counter alone; it does not see an NPU model
- [ ] Router (with memo): busy fat model waited for, never replaced by another fat model; no load larger than resources_now's free memory

## 2918-hy7e — delegation by resource (M)
- [x] Router: a fixed prompt larger than the model's ctx is refused once with a final error, not with the code OpenCode compacts on (landed as 2943-f7su, `fixed-prompt-exceeds-context`)
- [ ] Exit criterion 1: a slim sub-agent prompt that fits 8192 tokens, measured by the router's counter (windows-small's slim-8k is the starting point)
- [ ] Role map: orchestrator and sub-agent roles per profile; the forge methodology note says the orchestrator plans and reviews, and sub-agents run long tool loops
- [ ] Yield: while a pause or demote holds, the orchestrator sends no GPU turn
