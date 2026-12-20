# Tasks — enclave-lemonade-linux

## 1. Lemonade lane [2555-xx2m]

- [x] 1.1 Inference image installs Lemonade embeddable 2026.48.3, pinned by sha256 (x64 + arm64)
- [x] 1.2 `lemonade-lane.sh` starts lemond on the enclave with its state in the model volume; supervise.sh forwards SIGTERM to it
- [x] 1.3 Launcher sets `TILLANDSIAS_LEMONADE_URL=http://inference:13305/api/v1` unless the host relay is live
- [x] 1.4 Build the image and smoke-test it: a forge `curl inference:13305/api/v1/models` answers 200; `podman port` is empty
- [x] 1.5 litmus: `scripts/lua/test-inference-lemonade-enclave-only.lua` (12 arms: pin, digests, verify-before-unpack, enclave name, no publish, one backend + fetch lock, opt-out, spec control; mutation-checked)

## 2. Embedding model [2556-3w7t]

- [x] 2.1 Measure recall@5/10 and MRR@10 on the spec corpus for nomic v1, nomic v2-moe, and Qwen3-Embedding 0.6B and 4B, each on CPU, Vulkan and ROCm
- [x] 2.2 Record the table in `cheatsheets/runtime/lemonade-linux-igpu-benchmark.md` with provenance
- [ ] 2.3 Switch the Linux Local Experts default to the winner, and re-embed the spec index

## 3. GPU churn guard [2557-9tjn]

- [ ] 3.1 Reproduce load/evict churn safely: CPU-only first, then a rate-limited Vulkan run
- [x] 3.2 One GPU runtime per container (`no_fetch_executables=true` after the pinned backend installs; a `/load` naming another backend fails) and three resident slots (`max_loaded_models=3`, `TILLANDSIAS_LEMONADE_MAX_LOADED`) so mixed traffic does not evict. Verified on CPU 2026-12-02. Open: a true load-rate floor needs a proxy in front of lemond, since lemond has no such setting
- [x] 3.3 The lane's own loads (gpu-cuda preload, profile re-apply) go through one flock gate with a per-device load-rate floor between evicting loads (`TILLANDSIAS_LANE_LOAD_FLOOR_S`, default 20 s, unmeasured; note `note:lane:load-floor-wait:<model>:<s>`), and off gpu-cuda every other GPU llama.cpp build in the volume is uninstalled after the select (`TILLANDSIAS_LEMONADE_PRUNE_BACKENDS`). Hermetic: `litmus:inference-lemonade-load-churn-rate-floor`. Loads lemond starts for clients stay with 2568-ghcn (tray floor, churn breaker). Live check on a 780M still open (3.1)
