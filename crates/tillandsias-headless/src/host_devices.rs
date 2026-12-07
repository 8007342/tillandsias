//! 2492-tdev, Linux side: build the shared [`HostDevices`] from sysfs, without
//! root. A thin adapter beside accel_probe; recommendation logic lives in
//! tillandsias_core::local_models.
//!
//! - GPU: for each /sys/class/drm/card*/device exposing amdgpu's
//!   `mem_info_vram_total`, the budget is carveout + `mem_info_gtt_total`,
//!   floored to whole GB. A part whose evidence accel_probe classifies as
//!   discrete reports its VRAM alone as dedicated. Largest card wins.
//! - NPU: /sys/class/accel/accel*/device/vbnv ("RyzenAI-npu1" -> xdna1,
//!   npu4/npu5/npu6 -> xdna2).
//! - Nothing readable: the shared fallback, source=default.
//!
//! @trace order:2492-tdev, order:964-r98h, spec:accel-capability-probe

use std::fs;
use std::path::Path;

use tillandsias_core::local_models::{GpuMemKind, HostDevices};

use crate::accel_probe::{GpuMemoryEvidence, memory_model_from_evidence};

const GIB: f64 = 1024.0 * 1024.0 * 1024.0;

fn read_u64(p: &Path) -> Option<u64> {
    fs::read_to_string(p).ok()?.trim().parse().ok()
}

/// Map an amdxdna `vbnv` string to the shared generation label.
pub fn npu_gen_from_vbnv(vbnv: &str) -> Option<String> {
    let v = vbnv.trim().to_ascii_lowercase();
    let n = v
        .rsplit("npu")
        .next()?
        .trim_matches(|c: char| !c.is_ascii_digit());
    match n.parse::<u32>().ok()? {
        1 => Some("xdna1".into()),
        2..=6 => Some("xdna2".into()),
        _ => None,
    }
}

/// Detect from a sysfs root ("/sys" on a real host; a fixture tree in tests).
pub fn host_devices_at(sys: &Path) -> HostDevices {
    let mut best: Option<(f64, GpuMemKind)> = None;
    if let Ok(cards) = fs::read_dir(sys.join("class/drm")) {
        for c in cards.flatten() {
            let name = c.file_name().to_string_lossy().into_owned();
            if !name.starts_with("card") || name.contains('-') {
                continue;
            }
            let dev = c.path().join("device");
            let Some(vram) = read_u64(&dev.join("mem_info_vram_total")) else {
                continue;
            };
            let ev = GpuMemoryEvidence {
                vram_total: Some(vram),
                vis_vram_total: read_u64(&dev.join("mem_info_vis_vram_total")),
                largest_prefetchable_bar: None,
            };
            let cand = if memory_model_from_evidence(&ev) == Some("discrete") {
                (vram as f64 / GIB, GpuMemKind::Dedicated)
            } else {
                let gtt = read_u64(&dev.join("mem_info_gtt_total")).unwrap_or(0);
                ((vram + gtt) as f64 / GIB, GpuMemKind::Shared)
            };
            let cand = (cand.0.floor(), cand.1);
            if best.is_none_or(|b| cand.0 > b.0) {
                best = Some(cand);
            }
        }
    }
    let mut npu_gen = None;
    let mut npu = false;
    if let Ok(accels) = fs::read_dir(sys.join("class/accel")) {
        for a in accels.flatten() {
            if let Ok(v) = fs::read_to_string(a.path().join("device/vbnv")) {
                npu = true;
                npu_gen = npu_gen.or(npu_gen_from_vbnv(&v));
            }
        }
    }
    match best {
        None if !npu => HostDevices::fallback(),
        _ => HostDevices {
            gpu_mem_gb: best.map(|b| b.0),
            gpu_mem_kind: best.map_or(GpuMemKind::Shared, |b| b.1),
            npu,
            npu_gen,
            source: "sysfs",
        },
    }
}

/// This host's devices.
pub fn host_devices() -> HostDevices {
    host_devices_at(Path::new("/sys"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn w(root: &Path, rel: &str, body: &str) {
        let p = root.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, body).unwrap();
    }

    /// memo's host, as measured 2026-11-30: Radeon 780M (3 GiB carveout,
    /// 30531 MiB GTT) and a RyzenAI-npu1.
    #[test]
    fn hawk_point_fixture_gives_32_shared_and_xdna1() {
        let d = tempfile::tempdir().unwrap();
        let r = d.path();
        w(
            r,
            "class/drm/card1/device/mem_info_vram_total",
            "3221225472\n",
        );
        w(
            r,
            "class/drm/card1/device/mem_info_vis_vram_total",
            "3221225472\n",
        );
        w(
            r,
            "class/drm/card1/device/mem_info_gtt_total",
            "32014073856\n",
        );
        w(r, "class/drm/card1-eDP-1/device/mem_info_vram_total", "1\n");
        w(r, "class/accel/accel0/device/vbnv", "RyzenAI-npu1\n");
        let h = host_devices_at(r);
        assert_eq!(h.gpu_mem_gb, Some(32.0));
        assert_eq!(h.gpu_mem_kind, GpuMemKind::Shared);
        assert!(h.npu);
        assert_eq!(h.npu_gen.as_deref(), Some("xdna1"));
        assert_eq!(h.source, "sysfs");
    }

    #[test]
    fn empty_sysfs_falls_back() {
        let d = tempfile::tempdir().unwrap();
        assert_eq!(host_devices_at(d.path()), HostDevices::fallback());
    }

    #[test]
    fn vbnv_generations() {
        assert_eq!(npu_gen_from_vbnv("RyzenAI-npu4").as_deref(), Some("xdna2"));
        assert_eq!(npu_gen_from_vbnv("garbage"), None);
    }
}
