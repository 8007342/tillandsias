//! Order 2656-qc8s: is there an Intel NPU here that OpenVINO can serve, and
//! does the role map's N placement row apply?
//!
//! The probe reads three signals and loads nothing:
//! 1. `<root>/sys/class/accel/accel*/device/uevent` names `DRIVER=intel_vpu`
//!    (the same read `accel_probe::enumerate_npus` makes; `amdxdna` is an AMD
//!    XDNA NPU, served by FastFlowLM, never by OpenVINO);
//! 2. the device node `<root>/dev/accel/<accelN>` exists;
//! 3. the host Lemonade's `GET /api/v1/system-info` lists an OpenVINO recipe
//!    with a backend whose `devices` name the NPU and whose state is not
//!    `unsupported`.
//!
//! All three give the token [`TOKEN`]. Order 2945-5zut adds the AMD sibling
//! ([`npu_signal`]): an `amdxdna` device with its node and a system-info that
//! lists FastFlowLM's NPU backend as installed give [`AMD_TOKEN`], which the
//! `NF` row requires. Otherwise there is no N placement and a
//! named reason says why. The role map's `placement` block
//! (images/default/local-models-roles.json) orders rows N, I, G, C (NPU, iGPU,
//! GPU, CPU); [`select_row`] takes the first row whose `requires` token is
//! present. The router owns load and pull: this module chooses nothing to
//! download and shows nothing to the user; its answer is one field of the
//! `--experts-plan` report.
//!
//! @trace order:2656-qc8s, order:2778-47r5, spec:accel-capability-probe

use std::path::Path;

/// The token an Intel NPU that OpenVINO can serve gives.
pub(crate) const TOKEN: &str = "npu:intel:openvino";

/// Why there is no N placement.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NoNpu {
    /// No `/sys/class/accel`: no accel-class driver is bound on this kernel.
    NoAccelClass,
    /// Accel devices exist, none bound to `intel_vpu`, and one is `amdxdna`.
    AmdNpuOnly,
    /// Accel devices exist, none bound to `intel_vpu` or `amdxdna`.
    NoIntelNpu,
    /// An `intel_vpu` device with no `/dev/accel` node: not delivered.
    DeviceNodeMissing,
    /// The NPU is here, but the host Lemonade lists no OpenVINO NPU backend
    /// (or did not answer `system-info`).
    OpenvinoEngineMissing,
    /// An `amdxdna` device with no `/dev/accel` node: not delivered.
    AmdDeviceNodeMissing,
    /// The AMD NPU is here, but the host Lemonade does not list FastFlowLM's
    /// NPU backend as installed (or did not answer `system-info`).
    FlmEngineMissing,
}

impl NoNpu {
    pub(crate) fn token(self) -> &'static str {
        match self {
            NoNpu::NoAccelClass => "no-accel-class",
            NoNpu::AmdNpuOnly => "amd-npu-not-openvino",
            NoNpu::NoIntelNpu => "no-intel-npu",
            NoNpu::DeviceNodeMissing => "intel-npu-device-node-missing",
            NoNpu::OpenvinoEngineMissing => "openvino-npu-engine-missing",
            NoNpu::AmdDeviceNodeMissing => "amd-npu-device-node-missing",
            NoNpu::FlmEngineMissing => "flm-npu-engine-missing",
        }
    }
}

/// Pure over `root`: the Intel NPU signal, or the reason there is none.
/// `system_info` is the host Lemonade's `GET /api/v1/system-info` body.
pub(crate) fn intel_npu_signal(root: &Path, system_info: Option<&str>) -> Result<String, NoNpu> {
    let accel = root.join("sys/class/accel");
    let entries = std::fs::read_dir(&accel).map_err(|_| NoNpu::NoAccelClass)?;
    let mut names: Vec<String> = entries
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with("accel"))
        .collect();
    names.sort();
    let mut amd = false;
    let mut intel: Vec<String> = Vec::new();
    for n in &names {
        let uevent =
            std::fs::read_to_string(accel.join(n).join("device/uevent")).unwrap_or_default();
        match uevent
            .lines()
            .find_map(|l| l.strip_prefix("DRIVER="))
            .map(str::trim)
        {
            Some("intel_vpu") => intel.push(n.clone()),
            Some("amdxdna") => amd = true,
            _ => {}
        }
    }
    if intel.is_empty() {
        return Err(if amd {
            NoNpu::AmdNpuOnly
        } else if names.is_empty() {
            NoNpu::NoAccelClass
        } else {
            NoNpu::NoIntelNpu
        });
    }
    if !intel
        .iter()
        .any(|n| root.join("dev/accel").join(n).exists())
    {
        return Err(NoNpu::DeviceNodeMissing);
    }
    if !system_info.is_some_and(openvino_serves_npu) {
        return Err(NoNpu::OpenvinoEngineMissing);
    }
    Ok(TOKEN.to_string())
}

