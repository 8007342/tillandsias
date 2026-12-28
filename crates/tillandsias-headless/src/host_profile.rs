//! The ONE role-map profile selector (local-models-roles.json `profiles`),
//! order 2609-kncz. The launcher exports it to the forge as
//! `OPENCODE_ROUTER_HOST_PROFILE` (read by images/default/lib-local-models.sh
//! and opencode-router.mjs); the Linux host relay and the host role preload
//! read the same answer. The shell `if` chain in lib-local-models.sh is only a
//! fallback for a launcher that does not export it (removal: order 2685-jycj).
//!
//! Rule: an explicit `OPENCODE_ROUTER_HOST_PROFILE` wins. Otherwise the OS
//! first, then the tier: windows -> `windows`; linux + gpu-cuda ->
//! `linux-cuda`; any other linux -> `linux`, INCLUDING relay transport (the
//! Linux host-mode relay is still a Linux host; the shell chain picked
//! `windows` for any relay). On darwin (order 2709-rphq) the profile is keyed
//! on unified memory: `macos-large` at [`MACOS_LARGE_MIN_GB`] or more (the
//! 64 GB class, treated like doris/memo), else `macos` (sized for 16 GB,
//! Bonsai-led), including when the size is unknown: the small profile is the
//! one that cannot over-commit memory.
//!
//! A VM guest (the Windows or macOS headless) does not know its host's OS, so
//! it exports nothing and the forge keeps the shell fallback (relay ->
//! `windows`), unchanged.
//!
//! @trace order:2609-kncz, order:2574-lmrc, order:2709-rphq

pub(crate) const PROFILE_ENV: &str = "OPENCODE_ROUTER_HOST_PROFILE";

/// Unified memory (GiB) from which a Mac takes the `macos-large` profile.
/// Between the 16 GB class the small profile is sized for and the 64 GB class
/// the large one is: a 32 GB Mac stays small, a 48 GB or larger one is large.
pub(crate) const MACOS_LARGE_MIN_GB: f64 = 48.0;

/// Pure selector. `None` only for a VM guest with no explicit profile.
/// `ram_gb` is read only on darwin.
pub(crate) fn host_profile_for(
    explicit: Option<&str>,
    os: &str,
    tier: &str,
    vm_guest: bool,
    ram_gb: Option<f64>,
) -> Option<String> {
    if let Some(p) = explicit.map(str::trim).filter(|p| !p.is_empty()) {
        return Some(p.to_string());
    }
    if vm_guest {
        return None;
    }
    Some(
        match (os, tier) {
            ("windows", _) => "windows",
            ("linux", "gpu-cuda") => "linux-cuda",
            ("macos", _) if ram_gb.is_some_and(|g| g >= MACOS_LARGE_MIN_GB) => "macos-large",
            ("macos", _) => "macos",
            _ => "linux",
        }
        .to_string(),
    )
}

/// 2946-wvya: the profile a small Linux host with an AMD XDNA NPU takes.
pub(crate) const SMALL_NPU_PROFILE: &str = "linux-small-npu";

/// Total memory (GiB) below which a Linux host with an AMD NPU is "small".
/// Measured on yoga (14 GiB): the GPU router + embedder + the NPU 4B at ctx
/// 16384 leave ~5 GB; at ctx 24576 the NPU model failed to load. A 32 GB
/// host is not this class.
pub(crate) const SMALL_NPU_MAX_GB: f64 = 24.0;

/// Forge env the experts pipeline reads for its synthesis model
/// (images/default/config-overlay/mcp/forge-plan.sh).
pub(crate) const SYNTH_ENV: &str = "TILLANDSIAS_SPEC_EXPERT_MODEL";

/// Pure: turn the plain `linux` answer into [`SMALL_NPU_PROFILE`] on a host
/// with an AMD NPU and known memory below [`SMALL_NPU_MAX_GB`]. An explicit
/// profile, any other answer, or unknown memory is left as it is.
pub(crate) fn small_npu_override(
    base: Option<String>,
    explicit: Option<&str>,
    amd_npu: bool,
    ram_gb: Option<f64>,
) -> Option<String> {
    let explicit = explicit.map(str::trim).is_some_and(|p| !p.is_empty());
    match base {
        Some(b)
            if b == "linux"
                && !explicit
                && amd_npu
                && ram_gb.is_some_and(|g| g < SMALL_NPU_MAX_GB) =>
        {
            Some(SMALL_NPU_PROFILE.to_string())
        }
        other => other,
    }
}

