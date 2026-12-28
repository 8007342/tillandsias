# 2521-kpan measurement, round 3: memory-reclaim arms, 2026-12-02/03 (tlatoanis-macbook-air)

**Setup.** Published **v56.12.2.1** (git 11903adc6). Three arms × n=15, interleaved
round-robin, 2026-12-02 10:40Z to 2026-12-03 01:50Z, each a destroy + provision + real
`--opencode` lane. Guest 8 vCPU / 8 GiB, balloon on, kernel 7.3.6-200 after the 2449-kxrb
reboot. Host: Apple M5, 16 GiB, ollama off, 70–79 % host memory free before every run.
Raw data: `target/kpan3/<arm>/<n>/`, `target/kpan3/results.tsv`.

The classifier counts kernel and PID-1 markers only (Oops, kernel BUG, NULL dereference,
panic, list_del corruption, slub Poison/Redzone/Padding reports, systemd `Caught <SEGV>`).
The squid SIGABRT that every 7.3.6 lane shows (round 2) and hung-task warnings are counted
separately, not as faults.

## Result per arm

| Arm | Kernel args | Kernel faults | Lane exit 0 | Lane timeout (provider limit) |
|---|---|---|---|---|
| base-8on | none | **0/15** | 11 | 4 (runs 10–13) |
| zramoff-8on | `systemd.zram=0` | **0/15** | 12 | 3 (runs 10–12) |
| slubdebug-8on | `init_on_free=1 slub_debug=FZP` | **2/15** | 10 | 3 (runs 10–12) |

**The timeouts are not guest faults.** From 14:30Z the forge agent's provider refused every
turn: `blocked:provider-usage-limit:provider=opencode:retry_after=2026-12-03T14:38:53Z`. The
45 lanes used up the opencode quota, so each lane sat until its 105-min timeout. The guests
still ran the image builds and stayed up about an hour each with no fault marker, so those
runs still count as fault-free workload exposure. **Any lane's agent turn is blocked until
2026-12-03T14:38:53Z**, including the 12-03 smoke.

## The two slub_debug faults: both btrfs, one caught as a zeroed slab page

**slubdebug run 2, 243 s, kswapd0.** The first report in the boot:
`BUG kmalloc-part-13-64 (Not tainted): Padding overwritten` at offset 4032, then
`Left Redzone overwritten … First byte 0x0 instead of 0xcc`, then `Object corrupt`. The
redzone dump is **all zeros** across ≥ 0x80 bytes, and the padding at the end of the same
4 KiB slab page is overwritten too. It was detected when btrfs freed the page's state:
`kfree ← btrfs_detach_folio_state ← clear_folio_extent_mapped ← btrfs_release_folio ←
filemap_release_folio ← shrink_folio_list ← … ← kswapd`.

**slubdebug run 5, 189 s, kworker.** `list_del corruption, ->next is NULL`, `kernel BUG at
lib/list_debug.c:52`, in `btrfs_remove_extent_mapping ← btrfs_scan_inode ←
btrfs_extent_map_shrinker_worker`. This is the same function as the 11-28 fault on 6.19.10.

## What three rounds establish (all kernel faults on record, n=7)

| When | Path |
|---|---|
| 11-28 (6.19.10) | vsock `+0x0` Undefined instruction, then **btrfs_extent_map_shrinker_worker** |
| 12-01 smoke | epoll `rb_insert_color`, PID 1 |
| 12-01 smoke | systemd PID 1 SEGV |
| 12-02 smoke | kswapd0 list_del, `selinux_inode_free_security ← prune_dcache_sb` |
| 12-02 r2 base/3 | kswapd0 `rb_erase ← remove_em` (**btrfs extent map**) |
| 12-02 r3 slub/2 | kswapd0, zeroed slab page freed by **btrfs_detach_folio_state** |
| 12-02 r3 slub/5 | **btrfs_extent_map_shrinker_worker**, list_del |

- **Rate on base settings:** 2 kernel faults in 21 workload lanes (the v56.12.2.1
  smoke, round 2 base n=5, round 3 base n=15), about 1 in 10. Round 3's base arm alone was 0/15.
- **zram off changes nothing measurable:** 0/15 on both base and zram-off. That is not
  evidence of memory pressure, so per the coordinator's ruling the "more memory" arm stays out.
- **slub_debug found corruption in 2 of 15 runs**, more than base, though at this n the
  difference is weak: Fisher's exact test, one-sided, p ≈ 0.24. It shows the corruption's
  shape: whole runs of zero bytes in a slab page that was still in use, not an off-by-a-few
  overflow. That fits a page zeroed or rewritten underneath the kernel (a page wrongly
  reused after free, or a device/DMA write) better than a bounds bug in one caller.
- **btrfs is in 4 of the 7 kernel-side faults,** three of them in the extent-map shrinker
  or its folio release under reclaim. The btrfs extent-map shrinker is recent upstream code
  (6.13+). Of every lead so far, this one is the most specific.

**Not concluded:** whether btrfs is the cause or the victim. It owns most of the page-cache
memory being reclaimed, so it also sees most of any random corruption.

## Next (proposed)

1. **The 6.19 arm, now that it can be seen.** #1835 (first-boot kernel console) rides the
   12-03 cut. On that release, check that the console carries kernel lines on the first boot
   (coordinator's request), then rerun `k6.19` at n=15.
2. **A btrfs-versus-platform split:** an arm whose container storage (`/var/lib/containers`)
   is on xfs or ext4 instead of btrfs. If the faults move with btrfs, it is btrfs; if they
   stay, the zero-filled pages point below the filesystem (VZ memory or virtio). This needs a
   measurement-only setting, so a small code change, and it is the coordinator's call.
3. **Lanes without the agent:** the arms need only the image builds, not an agent turn.
   A lane mode that stops at the forge launch would stop measurement from spending provider
   quota (this round used up opencode's).
