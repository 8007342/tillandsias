- [x] 1 Bounded `nvidia-smi`, one stuck process at most (`nvidia.rs`)
- [x] 2 Cancellable GPU queue that refuses a damaged driver
- [x] 3 Room for a render: unload idle models on any card, or refuse
- [x] 4 Blender waits inside its session; exit 75; container confirmed gone
- [x] 5 Desktop warning from the kernel log
- [x] 6 `TILLANDSIAS_GPU`, `TILLANDSIAS_GPU_NEED_MIB` in the forge
- [x] 7 Live check on macuahuitl from a forge (v56.12.30.1, 2026-12-29): three EEVEE
      sessions started in the same second ran one after another and ended 21, 26 and
      31 s later; two idle models were unloaded first; `TILLANDSIAS_GPU=0` ran at
      once; the kernel log stayed clean
- [ ] 8 Hold back Lemonade reloads while a render runs
- [x] 9 A render without a card is refused early, on the host and in the client; exit 72
- [ ] 10 The operator confirms the written rule in 9
- [ ] 11 Live check of 9 from a forge
- [x] 12 AMD and Intel cards on Linux through one render node, proven before each session
- [x] 13 Measured with podman on two AMD chips, one 640x400 EEVEE frame, card against
      software: Cezanne (lenovinha) 3.1 s against 28.7 s, 840M (yoga) 2.9 s against 23.8 s
- [ ] 14 Measure 12 through a lane on an AMD host, and on an Intel one