/// The token an AMD XDNA NPU that the host Lemonade's FastFlowLM serves gives
/// (order 2945-5zut). The role map's `NF` row requires it.
pub(crate) const AMD_TOKEN: &str = "npu:amd:flm";

/// Pure over `root`: the NPU signal, Intel first, then AMD. An Intel NPU's
/// answer, token or miss, is returned unchanged; only the `amd-npu-not-openvino`
/// miss goes on to the AMD path: an `amdxdna` device with its `/dev/accel` node
/// AND a system-info that lists FastFlowLM's NPU backend as installed. The
/// device alone is not enough, and neither is system-info alone.
pub(crate) fn npu_signal(root: &Path, system_info: Option<&str>) -> Result<String, NoNpu> {
    match intel_npu_signal(root, system_info) {
        Err(NoNpu::AmdNpuOnly) => amd_npu_signal(root, system_info),
        other => other,
    }
}

fn amd_npu_signal(root: &Path, system_info: Option<&str>) -> Result<String, NoNpu> {
    let accel = root.join("sys/class/accel");
    let amd: Vec<String> = std::fs::read_dir(&accel)
        .map_err(|_| NoNpu::NoAccelClass)?
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with("accel"))
        .filter(|n| {
            std::fs::read_to_string(accel.join(n).join("device/uevent"))
                .unwrap_or_default()
                .lines()
                .any(|l| l.trim() == "DRIVER=amdxdna")
        })
        .collect();
    if !amd.iter().any(|n| root.join("dev/accel").join(n).exists()) {
        return Err(NoNpu::AmdDeviceNodeMissing);
    }
    if !system_info.is_some_and(flm_serves_npu) {
        return Err(NoNpu::FlmEngineMissing);
    }
    Ok(AMD_TOKEN.to_string())
}

/// Pure: whether a Lemonade `system-info` body lists the `flm` recipe's `npu`
/// backend with state `installed`. Measured shape on yoga, 2026-12-17:
/// `recipes.flm.backends.npu = {"devices":["amd_npu"],"state":"installed",
/// "version":"v1.0.14",...}`; before the lane installs it the state is not
/// `installed`.
pub(crate) fn flm_serves_npu(system_info: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(system_info)
        .ok()
        .is_some_and(|v| v["recipes"]["flm"]["backends"]["npu"]["state"] == "installed")
}

/// Pure: whether a Lemonade `system-info` body lists an OpenVINO recipe with
/// a backend that names the NPU among its devices and is not `unsupported`.
/// UNMEASURED against a Lemonade that ships an OpenVINO NPU recipe (2026.50.5
/// has none); the shape is Lemonade's `recipes.<recipe>.backends.<backend>`.
pub(crate) fn openvino_serves_npu(system_info: &str) -> bool {
    let Ok(v) = serde_json::from_str::<serde_json::Value>(system_info) else {
        return false;
    };
    let Some(recipes) = v.get("recipes").and_then(|r| r.as_object()) else {
        return false;
    };
    recipes
        .iter()
        .filter(|(name, _)| name.to_ascii_lowercase().contains("openvino"))
        .filter_map(|(_, r)| r.get("backends").and_then(|b| b.as_object()))
        .flat_map(|b| b.values())
        .any(|b| {
            let npu = b
                .get("devices")
                .and_then(|d| d.as_array())
                .is_some_and(|d| {
                    d.iter().any(|x| {
                        x.as_str()
                            .is_some_and(|s| s.to_ascii_lowercase().contains("npu"))
                    })
                });
            let state = b.get("state").and_then(|s| s.as_str()).unwrap_or("");
            npu && state != "unsupported"
        })
}

/// The row a placement block selects, and why each earlier row was skipped.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Selection {
    pub row: Option<String>,
    pub skipped: Vec<(String, String)>,
}

