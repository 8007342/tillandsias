//! The tray's host side of `browser.open` (order 1649-xqet).
//!
//! A window is the chromium-framework container, never host Chromium:
//!
//! - started from `build_project_browser_spec` (Wayland-only, only the
//!   compositor socket mounted; order 1641-xbvq);
//! - on its own `--internal` network, whose only other member is a per-window
//!   forwarder answering as `router` (order 1651-5t7n). It passes on only TLS
//!   whose SNI is a host of this project, to the router's :8443, and the
//!   router's strict_sni_host binds the Host header to that SNI. So even a
//!   process that bypasses Chromium reaches its own project and nothing else:
//!   no other project, no plaintext, no host, no internet;
//! - with Chromium host-resolver rules that send the project's hosts to the
//!   router and resolve every other name, and every IP literal, to nothing;
//! - trusting the preview CA (1761-bvyn: the localhost-only issuer of every
//!   router leaf) through an SPKI pin, never the host trust store;
//! - with NO DevTools port and no host listener: a host TCP port would hand
//!   full control of the window, cookies included, to every local process.
//!   Order 1655-urz9: Chromium runs with `--remote-debugging-pipe` under a
//!   small in-container relay (`browser_window_cdp_relay.js`), which serves
//!   the pipe on a Unix socket in a per-window host directory that only the
//!   tray creates and mounts, for the tray's one CDP session per window;
//! - opened at the device's CSS viewport (`--window-size`) on about:blank:
//!   the tray emulates the device over CDP, then navigates.
//!
//! @trace spec:host-browser-mcp, spec:browser-isolation-tray-integration, spec:local-web-preview

use std::path::{Path, PathBuf};
use std::time::Duration;

use base64::Engine as _;
use sha2::{Digest, Sha256};
use tillandsias_browser_mcp::launcher::{
    BrowserContainers, ContainerHandle, ContainerLaunchRequest, Engine, LaunchError,
};

/// The shared router every project's routes go through.
const ROUTER_CONTAINER: &str = "tillandsias-router";
/// The per-window forwarder (`node -e`, from the chromium-framework image).
const FORWARDER_JS: &str = include_str!("browser_window_forwarder.js");
/// The window's entrypoint: Chromium under the CDP pipe relay (1655-urz9).
const CDP_RELAY_JS: &str = include_str!("browser_window_cdp_relay.js");
/// Where the window container sees its CDP socket directory.
const CDP_DIR_IN_CONTAINER: &str = "/run/tillandsias-cdp";
/// The router's preview TLS listener, the forwarder's only upstream.
const ROUTER_TLS_PORT: &str = "8443";

/// One window start: the image is present (`--pull=never`), so this is a
/// wedge detector, not a performance target.
const RUN_BUDGET: Duration = Duration::from_secs(60);

/// `--host-resolver-rules` for one project's window. Chromium applies the
/// first matching rule, and a rule may carry the replacement port: the
/// project's hosts on any port go to `router:8443` (the forwarder, then the
/// router's preview TLS listener). There is no plaintext mapping: a plaintext
/// Host header cannot be bound to a project (order 1651-5t7n). `MAP * ~NOTFOUND`
/// sends every other name, and IP literals too, to NXDOMAIN (measured
/// 2026-10-12: `http://1.1.1.1/` and `https://router:8443/` both end in
/// ERR_NAME_NOT_RESOLVED).
/// The project appears by its host label (order 1763-nc9d), the name the
/// router routes and the leaf certifies.
pub(crate) fn host_resolver_rules(project: &str) -> String {
    format!(
        "MAP *.{}.localhost router:8443, MAP * ~NOTFOUND",
        crate::local_web_preview::host_label(project)
    )
}

/// The forwarder's admission rule, as `browser_window_forwarder.js` applies
/// it to a ClientHello: the SNI, lowercased, must end in
/// `.<TILLANDSIAS_FWD_PROJECT>.localhost`. `fwd_project` is the env value
/// the forwarder was started with; the ONE Rust copy of the rule so the
/// readiness probe can be held to the same check a client faces.
pub(crate) fn forwarder_admits_sni(fwd_project: &str, sni: &str) -> bool {
    let suffix = format!(".{fwd_project}.localhost").to_lowercase();
    sni.to_lowercase().ends_with(&suffix)
}

/// The project as the SNI forwarder knows it (order 1935-svxq): its HOST
/// label, the one the leaf certifies, the router routes and a client sends
/// as SNI. The forwarder script only lowercases, so a raw `demon_attack`
/// here refused every `*.demon-attack.localhost` hello and closed the
/// connection (net::ERR_CONNECTION_CLOSED) while the readiness probe, which
/// dials the router directly, reported serving.
pub(crate) fn forwarder_project(project: &str) -> String {
    crate::local_web_preview::host_label(project)
}

/// The forwarder's container name, derived from the window's network so
/// `stop` can name it from the handle alone.
fn forwarder_name(handle: &ContainerHandle) -> String {
    let suffix = handle
        .network_name
        .strip_prefix("tillandsias-browser-net-")
        .unwrap_or(&handle.network_name);
    format!("tillandsias-browser-fwd-{suffix}")
}

/// The router's address on its own (non-window) network: the enclave in
/// production. The forwarder dials this IP; it does not resolve `router`,
/// because on the window's network that name is the forwarder itself.
fn router_upstream(project: &str) -> Result<(String, String), String> {
    let rows = podman(
        &[
            "inspect",
            "--format",
            "{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{$v.IPAddress}}\n{{end}}",
            ROUTER_CONTAINER,
        ],
        tillandsias_podman::OperationKind::Inspect.default_budget(),
    )?;
    let networks: Vec<(String, String)> = rows
        .lines()
        .filter_map(|l| l.split_once(' '))
        .filter(|(net, ip)| !net.starts_with("tillandsias-browser-net-") && !ip.is_empty())
        .map(|(net, ip)| (net.to_string(), ip.to_string()))
        .collect();
    pick_router_network(&networks, &crate::imagegen_studio::network_name(project))
        .ok_or_else(|| format!("{ROUTER_CONTAINER} has no network address"))
}

/// 1985-stdu: the router network a window's forwarder joins. The project's
/// studio network when the router is on it (so the window reaches the
/// project's studio route, which admits only that subnet), else the enclave,
/// else any.
pub(crate) fn pick_router_network(
    networks: &[(String, String)],
    studio_network: &str,
) -> Option<(String, String)> {
    networks
        .iter()
        .find(|(net, _)| net == studio_network)
        .or_else(|| {
            networks
                .iter()
                .find(|(net, _)| net == tillandsias_podman::ENCLAVE_NETWORK)
        })
        .or_else(|| networks.first())
        .cloned()
}

/// The forwarder's spec: on the window's network as `router`. `start` then
/// connects it to the router's network (`podman network connect`; the spec's
/// passthrough allowlist does not take a second `--network`, and the
/// forwarder dials upstream only per connection). Same hardening as every
/// container (cap-drop ALL, no-new-privileges, keep-id), read-only, nothing
/// published.
pub(crate) fn forwarder_spec(
    handle: &ContainerHandle,
    project: &str,
    window_id: &str,
    router_ip: &str,
    extra_ports: &[u16],
) -> tillandsias_podman::ContainerSpec {
    let extra: Vec<String> = extra_ports.iter().map(u16::to_string).collect();
    tillandsias_podman::ContainerSpec::new(format!(
        "tillandsias-chromium-framework:v{}",
        crate::VERSION.trim()
    ))
    .pull_never()
    .read_only()
    .detached()
    .name(forwarder_name(handle))
    // 1911-3gqy: the same label as the window network, so a sweep by label
    // finds a leaked forwarder.
    .label("tillandsias.browser-window", window_id)
    .network(format!("{}:alias=router", handle.network_name))
    // 1911-3dqo: a small forge sibling, reclaimed before the forge.
    // 1913-ebv8: beside the forge in tillandsias.slice, ranked before it.
    .cgroup_parent(
        crate::oom_slice_args()
            .pop()
            .and_then(|a| a.strip_prefix("--cgroup-parent=").map(str::to_string)),
    )
    .memory_budget(tillandsias_core::forge_budget::ForgeBudget::for_this_host().sibling(5, 32))
    .tmpfs("/tmp:size=8m")
    .env("TILLANDSIAS_FWD_PROJECT", forwarder_project(project))
    .env("TILLANDSIAS_FWD_UPSTREAM_HOST", router_ip)
    .env("TILLANDSIAS_FWD_UPSTREAM_PORT", ROUTER_TLS_PORT)
    .env("TILLANDSIAS_FWD_EXTRA_PORTS", extra.join(","))
    .entrypoint("node")
    .arg("-e")
    .arg(FORWARDER_JS)
}

/// Base64 SHA-256 of a PEM certificate's SubjectPublicKeyInfo: the form
/// `--ignore-certificate-errors-spki-list` takes.
///
/// The pin names the enclave CA, so it holds across leaf rotation; Chromium
/// honours it only when the CA is in the chain the server sends, which is why
/// the preview leaf is published as a full chain (`local_web_preview`).
pub(crate) fn spki_sha256_base64(pem: &str) -> Result<String, String> {
    let body: String = pem
        .lines()
        .skip_while(|line| !line.starts_with("-----BEGIN CERTIFICATE-----"))
        .skip(1)
        .take_while(|line| !line.starts_with("-----END CERTIFICATE-----"))
        .collect();
    let der = base64::engine::general_purpose::STANDARD
        .decode(body.trim())
        .map_err(|e| format!("CA certificate is not PEM: {e}"))?;
    let (_, certificate, _) = der_element(&der)?;
    let (_, tbs, _) = der_element(der_content(certificate)?)?;
    let mut rest = der_content(tbs)?;
    // version [0] EXPLICIT is optional; then serial, signature, issuer,
    // validity, subject, subjectPublicKeyInfo.
    if rest.first() == Some(&0xA0) {
        rest = der_element(rest)?.2;
    }
    for _ in 0..5 {
        rest = der_element(rest)?.2;
    }
    let (tag, spki, _) = der_element(rest)?;
    if tag != 0x30 {
        return Err("CA certificate has no SubjectPublicKeyInfo".into());
    }
    Ok(base64::engine::general_purpose::STANDARD.encode(Sha256::digest(spki)))
}

/// One DER element: (tag, the whole element, what follows it).
fn der_element(input: &[u8]) -> Result<(u8, &[u8], &[u8]), String> {
    let short = || "CA certificate DER is truncated".to_string();
    let tag = *input.first().ok_or_else(short)?;
    let first = *input.get(1).ok_or_else(short)?;
    let (length, header) = if first & 0x80 == 0 {
        (usize::from(first), 2)
    } else {
        let count = usize::from(first & 0x7F);
        if count == 0 || count > 4 {
            return Err("CA certificate DER length is unsupported".into());
        }
        let bytes = input.get(2..2 + count).ok_or_else(short)?;
        (
            bytes.iter().fold(0usize, |n, b| (n << 8) | usize::from(*b)),
            2 + count,
        )
    };
    let end = header.checked_add(length).ok_or_else(short)?;
    let element = input.get(..end).ok_or_else(short)?;
    Ok((tag, element, &input[end..]))
}

fn der_content(element: &[u8]) -> Result<&[u8], String> {
    let (_, whole, _) = der_element(element)?;
    let header = if whole[1] & 0x80 == 0 {
        2
    } else {
        2 + usize::from(whole[1] & 0x7F)
    };
    Ok(&whole[header..])
}

/// Short, name-safe id for a window's container and network.
fn window_suffix(window_id: &str) -> String {
    window_id
        .chars()
        .filter(char::is_ascii_hexdigit)
        .take(12)
        .collect()
}

pub(crate) struct TrayBrowserContainers {
    debug: bool,
}

impl TrayBrowserContainers {
    pub(crate) fn new(debug: bool) -> Self {
        Self { debug }
    }

    /// Start a WebKit engine window (order 1656-tjv4). The image is built on
    /// first use. Same network shape as a Chromium window (1649/1651): its
    /// own --internal network whose only other member is the SNI forwarder,
    /// here also listening on the preview port the URL names.
    fn start_webkit(
        &self,
        request: &ContainerLaunchRequest<'_>,
        display: &crate::BrowserDisplayContext,
    ) -> Result<ContainerHandle, LaunchError> {
        // First use builds the image (~90 s, 1.5 GB) and says so (1776-ch4m:
        // the same seam as a Chromium window).
        let notice = self.ensure_engine_image(Engine::WebKit)?;
        let preview_port = request.url.port_or_known_default().unwrap_or(443);
        let suffix = window_suffix(request.window_id);
        let handle = ContainerHandle {
            container_name: format!("tillandsias-browser-{}-{suffix}", request.project_label),
            network_name: format!("tillandsias-browser-net-{suffix}"),
            profile_dir: crate::browser_profile_root().join(request.window_id),
            cdp_socket: None,
            notice,
        };
        let started = (|| {
            let label = format!("tillandsias.browser-window={}", request.window_id);
            podman(
                &[
                    "network",
                    "create",
                    "--internal",
                    "--label",
                    &label,
                    &handle.network_name,
                ],
                network_budget(),
            )?;
            let (router_network, router_ip) = router_upstream(request.project_label)?;
            let forwarder = forwarder_spec(
                &handle,
                request.project_label,
                request.window_id,
                &router_ip,
                &[preview_port],
            )
            .build_run_argv()
            .map_err(|e| format!("forwarder argv refused: {e}"))?;
            let forwarder: Vec<&str> = forwarder.iter().map(String::as_str).collect();
            podman(&forwarder, RUN_BUDGET)?;
            podman(
                &[
                    "network",
                    "connect",
                    &router_network,
                    &forwarder_name(&handle),
                ],
                network_budget(),
            )?;
            let forwarder_ip = forwarder_ip_on(&handle)?;
            let argv = webkit_window_spec(
                request.project_label,
                &handle,
                // 1761-bvyn: the window reaches only the router's previews,
                // so it trusts only the CA that signs them.
                &crate::preview_ca::dir().join(crate::preview_ca::CRT),
                display,
                &WebKitTarget {
                    url: request.url.as_str(),
                    preview_port,
                    forwarder_ip,
                    playwright_context: &request.playwright_context,
                },
            )?
            .build_run_argv()
            .map_err(|e| format!("webkit container argv refused: {e}"))?;
            let argv: Vec<&str> = argv.iter().map(String::as_str).collect();
            podman(&argv, RUN_BUDGET)
        })();
        if let Err(err) = started {
            if self.debug {
                eprintln!("[tillandsias] browser.open (webkit): {err}; undoing the window");
            }
            self.stop(&handle);
            return Err(LaunchError::Spawn(err));
        }
        watch_window_exit(&handle, self.debug);
        Ok(handle)
    }
}

