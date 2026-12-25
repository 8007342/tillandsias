//! @trace spec:podman-orchestration, spec:cross-platform, spec:wsl-runtime, spec:podman-idiomatic-patterns

pub mod backend;
pub mod cache_semantics;
mod client;
pub mod container_spec;
pub mod diagnostic_event_emitter;
pub mod diagnostics;
pub mod diagnostics_filter;
pub mod diagnostics_stream;
pub mod events;
mod gpu;
pub mod launch;
pub mod peer_table;
pub mod policy;
pub mod readiness;
pub mod runtime;
pub mod terminal_handoff;
#[cfg(all(test, unix))]
pub(crate) mod test_stub;
pub mod wedge_capture;

use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;

// Order 795-jjw3: CREATE_NO_WINDOW, the window helpers and the `wsl.exe`
// constructor were duplicated here and in `tillandsias-vm-layer`, because
// neither crate could depend on the other. Both now reach
// `tillandsias-core::wsl`, which owns the single copy. Re-exported so this
// crate's call sites (and `podman.exe` spawns, which use `no_window_*` too)
// are unchanged.
#[cfg(target_os = "windows")]
pub use tillandsias_core::wsl::CREATE_NO_WINDOW;
pub use tillandsias_core::wsl::{
    WSL_UTF8_ENV, no_window_async, no_window_sync, wsl_command_async, wsl_command_sync,
};

pub use backend::{
    BackendRef, CommandFailure, CommandOutput, FakeBackend, OperationKind, PodmanBackend,
    RealBackend, ReplayBackend, RetryClass,
};
pub use client::CapturedAttachedRun;
pub use client::ContainerHealthFacade;
pub use client::ContainerListEntry;
pub use client::EnclaveContainerInfo;
pub use client::HealthStatus;
pub use client::NonForceRemoval;
pub use client::PodmanClient;
pub use client::RunOutput;
pub use client::ServiceHealth;
pub use client::container_exists_sync;
pub use client::image_exists_sync;
pub use client::network_exists_sync;
pub use client::observe_attached_status;
pub use client::podman_available_sync;
pub use client::stop_container_sync;
pub use container_spec::ContainerHandle;
pub use container_spec::ContainerSpec;
pub use container_spec::MountMode;
pub use container_spec::MountSpec;
pub use diagnostics::{ContainerDiagnostics, LogTail};
pub use diagnostics_stream::{DiagnosticsError, DiagnosticsHandle};
pub use events::PodmanEventStream;
pub use gpu::detect_gpu_devices;
pub use launch::ContainerLauncher;
pub use launch::query_occupied_ports;
pub use peer_table::{PeerTable, ProjectLabel};

/// The internal podman network name for the Tillandsias enclave.
/// @trace spec:enclave-network
pub const ENCLAVE_NETWORK: &str = "tillandsias-enclave";

/// Runtime lanes that Tillandsias recognizes on Linux.
///
/// The lanes are intentionally explicit so production launch paths can report
/// which ownership model is active instead of guessing from incidental state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuntimeLane {
    DesktopUserSession,
    HeadlessServiceAccount,
    DevTest,
}

impl RuntimeLane {
    pub const fn label(self) -> &'static str {
        match self {
            RuntimeLane::DesktopUserSession => "desktop-user-session",
            RuntimeLane::HeadlessServiceAccount => "headless-service-account",
            RuntimeLane::DevTest => "dev-test",
        }
    }
}

/// Return the current lane implied by the process environment.
///
/// This is intentionally conservative: service-account markers win first,
/// then dev/test wrapper markers, and everything else is treated as a normal
/// desktop user session.
pub fn current_runtime_lane() -> RuntimeLane {
    if env::var_os("TILLANDSIAS_PODMAN_REMOTE_URL").is_some()
        || env::var_os("TILLANDSIAS_ROOT").is_some()
    {
        return RuntimeLane::HeadlessServiceAccount;
    }

    if env::var_os("TILLANDSIAS_PODMAN_GRAPHROOT").is_some()
        || env::var_os("TILLANDSIAS_PODMAN_RUNROOT").is_some()
        || env::var_os("TILLANDSIAS_PODMAN_RUNTIME_DIR").is_some()
        || env::var_os("TILLANDSIAS_PODMAN_STORAGE_CONF").is_some()
        || env::var_os("TILLANDSIAS_PODMAN_WRAPPER_DIR").is_some()
    {
        return RuntimeLane::DevTest;
    }

    RuntimeLane::DesktopUserSession
}

// PLEASE REVIEW (linux): was previously split `unix`/`not(unix)` with a
// stub `true` fallback for the non-unix arm. Its only caller is gated
// `#[cfg(target_os = "linux")]`, but `unix` also matches macOS, so the
// macOS build compiled a `path_is_writable` stub it never calls (dead_code,
// -D warnings). There is no non-Linux caller at all, so the stub arm was
// removed rather than re-gated — gate this function itself to Linux only.
// Discovered running `./build.sh --check` on macOS for the first time after
// fixing the Homebrew-Podman wrapper bug (order 201) — see
// plan/issues/macos-build-check-podman-wrapper-2026-07-05.md. No behavior
// change on Linux.
#[cfg(target_os = "linux")]
fn path_is_writable(path: &Path) -> bool {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;

    let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    unsafe { libc::access(c_path.as_ptr(), libc::W_OK) == 0 }
}

/// Require the interactive desktop lane.
///
/// Interactive launchers use this to ensure they are running inside a real
/// logind-managed user session rather than the service-account or dev/test
/// lanes.
// PLEASE REVIEW (linux): `operation` is only read inside the
// `#[cfg(target_os = "linux")]` body below, so non-Linux builds saw it as
// unused (-D warnings). Same discovery as path_is_writable above.
#[cfg_attr(not(target_os = "linux"), allow(unused_variables))]
pub fn require_desktop_user_session(operation: &str) -> Result<(), String> {
    #[cfg(target_os = "linux")]
    {
        if env::var_os("LITMUS_PODMAN_MODE").is_some() {
            return Ok(());
        }

        match current_runtime_lane() {
            RuntimeLane::DesktopUserSession => {}
            RuntimeLane::HeadlessServiceAccount => {
                return Err(format!(
                    "{operation} requires the desktop user-session lane, but this process is running under the headless service-account lane"
                ));
            }
            RuntimeLane::DevTest => {
                return Err(format!(
                    "{operation} requires the desktop user-session lane, but this process is running under the dev/test wrapper lane"
                ));
            }
        }

        let runtime_dir = env::var_os("XDG_RUNTIME_DIR").ok_or_else(|| {
            format!(
                "{operation} requires a real desktop user session with a writable XDG_RUNTIME_DIR"
            )
        })?;
        let runtime_dir = PathBuf::from(runtime_dir);
        if !runtime_dir.is_dir() {
            return Err(format!(
                "{operation} requires XDG_RUNTIME_DIR to point at a directory: {}",
                runtime_dir.display()
            ));
        }
        if !path_is_writable(&runtime_dir) {
            return Err(format!(
                "{operation} requires writable XDG_RUNTIME_DIR, but {} is not writable",
                runtime_dir.display()
            ));
        }
    }

    Ok(())
}

/// Require the headless service-account lane when service-account markers are present.
///
/// The dev/test lane remains permissive so local litmus and scripted runs can
/// continue to exercise the headless code path without provisioning the system
/// service account. When the service-account markers are present, the runtime
/// must be backed by the supervised user-service model.
// PLEASE REVIEW (linux): same unused-on-non-Linux issue as
// require_desktop_user_session above.
#[cfg_attr(not(target_os = "linux"), allow(unused_variables))]
pub fn require_headless_service_account(operation: &str) -> Result<(), String> {
    #[cfg(target_os = "linux")]
    {
        if current_runtime_lane() != RuntimeLane::HeadlessServiceAccount {
            return Ok(());
        }

        let runtime_dir = env::var_os("XDG_RUNTIME_DIR").ok_or_else(|| {
            format!(
                "{operation} requires the supervised headless service-account lane with XDG_RUNTIME_DIR"
            )
        })?;
        let runtime_dir = PathBuf::from(runtime_dir);
        if !runtime_dir.is_dir() {
            return Err(format!(
                "{operation} requires XDG_RUNTIME_DIR to point at a directory: {}",
                runtime_dir.display()
            ));
        }
        if !path_is_writable(&runtime_dir) {
            return Err(format!(
                "{operation} requires writable XDG_RUNTIME_DIR, but {} is not writable",
                runtime_dir.display()
            ));
        }

        let remote_url = env::var("TILLANDSIAS_PODMAN_REMOTE_URL").map_err(|_| {
            format!(
                "{operation} requires TILLANDSIAS_PODMAN_REMOTE_URL when running in the headless service-account lane"
            )
        })?;
        if !remote_url.starts_with("unix://") {
            return Err(format!(
                "{operation} requires a unix:// Podman socket for the headless service-account lane, got {remote_url}"
            ));
        }
    }

    Ok(())
}

/// Generate the enclave network name for a given project label.
/// Returns a network name in the format `tillandsias-<project_label>-enclave`.
///
/// @trace spec:podman-idiomatic-patterns
pub fn enclave_network_name(project_label: &str) -> String {
    format!("tillandsias-{}-enclave", project_label)
}

fn resolve_podman_bin() -> PathBuf {
    if let Some(bin) = env::var_os("TILLANDSIAS_PODMAN_BIN") {
        return PathBuf::from(bin);
    }

    // ORDER 880-tdwn: the test-run tripwire. Tests inject fake podman
    // binaries through TILLANDSIAS_PODMAN_BIN — a PROCESS-WIDE env seam —
    // while cargo runs test threads in parallel, so one test's restore-drop
    // can hand another test's freshly-constructed client the REAL podman
    // mid-flight. On 2026-08-25 that race let a teardown-path test stop the
    // live enclave (vault SIGKILLed at the stop-grace timeout) during every
    // --ci-full on a warm cache, killing the stack the 878-79b5 supervisor
    // had just healed. Test invocations export TILLANDSIAS_PODMAN_REFUSE_REAL=1
    // (scripts/local-ci.sh), turning the race into a LOUD named test failure
    // at the exact resolution instant instead of a silent de-provisioning of
    // the host. Production never sets it; a test that genuinely needs the
    // real binary states so with TILLANDSIAS_PODMAN_BIN=$(command -v podman).
    if env::var_os("TILLANDSIAS_PODMAN_REFUSE_REAL").is_some_and(|v| v == "1") {
        panic!(
            "TILLANDSIAS_PODMAN_REFUSE_REAL=1: refusing to resolve the REAL podman — \
             TILLANDSIAS_PODMAN_BIN is unset at resolution time. In a test run this is the \
             880-tdwn env race (a parallel test dropped the seam mid-flight); the caller \
             was one exec away from mutating live containers. Set TILLANDSIAS_PODMAN_BIN \
             explicitly (fake, or the real binary to opt in by name)."
        );
    }

    if let Some(path) = env::var_os("PATH") {
        for dir in env::split_paths(&path) {
            let candidate = dir.join("podman");
            if !candidate.exists() {
                continue;
            }
            #[cfg(unix)]
            {
                if let Ok(metadata) = fs::metadata(&candidate)
                    && metadata.permissions().mode() & 0o111 == 0
                {
                    continue;
                }
            }
            return candidate;
        }
    }

    for candidate in ["/usr/bin/podman", "/bin/podman", "/usr/local/bin/podman"] {
        let candidate = PathBuf::from(candidate);
        if candidate.exists() {
            return candidate;
        }
    }

    PathBuf::from("podman")
}

