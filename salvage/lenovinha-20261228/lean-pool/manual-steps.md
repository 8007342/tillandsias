# Manual steps on lenovinha for the fleet pool, 2026-12-20

| UTC | action | why | how to automate |
|---|---|---|---|
| 18:15:25-18:17:19 | In tillandsias-dev-inference: `lemonade pull user.Goedel-Prover-V2-8B-GGUF --checkpoint main mradermacher/Goedel-Prover-V2-8B-GGUF:Goedel-Prover-V2-8B.Q4_K_M.gguf --recipe llamacpp --label reasoning` | prover model asked for by the coordinator | a model entry in the role map, with repo, file, snapshot and sha256, pulled by the lane at provision |
| after the pull | `sha256sum` of the file: 919203ed...914c02, snapshot 43fab68. Matches | same artifact as macuahuitl | the lane compares with the pinned sha256 and refuses a mismatch |
| 18:15:38 on | In ~/lean-pool: `podman build` of images/lean from origin/linux-next, plus a derived image with jq; clone of 8007342/lean at work/0889-runs; `lake exe cache get`; `lake build LeanBoard` | no Lean on this host; proofs must be checked where they are made | the forge's own `lean` front already builds this image on first use; add jq to it, since local_prover.lua needs it |
| before 18:18:09 | `/load` and `/unload` trials for settings that fit: 4B-MTP ctx 131072 np 4 loads; Goedel np 2 fails at 65536 and 40960, loads at 32768 (7390 MiB) | find the largest context that fits | recorded per profile in param_sets; no trial needed at launch |
| 18:18:09 | `/load` Qwen3.5-4B-MTP: ctx 131072, `-ngl 99 --no-mmproj-offload -b 2048 -ub 512 -fa on -ctk q8_0 -ctv q8_0 --kv-unified --parallel 4 --reasoning-budget 0` | first tier: 4 short requests at once, thinking off | linux-cuda-small profile (2940-tey7), loaded by the lane at start |
| right after | `/load` Qwen3-Embedding-0.6B: ctx 8192, `-ngl 0 -b 2048 -ub 2048 --parallel 1` | embedder in RAM beside it; both resident, 7211 MiB | same profile's resident list |
