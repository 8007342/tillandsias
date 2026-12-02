//! 2492-tdev, Windows side: build the shared [`HostDevices`] from DXGI adapter
//! enumeration and PnP device presence, without admin.
//!
//! GPU: `IDXGIFactory1::EnumAdapters1` → `DXGI_ADAPTER_DESC1`. Software
//! adapters (Microsoft Basic Render Driver) are skipped. The adapter with the
//! largest budget wins.
//!
//! Budget rule, matching the Linux sysfs detector (carveout + GTT, floored):
//! - an adapter with at least [`DISCRETE_MIN_DEDICATED`] of dedicated memory
//!   is treated as discrete: `gpu_mem_gb = floor(DedicatedVideoMemory)`,
//!   `Dedicated`. Its SharedSystemMemory is spill-over, not a budget.
//! - below that it is a UMA iGPU: `gpu_mem_gb = floor(DedicatedVideoMemory +
//!   SharedSystemMemory)`, `Shared`. On Windows the dedicated figure is the
//!   BIOS carveout and SharedSystemMemory is the WDDM shared segment (half of
//!   RAM by default), the same pair Linux reads as vram + GTT.
//!
//! NPU: any present device in the ComputeAccelerator setup class
//! (`{f01a9d53-3ff6-48d2-9f97-c8a7004be10c}`), read with SetupAPI. The AMD
//! IPU's PCI device id names the generation (1502 = XDNA1, 17F0 = XDNA2).

use tillandsias_core::local_models::{GpuMemKind, HostDevices};

const GIB: f64 = (1u64 << 30) as f64;

/// Dedicated memory at or above this marks a discrete GPU. UMA carveouts on
/// current AMD/Intel laptops are 0.5–2 GB by default (doris: 2 GB on a Radeon
/// 890M); discrete parts start at 4 GB in practice.
pub const DISCRETE_MIN_DEDICATED: u64 = 4 << 30;

/// One DXGI adapter, as `DXGI_ADAPTER_DESC1` reports it.
#[derive(Debug, Clone, PartialEq)]
pub struct AdapterDesc {
    pub name: String,
    pub vendor_id: u32,
    pub device_id: u32,
    pub dedicated: u64,
    pub shared: u64,
    /// `DXGI_ADAPTER_FLAG_SOFTWARE`.
    pub software: bool,
}

impl AdapterDesc {
    /// Microsoft Basic Render Driver / WARP, by flag or by its well-known ids.
    fn is_software(&self) -> bool {
        self.software || (self.vendor_id == 0x1414 && self.device_id == 0x8c)
    }
}

/// The generation an NPU's hardware id names, when known.
pub fn npu_gen_from_hwid(hwid: &str) -> Option<String> {
    let h = hwid.to_ascii_uppercase();
    if !h.contains("VEN_1022") {
        return None;
    }
    if h.contains("DEV_1502") {
        Some("xdna1".into())
    } else if h.contains("DEV_17F0") {
        Some("xdna2".into())
    } else {
        None
    }
}

/// Pure mapping: adapters and the hardware ids of present ComputeAccelerator
/// devices to the shared shape. Nothing usable at all → the shared fallback.
pub fn host_devices_from(adapters: &[AdapterDesc], npu_hwids: &[String]) -> HostDevices {
    let mut best: Option<(f64, GpuMemKind)> = None;
    for a in adapters.iter().filter(|a| !a.is_software()) {
        let cand = if a.dedicated >= DISCRETE_MIN_DEDICATED {
            (a.dedicated as f64 / GIB, GpuMemKind::Dedicated)
        } else {
            (
                a.dedicated.saturating_add(a.shared) as f64 / GIB,
                GpuMemKind::Shared,
            )
        };
        let cand = (cand.0.floor(), cand.1);
        if cand.0 >= 1.0 && best.is_none_or(|b| cand.0 > b.0) {
            best = Some(cand);
        }
    }
    let npu = !npu_hwids.is_empty();
    let npu_gen = npu_hwids.iter().find_map(|h| npu_gen_from_hwid(h));
    match best {
        None if !npu => HostDevices::fallback(),
        _ => HostDevices {
            gpu_mem_gb: best.map(|b| b.0),
            gpu_mem_kind: best.map_or(GpuMemKind::Shared, |b| b.1),
            npu,
            npu_gen,
            source: "dxgi",
        },
    }
}

/// This host's devices. A failed probe degrades to the shared fallback.
#[cfg(target_os = "windows")]
pub fn host_devices() -> HostDevices {
    match probe::adapters() {
        Ok(adapters) => host_devices_from(&adapters, &probe::npu_hwids()),
        Err(e) => {
            tracing::warn!(error = %e, "DXGI adapter enumeration failed; using fallback devices");
            HostDevices::fallback()
        }
    }
}

#[cfg(not(target_os = "windows"))]
pub fn host_devices() -> HostDevices {
    HostDevices::fallback()
}

#[cfg(target_os = "windows")]
mod probe {
    use super::AdapterDesc;
    use windows::Win32::Devices::DeviceAndDriverInstallation::{
        DIGCF_PRESENT, SP_DEVINFO_DATA, SPDRP_HARDWAREID, SetupDiDestroyDeviceInfoList,
        SetupDiEnumDeviceInfo, SetupDiGetClassDevsW, SetupDiGetDeviceRegistryPropertyW,
    };
    use windows::Win32::Graphics::Dxgi::{
        CreateDXGIFactory1, DXGI_ADAPTER_FLAG_SOFTWARE, IDXGIFactory1,
    };
    use windows::core::{GUID, PCWSTR};