/// Order 1722-2haw: give a visible window the output-only audio socket, and
/// say in the reply what it got. A window always opens; sound is a bonus
/// whose absence is stated, never silent.
fn with_output_audio(
    mut display: crate::BrowserDisplayContext,
    headless: bool,
) -> (crate::BrowserDisplayContext, String) {
    if headless {
        return (
            display,
            "Audio: none (a headless window has no speakers).".into(),
        );
    }
    // A WSLg compositor is an absolute WAYLAND_DISPLAY (1656-yhjt). WSLg's
    // PulseServer is not yet behind an output-only server.
    if display
        .wayland_display
        .as_deref()
        .is_some_and(|d| d.starts_with('/'))
    {
        return (
            display,
            "Audio: none (sound in WSL2 windows is not supported yet).".into(),
        );
    }
    let Some(runtime) = display.xdg_runtime_dir.clone() else {
        return (display, "Audio: none (XDG_RUNTIME_DIR is not set).".into());
    };
    match crate::host_audio::ensure_output_only_socket(&runtime) {
        Ok(socket) => {
            display.audio_socket = Some(socket);
            (
                display,
                "Audio: playback to the host speakers; the page cannot record (no microphone, no capture of other sound).".into(),
            )
        }
        Err(why) => (display, format!("Audio: none ({why}).")),
    }
}

fn podman(args: &[&str], budget: Duration) -> Result<String, String> {
    let output = crate::podman_command()
        .args(args)
        .output_bounded(budget)
        .map_err(|e| format!("podman {}: {e}", args.first().unwrap_or(&"")))?;
    if output.status.success() {
        Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
    } else {
        Err(format!(
            "podman {} failed: {}",
            args.first().unwrap_or(&""),
            String::from_utf8_lossy(&output.stderr).trim()
        ))
    }
}

/// Order 1911-3dqo: a browser window's cgroup budget, half its forge's, with
/// no protected working set. pids stays at the windows' former 512.
fn window_budget() -> tillandsias_core::forge_budget::ForgeBudget {
    tillandsias_core::forge_budget::ForgeBudget::for_this_host().sibling(50, 512)
}

fn network_budget() -> Duration {
    tillandsias_podman::OperationKind::Network.default_budget()
}

/// A window's CDP socket directory on the host: per window, 0700, created
/// and removed by the tray, and mounted into that window's container only.
fn cdp_dir(window_id: &str) -> PathBuf {
    crate::browser_profile_root().join(format!("{window_id}.cdp"))
}

/// The chromium-framework image's USER (chromium). Under ROOTFUL keep-id the
/// uid map is the identity, so the window process is this uid on the host too.
pub(crate) const WINDOW_UID: u32 = 1000;

/// How a window's own host dirs (its CDP socket dir and its profile) are
/// mounted (order 1795-rtfy). Measured on the v56.10.18.1 macOS guest
/// (rootful podman): the tray made them root-owned 0700 under
/// /run/user/0/tillandsias, which is user_tmp_t, and the relay died with
/// `listen EACCES` on cdp.sock. SELinux denies container_t a socket in
/// user_tmp_t, and DAC denies chromium (1000) a root-owned 0700 dir; each
/// alone refused the listen. Rootful mounts relabel privately (`Z`) and the
/// dirs are given to the window user ([`own_window_dir`]). Rootless keeps a
/// plain rw mount: the dirs are the user's own, which keep-id maps the window
/// to, and that path works today.
pub(crate) fn window_dir_mode(rootful: bool) -> tillandsias_podman::MountMode {
    if rootful {
        tillandsias_podman::MountMode::Custom("rw,Z".into())
    } else {
        tillandsias_podman::MountMode::ReadWrite
    }
}

/// Give a window's dir to the window user when podman is rootful; a no-op
/// rootless, where the dir is already the mapped user's.
pub(crate) fn own_window_dir(dir: &Path, rootful: bool) -> std::io::Result<()> {
    give_dir_to(dir, window_dir_owner(rootful))
}

/// Who a window's dirs must belong to: the window user under rootful podman,
/// nobody new rootless.
pub(crate) fn window_dir_owner(rootful: bool) -> Option<u32> {
    rootful.then_some(WINDOW_UID)
}

fn give_dir_to(dir: &Path, owner: Option<u32>) -> std::io::Result<()> {
    if let Some(uid) = owner {
        std::os::unix::fs::chown(dir, Some(uid), Some(uid))?;
    }
    Ok(())
}

/// The window's container spec: `build_project_browser_spec` plus the
/// window's network, the resolver rules, the pin, the device's window size,
/// and the CDP pipe relay as entrypoint. Nothing is published.
///
/// It opens about:blank: the tray emulates the device over CDP before it
/// navigates (order 1655-urz9). `surface` is a visible window or, for order
/// 1712-3fsw, headless; everything else (network, pin, CDP relay) is the same.
/// `rootful` picks the window dirs' mount mode (1795-rtfy, [`window_dir_mode`]).
#[allow(clippy::too_many_arguments)]
pub(crate) fn browser_window_spec(
    project: &str,
    handle: &ContainerHandle,
    certs_dir: &Path,
    surface: crate::BrowserSurface<'_>,
    ca_spki: &str,
    window_size: (u32, u32),
    cdp_dir: &Path,
    rootful: bool,
) -> Result<tillandsias_podman::ContainerSpec, String> {
    let entrypoint = serde_json::json!(["node", "-e", CDP_RELAY_JS, "--"]).to_string();
    Ok(crate::build_project_browser_spec_on(
        "about:blank",
        crate::VERSION.trim(),
        &handle.profile_dir,
        window_dir_mode(rootful),
        certs_dir,
        surface,
        &handle.container_name,
    )?
    .entrypoint(entrypoint)
    .volume(
        cdp_dir.display().to_string(),
        CDP_DIR_IN_CONTAINER,
        window_dir_mode(rootful),
    )
    .env(
        "TILLANDSIAS_CDP_SOCKET",
        format!("{CDP_DIR_IN_CONTAINER}/cdp.sock"),
    )
    .network(&handle.network_name)
    // Order 1725-cgh2: no IPv6, so no DAD settling after start, whose turn
    // to a valid address aborted the first page's requests with
    // net::ERR_NETWORK_CHANGED. The window's network is --internal and its
    // names resolve to the forwarder over IPv4.
    .disable_ipv6()
    // 1911-3dqo: a window is a forge sibling, reclaimed before the forge.
    // 1913-ebv8: beside the forge in tillandsias.slice, ranked before it.
    .cgroup_parent(
        crate::oom_slice_args()
            .pop()
            .and_then(|a| a.strip_prefix("--cgroup-parent=").map(str::to_string)),
    )
    .memory_budget(window_budget())
    .arg(format!(
        "--host-resolver-rules={}",
        host_resolver_rules(project)
    ))
    .arg(format!("--ignore-certificate-errors-spki-list={ca_spki}"))
    .arg(format!("--window-size={},{}", window_size.0, window_size.1)))
}

/// The WebKit engine window's container (order 1656-tjv4): Playwright's
/// Linux WebKit, headful, Wayland only, emulating the device through a
/// Playwright context, on the window's own `--internal` network.
///
/// - Names: WebKitGTK resolves through GLib, which answers EVERY `*.localhost`
///   name with loopback and never reads /etc/hosts for them (measured
///   2026-10-13). So the window's own launcher runs a loopback relay on the
///   preview port to the forwarder (`TILLANDSIAS_WEBKIT_RELAY`). Do not drop
///   the relay in favour of `--add-host`: WebKit would never see the mapping.
///   The `--add-host` entries stay for non-GLib clients. The project binding
///   is the forwarder's SNI check plus the router's strict_sni_host, unchanged.
/// - Trust: the enclave CA, bind-mounted read-only as the container's WHOLE
///   system bundle. No other root, never ignoreHTTPSErrors.
/// - `label=disable` (ContainerSpec's default) for the same reason as the
///   Chromium window (1641-xbvq, noted under 1252-qyii): without it GTK cannot
///   connect to the host compositor's socket.
pub(crate) fn webkit_window_spec(
    project: &str,
    handle: &ContainerHandle,
    ca_file: &Path,
    display: &crate::BrowserDisplayContext,
    target: &WebKitTarget<'_>,
) -> Result<tillandsias_podman::ContainerSpec, String> {
    let WebKitTarget {
        url,
        preview_port,
        forwarder_ip,
        playwright_context,
    } = *target;
    let (socket, socket_name) = display.wayland_socket()?;
    let mut spec = tillandsias_podman::ContainerSpec::new(format!(
        "tillandsias-webkit:v{}",
        crate::VERSION.trim()
    ))
    .pull_never()
    .read_only()
    .detached()
    .name(&handle.container_name)
    .network(&handle.network_name)
    // Order 1725-cgh2: no IPv6, so no DAD settling after start, whose turn
    // to a valid address aborted the first page's requests with
    // net::ERR_NETWORK_CHANGED. The window's network is --internal and its
    // names resolve to the forwarder over IPv4.
    .disable_ipv6()
    // 1911-3dqo: a window is a forge sibling, reclaimed before the forge.
    // 1913-ebv8: beside the forge in tillandsias.slice, ranked before it.
    .cgroup_parent(
        crate::oom_slice_args()
            .pop()
            .and_then(|a| a.strip_prefix("--cgroup-parent=").map(str::to_string)),
    )
    .memory_budget(window_budget())
    .tmpfs("/tmp:size=256m")
    .tmpfs("/dev/shm:size=256m")
    .bind_mount(
        ca_file.display().to_string(),
        "/etc/ssl/certs/ca-certificates.crt",
        true,
    )
    .tmpfs(format!("{WEBKIT_RUNTIME_DIR}:size=1m,mode=0700,U"))
    .volume(
        socket.display().to_string(),
        format!("{WEBKIT_RUNTIME_DIR}/{socket_name}"),
        tillandsias_podman::MountMode::ReadWrite,
    )
    .env("XDG_RUNTIME_DIR", WEBKIT_RUNTIME_DIR)
    .env("WAYLAND_DISPLAY", &socket_name)
    .env("GDK_BACKEND", "wayland")
    .env("HOME", "/tmp")
    .env("TILLANDSIAS_WEBKIT_URL", url)
    .env("TILLANDSIAS_WEBKIT_DEVICE", playwright_context.to_string())
    .env(
        "TILLANDSIAS_WEBKIT_RELAY",
        format!("{forwarder_ip}:{preview_port}"),
    );
    // Order 1722-2haw: the same output-only socket file as a Chromium window.
    if let Some((socket, _, _)) = display.audio_mount() {
        let inside = format!("{WEBKIT_RUNTIME_DIR}/pulse-native");
        spec = spec
            .volume(socket, &inside, tillandsias_podman::MountMode::ReadWrite)
            .env("PULSE_SERVER", format!("unix:{inside}"));
    }
    // 1725-wkfl: the router's own host list (www and every dev service), not
    // a second literal pair; `web.` was never in the leaf's SAN.
    for name in crate::local_web_preview::preview_hosts(project) {
        spec = spec.add_host(&name, forwarder_ip)?;
    }
    Ok(spec)
}

/// What one WebKit window shows and where its relay points.
#[derive(Clone, Copy)]
pub(crate) struct WebKitTarget<'a> {
    pub(crate) url: &'a str,
    pub(crate) preview_port: u16,
    pub(crate) forwarder_ip: std::net::IpAddr,
    pub(crate) playwright_context: &'a serde_json::Value,
}

/// The WebKit window's private runtime dir: only the Wayland socket file.
const WEBKIT_RUNTIME_DIR: &str = "/run/user/browser";

/// The forwarder's IP on the window's own network: the address the WebKit
/// window's relay and `--add-host` entries name.
fn forwarder_ip_on(handle: &ContainerHandle) -> Result<std::net::IpAddr, String> {
    let ip = podman(
        &[
            "inspect",
            "--format",
            &format!(
                "{{{{(index .NetworkSettings.Networks \"{}\").IPAddress}}}}",
                handle.network_name
            ),
            &forwarder_name(handle),
        ],
        tillandsias_podman::OperationKind::Inspect.default_budget(),
    )?;
    ip.trim()
        .parse()
        .map_err(|e| format!("forwarder address {ip:?} on {}: {e}", handle.network_name))
}

/// Order 1776-ch4m: a window's image is built on first use, for either engine.
///
/// A host that never ran `--init` has no Chromium image, and the forge launch
/// does not build it (the operator's low-end-host ruling), so the first
/// `browser.open` builds it here, once, under the seam's per-image lock.
/// `present` and `ensure` are the seams the tests count. Returns the
/// first-use notice when it built.
fn ensure_window_image(
    engine: Engine,
    present: impl Fn(&str) -> bool,
    ensure: impl FnOnce(&[&str]) -> Result<(), String>,
) -> Result<Option<String>, LaunchError> {
    let site = match engine {
        Engine::Chromium => crate::launch_images::LaunchSite::ChromiumWindow,
        Engine::WebKit => crate::launch_images::LaunchSite::WebKitWindow,
    };
    let images = crate::launch_images::launch_images(site);
    let version = crate::VERSION.trim();
    if images
        .iter()
        .all(|name| present(&crate::versioned_image_tag(name, version)))
    {
        return Ok(None);
    }
    // First use builds the image (WebKit ~90 s; Chromium several minutes):
    // say so in the result rather than a silent wait. The seam also pushes
    // the build label wherever build progress is shown (1776-pr0g makes it
    // live during the wait).
    let started = std::time::Instant::now();
    ensure(images).map_err(|e| {
        LaunchError::Spawn(format!(
            "the {} image is not available: {e}",
            engine.label()
        ))
    })?;
    Ok(Some(format!(
        "Prepared the {} engine on first use ({} s); later windows open without this wait.",
        engine.label(),
        started.elapsed().as_secs()
    )))
}

