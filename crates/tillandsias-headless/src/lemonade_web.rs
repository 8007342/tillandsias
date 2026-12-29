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
//! On a Linux native host Lemonade runs ONLY inside the inference container
//! (operator, 2026-12-14); host mode is Windows and macOS only, so this item
//! has no host-lemond branch.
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

// 3070-g43f: a click that cannot open the window says why on the desktop.
// It used to go to `warn!`, which the tray does not print, so on yoga
// (2026-12-23, a v56.12.23.2 build with only v56.12.23.1 window images) the
// click did nothing visible at all.
// WORDING DRAFT (3070-g43f): awaiting the operator's OK.
/// The notification's title.
pub(crate) const NOTICE_TITLE: &str = "Tillandsias: Lemonade";
/// The notification's action label when the window image is missing.
pub(crate) const NOTICE_BUILD_ACTION: &str = "Set it up";

/// The image the window runs (`build_project_browser_spec_on`).
const WINDOW_IMAGE_NAME: &str = "chromium-framework";

/// The window's image for the tray `version`, as the image builder names it.
pub(crate) fn window_image(version: &str) -> String {
    crate::versioned_image_tag(WINDOW_IMAGE_NAME, version)
}

/// "Set it up": build the window image for this version (chromium-core first,
/// as its dependency), the same ensure a forge launch runs for its images.
pub(crate) fn build_window_image(debug: bool) -> Result<(), String> {
    let version = crate::VERSION.trim();
    let root = crate::resolve_runtime_asset_root(version, debug)?;
    crate::ensure_image_exists(&root, WINDOW_IMAGE_NAME, &window_image(version), debug)
}

/// Why a click could not open the window.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum OpenError {
    /// The window image for this version is not built; carries the image name.
    ImageMissing(String),
    /// Anything else, already in words.
    Other(String),
}

impl OpenError {
    /// The notification body (3070-g43f; wording approved by the operator
    /// 2026-12-24). It names no image; [`detail`](Self::detail) does, for logs.
    pub(crate) fn notice(&self) -> String {
        match self {
            OpenError::ImageMissing(_) => "The Lemonade window needs a one-time setup.".to_string(),
            OpenError::Other(why) => format!("The Lemonade window can't open: {why}"),
        }
    }

    /// The log line: the notice, and for a missing image the image's name.
    pub(crate) fn detail(&self) -> String {
        match self {
            OpenError::ImageMissing(image) => format!("{} (missing image {image})", self.notice()),
            OpenError::Other(_) => self.notice(),
        }
    }
}

/// Whether the tray shows the item: the inference container's lemond serves.
pub(crate) fn menu_visible(container_serving: bool) -> bool {
    container_serving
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

/// Where the probe asks, from inside the inference container. The SAME path
/// the window opens (`/`): lemond registers it only when its web-app bundle is
/// installed (upstream `web_ui.cpp`), and without one `/` is a JSON 404 while
/// the API health route still answers. Health alone offered an item that opened a
/// 404 (order 2874-i4tf, operator-reported 2026-12-15).
const PROBE_URL_IN_CONTAINER: &str = "http://localhost:13305/";

/// The curl argv that asks `url` for its status and content type, one line:
/// `<code> <content-type>`. Exits 0 on any HTTP answer; the verdict is
/// [`web_app_answer_serves`]'s.
pub(crate) fn probe_argv(url: &str) -> Vec<String> {
    [
        "curl",
        "-sS",
        "--max-time",
        "2",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code} %{content_type}",
        url,
    ]
    .iter()
    .map(|s| s.to_string())
    .collect()
}

/// Whether a [`probe_argv`] answer is the web app: 200 and `text/html`.
pub(crate) fn web_app_answer_serves(answer: &str) -> bool {
    let mut it = answer.trim().splitn(2, ' ');
    let code = it.next().unwrap_or("");
    let ctype = it.next().unwrap_or("").trim().to_ascii_lowercase();
    code == "200" && (ctype == "text/html" || ctype.starts_with("text/html;"))
}