/// Pure over `root`: an `amdxdna` accel device with its `/dev/accel` node
/// (the device half of npu_placement's `npu:amd:flm`; the engine half needs
/// the inference container, which may not be up when a forge launches, and
/// the profile's DELEGATE list falls back to the GPU 4B).
pub(crate) fn amd_npu_present(root: &std::path::Path) -> bool {
    let accel = root.join("sys/class/accel");
    std::fs::read_dir(&accel)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with("accel"))
        .any(|n| {
            std::fs::read_to_string(accel.join(&n).join("device/uevent"))
                .unwrap_or_default()
                .lines()
                .any(|l| l.trim() == "DRIVER=amdxdna")
                && root.join("dev/accel").join(&n).exists()
        })
}

/// Linux total memory in GiB (`/proc/meminfo` MemTotal); `None` elsewhere or
/// when the read fails.
fn linux_ram_gb() -> Option<f64> {
    if std::env::consts::OS != "linux" {
        return None;
    }
    std::fs::read_to_string("/proc/meminfo")
        .ok()?
        .lines()
        .find_map(|l| l.strip_prefix("MemTotal:"))?
        .trim()
        .trim_end_matches("kB")
        .trim()
        .parse::<f64>()
        .ok()
        .map(|kib| kib / (1024.0 * 1024.0))
}

fn with_small_npu(base: Option<String>) -> Option<String> {
    let explicit = std::env::var(PROFILE_ENV).ok();
    let base = small_cuda_override(base, explicit.as_deref(), largest_gpu_total_mib());
    small_npu_override(
        base,
        explicit.as_deref(),
        amd_npu_present(std::path::Path::new("/")),
        linux_ram_gb(),
    )
}

/// 2940-tey7: the profile a CUDA host with a small card takes.
pub(crate) const SMALL_CUDA_PROFILE: &str = "linux-cuda-small";

/// Card memory (MiB) from which a CUDA host keeps `linux-cuda`. Measured on
/// lenovinha (RTX 3070 Laptop, 8 GB): linux-cuda's resident set does not fit,
/// and llama.cpp's fit silently moves layers to RAM (2.5-3x slower).
pub(crate) const CUDA_LARGE_MIN_MIB: u64 = 16 * 1024;

/// Pure: turn `linux-cuda` into [`SMALL_CUDA_PROFILE`] when the largest card
/// is below [`CUDA_LARGE_MIN_MIB`] or its size is unknown. An explicit
/// profile, or any other answer, is left as it is.
pub(crate) fn small_cuda_override(
    base: Option<String>,
    explicit: Option<&str>,
    gpu_total_mib: Option<u64>,
) -> Option<String> {
    let explicit = explicit.map(str::trim).is_some_and(|p| !p.is_empty());
    match base {
        Some(b)
            if b == "linux-cuda"
                && !explicit
                && !gpu_total_mib.is_some_and(|m| m >= CUDA_LARGE_MIN_MIB) =>
        {
            Some(SMALL_CUDA_PROFILE.to_string())
        }
        other => other,
    }
}

/// The largest card's total memory, from the same reading as the host's
/// memory block (#2525). None when no card reports it.
#[cfg(not(feature = "host-services"))]
fn largest_gpu_total_mib() -> Option<u64> {
    None
}

/// The largest card's total memory (see above), host-services builds.
#[cfg(feature = "host-services")]
fn largest_gpu_total_mib() -> Option<u64> {
    crate::gpu_memory::read()?
        .get("gpus")?
        .as_array()?
        .iter()
        .filter_map(|g| g.get("total_mib")?.as_u64())
        .max()
}

/// Pure: the experts synthesis model for `profile`: an explicit non-empty
/// env value wins, else the profile's `experts.synth_model`, else none (the
/// pipeline keeps the endpoint's default).
pub(crate) fn synth_model_for(
    roles: &str,
    profile: &str,
    explicit: Option<&str>,
) -> Option<String> {
    if let Some(e) = explicit.map(str::trim).filter(|e| !e.is_empty()) {
        return Some(e.to_string());
    }
    let v: serde_json::Value = serde_json::from_str(roles).ok()?;
    v["profiles"][profile]["experts"]["synth_model"]
        .as_str()
        .map(str::to_string)
}

/// The forge env pair for the synthesis model under `profile`, if any.
pub(crate) fn forge_synth_env(profile: &str) -> Option<(&'static str, String)> {
    synth_model_for(
        crate::linux_relay::ROLE_MAP_JSON,
        profile,
        std::env::var(SYNTH_ENV).ok().as_deref(),
    )
    .map(|m| (SYNTH_ENV, m))
}