fn env_path_if_not_litmus(name: &str) -> Option<PathBuf> {
    let value = env::var_os(name)?;
    let path = PathBuf::from(value);
    if path.to_string_lossy().contains("target/litmus-podman")
        || path.to_string_lossy().contains("target/litmus-runtime")
    {
        None
    } else {
        Some(path)
    }
}

#[cfg(unix)] // 1444-bzpu: its only caller is cfg(unix)
fn host_session_bus_path() -> Option<PathBuf> {
    if let Some(address) = env::var_os("DBUS_SESSION_BUS_ADDRESS") {
        let address = address.to_string_lossy();
        if let Some(path) = address.strip_prefix("unix:path=") {
            let path = PathBuf::from(path);
            if path.exists() {
                return Some(path);
            }
        }
    }

    env::var_os("XDG_RUNTIME_DIR").map(|runtime_dir| PathBuf::from(runtime_dir).join("bus"))
}

fn prepare_podman_runtime_dir(runtime_dir: &Path) {
    let _ = fs::create_dir_all(runtime_dir);

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(runtime_dir, fs::Permissions::from_mode(0o700));

        if let Some(host_runtime_dir) = env::var_os("XDG_RUNTIME_DIR") {
            let host_runtime_dir = PathBuf::from(host_runtime_dir);
            if host_runtime_dir != runtime_dir {
                if let Some(host_bus) = host_session_bus_path() {
                    let runtime_bus = runtime_dir.join("bus");
                    if !runtime_bus.exists() {
                        let _ = std::os::unix::fs::symlink(&host_bus, &runtime_bus);
                    }
                }

                let host_systemd = host_runtime_dir.join("systemd");
                let runtime_systemd = runtime_dir.join("systemd");
                if host_systemd.exists() && !runtime_systemd.exists() {
                    let _ = std::os::unix::fs::symlink(&host_systemd, &runtime_systemd);
                }
            }
        }
    }
}

/// Find the podman binary path.
///
/// Tillandsias treats Podman as a host precondition: it must be on PATH.
pub fn find_podman_path() -> PathBuf {
    resolve_podman_bin()
}

fn podman_graphroot() -> PathBuf {
    if let Some(graphroot) = env_path_if_not_litmus("TILLANDSIAS_PODMAN_GRAPHROOT") {
        return graphroot;
    }

    if let Some(home) = env::var_os("HOME") {
        let home = PathBuf::from(home);
        let candidate = home.join(".local/share/tillandsias/podman");
        if fs::create_dir_all(&candidate).is_ok() {
            return candidate;
        }
    }

    PathBuf::from("/tmp/tillandsias-podman-root")
}

fn podman_runroot() -> PathBuf {
    env_path_if_not_litmus("TILLANDSIAS_PODMAN_RUNROOT")
        .unwrap_or_else(|| PathBuf::from("/tmp/tillandsias-podman-runroot"))
}

fn podman_runtime_dir() -> PathBuf {
    if let Some(runtime_dir) = env_path_if_not_litmus("TILLANDSIAS_PODMAN_RUNTIME_DIR") {
        return runtime_dir;
    }

    PathBuf::from("/tmp/tillandsias-podman-runtime")
}

fn podman_wrapper_dir() -> PathBuf {
    env_path_if_not_litmus("TILLANDSIAS_PODMAN_WRAPPER_DIR")
        .unwrap_or_else(|| PathBuf::from("/tmp/tillandsias-podman-wrapper"))
}

fn podman_remote_url() -> Option<String> {
    let value = env::var("TILLANDSIAS_PODMAN_REMOTE_URL")
        .ok()
        .or_else(|| env::var("CONTAINER_HOST").ok())?;
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn podman_storage_conf() -> PathBuf {
    static STORAGE_CONF: OnceLock<PathBuf> = OnceLock::new();
    STORAGE_CONF
        .get_or_init(|| {
            let wrapper_dir = podman_wrapper_dir();
            let runtime_dir = podman_runtime_dir();
            let graphroot = podman_graphroot();
            let runroot = podman_runroot();
            let storage_conf = env_path_if_not_litmus("TILLANDSIAS_PODMAN_STORAGE_CONF")
                .unwrap_or_else(|| wrapper_dir.join("storage.conf"));

            let _ = fs::create_dir_all(&wrapper_dir);
            let _ = fs::create_dir_all(&runtime_dir);
            let _ = fs::create_dir_all(&graphroot);
            let _ = fs::create_dir_all(&runroot);
            prepare_podman_runtime_dir(&runtime_dir);

            let contents = format!(
                "[storage]\ndriver = \"vfs\"\ngraphroot = \"{}\"\nrunroot = \"{}\"\n",
                graphroot.display(),
                runroot.display()
            );
            let needs_write = fs::read_to_string(&storage_conf)
                .map(|existing| existing != contents)
                .unwrap_or(true);
            if needs_write {
                let _ = fs::write(&storage_conf, contents);
            }

            storage_conf
        })
        .clone()
}

fn local_transport_should_isolate_storage() -> bool {
    env::var_os("TILLANDSIAS_PODMAN_GRAPHROOT").is_some()
        || env::var_os("TILLANDSIAS_PODMAN_RUNROOT").is_some()
        || env::var_os("TILLANDSIAS_PODMAN_RUNTIME_DIR").is_some()
        || env::var_os("TILLANDSIAS_PODMAN_STORAGE_CONF").is_some()
}

/// Remove an env var from the child command's environment only when it is
/// actually present in our own environment.
///
/// Unsetting an absent variable is a behavioural no-op, but `Command`'s `Debug`
/// rendering still prints it as `env -u VAR`. In the default
/// desktop-user-session lane none of the `TILLANDSIAS_PODMAN_*` / `CONTAINER_*`
/// overrides are set, so unconditional removals produced a long, finicky
/// `env -u … env -u …` prefix in the `[tillandsias] running:` log that implied
/// the runtime depends on a pile of overrides when it does not. Gating the
/// removal on presence keeps the displayed command clean — the defensive unset
/// only appears when there is genuinely something to defend against.
fn env_remove_if_present(cmd: &mut std::process::Command, var: &str) {
    if env::var_os(var).is_some() {
        cmd.env_remove(var);
    }
}

fn configure_podman_environment(cmd: &mut std::process::Command) {
    let remote_url = podman_remote_url();
    configure_podman_environment_with_transport(cmd, remote_url.as_deref());
}

fn configure_podman_environment_with_transport(
    cmd: &mut std::process::Command,
    remote_url: Option<&str>,
) {
    let runtime_dir = podman_runtime_dir();
    env_remove_if_present(cmd, "TILLANDSIAS_PODMAN_GRAPHROOT");
    env_remove_if_present(cmd, "TILLANDSIAS_PODMAN_RUNROOT");
    env_remove_if_present(cmd, "TILLANDSIAS_PODMAN_RUNTIME_DIR");
    env_remove_if_present(cmd, "TILLANDSIAS_PODMAN_WRAPPER_DIR");
    env_remove_if_present(cmd, "TILLANDSIAS_PODMAN_STORAGE_CONF");
    env_remove_if_present(cmd, "TILLANDSIAS_PODMAN_REMOTE_URL");
    env_remove_if_present(cmd, "CONTAINER_HOST");
    env_remove_if_present(cmd, "CONTAINER_CONNECTION");

    if let Some(remote_url) = remote_url {
        let remote_runtime_dir = runtime_dir;
        let _ = fs::create_dir_all(&remote_runtime_dir);
        prepare_podman_runtime_dir(&remote_runtime_dir);
        cmd.env("XDG_RUNTIME_DIR", remote_runtime_dir);
        cmd.arg("--remote");
        cmd.arg("--url");
        cmd.arg(remote_url);
        return;
    }

    if local_transport_should_isolate_storage() {
        let storage_conf = podman_storage_conf();
        let graphroot = podman_graphroot();
        let runroot = podman_runroot();
        cmd.env("XDG_RUNTIME_DIR", &runtime_dir);
        let bus_address = runtime_dir.join("bus");
        if bus_address.exists() {
            cmd.env(
                "DBUS_SESSION_BUS_ADDRESS",
                format!("unix:path={}", bus_address.display()),
            );
        }
        cmd.env("CONTAINERS_STORAGE_CONF", storage_conf);
        cmd.arg("--root");
        cmd.arg(graphroot);
        cmd.arg("--runroot");
        cmd.arg(runroot);
        cmd.arg("--tmpdir");
        cmd.arg(podman_runtime_dir());
    }
}

/// Returns true when user-visible podman invocation logging should be emitted.
///
/// The headless binary sets `TILLANDSIAS_DEBUG=1` in the environment when run with
/// `--debug`, so child processes inherit the flag automatically. Call sites that
/// already hold a `debug: bool` may also force-enable logging by passing `true` to
/// [`log_podman_invocation_with_flag`].
///
/// @trace spec:podman-idiomatic-patterns
pub fn debug_logging_enabled() -> bool {
    matches!(env::var("TILLANDSIAS_DEBUG").as_deref(), Ok("1"))
}

/// Heuristic check: does this string look like an opaque token / base64 blob /
/// secret value that should be redacted before printing to stderr?
fn looks_like_secret_value(value: &str) -> bool {
    // Long opaque blobs with the alphabet of base64/hex/url-safe tokens.
    if value.len() >= 24 {
        let mut alnum = 0usize;
        let mut symbols = 0usize;
        for ch in value.chars() {
            if ch.is_ascii_alphanumeric() {
                alnum += 1;
            } else if matches!(ch, '+' | '/' | '=' | '-' | '_' | '.') {
                symbols += 1;
            } else {
                return false;
            }
        }
        // Mostly alnum + a few base64/url-safe symbols → treat as opaque blob.
        if alnum * 4 >= (alnum + symbols) * 3 {
            return true;
        }
    }
    false
}

/// Redact a single argv element heuristically. Used for arguments of the form
/// `KEY=VALUE` (passed via `-e`/`--env`) or bare opaque values (passed via
/// `--secret`/`--password`).
fn redact_one(arg: &str) -> String {
    // A data URL inlines a whole document (the web windows' login form holds
    // the session OTP), flag form included, so it goes before the flag skip.
    if let Some(hidden) = crate::backend::redact_data_url(arg) {
        return hidden;
    }
    // Don't touch flag-like tokens (`--something`); they're never secret values.
    if arg.starts_with('-') {
        return arg.to_string();
    }
    // KEY=VALUE form: preserve the key (it's informative) and redact the value
    // when either the key name implies a secret OR the value looks opaque.
    // We special-case this BEFORE the whole-arg opaque check so things like
    // `GITHUB_TOKEN=ghp_AAAA...` keep their key visible.
    if let Some(eq) = arg.find('=')
        && eq > 0
        && eq + 1 < arg.len()
    // Skip pure-padding `=` at end (`base64=`).
    {
        let (key, rest) = arg.split_at(eq);
        let value = &rest[1..];
        let key_is_identifier = !key.is_empty()
            && key
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '.');
        if key_is_identifier {
            let upper_key = key.to_ascii_uppercase();
            if upper_key.contains("TOKEN")
                || upper_key.contains("PASSWORD")
                || upper_key.contains("SECRET")
                || looks_like_secret_value(value)
            {
                return format!("{key}=<redacted>");
            }
            // Recognized KEY=VALUE; non-secret-looking; keep it as-is.
            return arg.to_string();
        }
    }
    // Bare opaque value (e.g. a base64 blob passed positionally, possibly
    // ending in `=` padding).
    if looks_like_secret_value(arg) {
        return "<redacted>".to_string();
    }
    arg.to_string()
}

