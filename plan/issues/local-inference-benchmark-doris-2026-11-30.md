# Local-inference benchmark on doris for 2490-dalc (2026-11-30)

Host: doris, Windows 11, Radeon 890M iGPU, XDNA NPU, 62 GB. Lemonade sd-cpp **vulkan** backend.
Consumer: demon_attack boss-art pipeline. The outputs are on demon_attack's work/boss-bench-1-results branch
(95fe7c0, 828e00b). Evaluation only: the licence rulings on the Flux-2-Klein-4B VAE and text encoder are
open with the operator.

## Timings (Flux-2-Klein-4B, /images/edits, steps 8, cfg 1, n=1)
| size | references | wall time |
|---|---|---|
| 1024² | clay, depth, lineart | over Lemonade's 600 s backend cap (both n=4 and n=1) |
| 1024² | clay | 394 s |
| 512² | clay | 109 s (cold) |
| 512² | clay, depth, lineart | 202 s cold, ~123 s warm (4 runs: 128.7, 122.9, 122.0, 123.1) |

- /images/generations at 512², 4 steps: 48 s.
- RealESRGAN-x4plus, 512 → 2048: 24.2 s.
- sd-server peak working set: 14.6–17.8 GB.
- negative_prompt is ignored by this distilled model at cfg 1: with and without it, the output is byte-identical
  (sha256 2ddd4d00638d…).

## Fidelity gate (demon_attack v2gate, hero view, 512² with 3 references)
| hull / seed | IoU | anchor errors (bayL, bayR, core), in render-frame px |
|---|---|---|
| carrier1 / 2490001 | 0.951 | 1.6, 3.5, 5.0 |
| carrier1 / 2490002 | 0.976 | 5.4, 5.1, 1.9 |
| carrier5 / 2490001 | 0.985 | 7.9, 9.6, 3.6 |
| carrier5 / 2490002 | 0.979 | 4.4, 8.2, 7.7 |

- **Silhouette:** all four pass the IoU ≥ 0.95 gate, so reference-conditioned edits hold the outline without
  ControlNet.
- **Anchors:** all four fail ±3 frame-px. That is a resolution mismatch, not a model fault: the 2820 px frame is
  ×5.5 the 512² generation, so ±3 frame-px is ±0.5 generation-px. The project takes the remedy (restore the
  rig-owned windows after the matte, or scale the tolerance) to the operator.

## For the contract
- On this iGPU, plan for n=1 sequential requests at 512² with up to 3 references (~2 min warm), then the ×4 upscale
  (~25 s).
- 1024² with 3 references cannot fit Lemonade's 600 s cap here. That makes this a FLEET-pool workload (2491-flet).
