//! Authenticated-lane local preview lifecycle. No host checkout fallback.
//! @trace spec:local-web-preview, spec:mcp-tool-socket

use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const OWNER: &str = "tillandsias.preview.lane";
const FORGE: &str = "tillandsias.preview.forge";
const PROFILE: &str = "tillandsias.preview.runtime";
const CONFIG: &str = "tillandsias.preview.config";
/// Order 1667-6rtp: the project-confined app directory a preview was published
/// from, so reload republishes the same app.
const APP_DIR: &str = "tillandsias.preview.app-dir";

tokio::task_local! { static RPC_DEADLINE: Instant; }

fn command_budget(maximum: Duration) -> Result<Duration, String> {
    let remaining = RPC_DEADLINE
        .try_with(|deadline| deadline.saturating_duration_since(Instant::now()))
        .unwrap_or(maximum);
    if remaining.is_zero() {
        return Err(
            "runtime_not_ready: operation deadline expired; no further mutations allowed".into(),
        );
    }
    Ok(remaining.min(maximum))
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Profile {
    Static,
    Wrangler(String),
}

impl Profile {
    fn name(&self) -> &'static str {
        match self {
            Self::Static => "static",
            Self::Wrangler(_) => "wrangler",
        }
    }

    /// The INIT_IMAGES / image_specs name init builds this profile from.
    fn image_name(&self) -> &'static str {
        match self {
            Self::Static => "web",
            Self::Wrangler(_) => "web-wrangler",
        }
    }

    /// 1625-un54: exactly the version alias init (and ensure_image_exists)
    /// tags, the router's convention. The untagged name used to resolve to
    /// `:latest`, a tag nothing on the preview path ever promised to move.
    fn image(&self) -> String {
        crate::versioned_image_tag(self.image_name(), crate::VERSION.trim())
    }
}

/// 1625-un54: bound for building a missing profile image on the host during
/// publish_local. A cold web-wrangler build (base pull + `npm ci`) measured 12 s
/// on lenovinha (2026-10-12); 300 s leaves room for a slow link. It is spent
/// OUTSIDE the publish deadline, so a build never starves readiness or routing.
const IMAGE_ENSURE_BUDGET: Duration = Duration::from_secs(300);

/// The publish/reload operation deadline, excluding any IMAGE_ENSURE_BUDGET spent.
const PUBLISH_BUDGET: Duration = Duration::from_secs(90);

/// Build the profile's managed image host-side when it is absent. The name,
/// context and tag come from the profile alone; nothing from the MCP request
/// reaches the build.
async fn ensure_profile_image(profile: &Profile, debug: bool) -> Result<(), String> {
    let image = profile.image();
    // `image exists` answers absence with exit 1. Only that means "build it";
    // a transport failure or timeout is podman being unavailable (1625-6iwd).
    match podman_output(&["image", "exists", &image]) {
        Ok(out) if out.status.success() => return Ok(()),
        Ok(_) => {}
        Err(class) => return Err(podman_failure(Step::Image, class)),
    }
    let name = profile.image_name();
    let tag = image.clone();
    let build = tokio::task::spawn_blocking(move || {
        let root = crate::resolve_runtime_asset_root(crate::VERSION.trim(), debug)?;
        crate::ensure_image_exists(&root, name, &tag, debug)
    });
    match tokio::time::timeout(IMAGE_ENSURE_BUDGET, build).await {
        Ok(Ok(Ok(()))) => {}
        Ok(Ok(Err(_))) | Ok(Err(_)) => {
            return Err(
                "runtime_unavailable: image build failed on the host (exit); see the tray log"
                    .into(),
            );
        }
        // The build keeps running under its image lock; a retry finds the image.
        Err(_) => {
            return Err(format!(
                "runtime_not_ready: image still building on the host after {} s (timeout); retry publish_local: {}",
                IMAGE_ENSURE_BUDGET.as_secs(),
                tillandsias_browser_mcp::server::wait_advice(60, "publish_local")
            ));
        }
    }
    podman_at(Step::Image, &["image", "exists", &image]).map(|_| ())
}

fn select_profile(runtime: &str, configs: &[String]) -> Result<Profile, String> {
    if !["auto", "static", "wrangler"].contains(&runtime) {
        return Err("invalid_runtime: expected auto, static or wrangler".into());
    }
    if runtime == "static" {
        return Ok(Profile::Static);
    }
    match configs {
        [] if runtime == "auto" => Ok(Profile::Static),
        [] => Err("invalid_runtime: Wrangler requires a root configuration".into()),
        [config] => Ok(Profile::Wrangler(config.clone())),
        _ => Err("invalid_runtime: ambiguous root Wrangler configurations".into()),
    }
}

fn validate_identity(project: &str, instance: &str) -> Result<(), String> {
    // Equality, not sanitization. A known cloud label is necessary but not
    // sufficient: resolve_live additionally proves the accepting lane's mount.
    crate::local_projects::validate_project_label(project)?;
    validate_components(project, instance)?;
    host_label_collision(
        project,
        crate::local_projects::known_project_labels()
            .iter()
            .map(String::as_str),
    )
}

/// Order 1763-nc9d: two projects must never share a preview host. A name
/// whose host label differs from it (`Foo_Bar` → `foo-bar`) is refused when
/// another known project already is, or maps to, that label; an already-valid
/// name is never the one refused, so mapping cannot take a working preview
/// away from anyone.
fn host_label_collision<'a>(
    project: &str,
    known: impl IntoIterator<Item = &'a str>,
) -> Result<(), String> {
    let label = host_label(project);
    if label == project {
        return Ok(());
    }
    let clash = known.into_iter().find(|other| {
        *other != project
            && tillandsias_browser_mcp::host_label::project_host_label(other).as_deref()
                == Ok(label.as_str())
    });
    match clash {
        Some(other) => Err(format!(
            "preview_host_collision: project '{project}' previews at www.{label}.localhost, \
             which project '{other}' already names, so the two would share a router route and \
             a certificate; rename one project directory so their names differ after \
             lowercasing and mapping '_' to '-'"
        )),
        None => Ok(()),
    }
}

fn validate_components(project: &str, instance: &str) -> Result<(), String> {
    // The RAW name names the forge container, /home/forge/src/<project> and
    // the lock, so it stays a safe path component; its HOST is the label
    // (order 1763-nc9d), which must exist. `_` and uppercase are fine here.
    let hostname_ok = !project.is_empty()
        && project.len() <= 200
        && project.split('.').all(|part| {
            !part.is_empty()
                && !part.starts_with('-')
                && part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        })
        && tillandsias_browser_mcp::host_label::project_host_label(project).is_ok();
    let instance_ok = !instance.is_empty()
        && instance.len() <= 128
        && instance
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    if !hostname_ok || !instance_ok {
        return Err("live_worktree_unavailable: lane identity is not safely addressable".into());
    }
    Ok(())
}

/// 1625-6iwd: the step vocabulary of spec local-web-preview "Publish failures
/// name their step". Every podman call names one, so a failure says WHERE it
/// failed. It used to say "Podman operation failed" for all of them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Step {
    /// Container listing (`ps`).
    List,
    Inspect,
    Image,
    /// Source mounts: probes inside the live forge, the RAM volume, the config.
    Source,
    Router,
    /// Starting a container (`run`).
    Run,
    /// Removing a container. Its own step (1723-2fiq): a remove that waited
    /// out a stop timeout used to read as a failed `run`.
    Remove,
    /// Installing the candidate under the preview name.
    Rename,
    /// Reading the preview's own output (`logs`, 1723-2fiq).
    Logs,
    Ready,
}

impl Step {
    fn name(self) -> &'static str {
        match self {
            Self::List => "list",
            Self::Inspect => "inspect",
            Self::Image => "image",
            Self::Source => "source",
            Self::Router => "router",
            Self::Run => "run",
            Self::Remove => "remove",
            Self::Rename => "rename",
            Self::Logs => "logs",
            Self::Ready => "ready",
        }
    }
}

/// The failure class of one podman call. `Absent` is decided by callers that
/// ask an existence question; podman itself only reports the other three.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Class {
    Transport,
    Exit,
    Timeout,
}

impl Class {
    fn name(self) -> &'static str {
        match self {
            Self::Transport => "transport",
            Self::Exit => "exit",
            Self::Timeout => "timeout",
        }
    }
}

/// The stable reason for a failed podman call. It names the step and the
/// class and NOTHING else: inspect/log output can carry project secrets.
fn podman_failure(step: Step, class: Class) -> String {
    format!(
        "runtime_unavailable: podman failed at step {} ({})",
        step.name(),
        class.name()
    )
}

#[cfg(test)]
type FakePodman = Box<dyn Fn(&[&str]) -> std::io::Result<std::process::Output>>;

#[cfg(test)]
thread_local! {
    /// Fault-injection seam for this module's tests. It is THREAD-local on
    /// purpose: TILLANDSIAS_PODMAN_BIN is process-wide and parallel tests that
    /// swap it once reached the real podman (880-tdwn).
    static FAKE_PODMAN: std::cell::RefCell<Option<FakePodman>> =
        const { std::cell::RefCell::new(None) };
}

fn podman_output(args: &[&str]) -> Result<std::process::Output, Class> {
    #[cfg(test)]
    if let Some(out) = FAKE_PODMAN.with(|fake| fake.borrow().as_ref().map(|f| f(args))) {
        return out.map_err(|e| match e.kind() {
            std::io::ErrorKind::TimedOut => Class::Timeout,
            _ => Class::Transport,
        });
    }
    // 2696-sz78: a test thread that does not hold the podman seam never
    // reaches a binary. TILLANDSIAS_PODMAN_BIN is process-wide; without this,
    // an unlocked caller ran another test's stub and wrote into its call log.
    #[cfg(test)]
    if !crate::runtime_assets::holds_podman_seam() {
        return Err(Class::Transport);
    }
    let mut cmd = crate::podman_command();
    cmd.args(args);
    let budget = command_budget(Duration::from_secs(5)).map_err(|_| Class::Timeout)?;
    cmd.output_bounded(budget).map_err(|e| match e.kind() {
        std::io::ErrorKind::TimedOut => Class::Timeout,
        _ => Class::Transport,
    })
}

/// Remove a preview container without a stop grace period. The preview is
/// stateless, and busybox httpd runs as PID 1, which ignores SIGTERM, so a
/// plain `rm --force` waited out the 10 s stop timeout against a 5 s per-call
/// budget: every reload and repeat publish failed, and the cleanup of the
/// candidate failed the same way, orphaning it (1723-2fiq, measured on yoga:
/// 10087 ms without `--time 0`, 60 ms with it).
fn remove_now(name: &str) -> Result<String, String> {
    podman_at(Step::Remove, &["rm", "--force", "--time", "0", name])
}

/// Run one podman command for `step`. Never echo raw diagnostics.
fn podman_at(step: Step, args: &[&str]) -> Result<String, String> {
    let out = podman_output(args).map_err(|class| podman_failure(step, class))?;
    if !out.status.success() {
        return Err(podman_failure(step, Class::Exit));
    }
    String::from_utf8(out.stdout).map_err(|_| podman_failure(step, Class::Exit))
}

fn inspect(name: &str) -> Result<Option<Value>, String> {
    // PodmanClient::inspect_container currently turns EVERY failed command into
    // NotFound. Enumerate successfully first so a transport failure is unknown,
    // never proof of absence. Inspect races fail unknown rather than stopped.
    let names: Vec<String> = podman_at(
        Step::List,
        &[
            "ps",
            "--all",
            "--no-trunc",
            "--format",
            "{{.Names}} {{.ID}}",
        ],
    )?
    .lines()
    .flat_map(|line| line.split_whitespace().map(str::to_owned))
    .collect();
    if !names.iter().any(|n| n == name) {
        return Ok(None);
    }
    let text = podman_at(Step::Inspect, &["inspect", name])?;
    let rows: Vec<Value> = serde_json::from_str(&text)
        .map_err(|_| "runtime_unavailable: invalid inspect response".to_string())?;
    rows.into_iter()
        .next()
        .map(Some)
        .ok_or_else(|| "runtime_unavailable: empty inspect response".into())
}

fn label<'a>(inspect: &'a Value, key: &str) -> &'a str {
    inspect["Config"]["Labels"][key].as_str().unwrap_or("")
}

fn forge_names(project: &str, instance: &str) -> Vec<String> {
    let suffix = if instance == "default" {
        None
    } else {
        Some(instance)
    };
    // Every mode (2708-939w): a hand list missed LocalModels and Copilot.
    crate::ForgeAgentMode::ALL
        .into_iter()
        .map(|mode| crate::forge_container_name_for_mode_with_instance(project, mode, suffix))
        .collect()
}

#[derive(Debug)]
struct LiveSource {
    forge_id: String,
    volume: String,
    generation: String,
    /// The served root inside the RAM volume: `<project>`, or
    /// `<project>/<app_dir>` (order 1667-6rtp). Every source path, mount and
    /// check is relative to it, so an app_dir confines all of them.
    root: String,
    app_dir: Option<String>,
    configs: Vec<String>,
}

/// Order 1667-6rtp: an app directory is relative to the project, stays inside
/// it, and names no hidden or private segment. Refused with a typed reason
/// before anything starts. The live forge then proves it is a real directory
/// and not a symlink escape (resolve_live).
fn validate_app_dir(dir: &str) -> Result<String, String> {
    if dir.is_empty() {
        return Err("invalid_app_dir: empty; omit app_dir to publish the project root".into());
    }
    if dir.starts_with('/') {
        return Err(format!(
            "invalid_app_dir: {dir:?} is absolute; give a directory relative to the project"
        ));
    }
    let segments: Vec<&str> = dir.split('/').filter(|s| !s.is_empty()).collect();
    if segments.contains(&"..") {
        return Err(format!(
            "invalid_app_dir: {dir:?} leaves the project ('..' is not allowed)"
        ));
    }
    if segments.iter().any(|s| s.starts_with('.')) {
        return Err(format!(
            "invalid_app_dir: {dir:?} names a hidden or private segment"
        ));
    }
    safe_relative(dir)
        .map_err(|_| format!("invalid_app_dir: {dir:?} names a private or unscoped segment"))
}

fn attributed_forge(row: &Value, socket_dir: &Path) -> bool {
    row["State"]["Status"] == "running"
        && row["Mounts"].as_array().is_some_and(|mounts| {
            mounts.iter().any(|m| {
                m["Destination"] == "/run/host/tillandsias-mcp"
                    && m["Source"]
                        .as_str()
                        .is_some_and(|s| Path::new(s) == socket_dir)
            })
        })
}

/// 1637-5765: the live lane's forge and RAM source volume, for a toolchain
/// session (toolchain_exec) that must work on the same tree publish_local
/// serves. Same proofs as publish: one attributed forge, a bounded tmpfs volume.
pub(crate) struct LiveLane {
    pub(crate) forge_id: String,
    pub(crate) volume: String,
}

pub(crate) fn resolve_live_source(project: &str, instance: &str) -> Result<LiveLane, String> {
    resolve_live(project, instance, None).map(|l| LiveLane {
        forge_id: l.forge_id,
        volume: l.volume,
    })
}

