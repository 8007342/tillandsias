//! The Linux tray's `🍋 Lemonade` item (order 2867-9nkg, operator-direct
//! 2026-12-14): the Lemonade App Server web client on the local enclave, in a
//! chromium APP window.
//!
//! Reused, not rebuilt:
//! - the window is the isolated chromium-framework container from
//!   `build_project_browser_spec_on` (Wayland socket file only, read-only
//!   rootfs, cap-drop ALL, `--app=` so there is no URL bar and no tabs);
//! - the enclave name `inference:13305`, never a published port and never a
//!   numeric address: the window joins the `--internal` enclave network, as
//!   every forge does, and podman's DNS answers `inference`;
//! - the enclave's egress proxy (`proxy:3128`, allowlisting `.googleapis.com`
//!   and `.gstatic.com`) for the web fonts lemond's status page `@import`s;
//!   the web-app bundle's own CSS is served by lemond itself;
//! - the shutdown sweep that removes every `tillandsias-browser-*` container.
//!
//! Closing the window ends chromium and leaves the container EXITED, never
//! removed, so the next click is a `podman start` of the same container.
//!
//! The host's lemond (Lemonade host mode, 2609-kncz) is detected but not yet
//! openable: its only path into the enclave is the forge relay, whose route
//! allowlist admits `/api/v1/*` and refuses the web client's `/`. Opening it
//! would need a relay-policy change, so until then the item stays hidden in
//! host mode rather than showing a dead button.
//!
//! @trace order:2867-9nkg, spec:browser-isolation-tray-integration, spec:tray-ux

use std::path::{Path, PathBuf};

use tillandsias_podman::ContainerSpec;

/// The shared-menu id of the item. Linux-only: the other trays never emit it.
pub(crate) const MENU_ITEM_ID: &str = "lemonade";
/// The item's label (the operator's wording, 2026-12-14).
pub(crate) const MENU_LABEL: &str = "\u{1F34B} Lemonade";
/// The one window container, kept across closes so a re-launch reuses it.
pub(crate) const WINDOW_CONTAINER: &str = "tillandsias-browser-lemonade";
/// The inference container's lemond, by its enclave name.
pub(crate) const ENCLAVE_WEB_CLIENT_URL: &str = "http://inference:13305/";
/// The enclave egress proxy, by name.
const ENCLAVE_PROXY: &str = "http://proxy:3128";
/// Where chromium reads managed policy inside the framework image.
const POLICY_IN_CONTAINER: &str = "/etc/chromium/policies/managed/tillandsias-lemonade.json";
/// DevTools off for every page (2 = disallowed), not only hidden.
const POLICY_JSON: &str = "{\"DeveloperToolsAvailability\": 2}\n";

/// Which lemond is serving.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LemonadeSource {
    /// The tillandsias-inference container's lemond, on the enclave.
    Enclave,
    /// The host's lemond in Lemonade host mode, reached through the relay.
    HostRelay,
}

impl LemonadeSource {
    /// The web client's URL, or `None` while this source has no web path.
    pub(crate) fn web_client_url(self) -> Option<&'static str> {
        match self {
            LemonadeSource::Enclave => Some(ENCLAVE_WEB_CLIENT_URL),
            // The relay admits /api/v1/* only (tillandsias-lemonade-relay ROUTES).
            LemonadeSource::HostRelay => None,
        }
    }
}

/// Which lemond is serving. Host mode wins: in host mode the inference
/// container leaves lemond off and forges use the relay.
pub(crate) fn serving_source(
    container_serving: bool,
    host_relay_live: bool,
) -> Option<LemonadeSource> {
    if host_relay_live {
        Some(LemonadeSource::HostRelay)
    } else if container_serving {
        Some(LemonadeSource::Enclave)
    } else {
        None
    }
}

/// Whether the tray shows the item: a lemond serves AND it has a web path.
pub(crate) fn menu_visible(source: Option<LemonadeSource>) -> bool {
    source.and_then(LemonadeSource::web_client_url).is_some()
}

/// Insert the leaf right after the Cloud submenu (or the login row that takes
/// its slot when signed out), when `visible`.
pub(crate) fn insert_menu_item(
    items: &mut Vec<tillandsias_host_shell::menu_state::MenuItem>,
    visible: bool,
) {
    use tillandsias_host_shell::menu_state::{MenuItem, ids};
    if !visible {
        return;
    }
    let at = items
        .iter()
        .position(|i| i.id == ids::CLOUD_PROJECTS || i.id == ids::GITHUB_LOGIN)
        .map(|p| p + 1)
        .unwrap_or_else(|| items.len().min(1));
    items.insert(at, MenuItem::leaf(MENU_ITEM_ID, MENU_LABEL));
}

