//! Which host a forge runs on (order 2863-wyby).
//!
//! THE GAP. A forge carried no host fact: on yoga 2026-12-14 `podman exec
//! <forge> env` showed TILLANDSIAS_PROJECT, TILLANDSIAS_AGENT and
//! HOSTNAME=forge-tillandsias, nothing else. The profile in tillandsias-core
//! declares TILLANDSIAS_HOST_OS, but nothing fills it and the real launcher
//! never reads that profile for env, so an agent inside the forge had to infer
//! its host from clues — and the operator watched one spend a long time doing
//! it on macuahuitl.
//!
//! THE RULE: never guess. A wrong host name is worse than none, because the
//! agent then stops looking. So each value is either an INPUT (the launcher's
//! own TILLANDSIAS_HOST_ID / TILLANDSIAS_HOST_OS, which a tray sets), or a
//! derivation from evidence that can only describe this host, or `unknown`
//! with the reason in TILLANDSIAS_HOST_SOURCE:
//!
//! - inside a container or a toolbox, the node name is the container's
//!   (yoga's capability cache says `host_id: toolbx` for exactly this reason);
//! - in a tray's guest (the macOS VM or the WSL2 distro), the node name and
//!   the compile target describe the guest, not the machine the operator sits
//!   at. WSL2 is recognisable, so its OS is `windows`; the macOS VM is not
//!   distinguishable from native Linux by the kernel, so the vsock service
//!   leaves [`GUEST_MARKER`] on the guest tmpfs at startup and a lane reading
//!   it says `unknown` until the tray passes the real values (slice 2).
//!
//! @trace order:2863-wyby

use std::path::Path;

use crate::accel_probe;
use crate::lemonade_lane;

/// Left in [`lemonade_lane::STATE_DIR`] by `--listen-vsock` at startup: this
/// Linux is a tray's guest. Lane launches are separate processes that do not
/// see the flag (2628-pkhz), so the fact travels as a marker.
pub(crate) const GUEST_MARKER: &str = "host-identity-guest-of-tray";

pub(crate) const NAME_ENV: &str = "TILLANDSIAS_HOST_NAME";
pub(crate) const OS_ENV: &str = "TILLANDSIAS_HOST_OS";
pub(crate) const SOURCE_ENV: &str = "TILLANDSIAS_HOST_SOURCE";

/// What the launcher can see. Every field is gathered by [`Evidence::gather`];
/// the decision is [`decide`], a pure function the tests drive.
#[derive(Debug, Clone, Default)]
pub(crate) struct Evidence {
    /// The launcher's TILLANDSIAS_HOST_ID (set by a tray or the operator).
    pub input_name: Option<String>,
    /// The launcher's TILLANDSIAS_HOST_OS (set by a tray or the operator).
    pub input_os: Option<String>,
    /// The node-name chain's answer (`hostname`, `uname -n`, /etc/hostname).
    pub node_name: Option<String>,
    /// /run/.containerenv, /.dockerenv or /run/.toolboxenv exists.
    pub in_container: bool,
    /// The WSL2 shape: /dev/dxg AND a `microsoft` kernel release.
    pub wsl2: bool,
    /// [`GUEST_MARKER`] is present: this Linux is a tray's guest.
    pub guest_of_tray: bool,
    /// The launcher's compile target in the fleet's vocabulary.
    pub compile_os: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct HostIdentity {
    pub name: String,
    pub os: String,
    /// `name=<how> os=<how>`, where `<how>` is `input`, `node-name`,
    /// `compile-target`, `wsl2`, or `unknown:<why>`.
    pub source: String,
}

impl Evidence {
    pub(crate) fn gather() -> Self {
        let kernel = std::process::Command::new("uname")
            .arg("-r")
            .output()
            .ok()
            .map(|o| String::from_utf8_lossy(&o.stdout).to_ascii_lowercase())
            .unwrap_or_default();
        let (node, node_source) = accel_probe::resolve_host_id_from(None);
        Evidence {
            input_name: std::env::var(accel_probe::HOST_ID_ENV).ok(),
            input_os: std::env::var(OS_ENV).ok(),
            node_name: (node_source == "node-name").then_some(node),
            in_container: Path::new("/run/.containerenv").exists()
                || Path::new("/.dockerenv").exists()
                || Path::new("/run/.toolboxenv").exists(),
            wsl2: Path::new("/dev/dxg").exists() && kernel.contains("microsoft"),
            guest_of_tray: lemonade_lane::marker_present(
                Path::new(lemonade_lane::STATE_DIR),
                GUEST_MARKER,
            ),
            compile_os: compile_os(),
        }
    }
}

fn compile_os() -> &'static str {
    if cfg!(target_os = "macos") {
        "macos"
    } else if cfg!(target_os = "windows") {
        "windows"
    } else if cfg!(target_os = "linux") {
        "linux"
    } else {
        "unknown"
    }
}