fn resolve_live(
    project: &str,
    instance: &str,
    app_dir: Option<&str>,
) -> Result<LiveSource, String> {
    let socket_dir = crate::mcp_socket_host_dir(project, Some(instance));
    let mut matches = Vec::new();
    for name in forge_names(project, instance) {
        if let Some(row) = inspect(&name)?
            && attributed_forge(&row, &socket_dir)
        {
            matches.push(row);
        }
    }
    if matches.len() != 1 {
        return Err("live_worktree_unavailable: expected one live authenticated forge lane".into());
    }
    let row = &matches[0];
    let id = row["Id"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or("live_worktree_unavailable: forge identity missing")?;
    let guest = format!("/home/forge/src/{project}");
    // Reject symlink roots, including a project redirect into the forge's home
    // or a sibling project. realpath runs in the LIVE forge, not on host disks.
    let actual = podman_at(Step::Source, &["exec", id, "realpath", "-e", "--", &guest])?;
    if actual.trim() != guest {
        return Err("live_worktree_unavailable: project root escapes its lane".into());
    }
    podman_at(Step::Source, &["exec", id, "test", "-d", &guest])?;
    // Order 1667-6rtp: the app directory must be a real directory inside the
    // project, with no symlink anywhere on the way; checked in the LIVE forge.
    let (root, guest) = match app_dir {
        None => (project.to_string(), guest),
        Some(dir) => live_app_dir(id, project, &guest, dir)?,
    };
    let configs = ["wrangler.jsonc", "wrangler.json", "wrangler.toml"]
        .into_iter()
        .filter_map(|name| {
            let path = format!("{guest}/{name}");
            // Use a fixed script and positional arg; absence is successful
            // output, an exec failure is not silently treated as no config.
            let result = podman_at(
                Step::Source,
                &[
                    "exec",
                    id,
                    "sh",
                    "-c",
                    "if [ -f \"$1\" ]; then printf present; fi",
                    "sh",
                    &path,
                ],
            );
            match result {
                Ok(text) if text == "present" => Some(Ok(name.to_string())),
                Ok(_) => None,
                Err(e) => Some(Err(e)),
            }
        })
        .collect::<Result<Vec<_>, _>>()?;
    let volume = live_mount_source(row, project, instance)?;
    // Verify the configured RAM backing, not just a suggestive volume name.
    let info: Vec<Value> =
        serde_json::from_str(&podman_at(Step::Source, &["volume", "inspect", &volume])?)
            .map_err(|_| "live_worktree_unavailable: invalid source volume inspect")?;
    let options = &info
        .first()
        .ok_or("live_worktree_unavailable: missing RAM volume")?["Options"];
    // Launch preparation records the exact computed cap. Compare the real
    // driver options to that immutable launch generation, not merely `size=`.
    let expected = info[0]["Labels"]["tillandsias.source.options"]
        .as_str()
        .unwrap_or("");
    let canonical_cap = expected
        .strip_prefix("size=")
        .and_then(|s| s.strip_suffix("m,mode=0777"))
        .and_then(|s| s.parse::<u64>().ok())
        .is_some_and(|n| n > 0);
    if options["type"] != "tmpfs"
        || options["device"] != "tmpfs"
        || options["o"] != expected
        || !canonical_cap
        || info[0]["Labels"]["tillandsias.source"] != "ram-only"
    {
        return Err("live_worktree_unavailable: source volume is not bounded tmpfs".into());
    }
    let generation = info[0]["Labels"]["tillandsias.source.launch"]
        .as_str()
        .ok_or("live_worktree_unavailable: RAM volume launch ownership missing")?
        .to_string();
    let fs_type = podman_at(
        Step::Source,
        &["exec", id, "stat", "-f", "-c", "%T", "/home/forge/src"],
    )?;
    if fs_type.trim() != "tmpfs" {
        return Err("live_worktree_unavailable: source backing is not live tmpfs".into());
    }
    Ok(LiveSource {
        forge_id: id.to_string(),
        volume,
        generation,
        root,
        app_dir: app_dir.map(str::to_string),
        configs,
    })
}

/// Order 1667-6rtp: prove `dir` is a real directory inside the live project,
/// with no symlink anywhere on the way. Returns (served root, guest path).
fn live_app_dir(
    id: &str,
    project: &str,
    guest: &str,
    dir: &str,
) -> Result<(String, String), String> {
    let app = format!("{guest}/{dir}");
    let kind = podman_at(
        Step::Source,
        &[
            "exec",
            id,
            "sh",
            "-c",
            "if [ -L \"$1\" ]; then printf link; elif [ -d \"$1\" ]; then printf dir; fi",
            "sh",
            &app,
        ],
    )?;
    if kind != "dir" {
        return Err(format!(
            "invalid_app_dir: {dir:?} is not a directory in the project"
        ));
    }
    let actual = podman_at(Step::Source, &["exec", id, "realpath", "-e", "--", &app])?;
    if actual.trim() != app {
        return Err(format!(
            "invalid_app_dir: {dir:?} escapes the project through a symlink"
        ));
    }
    Ok((format!("{project}/{dir}"), app))
}

fn live_mount_source(row: &Value, project: &str, instance: &str) -> Result<String, String> {
    let mounts = row["Mounts"]
        .as_array()
        .ok_or("live_worktree_unavailable: forge mounts unavailable")?;
    let volume = crate::local_projects::ram_workspace_volume(project, instance);
    if !mounts.iter().any(|m| {
        m["Destination"] == "/home/forge/src" && m["Type"] == "volume" && m["Name"] == volume
    }) {
        return Err("live_worktree_unavailable: forge uses unshareable private tmpfs; recreate with bounded shared source".into());
    }
    Ok(volume)
}

// Only the tray's `--publish-local` CLI resolves a lane this way (1713-1dnx:
// a VM guest's forges reach publish through their own lane's listener).
#[cfg_attr(not(feature = "tray"), allow(dead_code))]
pub(crate) fn unique_live_instance(project: &str) -> Result<String, String> {
    crate::local_projects::validate_project_label(project)?;
    let socket_root = crate::control_socket_host_dir().join("mcp");
    let names = podman_at(Step::List, &["ps", "--format", "{{.Names}}"])?;
    let mut lanes = std::collections::BTreeSet::new();
    for name in names.lines() {
        // Inspect only managed forge-name candidates; do not touch unrelated
        // containers or consume their environment as project attribution.
        if !name.starts_with(&format!("tillandsias-{project}-forge")) {
            continue;
        }
        let Some(row) = inspect(name)? else {
            continue;
        };
        for mount in row["Mounts"].as_array().into_iter().flatten() {
            if mount["Destination"] != "/run/host/tillandsias-mcp" {
                continue;
            }
            let Some(source) = mount["Source"].as_str() else {
                continue;
            };
            let path = Path::new(source);
            if path.parent() != Some(socket_root.as_path()) {
                continue;
            }
            if let Some(instance) = path
                .file_name()
                .and_then(|s| s.to_str())
                .and_then(|s| s.strip_prefix(&format!("{project}-")))
                && validate_components(project, instance).is_ok()
                && forge_names(project, instance).iter().any(|n| n == name)
            {
                lanes.insert(instance.to_string());
            }
        }
    }
    match lanes.len() {
        1 => Ok(lanes.into_iter().next().expect("one lane")),
        0 => Err("live_worktree_unavailable: no live forge lane".into()),
        _ => Err("live_worktree_unavailable: ambiguous live forge lanes".into()),
    }
}

fn check_owner(row: Option<&Value>, instance: &str, forge: Option<&str>) -> Result<(), String> {
    if let Some(row) = row {
        if label(row, OWNER) != instance {
            return Err("lane_conflict: preview belongs to another or an unrecorded lane".into());
        }
        if let Some(forge) = forge
            && label(row, FORGE) != forge
        {
            return Err("lane_conflict: preview belongs to a different forge launch".into());
        }
    }
    Ok(())
}

fn result(
    state: &str,
    profile: Option<&str>,
    url: Option<&str>,
    ready: bool,
    diagnostic: &str,
) -> Value {
    // Order 1761-bvyn: read back from the user-scope stores, never inferred
    // from the CA-verified probe, which is transport evidence only.
    let host_trust = crate::host_trust::state(&crate::preview_ca::dir());
    let mut value = json!({
        "state": state, "runtime": profile.unwrap_or("unknown"),
        "watch": profile == Some("wrangler"), "route_ready": ready, "serving": ready,
        "tls": {"enabled": true, "host_trust": host_trust.0, "diagnostic": host_trust.1},
        "diagnostic": diagnostic
    });
    if let Some(url) = url {
        value["url"] = json!(url);
    }
    if state == "running" {
        value["diagnostic"] = json!(format!("{diagnostic} Assets/Worker directories are live and watched. Config is pinned to the validated publication generation; config edits and atomic replacement of root-file mounts require service_reload.").trim());
    }
    value
}

fn build_local_preview_run_args(
    name: &str,
    live: &LiveSource,
    instance: &str,
    profile: &Profile,
    mounts: &[String],
) -> Vec<String> {
    let mut args = vec![
        "--detach".into(),
        "--name".into(),
        name.into(),
        "--network".into(),
        crate::ENCLAVE_NET.into(),
        "--network-alias".into(),
        name.into(),
        "--cap-drop=ALL".into(),
        "--security-opt=no-new-privileges".into(),
        "--security-opt=label=disable".into(),
        "--userns=keep-id".into(),
        "--read-only".into(),
        "--tmpfs".into(),
        "/tmp:rw,nosuid,nodev,size=256m,mode=1777".into(),
        "--workdir".into(),
        if profile.name() == "wrangler" {
            "/srv/preview"
        } else {
            "/var/www"
        }
        .into(),
        "--label".into(),
        format!("{OWNER}={instance}"),
        "--label".into(),
        format!("{FORGE}={}", live.forge_id),
        "--label".into(),
        format!("{PROFILE}={}", profile.name()),
    ];
    // 1911-3dqo (coordinator ruling): a preview is a forge sibling, so its
    // memory.high sits below the forge's and it protects nothing; two full
    // forge budgets on one host would defeat the reclaim order. pids as before.
    args.extend(
        tillandsias_core::forge_budget::ForgeBudget::for_this_host()
            .sibling(50, 256)
            .podman_args(),
    );
    // 1913-ebv8: in the forge's slice, ranked before it.
    args.extend(crate::oom_slice_args());
    if let Some(dir) = &live.app_dir {
        args.extend(["--label".into(), format!("{APP_DIR}={dir}")]);
    }
    let mut runtime_name: Option<&str> = None;
    for mount in mounts {
        if let Some(name) = mount.strip_prefix("approved-config-name:") {
            runtime_name = Some(name);
            continue;
        }
        if let Some(config) = mount.strip_prefix("approved-config:") {
            args.extend([
                "--env".into(),
                format!("TILLANDSIAS_APPROVED_CONFIG={config}"),
            ]);
            continue;
        }
        args.extend(["--mount".into(), mount.clone()]);
    }
    if let Profile::Wrangler(config) = profile {
        let runtime_config = runtime_name.unwrap_or(config);
        args.extend([
            "--label".into(),
            format!("{CONFIG}={config}"),
            "--env".into(),
            format!("TILLANDSIAS_WRANGLER_CONFIG={runtime_config}"),
            "--env".into(),
            "HOME=/tmp/home".into(),
            "--env".into(),
            "XDG_CACHE_HOME=/tmp/cache".into(),
            "--env".into(),
            "WRANGLER_SEND_METRICS=false".into(),
            "--tmpfs".into(),
            "/srv/preview:rw,nosuid,nodev,size=4m,mode=1777".into(),
            "--entrypoint".into(),
            "node".into(),
        ]);
    }
    args.push(profile.image());
    if let Profile::Wrangler(config) = profile {
        args.extend([
            "-e".into(),
            r#"const fs=require('fs'),cp=require('child_process'); const p='/srv/preview/'+process.env.TILLANDSIAS_WRANGLER_CONFIG; fs.writeFileSync(p,process.env.TILLANDSIAS_APPROVED_CONFIG,{mode:0o444}); delete process.env.TILLANDSIAS_APPROVED_CONFIG; const child=cp.spawn('/usr/local/bin/tillandsias-wrangler',process.argv.slice(1),{stdio:'inherit'}); for(const s of ['SIGTERM','SIGINT'])process.on(s,()=>child.kill(s)); child.on('exit',c=>process.exit(c??1));"#.into(),
            "dev".into(),
            "--local".into(),
            "--ip".into(),
            "0.0.0.0".into(),
            "--port".into(),
            "8080".into(),
            "--config".into(),
            format!("/srv/preview/{}", runtime_name.unwrap_or(config)),
            "--persist-to".into(),
            "/tmp/wrangler-state".into(),
        ]);
    }
    args
}

fn safe_relative(path: &str) -> Result<String, String> {
    let relative = path.strip_prefix("/srv/preview/").unwrap_or(path);
    let path = Path::new(relative);
    let parts: Vec<_> = path
        .components()
        .filter_map(|c| match c {
            std::path::Component::CurDir => None,
            std::path::Component::Normal(s) => Some(s.to_str().unwrap_or("")),
            _ => Some(""),
        })
        .collect();
    if parts.is_empty()
        || parts.iter().any(|s| {
            s.is_empty()
                || s.starts_with('.')
                || s.contains(',')
                || s.contains(':')
                || s.chars().any(char::is_control)
                || ["node_modules", "cache", "secrets", "credentials"].contains(s)
        })
    {
        return Err(
            "live_worktree_unavailable: source selection would expose private or unscoped paths"
                .into(),
        );
    }
    Ok(parts.join("/"))
}

fn subset_mount(live: &LiveSource, path: &str, destination: &str) -> Result<String, String> {
    let relative = safe_relative(path)?;
    Ok(format!(
        "type=volume,source={},target={destination},volume-subpath={}/{relative},readonly=true",
        live.volume, live.root
    ))
}

fn verify_subset(live: &LiveSource, path: &str) -> Result<(), String> {
    let relative = safe_relative(path)?;
    verify_tree(live, &format!("/home/forge/src/{}/{relative}", live.root))
}

/// `expected` resolves to itself (no symlink escape) and holds no symlink,
/// .git, .env*, node_modules, .cache or credentials anywhere below it.
fn verify_tree(live: &LiveSource, expected: &str) -> Result<(), String> {
    let expected = expected.to_string();
    let actual = podman_at(
        Step::Source,
        &["exec", &live.forge_id, "realpath", "-e", "--", &expected],
    )?;
    if actual.trim() != expected {
        return Err("live_worktree_unavailable: selected source is a symlink escape".into());
    }
    let forbidden = podman_at(
        Step::Source,
        &[
            "exec",
            &live.forge_id,
            "find",
            &expected,
            "(",
            "-type",
            "l",
            "-o",
            "-name",
            ".git",
            "-o",
            "-name",
            ".env*",
            "-o",
            "-name",
            "node_modules",
            "-o",
            "-name",
            ".cache",
            "-o",
            "-name",
            "credentials",
            ")",
            "-print",
            "-quit",
        ],
    )?;
    if !forbidden.trim().is_empty() {
        return Err(
            "live_worktree_unavailable: selected source contains private paths or symlinks".into(),
        );
    }
    Ok(())
}

// Use pinned Wrangler's own parser. JSONC/TOML/assets-only configuration is
// never reimplemented as serde_json or by a `main` requirement. Only the root
// configuration is visible to this no-network inspector. Operator-approved
// exception: plan/index.d/20261007t192318z-local-web-preview-adapter-approval-yoga.yaml.
// Selected paths and exact config bytes go privately to Rust to pin an approved
// generation; raw config must never enter MCP responses or diagnostics. This is
// not a generic JavaScript runner and introduces no extra npm dependency.
const CONFIG_INSPECTOR: &str = r#"
const fs = require('fs'), path = require('path');
const {unstable_readConfig} = require('/opt/tillandsias/wrangler/node_modules/wrangler');
const raw = fs.readFileSync(process.argv[1], 'utf8');
if (Buffer.byteLength(raw) > 65536) throw Error('config too large');
fs.mkdirSync('/tmp/approved', {recursive:true});
const snapshot = '/tmp/approved/' + path.basename(process.argv[1]);
fs.writeFileSync(snapshot, raw);
const c = unstable_readConfig({config: snapshot});
function remote(v) { return v && typeof v === 'object' && (v.remote === true || Object.values(v).some(remote)); }
function relative(p) { return p ? p.replace(/^\/tmp\/approved\//, '') : null; }
const build = typeof c.build?.command === 'string' && c.build.command.trim() ? c.build.command.trim() : null;
// 1663-6mns: `wrangler dev` RUNS build.command at startup (measured: "[custom
// build] Running: ..."), inside the preview container where only the assets
// subset is mounted and there is no network: the build fails and the runtime
// exits. The agent builds in its forge (assets_absent says so); the runtime
// must not run project commands. So the runtime gets the config WITHOUT
// build (top level and every env), as JSON; a TOML name gains .json.
const parsed = require('/opt/tillandsias/wrangler/node_modules/wrangler').experimental_readRawConfig({config: snapshot}).rawConfig;
const hasBuild = (o) => o && typeof o === 'object' && ('build' in o || Object.values(o.env || {}).some((e) => e && 'build' in e));
let runtime = raw, runtimeName = path.basename(process.argv[1]);
if (hasBuild(parsed)) {
  delete parsed.build;
  for (const e of Object.values(parsed.env || {})) if (e && typeof e === 'object') delete e.build;
  runtime = JSON.stringify(parsed);
  if (!/\.jsonc?$/.test(runtimeName)) runtimeName += '.json';
}
console.log(JSON.stringify({remote:remote(c), assets:relative(c.assets?.directory), main:relative(c.main), build, raw:runtime, runtime_name:runtimeName}));
"#;

/// 1625-6iwd: the static profile found nothing to serve. A SOURCE-SELECTION
/// failure (step source, class absent), never a runtime or podman error. On
/// yoga this used to surface as "Podman operation failed" because the root
/// index.html probe (`realpath -e`) exits 1 when the file is absent.
const NO_SERVABLE_ROOT: &str =
    "source_not_found: no servable root (looked at var/html, public, dist, index.html)";

/// Does `relative` exist under the live project root? Absence is an ANSWER
/// (Ok(false)); only a failed probe is an error.
fn source_exists(live: &LiveSource, relative: &str, test: &str) -> Result<bool, String> {
    let path = format!("/home/forge/src/{}/{relative}", live.root);
    let script = format!("if [ {test} \"$1\" ]; then printf present; fi");
    let answer = podman_at(
        Step::Source,
        &["exec", &live.forge_id, "sh", "-c", &script, "sh", &path],
    )?;
    Ok(answer == "present")
}

/// What the pinned Wrangler parser reports about the root configuration.
/// `raw` stays private to Rust: it never enters MCP responses or diagnostics.
struct WranglerConfig {
    remote: bool,
    assets: Option<String>,
    main: Option<String>,
    build: Option<String>,
    raw: String,
    /// The runtime config's file name: the project's, or `<name>.json` when
    /// the build had to be stripped from a TOML config (1663-6mns).
    runtime_name: String,
}

fn inspect_wrangler_config(live: &LiveSource, config: &str) -> Result<WranglerConfig, String> {
    verify_subset(live, config)?;
    let config_target = format!("/srv/preview/{config}");
    let config_mount = subset_mount(live, config, &config_target)?;
    let image = Profile::Wrangler(config.to_string()).image();
    let text = podman_at(
        Step::Source,
        &[
            "run",
            "--rm",
            "--pull=never",
            "--network=none",
            "--read-only",
            "--security-opt=label=disable",
            "--userns=keep-id",
            "--tmpfs",
            "/tmp:rw,mode=1777,size=64m",
            "--workdir",
            "/srv/preview",
            "--env",
            "HOME=/tmp",
            "--env",
            "WRANGLER_SEND_METRICS=false",
            "--mount",
            &config_mount,
            "--entrypoint",
            "node",
            &image,
            "-e",
            CONFIG_INSPECTOR,
            &config_target,
        ],
    )
    .map_err(|e| {
        // A parser that ran and refused is the config's fault; podman being
        // unreachable or slow keeps its own step reason.
        if e.ends_with("(exit)") {
            "invalid_runtime: pinned Wrangler rejected configuration".to_string()
        } else {
            e
        }
    })?;
    let parsed: Value = serde_json::from_str(text.trim().lines().last().unwrap_or(""))
        .map_err(|_| "invalid_runtime: Wrangler configuration parser unavailable")?;
    let text_field = |key: &str| parsed[key].as_str().map(str::to_owned);
    Ok(WranglerConfig {
        remote: parsed["remote"] == true,
        assets: text_field("assets"),
        main: text_field("main"),
        build: text_field("build"),
        raw: text_field("raw").ok_or("invalid_runtime: approved config unavailable")?,
        // Absent: the project's own name (nothing was stripped). Present: a
        // plain file name only, since it becomes a path under /srv/preview.
        runtime_name: match text_field("runtime_name") {
            None => config.to_string(),
            Some(n)
                if !n.is_empty()
                    && n.len() <= 64
                    && n.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
                    && !n.starts_with('.') =>
            {
                n
            }
            Some(_) => return Err("invalid_runtime: approved config name unavailable".into()),
        },
    })
}

/// A build command is echoed only when it is short and plainly a command.
/// Anything that looks like it could carry a credential is named by key only.
fn echoable_build_command(command: &str) -> bool {
    let lower = command.to_ascii_lowercase();
    command.len() <= 160
        && command
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || " ._/:@+,=-&|;".contains(c))
        && ![
            "token", "secret", "password", "passwd", "apikey", "api_key", "auth",
        ]
        .iter()
        .any(|w| lower.contains(w))
}

/// 1625-6iwd: the configured assets directory is not there (visual-chess:
/// `"assets": {"directory": "./dist"}` with dist/ never built). Say so, name
/// the directory and how to produce it, so the agent builds first.
fn assets_absent(directory: &str, config: &str, build: Option<&str>) -> String {
    let next = match build {
        Some(command) if echoable_build_command(command) => {
            format!("run its build.command first: {command}")
        }
        Some(_) => format!("run the build.command declared in {config} first"),
        None => format!("{config} declares no build.command; build the project first"),
    };
    format!(
        "source_not_found: assets directory {directory} (configured in {config}) does not exist yet; {next}"
    )
}

fn source_mounts(live: &LiveSource, profile: &Profile) -> Result<Vec<String>, String> {
    match profile {
        Profile::Static => {
            // Static compatibility selects a public document tree, never mounts
            // .git/.env/the forge root into a sibling. Assets-only layouts work
            // without a Wrangler config too. A root index is served individually.
            //
            // 1625-6iwd: a root Wrangler config's assets.directory comes FIRST.
            // Static runs no Worker, so its bindings (remote or not) are moot.
            if let [config] = live.configs.as_slice() {
                let parsed = inspect_wrangler_config(live, config)?;
                if let Some(assets) = parsed.assets {
                    let relative = safe_relative(&assets)?;
                    if !source_exists(live, &relative, "-d")? {
                        return Err(assets_absent(&relative, config, parsed.build.as_deref()));
                    }
                    verify_subset(live, &relative)?;
                    return Ok(vec![subset_mount(live, &relative, "/var/www")?]);
                }
            }
            for directory in ["var/html", "public", "dist"] {
                if source_exists(live, directory, "-d")? {
                    verify_subset(live, directory)?;
                    return Ok(vec![subset_mount(live, directory, "/var/www")?]);
                }
            }
            if !source_exists(live, "index.html", "-f")? {
                return Err(NO_SERVABLE_ROOT.into());
            }
            verify_subset(live, "index.html")?;
            // 1788-qlwq slice 11: an app the caller NAMED (app_dir, e.g. a
            // Flutter build/web) is a build output, so it is served whole, as
            // public/ and dist/ are, under the same private-path scan. The
            // project root keeps the narrow list below: source sits beside it.
            if live.app_dir.is_some() {
                verify_tree(live, &format!("/home/forge/src/{}", live.root))?;
                return Ok(vec![format!(
                    "type=volume,source={},target=/var/www,volume-subpath={},readonly=true",
                    live.volume, live.root
                )]);
            }
            let mut mounts = vec![subset_mount(live, "index.html", "/var/www/index.html")?];
            let root = format!("/home/forge/src/{}", live.root);
            let files = podman_at(
                Step::Source,
                &[
                    "exec",
                    &live.forge_id,
                    "find",
                    &root,
                    "-maxdepth",
                    "1",
                    "-type",
                    "f",
                ],
            )?;
            for path in files.lines() {
                let Some(file) = Path::new(path).file_name().and_then(|s| s.to_str()) else {
                    continue;
                };
                if file == "index.html" || file.starts_with('.') {
                    continue;
                }
                let extension = Path::new(file)
                    .extension()
                    .and_then(|s| s.to_str())
                    .unwrap_or("");
                if [
                    "html",
                    "css",
                    "js",
                    "svg",
                    "png",
                    "jpg",
                    "jpeg",
                    "gif",
                    "ico",
                    "webp",
                    "woff",
                    "woff2",
                    "webmanifest",
                ]
                .contains(&extension)
                {
                    verify_subset(live, file)?;
                    mounts.push(subset_mount(live, file, &format!("/var/www/{file}"))?);
                }
            }
            for directory in ["assets", "css", "js", "images"] {
                if source_exists(live, directory, "-d")? {
                    verify_subset(live, directory)?;
                    mounts.push(subset_mount(
                        live,
                        directory,
                        &format!("/var/www/{directory}"),
                    )?);
                }
            }
            Ok(mounts)
        }
        Profile::Wrangler(config) => {
            let parsed = inspect_wrangler_config(live, config)?;
            if parsed.remote {
                return Err(
                    "remote_binding_forbidden: local preview refuses remote bindings".into(),
                );
            }
            let mut mounts = vec![
                format!("approved-config:{}", parsed.raw),
                format!("approved-config-name:{}", parsed.runtime_name),
            ];
            if let Some(assets) = parsed.assets.as_deref() {
                let relative = safe_relative(assets)?;
                if !source_exists(live, &relative, "-d")? {
                    return Err(assets_absent(&relative, config, parsed.build.as_deref()));
                }
                verify_subset(live, &relative)?;
                mounts.push(subset_mount(
                    live,
                    &relative,
                    &format!("/srv/preview/{relative}"),
                )?);
            }
            if let Some(main) = parsed.main.as_deref() {
                let relative = safe_relative(main)?;
                if !source_exists(live, &relative, "-e")? {
                    return Err(format!(
                        "source_not_found: Worker entry {relative} (configured in {config}) does not exist"
                    ));
                }
                let parent = Path::new(&relative)
                    .parent()
                    .and_then(|s| s.to_str())
                    .unwrap_or("");
                // Non-root Worker source directory permits local imports while
                // excluding project-root credentials/config/cache. Root Workers
                // get only the entry file; missing imports fail explicitly.
                let selected = if parent.is_empty() {
                    relative.as_str()
                } else {
                    parent
                };
                verify_subset(live, selected)?;
                if !mounts
                    .iter()
                    .any(|m| m.contains(&format!("volume-subpath={}/{selected},", live.root)))
                {
                    mounts.push(subset_mount(
                        live,
                        selected,
                        &format!("/srv/preview/{selected}"),
                    )?);
                }
            }
            if mounts.len() == 1 {
                return Err("invalid_runtime: no local assets or Worker entrypoint".into());
            }
            Ok(mounts)
        }
    }
}

fn router_dir() -> PathBuf {
    crate::router_dynamic_caddyfile_host_path()
}

pub(crate) fn tls_port() -> Result<u16, String> {
    std::fs::read_to_string(router_dir().join("preview-tls-port"))
        .ok()
        .and_then(|s| s.trim().parse().ok())
        .filter(|p| *p >= 1024)
        .ok_or_else(|| "router_not_ready: TLS listener unavailable".into())
}

/// ORDER 2106-gj2w: the preview TLS port, with the listener brought up when
/// nothing has published through it yet, or the reason it cannot be.
pub(crate) fn ensure_tls_port(project: &str) -> Result<u16, String> {
    tls_port().or_else(|_| {
        ensure_router(project, false)?;
        tls_port()
    })
}

fn url(project: &str) -> Result<String, String> {
    Ok(format!(
        "https://www.{}.localhost:{}",
        host_label(project),
        tls_port()?
    ))
}

/// Order 1763-nc9d: the project's name in every host this module builds:
/// the route subdomain, the leaf's CN/SAN and file names, and the URL. The
/// ONE mapping (tillandsias_browser_mcp::host_label) is the one browser.open's
/// allowlist and the window's resolver rules read, so a mixed-case or
/// underscored name (`DEVxSD_gameJam` → `devxsd-gamejam`) cannot be routed
/// under one spelling and asked for under another. Every entry point refuses
/// an unmappable name in validate_identity first, so the lowercase fallback
/// is never what a router or a leaf is built from.
pub(crate) fn host_label(project: &str) -> String {
    tillandsias_browser_mcp::host_label::project_host_label(project)
        .unwrap_or_else(|_| project.to_ascii_lowercase())
}

/// The router subdomain (`<service>.<label>`) of one of `project`'s services.
fn subdomain(service: &str, project: &str) -> String {
    format!("{service}.{}", host_label(project))
}

fn host_command(args: &[String]) -> Result<(), String> {
    let deadline = Instant::now() + command_budget(Duration::from_secs(15))?;
    let mut child = std::process::Command::new("openssl")
        .args(args)
        .envs(crate::ca_key_store::pass_env())
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .map_err(|_| "router_not_ready: certificate tool unavailable".to_string())?;
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(_)) => return Err("router_not_ready: certificate generation failed".into()),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(20)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("router_not_ready: certificate generation timed out".into());
            }
        }
    }
}