/// Pure: walk the role map's `placement.order` and take the first row whose
/// `requires` token is in `tokens`. A skipped N row carries `npu_reason`.
pub(crate) fn select_row(
    roles: &serde_json::Value,
    tokens: &[&str],
    npu_reason: Option<NoNpu>,
) -> Selection {
    let block = &roles["placement"];
    let mut skipped = Vec::new();
    for r in block["order"].as_array().into_iter().flatten() {
        let Some(id) = r.as_str() else { continue };
        let need = block["rows"][id]["requires"].as_str().unwrap_or("");
        if !need.is_empty() && tokens.contains(&need) {
            return Selection {
                row: Some(id.to_string()),
                skipped,
            };
        }
        let why = match (block["rows"][id]["device"].as_str(), npu_reason) {
            (Some("npu"), Some(r)) => r.token().to_string(),
            _ => format!("{need}-absent"),
        };
        skipped.push((id.to_string(), why));
    }
    Selection { row: None, skipped }
}

/// The `--experts-plan` report field: the signal and whether the N row
/// applies. Reads files and one Lemonade GET; loads nothing.
pub(crate) fn host_report() -> serde_json::Value {
    let info = crate::lemonade_host::http_call(
        crate::lemonade_host::PROBE_HOST,
        crate::lemonade_host::PROBE_PORT,
        "GET",
        "/api/v1/system-info",
        None,
        std::time::Duration::from_secs(5),
    )
    .ok()
    .filter(|(c, _)| *c == 200)
    .map(|(_, b)| b);
    report(Path::new("/"), info.as_deref())
}