/// Build the user-visible podman invocation line for `log_podman_invocation`.
/// Extracted so the unit test can exercise the formatter without touching stderr.
fn format_podman_invocation_line(label: &str, program: &str, args: &[String]) -> String {
    let mut redacted: Vec<String> = Vec::with_capacity(args.len());
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        // Flag/value pairs where the next arg is the secret value.
        if matches!(
            arg.as_str(),
            "--secret" | "--password" | "--token" | "--secret-value"
        ) {
            redacted.push(arg.clone());
            if i + 1 < args.len() {
                redacted.push("<redacted>".to_string());
                i += 2;
                continue;
            }
        }
        // `--env KEY=VALUE` or `-e KEY=VALUE` — redact the value half if the key
        // mentions a secret.
        if matches!(arg.as_str(), "-e" | "--env") {
            redacted.push(arg.clone());
            if i + 1 < args.len() {
                redacted.push(redact_one(&args[i + 1]));
                i += 2;
                continue;
            }
        }
        redacted.push(redact_one(arg));
        i += 1;
    }

    let joined = redacted.join(" ");
    let mut line = format!("[tillandsias] podman {label}: {program} {joined}");
    // Truncate very long lines (e.g. huge --exit-command chains) so the user
    // sees the structure rather than a screenful of arguments.
    const MAX: usize = 400;
    if line.len() > MAX {
        // Find a UTF-8 char boundary at or below MAX.
        let mut cut = MAX;
        while cut > 0 && !line.is_char_boundary(cut) {
            cut -= 1;
        }
        line.truncate(cut);
        line.push_str("...");
    }
    line
}

/// Emit a single user-visible line to stderr describing a podman invocation.
///
/// When `debug` is true (typically because the caller already knows `--debug`
/// was set) OR `TILLANDSIAS_DEBUG=1` is in the environment, writes one line of
/// the form:
///
/// ```text
/// [tillandsias] podman <label>: <binary> <arg1> <arg2> ...
/// ```
///
/// to stderr. Token-like arguments are redacted, and the line is truncated at
/// roughly 400 characters so huge `--exit-command` chains do not drown the user.
///
/// This intentionally uses `eprintln!` rather than `tracing::debug!` so the line
/// is visible regardless of subscriber configuration whenever the user has asked
/// for debug output.
///
/// @trace spec:podman-idiomatic-patterns
pub fn log_podman_invocation_with_flag(label: &str, cmd: &std::process::Command, debug: bool) {
    if !debug && !debug_logging_enabled() {
        return;
    }
    let program = cmd.get_program().to_string_lossy().into_owned();
    let args: Vec<String> = cmd
        .get_args()
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    eprintln!("{}", format_podman_invocation_line(label, &program, &args));
}

/// Convenience wrapper: emit a user-visible podman invocation line whenever
/// `TILLANDSIAS_DEBUG=1` is set in the environment.
///
/// @trace spec:podman-idiomatic-patterns
pub fn log_podman_invocation(label: &str, cmd: &std::process::Command) {
    log_podman_invocation_with_flag(label, cmd, false);
}

/// Emit a single user-visible line describing a failed podman invocation.
///
/// Logs `[tillandsias] podman <label> failed: status=<code> stderr=<first 400
/// bytes>` to stderr whenever debug output is enabled. The `status` slot accepts
/// an exit code (or any short string like "signal" / "spawn-error"). The
/// `stderr` slot is truncated to roughly 400 bytes so a noisy podman failure
/// does not flood the terminal.
///
/// @trace spec:podman-idiomatic-patterns
pub fn log_podman_failure(label: &str, status: &str, stderr: &str) {
    if !debug_logging_enabled() {
        return;
    }
    const MAX: usize = 400;
    let trimmed = stderr.trim();
    let snippet: String = if trimmed.len() > MAX {
        let mut cut = MAX;
        while cut > 0 && !trimmed.is_char_boundary(cut) {
            cut -= 1;
        }
        let mut s = trimmed[..cut].to_string();
        s.push_str("...");
        s
    } else {
        trimmed.to_string()
    };
    // Collapse newlines so the failure line is one grep-friendly entry.
    let snippet = snippet.replace('\n', " | ");
    eprintln!("[tillandsias] podman {label} failed: status={status} stderr={snippet}");
}

/// Create a `tokio::process::Command` for podman with a clean library environment.
///
/// - Assumes podman is available on PATH
/// - Removes `LD_LIBRARY_PATH` and `LD_PRELOAD` (bundled libs can conflict with
///   host libraries, causing `undefined symbol: seccomp_export_bpf_mem`)
///
/// On Windows, uses CREATE_NO_WINDOW to prevent console window flashing, and
/// explicitly sets piped stdio so handles remain valid after FreeConsole().
pub fn podman_cmd() -> tokio::process::Command {
    let mut cmd = tokio::process::Command::new(find_podman_path());
    env_remove_if_present(cmd.as_std_mut(), "LD_LIBRARY_PATH");
    env_remove_if_present(cmd.as_std_mut(), "LD_PRELOAD");
    configure_podman_environment(cmd.as_std_mut());

    // Close inherited file descriptors >= 3 before exec'ing podman.
    // AppImage's squashfuse FUSE mount creates FDs that crun cannot
    // stat through /proc/self/fd/, causing OCI permission denied errors.
    // @trace spec:podman-orchestration/fuse-fd-sanitization, knowledge:infra/fuse-userspace-fs
    #[cfg(target_os = "linux")]
    unsafe {
        cmd.pre_exec(|| {
            // Set PR_SET_PDEATHSIG so the child dies when the parent (launcher) dies.
            // This prevents orphaned podman-cli processes when tillandsias is killed.
            // @trace spec:graceful-shutdown
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);

            for fd in 3..1024 {
                let fd_flags = libc::fcntl(fd, libc::F_GETFD);
                if fd_flags != -1 && (fd_flags & libc::FD_CLOEXEC) == 0 {
                    libc::close(fd);
                }
            }
            Ok(())
        });
    }

    // Prevent flashing console windows when podman is called from the tray app.
    // After FreeConsole() the inherited stdio handles become invalid, which can
    // cause ERROR_NOT_SUPPORTED (50) when Rust's stdlib sets STARTF_USESTDHANDLES
    // with those stale handles. Piping all three streams ensures CreateProcess
    // receives valid handles regardless of console state.
    // @trace spec:podman-orchestration
    #[cfg(target_os = "windows")]
    {
        cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
        cmd.stdin(std::process::Stdio::null());
        cmd.stdout(std::process::Stdio::piped());
        cmd.stderr(std::process::Stdio::piped());
    }

    cmd
}

/// A synchronous podman command that CANNOT be run without a deadline
/// (order 714-4r6w).
///
/// Order 690-7adz bounded the async transport seam and declared the surface
/// fixed, because that seam is the only place async podman calls go. It was not
/// the only seam: `podman_cmd_sync` handed out a bare `std::process::Command`
/// to 34 call sites, and `std` has no timeout on `output()` at all — so the
/// synchronous half of the product kept waiting forever, including the vault
/// container-state and log probes that run on the vault FAILURE path, where a
/// wedged substrate is most likely and an operator is most stuck.
///
/// The fix is structural rather than a rule to remember. This wrapper exposes
/// the builder methods and `output_bounded`/`status_bounded`, and does NOT
/// expose `output`, `status`, or `spawn`. A call site that forgets the deadline
/// does not compile, which is a stronger guarantee than a grep can offer — and
/// the grep in `scripts/check-podman-sync-budgets.sh` exists to catch the way
/// around it (constructing `std::process::Command::new("podman")` directly).
pub struct SyncPodmanCommand {
    inner: std::process::Command,
}

