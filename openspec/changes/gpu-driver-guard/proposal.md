# Proposal: a render cannot freeze the computer (3117-afwk)

## Why

On 2026-12-29 at 20:49 macuahuitl (RTX A5000 24 GB, NVIDIA 620.85.02 open
modules, kernel 7.3.11) froze and needed a hard reset. A film forge had started
three `blender-python` renders at once. Idle Lemonade models held about 20 GB,
so the three shared 3.4 GB. The kernel logged
`NVRM: intermapRegisterDmaMapping: Failed to insert new mapping node for range`
28 s after they started, and `gpu_vaspace.c` assertions. One render then spun
inside the driver at 100 % kernel time, holding its lock. Every later
`nvidia-smi`, the desktop's KMS thread and `llama-server` waited for that lock
in uninterruptible sleep. `podman kill` could not end the renders.

Others report the same lines and the same freeze when graphics memory runs low:
NVIDIA/open-gpu-kernel-modules issues 1540 and 1697. A proposed fix (pull
request 1542) was open on 2026-12-29. That the driver bug is the cause here is
an inference from the matching log lines and lock state, not a proof.

Four gaps in Tillandsias made it likely, and made it worse:

1. `image.generate` and the studio take turns on the GPU; Blender did not.
2. Nothing compared a render with the free memory, and idle Lemonade models are
   unloaded for a job only on cards under 16 GiB.
3. `nvidia-smi` ran without a time limit at every call site, so each question to
   a stuck driver cost another stuck process.
4. The kernel log named the fault long before the reset; nobody was told.

## What Changes

- **ADDED** capability `gpu-driver-guard`.
- `blender-python` takes a turn in the GPU queue, makes room first, and is
  refused with exit 75 when there is not enough.
- `TILLANDSIAS_GPU=0` and `TILLANDSIAS_GPU_NEED_MIB` in the forge.
- A driver fault stops new GPU jobs until a restart, and is shown on the desktop.

## Not covered

- A Lemonade model that a request loads again during a render. Lemonade loads
  without asking, so this needs a hook in its lane. One render beside 20 GB of
  models ran without a fault on macuahuitl, which is not proof that it is safe.
- Programs outside Tillandsias, such as games: they can set off the same driver
  bug. The watch reports it whoever caused it.