fn certificate_args(
    host: &str,
    crt: &Path,
    csr: &Path,
    key: &Path,
    ca: &Path,
    ext: &Path,
) -> Vec<Vec<String>> {
    vec![
        vec![
            "req".into(),
            "-new".into(),
            "-newkey".into(),
            "rsa:2048".into(),
            "-nodes".into(),
            "-subj".into(),
            format!("/CN={host}"),
            "-keyout".into(),
            key.display().to_string(),
            "-out".into(),
            csr.display().to_string(),
        ],
        vec![
            "x509".into(),
            "-req".into(),
            "-in".into(),
            csr.display().to_string(),
            "-CA".into(),
            ca.join(crate::preview_ca::CRT).display().to_string(),
            "-CAkey".into(),
            ca.join(crate::preview_ca::KEY).display().to_string(),
            "-set_serial".into(),
            format!(
                "{}",
                chrono::Utc::now()
                    .timestamp_nanos_opt()
                    .unwrap_or(1)
                    .unsigned_abs()
            ),
            "-days".into(),
            "7".into(),
            "-extfile".into(),
            ext.display().to_string(),
            "-out".into(),
            crt.display().to_string(),
        ]
        .into_iter()
        // 1898-hyhf: the preview CA key may rest encrypted.
        .chain(crate::ca_key_store::key_in_args())
        .collect(),
    ]
}

/// The services a project's preview leaf names besides `www`: the opt-in
/// toolchains' dev servers (order 1637-5765). Exact names, never a
/// `*.<project>.localhost` wildcard, so the leaf vouches only for hosts the
/// router actually serves for this project.
// 1985-stdu: `comfyui` is the project's studio window (network-limited).
// 2067-uc3k: `studio` is the web-studio lane's window (TLS-only, network-limited).
pub(crate) const DEV_SERVICES: &[&str] = &["flutter", "comfyui", "studio"];

/// Every host the router serves over TLS for `project`: `www` and each dev
/// service. The ONE list: the leaf's subjectAltName and the WebKit window's
/// host map both read it (order 1725-wkfl), so a new dev service cannot be
/// routed and certified yet missing from a window.
pub(crate) fn preview_hosts(project: &str) -> Vec<String> {
    std::iter::once("www")
        .chain(DEV_SERVICES.iter().copied())
        .map(|service| format!("{}.localhost", subdomain(service, project)))
        .collect()
}

/// The leaf's subjectAltName: `www` and every dev service of `project`.
fn preview_san(project: &str) -> String {
    preview_hosts(project)
        .iter()
        .map(|host| format!("DNS:{host}"))
        .collect::<Vec<_>>()
        .join(",")
}

fn prepare_tls(project: &str, ca: &Path) -> Result<(), String> {
    let root = router_dir();
    // Order 1901-bnif: the leaf key is minted, staged and published only on
    // tmpfs; with none, the preview refuses by name.
    let tls = crate::preview_tls_dir()?;
    std::fs::create_dir_all(&tls).map_err(|_| "router_not_ready: TLS directory unavailable")?;
    // The port file stays in the router dir, which may no longer hold the leaves.
    std::fs::create_dir_all(&root).map_err(|_| "router_not_ready: router directory unavailable")?;
    let temporary =
        tempfile::tempdir_in(&tls).map_err(|_| "router_not_ready: TLS staging unavailable")?;
    let host = format!("{}.localhost", subdomain("www", project));
    let crt = temporary.path().join("leaf.crt");
    let key = temporary.path().join("leaf.key");
    let csr = temporary.path().join("leaf.csr");
    let ext = temporary.path().join("leaf.ext");
    let san = preview_san(project);
    std::fs::write(&ext, format!("subjectAltName={san}\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n"))
        .map_err(|_| "router_not_ready: TLS extensions unavailable")?;
    for args in certificate_args(&host, &crt, &csr, &key, ca, &ext) {
        host_command(&args)?;
    }
    // Order 1649-xqet: the router serves the leaf as a FULL CHAIN (leaf, then
    // its CA, the preview CA since 1761-bvyn). A browser.open window trusts the
    // CA through an SPKI pin,
    // and Chromium honours the pin only for a key in the chain the server
    // sends: a leaf-only chain fails with ERR_CERT_AUTHORITY_INVALID (measured
    // 2026-10-12). Pinning the CA rather than the leaf survives leaf rotation.
    let mut chain =
        std::fs::read(&crt).map_err(|_| "router_not_ready: leaf certificate unreadable")?;
    if !chain.ends_with(b"\n") {
        chain.push(b'\n');
    }
    chain.extend(
        std::fs::read(ca.join(crate::preview_ca::CRT))
            .map_err(|_| "router_not_ready: CA certificate unavailable")?,
    );
    std::fs::write(&crt, chain).map_err(|_| "router_not_ready: leaf chain unwritable")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600))
            .map_err(|_| "router_not_ready: leaf key permissions failed")?;
    }
    std::fs::rename(&key, tls.join(format!("{}.key", host_label(project))))
        .map_err(|_| "router_not_ready: leaf key publication failed")?;
    std::fs::rename(&crt, tls.join(format!("{}.crt", host_label(project))))
        .map_err(|_| "router_not_ready: leaf certificate publication failed")?;
    if crate::running_as_root() {
        // 1794-rf3a (b): a rootful guest binds nothing for this port; it is
        // the host tray's loopback listener, a fixed number both ends know.
        let port = tillandsias_control_wire::transport::VM_HOST_PREVIEW_TLS_PORT;
        if tls_port().ok() != Some(port) {
            std::fs::write(root.join("preview-tls-port"), port.to_string())
                .map_err(|_| "router_not_ready: TLS port publication failed")?;
        }
    } else if tls_port().is_err() {
        let port = [18443, 28443, 38443, 48443, 58443]
            .into_iter()
            .find(|p| crate::port_is_available(*p))
            .ok_or("router_not_ready: no available loopback TLS port")?;
        std::fs::write(root.join("preview-tls-port"), port.to_string())
            .map_err(|_| "router_not_ready: TLS port publication failed")?;
    }
    Ok(())
}

fn ensure_router(project: &str, debug: bool) -> Result<PathBuf, String> {
    let _lock = crate::resource_lock::acquire(
        "preview-router",
        command_budget(Duration::from_secs(5))?,
        debug,
    )?;
    // Forge startup owns CA/bootstrap/image provisioning. An MCP operation
    // cannot spend an unbounded bootstrap/build budget after its client exits.
    let ca = PathBuf::from(crate::ca_dir());
    if !ca.join("intermediate.crt").is_file() || !ca.join("intermediate.key").is_file() {
        return Err("router_not_ready: initialize the existing local CA before publication".into());
    }
    // Order 1761-bvyn: preview leaves are signed by the localhost-only preview
    // CA, the one a host browser trusts. A publish mints it only when missing
    // or expired; launch renews it inside the 60-day margin.
    let preview = crate::preview_ca::ensure(0)?;
    prepare_tls(project, &preview)?;
    // Not verified yet (a fresh machine: launch ran before the router image
    // that carries certutil existed): retry the user-scope install off this
    // path, which never waits for it.
    crate::host_trust::retry_in_background(debug);
    let mut http_port = None;
    // launch-images-ok: publish_local refuses router_not_ready rather than build;
    // the forge launch serving this call ensured the router (EnclaveForProject).
    let mut router_image = crate::versioned_image_tag("router", crate::VERSION.trim());
    let mut running = false;
    if let Some(row) = inspect("tillandsias-router")? {
        // Adding a listener must not roll a newer shared router back to this
        // checkout's older VERSION. Retain its current managed image identity.
        if let Some(image) = row["ImageName"].as_str().filter(|s| !s.is_empty()) {
            router_image = image.to_string();
        }
        http_port = row["HostConfig"]["PortBindings"]["8080/tcp"]
            .as_array()
            .and_then(|p| p.first())
            .and_then(|p| p["HostPort"].as_str())
            .and_then(|p| p.parse::<u16>().ok());
        if !router_serves_preview(crate::running_as_root(), &row, tls_port()?) {
            podman_at(Step::Router, &["rm", "--force", "tillandsias-router"])?;
        } else {
            running = row["State"]["Status"] == "running";
        }
    }
    if !running {
        podman_at(Step::Router, &["image", "exists", &router_image]).map_err(
            |_| "router_not_ready: managed router image must be initialized before publication",
        )?;
        let port = http_port
            .map(Ok)
            .unwrap_or_else(|| crate::select_router_host_port(None, debug))?;
        let args = crate::build_router_run_args(&ca, &router_image, port);
        let mut command = vec!["run"];
        command.extend(args.iter().map(String::as_str));
        podman_at(Step::Router, &command)?;
    }
    Ok(preview)
}

/// ORDER 1762-bano: the projects whose preview leaf in `tls_dir` stays valid for
/// less than `margin_secs` (an unreadable leaf counts as due). The leaf lives
/// 7 days and is re-issued on every publish; a preview left running longer
/// than that without a republish would otherwise serve an expired leaf.
#[cfg(feature = "tray")]
pub(crate) fn preview_leaves_due(tls_dir: &Path, ca_dir: &Path, margin_secs: u64) -> Vec<String> {
    let mut due = Vec::new();
    let Ok(entries) = std::fs::read_dir(tls_dir) else {
        return due;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("crt") {
            continue;
        }
        let Some(project) = path.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        // 1761-bvyn: a leaf signed by an older preview CA, or by the enclave
        // CA before this order, is due too, so a rotation re-issues it.
        if !crate::cert_valid_for(&path, margin_secs)
            || !crate::preview_ca::issued_leaf(ca_dir, &path)
        {
            due.push(project.to_string());
        }
    }
    due.sort();
    due
}

/// ORDER 1762-bano: re-issue every preview leaf within `margin_secs` of its
/// notAfter under the unchanged CA, then reload a running router so it serves
/// them. Silent by design (operator ruling 2026-10-17): the CA does not change,
/// so nothing that is running loses trust. Returns the renewed projects.
#[cfg(feature = "tray")]
pub(crate) fn renew_expiring_preview_leaves(margin_secs: u64) -> Result<Vec<String>, String> {
    let ca = crate::preview_ca::ensure(0)?;
    let due = preview_leaves_due(&crate::preview_tls_dir()?, &ca, margin_secs);
    if due.is_empty() {
        return Ok(due);
    }
    for project in &due {
        prepare_tls(project, &ca)?;
    }
    let running =
        inspect("tillandsias-router")?.is_some_and(|row| row["State"]["Status"] == "running");
    if running {
        strict_reload()?;
    }
    Ok(due)
}

#[cfg(test)]
pub(crate) fn strict_reload_for_test() -> Result<(), String> {
    strict_reload()
}

fn strict_reload() -> Result<(), String> {
    // 2768-4gjf: never a live router from a test.
    #[cfg(test)]
    if let Some(why) = crate::refuse_unseamed_router_reload() {
        return Err(why);
    }
    podman_at(
        Step::Router,
        &[
            "exec",
            "tillandsias-router",
            "/usr/local/bin/router-reload.sh",
        ],
    )
    .map(|_| ())
    .map_err(|_| "router_not_ready: Caddy rejected or could not reload configuration".into())
}

/// 1637-5765: route `<service>.<project>` to a toolchain dev server (Flutter's
/// `run -d web-server`) for one session, over plain HTTP: the preview TLS leaf
/// is issued for `www.<project>` only. Returns the URL a browser opens.
pub(crate) fn add_dev_route(
    service: &str,
    project: &str,
    upstream: &str,
    port: u16,
    debug: bool,
) -> Result<String, String> {
    // A browser.open window reaches its project over TLS only (1651-5t7n), so
    // the dev server gets the preview listener too: the router is up with its
    // :8443 binding and the project's leaf names this service, even when the
    // project never published a www preview (an empty project).
    ensure_router(project, debug)?;
    let _lock = crate::resource_lock::acquire(
        "preview-router",
        command_budget(Duration::from_secs(5))?,
        debug,
    )?;
    let mut route = crate::RouterRoute::public_service(subdomain(service, project), upstream, port);
    route.preview_tls = true;
    let mut routes = read_routes(debug)?;
    routes.retain(|r| r.subdomain != route.subdomain);
    routes.push(route);
    crate::write_router_routes(&routes, debug)?;
    strict_reload()?;
    dev_url(service, project)
}

/// ORDER 1985-stdu: route `<service>.<project>` over the preview TLS listener
/// to `upstream:port`, served ONLY to callers in `cidr` (the project's studio
/// network). Every other caller, on either listener, gets 403. Returns the URL
/// a browser opens.
pub(crate) fn add_network_limited_route(
    service: &str,
    project: &str,
    upstream: &str,
    port: u16,
    cidr: &str,
    debug: bool,
) -> Result<String, String> {
    limited_route(service, project, upstream, port, cidr, false, debug)
}

/// ORDER 2067-uc3k: the web-studio lane's window, `studio.<project>`.
/// Operator ruling 2026-11-10: "Full https only, and nothing required from the
/// user at runtime". So it is served on the preview TLS listener ONLY (no
/// plain :8080 site, no OTP gate), to callers in `cidr` (the project's studio
/// network: the router, and each browser.open window's forwarder) and to no
/// one else. It replaces the OTP route the `--studio` lane used to hold under
/// the same name. Returns the window URL.
pub(crate) fn add_studio_route(
    project: &str,
    upstream: &str,
    port: u16,
    cidr: &str,
    debug: bool,
) -> Result<String, String> {
    limited_route(STUDIO_SERVICE, project, upstream, port, cidr, true, debug)
}

/// 2067-uc3k: the router service the web-studio window is served under.
pub(crate) const STUDIO_SERVICE: &str = "studio";

/// 2067-uc3k: the studio window's URL on the preview TLS listener `port`.
pub(crate) fn studio_url_on(project: &str, port: u16) -> String {
    format!(
        "https://{}.localhost:{port}/",
        subdomain(STUDIO_SERVICE, project)
    )
}

/// 2067-uc3k: whether the studio route of `project` is in the router's table
/// AND its upstream answers, asked from INSIDE the router (the route admits
/// only the project's network, so a host-side probe would get 403 by design).
/// Any status 200..499 counts: the studio front answers, whatever the path.
pub(crate) fn studio_answers(project: &str) -> bool {
    let sub = subdomain(STUDIO_SERVICE, project);
    let Some(route) = read_routes(false)
        .unwrap_or_default()
        .into_iter()
        .find(|r| r.subdomain == sub && r.preview_tls && r.tls_only)
    else {
        return false;
    };
    let endpoint = format!("http://{}:{}/", route.upstream_host, route.port);
    podman_at(
        Step::Ready,
        &[
            "exec",
            "tillandsias-router",
            "curl",
            "--noproxy",
            "*",
            "-s",
            "-o",
            "/dev/null",
            "--max-time",
            "2",
            "-w",
            "%{http_code}",
            &endpoint,
        ],
    )
    .ok()
    .and_then(|code| code.trim().parse::<u16>().ok())
    .is_some_and(|c| (200..500).contains(&c))
}

fn limited_route(
    service: &str,
    project: &str,
    upstream: &str,
    port: u16,
    cidr: &str,
    tls_only: bool,
    debug: bool,
) -> Result<String, String> {
    ensure_router(project, debug)?;
    let _lock = crate::resource_lock::acquire(
        "preview-router",
        command_budget(Duration::from_secs(5))?,
        debug,
    )?;
    let mut route = crate::RouterRoute::public_service(subdomain(service, project), upstream, port);
    route.preview_tls = true;
    route.allow_cidr = Some(cidr.to_string());
    route.tls_only = tls_only;
    let mut routes = read_routes(debug)?;
    routes.retain(|r| r.subdomain != route.subdomain);
    routes.push(route);
    crate::write_router_routes(&routes, debug)?;
    strict_reload()?;
    dev_url(service, project)
}

/// 1788-qlwq slice 10: every route a browser window can load, as
/// `<service>.<project>.localhost:<preview TLS port>`, read from the router's
/// route table (the tray state the browser-routing-allowlist spec names).
/// Empty when the table or the TLS listener is unavailable.
pub(crate) fn browser_routed_hosts() -> Vec<String> {
    let Ok(port) = tls_port() else {
        return Vec::new();
    };
    read_routes(false)
        .unwrap_or_default()
        .into_iter()
        .filter(|r| r.preview_tls)
        .map(|r| format!("{}.localhost:{port}", r.subdomain))
        .collect()
}

/// The URL a dev server is opened at: https on the preview listener, the
/// only scheme a browser.open window loads (order 1637-5765).
fn dev_url(service: &str, project: &str) -> Result<String, String> {
    Ok(format!(
        "https://{}.localhost:{}/",
        subdomain(service, project),
        tls_port()?
    ))
}

/// Remove the session's route, only while it still points at `upstream`: a
/// newer session for the same lane replaced it and owns it now.
pub(crate) fn remove_dev_route(
    service: &str,
    project: &str,
    upstream: &str,
    debug: bool,
) -> Result<(), String> {
    let _lock = crate::resource_lock::acquire(
        "preview-router",
        command_budget(Duration::from_secs(5))?,
        debug,
    )?;
    let subdomain = subdomain(service, project);
    let mut routes = read_routes(debug)?;
    let count = routes.len();
    routes.retain(|r| !(r.subdomain == subdomain && r.upstream_host == upstream));
    if count != routes.len() {
        crate::write_router_routes(&routes, debug)?;
        strict_reload()?;
    }
    Ok(())
}

fn read_routes(debug: bool) -> Result<Vec<crate::RouterRoute>, String> {
    let path = crate::router_route_registry_path();
    if path.exists() {
        let text = std::fs::read_to_string(path)
            .map_err(|_| "router_not_ready: route registry unreadable")?;
        return serde_json::from_str(&text).map_err(|_| {
            "router_not_ready: malformed route registry; preserving unrelated routes".into()
        });
    }
    crate::read_router_routes(debug)
}

/// The router's TLS listener inside the container (the `:8443` site address).
const ROUTER_TLS_CONTAINER_PORT: u16 = 8443;

/// Where the readiness probe dials the router (order 1794-rf3a).
///
/// The tillandsias-enclave network is `--internal`. Under ROOTFUL podman
/// (netavark: the macOS and Windows guests, where headless runs as root) a
/// host-port publish into an internal network is silently dead: measured on
/// the v56.10.18.1 macOS guest, `-p 127.0.0.1:28081:8080` on an internal
/// network timed out while the same image on a bridge answered, and `podman
/// ps` listed both. The guest itself sits on the enclave bridge, so a rootful
/// probe dials the router's enclave address at its container port. ROOTLESS
/// podman (a Linux host; netavark + pasta) does forward that publish (measured
/// on macuahuitl), and there the enclave address is inside podman's own
/// network namespace, out of reach, so the loopback publish stays.
pub(crate) fn probe_endpoint(
    rootful: bool,
    router_enclave_ip: Option<std::net::IpAddr>,
    tls_port: u16,
) -> Result<std::net::SocketAddr, String> {
    if rootful {
        let ip = router_enclave_ip
            .ok_or("router_not_ready: the router has no address on the enclave network")?;
        return Ok(std::net::SocketAddr::new(ip, ROUTER_TLS_CONTAINER_PORT));
    }
    Ok(std::net::SocketAddr::from(([127, 0, 0, 1], tls_port)))
}