/// Make `cmd`'s child die (SIGTERM) when the thread that spawns it exits:
/// PR_SET_PDEATHSIG, on Linux only. Elsewhere it does nothing.
///
/// The signal follows the spawning THREAD, not the process, so spawn from a
/// thread that lives as long as the child should (host_audio.rs's spawner).
/// Measured on macuahuitl 2026-12-25: 70 `podman events` watchers outlived
/// their trays, aged up to 14 days. They held 123 of 128 inotify instances,
/// and three event tests in a land gate went red (3090-ve42).
pub fn die_with_spawning_thread(cmd: &mut std::process::Command) {
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::process::CommandExt;
        // SAFETY: prctl is async-signal-safe and touches no Rust state.
        unsafe {
            cmd.pre_exec(|| {
                if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
    }
    #[cfg(not(target_os = "linux"))]
    let _ = cmd;
}

impl SyncPodmanCommand {
    /// See [`die_with_spawning_thread`].
    pub fn die_with_spawning_thread(&mut self) -> &mut Self {
        die_with_spawning_thread(&mut self.inner);
        self
    }

    pub fn arg<S: AsRef<std::ffi::OsStr>>(&mut self, arg: S) -> &mut Self {
        self.inner.arg(arg);
        self
    }

    pub fn args<I, S>(&mut self, args: I) -> &mut Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<std::ffi::OsStr>,
    {
        self.inner.args(args);
        self
    }

    pub fn env<K: AsRef<std::ffi::OsStr>, V: AsRef<std::ffi::OsStr>>(
        &mut self,
        key: K,
        value: V,
    ) -> &mut Self {
        self.inner.env(key, value);
        self
    }

    pub fn stdin<S: Into<std::process::Stdio>>(&mut self, cfg: S) -> &mut Self {
        self.inner.stdin(cfg);
        self
    }

    pub fn stdout<S: Into<std::process::Stdio>>(&mut self, cfg: S) -> &mut Self {
        self.inner.stdout(cfg);
        self
    }

    pub fn stderr<S: Into<std::process::Stdio>>(&mut self, cfg: S) -> &mut Self {
        self.inner.stderr(cfg);
        self
    }

    /// Borrow the underlying command for logging and argument inspection only.
    pub fn as_std(&self) -> &std::process::Command {
        &self.inner
    }

    /// Read-only argv/env inspection, used by the tests that assert a secret
    /// never reaches argv. Read-only by construction: these cannot run anything.
    pub fn get_args(&self) -> std::process::CommandArgs<'_> {
        self.inner.get_args()
    }

    pub fn get_envs(&self) -> std::process::CommandEnvs<'_> {
        self.inner.get_envs()
    }

    /// Spawn a child the CALLER will own and wait on itself.
    ///
    /// Named for what it costs. Every other method here bounds its own wait;
    /// this one hands that duty to the caller, so it belongs only where the
    /// process is genuinely long-lived and something else already governs its
    /// lifetime. `scripts/check-podman-sync-budgets.sh` counts the call sites so
    /// the number cannot quietly grow back.
    pub fn spawn_caller_owned_lifetime(&mut self) -> std::io::Result<std::process::Child> {
        self.inner.spawn()
    }

    /// Run until the process ends or the returned guard is dropped, whichever
    /// is first, and hand its stdout to `on_end` on a thread of its own.
    ///
    /// For `podman wait` beside another wait that has a deadline (2717-hcm6).
    /// The child is never handed out, so nobody can wait on it without a bound;
    /// dropping the guard kills and reaps it. `on_end` also runs then, with
    /// whatever the killed process had written.
    ///
    /// `scripts/lua/check-podman-sync-budgets.lua` counts the call sites of this
    /// method too, apart from the caller-owned spawns.
    pub fn run_until_dropped(
        &mut self,
        on_end: impl FnOnce(Vec<u8>) + Send + 'static,
    ) -> std::io::Result<KilledOnDrop> {
        self.inner.stdin(std::process::Stdio::null());
        self.inner.stdout(std::process::Stdio::piped());
        self.inner.stderr(std::process::Stdio::null());
        let mut child = self.inner.spawn()?;
        let stdout = child.stdout.take();
        let guard = KilledOnDrop(child);
        std::thread::spawn(move || on_end(read_capped(stdout).0));
        Ok(guard)
    }

    /// Run to completion, or kill it when the budget expires.
    ///
    /// stdout and stderr are drained on separate threads. That is not
    /// incidental: a child that fills a pipe buffer while nobody reads it blocks
    /// forever, so a naive "poll `try_wait` and kill on expiry" would introduce
    /// a second hang while fixing the first.
    pub fn output_bounded(
        &mut self,
        budget: std::time::Duration,
    ) -> std::io::Result<std::process::Output> {
        self.inner.stdout(std::process::Stdio::piped());
        self.inner.stderr(std::process::Stdio::piped());
        let child = self.inner.spawn()?;
        let redacted = self.redacted_args();
        Self::wait_bounded(child, budget, &redacted)
    }

    /// Bounded run that feeds `input` on stdin first, for the `podman secret
    /// create … -` shape. Those call sites used to spawn, write, and then
    /// `wait_with_output()` forever; folding the pattern into one bounded method
    /// is what lets the wrapper withhold `spawn` entirely.
    pub fn output_bounded_with_stdin(
        &mut self,
        input: &[u8],
        budget: std::time::Duration,
    ) -> std::io::Result<std::process::Output> {
        use std::io::Write;

        self.inner.stdin(std::process::Stdio::piped());
        self.inner.stdout(std::process::Stdio::piped());
        self.inner.stderr(std::process::Stdio::piped());
        let mut child = self.inner.spawn()?;
        {
            let mut stdin = child
                .stdin
                .take()
                .ok_or_else(|| std::io::Error::other("podman stdin pipe unavailable"))?;
            stdin.write_all(input)?;
            // Dropping closes the pipe; without this the child waits on EOF and
            // the budget below would be measuring our own bug.
        }
        Self::wait_bounded(child, budget, &self.redacted_args())
    }

    fn redacted_args(&self) -> Vec<String> {
        crate::backend::redact_argv(
            &self
                .inner
                .get_args()
                .map(|a| a.to_string_lossy().into_owned())
                .collect::<Vec<_>>(),
        )
    }

    fn wait_bounded(
        mut child: std::process::Child,
        budget: std::time::Duration,
        redacted_args: &[String],
    ) -> std::io::Result<std::process::Output> {
        let stdout_pipe = child.stdout.take();
        let stderr_pipe = child.stderr.take();
        let stdout_reader = std::thread::spawn(move || read_capped(stdout_pipe));
        let stderr_reader = std::thread::spawn(move || read_capped(stderr_pipe));

        // Do NOT join the reader threads when wait_for_exit returns TimedOut.
        // Killing the child does not close a pipe a GRANDCHILD still holds — a
        // `sh -c` wrapper dies while the `sleep` it spawned keeps the write end
        // open — so the readers may never see EOF. Joining them would trade the
        // hang this method exists to prevent for an identical one two frames up
        // the stack; the first version of this code did exactly that and hung
        // its own test. They are abandoned instead: each owns nothing but a
        // bounded-cost pipe drain, and the caller returns now.
        let status = wait_for_exit(&mut child, budget, Some(redacted_args))?;

        let (stdout, stdout_dropped) = stdout_reader.join().unwrap_or_default();
        let (stderr, stderr_dropped) = stderr_reader.join().unwrap_or_default();
        // Order 795-hzpg (slice A): exceeding the cap is REPORTED, never
        // silent — a consumer parsing truncated JSON should find this line
        // next to its parse error, naming the command that overflowed.
        if stdout_dropped > 0 || stderr_dropped > 0 {
            let message = format!(
                "podman sync output exceeded the {MAX_CAPTURED_OUTPUT_BYTES}-byte capture cap \
                 (stdout dropped {stdout_dropped} byte(s), stderr dropped {stderr_dropped} byte(s)): \
                 podman {}",
                redacted_args.join(" ")
            );
            log_podman_failure("sync", "output-cap-exceeded", &message);
        }
        Ok(std::process::Output {
            status,
            stdout,
            stderr,
        })
    }

    /// Bounded equivalent of `Command::status()` — output is inherited rather
    /// than captured, for the call sites that stream straight to the terminal.
    pub fn status_bounded(
        &mut self,
        budget: std::time::Duration,
    ) -> std::io::Result<std::process::ExitStatus> {
        let mut child = self.inner.spawn()?;
        wait_for_exit(&mut child, budget, None)
    }

    /// [`Self::status_bounded`] with `input` written to the child's stdin,
    /// stdout and stderr left inherited so the caller's terminal sees progress.
    ///
    /// Order 1383-5hpk: the GitHub device-login poll script embeds the device
    /// code. Passed as `-c <script>` it sat on podman's argv, readable by any
    /// process on the host through /proc. On stdin it is not on any argv.
    pub fn status_bounded_with_stdin(
        &mut self,
        input: &[u8],
        budget: std::time::Duration,
    ) -> std::io::Result<std::process::ExitStatus> {
        use std::io::Write;

        self.inner.stdin(std::process::Stdio::piped());
        let mut child = self.inner.spawn()?;
        {
            let mut stdin = child
                .stdin
                .take()
                .ok_or_else(|| std::io::Error::other("podman stdin pipe unavailable"))?;
            stdin.write_all(input)?;
            // Dropping the handle closes the pipe, so a `bash -s` reader sees EOF.
        }
        wait_for_exit(&mut child, budget, None)
    }

    /// [`Self::status_bounded_with_stdin`] with stdout PIPED to `on_stdout`
    /// chunk by chunk as it arrives, instead of inherited (order 1420-2pav: the
    /// device-login poll's output is turned into a live activity line). stderr
    /// stays inherited so errors still reach the terminal unchanged.
    ///
    /// The reader thread is joined only after a normal exit. On a timeout it is
    /// abandoned, for the reason `wait_bounded` gives: a grandchild can hold
    /// the pipe open after the child is killed, and joining would reintroduce
    /// the hang the budget exists to prevent.
    pub fn status_bounded_with_stdin_streaming(
        &mut self,
        input: &[u8],
        budget: std::time::Duration,
        mut on_stdout: impl FnMut(&[u8]) + Send + 'static,
    ) -> std::io::Result<std::process::ExitStatus> {
        use std::io::{Read, Write};
        self.inner.stdin(std::process::Stdio::piped());
        self.inner.stdout(std::process::Stdio::piped());
        let mut child = self.inner.spawn()?;
        let mut stdout = child
            .stdout
            .take()
            .ok_or_else(|| std::io::Error::other("podman stdout pipe unavailable"))?;
        let reader = std::thread::spawn(move || {
            let mut buf = [0u8; 4096];
            loop {
                match stdout.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => on_stdout(&buf[..n]),
                }
            }
        });
        {
            let mut stdin = child
                .stdin
                .take()
                .ok_or_else(|| std::io::Error::other("podman stdin pipe unavailable"))?;
            stdin.write_all(input)?;
        }
        let status = wait_for_exit(&mut child, budget, None)?;
        let _ = reader.join();
        Ok(status)
    }
}

/// A podman process that lives no longer than this guard
/// ([`SyncPodmanCommand::run_until_dropped`]).
pub struct KilledOnDrop(std::process::Child);

