//! 2492-tdev: the platform-neutral local-model catalog and the host device
//! shape every tray recommends from. Pure: no I/O beyond the compiled-in
//! catalog. Platform detectors (DXGI on Windows, sysfs on Linux) live in their
//! own crates and only build a [`HostDevices`].
//!
//! Moved from tillandsias-windows-tray::lemonade_models (2457-lcat).
//!
//! @trace order:2492-tdev, order:2457-lcat

/// The tracked catalog.
pub const CATALOG_TSV: &str = include_str!("../../../images/models/lemonade-catalog.tsv");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Device {
    Gpu,
    Npu,
    Cpu,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Licence {
    Open(String),
    Gated(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Entry {
    pub role: String,
    pub id: String,
    pub device: Device,
    pub size_gb: f64,
    pub licence: Licence,
}

/// Parse the catalog TSV; any malformed row refuses the whole catalog.
pub fn parse_catalog(body: &str) -> Result<Vec<Entry>, String> {
    let mut out = Vec::new();
    for (n, line) in body.lines().enumerate() {
        let line = line.trim_end_matches('\r');
        if line.trim().is_empty() || line.starts_with('#') {
            continue;
        }
        let c: Vec<&str> = line.split('\t').collect();
        let [role, id, device, size, licence] = c[..] else {
            return Err(format!("catalog line {}: want 5 columns", n + 1));
        };
        let device = match device {
            "gpu" => Device::Gpu,
            "npu" => Device::Npu,
            "cpu" => Device::Cpu,
            d => return Err(format!("catalog line {}: unknown device {d}", n + 1)),
        };
        let size_gb: f64 = size
            .parse()
            .map_err(|_| format!("catalog line {}: bad size {size}", n + 1))?;
        let licence = match licence.split_once(':') {
            Some(("open", l)) if !l.is_empty() => Licence::Open(l.to_string()),
            Some(("gated", l)) if !l.is_empty() => Licence::Gated(l.to_string()),
            _ => return Err(format!("catalog line {}: bad licence {licence}", n + 1)),
        };
        if role.is_empty() || id.is_empty() {
            return Err(format!("catalog line {}: empty role or id", n + 1));
        }
        out.push(Entry {
            role: role.to_string(),
            id: id.to_string(),
            device,
            size_gb,
            licence,
        });
    }
    Ok(out)
}

/// The tracked catalog, parsed. The file is checked in, so a parse failure is
/// a build defect the catalog test catches.
pub fn catalog() -> Vec<Entry> {
    parse_catalog(CATALOG_TSV).expect("images/models/lemonade-catalog.tsv parses")
}

/// What this host can run (2492-tdev; one shape for every tray, agreed by the
/// Windows and Linux detectors). `gpu_mem_gb` is what a GPU backend can
/// allocate, floored to whole GB: dedicated VRAM on a discrete part, carveout
/// plus GTT/shared memory on a UMA iGPU. None = no usable GPU, so no GPU row
/// is chosen.
#[derive(Debug, Clone, PartialEq)]
pub struct HostDevices {
    pub gpu_mem_gb: Option<f64>,
    pub gpu_mem_kind: GpuMemKind,
    pub npu: bool,
    /// e.g. "xdna1", "xdna2"; None when there is no NPU or it is unidentified.
    pub npu_gen: Option<String>,
    /// How the values were obtained: "dxgi", "sysfs", "default".
    pub source: &'static str,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GpuMemKind {
    Dedicated,
    Shared,
}

impl HostDevices {
    /// The conservative assumption when detection fails: a 16 GB GPU budget
    /// and no NPU. It only narrows recommendations; the operator's own
    /// downloads always count as ready.
    pub fn fallback() -> Self {
        HostDevices {
            gpu_mem_gb: Some(16.0),
            gpu_mem_kind: GpuMemKind::Dedicated,
            npu: false,
            npu_gen: None,
            source: "default",
        }
    }
}

/// The role's first row this host can place.
pub fn recommend<'a>(cat: &'a [Entry], role: &str, host: &HostDevices) -> Option<&'a Entry> {
    cat.iter()
        .filter(|e| e.role == role)
        .find(|e| match e.device {
            Device::Gpu => host.gpu_mem_gb.is_some_and(|v| e.size_gb <= v),
            Device::Npu => host.npu,
            Device::Cpu => true,
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One HostDevices value gives one answer, whichever tray asks: the
    /// recommendation is a function of the value alone, not the platform.
    #[test]
    fn same_host_value_gives_same_recommendations_on_every_platform() {
        let cat = catalog();
        let uma = HostDevices {
            gpu_mem_gb: Some(32.0),
            gpu_mem_kind: GpuMemKind::Shared,
            npu: true,
            npu_gen: Some("xdna1".into()),
            source: "sysfs",
        };
        let as_windows = HostDevices {
            source: "dxgi",
            ..uma.clone()
        };
        let mut roles: Vec<&str> = cat.iter().map(|e| e.role.as_str()).collect();
        roles.dedup();
        for role in roles {
            assert_eq!(
                recommend(&cat, role, &uma).map(|e| &e.id),
                recommend(&cat, role, &as_windows).map(|e| &e.id),
                "role {role}"
            );
        }
        // the fallback never claims an NPU, so a role with an NPU row must
        // not be placed on it through the NPU
        for e in cat.iter().filter(|e| e.device == Device::Npu) {
            assert!(
                recommend(std::slice::from_ref(e), &e.role, &HostDevices::fallback()).is_none()
            );
            assert!(recommend(std::slice::from_ref(e), &e.role, &uma).is_some());
        }
    }
}
