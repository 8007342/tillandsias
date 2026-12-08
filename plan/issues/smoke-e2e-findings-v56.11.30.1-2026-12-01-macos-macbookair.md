# Smoke e2e findings: v56.11.30.1, macOS (tlatoanis-macbook-air), 2026-12-01

The release is `v56.11.30.1`, the promotion candidate, commit `19e525607`. The macOS
asset's sha256 is `5927c3c5…63bfda82`. The operator approved this run, destructive
steps included, in the session.

**Verdict: FAIL, `fail:guest-kernel-panic-epoll-boot2`.**
- Attestation: `refs/attest/smoke/darwin/19e525607bf8fed1d43dcd07d04398607862b8ee`.
- Record: `plan/index.d/20261201t042901z-smoke-v56-11-30-1-darwin-18f01140.yaml`, on trunk at a798ed945.

There were two cold runs, both with the lane failing. Evidence is in `target/smoke-e2e/`
(run 1 is under `run1/`).

## Steps that passed, in both runs

- **Install:** `tillandsias-tray 56.11.30.1 (git 19e525607)`, an exact match; `cosign:verified:1/1`.
- **Destroy:** no residue.
- **Provision:** `provision_exit=0` in 33 s; diagnose shows provisioned, rootfs present, version matches.

The ledger row is still missing (`NO LEDGER ROW`).

Run 1's credential probe read **warm**: the Keychain held a share created at
2026-12-01T04:01:20Z. One of the earlier read-only `--exec-guest` boots made it (see
2520-vwip). Provisioning clears it (2094-53uw), so the lanes still started cold.

## Run 1: the first boot never provisioned (300 s ready timeout)

- The lane printed `wait_phase_ready: timeout after 300s (phase never reached Ready)`.
- The console shows `Kernel 6.19.10-300.fc44 … localhost login:` and nothing else.
- The provisioning boot has no kernel console (see 1642-cc54), and that boot never
  reached the journal.
- A later evidence boot (`--exec-guest`) on the same disk provisioned normally: the
  2449-kxrb reboot fired and boot 1 lasted 103 s.

Cause unknown. A kernel fault that the console could not show cannot be ruled out.

## Run 2: kernel panic in PID 1 on the upgraded kernel

- The 2449-kxrb reboot fired: `the guest powered off to boot its upgraded kernel …;
  starting it again`.
- At 5.1 s into the second boot (7.3.6-200.fc44, with the hvc0 kernel console present):
  `Internal error: Oops: 0000000096000004`, PID 1 (systemd),
  `pc : rb_insert_color+0x10/0x148`, `lr : ep_register_epitem`, call trace
  `ep_insert ← do_epoll_ctl ← __arm64_sys_epoll_ctl`.
- Then `Kernel panic - not syncing: Attempted to kill init!`.
- The lane waited out a further 300 s and printed the same ready-timeout error
  (`opencode_exit=1`, 434 s). Trace: `04-lane-console.txt` lines 515–540.

## The pattern across smokes (filed 2521-kpan, p0)

| Smoke | Kernel | Fault |
|---|---|---|
| v56.11.28.1 | 6.19.10 | Undefined instruction at `virtio_transport_get_local_cid+0x0` (vsock), then `btrfs_extent_map_shrinker_worker` |
| v56.11.30.1 run 2 | 7.3.6 | NULL-ish dereference in `rb_insert_color` from `epoll_ctl`, in PID 1 |
| v56.11.28.2 | 7.3.6 | none in about 51 h |

Three faults in three unrelated subsystems on two kernels look more like memory
corruption under Virtualization.framework (corrupted text or pointers) than like one kernel
bug. Candidates to measure, not conclusions:
- `virtio_balloon` is loaded;
- 8 GiB of a 16 GiB host is given to the guest;
- a 24 GiB swap image;
- Apple's VZ (BIOS 2167.0.0.0.0, 2026-10-03, macOS 27.2.1).

n=3 crashes out of 4 cold first-lanes since 2026-11-28.

## The ready-timeout does not name a panic (filed 2522-pnam)

2450-gkop names a dead guest only on a vsock "connection stale" error.
`wait_phase_ready`'s timeout ran 300 s past a panic that console.log had already
recorded, and reported only "phase never reached Ready".

## The lane never reached the forge

Credential step UNMEASURED. 2518-ghng, 2519-txit and 2520-vwip were not exercised.