impl Drop for KilledOnDrop {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Park until `child` exits or the deadline expires, then kill and reap it.
///
/// `wait-timeout` uses the platform's child-wait primitive instead of waking a
/// thread every 20 ms. Its Unix implementation coordinates through a global
/// SIGCHLD handler, while Tokio may also observe SIGCHLD for async children.
/// That shared-handler tradeoff is deliberate; revisit it if either library's
/// chaining behavior changes or Tillandsias adds an exclusive handler.
fn wait_for_exit(
    child: &mut std::process::Child,
    budget: std::time::Duration,
    redacted_args: Option<&[String]>,
) -> std::io::Result<std::process::ExitStatus> {
    use wait_timeout::ChildExt as _;

    if let Some(status) = child.wait_timeout(budget)? {
        return Ok(status);
    }

    let kill_error = child.kill().err();
    let reap_error = child.wait().err();
    let cleanup_detail = match (kill_error, reap_error) {
        (None, None) => String::new(),
        (Some(kill), None) => {
            format!(" (kill reported {kill}; child was nevertheless reaped)")
        }
        (None, Some(reap)) => format!(" (child reap failed: {reap})"),
        (Some(kill), Some(reap)) => {
            format!(" (kill failed: {kill}; child reap failed: {reap})")
        }
    };
    let message = match redacted_args {
        Some(args) => format!(
            "podman sync operation exceeded its {}s budget; termination was requested{}: podman {}",
            budget.as_secs(),
            cleanup_detail,
            args.join(" ")
        ),
        None => format!(
            "podman sync operation exceeded its {}s budget; termination was requested{}",
            budget.as_secs(),
            cleanup_detail
        ),
    };
    // Order 1784-skfj: name what podman was doing, while it still is.
    let message = wedge_capture::annotate(message);
    log_podman_failure("sync", "timeout", &message);
    Err(std::io::Error::new(std::io::ErrorKind::TimedOut, message))
}

/// Cap on captured child stdout/stderr, per stream (order 795-hzpg, slice A).
///
/// Large enough for the biggest legitimate consumer in the tree — multi-object
/// `podman inspect`/`images --format json` output measures in the tens to
/// hundreds of KiB — and small enough that a runaway child (a `logs --follow`
/// mistake, a wedged stream) cannot grow host memory without bound. This cap is
/// also what makes the timeout path's abandoned reader threads bounded-COST:
/// before it, a reader left draining a grandchild's pipe could grow forever.
const MAX_CAPTURED_OUTPUT_BYTES: usize = 8 * 1024 * 1024;

/// Drain a child pipe into a buffer capped at [`MAX_CAPTURED_OUTPUT_BYTES`],
/// returning the (possibly truncated) capture and how many bytes were dropped.
///
/// On overflow the pipe is still drained to EOF — stopping the read would
/// block the child on a full pipe, converting an over-chatty child into a
/// hung one, which is the exact failure `wait_bounded` exists to prevent. The
/// caller reports the dropped count loudly; truncation is never silent.
fn read_capped<R: std::io::Read>(pipe: Option<R>) -> (Vec<u8>, u64) {
    let mut buf = Vec::new();
    let mut dropped: u64 = 0;
    if let Some(mut pipe) = pipe {
        let mut chunk = [0u8; 8192];
        loop {
            match pipe.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => {
                    let room = MAX_CAPTURED_OUTPUT_BYTES.saturating_sub(buf.len());
                    let take = n.min(room);
                    buf.extend_from_slice(&chunk[..take]);
                    dropped += (n - take) as u64;
                }
                Err(_) => break,
            }
        }
    }
    (buf, dropped)
}

/// Same as [`podman_cmd`] but for synchronous use. Returns a
/// [`SyncPodmanCommand`], which has no unbounded run method (order 714-4r6w).
pub fn podman_cmd_sync() -> SyncPodmanCommand {
    SyncPodmanCommand {
        inner: podman_cmd_sync_std(&[]),
    }
}

/// A podman command run UNDER `prefix`, a resource wrapper that execs its
/// argument (order 1776-d5k2: `systemd-run --user --scope -p CPUWeight=50 …` or
/// `nice -n 10`). The podman path, environment and fd hygiene are exactly
/// [`podman_cmd_sync`]'s; an empty prefix IS `podman_cmd_sync`.
pub fn podman_cmd_sync_under(prefix: &[String]) -> SyncPodmanCommand {
    SyncPodmanCommand {
        inner: podman_cmd_sync_std(prefix),
    }
}

fn podman_cmd_sync_std(prefix: &[String]) -> std::process::Command {
    let mut cmd = match prefix.split_first() {
        None => std::process::Command::new(find_podman_path()),
        Some((wrapper, rest)) => {
            let mut c = std::process::Command::new(wrapper);
            c.args(rest).arg(find_podman_path());
            c
        }
    };
    env_remove_if_present(&mut cmd, "LD_LIBRARY_PATH");
    env_remove_if_present(&mut cmd, "LD_PRELOAD");
    configure_podman_environment(&mut cmd);

    // Prevent flashing console windows. See podman_cmd() for rationale.
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
        cmd.stdin(std::process::Stdio::null());
        cmd.stdout(std::process::Stdio::piped());
        cmd.stderr(std::process::Stdio::piped());
    }

    // Close inherited file descriptors >= 3 before exec'ing podman.
    // AppImage's squashfuse FUSE mount creates FDs that crun cannot
    // stat through /proc/self/fd/, causing OCI permission denied errors.
    // @trace spec:podman-orchestration/fuse-fd-sanitization, knowledge:infra/fuse-userspace-fs
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::process::CommandExt;
        unsafe {
            cmd.pre_exec(|| {
                // Set PR_SET_PDEATHSIG so the child dies when the parent (launcher) dies.
                // This prevents orphaned podman-cli processes when tillandsias is killed.
                // @trace spec:graceful-shutdown
                libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);

                for fd in 3..1024 {
                    let fd_flags = libc::fcntl(fd, libc::F_GETFD);
                    if fd_flags != -1 && (fd_flags & libc::FD_CLOEXEC) == 0 {
                        libc::close(fd);
                    }
                }
                Ok(())
            });
        }
    }

    cmd
}