/// The live answer: the inference container's lemond `/api/v1/health`,
/// asked from inside it (`podman exec`, no port), and the cached host mode.
pub(crate) fn serving_source_now() -> Option<LemonadeSource> {
    let host = crate::lemonade_lane::host_relay_live();
    let container = !host
        && crate::accel_probe::resolve_inference_container()
            .and_then(|c| {
                crate::accel_probe::inference_container_exec(
                    &c,
                    &[
                        "curl",
                        "-fsS",
                        "--max-time",
                        "2",
                        "http://localhost:13305/api/v1/health",
                    ],
                )
            })
            .is_some();
    serving_source(container, host)
}

/// What a click does with the window container in `state` (podman's
/// `.State.Status`, `None` when there is no such container).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Relaunch {
    /// No container yet: `podman run` one.
    Run,
    /// A kept container: `podman start` it (the window closed earlier).
    Start,
    /// The window is open already.
    AlreadyOpen,
}

pub(crate) fn relaunch_action(state: Option<&str>) -> Relaunch {
    match state {
        None => Relaunch::Run,
        Some("running") => Relaunch::AlreadyOpen,
        Some(_) => Relaunch::Start,
    }
}

/// The window's container spec: the project browser's confinement, on the
/// enclave network, opening `url` as an app window, devtools disallowed by
/// managed policy, egress only through the enclave proxy.
pub(crate) fn window_spec(
    url: &str,
    version: &str,
    profile_dir: &Path,
    certs_dir: &Path,
    display: &crate::BrowserDisplayContext,
    policy_file: &Path,
) -> Result<ContainerSpec, String> {
    Ok(crate::build_project_browser_spec_on(
        url,
        version,
        profile_dir,
        tillandsias_podman::MountMode::ReadWrite,
        certs_dir,
        crate::BrowserSurface::Window(display),
        WINDOW_CONTAINER,
    )?
    // Kept on exit (no --rm): closing the window leaves it for a quick re-start.
    .persistent()
    .network(tillandsias_podman::ENCLAVE_NETWORK)
    .bind_mount(policy_file.display().to_string(), POLICY_IN_CONTAINER, true)
    .arg(format!("--proxy-server={ENCLAVE_PROXY}"))
    .arg("--proxy-bypass-list=inference"))
}

fn podman(args: &[&str]) -> Result<std::process::Output, String> {
    crate::podman_command()
        .args(args)
        .output_bounded(tillandsias_podman::OperationKind::Inspect.default_budget())
        .map_err(|e| format!("podman {}: {e}", args.first().unwrap_or(&"")))
}