/// The fleet's short host name: domain stripped, lowercased (808-43mw).
fn short_name(raw: &str) -> Option<String> {
    let short = raw
        .trim()
        .split('.')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    (!short.is_empty()
        && short
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'))
    .then_some(short)
}

pub(crate) fn decide(e: &Evidence) -> HostIdentity {
    let (name, name_how) = if let Some(n) = e.input_name.as_deref().and_then(short_name) {
        (n, "input".to_string())
    } else if e.wsl2 || e.guest_of_tray {
        (
            "unknown".to_string(),
            "unknown:tray-guest-without-input".to_string(),
        )
    } else if e.in_container {
        (
            "unknown".to_string(),
            "unknown:launcher-in-container".to_string(),
        )
    } else if let Some(n) = e.node_name.as_deref().and_then(short_name) {
        (n, "node-name".to_string())
    } else {
        ("unknown".to_string(), "unknown:no-node-name".to_string())
    };

    let input_os = e
        .input_os
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| matches!(s.as_str(), "linux" | "macos" | "windows"));
    let (os, os_how) = if let Some(o) = input_os {
        (o, "input")
    } else if e.wsl2 {
        ("windows".to_string(), "wsl2")
    } else if e.guest_of_tray {
        ("unknown".to_string(), "unknown:tray-guest-without-input")
    } else if e.compile_os != "unknown" {
        // A container does not change the kernel's OS, so a launcher in a
        // toolbox on Linux still runs on Linux; only its NAME is unreliable.
        (e.compile_os.to_string(), "compile-target")
    } else {
        ("unknown".to_string(), "unknown:unrecognised-target")
    };

    HostIdentity {
        name,
        os,
        source: format!("name={name_how} os={os_how}"),
    }
}

/// The `--env` pairs every forge builder appends.
pub(crate) fn forge_env_args() -> Vec<String> {
    env_args(&decide(&Evidence::gather()))
}

pub(crate) fn env_args(id: &HostIdentity) -> Vec<String> {
    vec![
        "--env".into(),
        format!("{NAME_ENV}={}", id.name),
        "--env".into(),
        format!("{OS_ENV}={}", id.os),
        "--env".into(),
        format!("{SOURCE_ENV}={}", id.source),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn native(node: &str) -> Evidence {
        Evidence {
            node_name: Some(node.into()),
            compile_os: "linux",
            ..Default::default()
        }
    }

    #[test]
    fn native_linux_names_itself_from_the_node_name() {
        let id = decide(&native("yoga.ayahuitlcalpan.com"));
        assert_eq!((id.name.as_str(), id.os.as_str()), ("yoga", "linux"));
        assert_eq!(id.source, "name=node-name os=compile-target");
    }

    #[test]
    fn inputs_win_over_every_derivation() {
        let e = Evidence {
            input_name: Some("Macuahuitl".into()),
            input_os: Some("macos".into()),
            guest_of_tray: true,
            ..native("lima-guest")
        };
        let id = decide(&e);
        assert_eq!((id.name.as_str(), id.os.as_str()), ("macuahuitl", "macos"));
        assert_eq!(id.source, "name=input os=input");
    }

    #[test]
    fn a_toolbox_node_name_is_never_the_host_name() {
        let e = Evidence {
            in_container: true,
            ..native("toolbx")
        };
        let id = decide(&e);
        assert_eq!(id.name, "unknown");
        assert_eq!(
            id.os, "linux",
            "a container does not change the kernel's OS"
        );
        assert!(
            id.source.contains("name=unknown:launcher-in-container"),
            "{}",
            id.source
        );
    }

    #[test]
    fn a_wsl2_guest_is_windows_and_never_linux() {
        let e = Evidence {
            wsl2: true,
            ..native("yolanda-wsl")
        };
        let id = decide(&e);
        assert_eq!(id.os, "windows");
        assert_eq!(
            id.name, "unknown",
            "the distro's node name is not the Windows host's"
        );
        assert_eq!(id.source, "name=unknown:tray-guest-without-input os=wsl2");
    }

    #[test]
    fn a_tray_guest_without_input_says_unknown_not_linux() {
        let e = Evidence {
            guest_of_tray: true,
            ..native("tillandsias-vm")
        };
        let id = decide(&e);
        assert_eq!((id.name.as_str(), id.os.as_str()), ("unknown", "unknown"));
    }

    #[test]
    fn a_malformed_input_falls_through_to_evidence() {
        let e = Evidence {
            input_name: Some("  ".into()),
            input_os: Some("beos".into()),
            ..native("yoga")
        };
        let id = decide(&e);
        assert_eq!((id.name.as_str(), id.os.as_str()), ("yoga", "linux"));
        assert_eq!(id.source, "name=node-name os=compile-target");
    }

    #[test]
    fn env_args_carry_all_three_variables() {
        let args = env_args(&decide(&native("yoga")));
        assert_eq!(
            args,
            vec![
                "--env",
                "TILLANDSIAS_HOST_NAME=yoga",
                "--env",
                "TILLANDSIAS_HOST_OS=linux",
                "--env",
                "TILLANDSIAS_HOST_SOURCE=name=node-name os=compile-target",
            ]
        );
    }
}