/// Where the guest's preview relay (order 1794-rf3a (b)) carries a host
/// browser's connection: the same address the readiness probe dials.
#[cfg(feature = "listen-vsock")]
pub(crate) fn preview_relay_target() -> Result<std::net::SocketAddr, String> {
    let rootful = crate::running_as_root();
    if rootful {
        // The resident guest service need not share the forge launch's
        // runtime dir, so a rootful relay does not read the port file: it
        // dials the router's enclave address, and the loopback port is unused.
        let enclave_ip = inspect("tillandsias-router")?
            .as_ref()
            .and_then(router_enclave_ip);
        let unused = tillandsias_control_wire::transport::VM_HOST_PREVIEW_TLS_PORT;
        return probe_endpoint(true, enclave_ip, unused);
    }
    probe_endpoint(false, None, tls_port()?)
}

/// Whether a running router serves this guest's preview listener (order
/// 1794-rf3a (b)). Rootless: the loopback publish at the preview port, which
/// is only ever added together with the leaf mount. Rootful: that publish is
/// dead (see [`probe_endpoint`]) and is no longer made, so the router must
/// carry the leaf mount and no 8443 publish; a router started before the
/// first publish has neither and is replaced.
pub(crate) fn router_serves_preview(rootful: bool, row: &Value, tls_port: u16) -> bool {
    let bindings = &row["HostConfig"]["PortBindings"]["8443/tcp"];
    if !rootful {
        let expected = tls_port.to_string();
        return bindings.as_array().is_some_and(|ports| {
            ports
                .iter()
                .any(|p| p["HostIp"] == "127.0.0.1" && p["HostPort"] == expected)
        });
    }
    let published = bindings.as_array().is_some_and(|ports| !ports.is_empty());
    let mounted = row["Mounts"].as_array().is_some_and(|mounts| {
        mounts
            .iter()
            .any(|m| m["Destination"] == crate::PREVIEW_LEAF_MOUNT)
    });
    mounted && !published
}

/// The router's address on the enclave network, from its `podman inspect` row.
pub(crate) fn router_enclave_ip(row: &Value) -> Option<std::net::IpAddr> {
    row["NetworkSettings"]["Networks"][crate::ENCLAVE_NET]["IPAddress"]
        .as_str()
        .and_then(|ip| ip.parse().ok())
}

/// Why a probe request failed, in words a refusal can carry.
fn probe_error_class(e: &reqwest::Error) -> &'static str {
    if e.is_timeout() {
        "timed out"
    } else if e.is_connect() {
        "could not connect"
    } else if e.is_request() {
        "TLS or request error"
    } else {
        "failed"
    }
}

/// What the readiness probe asks for, and what a client asks for: the `www`
/// host of `project` (order 1935-svxq). ONE value serves as the URL host,
/// the SNI and the certificate name the probe verifies against. It is
/// `preview_hosts(project)[0]`, the host `url()` names, so the probe cannot
/// pass under a spelling a client never sends.
pub(crate) fn probe_host(project: &str) -> String {
    format!("{}.localhost", subdomain("www", project))
}

/// The probe's target as a client sees it: (host, SNI, TLS port). The
/// probe DIALS the router's own listener (see [`probe_endpoint`]), but it
/// names, verifies and sends SNI for exactly this.
pub(crate) fn probe_target(project: &str, tls_port: u16) -> (String, String, u16) {
    let host = probe_host(project);
    (host.clone(), host, tls_port)
}

async fn probe_route(project: &str, ca: &Path) -> Result<(), String> {
    let route = read_routes(false)?
        .into_iter()
        .find(|r| r.subdomain == subdomain("www", project) && r.public && r.preview_tls)
        .ok_or("router_not_ready: preview route is absent")?;
    let cert = std::fs::read(ca.join(crate::preview_ca::CRT))
        .map_err(|_| "router_not_ready: CA certificate unavailable")?;
    let cert = reqwest::Certificate::from_pem(&cert)
        .map_err(|_| "router_not_ready: invalid CA certificate")?;
    let rootful = crate::running_as_root();
    let enclave_ip = if rootful {
        inspect("tillandsias-router")?
            .as_ref()
            .and_then(router_enclave_ip)
    } else {
        None
    };
    let dial = probe_endpoint(rootful, enclave_ip, tls_port()?)?;
    // reqwest ignores the port of a `resolve` override and dials the URL's
    // port, so the URL carries the dialed port. The exact hostname still
    // drives SNI and verification against the preview CA.
    let (host, sni, port) = probe_target(project, dial.port());
    // Order 1935-svxq: a browser.open window reaches the router only through
    // the SNI forwarder; the probe dials the router directly, so it is held
    // to the forwarder's rule here, and cannot say "serving" for a host the
    // forwarder would refuse.
    if !crate::browser_open::forwarder_admits_sni(
        &crate::browser_open::forwarder_project(project),
        &sni,
    ) {
        return Err(format!(
            "router_not_ready: the window forwarder would refuse SNI {sni} for project '{project}'"
        ));
    }
    let client = reqwest::Client::builder()
        .no_proxy()
        .add_root_certificate(cert)
        .resolve(&sni, dial)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(command_budget(Duration::from_secs(2))?)
        .build()
        .map_err(|_| "router_not_ready: TLS verifier unavailable")?;
    let response = client
        .get(format!("https://{host}:{port}/"))
        .send()
        .await
        .map_err(|e| {
            format!(
                "router_not_ready: exact-hostname CA-verified HTTPS probe failed ({} dialing {dial})",
                probe_error_class(&e)
            )
        })?;
    if response.status().is_server_error() {
        return Err("router_not_ready: HTTPS upstream unhealthy".into());
    }
    if response
        .headers()
        .get("X-Tillandsias-Preview")
        .and_then(|h| h.to_str().ok())
        != Some(route.upstream_host.as_str())
    {
        return Err("router_not_ready: effective HTTPS configuration is stale".into());
    }
    Ok(())
}

async fn ready_backend(name: &str) -> Result<(), String> {
    RPC_DEADLINE
        .scope(
            Instant::now() + command_budget(Duration::from_secs(30))?,
            ready_backend_inner(name),
        )
        .await
}

