# 2521-kpan measurement: macOS VZ guest faults, 2026-12-01 (tlatoanis-macbook-air)

**Setup.** Each cold boot ran destroy (`e2e-step2-macos.sh`), then `--provision`, then
`--exec-guest 'uname -r'` to Ready, on the **published v56.11.30.1** tray. The guest was
8 vCPU / 8 GiB with the balloon on; the host is an Apple M5 with 10 cores and 16 GiB.

The script is `scratchpad/kpan-boot.sh`. Per boot it recorded the verdict, the kernel,
`pc` and the first fault line from `console.log`, plus `memory_pressure`, load and thermal
state before and after. Raw data is in `target/kpan/` on the host.

Every `--exec-guest` boot wipes the guest Vault (2520-vwip). That is expected here and is
**not** a new fault.

## Arm b8on-7.3.6 (8 GiB, balloon on, kernel 7.3.6), split by host state

The operator was running host-native ollama during the first set and stopped it for the
second set.

| Set | n | Clean | Failed to reach Ready in 300 s, no fault marker | Kernel/PID-1 fault | Host free memory before |
|---|---|---|---|---|---|
| Loaded host (ollama) | 5 | 1 | 4 | 0 | 82, 79, 74, 19, 12 % |
| Quiet host | 5 | 5 | 0 | 0 | 79–80 % |

On the quiet host the 2449-kxrb reboot fired in 5 of 5 boots and Ready came in 147–175 s.
All four loaded-host failures stopped at the first boot's login prompt with the kernel
reboot never reached: provisioning did not finish within 300 s. The console has no
markers, but the first boot has no kernel console (1642-cc54), so a silent fault there
cannot be excluded.

**Conclusion for the "no Ready" class:** this is hypothesis D (host load). The first-boot
provisioning budget is too tight under host memory pressure, and the result is reported
as a bare timeout. Smoke run 1 of v56.11.30.1 had this shape, though its host memory was
not recorded.

## Quiet-host full smoke of v56.11.30.1 (05:31Z): the fault class persists

- Host memory free was 59 % at the start and 81 % after.
- The 2449-kxrb reboot fired and the lane reached the forge launch and the image builds.
- At 05:37:25Z the second boot logged `systemd[1]: Caught <SEGV>, dumped core as pid 10649`
  and `Freezing execution`, and the kernel logged `systemd: potentially unexpected fatal
  signal 11` (7.3.6-200, PID 1).
- After that every crun container create failed with `sd-bus call: Connection timed out`,
  because PID 1 no longer answers. The inference image failed its build three times and
  the lane exited 1.

Attestation: `refs/attest/smoke/darwin/19e525607…`, verdict `fail:guest-pid1-segv-quiet-host`.

## All guest faults so far

| When | Kernel | Host | Fault |
|---|---|---|---|
| v56.11.28.1, 11-28 | 6.19.10 | not recorded | Undefined instruction, `virtio_transport_get_local_cid+0x0` (vsock), then the btrfs shrinker |
| v56.11.30.1 run 2, 12-01 04:2x | 7.3.6 | ollama likely running | kernel Oops in `rb_insert_color` ← `ep_insert` ← `epoll_ctl`, in PID 1, then panic |
| v56.11.30.1 quiet smoke, 12-01 05:37 | 7.3.6 | quiet (59→81 % free) | **userspace SEGV in PID 1 (systemd)**, frozen |
| b8on quiet boots ×5 | 7.3.6 | quiet | none (each boot is about 3 min, idle) |

## What this does and does not establish

- **D explains the timeouts, not the faults.** A PID-1 fault happened with the host quiet.
- The two most recent faults are both in systemd PID 1, one kernel-side in epoll and one
  userspace SEGV. Both appeared only under the full lane workload (image builds, many
  containers). Five idle boots to Ready showed nothing. The workload, not the boot, seems
  to be the trigger. That is n=2 against n=5, so it is a pattern, not a measurement.
- A, B and C (balloon, memory size, kernel) are **not yet tested**. Testing them needs
  measurement-only settings that do not exist in the published tray: memory size, balloon
  off, and skipping the kernel upgrade.
- **Proposed redesign.** Arms should run the lane workload (image builds), not idle
  boot-to-Ready, because idle boots do not fault. Without that, 5/5 clean per arm
  discriminates nothing.

## Next

1. The measurement-settings PR (`TILLANDSIAS_VZ_MEMORY_GIB_FOR_MEASUREMENT`,
   `TILLANDSIAS_VZ_BALLOON_FOR_MEASUREMENT`, plus a skip for the guest kernel upgrade), with
   defaults pinned by a test.
2. Rerun the arms under the lane workload with ollama off. Record host state at every boot.
3. Keep the systemd core (`dumped core as pid 10649`) for reading via `coredumpctl` in the
   guest. It survives until the next destroy.

## The systemd core, captured before the next destroy

`coredumpctl info 10649`: systemd **259.10-1.fc44**, SIGSEGV, in
`--switched-root --system --deserialize=56`. The trace shows systemd's `crash()` handler,
then frames in ld-linux, then frames whose return addresses carry non-zero top bytes
(`0x0070ffff…`, `0x0016ffff…`, `0x0065ffff…`): arm64 pointer-authentication signatures the
unwinder did not strip.

On its own that is normal for this unwinder. It is still worth one check:
- 11-28 began with a kernel `Undefined instruction` at a function entry (`+0x0`), which
  is the shape a PAC/BTI failure takes.
- Both 12-01 faults are in PID 1.

A **lead for E (PAC/BTI under VZ on this host)**, not a finding. To test it: boot with
`arm64.nopauth` (and/or `arm64.nobti`) on the kernel command line as one more measurement
arm. Trace saved: `target/kpan/systemd-coredump-10649.txt`.