/// Order 1776-pr0g: one background first-use build per engine, owned by this
/// process (the seam's per-image lock still serialises across processes).
/// `outcome` is the finished [`ensure_window_image`] result, kept until the
/// next `browser.open` collects it.
#[derive(Default)]
pub(crate) struct EngineBuild {
    outcome: Option<Result<Option<String>, String>>,
    /// "Preparing" replies already given for this build (2755-8jmx).
    asked: u32,
}

static ENGINE_BUILDS: std::sync::Mutex<[Option<EngineBuild>; 2]> =
    std::sync::Mutex::new([None, None]);

/// Signalled, under [`ENGINE_BUILDS`], when a build ends (2755-8jmx).
static ENGINE_BUILT: std::sync::Condvar = std::sync::Condvar::new();

/// 2755-8jmx: how long a `browser.open` waits for a running build before it
/// answers "preparing". A model has no way to sleep, so a wait it is only told
/// about is a wait it skips. Well under an MCP client's 60 s call timeout, with
/// room for the window to open after a build that ends inside it.
const ENGINE_HOLD: std::time::Duration = std::time::Duration::from_secs(25);

/// One `attempt`; if the engine is still preparing, wait up to `hold` for the
/// build to END (a signal, never a poll), then attempt again.
fn attempt_held(
    builds: &std::sync::Mutex<[Option<EngineBuild>; 2]>,
    built: &std::sync::Condvar,
    index: usize,
    hold: std::time::Duration,
    attempt: impl Fn(&mut Option<EngineBuild>) -> Result<Option<String>, LaunchError>,
) -> Result<Option<String>, LaunchError> {
    let mut slots = builds.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(build) = slots[index].as_mut() {
        build.asked += 1;
    }
    match attempt(&mut slots[index]) {
        Err(LaunchError::Preparing { .. }) => {}
        done => return done,
    }
    let (mut slots, _) = built
        .wait_timeout_while(slots, hold, |s| {
            s[index].as_ref().is_some_and(|b| b.outcome.is_none())
        })
        .unwrap_or_else(|p| p.into_inner());
    attempt(&mut slots[index])
}

fn engine_index(engine: Engine) -> usize {
    match engine {
        Engine::Chromium => 0,
        Engine::WebKit => 1,
    }
}

/// Order 1776-pr0g: never hold `browser.open` through a first-use build.
///
/// Missing images start ONE background build (`spawn`) and the call returns
/// [`LaunchError::Preparing`] with the step the build is on; calls while it
/// runs return the same with the newer step; the first call after it
/// finished collects its outcome: the first-use notice, or the failure.
/// `progress` reads a build's step (the helper log, live). `busy` reads the
/// seconds until a failed build's scheduled automatic retry (its marker,
/// 1776-brk3), so the caller is told "busy, try again in N" rather than
/// that anything failed.
pub(crate) fn engine_image_ready_or_preparing(
    engine: Engine,
    slot: &mut Option<EngineBuild>,
    present: impl Fn(&str) -> bool,
    spawn: impl FnOnce(),
    progress: impl Fn(&str) -> Option<(u64, u64, String)>,
    busy: impl Fn(&str) -> Option<u64>,
) -> Result<Option<String>, LaunchError> {
    if let Some(build) = slot.as_mut() {
        match build.outcome.take() {
            Some(Ok(notice)) => {
                *slot = None;
                return Ok(notice);
            }
            Some(Err(e)) => {
                *slot = None;
                return Err(LaunchError::Spawn(e));
            }
            None => return Err(preparing(engine, build.asked, &progress, &busy)),
        }
    }
    let site = match engine {
        Engine::Chromium => crate::launch_images::LaunchSite::ChromiumWindow,
        Engine::WebKit => crate::launch_images::LaunchSite::WebKitWindow,
    };
    let version = crate::VERSION.trim();
    if crate::launch_images::launch_images(site)
        .iter()
        .all(|name| present(&crate::versioned_image_tag(name, version)))
    {
        return Ok(None);
    }
    *slot = Some(EngineBuild::default());
    spawn();
    Err(preparing(engine, 0, &progress, &busy))
}

/// The reply while an engine's image builds: the step of whichever of its
/// images (or their bases) is building, or, while one waits for its
/// automatic retry, how long to wait.
fn preparing(
    engine: Engine,
    asked: u32,
    progress: &impl Fn(&str) -> Option<(u64, u64, String)>,
    busy: &impl Fn(&str) -> Option<u64>,
) -> LaunchError {
    let site = match engine {
        Engine::Chromium => crate::launch_images::LaunchSite::ChromiumWindow,
        Engine::WebKit => crate::launch_images::LaunchSite::WebKitWindow,
    };
    let mut names: Vec<&str> = Vec::new();
    for name in crate::launch_images::launch_images(site) {
        if let Some(base) = crate::image_dependency(name) {
            names.push(base);
        }
        names.push(name);
    }
    use tillandsias_browser_mcp::server::{preparing_retry_after_s, wait_advice};
    let retry = preparing_retry_after_s(asked);
    if let Some(wait) = names.iter().rev().find_map(|name| busy(name)) {
        let wait = wait.max(retry);
        return LaunchError::Preparing {
            engine,
            notice: format!(
                "Preparing the {} engine (first use) — busy; call browser.open again in {} min; {}",
                engine.label(),
                wait.div_ceil(60),
                wait_advice(wait, "browser.open")
            ),
            step: None,
            retry_after_s: wait,
        };
    }
    let step = names
        .iter()
        .rev()
        .find_map(|name| progress(name).map(|p| (*name, p)));
    let notice = match &step {
        Some((name, (n, m, what))) => format!(
            "Preparing the {} engine (first use) — building {name}, step {n}/{m}: {what}; {}",
            engine.label(),
            wait_advice(retry, "browser.open")
        ),
        None => format!(
            "Preparing the {} engine (first use) — {}; {}",
            engine.label(),
            crate::image_build_progress::STEP_UNKNOWN,
            wait_advice(retry, "browser.open")
        ),
    };
    // cold-start-advice: both arms of `notice` above
    LaunchError::Preparing {
        engine,
        notice,
        step: step.map(|(_, (n, m, _))| (n, m)),
        retry_after_s: retry,
    }
}

impl TrayBrowserContainers {
    /// The live seams for [`engine_image_ready_or_preparing`] and
    /// [`ensure_window_image`].
    fn ensure_engine_image(&self, engine: Engine) -> Result<Option<String>, LaunchError> {
        let debug = self.debug;
        let present = |tag: &str| {
            podman(
                &["image", "exists", tag],
                tillandsias_podman::OperationKind::Inspect.default_budget(),
            )
            .is_ok()
        };
        // A base builds in its dependent's helper, so its step is in that log.
        let progress = |name: &str| {
            crate::image_build_progress::image_build_progress(name).or_else(|| {
                let site = match engine {
                    Engine::Chromium => crate::launch_images::LaunchSite::ChromiumWindow,
                    Engine::WebKit => crate::launch_images::LaunchSite::WebKitWindow,
                };
                crate::launch_images::launch_images(site)
                    .iter()
                    .find(|d| crate::image_dependency(d) == Some(name))
                    .and_then(|d| crate::image_build_progress::base_build_progress(name, d))
            })
        };
        let attempt = |slot: &mut Option<EngineBuild>| {
            engine_image_ready_or_preparing(
                engine,
                slot,
                present,
                move || {
                    std::thread::spawn(move || {
                        let outcome = ensure_window_image(engine, present, |images| {
                            let version = crate::VERSION.trim();
                            let root = crate::resolve_runtime_asset_root(version, debug)?;
                            crate::ensure_versioned_images(&root, images, version, debug)
                        })
                        .map_err(|e| e.to_string());
                        let mut slots = ENGINE_BUILDS.lock().unwrap_or_else(|p| p.into_inner());
                        if let Some(build) = slots[engine_index(engine)].as_mut() {
                            build.outcome = Some(outcome);
                        }
                        ENGINE_BUILT.notify_all();
                    });
                },
                progress,
                |name: &str| {
                    let dir = crate::image_ensure_marker_dir()?;
                    let marker = crate::image_ensure_marker::load(&dir, name)?;
                    let now = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map_or(0, |d| d.as_secs());
                    crate::image_ensure_marker::busy_retry_after_secs(&marker, now)
                },
            )
        };
        attempt_held(
            &ENGINE_BUILDS,
            &ENGINE_BUILT,
            engine_index(engine),
            ENGINE_HOLD,
            attempt,
        )
    }
}

impl BrowserContainers for TrayBrowserContainers {
    fn preview_tls_port(&self) -> Option<u16> {
        crate::local_web_preview::tls_port().ok()
    }

    fn routed_hosts(&self) -> Vec<String> {
        crate::local_web_preview::browser_routed_hosts()
    }

    /// Order 1712-3fsw: a window can be shown only through a Wayland socket
    /// that exists. The macOS and Windows VM guests have none today, and
    /// neither does a Linux session without Wayland.
    fn has_display(&self) -> bool {
        crate::BrowserDisplayContext::from_env()
            .and_then(|display| display.wayland_socket())
            .is_ok()
    }

    fn start(&self, request: &ContainerLaunchRequest<'_>) -> Result<ContainerHandle, LaunchError> {
        let suffix = window_suffix(request.window_id);
        let router = podman(
            &[
                "inspect",
                "--format",
                "{{.State.Running}}",
                ROUTER_CONTAINER,
            ],
            tillandsias_podman::OperationKind::Inspect.default_budget(),
        );
        if router.as_deref() != Ok("true") {
            return Err(LaunchError::Spawn(format!(
                "the router ({ROUTER_CONTAINER}) is not running; publish the project's preview first"
            )));
        }
        let certs_dir = PathBuf::from(crate::ca_dir());
        // 1761-bvyn: pin the preview CA, the issuer of every leaf the router
        // serves; the window is allowlisted to those previews only.
        let pem = std::fs::read_to_string(crate::preview_ca::dir().join(crate::preview_ca::CRT))
            .map_err(|e| {
                LaunchError::Spawn(format!("the preview CA certificate is unreadable: {e}"))
            })?;
        let ca_spki = spki_sha256_base64(&pem).map_err(LaunchError::Spawn)?;
        let display = crate::BrowserDisplayContext::from_env().map_err(LaunchError::Spawn)?;
        let (display, audio) = with_output_audio(display, request.headless);
        let add_audio = |mut handle: ContainerHandle| {
            handle.notice = Some(match handle.notice.take() {
                Some(notice) => format!("{notice} {audio}"),
                None => audio.clone(),
            });
            handle
        };
        if request.engine == Engine::WebKit {
            // browser.open never asks for this (it emulates in Chromium
            // instead); refuse rather than mount a compositor socket anyway.
            if request.headless {
                return Err(LaunchError::Spawn(
                    "a headless window is Chromium; the WebKit engine needs a display".into(),
                ));
            }
            return self.start_webkit(request, &display).map(add_audio);
        }
        // 1776-ch4m: a host that never ran --init has no Chromium image; build
        // it now, once, before anything is created that would need undoing.
        let first_use = self.ensure_engine_image(Engine::Chromium)?;
        // Order 1712-3fsw: headless mounts nothing of the display stack.
        let surface = if request.headless {
            crate::BrowserSurface::Headless
        } else {
            crate::BrowserSurface::Window(&display)
        };
        let profile_dir = crate::browser_profile_root().join(request.window_id);
        std::fs::create_dir_all(&profile_dir)?;
        let cdp_dir = cdp_dir(request.window_id);
        {
            use std::os::unix::fs::DirBuilderExt;
            std::fs::DirBuilder::new().mode(0o700).create(&cdp_dir)?;
        }
        // 1795-rtfy: under rootful podman the window user must own both.
        let rootful = crate::running_as_root();
        own_window_dir(&profile_dir, rootful)?;
        own_window_dir(&cdp_dir, rootful)?;

        let handle = ContainerHandle {
            container_name: format!("tillandsias-browser-{}-{suffix}", request.project_label),
            network_name: format!("tillandsias-browser-net-{suffix}"),
            profile_dir,
            cdp_socket: Some(cdp_dir.join("cdp.sock")),
            notice: first_use,
        };
        // From here every failure undoes what was made.
        let started = (|| {
            let label = format!("tillandsias.browser-window={}", request.window_id);
            podman(
                &[
                    "network",
                    "create",
                    "--internal",
                    "--label",
                    &label,
                    &handle.network_name,
                ],
                network_budget(),
            )?;
            let (router_network, router_ip) = router_upstream(request.project_label)?;
            let forwarder = forwarder_spec(
                &handle,
                request.project_label,
                request.window_id,
                &router_ip,
                &[],
            )
            .build_run_argv()
            .map_err(|e| format!("forwarder argv refused: {e}"))?;
            let forwarder: Vec<&str> = forwarder.iter().map(String::as_str).collect();
            podman(&forwarder, RUN_BUDGET)?;
            podman(
                &[
                    "network",
                    "connect",
                    &router_network,
                    &forwarder_name(&handle),
                ],
                network_budget(),
            )?;
            let argv = browser_window_spec(
                request.project_label,
                &handle,
                &certs_dir,
                surface,
                &ca_spki,
                request.window_size,
                &cdp_dir,
                rootful,
            )?
            .build_run_argv()
            .map_err(|e| format!("browser container argv refused: {e}"))?;
            let argv: Vec<&str> = argv.iter().map(String::as_str).collect();
            podman(&argv, RUN_BUDGET)
        })();
        if let Err(err) = started {
            if self.debug {
                eprintln!("[tillandsias] browser.open: {err}; undoing the window");
            }
            self.stop(&handle);
            return Err(LaunchError::Spawn(err));
        }
        watch_window_exit(&handle, self.debug);
        Ok(add_audio(handle))
    }

    fn stop(&self, handle: &ContainerHandle) {
        reap_window(handle, self.debug);
    }
}

