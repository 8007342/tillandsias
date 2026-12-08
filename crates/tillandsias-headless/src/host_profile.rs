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

fn vm_guest() -> bool {
    crate::lemonade_lane::marker_present(
        std::path::Path::new(crate::lemonade_lane::STATE_DIR),
        crate::lemonade_lane::VM_GUEST_MARKER,
    ) || cfg!(feature = "listen-vsock")
}

/// The profile for this process's forges (`None` on a VM guest).
pub(crate) fn host_profile() -> Option<String> {
    host_profile_for(
        std::env::var(PROFILE_ENV).ok().as_deref(),
        std::env::consts::OS,
        crate::effective_inference_tier(),
        vm_guest(),
        host_ram_gb(),
    )
}

/// The profile a HOST-side consumer (relay, role preload) reads. Those run
/// only on a Linux host, never a VM guest, so the guest case cannot arise.
#[cfg_attr(not(feature = "host-services"), allow(dead_code))]
pub(crate) fn host_side_profile() -> String {
    host_profile_for(
        std::env::var(PROFILE_ENV).ok().as_deref(),
        std::env::consts::OS,
        crate::effective_inference_tier(),
        false,
        host_ram_gb(),
    )
    .expect("a non-guest always has a profile")
}

#[cfg(test)]
mod tests {
    use super::*;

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
                catalog_json: None,
                affordances: &[],
            })
        };
        let small = rec("macos");
        assert_eq!(small.profile, "macos");
        assert!(small.capabilities.local_chat);
        assert_eq!(small.roles["FAST"], vec!["Bonsai-8B-Q1_0".to_string()]);
        assert_eq!(
            small.roles["CODE"],
            vec!["Ternary-Bonsai-8B-PQ2_0".to_string()]
        );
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
}