async fn ready_backend_inner(name: &str) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_secs(30);
    while Instant::now() < deadline {
        let Some(row) = inspect(name)? else {
            return Err("runtime_not_ready: preview disappeared".into());
        };
        if row["State"]["Status"] != "running" {
            // Surface the guard's stable refusal without returning config/log
            // contents. Every other failed start remains runtime_not_ready.
            // 1766-qpvb: read BOTH streams (wrangler reports on stderr), and
            // keep the tail: the candidate is removed next, and with it the
            // only record of why it stopped.
            let tail = podman_output(&["logs", "--tail", "20", name])
                .ok()
                .map(|out| {
                    let mut text = String::from_utf8_lossy(&out.stdout).into_owned();
                    text.push_str(&String::from_utf8_lossy(&out.stderr));
                    text
                })
                .unwrap_or_default();
            if tail.contains("remote_binding_forbidden") {
                return Err(
                    "remote_binding_forbidden: local preview refuses remote bindings".into(),
                );
            }
            let code = row["State"]["ExitCode"].as_i64().unwrap_or(-1);
            keep_exit_tail(name, code, tail);
            return Err(format!(
                "runtime_exited: managed runtime exited with code {code} during startup; service_logs shows its last lines"
            ));
        }
        let endpoint = format!("http://{name}:8080/");
        if let Ok(code) = podman_at(
            Step::Ready,
            &[
                "exec",
                "tillandsias-router",
                "curl",
                "--noproxy",
                "*",
                "-s",
                "-o",
                "/dev/null",
                "--max-time",
                "2",
                "-w",
                "%{http_code}",
                &endpoint,
            ],
        ) && code
            .trim()
            .parse::<u16>()
            .is_ok_and(|c| (200..500).contains(&c))
        {
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    Err("runtime_not_ready: preview did not become ready within 30 seconds".into())
}

fn remove_route(project: &str, debug: bool) -> Result<(), String> {
    let mut routes = read_routes(debug)?;
    let subdomain = subdomain("www", project);
    let count = routes.len();
    routes.retain(|r| r.subdomain != subdomain);
    if count != routes.len() {
        crate::write_router_routes(&routes, debug)?;
    }
    // Reconcile effective Caddy state even if an earlier failed reload already
    // removed the desired row. An absent router cannot retain an active route.
    if inspect("tillandsias-router")?.is_some() {
        strict_reload()?;
    }
    Ok(())
}

async fn publish_locked(
    project: &str,
    instance: &str,
    runtime: &str,
    app_dir: Option<&str>,
    debug: bool,
) -> Result<Value, String> {
    let live = resolve_live(project, instance, app_dir)?;
    let profile = select_profile(runtime, &live.configs)?;
    let name = format!("tillandsias-{project}-web");
    let old = inspect(&name)?;
    check_owner(old.as_ref(), instance, Some(&live.forge_id))?;
    // Resolve source/profile/image/TLS before touching the previous runtime.
    // 1625-un54: a missing profile image is BUILT here, host-side and bounded,
    // instead of refused with an init step nothing ever ran. The build spends
    // its own budget; the rest of the publish keeps what it had left.
    let remaining = RPC_DEADLINE
        .try_with(|deadline| deadline.saturating_duration_since(Instant::now()))
        .unwrap_or(PUBLISH_BUDGET);
    ensure_profile_image(&profile, debug).await?;
    // 1625-6iwd: static reads a root Wrangler config's assets.directory through
    // the pinned Wrangler parser, so that image must exist for static too.
    if let (Profile::Static, [config]) = (&profile, live.configs.as_slice()) {
        ensure_profile_image(&Profile::Wrangler(config.clone()), debug).await?;
    }
    RPC_DEADLINE
        .scope(
            Instant::now() + remaining,
            publish_prepared(project, instance, debug, live, profile, old),
        )
        .await
}

async fn publish_prepared(
    project: &str,
    instance: &str,
    debug: bool,
    live: LiveSource,
    profile: Profile,
    old: Option<Value>,
) -> Result<Value, String> {
    let name = format!("tillandsias-{project}-web");
    let mounts = source_mounts(&live, &profile)?;
    let ca = ensure_router(project, debug)?;
    let candidate = format!(
        "{name}-candidate-{}-{}",
        std::process::id(),
        chrono::Utc::now().timestamp_millis()
    );
    let args = build_local_preview_run_args(&candidate, &live, instance, &profile, &mounts);
    let mut command = vec!["run"];
    command.extend(args.iter().map(String::as_str));
    if let Err(e) = podman_at(Step::Run, &command) {
        let _ = remove_now(&candidate);
        return Err(e);
    }
    if let Err(e) = ready_backend(&candidate).await {
        let _ = remove_now(&candidate);
        return Err(e);
    }
    // Recheck the exact forge launch after candidate startup (PID reuse cannot
    // silently select a different forge). No source copy or commit is involved.
    if inspect(&live.forge_id)?
        .is_none_or(|r| !attributed_forge(&r, &crate::mcp_socket_host_dir(project, Some(instance))))
    {
        let _ = remove_now(&candidate);
        return Err("live_worktree_unavailable: source forge exited during startup".into());
    }
    let mut replacement_installed = false;
    let outcome = async {
        if old.is_some() {
            remove_now(&name)?;
        }
        podman_at(Step::Rename, &["rename", &candidate, &name])?;
        replacement_installed = true;
        let _router_lock = crate::resource_lock::acquire(
            "preview-router",
            command_budget(Duration::from_secs(5))?,
            debug,
        )?;
        // Explicit creation-time DNS alias survives the container rename.
        let mut route =
            crate::RouterRoute::public_service(subdomain("www", project), &candidate, 8080);
        route.preview_tls = true;
        let mut routes = read_routes(debug)?;
        routes.retain(|r| r.subdomain != route.subdomain);
        routes.push(route);
        crate::write_router_routes(&routes, debug)?;
        strict_reload()?;
        probe_route(project, &ca).await?;
        Ok(result(
            "running",
            Some(profile.name()),
            Some(&url(project)?),
            true,
            "",
        ))
    }
    .await;
    if outcome.is_err() {
        let _ = remove_now(&candidate);
        if replacement_installed {
            let _ = remove_now(&name);
        }
        let _lock = crate::resource_lock::acquire(
            "preview-router",
            command_budget(Duration::from_secs(5))?,
            debug,
        )?;
        if replacement_installed || inspect(&name)?.is_none() {
            remove_route(project, debug)?;
        }
    } else {
        watch_source_lifetime(
            project.to_string(),
            instance.to_string(),
            live.forge_id,
            live.volume,
            live.generation,
        );
    }
    outcome
}

/// 1625-6iwd: the last failed publish/reload of each lane, for service_status.
/// In memory: it belongs to the process serving that lane's MCP socket.
static LAST_FAILURE: std::sync::Mutex<std::collections::BTreeMap<(String, String), Value>> =
    std::sync::Mutex::new(std::collections::BTreeMap::new());

/// Who can act on a reason: the host by retrying, the agent by changing the
/// project, or the operator. And which step/class it belongs to.
fn classify_failure(reason: &str) -> (&'static str, &'static str, &'static str) {
    if let Some(rest) = reason.strip_prefix("runtime_unavailable: podman failed at step ") {
        let step = [
            Step::List,
            Step::Inspect,
            Step::Image,
            Step::Source,
            Step::Router,
            Step::Run,
            Step::Remove,
            Step::Rename,
            Step::Logs,
            Step::Ready,
        ]
        .into_iter()
        .find(|s| rest.starts_with(&format!("{} (", s.name())))
        .map(Step::name)
        .unwrap_or("publish");
        let (class, remedy) = if rest.ends_with("(transport)") {
            ("transport", "host-retry")
        } else if rest.ends_with("(timeout)") {
            ("timeout", "host-retry")
        } else {
            ("exit", "operator")
        };
        return (step, class, remedy);
    }
    let head = reason.split(':').next().unwrap_or("");
    match head {
        "source_not_found" => ("source", "absent", "agent"),
        "invalid_runtime" | "remote_binding_forbidden" => ("source", "exit", "agent"),
        "live_worktree_unavailable"
            if reason.contains("symlink")
                || reason.contains("private paths")
                || reason.contains("escapes") =>
        {
            ("source", "exit", "agent")
        }
        "live_worktree_unavailable" => ("source", "exit", "operator"),
        "router_not_ready" => ("router", "exit", "operator"),
        "runtime_not_ready" if reason.contains("image still building") => {
            ("image", "timeout", "host-retry")
        }
        "runtime_not_ready" => ("ready", "timeout", "host-retry"),
        // 1766-qpvb: the runtime ran and stopped itself; retrying the same
        // source gives the same exit.
        "runtime_exited" => ("ready", "exit", "agent"),
        "runtime_unavailable" if reason.contains("image build failed") => {
            ("image", "exit", "operator")
        }
        _ => ("publish", "exit", "operator"),
    }
}

fn record_outcome(project: &str, instance: &str, outcome: &Result<Value, String>) {
    let key = (project.to_string(), instance.to_string());
    let Ok(mut failures) = LAST_FAILURE.lock() else {
        return;
    };
    match outcome {
        Ok(_) => {
            failures.remove(&key);
        }
        Err(reason) => {
            let (step, class, remedy) = classify_failure(reason);
            let mut failure = json!({
                "step": step, "class": class, "reason": reason,
                "at": chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
                "remedy": remedy,
            });
            if reason.starts_with("runtime_exited")
                && let Some((code, tail)) = take_exit_tail(project)
            {
                failure["exit_code"] = json!(code);
                failure[LOG_TAIL] = json!(tail);
            }
            failures.insert(key, failure);
        }
    }
}

/// 1766-qpvb: the output of a candidate that exited during startup, by
/// project, until its publish records the failure. The candidate is removed
/// right after, so this is the only copy; it is served only to the owning
/// lane by service_logs, exactly as a running preview's logs are.
static EXIT_TAILS: std::sync::Mutex<std::collections::BTreeMap<String, (i64, String)>> =
    std::sync::Mutex::new(std::collections::BTreeMap::new());

/// The failure-record field holding that output; never shown by status.
const LOG_TAIL: &str = "log_tail";

/// "tillandsias-<project>-web-candidate-…" → "<project>".
fn candidate_project(name: &str) -> Option<&str> {
    name.strip_prefix("tillandsias-")?
        .split_once("-web-candidate-")
        .map(|(project, _)| project)
}

fn keep_exit_tail(candidate: &str, code: i64, mut tail: String) {
    let Some(project) = candidate_project(candidate) else {
        return;
    };
    if tail.len() > LOG_BYTES_MAX {
        let mut cut = tail.len() - LOG_BYTES_MAX;
        while !tail.is_char_boundary(cut) {
            cut += 1;
        }
        tail = tail.split_off(cut);
    }
    if let Ok(mut tails) = EXIT_TAILS.lock() {
        tails.insert(project.to_string(), (code, tail));
    }
}

fn take_exit_tail(project: &str) -> Option<(i64, String)> {
    EXIT_TAILS.lock().ok()?.remove(project)
}

fn last_failure(project: &str, instance: &str) -> Option<Value> {
    LAST_FAILURE
        .lock()
        .ok()?
        .get(&(project.to_string(), instance.to_string()))
        .cloned()
}

/// `app_dir` (order 1667-6rtp) publishes an app whose wrangler config and
/// build output live in a project subdirectory; None publishes the root.
pub(crate) async fn publish(
    project: &str,
    instance: &str,
    runtime: &str,
    app_dir: Option<&str>,
    debug: bool,
) -> Result<Value, String> {
    let outcome = RPC_DEADLINE
        .scope(
            Instant::now() + PUBLISH_BUDGET,
            publish_inner(project, instance, runtime, app_dir, debug),
        )
        .await;
    record_outcome(project, instance, &outcome);
    outcome
}

pub(crate) async fn status(project: &str, instance: &str) -> Result<Value, String> {
    let mut value = RPC_DEADLINE
        .scope(
            Instant::now() + Duration::from_secs(30),
            status_inner(project, instance),
        )
        .await?;
    // 1625-6iwd: a failed publish leaves no container, so status used to say
    // nothing. Report the last failure: step, class, reason, time, remedy.
    if let Some(mut failure) = last_failure(project, instance) {
        // 1723-2fiq: after a failed reload, say whether the previous preview
        // is still the one being served.
        failure["previous_preview_serving"] = value["serving"].clone();
        if let Some(map) = failure.as_object_mut() {
            map.remove(LOG_TAIL);
        }
        value["last_failure"] = failure;
    }
    Ok(value)
}

pub(crate) async fn stop(project: &str, instance: &str, debug: bool) -> Result<Value, String> {
    RPC_DEADLINE
        .scope(
            Instant::now() + Duration::from_secs(30),
            stop_inner(project, instance, debug),
        )
        .await
}

pub(crate) async fn reload(project: &str, instance: &str, debug: bool) -> Result<Value, String> {
    let outcome = RPC_DEADLINE
        .scope(
            Instant::now() + PUBLISH_BUDGET,
            reload_inner(project, instance, debug),
        )
        .await;
    record_outcome(project, instance, &outcome);
    outcome
}

async fn publish_inner(
    project: &str,
    instance: &str,
    runtime: &str,
    app_dir: Option<&str>,
    debug: bool,
) -> Result<Value, String> {
    // An invalid app directory (1667-6rtp) is a fact about the request alone,
    // so it is refused first, before identity, profile or any mutation.
    let app_dir = app_dir.map(validate_app_dir).transpose()?;
    validate_identity(project, instance)?;
    // Reject invalid profile before any runtime or router mutation.
    if !["auto", "static", "wrangler"].contains(&runtime) {
        return Err("invalid_runtime: expected auto, static or wrangler".into());
    }
    if !crate::runtime_phase::container_mutations_allowed() {
        return Err(crate::runtime_phase::refusal("publish local preview"));
    }
    let _lock = crate::resource_lock::acquire(
        &format!("preview-{project}"),
        command_budget(Duration::from_secs(5))?,
        debug,
    )?;
    publish_locked(project, instance, runtime, app_dir.as_deref(), debug).await
}

async fn status_inner(project: &str, instance: &str) -> Result<Value, String> {
    validate_identity(project, instance)?;
    let row = match inspect(&format!("tillandsias-{project}-web")) {
        Ok(Some(row)) => row,
        Ok(None) => return Ok(result("stopped", None, None, false, "")),
        Err(reason) => return Ok(result("unknown", None, None, false, &reason)),
    };
    let runtime = label(&row, PROFILE);
    if check_owner(Some(&row), instance, None).is_err() {
        return Ok(result(
            "unknown",
            Some(runtime),
            None,
            false,
            "lane_conflict: preview is owned by another lane",
        ));
    }
    let state = match row["State"]["Status"].as_str() {
        Some("running") => "running",
        Some("created") => "starting",
        Some("exited" | "dead") => "failed",
        Some("stopped") => "stopped",
        _ => "unknown",
    };
    let ca = crate::preview_ca::dir();
    let ready = state == "running" && probe_route(project, &ca).await.is_ok();
    let preview_url = url(project).ok();
    // 1723-2fiq: `serving` (in every result) is the one readiness signal an
    // agent can branch on: the route answered end to end against the CA.
    Ok(result(
        state,
        Some(runtime),
        preview_url.as_deref(),
        ready,
        if ready {
            ""
        } else if state == "failed" {
            "not_serving: the preview exited; service_reload recreates it, service_logs shows why it stopped"
        } else {
            "router_not_ready: HTTPS route is not verified ready"
        },
    ))
}

/// The most log lines `service_logs` returns, and the default.
const LOG_LINES_MAX: u32 = 500;
pub(crate) const LOG_LINES_DEFAULT: u32 = 100;
/// The byte cap on returned logs; the tail is kept.
const LOG_BYTES_MAX: usize = 64 * 1024;

/// 1723-2fiq: the preview's own output, for the lane that owns it. A preview
/// that died used to leave the agent nothing to read.
pub(crate) async fn logs(project: &str, instance: &str, lines: u32) -> Result<Value, String> {
    RPC_DEADLINE
        .scope(
            Instant::now() + Duration::from_secs(15),
            logs_inner(project, instance, lines),
        )
        .await
}

async fn logs_inner(project: &str, instance: &str, lines: u32) -> Result<Value, String> {
    validate_identity(project, instance)?;
    let name = format!("tillandsias-{project}-web");
    let Some(row) = inspect(&name)? else {
        // 1766-qpvb: no container, but a start that exited left its output.
        if let Some(failure) = last_failure(project, instance)
            && let Some(tail) = failure[LOG_TAIL].as_str()
        {
            return Ok(json!({
                "state": "exited",
                "exit_code": failure["exit_code"],
                "source": "last_failed_start",
                "at": failure["at"],
                "lines": tail.lines().count(),
                "truncated": false,
                "log": tail,
            }));
        }
        return Err("not_running: no preview container; publish_local first".into());
    };
    check_owner(Some(&row), instance, None)?;
    let lines = lines.clamp(1, LOG_LINES_MAX);
    let tail = lines.to_string();
    let out = podman_output(&["logs", "--tail", &tail, &name])
        .map_err(|class| podman_failure(Step::Logs, class))?;
    if !out.status.success() {
        return Err(podman_failure(Step::Logs, Class::Exit));
    }
    // The server writes to both streams; podman replays them separately.
    let mut text = String::from_utf8_lossy(&out.stdout).into_owned();
    text.push_str(&String::from_utf8_lossy(&out.stderr));
    let truncated = text.len() > LOG_BYTES_MAX;
    if truncated {
        let mut cut = text.len() - LOG_BYTES_MAX;
        while !text.is_char_boundary(cut) {
            cut += 1;
        }
        text = text.split_off(cut);
    }
    Ok(json!({
        "state": row["State"]["Status"],
        "exit_code": row["State"]["ExitCode"],
        "lines": lines,
        "truncated": truncated,
        "log": text,
    }))
}

async fn stop_inner(project: &str, instance: &str, debug: bool) -> Result<Value, String> {
    validate_identity(project, instance)?;
    if !crate::runtime_phase::container_mutations_allowed() {
        return Err(crate::runtime_phase::refusal("stop local preview"));
    }
    let _lock = crate::resource_lock::acquire(
        &format!("preview-{project}"),
        command_budget(Duration::from_secs(5))?,
        debug,
    )?;
    let name = format!("tillandsias-{project}-web");
    let row = inspect(&name)?;
    check_owner(row.as_ref(), instance, None)?;
    if row.is_some() {
        remove_now(&name)?;
    }
    let _router_lock = crate::resource_lock::acquire(
        "preview-router",
        command_budget(Duration::from_secs(5))?,
        debug,
    )?;
    remove_route(project, debug)?;
    Ok(result(
        "stopped",
        row.as_ref().map(|r| label(r, PROFILE)),
        None,
        false,
        "",
    ))
}

async fn reload_inner(project: &str, instance: &str, debug: bool) -> Result<Value, String> {
    validate_identity(project, instance)?;
    if !crate::runtime_phase::container_mutations_allowed() {
        return Err(crate::runtime_phase::refusal("reload local preview"));
    }
    let _lock = crate::resource_lock::acquire(
        &format!("preview-{project}"),
        command_budget(Duration::from_secs(5))?,
        debug,
    )?;
    let row = inspect(&format!("tillandsias-{project}-web"))?
        .ok_or("not_running: no preview to reload")?;
    check_owner(Some(&row), instance, None)?;
    // 1723-2fiq: a preview that died is RECREATED from its recorded profile
    // and app directory, the same as a running one is replaced. It used to
    // answer not_running, and once a preview died the agent had no way back.
    let runtime = label(&row, PROFILE);
    if !["static", "wrangler"].contains(&runtime) {
        return Err("invalid_runtime: recorded profile is unavailable".into());
    }
    // Republish the same app (1667-6rtp); the label is re-validated, never trusted.
    let app_dir = match label(&row, APP_DIR) {
        "" => None,
        dir => Some(validate_app_dir(dir)?),
    };
    publish_locked(project, instance, runtime, app_dir.as_deref(), debug)
        .await
        .map_err(|e| explain_reload_app_dir(e, app_dir.as_deref()))
}

/// Order 2065-pu7j: reload republishes the app_dir RECORDED when the preview
/// started. When that directory has since been deleted (a Flutter clean, a
/// removed worktree), the bare "not a directory" refusal read as if the
/// agent had passed a bad argument to reload, which takes none. Name the
/// recorded directory and the way out. The `invalid_app_dir: ` prefix is kept.
fn explain_reload_app_dir(err: String, recorded: Option<&str>) -> String {
    match recorded {
        Some(dir) if err.starts_with("invalid_app_dir: ") => format!(
            "{err}. preview.reload republishes the app_dir this preview was started with ({dir:?}), \
             and that directory is gone; rebuild it, or call preview.start with the current app_dir \
             (omit app_dir to publish the project root)"
        ),
        _ => err,
    }
}

/// Called only after the launcher proves no forge remains for this lane. This
/// also releases sibling volume-subpath mounts before the RAM source disappears.
pub(crate) fn cleanup_departed_lane(
    project: &str,
    instance: &str,
    debug: bool,
) -> Result<(), String> {
    let _lock = crate::resource_lock::acquire(
        &format!("preview-{project}"),
        Duration::from_secs(120),
        debug,
    )?;
    let name = format!("tillandsias-{project}-web");
    if let Some(row) = inspect(&name)? {
        if label(&row, OWNER) != instance {
            return Ok(());
        }
        remove_now(&name)?;
    }
    let _router_lock =
        crate::resource_lock::acquire("preview-router", Duration::from_secs(120), debug)?;
    remove_route(project, debug)
}

fn watch_source_lifetime(
    project: String,
    instance: String,
    forge_id: String,
    volume: String,
    generation: String,
) {
    std::thread::spawn(move || {
        loop {
            std::thread::sleep(Duration::from_secs(2));
            let Ok(text) = podman_at(Step::List, &["ps", "--no-trunc", "--format", "{{.ID}}"])
            else {
                continue;
            };
            if text.lines().any(|id| id == forge_id) {
                continue;
            }
            let Ok(_source) =
                crate::resource_lock::acquire(&volume, Duration::from_secs(120), false)
            else {
                continue;
            };
            // Another forge may have replaced this launch. Never delete its
            // preview/source; old launch ownership is checked under the lock.
            let Ok(_lock) = crate::resource_lock::acquire(
                &format!("preview-{project}"),
                Duration::from_secs(120),
                false,
            ) else {
                continue;
            };
            let name = format!("tillandsias-{project}-web");
            match inspect(&name) {
                Ok(Some(row))
                    if label(&row, OWNER) == instance && label(&row, FORGE) == forge_id =>
                {
                    if remove_now(&name).is_err() {
                        continue;
                    }
                }
                Ok(Some(_)) => break, // a replacement owns this project now
                Ok(None) => {}
                Err(_) => continue,
            }
            let Ok(_router) =
                crate::resource_lock::acquire("preview-router", Duration::from_secs(5), false)
            else {
                continue;
            };
            if remove_route(&project, false).is_err() {
                continue;
            }
            let Ok(volumes) = podman_at(Step::Source, &["volume", "ls", "--format", "{{.Name}}"])
            else {
                continue;
            };
            if !volumes.lines().any(|name| name == volume) {
                break;
            }
            let Ok(text) = podman_at(Step::Source, &["volume", "inspect", &volume]) else {
                continue;
            };
            let Ok(info) = serde_json::from_str::<Vec<Value>>(&text) else {
                continue;
            };
            if !info
                .first()
                .is_some_and(|row| row["Labels"]["tillandsias.source.launch"] == generation)
            {
                break; // a new launch's volume must never be removed
            }
            // Non-force removal refuses if a replacement forge still uses it.
            if podman_at(Step::Source, &["volume", "rm", &volume]).is_err() {
                continue;
            }
            break;
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 2708-939w: preview refused a live Local Models forge (doris,
    /// tlatoani.net, 2026-12-08) because forge_names listed five modes by hand
    /// and missed LocalModels and Copilot. Every mode's container must be a
    /// candidate lane, for the default and a named instance.
    #[test]
    fn every_forge_mode_container_is_a_preview_lane_candidate() {
        for instance in ["default", "b"] {
            let names = forge_names("tlatoani.net", instance);
            for mode in crate::ForgeAgentMode::ALL {
                let suffix = (instance != "default").then_some(instance);
                let want = crate::forge_container_name_for_mode_with_instance(
                    "tlatoani.net",
                    mode,
                    suffix,
                );
                assert!(
                    names.contains(&want),
                    "{mode:?}/{instance}: {want} not in {names:?}"
                );
            }
        }
        assert!(
            forge_names("tlatoani.net", "default")
                .contains(&"tillandsias-tlatoani.net-forge-local-models".to_string())
        );
    }
    use std::os::unix::process::ExitStatusExt;

    /// 1794-rf3a, red first: every publish on the v56.10.18.1 macOS guest was
    /// refused because the probe dialed the router's loopback publish, which
    /// rootful netavark never forwards into the --internal enclave. A rootful
    /// probe dials the router's enclave address at its container TLS port.
    #[test]
    fn a_rootful_guest_probes_the_router_on_its_enclave_address() {
        let ip: std::net::IpAddr = "10.0.42.9".parse().unwrap();
        assert_eq!(
            probe_endpoint(true, Some(ip), 18443).unwrap(),
            "10.0.42.9:8443".parse().unwrap()
        );
        // No enclave address: a named refusal, never a silent loopback dial.
        let e = probe_endpoint(true, None, 18443).unwrap_err();
        assert!(e.contains("no address on the enclave network"), "{e}");
        // NEGATIVE CONTROL: rootless podman forwards the loopback publish
        // (measured on macuahuitl) and cannot reach the enclave address.
        assert_eq!(
            probe_endpoint(false, Some(ip), 18443).unwrap(),
            "127.0.0.1:18443".parse().unwrap()
        );
    }

    /// Order 1794-rf3a (b): a rootful guest's router publishes nothing for
    /// the preview (the publish is dead under rootful netavark, and a host
    /// browser arrives through the vsock relay); rootless keeps the loopback
    /// publish. Both mount the leaves.
    #[test]
    fn only_a_rootless_router_publishes_the_preview_port() {
        let leaves = Path::new("/run/r/preview-tls");
        let rootful = crate::preview_listener_args(true, 18443, leaves);
        assert!(
            !rootful.iter().any(|a| a == "-p" || a.contains(":8443")),
            "{rootful:?}"
        );
        assert!(
            rootful
                .iter()
                .any(|a| a.contains("target=/etc/tillandsias/preview"))
        );
        let rootless = crate::preview_listener_args(false, 18443, leaves);
        assert!(
            rootless.contains(&"127.0.0.1:18443:8443".into()),
            "{rootless:?}"
        );
        assert!(
            rootless
                .iter()
                .any(|a| a.contains("target=/etc/tillandsias/preview"))
        );
    }

    /// Order 1794-rf3a (b): which running router `ensure_router` keeps. A
    /// rootful router started before the first publish has no leaf mount and
    /// must be replaced; one carrying the old dead publish is replaced too.
    #[test]
    fn a_rootful_router_is_kept_only_with_the_leaf_mount_and_no_publish() {
        let mount = serde_json::json!([{"Destination": "/etc/tillandsias/preview"}]);
        let publish =
            serde_json::json!({"8443/tcp": [{"HostIp": "127.0.0.1", "HostPort": "18443"}]});
        let ready = serde_json::json!({"Mounts": mount, "HostConfig": {"PortBindings": {}}});
        let unmounted = serde_json::json!({"Mounts": [], "HostConfig": {"PortBindings": {}}});
        let old = serde_json::json!({"Mounts": mount, "HostConfig": {"PortBindings": publish}});
        assert!(router_serves_preview(true, &ready, 18443));
        assert!(!router_serves_preview(true, &unmounted, 18443));
        assert!(!router_serves_preview(true, &old, 18443));
        // Rootless: the loopback publish at the preview port, as before.
        assert!(router_serves_preview(false, &old, 18443));
        assert!(!router_serves_preview(false, &old, 28443));
        assert!(!router_serves_preview(false, &ready, 18443));
    }

    #[test]
    fn the_router_enclave_address_is_read_from_its_inspect_row() {
        let row = json!({"NetworkSettings": {"Networks": {
            "podman": {"IPAddress": "10.88.0.4"},
            "tillandsias-enclave": {"IPAddress": "10.0.42.9"}
        }}});
        assert_eq!(router_enclave_ip(&row), Some("10.0.42.9".parse().unwrap()));
        let elsewhere =
            json!({"NetworkSettings": {"Networks": {"podman": {"IPAddress": "10.88.0.4"}}}});
        assert_eq!(router_enclave_ip(&elsewhere), None);
    }

    /// The probe as production builds it, end to end against a real TLS
    /// listener on a non-loopback-publish address: a leaf from the preview CA,
    /// served on the dialed address, verified for the exact hostname.
    #[tokio::test]
    async fn the_probe_client_verifies_the_preview_leaf_at_the_dialed_address() {
        let ca = tempfile::tempdir().unwrap();
        crate::preview_ca::ensure_in(ca.path(), 0).unwrap();
        // 1901-bnif: a real leaf key, so only on tmpfs; a host without one
        // cannot run this without resting a key on disk, and skips.
        let Ok(work) = tempfile::tempdir_in("/dev/shm") else {
            eprintln!("SKIP: no /dev/shm tmpfs for the leaf key");
            return;
        };
        let (crt, key, csr, ext) = (
            work.path().join("leaf.crt"),
            work.path().join("leaf.key"),
            work.path().join("leaf.csr"),
            work.path().join("leaf.ext"),
        );
        std::fs::write(&ext, format!("subjectAltName={}\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n", preview_san("kumbia-smoke"))).unwrap();
        let host = format!("{}.localhost", subdomain("www", "kumbia-smoke"));
        for args in certificate_args(&host, &crt, &csr, &key, ca.path(), &ext) {
            assert!(
                std::process::Command::new("openssl")
                    .args(&args)
                    .envs(crate::ca_key_store::pass_env())
                    .stdout(std::process::Stdio::null())
                    .stderr(std::process::Stdio::null())
                    .status()
                    .unwrap()
                    .success(),
                "{args:?}"
            );
        }
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let mut server = std::process::Command::new("openssl")
            .args(["s_server", "-www", "-accept"])
            .arg(format!("127.0.0.1:{port}"))
            .arg("-cert")
            .arg(&crt)
            .arg("-key")
            .arg(&key)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let dial = probe_endpoint(false, None, port).unwrap();
        let cert = reqwest::Certificate::from_pem(
            &std::fs::read(ca.path().join(crate::preview_ca::CRT)).unwrap(),
        )
        .unwrap();
        let client = reqwest::Client::builder()
            .no_proxy()
            .add_root_certificate(cert)
            .resolve(&host, dial)
            .timeout(Duration::from_secs(3))
            .build()
            .unwrap();
        // Wait for s_server to accept (it starts slowly under a parallel test
        // load), then probe; the last error is kept for the assertion.
        let deadline = Instant::now() + Duration::from_secs(15);
        while std::net::TcpStream::connect(dial).is_err() && Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let mut ok = false;
        let mut last = String::from("never sent");
        for _ in 0..5 {
            match client
                .get(format!("https://{host}:{}/", dial.port()))
                .send()
                .await
            {
                Ok(r) => {
                    ok = r.status().is_success();
                    last = format!("HTTP {}", r.status());
                    break;
                }
                Err(e) => last = format!("{e:?}"),
            }
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
        let _ = server.kill();
        let _ = server.wait();
        assert!(
            ok,
            "the production-shaped preview leaf did not verify at {dial}: {last}"
        );
    }

    /// The ignored live fixture below drives real podman directly.
    fn podman(args: &[&str]) -> Result<String, String> {
        podman_at(Step::Run, args)
    }

    fn output(code: i32, stdout: &str, stderr: &str) -> std::io::Result<std::process::Output> {
        Ok(std::process::Output {
            status: std::process::ExitStatus::from_raw(code << 8),
            stdout: stdout.as_bytes().to_vec(),
            stderr: stderr.as_bytes().to_vec(),
        })
    }

    /// Install a fake podman for THIS thread only; removed on drop.
    struct Fake;
    impl Fake {
        fn install(f: impl Fn(&[&str]) -> std::io::Result<std::process::Output> + 'static) -> Self {
            FAKE_PODMAN.with(|fake| *fake.borrow_mut() = Some(Box::new(f)));
            Fake
        }
    }
    impl Drop for Fake {
        fn drop(&mut self) {
            FAKE_PODMAN.with(|fake| *fake.borrow_mut() = None);
        }
    }

    const SECRET: &str = "CLOUDFLARE_API_TOKEN=s3cr3t-from-podman-stderr";

    /// 1625-6iwd criterion 1: podman failing at listing, inspection, image,
    /// run and router start yields a DIFFERENT reason per step, and none of
    /// them carries podman's output. Trunk before this change mapped every one
    /// of these to the single literal "runtime_unavailable: Podman operation failed".
    #[test]
    fn each_podman_step_fails_with_its_own_reason_and_withholds_output() {
        let _fake = Fake::install(|_| output(125, SECRET, SECRET));
        let reasons: Vec<String> = [
            Step::List,
            Step::Inspect,
            Step::Image,
            Step::Source,
            Step::Router,
            Step::Run,
            Step::Remove,
            Step::Rename,
            Step::Logs,
            Step::Ready,
        ]
        .into_iter()
        .map(|step| podman_at(step, &["anything"]).unwrap_err())
        .collect();
        let distinct: std::collections::BTreeSet<_> = reasons.iter().collect();
        assert_eq!(distinct.len(), reasons.len(), "{reasons:?}");
        for reason in &reasons {
            assert!(
                !reason.contains("s3cr3t") && !reason.contains("CLOUDFLARE"),
                "{reason}"
            );
            assert!(reason.ends_with("(exit)"), "{reason}");
        }
        assert_eq!(
            reasons[0],
            "runtime_unavailable: podman failed at step list (exit)"
        );
        let source = include_str!("local_web_preview.rs");
        assert!(
            !source.contains(&format!("{}{}", "Podman operation ", "failed\".into()")),
            "the one-string-for-every-step literal is gone"
        );
    }

    /// The real call sites carry their step: `inspect` lists first (list), then
    /// inspects (inspect); classes separate transport, timeout and exit.
    #[test]
    fn call_sites_name_their_step_and_class() {
        {
            let _fake = Fake::install(|args| {
                if args[0] == "ps" {
                    Err(std::io::Error::other("socket gone"))
                } else {
                    output(0, "", "")
                }
            });
            assert_eq!(
                inspect("tillandsias-p-web").unwrap_err(),
                "runtime_unavailable: podman failed at step list (transport)"
            );
        }
        {
            let _fake = Fake::install(|args| {
                if args[0] == "ps" {
                    output(0, "tillandsias-p-web abc\n", "")
                } else {
                    Err(std::io::Error::from(std::io::ErrorKind::TimedOut))
                }
            });
            assert_eq!(
                inspect("tillandsias-p-web").unwrap_err(),
                "runtime_unavailable: podman failed at step inspect (timeout)"
            );
        }
        {
            // `image exists` unreachable is NOT "absent, so build it".
            let _fake = Fake::install(|_| Err(std::io::Error::other("no podman")));
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            assert_eq!(
                rt.block_on(ensure_profile_image(&Profile::Static, false))
                    .unwrap_err(),
                "runtime_unavailable: podman failed at step image (transport)"
            );
        }
    }

    /// 1723-2fiq: the preview's PID 1 (busybox httpd) ignores SIGTERM, so a
    /// remove that grants a stop grace period outlives the per-call budget
    /// (10087 ms measured on yoga against 5 s). The fake models that world: a
    /// graceful `rm` times out. Removal must still finish, and a remove that
    /// does fail names `remove`, never `run`.
    #[test]
    fn removing_a_preview_skips_the_grace_period_and_names_its_step() {
        fn sigterm_ignoring_preview(args: &[&str]) -> std::io::Result<std::process::Output> {
            let graceless = args.windows(2).any(|w| w == ["--time", "0"]);
            if args[0] == "rm" && !graceless {
                Err(std::io::Error::from(std::io::ErrorKind::TimedOut))
            } else {
                output(0, "", "")
            }
        }
        {
            let _fake = Fake::install(sigterm_ignoring_preview);
            remove_now("tillandsias-p-web").expect("removal finishes without a grace period");
        }
        {
            let _fake = Fake::install(|_| Err(std::io::Error::from(std::io::ErrorKind::TimedOut)));
            let reason = remove_now("tillandsias-p-web").unwrap_err();
            assert_eq!(
                reason,
                "runtime_unavailable: podman failed at step remove (timeout)"
            );
            assert_eq!(classify_failure(&reason).0, "remove");
        }
    }

    /// A preview row as podman inspect reports it.
    fn preview_row(status: &str, exit_code: i32, owner: &str) -> String {
        json!([{
            "State": {"Status": status, "ExitCode": exit_code},
            "Config": {"Labels": {OWNER: owner, PROFILE: "static"}}
        }])
        .to_string()
    }

    /// 1723-2fiq: a preview that DIED is recreated by service_reload. It used
    /// to answer not_running, so once a preview died the agent was stuck.
    #[test]
    fn reload_recreates_a_preview_that_exited_instead_of_refusing() {
        // with_stub: a known project and a scratch runtime dir; the fake
        // installed inside it answers podman first.
        with_stub("exit 0", |_| {
            reload_recreates_a_preview_that_exited_instead_of_refusing_body()
        });
    }

    fn reload_recreates_a_preview_that_exited_instead_of_refusing_body() {
        let _fake = Fake::install(|args| match args[0] {
            "ps" => output(0, "tillandsias-proj-web abc\n", ""),
            "inspect" => output(0, &preview_row("exited", 137, "default"), ""),
            _ => output(0, "", ""),
        });
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let err = rt.block_on(reload("proj", "default", false)).unwrap_err();
        // No forge is live in a unit test, so the republish stops at the
        // source; the point is that it was ATTEMPTED.
        assert!(!err.starts_with("not_running"), "{err}");
        assert!(err.starts_with("live_worktree_unavailable"), "{err}");
    }

    /// 1723-2fiq: the owning lane reads the preview's output, both streams,
    /// with its state and exit code; the line count is bounded.
    #[test]
    fn service_logs_returns_both_streams_bounded_for_the_owner_only() {
        // with_stub: a known project and a scratch runtime dir; the fake
        // installed inside it answers podman first.
        with_stub("exit 0", |_| {
            service_logs_returns_both_streams_bounded_for_the_owner_only_body()
        });
    }

    fn service_logs_returns_both_streams_bounded_for_the_owner_only_body() {
        let seen = std::rc::Rc::new(std::cell::RefCell::new(Vec::<String>::new()));
        let log = seen.clone();
        let _fake = Fake::install(move |args| {
            log.borrow_mut().push(args.join(" "));
            match args[0] {
                "ps" => output(0, "tillandsias-proj-web abc\n", ""),
                "inspect" => output(0, &preview_row("exited", 1, "default"), ""),
                "logs" => output(0, "serving on 8080\n", "httpd: bind: address in use\n"),
                _ => output(0, "", ""),
            }
        });
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let got = rt.block_on(logs("proj", "default", 10_000)).unwrap();
        assert_eq!(got["state"], "exited");
        assert_eq!(got["exit_code"], 1);
        assert_eq!(got["lines"], LOG_LINES_MAX);
        let text = got["log"].as_str().unwrap();
        assert!(
            text.contains("serving on 8080") && text.contains("address in use"),
            "{text}"
        );
        assert!(
            seen.borrow()
                .iter()
                .any(|c| c == "logs --tail 500 tillandsias-proj-web"),
            "{:?}",
            seen.borrow()
        );
        drop(_fake);

        let _other = Fake::install(|args| match args[0] {
            "ps" => output(0, "tillandsias-proj-web abc\n", ""),
            "inspect" => output(0, &preview_row("running", 0, "other-lane"), ""),
            "logs" => panic!("another lane's logs were read"),
            _ => output(0, "", ""),
        });
        let err = rt.block_on(logs("proj", "default", 10)).unwrap_err();
        assert!(err.starts_with("lane_conflict"), "{err}");
    }

    /// 1766-qpvb: a runtime that exits during startup is removed, so its
    /// output used to be lost (service_logs said not_running) and the reason
    /// was a bare "managed runtime exited", remedy host-retry, 7 of 7 times.
    #[test]
    fn a_runtime_that_exits_at_startup_keeps_its_tail_for_service_logs() {
        with_stub("exit 0", |_| {
            a_runtime_that_exits_at_startup_keeps_its_tail_for_service_logs_body()
        });
    }

    fn a_runtime_that_exits_at_startup_keeps_its_tail_for_service_logs_body() {
        let candidate = "tillandsias-proj-web-candidate-1-2";
        let _fake = Fake::install(move |args| match args[0] {
            "ps" => output(0, &format!("{candidate} abc\n"), ""),
            "inspect" => output(0, &preview_row("exited", 1, "default"), ""),
            // wrangler writes its failure to STDERR.
            "logs" => output(
                0,
                " ⛅️ wrangler 4.42.0\n",
                "✘ [ERROR] workerd exited: no such compatibility date\n",
            ),
            _ => output(0, "", ""),
        });
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let err = rt.block_on(ready_backend_inner(candidate)).unwrap_err();
        assert!(err.starts_with("runtime_exited:"), "{err}");
        assert!(err.contains("code 1"), "{err}");
        // A deterministic exit is the project's to fix, not a host retry.
        assert_eq!(classify_failure(&err), ("ready", "exit", "agent"));
        record_outcome("proj", "default", &Err(err));
        drop(_fake);

        // The candidate is gone; service_logs answers from the failed start.
        let _gone = Fake::install(|args| match args[0] {
            "ps" => output(0, "", ""),
            "logs" => panic!("no container is left to read"),
            _ => output(0, "", ""),
        });
        let got = rt.block_on(logs("proj", "default", 50)).unwrap();
        assert_eq!(got["state"], "exited");
        assert_eq!(got["exit_code"], 1);
        assert_eq!(got["source"], "last_failed_start");
        let text = got["log"].as_str().unwrap();
        assert!(text.contains("no such compatibility date"), "{text}");
        // Another lane never reads it.
        let err = rt.block_on(logs("proj", "other-lane", 50)).unwrap_err();
        assert!(err.starts_with("not_running"), "{err}");
        // A later success clears it.
        record_outcome("proj", "default", &Ok(json!({"state": "running"})));
        let err = rt.block_on(logs("proj", "default", 50)).unwrap_err();
        assert!(err.starts_with("not_running"), "{err}");
    }

    /// 1723-2fiq: every result carries `serving`; an exited preview says so
    /// and names the way back.
    #[test]
    fn status_of_an_exited_preview_is_not_serving_and_names_the_remedy() {
        // with_stub: a known project and a scratch runtime dir; the fake
        // installed inside it answers podman first.
        with_stub("exit 0", |_| {
            status_of_an_exited_preview_is_not_serving_and_names_the_remedy_body()
        });
    }

    fn status_of_an_exited_preview_is_not_serving_and_names_the_remedy_body() {
        let _fake = Fake::install(|args| match args[0] {
            "ps" => output(0, "tillandsias-proj-web abc\n", ""),
            "inspect" => output(0, &preview_row("exited", 137, "default"), ""),
            _ => output(0, "", ""),
        });
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let got = rt.block_on(status("proj", "default")).unwrap();
        assert_eq!(got["state"], "failed");
        assert_eq!(got["serving"], false);
        let diagnostic = got["diagnostic"].as_str().unwrap();
        assert!(
            diagnostic.contains("service_reload") && diagnostic.contains("service_logs"),
            "{diagnostic}"
        );
    }

    /// 1625-6iwd criterion 2: the last failure survives for service_status, with
    /// step, class, reason, time and remedy; a later success clears it.
    #[test]
    fn last_failure_is_recorded_with_step_and_remedy_and_cleared_by_success() {
        let (project, instance) = ("rec-6iwd", "inst");
        record_outcome(
            project,
            instance,
            &Err("runtime_unavailable: podman failed at step run (exit)".into()),
        );
        let failure = last_failure(project, instance).expect("recorded");
        assert_eq!(failure["step"], "run");
        assert_eq!(failure["class"], "exit");
        assert_eq!(failure["remedy"], "operator");
        assert!(failure["at"].as_str().is_some_and(|t| t.ends_with('Z')));
        record_outcome(project, instance, &Err(NO_SERVABLE_ROOT.into()));
        let failure = last_failure(project, instance).unwrap();
        assert_eq!(
            (
                failure["step"].as_str(),
                failure["class"].as_str(),
                failure["remedy"].as_str()
            ),
            (Some("source"), Some("absent"), Some("agent"))
        );
        record_outcome(project, instance, &Ok(json!({"state": "running"})));
        assert!(last_failure(project, instance).is_none());
        for (reason, expected) in [
            (
                "runtime_unavailable: podman failed at step list (transport)",
                ("list", "transport", "host-retry"),
            ),
            (
                "runtime_unavailable: podman failed at step ready (timeout)",
                ("ready", "timeout", "host-retry"),
            ),
            (
                "router_not_ready: initialize the existing local CA before publication",
                ("router", "exit", "operator"),
            ),
            (
                "runtime_not_ready: image still building on the host after 300 s (timeout); retry publish_local",
                ("image", "timeout", "host-retry"),
            ),
            (
                "remote_binding_forbidden: local preview refuses remote bindings",
                ("source", "exit", "agent"),
            ),
        ] {
            assert_eq!(classify_failure(reason), expected, "{reason}");
        }
    }

    /// A fake live forge: `present` lists project-relative paths that exist;
    /// `inspector` is the pinned-Wrangler parser's JSON line.
    fn fake_forge(present: &'static [&'static str], inspector: &'static str) -> (Fake, LiveSource) {
        let fake = Fake::install(move |args| {
            let root = "/home/forge/src/proj/";
            match args {
                ["exec", _, "sh", "-c", script, "sh", path] => {
                    let rel = path.strip_prefix(root).unwrap_or("");
                    let is_dir = present.iter().any(|p| p.starts_with(&format!("{rel}/")));
                    let is_file = present.contains(&rel);
                    let hit = if script.contains("-d") {
                        is_dir
                    } else if script.contains("-f") {
                        is_file
                    } else {
                        is_dir || is_file
                    };
                    output(0, if hit { "present" } else { "" }, "")
                }
                // verify_subset: realpath -e exits 1 on a missing path, which
                // is exactly what trunk turned into "Podman operation failed".
                ["exec", _, "realpath", "-e", "--", path] => {
                    let rel = path.strip_prefix(root).unwrap_or("");
                    if present
                        .iter()
                        .any(|p| *p == rel || p.starts_with(&format!("{rel}/")))
                    {
                        output(0, path, "")
                    } else {
                        output(1, "", "realpath: No such file or directory")
                    }
                }
                ["exec", _, "find", ..] => output(0, "", ""),
                ["run", ..] => output(0, inspector, ""),
                _ => output(125, "", SECRET),
            }
        });
        let live = LiveSource {
            forge_id: "forge".into(),
            volume: "vol".into(),
            generation: "g".into(),
            root: "proj".into(),
            app_dir: None,
            configs: vec![],
        };
        (fake, live)
    }

    /// 1625-6iwd criteria 3 and 4: the visual-chess static failure, replayed.
    /// No var/html, public, dist or root index.html -> a source-selection
    /// reason. Trunk reached `realpath -e .../index.html`, which exits 1.
    #[test]
    fn static_without_a_servable_root_is_source_not_found() {
        let (_fake, live) = fake_forge(&["README.md", "src/main.rs"], "");
        assert_eq!(
            source_mounts(&live, &Profile::Static).unwrap_err(),
            NO_SERVABLE_ROOT
        );
        // The exact exec trunk ran for this tree still exits non-zero here,
        // and podman_at names it (it no longer says "Podman operation failed").
        assert_eq!(
            verify_subset(&live, "index.html").unwrap_err(),
            "runtime_unavailable: podman failed at step source (exit)"
        );
    }

    /// 1625-6iwd criterion 6: visual-chess's own shape. wrangler.jsonc says
    /// assets.directory ./dist and dist/ was never built. Static AND Wrangler
    /// both say so and point at the build, instead of a podman error.
    #[test]
    fn configured_assets_directory_absent_names_the_build_step() {
        let (_fake, mut live) = fake_forge(
            &["wrangler.jsonc", "src/lib.rs"],
            r#"{"remote":false,"assets":"dist","main":null,"build":null,"raw":"{}"}"#,
        );
        live.configs = vec!["wrangler.jsonc".into()];
        let expected = "source_not_found: assets directory dist (configured in wrangler.jsonc) does not exist yet; wrangler.jsonc declares no build.command; build the project first";
        assert_eq!(
            source_mounts(&live, &Profile::Static).unwrap_err(),
            expected
        );
        assert_eq!(
            source_mounts(&live, &Profile::Wrangler("wrangler.jsonc".into())).unwrap_err(),
            expected
        );
        assert_eq!(
            assets_absent("dist", "wrangler.toml", Some("npm run build")),
            "source_not_found: assets directory dist (configured in wrangler.toml) does not exist yet; run its build.command first: npm run build"
        );
        // A command that could carry a credential is named by key, never echoed.
        assert_eq!(
            assets_absent("dist", "wrangler.toml", Some("API_TOKEN=x npm run build")),
            "source_not_found: assets directory dist (configured in wrangler.toml) does not exist yet; run the build.command declared in wrangler.toml first"
        );
    }

    /// 1625-6iwd criterion 5: static serves a root Wrangler config's
    /// assets.directory ahead of the fixed list (www/ is none of them).
    #[test]
    fn static_honors_the_wrangler_assets_directory() {
        let (_fake, mut live) = fake_forge(
            &["wrangler.jsonc", "www/index.html", "public/old.html"],
            r#"{"remote":true,"assets":"www","main":null,"build":null,"raw":"{}"}"#,
        );
        live.configs = vec!["wrangler.jsonc".into()];
        // remote bindings are moot for static (no Worker runs); www wins over public.
        assert_eq!(
            source_mounts(&live, &Profile::Static).unwrap(),
            vec!["type=volume,source=vol,target=/var/www,volume-subpath=proj/www,readonly=true"]
        );
        assert_eq!(
            source_mounts(&live, &Profile::Wrangler("wrangler.jsonc".into())).unwrap_err(),
            "remote_binding_forbidden: local preview refuses remote bindings"
        );
    }

    /// Order 1667-6rtp: app_dir values that leave the project, are absolute,
    /// or name a hidden or private segment are refused with a typed reason,
    /// BEFORE anything starts (no podman call at all).
    #[test]
    fn app_dir_refusals_are_typed_and_come_before_anything_starts() {
        for (dir, why) in [
            ("..", "leaves the project"),
            ("a/../..", "leaves the project"),
            ("/etc", "is absolute"),
            (".git", "hidden or private segment"),
            ("observatorium/.env", "hidden or private segment"),
            ("node_modules", "private or unscoped segment"),
            ("", "empty"),
        ] {
            let err = validate_app_dir(dir).unwrap_err();
            assert!(
                err.starts_with("invalid_app_dir: ") && err.contains(why),
                "{dir:?} -> {err}"
            );
        }
        assert_eq!(validate_app_dir("observatorium").unwrap(), "observatorium");
        assert_eq!(validate_app_dir("apps/site/").unwrap(), "apps/site");
        let calls = std::rc::Rc::new(std::cell::Cell::new(0));
        let seen = calls.clone();
        let _fake = Fake::install(move |_| {
            seen.set(seen.get() + 1);
            output(125, "", SECRET)
        });
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let err = rt
            .block_on(publish_inner(
                "proj",
                "inst",
                "auto",
                Some("a/../.."),
                false,
            ))
            .unwrap_err();
        assert!(err.starts_with("invalid_app_dir: "), "{err}");
        assert_eq!(calls.get(), 0, "refused before any podman call");
    }

    /// Order 1667-6rtp: the live forge must hold app_dir as a real directory;
    /// a missing path, a file and a symlink are each refused by name.
    #[test]
    fn live_app_dir_must_be_a_real_directory_inside_the_project() {
        let guest = "/home/forge/src/proj";
        let _fake = Fake::install(move |args| match args {
            ["exec", _, "sh", "-c", script, "sh", path] if script.contains("-L") => {
                match path.strip_prefix("/home/forge/src/proj/").unwrap_or("") {
                    "observatorium" => output(0, "dir", ""),
                    "link-out" => output(0, "link", ""),
                    _ => output(0, "", ""),
                }
            }
            ["exec", _, "realpath", "-e", "--", path] => output(0, path, ""),
            _ => output(125, "", SECRET),
        });
        assert_eq!(
            live_app_dir("forge", "proj", guest, "observatorium").unwrap(),
            (
                "proj/observatorium".to_string(),
                "/home/forge/src/proj/observatorium".to_string()
            )
        );
        for dir in ["missing", "README.md", "link-out"] {
            let err = live_app_dir("forge", "proj", guest, dir).unwrap_err();
            assert_eq!(
                err,
                format!("invalid_app_dir: {dir:?} is not a directory in the project")
            );
        }
    }

    /// 2065-pu7j: a reload whose recorded app_dir vanished names that
    /// directory and the way out; other errors pass through unchanged.
    #[test]
    fn a_reload_whose_recorded_app_dir_vanished_says_so() {
        let gone = "invalid_app_dir: \"build/web\" is not a directory in the project".to_string();
        let msg = explain_reload_app_dir(gone.clone(), Some("build/web"));
        assert!(msg.starts_with(&gone), "{msg}");
        assert!(msg.contains("started with (\"build/web\")"), "{msg}");
        assert!(msg.contains("preview.start"), "{msg}");
        assert_eq!(explain_reload_app_dir(gone.clone(), None), gone);
        let other = "not_running: no preview to reload".to_string();
        assert_eq!(
            explain_reload_app_dir(other.clone(), Some("build/web")),
            other
        );
    }

    /// 1788-qlwq slice 11: a root-index app named by app_dir (a Flutter
    /// build/web) is served WHOLE, so canvaskit/, music/, version.json and
    /// .wasm resolve; kumbia-kombat measured 404s on every subdirectory but
    /// assets/. NEGATIVE CONTROL: the project root keeps the narrow mounts, so
    /// source beside a root index.html is never published.
    #[test]
    fn an_app_dir_root_index_is_served_whole_and_the_project_root_stays_narrow() {
        let (_fake, mut live) = fake_forge(
            &[
                "build/web/index.html",
                "build/web/flutter_bootstrap.js",
                "build/web/version.json",
                "build/web/canvaskit/canvaskit.wasm",
                "build/web/music/theme.ogg",
                "build/web/assets/AssetManifest.bin",
            ],
            r#"{"remote":false,"assets":null,"main":null,"build":null,"raw":"{}"}"#,
        );
        live.root = "proj/build/web".into();
        live.app_dir = Some("build/web".into());
        assert_eq!(
            source_mounts(&live, &Profile::Static).unwrap(),
            vec![
                "type=volume,source=vol,target=/var/www,volume-subpath=proj/build/web,readonly=true"
            ]
        );

        let (_fake, live) = fake_forge(
            &[
                "index.html",
                "src/main.dart",
                "canvaskit/canvaskit.wasm",
                "assets/a.png",
            ],
            r#"{"remote":false,"assets":null,"main":null,"build":null,"raw":"{}"}"#,
        );
        let mounts = source_mounts(&live, &Profile::Static).unwrap();
        assert!(
            mounts.iter().all(|m| !m.contains("canvaskit")
                && !m.contains("src")
                && !m.ends_with("volume-subpath=proj,readonly=true")),
            "the project root must stay narrow: {mounts:?}"
        );
        assert!(
            mounts.iter().any(|m| m.contains("target=/var/www/assets,")),
            "{mounts:?}"
        );
    }

    /// Order 1667-6rtp: with app_dir, the config, its assets and the static
    /// fallback all resolve INSIDE the app directory. Tillandsias's own
    /// observatorium (observatorium/wrangler.jsonc, assets ./build/web) is the
    /// shape; the project root's public/ must never be served instead.
    #[test]
    fn an_app_dir_confines_every_mount_to_the_app() {
        let (_fake, mut live) = fake_forge(
            &[
                "public/index.html",
                "observatorium/wrangler.jsonc",
                "observatorium/build/web/index.html",
            ],
            r#"{"remote":false,"assets":"./build/web","main":null,"build":null,"raw":"{}"}"#,
        );
        live.root = "proj/observatorium".into();
        live.app_dir = Some("observatorium".into());
        live.configs = vec!["wrangler.jsonc".into()];
        let wrangler = source_mounts(&live, &Profile::Wrangler("wrangler.jsonc".into())).unwrap();
        let subpaths: Vec<&str> = wrangler
            .iter()
            .filter_map(|m| m.split("volume-subpath=").nth(1))
            .collect();
        assert!(!subpaths.is_empty(), "{wrangler:?}");
        assert!(
            subpaths
                .iter()
                .all(|p| p.starts_with("proj/observatorium/")),
            "every mount stays inside the app: {wrangler:?}"
        );
        assert!(
            subpaths
                .iter()
                .any(|p| p.starts_with("proj/observatorium/build/web,")),
            "{wrangler:?}"
        );
        assert_eq!(
            source_mounts(&live, &Profile::Static).unwrap(),
            vec![
                "type=volume,source=vol,target=/var/www,volume-subpath=proj/observatorium/build/web,readonly=true"
            ]
        );
    }

    /// 1625-un54: the image publish_local checks (and builds on a miss) is the
    /// exact version alias init tags, never an untagged `:latest` resolution,
    /// and the build name is one image_specs knows. The ensure takes no MCP
    /// input: its only argument is the profile.
    #[test]
    fn profile_images_are_the_init_version_aliases() {
        let version = crate::VERSION.trim();
        assert_eq!(
            Profile::Static.image(),
            format!("localhost/tillandsias-web:v{version}")
        );
        assert_eq!(
            Profile::Wrangler("wrangler.jsonc".into()).image(),
            format!("localhost/tillandsias-web-wrangler:v{version}")
        );
        assert_eq!(Profile::Static.image_name(), "web");
        assert_eq!(Profile::Wrangler("x".into()).image_name(), "web-wrangler");
        assert!(IMAGE_ENSURE_BUDGET > PUBLISH_BUDGET);
        let source = include_str!("local_web_preview.rs");
        assert!(
            !source.contains(&format!(
                "{}{}",
                "initialize the managed runtime image ", "before publication"
            )),
            "the init refusal names a step nothing runs; publish builds instead"
        );
    }

    /// Explicit operator-authorized fallback when the normal launcher cannot
    /// pass its version/auth gates. Uses the REAL confirmed project cache,
    /// production bounded-source preparation and per-lane MCP listener. Only
    /// the fixture mirror gets the read-only seed; the forge clones from it.
    /// No seed/host checkout is mounted into the forge or preview.
    #[test]
    #[ignore = "live opt-in fixture; creates labeled disposable mirror/forge and holds MCP listener until stop file"]
    fn live_target_fixture_1552() {
        assert_eq!(
            std::env::var("TILLANDSIAS_PREVIEW_FIXTURE_OK").as_deref(),
            Ok("1552-238z")
        );
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::test_support::env_lock();
        let project = "tillandsias.org";
        let instance = "sol1552";
        crate::local_projects::validate_project_label(project)
            .expect("real confirmed host attribution required; no fixture cache approval");
        let seed = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../tillandsias.org")
            .canonicalize()
            .expect("sibling tillandsias.org checkout required for live fixture");
        let mirror = "tillandsias-preview-fixture-mirror-sol1552";
        let forge = crate::forge_container_name_for_mode_with_instance(
            project,
            crate::ForgeAgentMode::Maintenance,
            Some(instance),
        );
        assert!(
            inspect(mirror).unwrap().is_none(),
            "fixture mirror already exists; refuse to overwrite"
        );
        assert!(
            inspect(&forge).unwrap().is_none(),
            "fixture forge already exists; refuse to overwrite"
        );
        assert!(
            inspect(&format!("tillandsias-{project}-web"))
                .unwrap()
                .is_none(),
            "existing user preview must not be disturbed"
        );
        unsafe {
            std::env::set_var("TILLANDSIAS_FORGE_INSTANCE", instance);
        }
        let _source_guard = crate::prepare_forge_ram_workspace(project, false, false).unwrap();
        let volume = crate::local_projects::ram_workspace_volume(project, instance);
        let mirror_mount = format!(
            "type=bind,source={},target=/seed,readonly=true",
            seed.display()
        );
        podman(&["run", "--detach", "--pull=never", "--name", mirror, "--label", "tillandsias.fixture=1552-238z",
            "--network", crate::ENCLAVE_NET, "--security-opt=label=disable", "--userns=keep-id",
            "--tmpfs", "/srv/git:rw,size=64m,mode=1777", "--mount", &mirror_mount,
            "--entrypoint", "/bin/sh", "localhost/tillandsias-git:latest", "-c",
            "git clone --bare /seed /srv/git/tillandsias.org && exec git daemon --reuseaddr --export-all --base-path=/srv/git --listen=0.0.0.0 --port=9418"]).unwrap();
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            if podman(&[
                "exec",
                mirror,
                "test",
                "-f",
                "/srv/git/tillandsias.org/HEAD",
            ])
            .is_ok()
            {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "fixture mirror clone readiness timed out"
            );
            std::thread::sleep(Duration::from_millis(100));
        }
        let source = format!("{volume}:/home/forge/src:rw,z");
        let socket_dir = crate::mcp_socket_host_dir(project, Some(instance));
        let socket_mount = format!(
            "type=bind,source={},target=/run/host/tillandsias-mcp,readonly=true",
            socket_dir.display()
        );
        let mut spec = tillandsias_podman::ContainerSpec::new("localhost/tillandsias-forge:latest")
            .name(&forge)
            .network(crate::ENCLAVE_NET)
            .memory_budget(tillandsias_core::forge_budget::ForgeBudget::for_this_host());
        spec = spec
            .tmpfs("/tmp:rw,size=256m,mode=1777")
            .tmpfs("/run/user/1000:rw,size=64m,mode=0700")
            .tmpfs("/opt/cheatsheets:rw,size=8m,mode=0755,U")
            .tmpfs(crate::FORGE_SSH_QUARANTINE_TMPFS)
            .tmpfs(crate::FORGE_GH_QUARANTINE_TMPFS)
            .entrypoint("/bin/sh");
        let mut args = vec![
            "run".to_string(),
            "--detach".into(),
            "--pull=never".into(),
            "--label".into(),
            "tillandsias.fixture=1552-238z".into(),
            "--security-opt=label=disable".into(),
            "--userns=keep-id".into(),
            "-v".into(),
            source,
            "--mount".into(),
            socket_mount,
        ];
        args.extend(spec.build_run_args());
        args.extend([
            "-c".into(),
            format!(
                "git clone git://{mirror}/{project} /home/forge/src/{project} && exec sleep 7200"
            ),
        ]);
        podman(&args.iter().map(String::as_str).collect::<Vec<_>>()).unwrap();
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            if podman(&[
                "exec",
                &forge,
                "test",
                "-f",
                "/home/forge/src/tillandsias.org/wrangler.jsonc",
            ])
            .is_ok()
            {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "fixture forge mirror clone readiness timed out"
            );
            std::thread::sleep(Duration::from_millis(100));
        }
        let live = resolve_live(project, instance, None).unwrap();
        let profile = select_profile("auto", &live.configs).unwrap();
        let slices =
            source_mounts(&live, &profile).expect("pinned official parser and safe source slicing");
        let ca = crate::ensure_ca_bundle(false)
            .unwrap()
            .join("intermediate.crt");
        let receipt = json!({"packet":"1552-238z", "fixture":true,
            "attribution":"existing confirmed cloud project cache; real accepting lane listener",
            "forge":forge,"mirror":mirror,"volume":volume,"socket":socket_dir.join("mcp.sock"),
            "ca":ca,"source_mount_count":slices.len(),"stop_file":"/tmp/opencode/sol-preview-fixture.stop"});
        std::fs::write(
            "/tmp/opencode/sol-preview-fixture.json",
            serde_json::to_vec_pretty(&receipt).unwrap(),
        )
        .unwrap();
        println!("READY: {receipt}");
        let hold_deadline = Instant::now() + Duration::from_secs(7200);
        while !Path::new("/tmp/opencode/sol-preview-fixture.stop").exists()
            && Instant::now() < hold_deadline
        {
            std::thread::sleep(Duration::from_secs(1));
        }
        let _ = podman(&["rm", "--force", &forge]);
        crate::cleanup_forge_ram_workspace(project, false).unwrap();
        let _ = podman(&["rm", "--force", mirror]);
    }

    fn with_stub<T>(script: &str, test: impl FnOnce(&Path) -> T) -> T {
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::test_support::env_lock();
        let temp = tempfile::tempdir().unwrap();
        let stub = temp.path().join("podman-stub");
        let log = temp.path().join("calls");
        std::fs::write(
            &stub,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{}'\n{script}\n",
                log.display()
            ),
        )
        .unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
        // 776-jcf3: a directory under the project root no longer makes a label
        // known; the fixture admits "proj" as a confirmed cloud label instead.
        std::fs::write(temp.path().join("cloud-cache"), "proj\n").unwrap();
        struct Restore(Vec<(&'static str, Option<std::ffi::OsString>)>);
        impl Drop for Restore {
            fn drop(&mut self) {
                for (name, value) in &self.0 {
                    unsafe {
                        match value {
                            Some(v) => std::env::set_var(name, v),
                            None => std::env::remove_var(name),
                        }
                    }
                }
            }
        }
        let vars = [
            "TILLANDSIAS_PODMAN_BIN",
            crate::local_projects::CLOUD_LABEL_CACHE_ENV,
            "XDG_RUNTIME_DIR",
            "TILLANDSIAS_TEST_PREVIEW_TLS_SHM",
        ];
        let _restore = Restore(
            vars.into_iter()
                .map(|name| (name, std::env::var_os(name)))
                .collect(),
        );
        unsafe {
            std::env::set_var("TILLANDSIAS_PODMAN_BIN", &stub);
            std::env::set_var(
                crate::local_projects::CLOUD_LABEL_CACHE_ENV,
                temp.path().join("cloud-cache"),
            );
            std::env::set_var("XDG_RUNTIME_DIR", temp.path());
            // 1901-bnif: never the real /dev/shm from a test.
            std::env::set_var("TILLANDSIAS_TEST_PREVIEW_TLS_SHM", temp.path());
        }
        test(&log)
    }

    /// Order 1901-bnif. The preview leaf key never rests unencrypted on disk.
    /// The runtime dir is pointed at a directory on DISK (under the crate
    /// target/, which is not tmpfs), the shared-memory root at a tmpfs
    /// scratch, and a real leaf is minted with the real openssl and a real
    /// preview CA: no file under the disk dir may hold a PEM private key, and
    /// the key must be on tmpfs. With no tmpfs at all the mint refuses by name
    /// and still writes no key. Red before 1901-bnif: prepare_tls renamed
    /// the key into <runtime dir>/tillandsias/router/preview-tls on disk.
    #[cfg(target_os = "linux")]
    #[test]
    fn the_preview_leaf_key_is_never_written_to_disk() {
        let _env = crate::test_support::env_lock();
        let names = ["XDG_RUNTIME_DIR", "TILLANDSIAS_TEST_PREVIEW_TLS_SHM"];
        let saved: Vec<_> = names.iter().map(std::env::var_os).collect();
        let restore = || unsafe {
            for (name, value) in names.iter().zip(&saved) {
                match value {
                    Some(v) => std::env::set_var(name, v),
                    None => std::env::remove_var(name),
                }
            }
        };

        // cargo runs tests in the crate directory, on the checkout's disk.
        let target = std::env::current_dir().unwrap();
        let disk = tempfile::tempdir_in(&target).unwrap();
        if crate::on_tmpfs(disk.path()) {
            restore();
            eprintln!("SKIP: the crate directory is tmpfs here; no disk dir to test against");
            return;
        }
        let shm = tempfile::tempdir_in("/dev/shm").expect("tmpfs scratch");
        let ca = tempfile::tempdir_in("/dev/shm").expect("tmpfs CA scratch");
        crate::preview_ca::ensure_in(ca.path(), 0).unwrap();

        let holds_key = |root: &Path| -> Vec<PathBuf> {
            let mut found = Vec::new();
            let mut stack = vec![root.to_path_buf()];
            while let Some(dir) = stack.pop() {
                for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
                    let path = entry.path();
                    if path.is_dir() {
                        stack.push(path);
                    } else if std::fs::read(&path)
                        .is_ok_and(|b| String::from_utf8_lossy(&b).contains("PRIVATE KEY-----"))
                    {
                        found.push(path);
                    }
                }
            }
            found
        };

        unsafe {
            std::env::set_var("XDG_RUNTIME_DIR", disk.path());
            std::env::set_var("TILLANDSIAS_TEST_PREVIEW_TLS_SHM", shm.path());
        }
        let minted = prepare_tls("bnif-smoke", ca.path());
        let on_disk = holds_key(disk.path());
        let on_tmpfs = holds_key(shm.path());

        // No tmpfs at all: the shared-memory root on disk too.
        let disk2 = tempfile::tempdir_in(&target).unwrap();
        unsafe {
            std::env::set_var("XDG_RUNTIME_DIR", disk2.path());
            std::env::set_var("TILLANDSIAS_TEST_PREVIEW_TLS_SHM", disk2.path());
        }
        let refused = prepare_tls("bnif-smoke", ca.path());
        let on_disk2 = holds_key(disk2.path());
        restore();

        assert!(minted.is_ok(), "the mint itself works: {minted:?}");
        assert!(
            on_disk.is_empty(),
            "a PEM private key rests on disk: {on_disk:?}"
        );
        assert_eq!(on_tmpfs.len(), 1, "the leaf key is on tmpfs: {on_tmpfs:?}");
        assert!(
            refused.as_ref().is_err_and(|e| e.contains("no tmpfs")),
            "with no tmpfs the mint refuses by name: {refused:?}"
        );
        assert!(on_disk2.is_empty(), "and writes no key: {on_disk2:?}");
    }

    /// 1626-r4xm / 1713-1dnx: the preview's validation sites (validate_identity
    /// behind publish/status/stop, and unique_live_instance) admit the cloud
    /// project a lane was launched for, and still refuse any other label
    /// before Podman is asked anything (776-jcf3: no host-path lanes remain).
    #[test]
    fn preview_admits_the_launched_outside_project_and_no_other() {
        with_stub("exit 0", |log| {
            let refused = validate_identity("r4xm-preview", "default").unwrap_err();
            assert!(refused.contains("is not a known project"), "RED: {refused}");

            crate::local_projects::bind_launched_cloud_label("r4xm-preview").unwrap();
            validate_identity("r4xm-preview", "default").expect("GREEN: admitted");
            let rt = tokio::runtime::Runtime::new().unwrap();
            assert_eq!(
                rt.block_on(status("r4xm-preview", "default")).unwrap()["state"],
                "stopped"
            );
            let live = unique_live_instance("r4xm-preview").unwrap_err();
            assert!(
                live.contains("no live forge lane"),
                "past the label guard: {live}"
            );

            let calls_before = std::fs::read_to_string(log).unwrap_or_default();
            for err in [
                validate_identity("r4xm-preview-other", "default").unwrap_err(),
                unique_live_instance("r4xm-preview-other").unwrap_err(),
            ] {
                assert!(err.contains("is not a known project"), "NEGATIVE: {err}");
            }
            assert_eq!(
                std::fs::read_to_string(log).unwrap_or_default(),
                calls_before,
                "a refused label never reaches Podman"
            );
        });
    }

    /// Order 2696-sz78. A thread that does not hold the podman seam (the MCP
    /// `tools/list` fixtures reached `inspect` through `studio_key::enabled`)
    /// never runs the stub another test installed: it is refused before any
    /// binary, so the owning test's call log holds only its own calls. Red
    /// before 2696-sz78: the stray caller's `ps --all` landed in this log.
    #[test]
    fn an_unlocked_concurrent_inspect_never_reaches_the_owning_tests_stub() {
        with_stub("exit 0", |log| {
            let stray = std::thread::spawn(|| inspect("tillandsias-proj-web"));
            assert!(stray.join().unwrap().is_err(), "refused, not absent");
            // 2745-sgj7: the Vault checks other tests make on the side. Their
            // `inspect ... tillandsias-vault` landed in this log, rarely, in a
            // full parallel run.
            let stray = std::thread::spawn(|| {
                use crate::vault_bootstrap::{container_running, container_running_answer};
                (
                    container_running("tillandsias-vault"),
                    container_running_answer("tillandsias-vault"),
                )
            });
            assert_eq!(
                stray.join().unwrap(),
                (false, None),
                "not asked, so no answer"
            );
            assert_eq!(
                std::fs::read_to_string(log).unwrap_or_default(),
                "",
                "the stray caller wrote into the owning test's stub log"
            );
            assert_eq!(inspect("tillandsias-proj-web"), Ok(None));
            assert_eq!(
                std::fs::read_to_string(log).unwrap(),
                "ps --all --no-trunc --format {{.Names}} {{.ID}}\n",
                "the owning thread still reaches its stub"
            );
        });
    }

    #[test]
    fn inspect_failure_is_unknown_not_confirmed_absence() {
        with_stub("exit 125", |_| {
            assert!(inspect("tillandsias-proj-web").is_err());
            let rt = tokio::runtime::Runtime::new().unwrap();
            let value = rt.block_on(status("proj", "default")).unwrap();
            assert_eq!(value["state"], "unknown");
        });
        with_stub("exit 0", |_| {
            assert!(inspect("tillandsias-proj-web").unwrap().is_none());
            let rt = tokio::runtime::Runtime::new().unwrap();
            assert_eq!(
                rt.block_on(status("proj", "default")).unwrap()["state"],
                "stopped"
            );
        });
    }

    #[test]
    fn invalid_missing_and_conflicting_mutations_do_not_replace_runtime() {
        with_stub("exit 0", |log| {
            let rt = tokio::runtime::Runtime::new().unwrap();
            assert!(
                rt.block_on(publish("proj", "default", "deploy", None, false))
                    .unwrap_err()
                    .starts_with("invalid_runtime:")
            );
            assert!(
                rt.block_on(publish("proj", "default", "auto", None, false))
                    .unwrap_err()
                    .starts_with("live_worktree_unavailable:")
            );
            assert!(
                rt.block_on(reload("proj", "default", false))
                    .unwrap_err()
                    .starts_with("not_running:")
            );
            assert_eq!(
                rt.block_on(stop("proj", "default", false)).unwrap()["state"],
                "stopped"
            );
            let calls = std::fs::read_to_string(log).unwrap();
            assert!(
                !calls
                    .lines()
                    .any(|l| l.starts_with("run ") || l.starts_with("rm "))
            );
        });
        with_stub(
            "case \"$1\" in\nps) echo tillandsias-proj-web;;\ninspect) echo '[{\"State\":{\"Status\":\"running\"},\"Config\":{\"Labels\":{\"tillandsias.preview.lane\":\"other\"}}}]';;\nesac",
            |log| {
                let rt = tokio::runtime::Runtime::new().unwrap();
                assert!(
                    rt.block_on(stop("proj", "default", false))
                        .unwrap_err()
                        .starts_with("lane_conflict:")
                );
                assert!(
                    rt.block_on(reload("proj", "default", false))
                        .unwrap_err()
                        .starts_with("lane_conflict:")
                );
                assert!(
                    !std::fs::read_to_string(log)
                        .unwrap()
                        .lines()
                        .any(|l| l.starts_with("rm "))
                );
            },
        );
    }

    #[test]
    fn source_tuple_names_do_not_alias_and_tls_publish_is_loopback_only() {
        assert_ne!(
            crate::local_projects::ram_workspace_volume("a-b", "c"),
            crate::local_projects::ram_workspace_volume("a", "b-c")
        );
        with_stub("exit 0", |_| {
            // with_stub's scratch is the std temp dir: tmpfs on a Fedora host,
            // DISK inside a forge (yolanda, 2026-11-10: "no tmpfs to hold the
            // preview leaf key"), so this check's premise rode on the
            // substrate. Give the leaves a tmpfs home of their own, a private
            // scratch under /dev/shm, removed with the test. Without any tmpfs
            // the publish branch cannot be exercised: inside a container that
            // is skipped by name; on a host it stays a failure below.
            let shm = tempfile::tempdir_in("/dev/shm")
                .ok()
                .filter(|d| crate::on_tmpfs(d.path()));
            match &shm {
                Some(d) => unsafe {
                    std::env::set_var("TILLANDSIAS_TEST_PREVIEW_TLS_SHM", d.path());
                },
                None if Path::new("/run/.containerenv").exists()
                    || Path::new("/.dockerenv").exists() =>
                {
                    eprintln!(
                        "SKIP: source_tuple_names_do_not_alias_and_tls_publish_is_loopback_only: \
                         no tmpfs in this container (/dev/shm absent or not tmpfs), so the TLS \
                         publish branch cannot be exercised here; a host run covers it"
                    );
                    return;
                }
                None => {}
            }
            let root = router_dir();
            std::fs::create_dir_all(root.join("preview-tls")).unwrap();
            std::fs::write(root.join("preview-tls-port"), "18443").unwrap();
            let args = crate::build_router_run_args(Path::new("/ca"), "managed-router", 18080);
            // Rootful hosts (uid 0) omit the publish by design (1794-rf3a);
            // the live args must agree with whichever branch this uid takes.
            // ORDER 1902-hh7i: since 1901-bnif there is also no publish when
            // the leaves have no tmpfs home (preview_tls_dir), which is every
            // darwin host. Linux must keep that home, or this check would
            // stop exercising the publish branch without anyone noticing.
            let tls_home = crate::preview_tls_dir();
            #[cfg(target_os = "linux")]
            assert!(
                tls_home.is_ok(),
                "Linux lost the tmpfs home for preview leaves: {tls_home:?}"
            );
            assert_eq!(
                args.contains(&"127.0.0.1:18443:8443".into()),
                !crate::running_as_root() && tls_home.is_ok()
            );
            // Both branches, independent of the uid the gate runs as.
            let leaf = Path::new("/leaf");
            let rootless = crate::preview_listener_args(false, 18443, leaf);
            assert!(rootless.contains(&"-p".into()));
            assert!(rootless.contains(&"127.0.0.1:18443:8443".into()));
            let rootful = crate::preview_listener_args(true, 18443, leaf);
            assert!(!rootful.contains(&"-p".into()));
            assert!(!rootful.iter().any(|a| a.contains("18443:8443")));
            for set in [&rootless, &rootful, &args] {
                assert!(!set.iter().any(|a| a.contains("0.0.0.0")));
            }
            assert!(!args.iter().any(|a| a.contains("0.0.0.0:")
                || a.ends_with(":2019")
                || a.contains("intermediate.key")));
        });
    }

    #[test]
    fn profiles_accept_assets_only_and_refuse_ambiguity() {
        assert_eq!(select_profile("auto", &[]).unwrap(), Profile::Static);
        assert_eq!(
            select_profile("auto", &["wrangler.jsonc".into()]).unwrap(),
            Profile::Wrangler("wrangler.jsonc".into())
        );
        assert!(select_profile("auto", &["wrangler.json".into(), "wrangler.toml".into()]).is_err());
        assert!(select_profile("wrangler", &[]).is_err());
        assert!(
            select_profile("deploy", &[])
                .unwrap_err()
                .starts_with("invalid_runtime:")
        );
    }

    #[test]
    fn lane_and_launch_ownership_fail_closed() {
        let row = json!({"Config":{"Labels":{OWNER:"w1", FORGE:"launch-a"}}});
        assert!(check_owner(Some(&row), "w1", Some("launch-a")).is_ok());
        assert!(
            check_owner(Some(&row), "w2", None)
                .unwrap_err()
                .starts_with("lane_conflict:")
        );
        assert!(check_owner(Some(&row), "w1", Some("launch-b")).is_err());
        assert!(check_owner(Some(&json!({})), "w1", None).is_err());
        assert!(validate_components("../../secret", "default").is_err());
        assert!(validate_components("project", "../other").is_err());
        assert!(validate_components("tillandsias.org", "default").is_ok());
    }

    #[test]
    fn live_identity_requires_exact_listener_mount() {
        let row = json!({"State":{"Status":"running"},"Mounts":[{"Destination":"/run/host/tillandsias-mcp","Source":"/lane/proj-w1"}]});
        assert!(attributed_forge(&row, Path::new("/lane/proj-w1")));
        assert!(!attributed_forge(&row, Path::new("/lane/proj-w2")));
        assert!(!attributed_forge(
            &json!({"State":{"Status":"running"}}),
            Path::new("/lane/proj-w1")
        ));
    }

    #[test]
    fn live_tmpfs_reference_is_project_scoped_not_host_checkout() {
        let volume = crate::local_projects::ram_workspace_volume("proj", "w1");
        let row =
            json!({"Mounts":[{"Type":"volume","Name":volume,"Destination":"/home/forge/src"}]});
        assert_eq!(live_mount_source(&row, "proj", "w1").unwrap(), volume);
        assert!(live_mount_source(&row, "proj", "w2").is_err());
        assert!(
            live_mount_source(
                &json!({"Mounts":[{"Type":"tmpfs","Destination":"/home/forge/src"}]}),
                "proj",
                "w1"
            )
            .is_err()
        );
    }

    #[test]
    fn launch_is_read_only_private_and_has_no_host_port_or_token() {
        let live = LiveSource {
            forge_id: "launch-a".into(),
            volume: "ram-volume".into(),
            generation: "launch-generation".into(),
            root: "proj".into(),
            app_dir: None,
            configs: vec![],
        };
        let mount = subset_mount(&live, "var/html", "/srv/preview/var/html").unwrap();
        let args = build_local_preview_run_args(
            "tillandsias-proj-web",
            &live,
            "w1",
            &Profile::Wrangler("wrangler.jsonc".into()),
            &[
                mount,
                "approved-config:{\"assets\":{\"directory\":\"./var/html\"}}".into(),
            ],
        );
        let joined = args.join(" ");
        assert!(joined.contains("volume-subpath=proj/var/html,readonly=true"));
        assert!(joined.contains("TILLANDSIAS_WRANGLER_CONFIG=wrangler.jsonc"));
        assert!(joined.contains("HOME=/tmp/home"));
        assert!(joined.contains("TILLANDSIAS_APPROVED_CONFIG="));
        assert!(!joined.contains("experimental-remote-bindings"));
        assert!(!joined.contains("volume-subpath=proj/wrangler"));
        assert!(!args.iter().any(|s| s == "-p"
            || s.starts_with("--publish")
            || s.contains("TOKEN")
            || s == "deploy"));
        assert!(args.contains(&crate::versioned_image_tag(
            "web-wrangler",
            crate::VERSION.trim()
        )));
        assert!(joined.contains("dev --local --ip 0.0.0.0 --port 8080"));
        assert!(safe_relative(".").is_err());
        assert!(safe_relative("../other").is_err());
        assert!(safe_relative(".env").is_err());
    }

    /// Order 1663-6mns: a config whose build had to be stripped runs under
    /// the inspector's runtime name, for both the written file and --config;
    /// the label keeps the project's own name.
    #[test]
    fn a_stripped_runtime_config_runs_under_its_runtime_name() {
        let live = LiveSource {
            forge_id: "launch-a".into(),
            volume: "ram-volume".into(),
            generation: "launch-generation".into(),
            root: "proj".into(),
            app_dir: None,
            configs: vec![],
        };
        let mount = subset_mount(
            &live,
            "arkanoid-web-game/public",
            "/srv/preview/arkanoid-web-game/public",
        )
        .unwrap();
        let args = build_local_preview_run_args(
            "tillandsias-proj-web",
            &live,
            "w1",
            &Profile::Wrangler("wrangler.toml".into()),
            &[
                mount,
                "approved-config:{\"assets\":{\"directory\":\"arkanoid-web-game/public\"}}".into(),
                "approved-config-name:wrangler.toml.json".into(),
            ],
        );
        let joined = args.join(" ");
        assert!(
            joined.contains("TILLANDSIAS_WRANGLER_CONFIG=wrangler.toml.json"),
            "{joined}"
        );
        assert!(
            joined.contains("--config /srv/preview/wrangler.toml.json"),
            "{joined}"
        );
        assert!(
            !joined.contains("approved-config-name"),
            "the name is not a mount: {joined}"
        );
        assert!(
            joined.contains("volume-subpath=proj/arkanoid-web-game/public,readonly=true"),
            "{joined}"
        );
    }

    /// The inspector strips build from the runtime config (wrangler dev runs
    /// build.command at startup, measured) and names a TOML runtime .json.
    #[test]
    fn the_inspector_strips_build_from_the_runtime_config() {
        assert!(CONFIG_INSPECTOR.contains("experimental_readRawConfig"));
        assert!(CONFIG_INSPECTOR.contains("delete parsed.build;"));
        assert!(CONFIG_INSPECTOR.contains("delete e.build;"));
        assert!(CONFIG_INSPECTOR.contains("raw:runtime, runtime_name:runtimeName"));
    }

    #[test]
    fn a_dev_server_route_gets_the_projects_tls_site_and_leaf() {
        // Order 1637-5765: a browser.open window loads https only, so the
        // flutter dev route needs its own TLS site, bound to the PROJECT's
        // leaf, which must name the flutter host exactly.
        let mut dev =
            crate::RouterRoute::public_service("flutter.macron.dev", "tillandsias-x-flutter", 8080);
        dev.preview_tls = true;
        let rendered = crate::generate_dynamic_caddyfile(&[dev]);
        assert!(rendered.contains("https://flutter.macron.dev.localhost:8443"));
        assert!(
            rendered.contains("preview/macron.dev.crt /etc/tillandsias/preview/macron.dev.key"),
            "the dotted project's leaf, never `dev`: {rendered}"
        );
        assert_eq!(
            preview_san("macron.dev"),
            "DNS:www.macron.dev.localhost,DNS:flutter.macron.dev.localhost,DNS:comfyui.macron.dev.localhost,DNS:studio.macron.dev.localhost"
        );
        assert!(
            !preview_san("proj").contains('*'),
            "exact names only: a wildcard would vouch for hosts the router does not serve"
        );
    }

    /// Order 1763-nc9d: the operator's live finding. A project named
    /// `DEVxSD_gameJam` got no preview: the `_` refused the lane identity, and
    /// the mixed case minted a SAN and a resolver rule the browser (which
    /// lowercases hosts) never asks for. Every host-boundary caller must name
    /// the same label.
    #[test]
    fn preview_host_label_devxsd_gamejam_is_one_label_from_every_caller() {
        let project = "DEVxSD_gameJam";
        // Every caller is checked and every miss reported, so one red run
        // measures each hypothesis rather than stopping at the first.
        let mut misses = Vec::new();
        let identity = validate_components(project, "lane-1");
        if identity.is_err() {
            misses.push(format!("lane identity refused: {identity:?}"));
        }
        let hosts = preview_hosts(project);
        if hosts
            != [
                "www.devxsd-gamejam.localhost",
                "flutter.devxsd-gamejam.localhost",
                "comfyui.devxsd-gamejam.localhost",
                "studio.devxsd-gamejam.localhost",
            ]
        {
            misses.push(format!("preview_hosts: {hosts:?}"));
        }
        let san = preview_san(project);
        if san
            != "DNS:www.devxsd-gamejam.localhost,DNS:flutter.devxsd-gamejam.localhost,DNS:comfyui.devxsd-gamejam.localhost,DNS:studio.devxsd-gamejam.localhost"
        {
            misses.push(format!("leaf SAN: {san}"));
        }
        let rules = crate::browser_open::host_resolver_rules(project);
        if rules != "MAP *.devxsd-gamejam.localhost router:8443, MAP * ~NOTFOUND" {
            misses.push(format!("resolver rule: {rules}"));
        }
        let allowed = tillandsias_browser_mcp::allowlist::validate_with_preview(
            "https://www.devxsd-gamejam.localhost:8443/",
            project,
            Some(8443),
        );
        if let Err(deny) = allowed {
            misses.push(format!("browser.open allowlist: {deny}"));
        }
        let mut route = crate::RouterRoute::public_service(subdomain("www", project), "web", 8080);
        route.preview_tls = true;
        let caddy = crate::generate_dynamic_caddyfile(&[route]);
        if !caddy.contains("https://www.devxsd-gamejam.localhost:8443")
            || !caddy
                .contains("preview/devxsd-gamejam.crt /etc/tillandsias/preview/devxsd-gamejam.key")
        {
            misses.push(format!("router site or leaf file: {caddy}"));
        }
        let args = certificate_args(
            &format!("{}.localhost", subdomain("www", project)),
            Path::new("leaf.crt"),
            Path::new("leaf.csr"),
            Path::new("leaf.key"),
            Path::new("ca"),
            Path::new("leaf.ext"),
        );
        if !args[0].contains(&"/CN=www.devxsd-gamejam.localhost".to_string()) {
            misses.push(format!("leaf CN: {:?}", args[0]));
        }
        assert!(misses.is_empty(), "{}", misses.join("\n"));
    }

    /// Order 1935-svxq: `demon_attack` previewed as "serving" while every
    /// client got ERR_CONNECTION_CLOSED. The probe dials the router itself;
    /// a browser.open window dials the SNI forwarder, whose project suffix
    /// was the RAW name. This holds the probe's target and the forwarder's
    /// admission to one host, the one a client sends.
    #[test]
    fn preview_probe_uses_client_sni_for_underscore_project() {
        let project = "demon_attack";
        let port = 18443;
        let client_host = "www.demon-attack.localhost";
        let mut misses = Vec::new();
        // The probe names, verifies and sends SNI for the client's host.
        let (host, sni, dialed) = probe_target(project, port);
        if (host.as_str(), sni.as_str(), dialed) != (client_host, client_host, port) {
            misses.push(format!("probe target: {host} sni={sni} port={dialed}"));
        }
        if preview_hosts(project)[0] != host {
            misses.push(format!("preview_hosts[0]: {}", preview_hosts(project)[0]));
        }
        // The TLS front: the forwarder a window dials is started with the
        // project as forwarder_spec passes it; its rule must admit the
        // client's SNI for THIS project and refuse another project's.
        let handle = tillandsias_browser_mcp::launcher::ContainerHandle {
            container_name: "tillandsias-browser-demon_attack-0123456789ab".into(),
            network_name: "tillandsias-browser-net-0123456789ab".into(),
            profile_dir: std::path::PathBuf::from("/tmp/x"),
            cdp_socket: None,
            notice: None,
        };
        let argv = crate::browser_open::forwarder_spec(
            &handle,
            project,
            "w-0123456789ab",
            "10.0.42.7",
            &[port],
        )
        .build_run_argv()
        .unwrap();
        let fwd_project = argv
            .iter()
            .find_map(|a| a.strip_prefix("TILLANDSIAS_FWD_PROJECT="))
            .expect("forwarder is started with a project")
            .to_string();
        if !crate::browser_open::forwarder_admits_sni(&fwd_project, &sni) {
            misses.push(format!(
                "forwarder started with TILLANDSIAS_FWD_PROJECT={fwd_project} refuses SNI {sni}"
            ));
        }
        if crate::browser_open::forwarder_admits_sni(&fwd_project, "www.other.localhost") {
            misses.push("forwarder admits another project's SNI".into());
        }
        // The router keys its site and leaf on the same label.
        let mut route = crate::RouterRoute::public_service(subdomain("www", project), "web", 8080);
        route.preview_tls = true;
        let caddy = crate::generate_dynamic_caddyfile(&[route]);
        if !caddy.contains(&format!("https://{client_host}:8443"))
            || !caddy.contains("preview/demon-attack.crt /etc/tillandsias/preview/demon-attack.key")
        {
            misses.push(format!("router site or leaf file: {caddy}"));
        }
        // And the window's resolver sends that host to the forwarder.
        let rules = crate::browser_open::host_resolver_rules(project);
        if rules != "MAP *.demon-attack.localhost router:8443, MAP * ~NOTFOUND" {
            misses.push(format!("resolver rule: {rules}"));
        }
        assert!(misses.is_empty(), "{}", misses.join("\n"));
    }

    /// NEGATIVE CONTROL: a name that is already a valid host label is
    /// byte-identical at every caller, so no existing preview moves.
    #[test]
    fn preview_host_label_leaves_valid_names_unchanged() {
        for project in ["acme", "macron.dev", "tillandsias.org"] {
            assert_eq!(host_label(project), project);
            assert_eq!(
                preview_hosts(project)[0],
                format!("www.{project}.localhost")
            );
            assert_eq!(
                crate::browser_open::host_resolver_rules(project),
                format!("MAP *.{project}.localhost router:8443, MAP * ~NOTFOUND")
            );
            assert_eq!(validate_components(project, "default"), Ok(()));
            assert_eq!(
                host_label_collision(project, ["ACME", "Macron_Dev"]),
                Ok(())
            );
        }
    }

    #[test]
    fn preview_host_label_collision_refuses_only_the_mapped_name() {
        let err = host_label_collision("Foo_Bar", ["foo-bar", "Foo_Bar"]).unwrap_err();
        assert!(err.starts_with("preview_host_collision:"), "{err}");
        assert!(err.contains("'foo-bar'") && err.contains("rename"), "{err}");
        // Two mapped names that meet are both refused, whichever asks.
        assert!(host_label_collision("FOO_bar", ["Foo_Bar"]).is_err());
        // The valid name keeps its preview.
        assert_eq!(host_label_collision("foo-bar", ["Foo_Bar"]), Ok(()));
        // Itself in the known list is not a clash.
        assert_eq!(host_label_collision("Foo_Bar", ["Foo_Bar", "acme"]), Ok(()));
        // A raw name that maps to no host is refused at the lane identity.
        assert!(validate_components("___", "default").is_err());
    }

    #[test]
    fn tls_is_exact_san_and_preserves_http_and_private_routes() {
        let mut preview =
            crate::RouterRoute::public_service("www.proj", "tillandsias-proj-web", 8080);
        preview.preview_tls = true;
        let private = crate::RouterRoute::new("opencode.other", "tillandsias-other-forge", 4096);
        let rendered = crate::generate_dynamic_caddyfile(&[preview, private]);
        assert!(rendered.contains("https://www.proj.localhost:8443"));
        assert!(rendered.contains("http://www.proj.localhost:8080"));
        assert!(rendered.contains("forward_auth localhost:9090"));
        assert!(rendered.contains("proj.crt /etc/tillandsias/preview/proj.key"));
        let mut dotted = crate::RouterRoute::public_service("www.tillandsias.org", "preview", 8080);
        dotted.preview_tls = true;
        assert!(
            crate::generate_dynamic_caddyfile(&[dotted]).contains(
                "preview/tillandsias.org.crt /etc/tillandsias/preview/tillandsias.org.key"
            )
        );
        let args = certificate_args(
            "www.proj.localhost",
            Path::new("leaf.crt"),
            Path::new("leaf.csr"),
            Path::new("leaf.key"),
            Path::new("ca"),
            Path::new("leaf.ext"),
        );
        assert!(args[0].contains(&"/CN=www.proj.localhost".into()));
        assert!(
            !args
                .iter()
                .flatten()
                .any(|s| s.contains("trust") || s == "-CAcreateserial")
        );
    }

    #[cfg(feature = "tray")]
    #[test]
    fn a_preview_leaf_inside_the_margin_is_due_and_one_outside_is_not() {
        let tmp = tempfile::tempdir().unwrap();
        let ca = tempfile::tempdir().unwrap();
        crate::preview_ca::ensure_in(ca.path(), 0).unwrap();
        // 1898-hyhf: the CA key is encrypted at rest, so a -CAkey read takes
        // the session passphrase exactly as production does.
        let run = |args: &[&str]| {
            let mut cmd = std::process::Command::new("openssl");
            cmd.args(args);
            if args.contains(&"-CAkey") {
                cmd.args(crate::ca_key_store::key_in_args())
                    .envs(crate::ca_key_store::pass_env());
            }
            let status = cmd
                .current_dir(tmp.path())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status()
                .unwrap();
            assert!(status.success(), "{args:?}");
        };
        let ca_crt = ca.path().join(crate::preview_ca::CRT).display().to_string();
        let ca_key = ca.path().join(crate::preview_ca::KEY).display().to_string();
        std::fs::write(
            tmp.path().join("leaf.ext"),
            "subjectAltName=DNS:www.p.localhost\n",
        )
        .unwrap();
        for (project, days) in [("soon", "1"), ("later", "7")] {
            run(&[
                "req",
                "-new",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-subj",
                "/CN=www.p.localhost",
                "-keyout",
                &format!("{project}.key"),
                "-out",
                "leaf.csr",
            ]);
            run(&[
                "x509",
                "-req",
                "-in",
                "leaf.csr",
                "-CA",
                &ca_crt,
                "-CAkey",
                &ca_key,
                "-set_serial",
                "9",
                "-days",
                days,
                "-extfile",
                "leaf.ext",
                "-out",
                &format!("{project}.crt"),
            ]);
        }
        // 1761-bvyn: a 7-day leaf from ANOTHER issuer (the enclave CA, or a
        // rotated preview CA) is due as well.
        run(&[
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-subj",
            "/CN=leaf",
            "-days",
            "7",
            "-keyout",
            "foreign.key",
            "-out",
            "foreign.crt",
        ]);
        std::fs::write(tmp.path().join("broken.crt"), "not a certificate\n").unwrap();
        // 48 h margin: the 1-day leaf, the foreign one and the unreadable one
        // are due; the 7-day leaf and the .key files are not.
        assert_eq!(
            preview_leaves_due(tmp.path(), ca.path(), 48 * 60 * 60),
            vec![
                "broken".to_string(),
                "foreign".to_string(),
                "soon".to_string()
            ]
        );
    }

    #[test]
    fn unknown_is_not_stopped_and_host_trust_is_honest() {
        let value = result(
            "unknown",
            None,
            None,
            false,
            "runtime_unavailable: inspection failed",
        );
        assert_eq!(value["state"], "unknown");
        let trust = value["tls"]["host_trust"].as_str().unwrap();
        assert!(
            ["unknown", "verified", "untrusted"].contains(&trust),
            "{trust}"
        );
        // 1761-bvyn: the field is the stores' read-back, not a constant.
        let (want, why) = crate::host_trust::state(&crate::preview_ca::dir());
        assert_eq!(trust, want);
        assert_eq!(value["tls"]["diagnostic"], why);
        assert_eq!(value["route_ready"], false);
    }
}