/// Remove everything a window made: its container, forwarder, network,
/// profile dir and CDP dir. Idempotent, so a close and the exit watcher may
/// both run it (order 1911-3gqy).
fn reap_window(handle: &ContainerHandle, debug: bool) {
    let forwarder = forwarder_name(handle);
    let steps: [&[&str]; 3] = [
        &["rm", "-f", "-t", "0", &handle.container_name],
        &["rm", "-f", "-t", "0", &forwarder],
        &["network", "rm", "-f", &handle.network_name],
    ];
    for args in steps {
        if let Err(err) = podman(args, network_budget())
            && debug
        {
            eprintln!("[tillandsias] browser.close: {err}");
        }
    }
    let _ = std::fs::remove_dir_all(&handle.profile_dir);
    if let Some(dir) = handle.cdp_socket.as_deref().and_then(Path::parent) {
        let _ = std::fs::remove_dir_all(dir);
    }
}

/// How long one `podman wait` may block. A window can stay open for days, and
/// the watcher re-checks after each wait returns, so this only bounds a single
/// call.
const WINDOW_WAIT_BUDGET: Duration = Duration::from_secs(24 * 60 * 60);

/// Order 1911-3gqy. A window runs `--rm`, so closing it removes only the
/// window: its forwarder, network and profile dir used to leak (11 forwarders
/// and 12 networks live on lenovinha with zero windows). This waits for the
/// window to exit on its own thread, then reaps what it left. `wait` returns
/// once the named container is gone; `reap` removes the rest.
fn reap_when_window_exits<W, R>(handle: ContainerHandle, wait: W, reap: R)
where
    W: FnOnce(&str) + Send + 'static,
    R: FnOnce(&ContainerHandle) + Send + 'static,
{
    std::thread::spawn(move || {
        wait(&handle.container_name);
        reap(&handle);
    });
}

/// The production exit watcher: `podman wait` on the window, then reap it. A
/// failed or timed-out `podman wait` is NOT an exit: it reaps only once the
/// window is gone or no longer running, so a transient podman error never
/// closes a live window.
fn watch_window_exit(handle: &ContainerHandle, debug: bool) {
    reap_when_window_exits(
        handle.clone(),
        |name: &str| loop {
            let _ = crate::podman_command()
                .args(["wait", name])
                .output_bounded(WINDOW_WAIT_BUDGET);
            let running = podman(
                &[
                    "container",
                    "inspect",
                    "--format",
                    "{{.State.Running}}",
                    name,
                ],
                network_budget(),
            );
            if running.as_deref() != Ok("true") {
                return;
            }
            std::thread::sleep(Duration::from_secs(5));
        },
        move |h: &ContainerHandle| reap_window(h, debug),
    );
}

/// Order 1911-3gqy (slice 3). The window suffixes whose forwarder or network
/// survives with NO window container. A window is
/// `tillandsias-browser-<project>-<suffix>`, its forwarder
/// `tillandsias-browser-fwd-<suffix>` and its network
/// `tillandsias-browser-net-<suffix>`; the suffix is the join. Liveness is the
/// window container itself, never a registry: a plain tray exit leaves forges
/// and their windows running for the next tray to adopt (1988-trkp), so a
/// sweep by label alone would close windows an agent is still using.
#[cfg_attr(not(feature = "tray"), allow(dead_code))]
pub(crate) fn orphan_window_suffixes(containers: &[String], networks: &[String]) -> Vec<String> {
    let mut windows = std::collections::BTreeSet::new();
    let mut leftovers = std::collections::BTreeSet::new();
    for name in containers {
        let Some(rest) = name.strip_prefix("tillandsias-browser-") else {
            continue;
        };
        if let Some(suffix) = rest.strip_prefix("fwd-") {
            leftovers.insert(suffix.to_string());
        } else if let Some((_, suffix)) = rest.rsplit_once('-') {
            windows.insert(suffix.to_string());
        }
    }
    for name in networks {
        if let Some(suffix) = name.strip_prefix("tillandsias-browser-net-") {
            leftovers.insert(suffix.to_string());
        }
    }
    leftovers
        .into_iter()
        .filter(|s| !s.is_empty() && !windows.contains(s))
        .collect()
}

/// Remove every orphaned forwarder and window network (see
/// [`orphan_window_suffixes`]). Called on tray start and on Quit; `--reset`
/// already removes every Tillandsias network. Returns how many windows' worth
/// of leftovers it reaped. A podman listing that fails reaps nothing.
#[cfg_attr(not(feature = "tray"), allow(dead_code))]
pub(crate) fn sweep_orphan_windows(debug: bool) -> usize {
    let filter = "label=tillandsias.browser-window";
    let Ok(containers) = podman(&["ps", "-a", "--format", "{{.Names}}"], network_budget()) else {
        return 0;
    };
    let Ok(networks) = podman(
        &["network", "ls", "--filter", filter, "--format", "{{.Name}}"],
        network_budget(),
    ) else {
        return 0;
    };
    let lines = |s: &str| {
        s.lines()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .map(str::to_string)
            .collect::<Vec<_>>()
    };
    let orphans = orphan_window_suffixes(&lines(&containers), &lines(&networks));
    for suffix in &orphans {
        let fwd = format!("tillandsias-browser-fwd-{suffix}");
        let net = format!("tillandsias-browser-net-{suffix}");
        for args in [
            &["rm", "-f", "-t", "0", fwd.as_str()][..],
            &["network", "rm", "-f", net.as_str()][..],
        ] {
            if let Err(err) = podman(args, network_budget())
                && debug
            {
                eprintln!("[tillandsias] browser sweep: {err}");
            }
        }
    }
    if debug && !orphans.is_empty() {
        eprintln!(
            "[tillandsias] browser sweep: reaped {} orphaned window(s) (1911-3gqy)",
            orphans.len()
        );
    }
    orphans.len()
}

#[cfg(test)]
mod tests {
    /// 1795-rtfy, red first: on the rootful macOS guest the relay died with
    /// `listen EACCES` on cdp.sock, because the window's dirs were mounted
    /// plain rw from user_tmp_t and owned by root. A rootful window mounts its
    /// CDP dir and its profile relabelled (`Z`), so its own private label
    /// lets container_t create the socket (measured: LISTEN-OK).
    #[test]
    fn a_projects_window_joins_its_studio_network_when_the_router_is_on_it() {
        let nets = |v: &[(&str, &str)]| -> Vec<(String, String)> {
            v.iter()
                .map(|(a, b)| (a.to_string(), b.to_string()))
                .collect()
        };
        let both = nets(&[
            ("tillandsias-enclave", "10.0.0.2"),
            ("tillandsias-studio-kumbia", "10.89.7.2"),
        ]);
        // 1985-stdu: the project's studio network wins, so the window's
        // traffic reaches the router from inside the subnet the route admits.
        assert_eq!(
            pick_router_network(&both, "tillandsias-studio-kumbia"),
            Some(("tillandsias-studio-kumbia".into(), "10.89.7.2".into()))
        );
        // Another project's window stays on the enclave (outside the subnet).
        assert_eq!(
            pick_router_network(&both, "tillandsias-studio-other"),
            Some(("tillandsias-enclave".into(), "10.0.0.2".into()))
        );
    }

    #[test]
    fn a_rootful_window_mounts_its_own_dirs_relabelled() {
        let handle = ContainerHandle {
            container_name: "tillandsias-browser-acme-0123456789ab".into(),
            network_name: "tillandsias-browser-net-0123456789ab".into(),
            profile_dir: PathBuf::from("/run/user/0/tillandsias/browser/win-1"),
            cdp_socket: Some(PathBuf::from(
                "/run/user/0/tillandsias/browser/win-1.cdp/cdp.sock",
            )),
            notice: None,
        };
        let argv = |rootful| {
            browser_window_spec(
                "acme",
                &handle,
                Path::new("/tmp/ca"),
                crate::BrowserSurface::Headless,
                "PIN=",
                (428, 926),
                Path::new("/run/user/0/tillandsias/browser/win-1.cdp"),
                rootful,
            )
            .unwrap()
            .build_run_argv()
            .unwrap()
            .join(" ")
        };
        let rootful = argv(true);
        assert!(
            rootful.contains(&format!(
                "/run/user/0/tillandsias/browser/win-1.cdp:{CDP_DIR_IN_CONTAINER}:rw,Z"
            )),
            "{rootful}"
        );
        assert!(
            rootful.contains(
                "/run/user/0/tillandsias/browser/win-1:/run/user/0/tillandsias/browser/win-1:rw,Z"
            ),
            "{rootful}"
        );
        // NEGATIVE CONTROL: rootless keeps the plain rw mounts that work there.
        let rootless = argv(false);
        assert!(!rootless.contains(",Z"), "{rootless}");
        assert!(
            rootless.contains(&format!(
                "/run/user/0/tillandsias/browser/win-1.cdp:{CDP_DIR_IN_CONTAINER}:rw"
            )),
            "{rootless}"
        );
    }

    /// 1795-rtfy: DAC refused chromium (uid 1000) a root-owned 0700 dir even
    /// with SELinux out of the way (measured), so a rootful window's dirs go to
    /// the window user. Rootless is a no-op: the dir is already the mapped
    /// user's.
    ///
    /// The runner's own uid is not assumed: a gate user that IS uid 1000
    /// (macuahuitl, land run 175) chowns its own dir to 1000 and succeeds. So
    /// the owner decision is asserted directly, and the chown is exercised
    /// against a uid that is never the runner's: refused for a non-root
    /// runner (which proves it is attempted), applied for root.
    #[test]
    fn a_rootful_window_dir_is_given_to_the_window_user() {
        use std::os::unix::fs::MetadataExt;
        assert_eq!(window_dir_owner(true), Some(WINDOW_UID));
        assert_eq!(window_dir_owner(false), None);
        let d = tempfile::tempdir().unwrap();
        let before = std::fs::metadata(d.path()).unwrap();
        own_window_dir(d.path(), false).unwrap();
        assert_eq!(std::fs::metadata(d.path()).unwrap().uid(), before.uid());
        let me = unsafe { libc::geteuid() };
        let other = if me == 0 { WINDOW_UID } else { me + 1 };
        let given = give_dir_to(d.path(), Some(other));
        if me == 0 {
            given.unwrap();
            assert_eq!(std::fs::metadata(d.path()).unwrap().uid(), other);
        } else {
            assert_eq!(
                given.unwrap_err().kind(),
                std::io::ErrorKind::PermissionDenied
            );
        }
    }

    use super::*;

    /// Order 1911-3gqy, red first. A window runs `--rm` and removes itself
    /// when closed, but nothing watched it exit, so its forwarder, network and
    /// profile dir leaked (11 forwarders and 12 networks live on lenovinha,
    /// zero windows). The forwarder now carries the window label, and a window
    /// exit reaps what the window made, only after the wait has returned.
    #[test]
    fn browser_window_exit_reaps_forwarder_and_network() {
        let handle = ContainerHandle {
            container_name: "tillandsias-browser-acme-0123456789ab".into(),
            network_name: "tillandsias-browser-net-0123456789ab".into(),
            profile_dir: PathBuf::from("/tmp/x"),
            cdp_socket: None,
            notice: None,
        };
        let joined = forwarder_spec(&handle, "acme", "w-0123456789ab", "10.0.42.7", &[])
            .build_run_argv()
            .unwrap()
            .join(" ");
        assert!(
            joined.contains("--label tillandsias.browser-window=w-0123456789ab"),
            "the forwarder must carry its window's label: {joined}"
        );

        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let (done_tx, done_rx) = std::sync::mpsc::channel::<String>();
        let waited = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
        let seen = waited.clone();
        reap_when_window_exits(
            handle.clone(),
            move |name: &str| {
                *seen.lock().unwrap() = name.to_string();
                // the window is still open until the test releases it
                release_rx.recv().unwrap();
            },
            move |h: &ContainerHandle| done_tx.send(h.network_name.clone()).unwrap(),
        );
        assert!(
            done_rx.recv_timeout(Duration::from_millis(200)).is_err(),
            "nothing may be reaped while the window is still running"
        );
        release_tx.send(()).unwrap();
        let reaped = done_rx
            .recv_timeout(Duration::from_secs(5))
            .expect("a window exit must reap what the window made");
        assert_eq!(reaped, handle.network_name);
        assert_eq!(
            *waited.lock().unwrap(),
            handle.container_name,
            "it waits on the WINDOW"
        );
    }

    /// 1776-pr0g: browser.open is never held through a first-use build: the
    /// first call starts ONE build and reports its step, later calls report
    /// the newer step without a second build, and the call after it finished
    /// collects the first-use notice.
    #[test]
    fn first_use_build_progress_reports_the_step_and_spawns_once() {
        use std::cell::Cell;
        let spawned = Cell::new(0);
        let step = Cell::new(3u64);
        let progress = |name: &str| {
            (name == "chromium-core")
                .then(|| (step.get(), 9, "installing system packages".to_string()))
        };
        let no_wait = |_: &str| None;
        let mut slot = None;
        let first = engine_image_ready_or_preparing(
            Engine::Chromium,
            &mut slot,
            |_| false,
            || spawned.set(spawned.get() + 1),
            progress,
            no_wait,
        )
        .expect_err("missing: preparing");
        match &first {
            LaunchError::Preparing { step, notice, .. } => {
                assert_eq!(*step, Some((3, 9)));
                assert!(
                    notice.contains("building chromium-core, step 3/9: installing system packages"),
                    "{notice}"
                );
            }
            other => panic!("{other:?}"),
        }
        step.set(5);
        let second = engine_image_ready_or_preparing(
            Engine::Chromium,
            &mut slot,
            |_| false,
            || spawned.set(spawned.get() + 1),
            progress,
            no_wait,
        )
        .expect_err("still preparing");
        assert!(
            matches!(
                second,
                LaunchError::Preparing {
                    step: Some((5, 9)),
                    ..
                }
            ),
            "{second:?}"
        );
        assert_eq!(spawned.get(), 1, "one build, not one per call");
        slot.as_mut().unwrap().outcome = Some(Ok(Some("Prepared the Chromium engine on first use (95 s); later windows open without this wait.".into())));
        let done = engine_image_ready_or_preparing(
            Engine::Chromium,
            &mut slot,
            |_| true,
            || spawned.set(spawned.get() + 1),
            progress,
            no_wait,
        )
        .expect("collected");
        assert!(done.is_some_and(|n| n.contains("first use")));
        assert!(slot.is_none());
        // NEGATIVE CONTROL: present images open at once, with no build.
        let ready = engine_image_ready_or_preparing(
            Engine::Chromium,
            &mut slot,
            |_| true,
            || spawned.set(spawned.get() + 1),
            progress,
            no_wait,
        )
        .expect("present");
        assert_eq!(ready, None);
        assert_eq!(spawned.get(), 1);
        // A failed build is reported once, then a later call may start again.
        slot = Some(EngineBuild {
            outcome: Some(Err(
                "refused:image-ensure:chromium-core:build-failed-previously".into(),
            )),
            asked: 0,
        });
        let failed = engine_image_ready_or_preparing(
            Engine::Chromium,
            &mut slot,
            |_| false,
            || spawned.set(spawned.get() + 1),
            progress,
            no_wait,
        )
        .expect_err("failed");
        assert!(
            matches!(&failed, LaunchError::Spawn(m) if m.contains("build-failed-previously")),
            "{failed:?}"
        );
        assert!(slot.is_none());
    }

