//! This host's memory for `gpu.status`, read here: RAM from /proc/meminfo, and
//! each GPU from nvidia-smi or amdgpu's sysfs counters. The same shape as the
//! block a Windows tray relays (`tillandsias_lemonade_relay::memory`), read on
//! the call; nothing polls.
//! @trace order:2918-gnyp (openspec/changes/resource-aware-agents, not archived)
// Tests never read the machine they run on, so the reader is unused there.
#![cfg_attr(any(test, not(target_os = "linux")), allow(dead_code))]

use serde_json::{Value, json};
use tillandsias_lemonade_relay::memory::display_reserve_bytes;

/// One amdgpu card's sysfs counters, in bytes.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct AmdCounters {
    pub kind: Option<&'static str>,
    pub vram_total: u64,
    pub vram_used: u64,
    pub gtt_total: u64,
    pub gtt_used: u64,
}

/// `nvidia-smi --query-gpu=...` fields, in the order [`block`] reads them.
pub const NVIDIA_QUERY: &str = "index,memory.total,memory.used,memory.free";

/// A `/proc/meminfo` field, in MiB.
fn meminfo_mib(body: &str, field: &str) -> Option<u64> {
    let line = body
        .lines()
        .find_map(|l| l.strip_prefix(field)?.strip_prefix(':'))?;
    let kib: u64 = line.split_whitespace().next()?.parse().ok()?;
    Some(kib / 1024)
}

fn gpu(
    kind: Option<&str>,
    total: Option<u64>,
    used: Option<u64>,
    free: Result<u64, &str>,
) -> Value {
    let mut out = json!({
        "kind": kind,
        "total_mib": total,
        "used_mib": used,
        "free_mib": free.ok(),
    });
    if let Err(why) = free {
        out["reason"] = why.into();
    }
    out
}

fn amd_gpu(c: &AmdCounters, ram_free: Option<u64>) -> Value {
    if c.kind == Some("discrete") {
        // Its GTT is spill-over into RAM, not its own memory.
        let free = (c.vram_total.saturating_sub(c.vram_used)) >> 20;
        let (total, used) = (c.vram_total >> 20, c.vram_used >> 20);
        return gpu(c.kind, Some(total), Some(used), Ok(free));
    }
    let total = c.vram_total + c.gtt_total;
    let reserve = display_reserve_bytes(total) >> 20;
    let vram_free = c.vram_total.saturating_sub(c.vram_used) >> 20;
    let gtt_free = c.gtt_total.saturating_sub(c.gtt_used) >> 20;
    let free = match ram_free {
        Some(r) => Ok((vram_free + gtt_free.min(r)).saturating_sub(reserve)),
        None => Err("host-ram-unmeasured"),
    };
    let used = (c.vram_used + c.gtt_used) >> 20;
    let mut out = gpu(c.kind, Some(total >> 20), Some(used), free);
    out["display_reserve_mib"] = reserve.into();
    out
}

/// Pure: the block. `nvidia` is the csv,noheader,nounits answer to
/// [`NVIDIA_QUERY`] (None: no such tool) and `nvidia_kind` the memory model
/// the hardware evidence gives those cards.
pub fn block(
    meminfo: &str,
    nvidia: Option<&str>,
    nvidia_kind: Option<&str>,
    amd: &[AmdCounters],
) -> Value {
    let ram_free = meminfo_mib(meminfo, "MemAvailable");
    let mut ram = json!({ "total_mib": meminfo_mib(meminfo, "MemTotal"), "free_mib": ram_free });
    if ram_free.is_none() {
        ram["reason"] = "host-ram-unmeasured".into();
    }
    let cards = nvidia
        .unwrap_or("")
        .lines()
        .filter(|l| !l.trim().is_empty());
    let mut gpus: Vec<Value> = cards
        .map(|line| {
            let f: Vec<Option<u64>> = line.split(',').map(|x| x.trim().parse().ok()).collect();
            let at = |i: usize| f.get(i).copied().flatten();
            gpu(
                nvidia_kind,
                at(1),
                at(2),
                at(3).ok_or("gpu-counter-unreadable"),
            )
        })
        .collect();
    gpus.extend(amd.iter().map(|c| amd_gpu(c, ram_free)));
    json!({ "ram": ram, "gpus": gpus })
}

/// The amdgpu cards under a sysfs root ("/sys", or a fixture tree), in card
/// order. A card without the VRAM counters is not amdgpu and is skipped.
pub fn amd_counters_at(sys: &std::path::Path) -> Vec<AmdCounters> {
    let Ok(entries) = std::fs::read_dir(sys.join("class/drm")) else {
        return Vec::new();
    };
    let mut cards: Vec<_> = entries
        .flatten()
        .filter(|c| {
            let n = c.file_name().to_string_lossy().into_owned();
            n.starts_with("card") && !n.contains('-')
        })
        .map(|c| c.path().join("device"))
        .collect();
    cards.sort();
    cards
        .iter()
        .filter_map(|dev| {
            let read = |name: &str| -> Option<u64> {
                std::fs::read_to_string(dev.join(name))
                    .ok()?
                    .trim()
                    .parse()
                    .ok()
            };
            let vram_total = read("mem_info_vram_total")?;
            let ev = crate::accel_probe::GpuMemoryEvidence {
                vram_total: Some(vram_total),
                vis_vram_total: read("mem_info_vis_vram_total"),
                largest_prefetchable_bar: std::fs::read_to_string(dev.join("resource"))
                    .ok()
                    .map(|s| crate::accel_probe::largest_prefetchable_bar(&s)),
            };
            Some(AmdCounters {
                kind: crate::accel_probe::memory_model_from_evidence(&ev),
                vram_total,
                vram_used: read("mem_info_vram_used")?,
                gtt_total: read("mem_info_gtt_total").unwrap_or(0),
                gtt_used: read("mem_info_gtt_used").unwrap_or(0),
            })
        })
        .collect()
}