    const COMPUTE_ACCELERATOR: GUID = GUID::from_u128(0xf01a9d53_3ff6_48d2_9f97_c8a7004be10c);

    pub fn adapters() -> windows::core::Result<Vec<AdapterDesc>> {
        // SAFETY: plain COM factory creation and enumeration; every returned
        // interface is owned and released by the `windows` wrappers.
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
            let mut out = Vec::new();
            let mut i = 0;
            while let Ok(adapter) = factory.EnumAdapters1(i) {
                i += 1;
                let d = adapter.GetDesc1()?;
                let len = d.Description.iter().position(|&c| c == 0).unwrap_or(128);
                out.push(AdapterDesc {
                    name: String::from_utf16_lossy(&d.Description[..len]),
                    vendor_id: d.VendorId,
                    device_id: d.DeviceId,
                    dedicated: d.DedicatedVideoMemory as u64,
                    shared: d.SharedSystemMemory as u64,
                    software: d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE.0 as u32 != 0,
                });
            }
            Ok(out)
        }
    }

    /// First hardware id of each present ComputeAccelerator device.
    pub fn npu_hwids() -> Vec<String> {
        let mut out = Vec::new();
        // SAFETY: the device-info set is destroyed before return; the buffer
        // outlives each property read.
        unsafe {
            let Ok(set) = SetupDiGetClassDevsW(
                Some(&COMPUTE_ACCELERATOR),
                PCWSTR::null(),
                None,
                DIGCF_PRESENT,
            ) else {
                return out;
            };
            let mut i = 0;
            loop {
                let mut data = SP_DEVINFO_DATA {
                    cbSize: std::mem::size_of::<SP_DEVINFO_DATA>() as u32,
                    ..Default::default()
                };
                if SetupDiEnumDeviceInfo(set, i, &mut data).is_err() {
                    break;
                }
                i += 1;
                let mut buf = [0u8; 1024];
                let mut need = 0u32;
                let id = SetupDiGetDeviceRegistryPropertyW(
                    set,
                    &data,
                    SPDRP_HARDWAREID,
                    None,
                    Some(&mut buf),
                    Some(&mut need),
                )
                .ok()
                .map(|()| {
                    let wide: Vec<u16> = buf
                        .as_chunks::<2>()
                        .0
                        .iter()
                        .map(|c| u16::from_le_bytes(*c))
                        .take_while(|&c| c != 0)
                        .collect();
                    String::from_utf16_lossy(&wide)
                })
                .unwrap_or_default();
                out.push(id);
            }
            let _ = SetupDiDestroyDeviceInfoList(set);
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const G: u64 = 1 << 30;

    fn adapter(name: &str, vendor: u32, dedicated: u64, shared: u64) -> AdapterDesc {
        AdapterDesc {
            name: name.into(),
            vendor_id: vendor,
            device_id: 0x150e,
            dedicated,
            shared,
            software: false,
        }
    }

    fn basic_render() -> AdapterDesc {
        AdapterDesc {
            name: "Microsoft Basic Render Driver".into(),
            vendor_id: 0x1414,
            device_id: 0x8c,
            dedicated: 0,
            shared: 31 * G,
            software: true,
        }
    }

    #[test]
    fn doris_igpu_sums_carveout_and_shared_and_finds_xdna2() {
        // Radeon 890M: 2 GB carveout + ~30.9 GB shared; XDNA2 NPU present.
        let a = [
            adapter(
                "AMD Radeon(TM) 890M Graphics",
                0x1002,
                2 * G,
                31 * G - G / 10,
            ),
            basic_render(),
        ];
        let npu = ["PCI\\VEN_1022&DEV_17F0&SUBSYS_80012014&REV_10".to_string()];
        let h = host_devices_from(&a, &npu);
        assert_eq!(h.gpu_mem_gb, Some(32.0));
        assert_eq!(h.gpu_mem_kind, GpuMemKind::Shared);
        assert!(h.npu);
        assert_eq!(h.npu_gen.as_deref(), Some("xdna2"));
        assert_eq!(h.source, "dxgi");
    }

    #[test]
    fn discrete_gpu_counts_dedicated_only_and_largest_wins() {
        let a = [
            adapter("iGPU", 0x8086, G / 2, 16 * G),
            adapter("dGPU", 0x10de, 24 * G - 1, 16 * G),
        ];
        let h = host_devices_from(&a, &[]);
        assert_eq!(h.gpu_mem_gb, Some(23.0));
        assert_eq!(h.gpu_mem_kind, GpuMemKind::Dedicated);
        assert!(!h.npu);
        assert_eq!(h.source, "dxgi");
    }

    #[test]
    fn software_adapter_alone_is_the_fallback() {
        assert_eq!(
            host_devices_from(&[basic_render()], &[]),
            HostDevices::fallback()
        );
        assert_eq!(host_devices_from(&[], &[]), HostDevices::fallback());
    }

    #[test]
    fn npu_without_gpu_reports_no_gpu_budget() {
        let h = host_devices_from(&[basic_render()], &["PCI\\VEN_1022&DEV_1502".into()]);
        assert_eq!(h.gpu_mem_gb, None);
        assert!(h.npu);
        assert_eq!(h.npu_gen.as_deref(), Some("xdna1"));
    }

    #[test]
    fn unknown_npu_is_present_without_a_generation() {
        assert_eq!(npu_gen_from_hwid("PCI\\VEN_8086&DEV_7D1D"), None);
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn live_probe_reports_dxgi() {
        let h = host_devices();
        eprintln!("live host devices: {h:?}");
        assert_eq!(h.source, "dxgi");
    }
}