    /// 2755-8jmx, doris 2026-12-10 09:11-09:14Z: a local model called
    /// browser.open again 5.5 s after every "preparing" reply, 20-odd times
    /// through one 162 s build. The same caller at 1/100 of the time scale now
    /// makes at most six calls, and the last one gets the window.
    #[test]
    fn a_caller_that_ignores_the_wait_makes_at_most_six_calls_through_a_build() {
        use std::sync::{Arc, Condvar, Mutex};
        use std::time::Duration;
        let builds: Arc<(Mutex<[Option<EngineBuild>; 2]>, Condvar)> = Arc::default();
        let attempt = |slot: &mut Option<EngineBuild>| {
            let shared = builds.clone();
            engine_image_ready_or_preparing(
                Engine::Chromium,
                slot,
                |_| false,
                move || {
                    std::thread::spawn(move || {
                        std::thread::sleep(Duration::from_millis(1620));
                        shared.0.lock().unwrap()[0].as_mut().unwrap().outcome =
                            Some(Ok(Some("built".into())));
                        shared.1.notify_all();
                    });
                },
                |_| None,
                |_| None,
            )
        };
        let mut waits = Vec::new();
        let opened = loop {
            match attempt_held(&builds.0, &builds.1, 0, ENGINE_HOLD / 100, attempt) {
                Err(LaunchError::Preparing {
                    retry_after_s,
                    notice,
                    ..
                }) => {
                    assert!(notice.contains("step unknown: "), "{notice}");
                    assert!(
                        notice.contains(&format!("wait at least {retry_after_s} s")),
                        "{notice}"
                    );
                    waits.push(retry_after_s);
                }
                other => break other.expect("opened"),
            }
            assert!(
                waits.len() < 6,
                "still preparing after six calls: {waits:?}"
            );
            std::thread::sleep(Duration::from_millis(55));
        };
        assert_eq!(opened.as_deref(), Some("built"));
        assert_eq!(waits[..3], [10, 20, 40], "the wait asked for grows");
        assert!(waits.iter().all(|w| *w <= 60), "{waits:?}");
    }

    /// 1776-brk3, operator ruling 2026-10-17: while a failed build waits for
    /// its automatic retry, an agent is told "busy, try again in N min" with
    /// a matching retry_after, never that anything failed.
    #[test]
    fn a_build_waiting_for_its_automatic_retry_reports_busy_with_a_retry_after() {
        let progress =
            |name: &str| (name == "chromium-core").then(|| (7, 9, "installing fonts".to_string()));
        let busy = |name: &str| (name == "chromium-core").then_some(150);
        let mut slot = Some(EngineBuild::default());
        let waiting = engine_image_ready_or_preparing(
            Engine::Chromium,
            &mut slot,
            |_| false,
            || {},
            progress,
            busy,
        )
        .expect_err("busy");
        match &waiting {
            LaunchError::Preparing {
                notice,
                step,
                retry_after_s,
                ..
            } => {
                assert_eq!(*retry_after_s, 150);
                assert_eq!(*step, None, "the failed attempt's step is not reported");
                assert!(
                    notice.contains("busy") && notice.contains("in 3 min"),
                    "{notice}"
                );
                assert!(!notice.contains("fail"), "{notice}");
            }
            other => panic!("{other:?}"),
        }
        // NEGATIVE CONTROL: no scheduled retry, so the usual step and wait.
        let building = engine_image_ready_or_preparing(
            Engine::Chromium,
            &mut slot,
            |_| false,
            || {},
            progress,
            |_: &str| None,
        )
        .expect_err("building");
        assert!(
            matches!(
                building,
                LaunchError::Preparing {
                    step: Some((7, 9)),
                    retry_after_s: tillandsias_browser_mcp::server::PREPARING_RETRY_AFTER_S,
                    ..
                }
            ),
            "{building:?}"
        );
    }

    /// 1776-ch4m, the operator's live hole: a forge's first browser.open on a
    /// host that never ran --init failed "image missing", because the
    /// Chromium branch of `start` never ensured its image (WebKit's did).
    #[test]
    fn chromium_window_ensures_its_image() {
        use std::cell::RefCell;
        let ensured: RefCell<Vec<String>> = RefCell::new(Vec::new());
        let ensure = |images: &[&str]| {
            ensured
                .borrow_mut()
                .extend(images.iter().map(|s| s.to_string()));
            Ok(())
        };

        // Absent: the seam is asked exactly once, for chromium-framework (its
        // base, chromium-core, comes through the seam's own dependency), and
        // the result names the first-use build.
        let notice = ensure_window_image(Engine::Chromium, |_| false, ensure).expect("ensured");
        assert_eq!(*ensured.borrow(), vec!["chromium-framework".to_string()]);
        assert!(
            notice
                .as_deref()
                .is_some_and(|n| n.contains("Chromium engine on first use")),
            "{notice:?}"
        );

        // NEGATIVE CONTROL: present, so no ensure and no notice.
        ensured.borrow_mut().clear();
        let ensure = |images: &[&str]| {
            ensured
                .borrow_mut()
                .extend(images.iter().map(|s| s.to_string()));
            Ok(())
        };
        let notice = ensure_window_image(Engine::Chromium, |_| true, ensure).expect("present");
        assert!(ensured.borrow().is_empty(), "{:?}", ensured.borrow());
        assert_eq!(notice, None);

        // A failed build names the engine and the cause.
        let err = ensure_window_image(Engine::Chromium, |_| false, |_| Err("no space".into()))
            .expect_err("a failed build refuses");
        assert!(
            matches!(&err, LaunchError::Spawn(m) if m.contains("Chromium image is not available: no space")),
            "{err:?}"
        );

        // Source arm: `start` asks for the Chromium image BEFORE it creates the
        // window network, so a missing image leaves nothing to undo.
        let source = include_str!("browser_open.rs");
        let source = source.split("#[cfg(test)]\nmod tests").next().unwrap();
        let start_at = source
            .find("fn start(&self, request: &ContainerLaunchRequest<'_>)")
            .expect("start");
        let start = &source[start_at..];
        let start = &start[..start.find("\n    }\n").expect("end of start")];
        let ensure_at = start
            .find("self.ensure_engine_image(Engine::Chromium)")
            .expect("the Chromium branch of start ensures its image (1776-ch4m)");
        let network_at = start
            .find("\"network\",\n                    \"create\"")
            .expect("start creates the window network");
        assert!(
            ensure_at < network_at,
            "the Chromium image is ensured before the window network is created"
        );
    }

    // The argv tests need an existing socket path, not the caller's compositor.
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

    /// A fixed EC certificate; the expected pin was computed with
    /// `openssl x509 -pubkey -noout | openssl pkey -pubin -outform der |
    /// openssl dgst -sha256 -binary | base64`.
    const FIXTURE_PEM: &str = include_str!("../tests/fixtures/browser-open-ca.crt");
    const FIXTURE_SPKI: &str = include_str!("../tests/fixtures/browser-open-ca.spki");

    #[test]
    fn spki_pin_matches_openssl() {
        assert_eq!(
            spki_sha256_base64(FIXTURE_PEM).unwrap(),
            FIXTURE_SPKI.trim()
        );
    }

    #[test]
    fn spki_pin_refuses_a_non_certificate() {
        assert!(spki_sha256_base64("not a certificate").is_err());
    }

    #[test]
    fn resolver_rules_send_only_the_project_to_the_router() {
        let rules = host_resolver_rules("acme");
        assert_eq!(rules, "MAP *.acme.localhost router:8443, MAP * ~NOTFOUND");
        assert!(!rules.contains("8080"), "no plaintext mapping (1651-5t7n)");
    }

    /// Order 1651-5t7n: the forwarder answers as `router` on the window's
    /// network, dials the router by IP on the router's network, publishes
    /// nothing, and runs the shipped script.
    #[test]
    fn forwarder_spec_bridges_only_the_window_network_to_the_router() {
        let handle = ContainerHandle {
            container_name: "tillandsias-browser-acme-0123456789ab".into(),
            network_name: "tillandsias-browser-net-0123456789ab".into(),
            profile_dir: PathBuf::from("/tmp/x"),
            cdp_socket: None,
            notice: None,
        };
        let argv = forwarder_spec(&handle, "acme", "w-0123456789ab", "10.0.42.7", &[])
            .build_run_argv()
            .unwrap();
        let joined = argv.join(" ");
        assert!(
            joined.contains("--name tillandsias-browser-fwd-0123456789ab"),
            "{joined}"
        );
        assert!(
            joined.contains("--network tillandsias-browser-net-0123456789ab:alias=router"),
            "{joined}"
        );
        assert_eq!(
            argv.iter().filter(|a| *a == "--network").count(),
            1,
            "only the window network at run time: {joined}"
        );
        assert!(joined.contains("TILLANDSIAS_FWD_PROJECT=acme"));
        assert!(
            !joined.contains("--sysctl"),
            "the forwarder keeps its own network as it is: {joined}"
        );
        assert!(joined.contains("TILLANDSIAS_FWD_UPSTREAM_HOST=10.0.42.7"));
        assert!(
            joined.contains("--cap-drop=ALL") || joined.contains("--cap-drop ALL"),
            "{joined}"
        );
        assert!(
            !argv.iter().any(|a| a == "-p"),
            "nothing published: {joined}"
        );
        assert!(argv.iter().any(|a| a == FORWARDER_JS));
    }

    #[test]
    fn window_spec_joins_only_its_network_and_pins_the_ca() {
        let (_runtime, display) = display_fixture();
        let handle = ContainerHandle {
            container_name: "tillandsias-browser-acme-0123456789ab".into(),
            network_name: "tillandsias-browser-net-0123456789ab".into(),
            profile_dir: PathBuf::from("/run/user/1000/tillandsias/browser/win-1"),
            cdp_socket: Some(PathBuf::from(
                "/run/user/1000/tillandsias/browser/win-1.cdp/cdp.sock",
            )),
            notice: None,
        };
        let argv = browser_window_spec(
            "acme",
            &handle,
            Path::new("/tmp/ca"),
            crate::BrowserSurface::Window(&display),
            "PIN=",
            (428, 926),
            Path::new("/run/user/1000/tillandsias/browser/win-1.cdp"),
            false,
        )
        .unwrap()
        .build_run_argv()
        .unwrap();
        let joined = argv.join(" ");
        let networks: Vec<_> = argv
            .windows(2)
            .filter(|w| w[0] == "--network")
            .map(|w| w[1].as_str())
            .collect();
        assert_eq!(networks, vec!["tillandsias-browser-net-0123456789ab"]);
        assert!(
            !argv.iter().any(|a| a == "-p" || a.starts_with("--publish")),
            "no host listener: {joined}"
        );
        assert!(
            !joined.contains("--remote-debugging-port")
                && !joined.contains("--remote-debugging-address"),
            "no DevTools port: {joined}"
        );
        // Order 1655-urz9: CDP is the pipe, relayed to a Unix socket in the
        // window's own directory; the window opens at the device's CSS size
        // on about:blank, and the tray navigates after emulating.
        let entry = argv
            .windows(2)
            .find(|w| w[0] == "--entrypoint")
            .map(|w| w[1].clone())
            .expect("an entrypoint");
        let entry: Vec<String> = serde_json::from_str(&entry).unwrap();
        assert_eq!(entry[0], "node");
        assert_eq!(entry[1], "-e");
        assert_eq!(entry[2], CDP_RELAY_JS);
        assert!(CDP_RELAY_JS.contains("'--remote-debugging-pipe'"));
        assert!(!CDP_RELAY_JS.contains("remote-debugging-port"));
        assert_eq!(CDP_RELAY_JS.matches(".listen(").count(), 1, "one listener");
        assert!(
            CDP_RELAY_JS.contains("server.listen(SOCKET,"),
            "the relay serves the Unix socket path only"
        );
        assert!(
            joined.contains("/run/user/1000/tillandsias/browser/win-1.cdp:/run/tillandsias-cdp"),
            "{joined}"
        );
        assert!(joined.contains("TILLANDSIAS_CDP_SOCKET=/run/tillandsias-cdp/cdp.sock"));
        assert!(joined.contains("--window-size=428,926"), "{joined}");
        assert!(
            argv.contains(&"--sysctl=net.ipv6.conf.all.disable_ipv6=1".to_string()),
            "no IPv6 DAD to abort the first navigation (1725-cgh2): {joined}"
        );
        assert!(
            joined.contains(
                "--host-resolver-rules=MAP *.acme.localhost router:8443, MAP * ~NOTFOUND"
            ),
            "{joined}"
        );
        assert!(
            joined.contains("--ignore-certificate-errors-spki-list=PIN="),
            "{joined}"
        );
        assert!(joined.contains("--app=about:blank"), "{joined}");
        assert!(
            joined.contains("--ozone-platform=wayland"),
            "still Wayland-only"
        );
        assert!(
            !joined.contains("--network host") && !joined.contains("--network=host"),
            "{joined}"
        );
    }