fn container_state() -> Option<String> {
    let out = podman(&[
        "container",
        "inspect",
        "--format",
        "{{.State.Status}}",
        WINDOW_CONTAINER,
    ])
    .ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

fn lemonade_dirs() -> Result<(PathBuf, PathBuf), String> {
    let root = crate::browser_profile_root().join("lemonade");
    let profile = root.join("profile");
    std::fs::create_dir_all(&profile).map_err(|e| format!("create {profile:?}: {e}"))?;
    let policy = root.join("policy.json");
    std::fs::write(&policy, POLICY_JSON).map_err(|e| format!("write {policy:?}: {e}"))?;
    Ok((profile, policy))
}

/// The click: open whichever lemond is serving, reusing a kept window.
pub(crate) fn open_window(debug: bool) -> Result<(), String> {
    let url = serving_source_now()
        .and_then(LemonadeSource::web_client_url)
        .ok_or("no Lemonade web client is serving")?;
    match relaunch_action(container_state().as_deref()) {
        Relaunch::AlreadyOpen => Ok(()),
        Relaunch::Start => {
            let out = podman(&["start", WINDOW_CONTAINER])?;
            if out.status.success() {
                Ok(())
            } else {
                Err(format!(
                    "podman start {WINDOW_CONTAINER}: {}",
                    String::from_utf8_lossy(&out.stderr).trim()
                ))
            }
        }
        Relaunch::Run => {
            let (profile, policy) = lemonade_dirs()?;
            let display = crate::BrowserDisplayContext::from_env()?;
            let spec = window_spec(
                url,
                crate::VERSION.trim(),
                &profile,
                &PathBuf::from(crate::ca_dir()),
                &display,
                &policy,
            )?;
            crate::rt_block_on_podman_run(spec.build_run_args(), WINDOW_CONTAINER, "browser", debug)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tillandsias_host_shell::menu_state::{MenuItem, ids};

    #[test]
    fn the_item_shows_iff_a_lemond_with_a_web_path_serves() {
        assert_eq!(serving_source(true, false), Some(LemonadeSource::Enclave));
        assert!(menu_visible(serving_source(true, false)));
        assert_eq!(serving_source(false, true), Some(LemonadeSource::HostRelay));
        assert_eq!(serving_source(true, true), Some(LemonadeSource::HostRelay));
        // Host mode: detected, but the relay has no web path yet, so hidden.
        assert!(!menu_visible(serving_source(false, true)));
        // Negative control: neither lemond serves.
        assert_eq!(serving_source(false, false), None);
        assert!(!menu_visible(None));
    }

    #[test]
    fn the_leaf_sits_right_after_cloud_and_only_when_visible() {
        let base = vec![
            MenuItem::disabled(ids::STATUS, "s", "r"),
            MenuItem::leaf(ids::CLOUD_PROJECTS, "Cloud"),
            MenuItem::separator(),
        ];
        let mut shown = base.clone();
        insert_menu_item(&mut shown, true);
        assert_eq!(shown[2].id, MENU_ITEM_ID);
        assert_eq!(shown[2].label, MENU_LABEL);
        assert!(
            shown[2].enabled && shown[2].children.is_empty(),
            "one plain leaf"
        );
        let mut hidden = base.clone();
        insert_menu_item(&mut hidden, false);
        assert_eq!(hidden, base, "negative control: hidden adds nothing");
    }

    #[test]
    fn a_second_click_reuses_the_kept_container() {
        assert_eq!(relaunch_action(Some("exited")), Relaunch::Start);
        assert_eq!(relaunch_action(Some("running")), Relaunch::AlreadyOpen);
        // Negative control: only a missing container is run anew.
        assert_eq!(relaunch_action(None), Relaunch::Run);
    }

    fn display_fixture() -> (tempfile::TempDir, crate::BrowserDisplayContext) {
        let runtime = tempfile::tempdir().unwrap();
        let socket = runtime.path().join("wayland-0");
        #[cfg(unix)]
        let _listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        #[cfg(not(unix))]
        std::fs::write(&socket, []).unwrap();
        let display = crate::BrowserDisplayContext {
            wayland_display: Some("wayland-0".into()),
            xdg_runtime_dir: Some(runtime.path().to_path_buf()),
            audio_socket: None,
        };
        (runtime, display)
    }

    fn argv_for(url: &str) -> Vec<String> {
        let (_rt, display) = display_fixture();
        let dir = tempfile::tempdir().unwrap();
        window_spec(
            url,
            "0.0.0",
            dir.path(),
            dir.path(),
            &display,
            &dir.path().join("policy.json"),
        )
        .unwrap()
        .build_run_args()
    }

    #[test]
    fn the_window_is_an_app_window_on_the_enclave_name_without_devtools() {
        let url = LemonadeSource::Enclave.web_client_url().unwrap();
        let argv = argv_for(url);
        let joined = argv.join(" ");
        assert!(
            argv.contains(&"--app=http://inference:13305/".to_string()),
            "{joined}"
        );
        assert!(joined.contains("--ozone-platform=wayland"), "{joined}");
        assert!(
            joined.contains(tillandsias_podman::ENCLAVE_NETWORK),
            "{joined}"
        );
        assert!(
            joined.contains(POLICY_IN_CONTAINER),
            "devtools policy mounted: {joined}"
        );
        assert!(POLICY_JSON.contains("\"DeveloperToolsAvailability\": 2"));
        assert!(
            joined.contains("--proxy-server=http://proxy:3128"),
            "{joined}"
        );
        assert!(!joined.contains("--remote-debugging"), "{joined}");
        assert!(!joined.contains("--auto-open-devtools"), "{joined}");
        assert!(
            !argv.iter().any(|a| a == "-p" || a.starts_with("--publish")),
            "{joined}"
        );
        let loopback = ["127.", "0.0.1"].concat();
        assert!(!joined.contains(&loopback), "no numeric loopback: {joined}");
        assert!(
            !joined.contains("localhost:13305"),
            "no host port: {joined}"
        );
        assert!(argv.contains(&WINDOW_CONTAINER.to_string()) || joined.contains(WINDOW_CONTAINER));
        assert!(
            !argv.iter().any(|a| a == "--rm"),
            "kept for reuse: {joined}"
        );
    }

    #[test]
    fn a_published_or_numeric_url_would_be_caught() {
        // Negative control for the argv guard above: the same checks fire.
        let loopback = ["127.", "0.0.1"].concat();
        let joined = argv_for(&format!("http://{loopback}:13305/")).join(" ");
        assert!(joined.contains(&loopback));
        assert!(LemonadeSource::HostRelay.web_client_url().is_none());
    }
}
