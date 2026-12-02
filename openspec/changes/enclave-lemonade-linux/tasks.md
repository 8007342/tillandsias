# Tasks — enclave-lemonade-linux

## 1. Lemonade lane [2555-xx2m]

- [x] 1.1 Inference image installs Lemonade embeddable 2026.48.3, pinned by sha256 (x64 + arm64)
- [x] 1.2 `lemonade-lane.sh` starts lemond on the enclave with its state in the model volume; supervise.sh forwards SIGTERM to it
- [x] 1.3 Launcher sets `TILLANDSIAS_LEMONADE_URL=http://inference:13305/api/v1` unless the host relay is live
- [x] 1.4 Build the image and smoke-test it: a forge `curl inference:13305/api/v1/models` answers 200; `podman port` is empty
- [ ] 1.5 litmus: the image's Lemonade pin and the no-publish rule

## 2. Embedding model [2556-3w7t]

- [x] 2.1 Measure recall@5/10 and MRR@10 on the spec corpus for nomic v1, nomic v2-moe, and Qwen3-Embedding 0.6B and 4B, each on CPU, Vulkan and ROCm
- [x] 2.2 Record the table in `cheatsheets/runtime/lemonade-linux-igpu-benchmark.md` with provenance
- [ ] 2.3 Switch the Linux Local Experts default to the winner, and re-embed the spec index

## 3. GPU churn guard [2557-9tjn]

- [ ] 3.1 Reproduce load/evict churn safely: CPU-only first, then a rate-limited Vulkan run
- [ ] 3.2 Serialise and rate-limit model loads in the lane; keep one GPU runtime per container