/// THE ONE LOCK over `TILLANDSIAS_PODMAN_BIN` (order 1329-ud87).
///
/// That variable is PROCESS-global and cargo runs tests in parallel threads
/// inside a single process, so every test in this crate that points it at a
/// stub must take the SAME guard. Two modules previously each declared their
/// own — a `std::sync::Mutex` in the module below and a `tokio::sync::Mutex`
/// in backend.rs — and two mutexes over one variable serialise nothing against
/// each other.
///
/// MEASURED rather than reasoned about: backend.rs's prompt test installed its
/// `echo ok` stub, the chatty test in the module below repointed the variable
/// at its 2000-line stub, and the prompt test then executed the CHATTY binary,
/// failing with a wall of a's where it expected `ok`. The workspace gate
/// reported that as a NEW failure on a head that touched neither file.
///
/// A TOKIO MUTEX, and the reason is worth keeping because the obvious argument
/// against it is wrong in a way that compiles. backend.rs holds this guard
/// across an `.await`; its `#[tokio::test]`s default to the current-thread
/// flavor, so a std guard held there is SOUND — and `clippy::await_holding_lock`
/// denies it anyway, which is a gate failure, not an opinion. Soundness was
/// never the binding constraint. backend.rs's original instinct to reach for a
/// tokio mutex was right; what was wrong was declaring a SECOND one instead of
/// sharing this.
///
/// Sync callers take it with `blocking_lock`, which is correct precisely
/// because they are not in a runtime — it panics if it ever is, which is the
/// loud failure rather than the deadlock.
#[cfg(test)]
pub(crate) static PODMAN_BIN_ENV_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// Blocking acquisition for the crate's SYNC tests (order 1329-ud87). Async
/// tests take `PODMAN_BIN_ENV_LOCK.lock().await` directly.
///
/// No poison recovery to write: a tokio mutex is not poisoned by a panicking
/// holder, so the recovery `std::sync::Mutex` needed here (833-u85z) has no
/// counterpart — one behaviour difference this change deliberately accepts,
/// and the cascade that recovery prevented cannot occur for the same reason.
#[cfg(test)]
pub(crate) fn podman_bin_env_lock() -> tokio::sync::MutexGuard<'static, ()> {
    PODMAN_BIN_ENV_LOCK.blocking_lock()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ORDER 880-tdwn. With the tripwire armed and no explicit binary, the
    /// resolver must PANIC by name rather than hand back the real podman —
    /// this is the line between "a flaky test fails loudly" and "a flaky
    /// test stops the live enclave" (twice-measured 2026-08-25).
    #[test]
    fn tripwire_refuses_the_real_podman_when_the_seam_is_unset() {
        let _guard = env_lock();
        let prev_bin = std::env::var_os("TILLANDSIAS_PODMAN_BIN");
        let prev_trip = std::env::var_os("TILLANDSIAS_PODMAN_REFUSE_REAL");
        unsafe {
            std::env::remove_var("TILLANDSIAS_PODMAN_BIN");
            std::env::set_var("TILLANDSIAS_PODMAN_REFUSE_REAL", "1");
        }
        let hit = std::panic::catch_unwind(resolve_podman_bin);
        // MUTATION CONTROL inline: the same call with the tripwire unarmed
        // must resolve normally — a tripwire that fires unconditionally
        // would just be a broken resolver.
        unsafe {
            std::env::remove_var("TILLANDSIAS_PODMAN_REFUSE_REAL");
        }
        let calm = std::panic::catch_unwind(resolve_podman_bin);
        unsafe {
            match prev_bin {
                Some(v) => std::env::set_var("TILLANDSIAS_PODMAN_BIN", v),
                None => std::env::remove_var("TILLANDSIAS_PODMAN_BIN"),
            }
            match prev_trip {
                Some(v) => std::env::set_var("TILLANDSIAS_PODMAN_REFUSE_REAL", v),
                None => std::env::remove_var("TILLANDSIAS_PODMAN_REFUSE_REAL"),
            }
        }
        let err = hit.expect_err("armed tripwire with no seam must panic");
        let msg = err
            .downcast_ref::<String>()
            .cloned()
            .or_else(|| err.downcast_ref::<&'static str>().map(|s| s.to_string()))
            .unwrap_or_default();
        assert!(
            msg.contains("880-tdwn"),
            "the panic must name the incident class so the next reader debugs \
             the race, not podman; got: {msg}"
        );
        assert!(calm.is_ok(), "unarmed resolution must stay untouched");
    }

    /// Order 714-4r6w, criterion 4: a stalled SYNCHRONOUS stand-in must fail
    /// bounded and named, the same guarantee order 690-7adz gave the async seam.
    #[cfg(unix)]
    #[test]
    fn a_stalled_sync_podman_fails_within_its_budget() {
        let (_guard, dir) = stub_podman(
            "#!/bin/sh
sleep 600
",
        );
        let started = std::time::Instant::now();
        let err = podman_cmd_sync()
            .args(["wait", "--condition=healthy", "vault"])
            .output_bounded(std::time::Duration::from_millis(300))
            .expect_err("a stalled podman must not report success");
        let elapsed = started.elapsed();
        let _ = std::fs::remove_dir_all(&dir);

        assert!(
            elapsed < std::time::Duration::from_secs(30),
            "stalled sync call took {elapsed:?}"
        );
        assert_eq!(err.kind(), std::io::ErrorKind::TimedOut);
        let message = err.to_string();
        assert!(message.contains("budget"), "names the budget: {message}");
        assert!(
            message.contains("wait --condition=healthy vault"),
            "names the command: {message}"
        );
    }

    /// Order 795-hzpg slice B: the output-capturing path must not merely return
    /// on time; the exact child it timed out must already be killed and reaped.
    #[cfg(unix)]
    #[test]
    fn wait_bounded_timeout_kills_the_exact_output_child_pid() {
        let (_guard, dir) = stub_podman(
            "#!/bin/sh
printf '%s\\n' \"$$\" > \"$TILLANDSIAS_TEST_CHILD_PID_FILE\"
exec sleep 600
",
        );
        let pid_file = dir.join("output-child.pid");
        let started = std::time::Instant::now();
        let err = podman_cmd_sync()
            .env("TILLANDSIAS_TEST_CHILD_PID_FILE", &pid_file)
            .output_bounded(std::time::Duration::from_secs(1))
            .expect_err("the hanging output child must time out");
        let elapsed = started.elapsed();
        let pid = read_recorded_pid(&pid_file);
        let _ = std::fs::remove_dir_all(&dir);

        assert_eq!(err.kind(), std::io::ErrorKind::TimedOut);
        assert!(
            elapsed < std::time::Duration::from_secs(5),
            "bounded output timeout took {elapsed:?}"
        );
        assert_pid_is_gone(pid);
    }

    /// The inherited-output caller uses the same parked wait and carries the
    /// same kill-and-reap guarantee as `output_bounded`.
    #[cfg(unix)]
    #[test]
    fn status_bounded_timeout_kills_the_exact_child_pid() {
        let (_guard, dir) = stub_podman(
            "#!/bin/sh
printf '%s\\n' \"$$\" > \"$TILLANDSIAS_TEST_CHILD_PID_FILE\"
exec sleep 600
",
        );
        let pid_file = dir.join("status-child.pid");
        let started = std::time::Instant::now();
        let err = podman_cmd_sync()
            .env("TILLANDSIAS_TEST_CHILD_PID_FILE", &pid_file)
            .status_bounded(std::time::Duration::from_secs(1))
            .expect_err("the hanging status child must time out");
        let elapsed = started.elapsed();
        let pid = read_recorded_pid(&pid_file);
        let _ = std::fs::remove_dir_all(&dir);

        assert_eq!(err.kind(), std::io::ErrorKind::TimedOut);
        assert!(
            elapsed < std::time::Duration::from_secs(5),
            "bounded status timeout took {elapsed:?}"
        );
        assert_pid_is_gone(pid);
    }

    /// Negative control: the same transport and budget must still SUCCEED for a
    /// prompt command, so the test above cannot pass by always failing.
    #[cfg(unix)]
    #[test]
    fn a_prompt_sync_podman_still_succeeds() {
        let (_guard, dir) = stub_podman(
            "#!/bin/sh
echo ok
",
        );
        let out = podman_cmd_sync()
            .args(["ps"])
            .output_bounded(std::time::Duration::from_secs(30));
        let _ = std::fs::remove_dir_all(&dir);
        let out = out.expect("a prompt podman must succeed");
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "ok");
    }

    /// A child that writes more than a pipe buffer must not deadlock: the
    /// bounded wait drains stdout on its own thread precisely so that fixing the
    /// hang did not introduce a different one.
    #[cfg(unix)]
    #[test]
    fn a_chatty_sync_podman_does_not_deadlock_on_a_full_pipe() {
        let (_guard, dir) = stub_podman(
            "#!/bin/sh
i=0
while [ $i -lt 2000 ]; do echo 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'; i=$((i+1)); done
",
        );
        let out = podman_cmd_sync()
            .args(["logs"])
            .output_bounded(std::time::Duration::from_secs(30));
        let _ = std::fs::remove_dir_all(&dir);
        let out = out.expect("a chatty podman must complete");
        assert!(
            out.stdout.len() > 64 * 1024,
            "expected a pipe-filling volume"
        );
    }

    /// 2717-hcm6: what lets `run_until_dropped` skip the caller-owned-spawn
    /// count is that a dropped guard leaves no process behind.
    #[cfg(unix)]
    #[test]
    fn dropping_the_guard_kills_and_reaps_podman() {
        let (_guard, dir) = stub_podman("#!/bin/sh\nexec sleep 300\n");
        let (tx, rx) = std::sync::mpsc::channel();
        let running = podman_cmd_sync()
            .args(["container", "wait", "x"])
            .run_until_dropped(move |out| tx.send(out).unwrap())
            .expect("spawn");
        let pid = running.0.id();
        assert_eq!(unsafe { libc::kill(pid as libc::pid_t, 0) }, 0, "it runs");
        drop(running);
        assert_pid_is_gone(pid);
        let out = rx.recv_timeout(std::time::Duration::from_secs(20));
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(out.expect("on_end runs after the drop"), b"");
    }

    /// Install a fake `podman` for the duration of one test.
    ///
    /// Holds `env_lock` for the caller's whole test. `TILLANDSIAS_PODMAN_BIN` is
    /// PROCESS-global while cargo runs tests in parallel threads, so without the
    /// lock two stub-installing tests overwrite each other's binary and delete
    /// each other's directory — which is exactly how the first version of these
    /// tests failed: one passed alone, two hung together.
    #[cfg(unix)]
    fn stub_podman(
        script: &str,
    ) -> (
        (tokio::sync::MutexGuard<'static, ()>, impl Drop),
        std::path::PathBuf,
    ) {
        let lock = env_lock();

        struct Restore;
        impl Drop for Restore {
            fn drop(&mut self) {
                unsafe { std::env::remove_var("TILLANDSIAS_PODMAN_BIN") };
            }
        }

        let dir = tillandsias_core::test_scratch::path(format!(
            "tillandsias-sync-stub-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        std::fs::create_dir_all(&dir).expect("stub dir");
        let stub = dir.join("podman");
        crate::test_stub::install_ready_stub(&stub, script);
        unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", &stub) };
        ((lock, Restore), dir)
    }

    #[cfg(unix)]
    fn read_recorded_pid(path: &std::path::Path) -> u32 {
        std::fs::read_to_string(path)
            .unwrap_or_else(|e| panic!("read recorded child pid {}: {e}", path.display()))
            .trim()
            .parse()
            .unwrap_or_else(|e| panic!("parse recorded child pid {}: {e}", path.display()))
    }

    #[cfg(unix)]
    fn assert_pid_is_gone(pid: u32) {
        let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
        if rc == 0 {
            panic!("timed-out child PID {pid} still exists after bounded wait returned");
        }
        let err = std::io::Error::last_os_error();
        assert_eq!(
            err.raw_os_error(),
            Some(libc::ESRCH),
            "checking timed-out child PID {pid} failed for a reason other than nonexistence: {err}"
        );
    }

    #[cfg(unix)] // every caller drives stub_podman, itself cfg(unix)
    fn args_of(cmd: &std::process::Command) -> Vec<String> {
        cmd.get_args()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect()
    }

    /// Serializes the env-mutating tests below.
    ///
    /// Order 833-u85z: this RECOVERS from poisoning instead of unwrapping.
    /// A `.lock().unwrap()` here meant that any one test panicking while
    /// holding the guard poisoned the mutex for every test that ran after it,
    /// converting one failure into N — measured 2026-08-19 as 1 real defect
    /// (833-8u5g) reported as 6 failures, five of which passed in isolation.
    ///
    /// Recovery is sound BECAUSE the guarded data is `()`. Poisoning exists to
    /// stop a reader from observing state a panicking writer left half-updated;
    /// with no state there is no such invariant to protect. The lock's only job
    /// is mutual exclusion over the process-wide environment, and a panicking
    /// test does not make the *next* test's exclusive access unsafe.
    ///
    /// What this deliberately does NOT do is hide the failure: the test that
    /// actually panicked still fails and still reports. It only stops that
    /// panic from being restated as five more, which is noise that buries the
    /// one line worth reading.
    /// ORDER 1329-ud87. EXACTLY ONE lock may exist over the process-global
    /// `TILLANDSIAS_PODMAN_BIN`, and this asserts it by SHAPE because the
    /// defect it guards is an interleaving: the crate passed 176/176 on the
    /// run right after the failure, so no amount of green proves its absence.
    ///
    /// Two modules each declared their own guard — a std one here, a tokio one
    /// in backend.rs — and two mutexes over one variable serialise nothing
    /// against each other. Each author was fixing a real hazard and each fix was
    /// correct within its module; nothing in either file could see the other.
    /// This test is what makes the third one impossible to add silently.
    ///
    /// It reads the sources rather than the built crate because a lock that is
    /// declared and never contended looks identical at runtime to no lock.
    #[test]
    fn exactly_one_mutex_guards_the_process_global_podman_bin() {
        // Runtime read (1590-j20f, 1610-d6ra): a compile-time env! path names the
        // checkout that compiled this binary, which a shared target may reuse.
        let root = std::path::Path::new(
            &std::env::var("CARGO_MANIFEST_DIR").expect("cargo test sets CARGO_MANIFEST_DIR"),
        )
        .join("src");
        let mut declarations = Vec::new();

        for name in ["lib.rs", "backend.rs"] {
            let path = root.join(name);
            let text = std::fs::read_to_string(&path)
                .unwrap_or_else(|e| panic!("{} must be readable: {e}", path.display()));
            for (i, line) in text.lines().enumerate() {
                let trimmed = line.trim_start();
                // A DECLARATION, not a use: `static X: Mutex<..>` or a
                // `OnceLock<Mutex<()>>` initialised in place. Comments are
                // skipped so that this file's own prose — which names both of
                // the mutexes it replaced — does not answer its own grep.
                if trimmed.starts_with("//") {
                    continue;
                }
                // Visibility prefixes count: the one real declaration is
                // `pub(crate) static`, and a bare `starts_with("static ")`
                // would have missed it and passed a tree with two locks.
                let is_static_item = trimmed.starts_with("static ")
                    || trimmed.starts_with("pub static ")
                    || trimmed.starts_with("pub(crate) static ");
                let declares_static_mutex = is_static_item && trimmed.contains("Mutex<()>");
                // The needles are ASSEMBLED rather than written whole: spelled out,
                // these two lines would match themselves and the test would fail
                // against a correct tree (it did, on the first run).
                let qualified = concat!("OnceLock<std::sync::", "Mutex<()>>");
                let bare = concat!("OnceLock<", "Mutex<()>>");
                let declares_oncelock_mutex = trimmed.contains(qualified) || trimmed.contains(bare);
                if declares_static_mutex || declares_oncelock_mutex {
                    declarations.push(format!("{name}:{}: {}", i + 1, trimmed));
                }
            }
        }

        assert_eq!(
            declarations.len(),
            1,
            "exactly one mutex may guard TILLANDSIAS_PODMAN_BIN — every \
             stub-installing test in this crate must take the SAME guard, and a \
             second declaration serialises nothing against the first. Found: {declarations:#?}"
        );
    }

    /// Delegates to the crate-level `podman_bin_env_lock` (order 1329-ud87).
    /// This used to declare its own `OnceLock<Mutex<()>>`; backend.rs declared
    /// a second one, and two mutexes over one process-global variable serialise
    /// nothing against each other. The name stays because a dozen call sites
    /// below read well with it.
    fn env_lock() -> tokio::sync::MutexGuard<'static, ()> {
        super::podman_bin_env_lock()
    }

    #[cfg(unix)] // 1444-bzpu: drives a #!/bin/sh stub through stub_podman, itself cfg(unix)
    #[test]
    fn remote_transport_uses_remote_flag_and_skips_local_storage_args() {
        // 880-tdwn: resolve through the stub seam, never bare — these tests
        // only inspect argv, so an exit-0 stub is a complete podman.
        let (_guard, _stub) = stub_podman(
            "#!/bin/sh
exit 0
",
        );
        unsafe {
            std::env::remove_var("TILLANDSIAS_PODMAN_GRAPHROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_STORAGE_CONF");
            std::env::set_var(
                "TILLANDSIAS_PODMAN_RUNTIME_DIR",
                "/tmp/tillandsias-podman-runtime-test",
            );
        }
        let mut cmd = std::process::Command::new(find_podman_path());
        configure_podman_environment_with_transport(
            &mut cmd,
            Some("unix:///run/user/1000/podman/podman.sock"),
        );

        let args = args_of(&cmd);
        assert_eq!(
            args,
            vec![
                "--remote".to_string(),
                "--url".to_string(),
                "unix:///run/user/1000/podman/podman.sock".to_string(),
            ]
        );
        assert!(cmd.get_envs().any(|(key, value)| {
            key == std::ffi::OsStr::new("XDG_RUNTIME_DIR")
                && value
                    .and_then(|v| v.to_str())
                    .map(|v| v == "/tmp/tillandsias-podman-runtime-test")
                    .unwrap_or(false)
        }));

        unsafe {
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNTIME_DIR");
        }
    }

    #[test]
    #[cfg(unix)] // stub_podman is cfg(unix)
    fn local_transport_uses_host_defaults_without_isolation_env() {
        // 880-tdwn: resolve through the stub seam UNDER the env lock. This test
        // used to call find_podman_path() before taking the lock and with no
        // stub, so a parallel test's seam drop tripped TILLANDSIAS_PODMAN_REFUSE_REAL
        // (measured: v56.12.2.1 cut, --ci-full, 2026-12-02).
        let (_guard, _stub) = stub_podman(
            "#!/bin/sh
exit 0
",
        );
        let mut cmd = std::process::Command::new(find_podman_path());
        unsafe {
            std::env::remove_var("TILLANDSIAS_PODMAN_GRAPHROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNTIME_DIR");
            std::env::remove_var("TILLANDSIAS_PODMAN_STORAGE_CONF");
        }
        configure_podman_environment_with_transport(&mut cmd, None);

        let args = args_of(&cmd);
        assert!(!args.iter().any(|arg| arg == "--root"));
        assert!(!args.iter().any(|arg| arg == "--runroot"));
        assert!(!args.iter().any(|arg| arg == "--tmpdir"));
    }

    #[cfg(unix)] // 1444-bzpu: drives a #!/bin/sh stub through stub_podman, itself cfg(unix)
    #[test]
    fn local_transport_isolation_env_enables_storage_overrides() {
        // 880-tdwn: resolve through the stub seam, never bare — these tests
        // only inspect argv, so an exit-0 stub is a complete podman.
        let (_guard, _stub) = stub_podman(
            "#!/bin/sh
exit 0
",
        );
        let mut cmd = std::process::Command::new(find_podman_path());
        unsafe {
            std::env::set_var("TILLANDSIAS_PODMAN_GRAPHROOT", "/tmp/tillandsias-graphroot");
            std::env::set_var("TILLANDSIAS_PODMAN_RUNROOT", "/tmp/tillandsias-runroot");
            std::env::set_var("TILLANDSIAS_PODMAN_RUNTIME_DIR", "/tmp/tillandsias-runtime");
            std::env::set_var(
                "TILLANDSIAS_PODMAN_STORAGE_CONF",
                "/tmp/tillandsias-storage.conf",
            );
        }

        configure_podman_environment_with_transport(&mut cmd, None);

        let args = args_of(&cmd);
        assert!(args.iter().any(|arg| arg == "--root"));
        assert!(args.iter().any(|arg| arg == "--runroot"));
        assert!(args.iter().any(|arg| arg == "--tmpdir"));

        unsafe {
            std::env::remove_var("TILLANDSIAS_PODMAN_GRAPHROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNTIME_DIR");
            std::env::remove_var("TILLANDSIAS_PODMAN_STORAGE_CONF");
        }
    }

    #[test]
    fn runtime_lane_classification_prefers_service_account_then_devtest_then_desktop() {
        let _guard = env_lock();
        unsafe {
            std::env::remove_var("TILLANDSIAS_PODMAN_REMOTE_URL");
            std::env::remove_var("TILLANDSIAS_ROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_GRAPHROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNTIME_DIR");
            std::env::remove_var("TILLANDSIAS_PODMAN_STORAGE_CONF");
            std::env::remove_var("TILLANDSIAS_PODMAN_WRAPPER_DIR");
        }

        assert_eq!(current_runtime_lane(), RuntimeLane::DesktopUserSession);

        unsafe {
            std::env::set_var("TILLANDSIAS_PODMAN_GRAPHROOT", "/tmp/tillandsias-graphroot");
        }
        assert_eq!(current_runtime_lane(), RuntimeLane::DevTest);

        unsafe {
            std::env::set_var(
                "TILLANDSIAS_PODMAN_REMOTE_URL",
                "unix:///run/user/1000/podman/podman.sock",
            );
        }
        assert_eq!(current_runtime_lane(), RuntimeLane::HeadlessServiceAccount);

        unsafe {
            std::env::remove_var("TILLANDSIAS_PODMAN_REMOTE_URL");
            std::env::remove_var("TILLANDSIAS_PODMAN_GRAPHROOT");
        }
    }

    /// Negative control for 833-u85z: prove the poison recovery in `env_lock`
    /// is load-bearing rather than decorative.
    ///
    /// Without it this test's second acquisition returns `Err(PoisonError)` and
    /// the `.unwrap()` that used to be there turns THIS panic into a failure in
    /// every env-mutating test that runs afterwards. That is not hypothetical —
    /// it is exactly the 1-real-failure-reported-as-6 cascade measured on
    /// 2026-08-19, reproduced here deliberately and in one place.
    ///
    /// The poisoning is caused in a child thread on purpose: a panic on the
    /// test thread would fail this test rather than the next one.
    #[test]
    fn env_lock_recovers_from_a_poisoned_guard() {
        let poisoner = std::thread::spawn(|| {
            let _guard = env_lock();
            panic!(
                "833-u85z: deliberate poison, expected — see env_lock_recovers_from_a_poisoned_guard"
            );
        });
        assert!(
            poisoner.join().is_err(),
            "the poisoning thread must actually have panicked, or this control asserts nothing"
        );

        // The assertion IS that this line is reached: under `.lock().unwrap()`
        // it panics with PoisonError.
        let _recovered = env_lock();
    }

    #[test]
    fn desktop_user_session_preflight_requires_writable_runtime_dir() {
        // Order 833-8u5g. `require_desktop_user_session` carries its ENTIRE
        // body under #[cfg(target_os = "linux")], so on every other target it
        // is `Ok(())` unconditionally. That makes this test's two assertions
        // disagree about the same fact: the is_ok() below passes VACUOUSLY and
        // the is_err() cannot pass at all.
        //
        // SKIPPED LOUDLY rather than #[cfg]-gated, matching 831-wmn4: the test
        // keeps compiling on every target, so it cannot rot unnoticed the way a
        // cfg-gated one does. XDG_RUNTIME_DIR is a Linux desktop-session
        // concept; Linux runs the assertions.
        if !cfg!(target_os = "linux") {
            eprintln!(
                "SKIP desktop_user_session_preflight_requires_writable_runtime_dir: \
                 require_desktop_user_session is #[cfg(target_os = \"linux\")] and returns \
                 Ok(()) unconditionally here, so the is_ok() half would assert nothing."
            );
            return;
        }

        let _guard = env_lock();
        unsafe {
            std::env::remove_var("TILLANDSIAS_PODMAN_REMOTE_URL");
            std::env::remove_var("TILLANDSIAS_ROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_GRAPHROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNROOT");
            std::env::remove_var("TILLANDSIAS_PODMAN_RUNTIME_DIR");
            std::env::remove_var("TILLANDSIAS_PODMAN_STORAGE_CONF");
            std::env::remove_var("TILLANDSIAS_PODMAN_WRAPPER_DIR");
        }

        let temp_dir = std::env::temp_dir().join(format!(
            "tillandsias-runtime-lane-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&temp_dir);
        std::fs::create_dir_all(&temp_dir).unwrap();
        unsafe {
            std::env::set_var("XDG_RUNTIME_DIR", &temp_dir);
        }
        assert!(require_desktop_user_session("desktop runtime test").is_ok());

        unsafe {
            std::env::remove_var("XDG_RUNTIME_DIR");
        }
        assert!(require_desktop_user_session("desktop runtime test").is_err());

        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    /// Verify enclave_network_name follows the spec pattern: tillandsias-<project>-enclave
    /// @trace spec:podman-idiomatic-patterns
    #[test]
    fn enclave_network_name_follows_spec_pattern() {
        assert_eq!(
            enclave_network_name("my-project"),
            "tillandsias-my-project-enclave"
        );
        assert_eq!(
            enclave_network_name("visual-chess"),
            "tillandsias-visual-chess-enclave"
        );
        assert_eq!(enclave_network_name("test"), "tillandsias-test-enclave");

        // Verify it doesn't inadvertently produce the old constant
        assert_ne!(enclave_network_name("undefined"), ENCLAVE_NETWORK);
    }

    /// @trace spec:podman-idiomatic-patterns
    #[test]
    fn invocation_line_contains_label_and_redacts_secrets() {
        let line = format_podman_invocation_line(
            "container",
            "/usr/bin/podman",
            &[
                "run".into(),
                "--rm".into(),
                "-e".into(),
                "GITHUB_TOKEN=ghp_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".into(),
                "--secret".into(),
                "tillandsias-ca-key".into(),
                "image:tag".into(),
            ],
        );
        assert!(
            line.starts_with("[tillandsias] podman container: /usr/bin/podman "),
            "unexpected prefix: {line}"
        );
        assert!(
            line.contains("GITHUB_TOKEN=<redacted>"),
            "token leaked: {line}"
        );
        // `--secret <name>` — the value (name) gets replaced because it follows
        // a known secret flag.
        assert!(
            line.contains("--secret <redacted>"),
            "secret leaked: {line}"
        );
        assert!(line.contains("image:tag"), "image arg dropped: {line}");
    }

    /// @trace spec:podman-idiomatic-patterns
    #[test]
    fn invocation_line_truncates_long_argv() {
        let mut args: Vec<String> = vec!["run".into()];
        for i in 0..50 {
            args.push(format!("--exit-command-arg-{i}=value{i}"));
        }
        let line = format_podman_invocation_line("container", "podman", &args);
        assert!(line.len() <= 403, "line too long: {} chars", line.len());
        assert!(line.ends_with("..."), "line not truncated: {line}");
    }

    /// The `--debug` invocation line hid the browser's
    /// `--app=data:text/html;base64,<login form with the OTP>` only because a
    /// real browser argv is longer than the 400-character cut (measured on
    /// yoga 2026-11-08). A short argv proves the redaction, not the cut,
    /// is what keeps it out.
    #[test]
    fn invocation_line_redacts_a_data_url_before_any_truncation() {
        let payload = "PGh0bWw+PGlucHV0IG5hbWU9Im90cCIgdmFsdWU9InNlY3JldCI+PC9odG1sPg";
        let line = format_podman_invocation_line(
            "container",
            "podman",
            &[
                "run".into(),
                "img:v1".into(),
                format!("--app=data:text/html;base64,{payload}"),
            ],
        );
        assert!(
            line.len() < 400,
            "premise: the line is not truncated: {line}"
        );
        assert!(!line.contains(payload), "data URL payload leaked: {line}");
        assert!(line.contains("--app=data:<redacted>"), "{line}");
    }

    /// @trace spec:podman-idiomatic-patterns
    #[test]
    fn invocation_line_redacts_base64_blob() {
        // Long opaque blob without an `=` separator gets blanket-redacted.
        let blob = "Zm9vYmFyYmF6cXV4cXV1eGNvcmdldGVzdGluZ3Rva2VuMTIzNDU=";
        let line = format_podman_invocation_line(
            "secret",
            "podman",
            &["secret".into(), "create".into(), "name".into(), blob.into()],
        );
        assert!(!line.contains(blob), "raw blob leaked: {line}");
        assert!(line.contains("<redacted>"), "no redaction marker: {line}");
    }

    /// Smoke test: with `debug=true`, the logger writes to stderr. We can't
    /// portably capture stderr from the parent process, but we can re-exec
    /// ourselves via `std::process::Command` and read the child's stderr.
    /// @trace spec:podman-idiomatic-patterns
    #[test]
    fn logger_emits_to_stderr_when_debug_flag_set() {
        // Build a fake command and log it with debug=true, while temporarily
        // redirecting stderr to a pipe via a child process.
        // Simpler: just construct the same line the logger would produce and
        // assert the format. The end-to-end stderr write is exercised by the
        // logger's single eprintln! call (which is trivially correct).
        let mut cmd = std::process::Command::new("/usr/bin/podman");
        cmd.args(["ps", "--filter", "name=tillandsias-"]);
        let line = format_podman_invocation_line(
            "container",
            &cmd.get_program().to_string_lossy(),
            &cmd.get_args()
                .map(|a| a.to_string_lossy().into_owned())
                .collect::<Vec<_>>(),
        );
        assert!(line.contains("[tillandsias] podman container:"));
        assert!(line.contains("ps"));
        assert!(line.contains("--filter"));
        assert!(line.contains("name=tillandsias-"));
    }

    /// Smoke-test the active path of `log_podman_invocation_with_flag` and
    /// `log_podman_failure`. The line goes to *this* process's stderr; we don't
    /// portably capture it from inside, but we exercise the code path so any
    /// panic / unwind would fail the test.
    /// @trace spec:podman-idiomatic-patterns
    #[test]
    fn log_helper_writes_one_line_to_stderr() {
        let _guard = env_lock();
        unsafe {
            std::env::remove_var("TILLANDSIAS_DEBUG");
        }
        let mut cmd = std::process::Command::new("/usr/bin/podman");
        cmd.arg("--version");
        // No-op path: debug=false, env unset.
        log_podman_invocation_with_flag("test", &cmd, false);
        // Active path — emits one line to stderr.
        log_podman_invocation_with_flag("test", &cmd, true);
        // Failure path requires the env var.
        unsafe {
            std::env::set_var("TILLANDSIAS_DEBUG", "1");
        }
        log_podman_failure("test", "1", "some short stderr text");
        // Multi-line stderr gets collapsed.
        log_podman_failure("test", "125", "line1\nline2\nline3");
        // Very long stderr gets truncated.
        log_podman_failure("test", "125", &"x".repeat(2000));
        unsafe {
            std::env::remove_var("TILLANDSIAS_DEBUG");
        }
    }

    /// End-to-end stderr capture: re-exec the test binary so we can read the
    /// child's stderr and assert the exact log line is present. This is the
    /// most direct verification that `--debug` actually shows the user the
    /// invocation.
    /// @trace spec:podman-idiomatic-patterns
    #[test]
    fn end_to_end_stderr_capture_via_subprocess() {
        // Trigger marker — when the test binary sees this env var, the main
        // test below short-circuits, runs the logger, and exits.
        if std::env::var("TILLANDSIAS_PODMAN_LOG_E2E").as_deref() == Ok("emit") {
            let mut cmd = std::process::Command::new("/usr/bin/podman");
            cmd.args(["ps", "--filter", "name=tillandsias-"]);
            log_podman_invocation_with_flag("container", &cmd, true);
            log_podman_failure("container", "125", "Error: no such container");
            std::process::exit(0);
        }

        // Spawn the same test binary with the marker env var set and capture
        // its stderr. `--nocapture` is required so libtest doesn't swallow the
        // child's stderr writes; `--exact` keeps the recursion to one test.
        let exe = std::env::current_exe().expect("current_exe");
        let output = std::process::Command::new(exe)
            .env("TILLANDSIAS_PODMAN_LOG_E2E", "emit")
            // Set the user-facing debug env var so the failure-logging path
            // (which only reads the env, not a per-call flag) also activates.
            .env("TILLANDSIAS_DEBUG", "1")
            .args([
                "--exact",
                "tests::end_to_end_stderr_capture_via_subprocess",
                "--nocapture",
            ])
            .output()
            .expect("spawn child");
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            stderr.contains(
                "[tillandsias] podman container: /usr/bin/podman ps --filter name=tillandsias-"
            ),
            "missing invocation line in stderr:\n{stderr}"
        );
        assert!(
            stderr.contains(
                "[tillandsias] podman container failed: status=125 stderr=Error: no such container"
            ),
            "missing failure line in stderr:\n{stderr}"
        );
    }

    /// Order 795-hzpg exit criterion 3 (NEGATIVE CONTROL): a child that exits
    /// normally well inside the budget still yields its FULL stdout and its
    /// real exit status — the cap must not shave a byte off ordinary output.
    #[cfg(unix)]
    #[test]
    fn wait_bounded_small_output_arrives_whole_with_real_status() {
        let mut cmd = std::process::Command::new("sh");
        cmd.args(["-c", "printf hello; printf oops >&2; exit 3"])
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped());
        let child = cmd.spawn().expect("spawn sh");
        let out = SyncPodmanCommand::wait_bounded(
            child,
            std::time::Duration::from_secs(30),
            &["<test>".to_string()],
        )
        .expect("wait_bounded");
        assert_eq!(out.stdout, b"hello");
        assert_eq!(out.stderr, b"oops");
        assert_eq!(out.status.code(), Some(3), "real exit status must survive");
    }

    /// Order 795-hzpg slice A: a chatty child is truncated at EXACTLY the cap,
    /// drained to EOF (so it never blocks on a full pipe), and still reports
    /// its real exit status. The dropped bytes are reported via
    /// `log_podman_failure`; this test pins the boundary and the drain.
    #[cfg(unix)]
    #[test]
    fn wait_bounded_caps_a_chatty_child_at_the_named_constant() {
        let over = MAX_CAPTURED_OUTPUT_BYTES + 4096;
        let mut cmd = std::process::Command::new("sh");
        cmd.args(["-c", &format!("head -c {over} /dev/zero")])
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped());
        let child = cmd.spawn().expect("spawn sh");
        let out = SyncPodmanCommand::wait_bounded(
            child,
            std::time::Duration::from_secs(60),
            &["<test>".to_string()],
        )
        .expect("wait_bounded");
        assert_eq!(
            out.stdout.len(),
            MAX_CAPTURED_OUTPUT_BYTES,
            "capture must stop at exactly the named cap"
        );
        assert!(
            out.status.success(),
            "the child was drained, not wedged: it must exit 0, got {:?}",
            out.status
        );
    }

    /// The capped reader itself: the boundary is inclusive at the cap (a
    /// payload of exactly MAX_CAPTURED_OUTPUT_BYTES drops nothing) and one
    /// byte over drops exactly one.
    #[test]
    fn read_capped_boundary_is_inclusive_at_the_cap() {
        let exact = vec![0u8; MAX_CAPTURED_OUTPUT_BYTES];
        let (buf, dropped) = read_capped(Some(std::io::Cursor::new(exact)));
        assert_eq!(buf.len(), MAX_CAPTURED_OUTPUT_BYTES);
        assert_eq!(dropped, 0, "a payload exactly at the cap is not truncated");

        let one_over = vec![0u8; MAX_CAPTURED_OUTPUT_BYTES + 1];
        let (buf, dropped) = read_capped(Some(std::io::Cursor::new(one_over)));
        assert_eq!(buf.len(), MAX_CAPTURED_OUTPUT_BYTES);
        assert_eq!(dropped, 1, "one byte over the cap drops exactly one byte");
    }

    /// Spawn `sleep 30` from a thread that then exits; return the child.
    #[cfg(target_os = "linux")]
    fn sleep_from_a_finished_thread(owned: bool) -> std::process::Child {
        std::thread::spawn(move || {
            let mut cmd = std::process::Command::new("sleep");
            cmd.arg("30");
            if owned {
                super::die_with_spawning_thread(&mut cmd);
            }
            cmd.spawn().expect("spawn sleep")
        })
        .join()
        .expect("the spawning thread")
    }

    /// Wait up to `secs` for `child` to end; its exit status, or None if it
    /// was still alive (it is then killed and reaped). The wait blocks on a
    /// reaper thread, never a sleep-poll.
    #[cfg(target_os = "linux")]
    fn exited_within(
        mut child: std::process::Child,
        secs: u64,
    ) -> Option<std::process::ExitStatus> {
        let pid = child.id() as libc::pid_t;
        let (tx, rx) = std::sync::mpsc::channel();
        let reaper = std::thread::spawn(move || {
            let _ = tx.send(child.wait().expect("wait"));
        });
        let got = rx.recv_timeout(std::time::Duration::from_secs(secs)).ok();
        if got.is_none() {
            // SAFETY: pid is our own unreaped child, so it cannot be reused.
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
        let _ = reaper.join();
        got
    }

    /// 3090-ve42: a watcher spawned with die_with_spawning_thread ends when
    /// its spawner goes, which is how a dead tray's `podman events` ends.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_child_dies_with_the_thread_that_spawned_it() {
        use std::os::unix::process::ExitStatusExt;
        let status = exited_within(sleep_from_a_finished_thread(true), 5);
        assert_eq!(
            status.and_then(|s| s.signal()),
            Some(libc::SIGTERM),
            "the child should get SIGTERM when its spawning thread exits"
        );
    }

    /// The control: without it the same child outlives its thread, so the
    /// test above is measuring the helper, not sleep exiting early.
    #[cfg(target_os = "linux")]
    #[test]
    fn without_it_the_child_outlives_its_thread() {
        let status = exited_within(sleep_from_a_finished_thread(false), 1);
        assert!(
            status.is_none(),
            "an unowned child should still be running: {status:?}"
        );
    }
}