/// This host's block, read now. None off Linux, and in a VM guest, whose RAM
/// is not the host's. Tests never read the machine they run on.
#[cfg(all(target_os = "linux", not(test)))]
pub fn read() -> Option<Value> {
    if crate::lemonade_lane::marker_present(
        std::path::Path::new(crate::lemonade_lane::STATE_DIR),
        crate::lemonade_lane::VM_GUEST_MARKER,
    ) {
        return None;
    }
    let meminfo = std::fs::read_to_string("/proc/meminfo").unwrap_or_default();
    let nvidia = std::process::Command::new("nvidia-smi")
        .args([
            &format!("--query-gpu={NVIDIA_QUERY}"),
            "--format=csv,noheader,nounits",
        ])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned());
    let kind = nvidia
        .as_ref()
        .and_then(|_| crate::accel_probe::nvidia_memory_model());
    Some(block(
        &meminfo,
        nvidia.as_deref(),
        kind,
        &amd_counters_at(std::path::Path::new("/sys")),
    ))
}

#[cfg(not(all(target_os = "linux", not(test))))]
pub fn read() -> Option<Value> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    const GIB: u64 = 1 << 30;
    const MEMINFO: &str =
        "MemTotal:       131072000 kB\nMemFree:  1 kB\nMemAvailable:   10240000 kB\n";

    /// macuahuitl (RTX A5000), 2026-12-18, two 35B models, a 4B and the
    /// embedder resident. Total less used is 1467; the driver says 1030 free.
    #[test]
    fn a_discrete_cards_free_is_the_drivers_own_figure() {
        let m = block(
            MEMINFO,
            Some("0, 24564, 23097, 1030\n"),
            Some("discrete"),
            &[],
        );
        let g = &m["gpus"][0];
        assert_eq!(g["kind"], "discrete", "{m}");
        assert_eq!(g["total_mib"], 24_564);
        assert_eq!(g["used_mib"], 23_097);
        assert_eq!(g["free_mib"], 1_030);
        assert_eq!(m["ram"]["total_mib"], 128_000);
        assert_eq!(m["ram"]["free_mib"], 10_000);
    }

    #[test]
    fn a_figure_nvidia_smi_cannot_give_is_null_with_a_reason() {
        let m = block(
            MEMINFO,
            Some("0, [N/A], [N/A], [N/A]\n1, 8192, 92, 8100\n"),
            None,
            &[],
        );
        let g = &m["gpus"][0];
        assert!(g["total_mib"].is_null() && g["free_mib"].is_null(), "{m}");
        assert_eq!(g["reason"], "gpu-counter-unreadable");
        // The kind has no evidence, but the driver's own free figure stands.
        assert!(m["gpus"][1]["kind"].is_null(), "{m}");
        assert_eq!(m["gpus"][1]["free_mib"], 8_100);
    }

    #[test]
    fn an_integrated_cards_free_is_capped_by_ram_less_the_display_reserve() {
        let apu = AmdCounters {
            kind: Some("unified"),
            vram_total: 2 * GIB,
            vram_used: 2 * GIB,
            gtt_total: 30 * GIB,
            gtt_used: 2 * GIB,
        };
        let m = block(MEMINFO, None, None, &[apu]);
        let g = &m["gpus"][0];
        assert_eq!(g["kind"], "unified", "{m}");
        assert_eq!(g["total_mib"], 32 * 1024);
        assert_eq!(g["used_mib"], 4 * 1024);
        // 28 GiB by the counter, 10000 MiB of RAM, 10% of 32 GiB reserved.
        let reserve = g["display_reserve_mib"].as_u64().unwrap();
        assert!((3_276..=3_277).contains(&reserve), "{m}");
        assert_eq!(g["free_mib"], 10_000 - reserve);
        let blind = block("", None, None, &[apu]);
        assert!(blind["gpus"][0]["free_mib"].is_null(), "{blind}");
        assert_eq!(blind["gpus"][0]["reason"], "host-ram-unmeasured");
        assert_eq!(blind["ram"]["reason"], "host-ram-unmeasured");
    }

    #[test]
    fn sysfs_cards_are_read_and_a_card_without_counters_is_skipped() {
        let sys = tempfile::tempdir().unwrap();
        let put = |card: &str, files: &[(&str, &str)]| {
            let dev = sys.path().join("class/drm").join(card).join("device");
            std::fs::create_dir_all(&dev).unwrap();
            for (name, body) in files {
                std::fs::write(dev.join(name), body).unwrap();
            }
        };
        put("card0", &[("vendor", "0x10de\n")]);
        put(
            "card1",
            &[
                ("mem_info_vram_total", "2147483648\n"),
                ("mem_info_vram_used", "1073741824\n"),
                ("mem_info_gtt_total", "32212254720\n"),
                ("mem_info_gtt_used", "0\n"),
            ],
        );
        put("card1-eDP-1", &[("mem_info_vram_total", "1\n")]);
        let cards = amd_counters_at(sys.path());
        assert_eq!(cards.len(), 1, "{cards:?}");
        assert_eq!(cards[0].vram_used, GIB);
        assert_eq!(cards[0].gtt_total, 30 * GIB);
        assert_eq!(cards[0].kind, None, "no evidence, no guess");
        assert!(amd_counters_at(std::path::Path::new("absent")).is_empty());
    }

    #[test]
    fn no_gpu_found_is_an_empty_list_with_ram_still_said() {
        let m = block(MEMINFO, None, None, &[]);
        assert_eq!(m["gpus"], serde_json::json!([]), "{m}");
        assert_eq!(m["ram"]["free_mib"], 10_000);
    }
}
