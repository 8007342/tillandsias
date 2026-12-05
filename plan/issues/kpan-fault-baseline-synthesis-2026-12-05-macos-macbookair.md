# kpan fault baseline: every arm so far, by kernel × filesystem × arm (2026-12-05)

@trace order:2521-kpan, order:2567-ctfs

Filed by tlatoanis-macbook-air at macuahuitl's request, so the 2567-ctfs re-run on the next cut
has its baseline in one place. **A synthesis of measurements already filed, not a new one.**
Every count below is copied from a round report or a results.tsv row on this host. Sources:

- R1: `plan/issues/kpan-measurement-2026-12-01-macos-macbookair.md`, `target/kpan/results*.tsv`
- R2: `plan/issues/kpan-measurement-round2-2026-12-02-macos-macbookair.md`, `target/kpan2/results.tsv`
- R3: `plan/issues/kpan-measurement-round3-2026-12-03-macos-macbookair.md`, `target/kpan3/results.tsv`
- R4: `plan/issues/kpan-measurement-round4-2026-12-04-macos-macbookair.md`, `target/kpan4/results.tsv`
- R5: `plan/index.d/20261205t142921z-2567-ctfs-xfs-arm-blocked-and-control-fault-tlatoani.yaml`, `target/kpan4/ctfs-*`

**What "kernel fault" means here:** a kernel Oops, BUG, list or rbtree corruption, or a PID-1
crash on the guest console. It is not a lane that failed for another reason. Guest: 8 vCPU,
8 GiB, balloon on, unless the arm says otherwise. Root filesystem and `/var/lib/containers` are
btrfs, except on the ctfs-xfs arms.

## Arms

| Round | Release | Arm | Kernel | `/var/lib/containers` fs | n | Kernel faults | Other outcomes | Fault signature(s) |
|---|---|---|---|---|---|---|---|---|
| R1 | v56.11.30.1 | b8on-7.3.6, quiet host | 7.3.6 | btrfs | 5 | **0/5** | 5 clean (idle boot to Ready) | — |
| R1 | v56.11.30.1 | b8on-7.3.6, loaded host (ollama) | 7.3.6 | btrfs | 5 | **0/5** | 1 clean, 4 no Ready in 300 s, no marker (host free memory 19 % and 12 % on two) | — |
| R2 | v56.12.2.1 | base-8on | 7.3.6 | btrfs | 5 | **1/5** | 4 lane exit 0 | kswapd0 `rb_erase ← remove_em` (btrfs extent map) |
| R2 | v56.12.2.1 | balloonoff-8 | 7.3.6 | btrfs | 5 | **0/5** | 5 lane exit 0 | — |
| R2 | v56.12.2.1 | mem4-on (4 GiB) | 7.3.6 | btrfs | 5 | **0/5** | 5 lane exit 0 | — |
| R2 | v56.12.2.1 | nopauth-8on (`arm64.nopauth`) | 7.3.6 | btrfs | 5 | **0/5** | 5 lane exit 0 | — |
| R2 | v56.12.2.1 | k6.19-8on | 6.19.10 | btrfs | 5 | not measurable (no kernel console) | 4 exit 0, 1 exit 124 | — |
| R3 | v56.12.2.1 | base-8on | 7.3.6 | btrfs | 15 | **0/15** | 11 exit 0, 4 provider-limit timeouts | — |
| R3 | v56.12.2.1 | zramoff-8on (`systemd.zram=0`) | 7.3.6 | btrfs | 15 | **0/15** | 12 exit 0, 3 provider-limit timeouts | — |
| R3 | v56.12.2.1 | slubdebug-8on (`init_on_free=1 slub_debug=FZP`) | 7.3.6 | btrfs | 15 | **2/15** | 10 exit 0, 3 provider-limit timeouts | zeroed slab page freed by `btrfs_detach_folio_state` (kswapd); `btrfs_extent_map_shrinker_worker` list_del |
| R4 | v56.12.3.1 | console-check-base | 6.19.10 first boot, 7.3.6 after the 2449-kxrb reboot | btrfs | 1 | **1/1** | rc=124 after the fault | `list_del corruption, ->next is NULL` in `btrfs_extent_map_shrinker_worker` |
| R4 | v56.12.3.1 | k6.19-8on (upgrade skipped) | 6.19.10 | btrfs | 15 | **0/15** | 15/15 `ok:lane:stopped-at-forge-launch` | — |
| R4 | v56.12.3.1 | ctfs-xfs-8on | 7.3.6 | xfs (late-attached disk) | 11 | not measurable | 11 lane failed, no marker (the disk never attached before #1859) | — |
| R5 | v56.12.5.1 | ctfs-btrfs-control | 7.3.6 | btrfs (late-attached disk unused) | 1 | **1/1** | fault at t=239.99 s, host free memory 79 % | `BUG: Bad rss-counter state mm type:MM_ANONPAGES val:3`, Comm systemd-userwor |
| R5 | v56.12.5.1 | ctfs-xfs | 7.3.6 | xfs | 2 | not measurable | 2 lane failed, no marker: `tillandsias-provision-resume` failed about 3 s into the resumed boot (fix #1897 rides the next cut) | — |

## Smokes of the same releases (base settings, not part of any arm)

| When | Release | Kernel | Fault |
|---|---|---|---|
| 11-28 | v56.11.28.1 | 6.19.10 | Undefined instruction `virtio_transport_get_local_cid+0x0` (vsock), then `btrfs_extent_map_shrinker_worker` |
| 12-01 | v56.11.30.1, run 2 | 7.3.6 | Oops in `rb_insert_color ← ep_insert ← epoll_ctl`, PID 1, then panic |
| 12-01 | v56.11.30.1, quiet smoke | 7.3.6 | userspace SEGV in PID 1 (systemd), frozen |
| 12-02 | v56.12.2.1 | 7.3.6 | kswapd0 `list_del corruption`, `selinux_inode_free_security ← prune_dcache_sb` |

## Rollup by kernel × filesystem (arm runs only, measurable runs)

| Kernel | `/var/lib/containers` fs | Measurable runs | Kernel faults | btrfs in the trace |
|---|---|---|---|---|
| 7.3.6 | btrfs | 77 (R1 10, R2 20, R3 45, R4 console-check 1, R5 control 1) | **5**: R2 base/3, R3 slub ×2, R4 console-check (after the reboot onto 7.3.6), R5 control | 4 of 5 (R5's rss-counter BUG names no fs) |
| 6.19.10 | btrfs | 15 (R4 k6.19; R2's 5 had no kernel console) | **0** | — |
| 7.3.6 | xfs | **0** (13 runs, none reached the workload) | — | — |

Smokes add 4 more faults on 7.3.6 (one of them btrfs-adjacent through kswapd/dcache) and 1 on 6.19.10 (11-28, btrfs shrinker after a vsock fault).

## What the ctfs re-run needs to answer

- **The question:** on 7.3.6, do the faults follow btrfs? xfs n=15 against the btrfs base rate.
  The base rate is about 5 in 77 arm runs, closer to 1 in 7 under slub_debug, so n=15 is enough
  to see a large shift and not a small one.
- **The control already ran once on v56.12.5.1 and faulted** (R5). Its fault, a bad rss-counter,
  is not a btrfs trace. That is the strongest hint so far that the btrfs-only story is
  incomplete.
- **6.19.10 is 0/15 on btrfs under the same workload.** That still points at the 7.3 kernel's
  btrfs, or 7.3 with VZ, more than at the host.
- **Unmeasured:** every xfs run. Not one has reached the workload yet. The first xfs arm with a
  readable result will be on the cut carrying #1897.