/// Pure over `root`: the report field.
pub(crate) fn report(root: &Path, system_info: Option<&str>) -> serde_json::Value {
    let roles: serde_json::Value = serde_json::from_str(include_str!(
        "../../../images/default/local-models-roles.json"
    ))
    .unwrap_or_default();
    let signal = npu_signal(root, system_info);
    // Only the NPU is probed here, so only the NPU rows (N, NF) are decided:
    // the rows after them are the router's, from its own device reads.
    let token = signal.as_deref().ok();
    let sel = select_row(&roles, token.as_slice(), signal.as_ref().err().copied());
    let n_selectable = matches!(sel.row.as_deref(), Some("N" | "NF"));
    let n_row = sel
        .row
        .as_deref()
        .map(|r| roles["placement"]["rows"][r].clone())
        .unwrap_or_default();
    match signal {
        Ok(t) => serde_json::json!({"signal": t, "n_row": n_row, "n_selectable": n_selectable}),
        Err(_) => serde_json::json!({
            "signal": null,
            "reason": sel.skipped.first().map(|(_, w)| w.clone()),
            "n_selectable": n_selectable,
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ROLES: &str = include_str!("../../../images/default/local-models-roles.json");
    const OV_NPU: &str =
        r#"{"recipes":{"openvino":{"backends":{"npu":{"devices":["npu"],"state":"installed"}}}}}"#;

    fn tree(accels: &[(&str, &str, bool)]) -> tempfile::TempDir {
        let t = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(t.path().join("sys/class/accel")).unwrap();
        for (name, driver, node) in accels {
            let d = t.path().join("sys/class/accel").join(name).join("device");
            std::fs::create_dir_all(&d).unwrap();
            std::fs::write(
                d.join("uevent"),
                format!("DRIVER={driver}\nPCI_ID=8086:7D1D\n"),
            )
            .unwrap();
            if *node {
                std::fs::create_dir_all(t.path().join("dev/accel")).unwrap();
                std::fs::write(t.path().join("dev/accel").join(name), "").unwrap();
            }
        }
        t
    }

    fn roles() -> serde_json::Value {
        serde_json::from_str(ROLES).unwrap()
    }

    #[test]
    fn an_intel_npu_openvino_serves_gives_the_token_and_the_n_row() {
        let t = tree(&[("accel0", "intel_vpu", true)]);
        assert_eq!(
            intel_npu_signal(t.path(), Some(OV_NPU)).as_deref(),
            Ok(TOKEN)
        );
        let s = select_row(&roles(), &[TOKEN, "igpu", "cpu"], None);
        assert_eq!(s.row.as_deref(), Some("N"));
        assert!(s.skipped.is_empty());
        let r = report(t.path(), Some(OV_NPU));
        assert_eq!(r["signal"], TOKEN);
        assert_eq!(r["n_row"]["engine"], "openvino");
    }

    #[test]
    fn the_placement_order_is_npu_igpu_gpu_cpu() {
        let order: Vec<String> = roles()["placement"]["order"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        assert_eq!(order, ["N", "NF", "I", "G", "C"]);
        assert_eq!(roles()["placement"]["rows"]["N"]["requires"], TOKEN);
        // iGPU is next when there is no NPU; the CPU always places.
        assert_eq!(
            select_row(&roles(), &["igpu", "gpu", "cpu"], None)
                .row
                .as_deref(),
            Some("I")
        );
        assert_eq!(
            select_row(&roles(), &["cpu"], None).row.as_deref(),
            Some("C")
        );
    }

    #[test]
    fn no_accel_class_gives_no_n_placement_with_a_reason() {
        let t = tempfile::tempdir().unwrap();
        assert_eq!(
            intel_npu_signal(t.path(), Some(OV_NPU)),
            Err(NoNpu::NoAccelClass)
        );
        let s = select_row(&roles(), &["igpu", "cpu"], Some(NoNpu::NoAccelClass));
        assert_eq!(s.row.as_deref(), Some("I"));
        // Both NPU rows (N and, since 2945-5zut, NF) are skipped for it.
        assert_eq!(
            s.skipped,
            [
                ("N".to_string(), "no-accel-class".to_string()),
                ("NF".to_string(), "no-accel-class".to_string())
            ]
        );
        let r = report(t.path(), Some(OV_NPU));
        assert_eq!(r["reason"], "no-accel-class");
        assert_eq!(r["n_selectable"], false);
    }

    #[test]
    fn an_amd_only_host_gives_no_n_placement() {
        // An AMD XDNA NPU is FastFlowLM's, never OpenVINO's, even if Lemonade
        // claimed an OpenVINO NPU backend.
        let t = tree(&[("accel0", "amdxdna", true)]);
        assert_eq!(
            intel_npu_signal(t.path(), Some(OV_NPU)),
            Err(NoNpu::AmdNpuOnly)
        );
        let s = select_row(&roles(), &["igpu", "cpu"], Some(NoNpu::AmdNpuOnly));
        assert_eq!(s.skipped[0].1, "amd-npu-not-openvino");
    }

    #[test]
    fn negative_controls_each_missing_signal_names_its_reason() {
        // Another driver: not an Intel NPU.
        let t = tree(&[("accel0", "habanalabs", true)]);
        assert_eq!(
            intel_npu_signal(t.path(), Some(OV_NPU)),
            Err(NoNpu::NoIntelNpu)
        );
        // intel_vpu bound but no /dev/accel node: not delivered.
        let t = tree(&[("accel0", "intel_vpu", false)]);
        assert_eq!(
            intel_npu_signal(t.path(), Some(OV_NPU)),
            Err(NoNpu::DeviceNodeMissing)
        );
        // The NPU is here, Lemonade has no OpenVINO NPU backend (2026.50.5).
        let t = tree(&[("accel0", "intel_vpu", true)]);
        assert_eq!(
            intel_npu_signal(t.path(), None),
            Err(NoNpu::OpenvinoEngineMissing)
        );
        for body in [
            r#"{"recipes":{"llamacpp":{"backends":{"vulkan":{"devices":["igpu"],"state":"installed"}}}}}"#,
            r#"{"recipes":{"flm":{"backends":{"npu":{"devices":["npu"],"state":"installed"}}}}}"#,
            r#"{"recipes":{"openvino":{"backends":{"npu":{"devices":["npu"],"state":"unsupported"}}}}}"#,
            r#"{"recipes":{"openvino":{"backends":{"cpu":{"devices":["cpu"],"state":"installed"}}}}}"#,
            "not json",
        ] {
            assert_eq!(
                intel_npu_signal(t.path(), Some(body)),
                Err(NoNpu::OpenvinoEngineMissing),
                "{body}"
            );
        }
        // Without the token the N row is never selected, whatever else is here.
        let s = select_row(&roles(), &["npu:amd:fastflowlm", "gpu", "cpu"], None);
        assert_eq!(s.row.as_deref(), Some("G"));
        // A mixed host: the Intel NPU still wins over an AMD one beside it.
        let t = tree(&[("accel0", "amdxdna", true), ("accel1", "intel_vpu", true)]);
        assert_eq!(
            intel_npu_signal(t.path(), Some(OV_NPU)).as_deref(),
            Ok(TOKEN)
        );
    }

    /// `GET /api/v1/system-info` from yoga (Ryzen AI 5 340, XDNA2), Lemonade
    /// 2026.50.5 in the inference container with FastFlowLM 1.0.14 installed
    /// by the lane, captured 2026-12-17; trimmed to the flm and llamacpp
    /// vulkan recipes (order 2945-5zut).
    const YOGA_SYSTEM_INFO: &str = include_str!("fixtures/system-info-yoga-2026-12-17.json");

    fn flm_npu(state: &str) -> String {
        format!(
            r#"{{"recipes":{{"flm":{{"backends":{{"npu":{{"devices":["amd_npu"],"state":"{state}"}}}}}}}}}}"#
        )
    }

    #[test]
    fn an_amd_npu_with_flm_installed_gives_the_amd_token_and_the_nf_row() {
        let t = tree(&[("accel0", "amdxdna", true)]);
        assert_eq!(
            npu_signal(t.path(), Some(YOGA_SYSTEM_INFO)).as_deref(),
            Ok(AMD_TOKEN)
        );
        // The Intel path is unchanged: still no OpenVINO on an AMD NPU.
        assert_eq!(
            intel_npu_signal(t.path(), Some(YOGA_SYSTEM_INFO)),
            Err(NoNpu::AmdNpuOnly)
        );
        let s = select_row(&roles(), &[AMD_TOKEN, "gpu", "cpu"], None);
        assert_eq!(s.row.as_deref(), Some("NF"));
        let r = report(t.path(), Some(YOGA_SYSTEM_INFO));
        assert_eq!(r["signal"], AMD_TOKEN);
        assert_eq!(r["n_row"]["engine"], "flm");
        assert_eq!(r["n_selectable"], true);
    }

    #[test]
    fn amd_misses_each_name_their_reason() {
        // amdxdna bound but no /dev/accel node: not delivered.
        let t = tree(&[("accel0", "amdxdna", false)]);
        assert_eq!(
            npu_signal(t.path(), Some(YOGA_SYSTEM_INFO)),
            Err(NoNpu::AmdDeviceNodeMissing)
        );
        assert_eq!(
            report(t.path(), Some(YOGA_SYSTEM_INFO))["reason"],
            "amd-npu-device-node-missing"
        );
        // The device and node are here; FLM is not installed, not on the NPU,
        // or system-info is missing or unparseable: the device alone is not
        // enough.
        let t = tree(&[("accel0", "amdxdna", true)]);
        for body in [
            None,
            Some("not json".to_string()),
            Some(flm_npu("installable")),
            Some(flm_npu("unsupported")),
            Some(OV_NPU.to_string()),
            Some(r#"{"recipes":{"flm":{"backends":{"cpu":{"devices":["cpu"],"state":"installed"}}}}}"#.to_string()),
        ] {
            assert_eq!(
                npu_signal(t.path(), body.as_deref()),
                Err(NoNpu::FlmEngineMissing),
                "{body:?}"
            );
            assert_eq!(report(t.path(), body.as_deref())["reason"], "flm-npu-engine-missing");
        }
        // And system-info alone is not enough: no AMD device, no AMD token.
        let t = tree(&[("accel0", "habanalabs", true)]);
        assert_eq!(
            npu_signal(t.path(), Some(YOGA_SYSTEM_INFO)),
            Err(NoNpu::NoIntelNpu)
        );
        let t = tempfile::tempdir().unwrap();
        assert_eq!(
            npu_signal(t.path(), Some(YOGA_SYSTEM_INFO)),
            Err(NoNpu::NoAccelClass)
        );
    }

    #[test]
    fn the_existing_reason_tokens_are_unchanged() {
        assert_eq!(
            [
                NoNpu::NoAccelClass,
                NoNpu::AmdNpuOnly,
                NoNpu::NoIntelNpu,
                NoNpu::DeviceNodeMissing,
                NoNpu::OpenvinoEngineMissing,
            ]
            .map(NoNpu::token),
            [
                "no-accel-class",
                "amd-npu-not-openvino",
                "no-intel-npu",
                "intel-npu-device-node-missing",
                "openvino-npu-engine-missing",
            ]
        );
        assert_eq!(TOKEN, "npu:intel:openvino");
    }

    #[test]
    fn a_token_never_selects_the_other_vendors_row() {
        let s = select_row(&roles(), &[AMD_TOKEN, "gpu", "cpu"], None);
        assert_ne!(s.row.as_deref(), Some("N"));
        let s = select_row(&roles(), &[TOKEN, "gpu", "cpu"], None);
        assert_eq!(s.row.as_deref(), Some("N"));
        assert_eq!(roles()["placement"]["rows"]["NF"]["requires"], AMD_TOKEN);
        assert_eq!(roles()["placement"]["rows"]["NF"]["engine"], "flm");
    }
}