/// This host's unified memory in GiB on darwin (`sysctl -n hw.memsize`, the
/// read accel_probe makes); `None` when the read fails.
#[cfg(target_os = "macos")]
fn host_ram_gb() -> Option<f64> {
    let out = std::process::Command::new("sysctl")
        .args(["-n", "hw.memsize"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    String::from_utf8_lossy(&out.stdout)
        .trim()
        .parse::<u64>()
        .ok()
        .filter(|b| *b > 0)
        .map(|b| b as f64 / (1024.0 * 1024.0 * 1024.0))
}

/// Off darwin the profile is not keyed on memory.
#[cfg(not(target_os = "macos"))]
fn host_ram_gb() -> Option<f64> {
    None
}

pub(crate) fn vm_guest() -> bool {
    crate::lemonade_lane::marker_present(
        std::path::Path::new(crate::lemonade_lane::STATE_DIR),
        crate::lemonade_lane::VM_GUEST_MARKER,
    ) || cfg!(feature = "listen-vsock")
}

/// The profile for this process's forges (`None` on a VM guest).
pub(crate) fn host_profile() -> Option<String> {
    with_small_npu(host_profile_for(
        std::env::var(PROFILE_ENV).ok().as_deref(),
        std::env::consts::OS,
        crate::effective_inference_tier(),
        vm_guest(),
        host_ram_gb(),
    ))
}

/// The profile a HOST-side consumer (relay, role preload) reads. Those run
/// only on a Linux host, never a VM guest, so the guest case cannot arise.
#[cfg_attr(not(feature = "host-services"), allow(dead_code))]
pub(crate) fn host_side_profile() -> String {
    with_small_npu(host_profile_for(
        std::env::var(PROFILE_ENV).ok().as_deref(),
        std::env::consts::OS,
        crate::effective_inference_tier(),
        false,
        host_ram_gb(),
    ))
    .expect("a non-guest always has a profile")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_8_gb_cuda_card_takes_linux_cuda_small() {
        assert_eq!(
            small_cuda_override(Some("linux-cuda".into()), None, Some(8192)).as_deref(),
            Some("linux-cuda-small")
        );
    }

    #[test]
    fn a_24_gb_cuda_card_keeps_linux_cuda() {
        assert_eq!(
            small_cuda_override(Some("linux-cuda".into()), None, Some(24_564)).as_deref(),
            Some("linux-cuda")
        );
    }

    #[test]
    fn unknown_card_memory_takes_linux_cuda_small() {
        assert_eq!(
            small_cuda_override(Some("linux-cuda".into()), None, None).as_deref(),
            Some("linux-cuda-small")
        );
    }

    #[test]
    fn small_cuda_override_leaves_explicit_and_other_profiles() {
        assert_eq!(
            small_cuda_override(Some("linux-cuda".into()), Some("linux-cuda"), Some(8192))
                .as_deref(),
            Some("linux-cuda")
        );
        assert_eq!(
            small_cuda_override(Some("linux".into()), None, Some(8192)).as_deref(),
            Some("linux")
        );
        assert_eq!(small_cuda_override(None, None, Some(8192)), None);
    }

    #[test]
    fn linux_with_gpu_cuda_is_linux_cuda() {
        assert_eq!(
            host_profile_for(None, "linux", "gpu-cuda", false, None).as_deref(),
            Some("linux-cuda")
        );
    }

    #[test]
    fn linux_with_relay_transport_is_linux_not_windows() {
        // The selector never reads the transport: a Linux host-mode relay
        // forge (TILLANDSIAS_LEMONADE_TRANSPORT=relay) is still linux.
        for tier in ["cpu", "gpu-rocm", "gpu-vulkan", "npu"] {
            assert_eq!(
                host_profile_for(None, "linux", tier, false, None).as_deref(),
                Some("linux"),
                "{tier}"
            );
        }
    }

    #[test]
    fn windows_is_windows() {
        assert_eq!(
            host_profile_for(None, "windows", "gpu-cuda", false, None).as_deref(),
            Some("windows")
        );
    }

    #[test]
    fn an_explicit_profile_wins() {
        assert_eq!(
            host_profile_for(Some("linux-cuda"), "linux", "cpu", false, None).as_deref(),
            Some("linux-cuda")
        );
        assert_eq!(
            host_profile_for(Some("windows"), "linux", "gpu-cuda", true, None).as_deref(),
            Some("windows")
        );
        assert_eq!(
            host_profile_for(Some("  "), "linux", "cpu", false, None).as_deref(),
            Some("linux")
        );
    }

    #[test]
    fn a_vm_guest_exports_nothing_so_the_shell_fallback_holds() {
        assert_eq!(host_profile_for(None, "linux", "cpu", true, None), None);
    }

    #[test]
    fn every_selected_profile_exists_in_the_role_map() {
        let map: serde_json::Value = serde_json::from_str(include_str!(
            "../../../images/default/local-models-roles.json"
        ))
        .unwrap();
        for (os, tier, ram) in [
            ("linux", "cpu", None),
            ("linux", "gpu-cuda", None),
            ("windows", "cpu", None),
            ("macos", "cpu", Some(16.0)),
            ("macos", "cpu", Some(64.0)),
        ] {
            let p = host_profile_for(None, os, tier, false, ram).unwrap();
            assert!(map["profiles"][&p].is_object(), "{p}");
        }
    }

    /// 2709-rphq: darwin is keyed on unified memory, 16 GB -> the Bonsai-led
    /// small profile, 64 GB -> the doris/memo-like large one.
    #[test]
    fn a_16_gb_mac_is_macos_and_a_64_gb_mac_is_macos_large() {
        assert_eq!(
            host_profile_for(None, "macos", "cpu", false, Some(16.0)).as_deref(),
            Some("macos")
        );
        assert_eq!(
            host_profile_for(None, "macos", "cpu", false, Some(64.0)).as_deref(),
            Some("macos-large")
        );
    }

    #[test]
    fn the_mac_boundary_is_48_gb_and_unknown_memory_is_the_small_profile() {
        assert_eq!(
            host_profile_for(None, "macos", "cpu", false, Some(32.0)).as_deref(),
            Some("macos")
        );
        assert_eq!(
            host_profile_for(None, "macos", "cpu", false, Some(47.9)).as_deref(),
            Some("macos")
        );
        assert_eq!(
            host_profile_for(None, "macos", "cpu", false, Some(48.0)).as_deref(),
            Some("macos-large")
        );
        // Unknown memory must not over-commit: the small profile.
        assert_eq!(
            host_profile_for(None, "macos", "cpu", false, None).as_deref(),
            Some("macos")
        );
        // RAM never moves a non-darwin host.
        assert_eq!(
            host_profile_for(None, "linux", "cpu", false, Some(128.0)).as_deref(),
            Some("linux")
        );
        // An explicit profile still wins on a Mac.
        assert_eq!(
            host_profile_for(Some("linux"), "macos", "cpu", false, Some(64.0)).as_deref(),
            Some("linux")
        );
    }

    /// 2709-rphq: the CAP record reports each Mac tier from the shipped map:
    /// local chat with a live Lemonade, its roles, and its residency bound.
    /// capability.rs is a Linux-host module, so this arm runs in the Linux gate.
    #[cfg(target_os = "linux")]
    #[test]
    fn cap_reports_both_mac_tiers() {
        let map = include_str!("../../../images/default/local-models-roles.json");
        let rec = |p: &str| {
            crate::capability::build(&crate::capability::Inputs {
                profile: Some(p),
                role_map_json: map,
                accel_tier: "cpu",
                accel_envelope: "accel_class=apple-silicon",
                lemonade_version: Some("9.9.9"),
                backend_version: None,
                observed_at: "2026-12-08T00:00:00Z",
            })
        };
        let small = rec("macos");
        assert_eq!(small.profile, "macos");
        assert!(small.capabilities.local_chat);
        // 2714-v64k: the id this Lemonade lists; CODE goes to cloud (measured).
        assert_eq!(small.roles["FAST"], vec!["Bonsai-8B-gguf".to_string()]);
        assert!(small.roles.get("CODE").is_none_or(|c| c.is_empty()));
        assert_eq!(small.max_loaded["lemonade"], 2);
        let large = rec("macos-large");
        assert_eq!(large.profile, "macos-large");
        assert!(large.capabilities.local_chat);
        assert_eq!(large.roles["CODE"][0], "Qwen3.6-35B-A3B-MTP-GGUF");
        assert_eq!(large.max_loaded["lemonade"], 4);
        // Both tiers are accepted by the relay's chat policy reader too.
        for p in ["macos", "macos-large"] {
            let (policy, why) = crate::linux_relay::chat_policy_from(map, p);
            assert!(!policy.roles.is_empty(), "{p}: {why}");
        }
    }

    #[test]
    fn the_launcher_and_host_side_consumers_read_one_answer() {
        // Off a VM guest, what the launcher exports to forges is what the
        // relay and role preload read (one selector, no second chain).
        if !vm_guest() {
            assert_eq!(
                host_profile().as_deref(),
                Some(host_side_profile().as_str())
            );
        }
        let p = host_side_profile();
        if std::env::var(PROFILE_ENV).is_err() && std::env::consts::OS == "linux" {
            assert!(p.starts_with("linux"), "{p}");
        }
        // Both host-side consumers accept that answer against the shipped map.
        let map = crate::linux_relay::ROLE_MAP_JSON;
        #[cfg(all(target_os = "linux", feature = "host-services"))]
        assert!(
            crate::lemonade_role_preload::preload_set(map, &p).is_ok(),
            "{p}"
        );
        let (policy, why) = crate::linux_relay::chat_policy_from(map, &p);
        assert!(!policy.roles.is_empty(), "{p}: {why}");
    }

    /// 2946-wvya: a small Linux host with an AMD XDNA NPU takes
    /// linux-small-npu; a big one, or one without the NPU, stays linux.
    #[test]
    fn a_small_linux_host_with_an_amd_npu_is_linux_small_npu() {
        let base = |t| host_profile_for(None, "linux", t, false, None);
        assert_eq!(
            small_npu_override(base("cpu"), None, true, Some(14.0)).as_deref(),
            Some(SMALL_NPU_PROFILE)
        );
        // At or above the boundary, or without the NPU: unchanged.
        assert_eq!(
            small_npu_override(base("cpu"), None, true, Some(SMALL_NPU_MAX_GB)).as_deref(),
            Some("linux")
        );
        assert_eq!(
            small_npu_override(base("cpu"), None, false, Some(14.0)).as_deref(),
            Some("linux")
        );
        // Unknown memory is not assumed small: the NPU profile carries a model
        // that only fits because the host was measured.
        assert_eq!(
            small_npu_override(base("cpu"), None, true, None).as_deref(),
            Some("linux")
        );
        // Only the plain linux answer is overridden: an explicit profile, a
        // CUDA host, a guest, or another OS keep their answer.
        assert_eq!(
            small_npu_override(Some("linux".into()), Some("linux"), true, Some(14.0)).as_deref(),
            Some("linux")
        );
        assert_eq!(
            small_npu_override(base("gpu-cuda"), None, true, Some(14.0)).as_deref(),
            Some("linux-cuda")
        );
        assert_eq!(small_npu_override(None, None, true, Some(14.0)), None);
        assert_eq!(
            small_npu_override(Some("windows".into()), None, true, Some(14.0)).as_deref(),
            Some("windows")
        );
    }

    #[test]
    fn the_amd_npu_read_needs_the_device_and_its_node() {
        let t = tempfile::tempdir().unwrap();
        assert!(!amd_npu_present(t.path()));
        let d = t.path().join("sys/class/accel/accel0/device");
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("uevent"), "DRIVER=amdxdna\n").unwrap();
        assert!(!amd_npu_present(t.path()), "no /dev/accel node");
        std::fs::create_dir_all(t.path().join("dev/accel")).unwrap();
        std::fs::write(t.path().join("dev/accel/accel0"), "").unwrap();
        assert!(amd_npu_present(t.path()));
        std::fs::write(d.join("uevent"), "DRIVER=intel_vpu\n").unwrap();
        assert!(
            !amd_npu_present(t.path()),
            "an Intel NPU is not this profile"
        );
    }

    #[test]
    fn the_linux_small_npu_profile_exists_and_names_its_synth_model() {
        let map: serde_json::Value = serde_json::from_str(include_str!(
            "../../../images/default/local-models-roles.json"
        ))
        .unwrap();
        assert!(map["profiles"][SMALL_NPU_PROFILE].is_object());
        let roles = include_str!("../../../images/default/local-models-roles.json");
        assert_eq!(
            synth_model_for(roles, SMALL_NPU_PROFILE, None).as_deref(),
            Some("qwen3-it-4b-FLM")
        );
        // An explicit env wins; a profile with no field exports nothing.
        assert_eq!(
            synth_model_for(roles, SMALL_NPU_PROFILE, Some("Other-Model")).as_deref(),
            Some("Other-Model")
        );
        assert_eq!(synth_model_for(roles, "linux", None), None);
        assert_eq!(synth_model_for(roles, "linux", Some("  ")), None);
        assert_eq!(synth_model_for(roles, "no-such-profile", None), None);
    }
}
