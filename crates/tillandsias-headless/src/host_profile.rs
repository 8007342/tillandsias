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
//! `windows` for any relay).
//!
//! A VM guest (the Windows or macOS headless) does not know its host's OS, so
//! it exports nothing and the forge keeps the shell fallback (relay ->
//! `windows`), unchanged.
//!
//! @trace order:2609-kncz, order:2574-lmrc

pub(crate) const PROFILE_ENV: &str = "OPENCODE_ROUTER_HOST_PROFILE";

/// Pure selector. `None` only for a VM guest with no explicit profile.
pub(crate) fn host_profile_for(
    explicit: Option<&str>,
    os: &str,
    tier: &str,
    vm_guest: bool,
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
            _ => "linux",
        }
        .to_string(),
    )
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
    )
    .expect("a non-guest always has a profile")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linux_with_gpu_cuda_is_linux_cuda() {
        assert_eq!(
            host_profile_for(None, "linux", "gpu-cuda", false).as_deref(),
            Some("linux-cuda")
        );
    }

    #[test]
    fn linux_with_relay_transport_is_linux_not_windows() {
        // The selector never reads the transport: a Linux host-mode relay
        // forge (TILLANDSIAS_LEMONADE_TRANSPORT=relay) is still linux.
        for tier in ["cpu", "gpu-rocm", "gpu-vulkan", "npu"] {
            assert_eq!(
                host_profile_for(None, "linux", tier, false).as_deref(),
                Some("linux"),
                "{tier}"
            );
        }
    }

    #[test]
    fn windows_is_windows() {
        assert_eq!(
            host_profile_for(None, "windows", "gpu-cuda", false).as_deref(),
            Some("windows")
        );
    }

    #[test]
    fn an_explicit_profile_wins() {
        assert_eq!(
            host_profile_for(Some("linux-cuda"), "linux", "cpu", false).as_deref(),
            Some("linux-cuda")
        );
        assert_eq!(
            host_profile_for(Some("windows"), "linux", "gpu-cuda", true).as_deref(),
            Some("windows")
        );
        assert_eq!(
            host_profile_for(Some("  "), "linux", "cpu", false).as_deref(),
            Some("linux")
        );
    }

    #[test]
    fn a_vm_guest_exports_nothing_so_the_shell_fallback_holds() {
        assert_eq!(host_profile_for(None, "linux", "cpu", true), None);
    }

    #[test]
    fn every_selected_profile_exists_in_the_role_map() {
        let map: serde_json::Value = serde_json::from_str(include_str!(
            "../../../images/default/local-models-roles.json"
        ))
        .unwrap();
        for (os, tier) in [("linux", "cpu"), ("linux", "gpu-cuda"), ("windows", "cpu")] {
            let p = host_profile_for(None, os, tier, false).unwrap();
            assert!(map["profiles"][&p].is_object(), "{p}");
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