/// The live answer: the inference container's lemond serves its web app at
/// the URL the window opens, asked from inside it (`podman exec`, no port).
pub(crate) fn container_serving_now() -> bool {
    let argv = probe_argv(PROBE_URL_IN_CONTAINER);
    let args: Vec<&str> = argv.iter().map(String::as_str).collect();
    crate::accel_probe::resolve_inference_container()
        .and_then(|c| crate::accel_probe::inference_container_exec(&c, &args))
        .is_some_and(|answer| web_app_answer_serves(&answer))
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

/// The click: open the inference container's web client, reusing a kept window.
pub(crate) fn open_window(debug: bool) -> Result<(), OpenError> {
    use OpenError::Other;
    if !container_serving_now() {
        return Err(Other(
            "the inference container's Lemonade is not serving".into(),
        ));
    }
    let url = ENCLAVE_WEB_CLIENT_URL;
    match relaunch_action(container_state().as_deref()) {
        Relaunch::AlreadyOpen => Ok(()),
        Relaunch::Start => {
            let out = podman(&["start", WINDOW_CONTAINER]).map_err(Other)?;
            if out.status.success() {
                Ok(())
            } else {
                Err(Other(format!(
                    "podman start {WINDOW_CONTAINER}: {}",
                    String::from_utf8_lossy(&out.stderr).trim()
                )))
            }
        }
        Relaunch::Run => {
            let version = crate::VERSION.trim();
            let image = window_image(version);
            if !image_exists(&image) {
                return Err(OpenError::ImageMissing(image));
            }
            let (profile, policy) = lemonade_dirs().map_err(Other)?;
            let display = crate::BrowserDisplayContext::from_env().map_err(Other)?;
            let spec = window_spec(
                url,
                version,
                &profile,
                &PathBuf::from(crate::ca_dir()),
                &display,
                &policy,
            )
            .map_err(Other)?;
            crate::rt_block_on_podman_run(spec.build_run_args(), WINDOW_CONTAINER, "browser", debug)
                .map_err(Other)
        }
    }
}

/// Whether podman has `image` locally (`podman image exists`: 0 yes, 1 no).
/// A podman that cannot answer counts as present, so the run below reports
/// its own error rather than a misleading "not built".
fn image_exists(image: &str) -> bool {
    match podman(&["image", "exists", image]) {
        Ok(out) => out.status.code() != Some(1),
        Err(_) => true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tillandsias_host_shell::menu_state::{MenuItem, ids};

    #[test]
    fn the_item_shows_iff_the_inference_lemond_serves() {
        assert!(menu_visible(true));
        // Negative control: the container's lemond does not serve.
        assert!(!menu_visible(false));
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

    /// A one-shot fake lemond: answers every connection with `response`.
    fn fake_lemond(response: &'static str) -> String {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("localhost:0").expect("bind");
        let port = listener.local_addr().expect("addr").port();
        std::thread::spawn(move || {
            for mut s in listener.incoming().flatten() {
                let mut buf = [0u8; 2048];
                let _ = s.read(&mut buf);
                let _ = s.write_all(response.as_bytes());
            }
        });
        format!("http://localhost:{port}/")
    }

    fn probe_answer(url: &str) -> Option<String> {
        let argv = probe_argv(url);
        let out = std::process::Command::new(&argv[0])
            .args(&argv[1..])
            .output()
            .ok()?;
        Some(String::from_utf8_lossy(&out.stdout).to_string())
    }

    #[test]
    fn the_item_is_offered_only_when_the_web_app_answers_html() {
        if probe_answer("http://localhost:1/").is_none() {
            eprintln!("skip: no curl on this host");
            return;
        }
        // lemond without its web-app bundle: health is fine, `/` is a JSON 404.
        let json_404 = fake_lemond(
            "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
        );
        let a = probe_answer(&json_404).expect("curl ran");
        assert!(!web_app_answer_serves(&a), "JSON 404 offered: {a}");
        // A JSON 200 (the API, not the web app) is not offered either.
        let json_200 = fake_lemond(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
        );
        let a = probe_answer(&json_200).expect("curl ran");
        assert!(!web_app_answer_serves(&a), "JSON 200 offered: {a}");
        // The web app: 200 text/html.
        let html = fake_lemond(
            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 13\r\nConnection: close\r\n\r\n<html></html>",
        );
        let a = probe_answer(&html).expect("curl ran");
        assert!(web_app_answer_serves(&a), "web app not offered: {a}");
        assert!(menu_visible(web_app_answer_serves(&a)));
    }

    #[test]
    fn the_probe_asks_the_url_the_window_opens() {
        assert_eq!(
            PROBE_URL_IN_CONTAINER.replace("localhost", "inference"),
            ENCLAVE_WEB_CLIENT_URL
        );
        assert!(web_app_answer_serves("200 text/html; charset=utf-8"));
        assert!(!web_app_answer_serves("404 application/json"));
        assert!(!web_app_answer_serves(""));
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

    /// 3070-g43f: the image the click checks for (and "Set it up" builds) is
    /// the one the window runs. If they drifted apart, the check would pass
    /// for an image the run never uses, or the build would make the wrong one.
    #[test]
    fn the_checked_image_is_the_image_the_window_runs() {
        let argv = argv_for(ENCLAVE_WEB_CLIENT_URL);
        let checked = window_image("0.0.0");
        let bare = checked.strip_prefix("localhost/").unwrap_or(&checked);
        assert!(
            argv.iter().any(|a| a == bare || a == &checked),
            "window runs none of {checked:?} / {bare:?}: {}",
            argv.join(" ")
        );
    }

    #[test]
    fn a_missing_image_is_named_in_the_log_not_the_notice() {
        let missing = OpenError::ImageMissing(window_image("9.9.9"));
        assert_eq!(
            missing.notice(),
            "The Lemonade window needs a one-time setup."
        );
        assert!(
            missing
                .detail()
                .contains("tillandsias-chromium-framework:v9.9.9"),
            "{}",
            missing.detail()
        );
        let other = OpenError::Other("podman start x: boom".into());
        assert!(
            other.notice().ends_with("podman start x: boom"),
            "{}",
            other.notice()
        );
    }

    #[test]
    fn the_window_is_an_app_window_on_the_enclave_name_without_devtools() {
        let url = ENCLAVE_WEB_CLIENT_URL;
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
    }
}