    /// Order 1712-3fsw: a headless window is the same confined container
    /// (its own network, the pin, the CDP pipe relay, nothing published, no
    /// DevTools port) with NOTHING of the host's display stack: no Wayland
    /// socket or runtime dir, no compositor env, no GPU device, and Chromium
    /// told --headless=new instead of --ozone-platform=wayland.
    #[test]
    fn headless_window_spec_is_the_same_confinement_with_no_display() {
        let handle = ContainerHandle {
            container_name: "tillandsias-browser-acme-0123456789ab".into(),
            network_name: "tillandsias-browser-net-0123456789ab".into(),
            profile_dir: PathBuf::from("/run/user/1000/tillandsias/browser/win-1"),
            cdp_socket: Some(PathBuf::from(
                "/run/user/1000/tillandsias/browser/win-1.cdp/cdp.sock",
            )),
            notice: None,
        };
        let argv = browser_window_spec(
            "acme",
            &handle,
            Path::new("/tmp/ca"),
            crate::BrowserSurface::Headless,
            "PIN=",
            (428, 926),
            Path::new("/run/user/1000/tillandsias/browser/win-1.cdp"),
            false,
        )
        .expect("a headless window needs no display context")
        .build_run_argv()
        .unwrap();
        let joined = argv.join(" ");

        // The display half: absent.
        assert!(argv.iter().any(|a| a == "--headless=new"), "{joined}");
        for absent in [
            "--ozone-platform",
            "WAYLAND_DISPLAY",
            "XDG_RUNTIME_DIR",
            "wayland-",
            "/dev/dri",
            "--device",
        ] {
            assert!(
                !joined.contains(absent),
                "headless carries {absent}: {joined}"
            );
        }

        // The confinement half: identical to the visible window's.
        let networks: Vec<_> = argv
            .windows(2)
            .filter(|w| w[0] == "--network")
            .map(|w| w[1].as_str())
            .collect();
        assert_eq!(networks, vec!["tillandsias-browser-net-0123456789ab"]);
        assert!(
            !argv.iter().any(|a| a == "-p" || a.starts_with("--publish")),
            "no host listener: {joined}"
        );
        assert!(
            !joined.contains("--remote-debugging-port")
                && !joined.contains("--remote-debugging-address"),
            "no DevTools port: {joined}"
        );
        let entry = argv
            .windows(2)
            .find(|w| w[0] == "--entrypoint")
            .map(|w| w[1].clone())
            .expect("an entrypoint");
        let entry: Vec<String> = serde_json::from_str(&entry).unwrap();
        assert_eq!(entry[2], CDP_RELAY_JS, "the same CDP pipe relay");
        assert!(joined.contains("TILLANDSIAS_CDP_SOCKET=/run/tillandsias-cdp/cdp.sock"));
        assert!(joined.contains("--window-size=428,926"), "{joined}");
        assert!(
            argv.contains(&"--sysctl=net.ipv6.conf.all.disable_ipv6=1".to_string()),
            "no IPv6 DAD to abort the first navigation (1725-cgh2): {joined}"
        );
        assert!(
            joined.contains(
                "--host-resolver-rules=MAP *.acme.localhost router:8443, MAP * ~NOTFOUND"
            ),
            "{joined}"
        );
        assert!(
            joined.contains("--ignore-certificate-errors-spki-list=PIN="),
            "{joined}"
        );
        assert!(
            joined.contains("--read-only") || joined.contains("--read-only=true"),
            "{joined}"
        );
        assert!(
            !joined.contains("--network host") && !joined.contains("--network=host"),
            "{joined}"
        );
    }

    /// Order 1656-tjv4: the WebKit window's argv. Exactly the project's two
    /// names to the forwarder, the enclave CA as the read-only system bundle,
    /// only the Wayland socket, only its own network, nothing published, no
    /// DevTools, and the loopback relay to the forwarder on the preview port.
    #[test]
    fn webkit_window_spec_is_confined_like_the_chromium_window() {
        let (runtime, display) = display_fixture();
        let handle = ContainerHandle {
            container_name: "tillandsias-browser-acme-0123456789ab".into(),
            network_name: "tillandsias-browser-net-0123456789ab".into(),
            profile_dir: PathBuf::from("/run/user/1000/tillandsias/browser/win-1"),
            cdp_socket: None,
            notice: None,
        };
        let ip: std::net::IpAddr = "10.89.1.2".parse().unwrap();
        let argv = webkit_window_spec(
            "acme",
            &handle,
            Path::new("/tmp/preview-ca/preview-ca.crt"),
            &display,
            &WebKitTarget {
                url: "https://www.acme.localhost:18443/",
                preview_port: 18443,
                forwarder_ip: ip,
                playwright_context: &serde_json::json!({ "viewport": { "width": 393, "height": 852 } }),
            },
        )
        .unwrap()
        .build_run_argv()
        .unwrap();
        let joined = argv.join(" ");
        let hosts: Vec<&String> = argv
            .iter()
            .filter(|a| a.starts_with("--add-host"))
            .collect();
        assert_eq!(
            hosts,
            [
                "--add-host=www.acme.localhost:10.89.1.2",
                // 1725-wkfl: every dev service the router serves, from its list.
                "--add-host=flutter.acme.localhost:10.89.1.2",
                "--add-host=comfyui.acme.localhost:10.89.1.2",
                // 2067-uc3k: the web-studio window.
                "--add-host=studio.acme.localhost:10.89.1.2"
            ]
        );
        assert!(
            joined.contains("TILLANDSIAS_WEBKIT_RELAY=10.89.1.2:18443"),
            "{joined}"
        );
        assert!(
            argv.contains(&"--sysctl=net.ipv6.conf.all.disable_ipv6=1".to_string()),
            "{joined}"
        );
        assert!(
            joined.contains("preview-ca.crt,target=/etc/ssl/certs/ca-certificates.crt")
                && joined.contains("readonly"),
            "the preview CA is the read-only system bundle: {joined}"
        );
        assert!(
            joined.contains(&format!(
                "{}:/run/user/browser/wayland-0",
                runtime.path().join("wayland-0").display()
            )),
            "{joined}"
        );
        assert!(
            !joined.contains(&format!("{}:", runtime.path().display())),
            "never the whole runtime dir: {joined}"
        );
        let networks: Vec<_> = argv
            .windows(2)
            .filter(|w| w[0] == "--network")
            .map(|w| w[1].as_str())
            .collect();
        assert_eq!(networks, ["tillandsias-browser-net-0123456789ab"]);
        assert!(
            !argv.iter().any(|a| a == "-p" || a.starts_with("--publish")),
            "{joined}"
        );
        assert!(!joined.contains("remote-debugging") && !joined.contains("ignoreHTTPSErrors"));
        assert!(joined.contains("tillandsias-webkit:v"), "{joined}");
        assert!(joined.contains("--security-opt=label=disable"), "{joined}");
        assert!(
            joined.contains("--cap-drop=ALL") || joined.contains("--cap-drop ALL"),
            "{joined}"
        );
    }

    /// The tray launcher with the preview port pinned: the live harness runs
    /// with the operator's real XDG_RUNTIME_DIR (netavark needs it), whose
    /// router dir is not ours to write a `preview-tls-port` into. Reading
    /// that file is `local_web_preview::tls_port`, unchanged.
    struct PinnedPreviewPort {
        inner: TrayBrowserContainers,
        port: u16,
    }

    impl BrowserContainers for PinnedPreviewPort {
        fn preview_tls_port(&self) -> Option<u16> {
            Some(self.port)
        }
        fn start(
            &self,
            request: &ContainerLaunchRequest<'_>,
        ) -> Result<ContainerHandle, LaunchError> {
            self.inner.start(request)
        }
        fn stop(&self, handle: &ContainerHandle) {
            self.inner.stop(handle)
        }
    }

    fn live_podman(args: &[&str]) -> String {
        podman(args, Duration::from_secs(60)).unwrap_or_else(|e| format!("ERR {e}"))
    }

    /// Chromium processes in THIS process's mount namespace, i.e. on the
    /// host rather than in a container.
    fn host_chrome_pids() -> (Vec<u32>, usize) {
        let own = std::fs::read_link("/proc/self/ns/mnt").ok();
        let (mut host, mut contained) = (Vec::new(), 0);
        for entry in std::fs::read_dir("/proc").into_iter().flatten().flatten() {
            let Ok(pid) = entry.file_name().to_string_lossy().parse::<u32>() else {
                continue;
            };
            let comm = std::fs::read_to_string(entry.path().join("comm")).unwrap_or_default();
            if !matches!(
                comm.trim(),
                "chrome" | "chromium" | "chromium-browse" | "headless_shell"
            ) {
                continue;
            }
            if std::fs::read_link(entry.path().join("ns/mnt")).ok() == own {
                host.push(pid);
            } else {
                contained += 1;
            }
        }
        (host, contained)
    }

    async fn call(
        server: &tillandsias_browser_mcp::BrowserMcpServer,
        name: &str,
        arguments: serde_json::Value,
    ) -> serde_json::Value {
        match server
            .handle_request(tillandsias_browser_mcp::framing::RpcRequest {
                id: Some(1),
                method: "tools/call".into(),
                params: serde_json::json!({ "name": name, "arguments": arguments }),
            })
            .await
        {
            tillandsias_browser_mcp::framing::RpcResponse::Success { result, .. } => result,
            other => serde_json::json!({ "frame": format!("{other:?}") }),
        }
    }

    /// Host TCP listeners (`ss -ltnH`, local address column), sorted.
    fn host_tcp_listeners() -> Vec<String> {
        let out = std::process::Command::new("ss")
            .args(["-ltnH"])
            .output()
            .expect("ss");
        let mut rows: Vec<String> = String::from_utf8_lossy(&out.stdout)
            .lines()
            .filter_map(|l| l.split_whitespace().nth(3).map(str::to_string))
            .collect();
        rows.sort();
        rows.dedup();
        rows
    }

