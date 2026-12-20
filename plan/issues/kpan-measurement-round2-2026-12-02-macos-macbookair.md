# 2521-kpan measurement, round 2: VZ guest faults under the lane workload, 2026-12-02 (tlatoanis-macbook-air)

**Setup.** Published **v56.12.2.1** (git 11903adc6, carries #1817's measurement-only
settings). Five arms × n=5, interleaved round-robin, 05:49Z–10:27Z. Each run: destroy,
provision, then the real lane (`--opencode`, image builds + forge). Host: Apple M5, 16 GiB,
ollama off for every run, host memory 62–79 % free before each run. Script
`scratchpad/kpan-work-arms.sh`; raw data `target/kpan2/<arm>/<n>/` and `target/kpan2/results.tsv`.

## Correction to the raw table

`results.tsv` marks 24 of 25 runs `fault`. **That's my classifier's error, not 24 faults:**
it took the first "potentially unexpected fatal signal" line, and that line is a squid
`SIGABRT` (signal 6, userspace, always the same pc offset `…afc`). It is a deterministic
squid abort seen in every 7.3.6 run, and the lane exited 0 in all of them. The table below
re-reads each console for kernel or PID-1 fault markers only (Oops, kernel BUG, NULL
dereference, panic, list_del corruption, systemd `Caught <SEGV>`, Undefined instruction).

## Result

| Arm | Setting | Kernel/PID-1 fault | Lane | Kernel console visible |
|---|---|---|---|---|
| base-8on | 8 GiB, balloon on, 7.3.6 | **1/5** (run 3) | 4 exit 0, run 3 exit 1 | yes |
| balloonoff-8 | balloon off | 0/5 | 5 exit 0 | yes |
| mem4-on | 4 GiB | 0/5 | 5 exit 0 | yes |
| nopauth-8on | `arm64.nopauth` | 0/5 | 5 exit 0 | yes |
| k6.19-8on | kernel upgrade skipped (6.19.10) | **not measurable** | 4 exit 0, run 2 exit 124 | **no** |

The smoke of the same release, run just before the arms (base settings), also faulted:
**2 of 6 base-settings runs faulted (both in kswapd0), and 0 of 15 on the other visible arms**.

- **base-8on run 3, 252 s:** `Unable to handle kernel NULL pointer dereference`, kswapd0,
  `pc : rb_erase+0x1bc`, `lr : remove_em` (btrfs extent map). 2450-gkop named it correctly:
  `guest-kernel-oops: … the guest kernel failed, which is why the exec went silent`.
- **v56.12.2.1 smoke, 226 s:** `list_del corruption, ->next is NULL`, `kernel BUG at
  lib/list_debug.c:52`, kswapd0, `selinux_inode_free_security ← evict ← prune_dcache_sb ←
  shrink_slab ← kswapd`. The lane still finished.

**k6.19 is blind, not clean.** Without the 2449-kxrb reboot there is no second boot, and the
first boot has no kernel console (1642-cc54): its consoles carry 0 kernel-timestamped lines
(the base arm carries ~50). Even squid's abort, a kernel printk, is absent. Its run 2 hit the
lane's 105-min timeout with `image forge ensure still running` (the 2518-ghng shape).

## What this establishes

- **The axes do not separate at this rate.** At 1 fault in 5 on base, a 0/5 on another arm
  is what chance gives about a third of the time. Balloon, memory size and PAC are
  **unexplained by these axes at n=5**, not ruled in or out. Telling a 1-in-5 rate from zero
  needs about n=15 per arm.
- **The fault rate under workload is low, about 2 in 21 visible 7.3.6 lanes (~1 in 10)**, not the 3 in 4
  the first smokes suggested. Those included host-load timeouts (round 1, hypothesis D).
- **A new lead: memory reclaim.** 3 of the 6 kernel faults on record are in a reclaim path:
  - 11-28: `btrfs_extent_map_shrinker_worker`;
  - 12-02 smoke: kswapd0 → `shrink_slab` → `prune_dcache_sb`;
  - 12-02 base/3: kswapd0 → `rb_erase` ← `remove_em`, btrfs extent maps again.
  The image builds peak at about 4.2 GiB (the systemd scope accounting), and the guest has
  zram loaded. Corruption that shows up when reclaim walks freed objects fits a
  use-after-free or a DMA write into reclaimed pages (virtio, under VZ) better than a PAC fault.
- The squid SIGABRT happens on every 7.3.6 lane. It is harmless to the lane, but it is not
  a fault of this class and should get its own look.

## Next (proposed, not started)

1. Make the first boot's kernel console visible (1642-cc54), so the 6.19 arm and every
   provisioning boot can be measured at all.
2. Arms aimed at reclaim, at n≥15: zram off; guest memory raised so builds never reclaim;
   `init_on_free=1` / `slub_debug=FZP` (catch the corruption at the writer, not at reclaim).
3. Classifier fix: count only kernel/PID-1 markers; record squid separately.
