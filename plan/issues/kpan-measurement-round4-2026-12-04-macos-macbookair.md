# 2521-kpan measurement, round 4: first-boot console check and the 6.19 kernel, 2026-12-04 (tlatoanis-macbook-air)

**Setup.** Published **v56.12.3.1** (git 11ddd2d7f, cosign verified). Every lane ran in the
2566-lstp stop-at-forge-launch mode (`TILLANDSIAS_LANE_STOP_AT_FORGE_LAUNCH_FOR_MEASUREMENT=1`):
the images, vault, mirror and router come up, then the lane stops before the agent, so no
provider turn is spent. Guest 8 vCPU / 8 GiB, balloon on. Host: Apple M5, 16 GiB, ollama off.
Raw data: `target/kpan4/<arm>/<n>/`, `target/kpan4/results.tsv`. Same classifier as round 3.

## Result per arm

| Arm | Kernel | Kernel faults | Lane exit 0 | Stop verdict printed |
|---|---|---|---|---|
| console-check-base (n=1) | 6.19.10 first boot, 7.3.6-200 after the 2449-kxrb reboot | **1/1** | 0 (rc=124, 3600 s) | no; the lane timed out after the fault, before reaching the stop |
| k6.19-8on (n=15) | 6.19.10-300, guest upgrade skipped | **0/15** | 15 | 15/15 `ok:lane:stopped-at-forge-launch:no-provider-turn` |

## The first-boot console check (#1835): passes

The first boot's kernel log now reaches `console.log`. `dmesg --follow` on /dev/hvc0 replays
the ring buffer from 0.067 s: virtio_blk, the BTRFS mounts of vda2 and the identity disk.
`Linux version` itself is absent (it had already left the replay), so the `linux_version` column
in results.tsv reads 0 and is the wrong probe. Use any `[    0.0…]` kernel line instead.

The base run then faulted at 199 s on 7.3.6-200, during the forge image build. The signature
was `list_del corruption, …->next is NULL` and `kernel BUG at lib/list_debug.c:52`, in workqueue
`btrfs_extent_map_shrinker_worker`, the same signature as the round-2 and round-3 faults. The
full oops is captured (`console-check-base/1/console.log` from line 2566). Before #1835 such a fault
was captured only after the reboot.

## Reading

- 6.19.10 at 0/15 under the same workload. 7.3.6 has 7 recorded faults, 4 of them btrfs,
  plus this one. That points at the 7.3 kernel's btrfs, or its interaction with VZ, more than at
  VZ/virtio alone. With n=15 and a per-run fault rate on 7.3.6 of roughly 5–13 %, 0/15 is suggestive,
  not conclusive (p≈0.12–0.5 by chance).
- The discriminator is still 2567-ctfs: 7.3.6 with /var/lib/containers on xfs or ext4, n=15, in
  the 2566-lstp mode. The "more memory" arm stays out: nothing here points at memory pressure.
- Quota: none spent (2566-lstp works live; its third exit criterion is met on v56.12.3.1).