    /// The last `[innerWidth, devicePixelRatio, maxTouchPoints]` the demo
    /// page reported (the harness's stand-in dev server logs one
    /// `GET /report?m=<json>&ua=<ua>` per change), with its UA.
    fn last_page_report(upstream: &str) -> Option<(Vec<f64>, String)> {
        fn unescape(s: &str) -> String {
            let b = s.as_bytes();
            let mut out = Vec::new();
            let mut i = 0;
            while i < b.len() {
                if b[i] == b'%'
                    && i + 2 < b.len()
                    && let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16)
                {
                    out.push(v);
                    i += 3;
                    continue;
                }
                out.push(if b[i] == b'+' { b' ' } else { b[i] });
                i += 1;
            }
            String::from_utf8_lossy(&out).into_owned()
        }
        let logs = live_podman(&["logs", upstream]);
        let line = logs
            .lines()
            .rev()
            .find(|l| l.starts_with("GET /report?m="))?;
        let query = line.strip_prefix("GET /report?")?.split(' ').next()?;
        let mut m = None;
        let mut ua = String::new();
        for pair in query.split('&') {
            match pair.split_once('=') {
                Some(("m", v)) => m = serde_json::from_str::<Vec<f64>>(&unescape(v)).ok(),
                Some(("ua", v)) => ua = unescape(v),
                _ => {}
            }
        }
        Some((m?, ua))
    }

    /// Wait until the page reports `want(width, dpr, touch_points)`.
    fn await_page_report(
        upstream: &str,
        label: &str,
        want: impl Fn(f64, f64, f64) -> bool,
    ) -> (Vec<f64>, String) {
        let deadline = std::time::Instant::now() + Duration::from_secs(20);
        let mut last = None;
        while std::time::Instant::now() < deadline {
            last = last_page_report(upstream);
            if let Some((m, _)) = &last
                && m.len() == 3
                && want(m[0], m[1], m[2])
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        println!("page-report {label} {last:?}");
        last.unwrap_or_default()
    }

    /// Order 1655-urz9 live proof. Run by the same private-store harness as
    /// the 1649-xqet test. What the window emulates is measured by the PAGE:
    /// the stand-in dev server's page reports `[innerWidth, devicePixelRatio,
    /// navigator.maxTouchPoints]` back to the dev server, never through CDP.
    #[test]
    #[ignore = "live: run by the 1649-xqet harness on a private podman store"]
    fn live_browser_open_emulates_the_requested_device() {
        let port: u16 = std::env::var("TILLANDSIAS_BROWSER_E2E_PREVIEW_PORT")
            .expect("harness only")
            .parse()
            .unwrap();
        let demo_upstream =
            std::env::var("TILLANDSIAS_BROWSER_E2E_DEMO_UPSTREAM").expect("harness only");
        let store = live_podman(&["info", "--format", "{{.Store.GraphRoot}}"]);
        let home = std::env::var("HOME").unwrap_or_default();
        assert!(
            store.contains("/target/work/") && home.contains("/target/work/"),
            "refusing: store {store:?} / HOME {home:?} are not the harness's private ones"
        );
        let listeners_before = host_tcp_listeners();
        println!("host-tcp-listeners-before {listeners_before:?}");

        let server = tillandsias_browser_mcp::BrowserMcpServer::with_project_label(
            tillandsias_browser_mcp::McpServerConfig::default(),
            "demo",
            Some(std::sync::Arc::new(PinnedPreviewPort {
                inner: TrayBrowserContainers::new(true),
                port,
            })),
        );
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let url = format!("https://www.demo.localhost:{port}/");
        let opened = rt.block_on(call(
            &server,
            "browser.open",
            serde_json::json!({ "url": url, "device": "iphone 12 pro max", "engine": "chromium" }),
        ));
        println!("browser.open {url} device=iphone 12 pro max -> {opened}");
        let window = opened["window_id"].as_str().expect("opened").to_string();

        let (m, ua) = await_page_report(&demo_upstream, "iphone-12-pro-max", |w, d, t| {
            w == 428.0 && d == 3.0 && t > 0.0
        });
        let iphone_ok = m.len() == 3 && m[0] == 428.0 && m[1] == 3.0 && m[2] > 0.0;

        let listeners_open = host_tcp_listeners();
        let new_listeners: Vec<&String> = listeners_open
            .iter()
            .filter(|l| !listeners_before.contains(l))
            .collect();
        println!("host-tcp-listeners-new-while-open {new_listeners:?}");

        let s24 = tillandsias_core::devices::resolve("galaxy s24").expect("in the catalogue");
        let want = (
            f64::from(s24.viewport.w),
            s24.dpr,
            f64::from(s24.device.max_touch_points),
        );
        println!("galaxy-s24-catalogue {want:?} {}", s24.id);
        let switched = rt.block_on(call(
            &server,
            "browser.set_device",
            serde_json::json!({ "window_id": window, "device": "galaxy s24" }),
        ));
        println!("browser.set_device galaxy s24 -> {switched}");
        let (m2, ua2) =
            await_page_report(&demo_upstream, "galaxy-s24", |w, d, t| (w, d, t) == want);

        // The CDP socket's directory is the window's own, tray-only (0700),
        // and the window container itself listens on no TCP port: CDP is
        // the pipe.
        let dir = cdp_dir(&window);
        let mode = std::fs::metadata(&dir).map(|m| {
            use std::os::unix::fs::PermissionsExt;
            m.permissions().mode() & 0o777
        });
        println!(
            "cdp-dir {} mode {:?}",
            dir.display(),
            mode.as_ref().map(|m| format!("{m:o}"))
        );
        let name = format!("tillandsias-browser-demo-{}", window_suffix(&window));
        let tcp = live_podman(&["exec", &name, "cat", "/proc/net/tcp", "/proc/net/tcp6"]);
        let window_listeners: Vec<&str> = tcp
            .lines()
            .filter(|l| l.split_whitespace().nth(3) == Some("0A"))
            .filter_map(|l| l.split_whitespace().nth(1))
            .collect();
        println!("window-tcp-listeners {window_listeners:?}");

        let closed = rt.block_on(call(
            &server,
            "browser.close",
            serde_json::json!({ "window_id": window }),
        ));
        println!("browser.close -> {closed}");
        let dir_gone = !dir.exists();
        println!("cdp-dir-removed-on-close {dir_gone}");

        // Criterion 2 as written: a fresh window opened AS the Galaxy S24.
        let opened2 = rt.block_on(call(
            &server,
            "browser.open",
            serde_json::json!({ "url": url, "device": "galaxy s24" }),
        ));
        println!("browser.open {url} device=galaxy s24 -> {opened2}");
        let window2 = opened2["window_id"].as_str().expect("opened").to_string();
        let (m3, ua3) = await_page_report(&demo_upstream, "galaxy-s24-fresh", |w, d, t| {
            (w, d, t) == want
        });
        let closed2 = rt.block_on(call(
            &server,
            "browser.close",
            serde_json::json!({ "window_id": window2 }),
        ));
        println!("browser.close -> {closed2}");

        assert_eq!(mode.ok(), Some(0o700), "{}", dir.display());
        assert!(dir_gone, "the CDP dir outlived its window");
        assert!(
            window_listeners.is_empty(),
            "the window listens on {window_listeners:?}"
        );
        assert_eq!(
            (m3.first().copied(), m3.get(1).copied(), m3.get(2).copied()),
            (Some(want.0), Some(want.1), Some(want.2)),
            "galaxy s24 opened fresh (ua {ua3})"
        );
        assert!(
            iphone_ok,
            "iphone 12 pro max: the page saw {m:?} (ua {ua}), want [428, 3, >0]"
        );
        assert!(
            ua.contains("iPhone"),
            "the page's UA is not the device's: {ua}"
        );
        assert_eq!(
            (m2.first().copied(), m2.get(1).copied(), m2.get(2).copied()),
            (Some(want.0), Some(want.1), Some(want.2)),
            "galaxy s24 after set_device (ua {ua2})"
        );
        assert!(ua2.contains("Android"), "{ua2}");
        assert!(
            new_listeners.is_empty(),
            "the host gained TCP listeners while the window was open: {new_listeners:?}"
        );
    }

    /// LISTEN sockets in a container: (proc file, local address) pairs.
    fn container_listeners(name: &str) -> Vec<String> {
        let mut out = Vec::new();
        for file in ["/proc/net/tcp", "/proc/net/tcp6"] {
            for line in live_podman(&["exec", name, "cat", file]).lines().skip(1) {
                let cols: Vec<&str> = line.split_whitespace().collect();
                if cols.get(3) == Some(&"0A") {
                    out.push(format!("{file}:{}", cols[1]));
                }
            }
        }
        out.sort();
        out
    }

    /// Order 1656-tjv4 live proof, through the tray's own path, on the same
    /// private-store harness. `iphone 15` opens the WebKit engine window (its
    /// image built on first use by ensure_versioned_images).
    #[test]
    #[ignore = "live: run by the 1649-xqet harness on a private podman store"]
    fn live_webkit_window_for_an_apple_preset() {
        let port: u16 = std::env::var("TILLANDSIAS_BROWSER_E2E_PREVIEW_PORT")
            .expect("harness only")
            .parse()
            .unwrap();
        let demo_upstream =
            std::env::var("TILLANDSIAS_BROWSER_E2E_DEMO_UPSTREAM").expect("harness only");
        let other_upstream =
            std::env::var("TILLANDSIAS_BROWSER_E2E_OTHER_UPSTREAM").expect("harness only");
        let pem_env = |var: &str| {
            std::fs::read_to_string(std::env::var(var).expect("harness only"))
                .unwrap()
                .replace('\n', "\\n")
        };
        let store = live_podman(&["info", "--format", "{{.Store.GraphRoot}}"]);
        let home = std::env::var("HOME").unwrap_or_default();
        assert!(
            store.contains("/target/work/") && home.contains("/target/work/"),
            "refusing: store {store:?} / HOME {home:?} are not the harness's private ones"
        );
        let listeners_before = host_tcp_listeners();

        let server = tillandsias_browser_mcp::BrowserMcpServer::with_project_label(
            tillandsias_browser_mcp::McpServerConfig::default(),
            "demo",
            Some(std::sync::Arc::new(PinnedPreviewPort {
                inner: TrayBrowserContainers::new(true),
                port,
            })),
        );
        // Multi-thread, as the tray's lane connection is: the on-demand image
        // ensure uses block_in_place (see tray::serve_mcp_connection).
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        let url = format!("https://www.demo.localhost:{port}/");
        let opened = rt.block_on(call(
            &server,
            "browser.open",
            serde_json::json!({ "url": url, "device": "iphone 15" }),
        ));
        println!("browser.open {url} device=iphone 15 -> {opened}");
        let window = opened["window_id"].as_str().expect("opened").to_string();
        let suffix = window_suffix(&window);
        let name = format!("tillandsias-browser-demo-{suffix}");
        let forwarder = format!("tillandsias-browser-fwd-{suffix}");
        let image = live_podman(&["inspect", "--format", "{{.ImageName}}", &name]);
        println!("webkit-window-image {image}");

        let (m, ua) = await_page_report(&demo_upstream, "iphone-15-webkit", |w, d, _| {
            w == 393.0 && d == 3.0
        });
        let listeners_open = host_tcp_listeners();
        let new_host: Vec<&String> = listeners_open
            .iter()
            .filter(|l| !listeners_before.contains(l))
            .collect();
        println!("host-tcp-listeners-new-while-open {new_host:?}");
        let inside = container_listeners(&name);
        println!("webkit-window-listeners {inside:?}");
        let port_hex = format!("{port:04X}");
        let relay_v4 = format!("/proc/net/tcp:0100007F:{port_hex}");
        let relay_v6 = format!("/proc/net/tcp6:00000000000000000000000001000000:{port_hex}");

        let probe = crate::podman_command()
            .args([
                "exec",
                "-i",
                "-e",
                &format!("PROBE_PREVIEW_PORT={port}"),
                "-e",
                "PLAYWRIGHT_BROWSERS_PATH=/ms-playwright",
                "-e",
                "HOME=/tmp",
                "-e",
                &format!(
                    "PROBE_ENCLAVE_LEAF={}",
                    pem_env("TILLANDSIAS_BROWSER_E2E_ENCLAVE_LEAF")
                ),
                "-e",
                &format!(
                    "PROBE_ENCLAVE_KEY={}",
                    pem_env("TILLANDSIAS_BROWSER_E2E_ENCLAVE_KEY")
                ),
                "-e",
                &format!(
                    "PROBE_FOREIGN_LEAF={}",
                    pem_env("TILLANDSIAS_BROWSER_E2E_FOREIGN_LEAF")
                ),
                "-e",
                &format!(
                    "PROBE_FOREIGN_KEY={}",
                    pem_env("TILLANDSIAS_BROWSER_E2E_FOREIGN_KEY")
                ),
                &name,
                "timeout",
                "120",
                "node",
                "-",
            ])
            .output_bounded_with_stdin(
                include_bytes!("../tests/fixtures/webkit-window-probe.js"),
                Duration::from_secs(150),
            )
            .unwrap();
        let probe = String::from_utf8_lossy(&probe.stdout).to_string();
        for line in probe.lines() {
            println!("probe {line}");
        }
        let verdict = |label: &str| {
            probe
                .lines()
                .find_map(|l| l.strip_prefix(&format!("{label} ")))
                .unwrap_or("MISSING")
                .to_string()
        };
        let fwd_log = live_podman(&["logs", &forwarder]);
        println!("forwarder-log {}", fwd_log.replace('\n', " | "));
        let other_hits = live_podman(&["logs", &other_upstream]);

        let closed = rt.block_on(call(
            &server,
            "browser.close",
            serde_json::json!({ "window_id": window }),
        ));
        println!("browser.close -> {closed}");
        let left = live_podman(&[
            "ps",
            "-a",
            "--filter",
            "name=^tillandsias-browser-",
            "--format",
            "{{.Names}}",
        ]);
        println!("after-close containers={left:?}");

        // 1. The engine and its label.
        assert_eq!(opened["engine"], "WebKit (approximates Safari)", "{opened}");
        // The private store starts without the image: the first open says
        // it prepared the engine, rather than a silent ~90 s wait.
        assert!(
            opened["notice"]
                .as_str()
                .is_some_and(|n| n.contains("first use")),
            "{opened}"
        );
        assert!(image.contains("tillandsias-webkit:v"), "{image}");
        // 1. The page itself: the device's viewport and dpr, a WebKit UA.
        assert_eq!(
            (m.first().copied(), m.get(1).copied()),
            (Some(393.0), Some(3.0)),
            "{m:?}"
        );
        assert!(
            ua.contains("AppleWebKit") && !ua.contains("Chrome/"),
            "{ua}"
        );
        // The relay is the window's only listener: loopback, preview port.
        assert!(inside.contains(&relay_v4), "{inside:?}");
        assert!(
            inside.iter().all(|l| *l == relay_v4 || *l == relay_v6),
            "a listener other than the loopback relay: {inside:?}"
        );
        assert!(
            new_host.is_empty(),
            "the host gained TCP listeners: {new_host:?}"
        );
        // 3. Network: own project yes; another project, an outside name and a
        // raw IP no; another project's SNI is the forwarder's refusal.
        assert!(
            verdict("webkit-own-project").contains("PREVIEW-DEMO"),
            "{probe}"
        );
        for refused in [
            "webkit-other-project",
            "webkit-external-name",
            "webkit-raw-ip",
        ] {
            assert!(verdict(refused).starts_with("FAILED"), "{refused}: {probe}");
        }
        assert!(
            fwd_log.contains("refused sni=\"www.other.localhost\""),
            "{fwd_log}"
        );
        assert!(
            !other_hits.lines().any(|l| l.starts_with("GET ")),
            "{other_hits}"
        );
        assert!(verdict("raw-host-other-project").contains("421"), "{probe}");
        // Trust: the enclave CA only, never a foreign one.
        assert!(
            verdict("webkit-enclave-ca-cert").contains("LOCAL-OK"),
            "{probe}"
        );
        assert!(
            verdict("webkit-foreign-ca-cert").contains("Unacceptable TLS certificate"),
            "{probe}"
        );
        assert!(left.is_empty(), "{left}");
    }

    /// Order 1656-iktu live proof. Same private-store harness. Two lanes of
    /// project `demo`, each its own server as the tray builds one per lane
    /// connection; lane A opens a dev-mode window.
    #[test]
    #[ignore = "live: run by the 1649-xqet harness on a private podman store"]
    fn live_dev_mode_gives_only_the_owning_lane_full_cdp() {
        let port: u16 = std::env::var("TILLANDSIAS_BROWSER_E2E_PREVIEW_PORT")
            .expect("harness only")
            .parse()
            .unwrap();
        let other_upstream =
            std::env::var("TILLANDSIAS_BROWSER_E2E_OTHER_UPSTREAM").expect("harness only");
        let store = live_podman(&["info", "--format", "{{.Store.GraphRoot}}"]);
        let home = std::env::var("HOME").unwrap_or_default();
        assert!(
            store.contains("/target/work/") && home.contains("/target/work/"),
            "refusing: store {store:?} / HOME {home:?} are not the harness's private ones"
        );
        let listeners_before = host_tcp_listeners();
        println!("host-tcp-listeners-before {listeners_before:?}");

        let lane = |instance: &str| {
            tillandsias_browser_mcp::BrowserMcpServer::with_project_label(
                tillandsias_browser_mcp::McpServerConfig::default(),
                "demo",
                Some(std::sync::Arc::new(PinnedPreviewPort {
                    inner: TrayBrowserContainers::new(true),
                    port,
                })),
            )
            .with_lane(instance)
        };
        let lane_a = lane("lane-a");
        let lane_b = lane("lane-b");
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let url = format!("https://www.demo.localhost:{port}/");
        let opened = rt.block_on(call(
            &lane_a,
            "browser.open",
            serde_json::json!({ "url": url, "dev": true }),
        ));
        println!("lane-a browser.open {url} dev=true -> {opened}");
        let window = opened["window_id"].as_str().expect("opened").to_string();
        let cdp = |server: &tillandsias_browser_mcp::BrowserMcpServer,
                   method: &str,
                   params: serde_json::Value| {
            rt.block_on(call(
                server,
                "browser.cdp",
                serde_json::json!({ "window_id": window, "method": method, "params": params }),
            ))
        };
        let text =
            |v: &serde_json::Value| v["content"][0]["text"].as_str().unwrap_or("").to_string();

        // Criterion 1: the owning lane's raw CDP.
        let two = cdp(
            &lane_a,
            "Runtime.evaluate",
            serde_json::json!({ "expression": "1+1" }),
        );
        println!("lane-a browser.cdp Runtime.evaluate 1+1 -> {two}");
        let shot_a = rt.block_on(call(
            &lane_a,
            "browser.screenshot",
            serde_json::json!({ "window_id": window }),
        ));
        let shot_a_len = shot_a["data"].as_str().map_or(0, str::len);
        println!("lane-a browser.screenshot -> {shot_a_len} base64 bytes");

        // Criterion 2: another lane, same window_id.
        let b_cdp = cdp(
            &lane_b,
            "Runtime.evaluate",
            serde_json::json!({ "expression": "1+1" }),
        );
        let b_shot = rt.block_on(call(
            &lane_b,
            "browser.screenshot",
            serde_json::json!({ "window_id": window }),
        ));
        println!("lane-b browser.cdp -> {b_cdp}");
        println!("lane-b browser.screenshot -> {b_shot}");

        // Criterion 3: no host listener; no process with a DevTools port.
        let listeners_open = host_tcp_listeners();
        let new_listeners: Vec<&String> = listeners_open
            .iter()
            .filter(|l| !listeners_before.contains(l))
            .collect();
        println!("host-tcp-listeners-new-while-open {new_listeners:?}");
        let name = format!("tillandsias-browser-demo-{}", window_suffix(&window));
        let cmdlines = live_podman(&[
            "exec",
            &name,
            "sh",
            "-c",
            "for f in /proc/[0-9]*/cmdline; do tr '\\000' ' ' < \"$f\"; echo; done",
        ]);
        let port_procs = cmdlines
            .lines()
            .filter(|l| l.contains("--remote-debugging-port"))
            .count();
        let pipe_procs = cmdlines
            .lines()
            .filter(|l| l.contains("--remote-debugging-pipe"))
            .count();
        println!(
            "container-processes remote-debugging-port={port_procs} remote-debugging-pipe={pipe_procs}"
        );

        // Criterion 4: raw CDP navigation reaches nothing a normal window
        // cannot: a public host and another project both fail.
        let public = cdp(
            &lane_a,
            "Page.navigate",
            serde_json::json!({ "url": "https://example.com/" }),
        );
        let other = cdp(
            &lane_a,
            "Page.navigate",
            serde_json::json!({ "url": format!("https://www.other.localhost:{port}/") }),
        );
        println!("lane-a Page.navigate public -> {public}");
        println!("lane-a Page.navigate other-project -> {other}");
        let other_hits = live_podman(&["logs", &other_upstream]);
        let other_reached = other_hits.lines().any(|l| l.starts_with("GET "));
        println!("other-project-upstream-hit {other_reached}");

        // The typed tools on the owning lane.
        let back = rt.block_on(call(
            &lane_a,
            "browser.navigate",
            serde_json::json!({ "window_id": window, "url": url }),
        ));
        println!("lane-a browser.navigate back -> {back}");
        let logged = rt.block_on(call(
            &lane_a,
            "browser.eval",
            serde_json::json!({ "window_id": window, "expression": "console.log('dev-mode-hello'); 6*7" }),
        ));
        println!("lane-a browser.eval -> {logged}");
        std::thread::sleep(Duration::from_millis(500));
        let console = rt.block_on(call(
            &lane_a,
            "browser.console_tail",
            serde_json::json!({ "window_id": window }),
        ));
        let network = rt.block_on(call(
            &lane_a,
            "browser.network_tail",
            serde_json::json!({ "window_id": window }),
        ));
        println!("lane-a browser.console_tail -> {console}");
        println!(
            "lane-a browser.network_tail -> {} entries, failed={:?}",
            network["entries"].as_array().map_or(0, Vec::len),
            network["entries"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|e| e["event"] == "failed")
                .map(|e| e["errorText"].clone())
                .collect::<Vec<_>>()
        );

        let closed = rt.block_on(call(
            &lane_a,
            "browser.close",
            serde_json::json!({ "window_id": window }),
        ));
        println!("lane-a browser.close -> {closed}");

        assert_eq!(two["result"]["value"], 2, "{two}");
        assert!(shot_a_len > 100, "the owning lane's screenshot: {shot_a}");
        assert!(text(&b_cdp).starts_with("WINDOW_NOT_FOUND:"), "{b_cdp}");
        assert!(text(&b_shot).starts_with("WINDOW_NOT_FOUND:"), "{b_shot}");
        assert!(new_listeners.is_empty(), "{new_listeners:?}");
        assert_eq!(port_procs, 0, "{cmdlines}");
        assert!(pipe_procs > 0, "chromium runs on the pipe: {cmdlines}");
        for (label, nav) in [("public", &public), ("other-project", &other)] {
            assert!(
                nav["errorText"].as_str().is_some_and(|e| !e.is_empty()),
                "{label} navigation was not refused: {nav}"
            );
        }
        assert!(
            !other_reached,
            "another project's upstream was reached:\n{other_hits}"
        );
        assert_eq!(logged["value"], 42, "{logged}");
        assert!(console.to_string().contains("dev-mode-hello"), "{console}");
        assert!(
            network["entries"].as_array().is_some_and(|e| !e.is_empty()),
            "{network}"
        );
    }

    /// Order 1649-xqet live proof of criteria (a) and (b). Opt-in, and only
    /// on a private podman store: `plan/evidence/1649-xqet-*/harness.sh.txt`
    /// sets one up (scratch CA in a private HOME, the real router image named
    /// tillandsias-router with preview routes for `demo` AND `other`, and the
    /// chromium-framework image with the window entry), then runs this.
    #[test]
    #[ignore = "live: run by the 1649-xqet harness on a private podman store"]
    fn live_browser_open_runs_the_container_on_its_own_network() {
        let port: u16 = std::env::var("TILLANDSIAS_BROWSER_E2E_PREVIEW_PORT")
            .expect("harness only")
            .parse()
            .unwrap();
        let host_ip = std::env::var("TILLANDSIAS_BROWSER_E2E_HOST_IP").expect("harness only");
        let other_upstream =
            std::env::var("TILLANDSIAS_BROWSER_E2E_OTHER_UPSTREAM").expect("harness only");
        let store = live_podman(&["info", "--format", "{{.Store.GraphRoot}}"]);
        let home = std::env::var("HOME").unwrap_or_default();
        assert!(
            store.contains("/target/work/") && home.contains("/target/work/"),
            "refusing: store {store:?} / HOME {home:?} are not the harness's private ones"
        );

        let (host_before, _) = host_chrome_pids();
        println!("host-chrome-before {host_before:?}");
        let server = tillandsias_browser_mcp::BrowserMcpServer::with_project_label(
            tillandsias_browser_mcp::McpServerConfig::default(),
            "demo",
            Some(std::sync::Arc::new(PinnedPreviewPort {
                inner: TrayBrowserContainers::new(true),
                port,
            })),
        );
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let url = format!("https://www.demo.localhost:{port}/");
        let opened = rt.block_on(call(
            &server,
            "browser.open",
            serde_json::json!({ "url": url }),
        ));
        println!("browser.open {url} -> {opened}");
        let window = opened["window_id"].as_str().expect("opened").to_string();
        let suffix = window_suffix(&window);
        let name = format!("tillandsias-browser-demo-{suffix}");
        let net = format!("tillandsias-browser-net-{suffix}");

        let ps = live_podman(&[
            "ps",
            "--filter",
            "name=^tillandsias-browser-demo-",
            "--format",
            "{{.Names}} {{.Networks}} {{.Ports}}",
        ]);
        println!("podman-ps {ps}");
        assert!(ps.starts_with(&format!("{name} {net}")), "{ps}");
        // Order 1651-5t7n: the router is NOT on the window's network; the
        // window's only neighbour is its forwarder, which also sits on the
        // router's network and publishes nothing.
        let router_nets = live_podman(&[
            "inspect",
            "--format",
            "{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}",
            ROUTER_CONTAINER,
        ]);
        println!("router-networks {router_nets}");
        assert!(!router_nets.split_whitespace().any(|n| n == net));
        let forwarder = format!("tillandsias-browser-fwd-{suffix}");
        let fwd = live_podman(&[
            "ps",
            "--filter",
            &format!("name=^{forwarder}$"),
            "--format",
            "{{.Names}} {{.Networks}} ports=[{{.Ports}}]",
        ]);
        println!("forwarder {fwd}");
        assert!(fwd.contains(&net) && fwd.ends_with("ports=[]"), "{fwd}");
        let members = live_podman(&[
            "ps",
            "--filter",
            &format!("network={net}"),
            "--format",
            "{{.Names}}",
        ]);
        let mut members: Vec<&str> = members.lines().collect();
        members.sort();
        println!("window-network-members {members:?}");
        let mut expected = vec![forwarder.as_str(), name.as_str()];
        expected.sort();
        assert_eq!(members, expected);

        std::thread::sleep(Duration::from_secs(3));
        let (host_after, contained) = host_chrome_pids();
        println!("host-chrome-after {host_after:?} contained-chrome-processes {contained}");
        assert!(
            host_after.iter().all(|p| host_before.contains(p)),
            "a host chrome started"
        );
        assert!(contained > 0, "no chromium in the container");

        // No host listener: the window publishes nothing, and Chromium opens
        // no DevTools port (dev-mode CDP is the tray-brokered Unix socket).
        assert!(!ps.contains("->"), "a port is published: {ps}");
        let listeners = live_podman(&["exec", &name, "cat", "/proc/net/tcp"]);
        let listening: Vec<&str> = listeners
            .lines()
            .skip(1)
            .filter(|l| l.split_whitespace().nth(3) == Some("0A"))
            .filter_map(|l| l.split_whitespace().nth(1))
            .collect();
        println!("window-tcp-listeners {listening:?}");
        assert!(listening.is_empty(), "the window listens on {listening:?}");

        // The window itself loaded the preview route: the demo dev server saw
        // its request (Host www.demo.localhost:<port>) before any probe ran.
        let demo_upstream =
            std::env::var("TILLANDSIAS_BROWSER_E2E_DEMO_UPSTREAM").expect("harness only");
        let window_hits = live_podman(&["logs", &demo_upstream]);
        let window_hit = format!("GET / host=www.demo.localhost:{port}");
        println!(
            "window-request {}",
            window_hits
                .lines()
                .find(|l| l.contains(&window_hit))
                .unwrap_or("NONE")
        );
        assert!(window_hits.contains(&window_hit), "{window_hits}");

        let probe = crate::podman_command()
            .args([
                "exec",
                "-i",
                "-e",
                &format!("PROBE_PREVIEW_PORT={port}"),
                "-e",
                &format!("PROBE_HOST_IP={host_ip}"),
                "-e",
                &format!("PROBE_OTHER_UPSTREAM={other_upstream}"),
                &name,
                "node",
                "-",
            ])
            .output_bounded_with_stdin(
                include_bytes!("../tests/fixtures/browser-open-probe.js"),
                Duration::from_secs(90),
            )
            .unwrap();
        let probe = String::from_utf8_lossy(&probe.stdout).to_string();
        for line in probe.lines() {
            println!("probe {line}");
        }
        let verdict = |label: &str| {
            probe
                .lines()
                .find_map(|l| l.strip_prefix(&format!("{label} ")))
                .unwrap_or("MISSING")
                .to_string()
        };
        assert_eq!(verdict("window-flags"), "found", "{probe}");
        assert!(
            verdict("chromium-preview-route").contains("PREVIEW-DEMO"),
            "{probe}"
        );
        assert!(
            !verdict("chromium-http-route").contains("PREVIEW-DEMO"),
            "{probe}"
        );
        assert!(!verdict("chromium-other-project").contains("PREVIEW-OTHER"));
        assert!(!verdict("chromium-external-name").contains("Example Domain"));
        assert!(verdict("net-route").starts_with("reach:"));
        for refused in [
            "net-other-project-upstream",
            "net-external-name",
            "net-external-ip",
            "net-host-lan",
            "net-host-containers-internal",
            // Order 1651-5t7n: no plaintext path from the window.
            "net-router-plaintext",
        ] {
            assert!(
                !verdict(refused).starts_with("reach:"),
                "{refused}: {probe}"
            );
        }

        // Order 1651-5t7n: the window reaches only its own project, even
        // for a client that names the router itself and picks SNI and Host.
        assert!(
            verdict("raw-own-project").contains("PREVIEW-DEMO"),
            "control: {probe}"
        );
        for escape in ["raw-sni-other-project", "raw-host-other-project"] {
            assert!(
                !verdict(escape).contains("PREVIEW-OTHER"),
                "{escape} reached another project: {probe}"
            );
        }

        let closed = rt.block_on(call(
            &server,
            "browser.close",
            serde_json::json!({ "window_id": window }),
        ));
        println!("browser.close -> {closed}");
        let ps = live_podman(&[
            "ps",
            "-a",
            "--filter",
            "name=^tillandsias-browser-",
            "--format",
            "{{.Names}}",
        ]);
        let nets = live_podman(&["network", "ls", "--format", "{{.Name}}"]);
        let router_nets = live_podman(&[
            "inspect",
            "--format",
            "{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}",
            ROUTER_CONTAINER,
        ]);
        println!("after-close containers={ps:?} networks={nets:?} router-networks={router_nets}");
        assert!(ps.is_empty());
        assert!(!nets.lines().any(|n| n == net));
        assert!(!router_nets.split_whitespace().any(|n| n == net));
    }

    /// 1911-3gqy slice 3: a forwarder or network whose window container is
    /// gone is an orphan; one whose window still runs (an adopted lane's) is
    /// not, and an unrelated container never matters.
    #[test]
    fn orphan_sweep_takes_leftovers_whose_window_is_gone_and_spares_live_windows() {
        let s = |v: &[&str]| v.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        let containers = s(&[
            "tillandsias-browser-my-proj-aaaa11112222",
            "tillandsias-browser-fwd-aaaa11112222",
            "tillandsias-browser-fwd-bbbb33334444",
            "tillandsias-forge-my-proj",
        ]);
        let networks = s(&[
            "tillandsias-browser-net-aaaa11112222",
            "tillandsias-browser-net-bbbb33334444",
            "tillandsias-browser-net-cccc55556666",
        ]);
        assert_eq!(
            orphan_window_suffixes(&containers, &networks),
            vec!["bbbb33334444".to_string(), "cccc55556666".to_string()]
        );
        assert!(orphan_window_suffixes(&containers[..1], &networks[..1]).is_empty());
    }
}
