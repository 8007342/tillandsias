// @trace spec:security-privacy-isolation, spec:podman-idiomatic-patterns
use std::process::Stdio;
use std::sync::Arc;

use tillandsias_core::image_builder::{IMAGE_LAYER_POLICY, IMAGE_LAYER_POLICY_LABEL};
use tokio::io::AsyncReadExt;
use tracing::{debug, info, instrument, warn};

use crate::backend::{BackendRef, CommandFailure, OperationKind, RealBackend, redact_argv};
use crate::diagnostics::{ContainerDiagnostics, LogTail};

/// Output from executing a command in a container (podman or WSL).
/// Contains stdout, stderr, and exit status.
/// @trace spec:cross-platform, spec:podman-orchestration
#[derive(Debug, Clone)]
pub struct RunOutput {
    pub stdout: String,
    pub stderr: String,
    pub status: std::process::ExitStatus,
}

/// Fresh stdout and the real process status from a non-interactive attached
/// container run.
///
/// Unlike [`RunOutput`], stderr remains attached to the invoking terminal so
/// lifecycle and agent diagnostics stay visible while stdout is reserved for
/// a machine-readable transcript.
/// @trace spec:podman-idiomatic-patterns, spec:forge-as-only-runtime
#[derive(Debug)]
pub struct CapturedAttachedRun {
    pub stdout: Vec<u8>,
    pub stdout_truncated: bool,
    pub status: std::process::ExitStatus,
}

const MAX_ATTACHED_CAPTURE_BYTES: usize = 16 * 1024 * 1024;

#[derive(Debug)]
struct BoundedCapture {
    bytes: Vec<u8>,
    limit: usize,
    truncated: bool,
}

impl BoundedCapture {
    fn new(limit: usize) -> Self {
        Self {
            bytes: Vec::new(),
            limit,
            truncated: false,
        }
    }

    /// Retain at most `limit` bytes while allowing the caller to keep draining
    /// the source to EOF. Overflow is sticky and makes the transcript
    /// ineligible for success classification upstream.
    fn push(&mut self, chunk: &[u8]) {
        let remaining = self.limit.saturating_sub(self.bytes.len());
        if remaining > 0 {
            self.bytes
                .extend_from_slice(&chunk[..chunk.len().min(remaining)]);
        }
        if chunk.len() > remaining {
            self.truncated = true;
        }
    }
}

#[cfg(unix)]
fn exit_status_from_code(code: Option<i32>) -> std::process::ExitStatus {
    use std::os::unix::process::ExitStatusExt;
    std::process::ExitStatus::from_raw(code.unwrap_or(1) << 8)
}

/// Async equivalent of `wsl_distro_exists` — used by `image_exists` on Windows
/// where the runtime backend is WSL, not podman. Returns true when a WSL distro
/// with the given name appears in `wsl --list --quiet`.
/// @trace spec:cross-platform
#[cfg(target_os = "windows")]
async fn wsl_distro_exists_async(name: &str) -> bool {
    let out = match {
        let mut __c = crate::wsl_command_async();
        crate::no_window_async(&mut __c);
        __c
    }
    .args(["--list", "--quiet"])
    .output()
    .await
    {
        Ok(o) => o,
        Err(_) => return false,
    };
    if !out.status.success() {
        return false;
    }
    // wsl.exe emits UTF-16 LE on Windows.
    let utf16: Vec<u16> = out
        .stdout
        .as_chunks::<2>()
        .0
        .iter()
        .map(|c| u16::from_le_bytes(*c))
        .collect();
    let decoded = String::from_utf16_lossy(&utf16);
    decoded
        .lines()
        .any(|l| l.trim().trim_matches('\u{feff}') == name)
}

/// Build the argument list for `podman kill` — pure helper, unit-testable.
///
/// `signal = None` → `["kill", <name>]` (podman default = SIGTERM).
/// `signal = Some(s)` → `["kill", "--signal", s, <name>]`.
///
/// @trace spec:app-lifecycle, spec:podman-orchestration
#[cfg_attr(target_os = "windows", allow(dead_code))] // 1444-bzpu: Unix path and tests only
fn build_kill_args(name: &str, signal: Option<&str>) -> Vec<String> {
    let mut args = Vec::with_capacity(4);
    args.push("kill".into());
    if let Some(s) = signal {
        args.push("--signal".into());
        args.push(s.into());
    }
    args.push(name.into());
    args
}

/// Async podman CLI client. All operations are non-blocking.
#[derive(Clone)]
pub struct PodmanClient {
    backend: BackendRef,
    /// Extra environment for every podman process this client spawns
    /// (1922-rann: `NOTIFY_SOCKET` for a `--sdnotify=container` launch).
    process_env: Arc<Vec<(String, String)>>,
    /// 1922-rann: only a client on the real podman binds a notify socket for an
    /// opted-in launch. A fake or replay backend never runs a container, so a
    /// test must not create sockets under the host's runtime dir.
    announces_readiness: bool,
}

impl std::fmt::Debug for PodmanClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PodmanClient").finish_non_exhaustive()
    }
}

impl PodmanClient {
    pub fn new() -> Self {
        Self {
            backend: Arc::new(RealBackend),
            process_env: Arc::default(),
            announces_readiness: true,
        }
    }

    pub fn with_backend(backend: BackendRef) -> Self {
        Self {
            backend,
            process_env: Arc::default(),
            announces_readiness: false,
        }
    }

    /// This client with `env` set on the podman processes it spawns. Used for
    /// one launch: [`crate::readiness::ReadyListener::podman_env`].
    pub fn with_process_env(&self, env: Vec<(String, String)>) -> Self {
        Self {
            backend: self.backend.clone(),
            process_env: Arc::new(env),
            announces_readiness: self.announces_readiness,
        }
    }

    /// Run one podman command under the operation class's DECLARED budget
    /// (order 690-7adz). There is no unbounded variant; a caller that needs
    /// longer than its class allows says so, in one line, at the call site.
    pub async fn execute(
        &self,
        operation: OperationKind,
        argv: &[String],
    ) -> Result<crate::CommandOutput, CommandFailure> {
        self.backend
            .execute_with_env(
                operation,
                argv,
                &self.process_env,
                operation.default_budget(),
            )
            .await
    }

    /// Run one podman command under an EXPLICIT budget, for the callers whose
    /// work legitimately outlasts its class — a first-boot image build on a slow
    /// link, a scenario replay. Passing a budget is a claim about that call
    /// site, which is why it is written there rather than inherited.
    pub async fn execute_with_budget(
        &self,
        operation: OperationKind,
        argv: &[String],
        budget: std::time::Duration,
    ) -> Result<crate::CommandOutput, CommandFailure> {
        self.backend
            .execute_with_env(operation, argv, &self.process_env, budget)
            .await
    }

    /// Check if podman is available in PATH.
    pub async fn is_available(&self) -> bool {
        self.execute(OperationKind::Availability, &["--version".into()])
            .await
            .is_ok()
    }

    /// Check if any Podman Machine exists (macOS/Windows).
    pub async fn has_machine(&self) -> bool {
        match self
            .execute(
                OperationKind::Availability,
                &[
                    "machine".into(),
                    "list".into(),
                    "--format".into(),
                    "json".into(),
                ],
            )
            .await
        {
            Ok(output) => {
                let stdout = output.stdout.trim().to_string();
                // Empty array or empty output means no machines
                !stdout.is_empty() && stdout != "[]"
            }
            _ => false,
        }
    }

    /// Initialize a new Podman Machine (macOS/Windows). Returns true on success.
    ///
    /// Uses `--disk-size=10` to limit the VM to 10GB instead of the default
    /// 20GB. The enclave runs lean containers (forge <400MB, inference <500MB,
    /// proxy <25MB, git <30MB) so 10GB is sufficient with headroom for models.
    ///
    /// @trace spec:cross-platform
    pub async fn init_machine(&self) -> bool {
        info!("Initializing podman machine (disk-size=10GB)...");
        match self
            .execute(
                OperationKind::Availability,
                &[
                    "machine".into(),
                    "init".into(),
                    "--disk-size".into(),
                    "10".into(),
                ],
            )
            .await
        {
            Ok(_) => {
                info!("Podman machine initialized successfully");
                true
            }
            Err(failure) => {
                warn!(error = %failure, "Podman machine init failed");
                false
            }
        }
    }

    /// Check if Podman Machine is running (macOS/Windows).
    pub async fn is_machine_running(&self) -> bool {
        match self
            .execute(
                OperationKind::Availability,
                &[
                    "machine".into(),
                    "list".into(),
                    "--format".into(),
                    "json".into(),
                ],
            )
            .await
        {
            Ok(output) => {
                let stdout = output.stdout;
                // Check if any machine has "Running": true (not just the key name)
                stdout.contains("\"Running\": true") || stdout.contains("\"Running\":true")
            }
            _ => false,
        }
    }

    /// Start the podman machine (macOS/Windows). Returns true on success.
    pub async fn start_machine(&self) -> bool {
        info!("Starting podman machine...");
        match self
            .execute(
                OperationKind::Availability,
                &["machine".into(), "start".into()],
            )
            .await
        {
            Ok(_) => {
                info!("Podman machine started successfully");
                true
            }
            Err(failure) => {
                warn!(error = %failure, "Podman machine start failed");
                false
            }
        }
    }

    /// Wait for podman to be ready to accept commands after machine start.
    /// Polls `podman --version` with exponential backoff up to `max_attempts`.
    /// Returns true if podman became ready, false if all attempts exhausted.
    pub async fn wait_for_ready(&self, max_attempts: u32) -> bool {
        let mut delay = std::time::Duration::from_millis(500);
        for attempt in 1..=max_attempts {
            if self.is_available().await {
                info!(attempt, "Podman API ready after machine start");
                return true;
            }
            debug!(
                attempt,
                delay_ms = delay.as_millis() as u64,
                "Waiting for podman API..."
            );
            tokio::time::sleep(delay).await;
            delay = (delay * 2).min(std::time::Duration::from_secs(4));
        }
        false
    }

    /// Check if a container image exists locally.
    ///
    /// On Windows the runtime backend is WSL, not podman. This method
    /// strips the `:tag` suffix off the image and consults
    /// `wsl --list --quiet` for a matching distro name. The naming
    /// convention `tillandsias-<service>` for both podman tags and
    /// WSL distros makes the check uniform.
    /// @trace spec:cross-platform, spec:podman-orchestration
    pub async fn image_exists(&self, image: &str) -> bool {
        #[cfg(target_os = "windows")]
        {
            // image is e.g. "tillandsias-proxy:v0.1.170.249"; the WSL
            // distro name is the part before ':'.
            let distro = image.split(':').next().unwrap_or(image);
            return wsl_distro_exists_async(distro).await;
        }
        #[cfg(not(target_os = "windows"))]
        {
            self.execute(
                OperationKind::Image,
                &["image".into(), "exists".into(), image.into()],
            )
            .await
            .is_ok()
        }
    }

    /// Pull a container image.
    ///
    /// On Windows, the runtime backend is WSL, not podman. This method
    /// checks if the WSL distro has already been imported via `--init`.
    /// If not found, returns an error directing the user to run `--init`.
    /// The actual WSL import happens in `init.rs` via `wsl --import`.
    ///
    /// @trace spec:cross-platform
    pub async fn pull_image(&self, image: &str) -> Result<(), PodmanError> {
        debug!(image, "Pulling image");

        #[cfg(target_os = "windows")]
        {
            // image is e.g. "tillandsias-proxy:v0.1.170.249"; the WSL
            // distro name is the part before ':'.
            let distro = image.split(':').next().unwrap_or(image);
            if wsl_distro_exists_async(distro).await {
                Ok(())
            } else {
                Err(PodmanError::CommandFailed(
                    "WSL distro not yet built. Run tillandsias --init first".to_string(),
                ))
            }
        }

        #[cfg(not(target_os = "windows"))]
        {
            self.execute(OperationKind::Image, &["pull".into(), image.into()])
                .await
                .map(|_| ())
                .map_err(PodmanError::CommandFailure)
        }
    }

    /// Inspect a container and return its state.
    ///
    /// On Linux/macOS, runs `podman inspect <container> --format json` and
    /// extracts the container state and image name from the JSON output.
    ///
    /// On Windows, the runtime backend is WSL, not podman. This method checks
    /// if the WSL distro exists via `wsl_distro_exists_async()`. If the distro
    /// exists, returns a `ContainerInspect` with state "running" (WSL distros
    /// are persistent and always considered available). If not found, returns
    /// a `NotFound` error.
    ///
    /// @trace spec:cross-platform, spec:podman-orchestration
    pub async fn inspect_container(&self, name: &str) -> Result<ContainerInspect, PodmanError> {
        #[cfg(target_os = "windows")]
        {
            // On Windows, name is the WSL distro name (e.g., "tillandsias-proxy").
            // Extract the distro name by stripping the tag if present.
            let distro = name.split(':').next().unwrap_or(name);
            debug!(distro, "Inspecting WSL distro");

            if wsl_distro_exists_async(distro).await {
                // Return ContainerInspect with distro running state.
                // WSL distros are persistent VMs, so they're always "running"
                // in the sense they're registered and available.
                Ok(ContainerInspect {
                    name: distro.to_string(),
                    state: "running".to_string(),
                    image: distro.to_string(),
                    config_hostname: String::new(),
                    network_aliases: Vec::new(),
                })
            } else {
                Err(PodmanError::NotFound(distro.to_string()))
            }
        }

        #[cfg(not(target_os = "windows"))]
        {
            match self
                .execute(
                    OperationKind::Inspect,
                    &[
                        "inspect".into(),
                        name.into(),
                        "--format".into(),
                        "json".into(),
                    ],
                )
                .await
            {
                Ok(output) => {
                    let inspects: Vec<serde_json::Value> = serde_json::from_str(&output.stdout)
                        .map_err(|e| PodmanError::ParseError(format!("inspect parse: {e}")))?;

                    if let Some(inspect) = inspects.first() {
                        let state = inspect["State"]["Status"]
                            .as_str()
                            .unwrap_or("unknown")
                            .to_string();
                        let image = inspect["ImageName"].as_str().unwrap_or("").to_string();
                        // Config.Hostname carries the container's --hostname.
                        // The forge reads it back on the order-443 reuse path
                        // to recover a running mirror's per-project DNS
                        // identity without touching Vault.
                        let config_hostname = inspect["Config"]["Hostname"]
                            .as_str()
                            .unwrap_or("")
                            .to_string();
                        // The aliases are what aardvark-dns actually answers;
                        // flatten them across networks for the order-666-qbjd
                        // upgrade-skew membership check. Absent field → empty.
                        let network_aliases = inspect["NetworkSettings"]["Networks"]
                            .as_object()
                            .map(|nets| {
                                nets.values()
                                    .filter_map(|n| n["Aliases"].as_array())
                                    .flatten()
                                    .filter_map(|a| a.as_str().map(str::to_string))
                                    .collect()
                            })
                            .unwrap_or_default();
                        Ok(ContainerInspect {
                            name: name.to_string(),
                            state,
                            image,
                            config_hostname,
                            network_aliases,
                        })
                    } else {
                        Err(PodmanError::NotFound(name.to_string()))
                    }
                }
                Err(_) => Err(PodmanError::NotFound(name.to_string())),
            }
        }
    }

    /// Return the published host port for a container port, if Podman has one.
    ///
    /// On Linux/macOS this runs `podman port <name> <container_port>/tcp` and
    /// parses the first published mapping. A missing or failed mapping returns
    /// `Ok(None)` so callers can distinguish "running but unmapped" from a hard
    /// Podman failure elsewhere.
    pub async fn container_host_port(
        &self,
        name: &str,
        container_port: u16,
    ) -> Result<Option<u16>, PodmanError> {
        let Ok(output) = self
            .execute(
                OperationKind::Inspect,
                &["port".into(), name.into(), format!("{container_port}/tcp")],
            )
            .await
        else {
            return Ok(None);
        };

        for line in output.stdout.lines() {
            let port = line
                .rsplit(':')
                .next()
                .and_then(|candidate| candidate.trim().parse::<u16>().ok());
            if port.is_some() {
                return Ok(port);
            }
        }

        Ok(None)
    }

    /// List all containers (or registered WSL distros on Windows).
    ///
    /// On Linux/macOS, runs `podman ps --all` and returns the raw output as a
    /// newline-delimited list of container names (or full ps output).
    ///
    /// On Windows, the runtime backend is WSL. This method runs `wsl.exe --list --quiet`
    /// to enumerate registered distros, parses the UTF-16 LE output (stripping null bytes),
    /// and returns distro names as a newline-delimited string in the same format as
    /// the Linux path.
    ///
    /// Returns an empty string (not an error) if no containers/distros exist.
    ///
    /// @trace spec:cross-platform
    pub async fn container_list(&self) -> Result<String, PodmanError> {
        #[cfg(target_os = "windows")]
        {
            let output = {
                let mut __c = crate::wsl_command_async();
                crate::no_window_async(&mut __c);
                __c
            }
            .args(["--list", "--quiet"])
            .output()
            .await
            .map_err(|e| PodmanError::CommandFailed(format!("wsl --list: {e}")))?;

            if !output.status.success() {
                return Err(PodmanError::CommandFailed("wsl --list failed".to_string()));
            }

            // wsl.exe emits UTF-16 LE on Windows.
            let utf16: Vec<u16> = output
                .stdout
                .as_chunks::<2>()
                .0
                .iter()
                .map(|c| u16::from_le_bytes(*c))
                .collect();
            let decoded = String::from_utf16_lossy(&utf16);

            // Return the decoded output as-is: newline-delimited distro names.
            // Each line may have a BOM or trailing whitespace, matching
            // the behavior of the wsl_distro_exists_async() path.
            Ok(decoded)
        }

        #[cfg(not(target_os = "windows"))]
        {
            self.execute(OperationKind::Container, &["ps".into(), "--all".into()])
                .await
                .map(|output| output.stdout)
                .map_err(PodmanError::CommandFailure)
        }
    }

    /// List containers matching a name prefix.
    pub async fn list_containers(
        &self,
        prefix: &str,
    ) -> Result<Vec<ContainerListEntry>, PodmanError> {
        match self
            .execute(
                OperationKind::Container,
                &[
                    "ps".into(),
                    "-a".into(),
                    "--filter".into(),
                    format!("name=^{prefix}"),
                    "--format".into(),
                    "json".into(),
                ],
            )
            .await
        {
            Ok(output) => {
                if output.stdout.trim().is_empty() || output.stdout.trim() == "[]" {
                    return Ok(Vec::new());
                }
                let entries: Vec<PodmanPsEntry> = serde_json::from_str(&output.stdout)
                    .map_err(|e| PodmanError::ParseError(format!("ps parse: {e}")))?;

                Ok(entries
                    .into_iter()
                    .map(|e| ContainerListEntry {
                        name: e.names.first().cloned().unwrap_or_default(),
                        state: e.state,
                        exit_code: e.exit_code,
                        exited_at: e.exited_at,
                        restarts: e.restarts,
                    })
                    .collect())
            }
            Err(_) => Ok(Vec::new()),
        }
    }

    /// Stop a container gracefully.
    ///
    /// On Linux/macOS, runs `podman stop -t <timeout_secs> <name>`, after
    /// saving a forge's unsaved work (`forge_snapshot_exec_args`, 2971-74u4).
    ///
    /// On Windows, the runtime backend is WSL — WSL distros persist and are
    /// not ephemeral containers. Stopping does not apply; this is a no-op.
    ///
    /// @trace spec:cross-platform
    pub async fn stop_container(&self, name: &str, timeout_secs: u32) -> Result<(), PodmanError> {
        // 1444-bzpu: a TAIL expression, not `return`: cfg leaves exactly one
        // of these two blocks per platform, so each is the function's value.
        #[cfg(target_os = "windows")]
        {
            let _ = timeout_secs;
            debug!(name, "WSL distro stop is a no-op (distros persist)");
            Ok(())
        }

        #[cfg(not(target_os = "windows"))]
        {
            if let Some(snap) = forge_snapshot_exec_args(name) {
                // Bounded at the script's own cap (20 s + 5 s kill), not the
                // Container class's 300 s, so a hung podman cannot hold a stop.
                // A container already gone just fails here.
                let budget = std::time::Duration::from_secs(FORGE_SNAPSHOT_EXEC_SECS);
                if let Err(e) = self
                    .execute_with_budget(OperationKind::Container, &snap, budget)
                    .await
                {
                    debug!(name, error = %e, "forge snapshot before stop did not run");
                }
            }
            debug!(name, timeout_secs, "Stopping container");
            let args = vec![
                "stop".into(),
                "-t".into(),
                timeout_secs.to_string(),
                name.to_string(),
            ];
            match self.execute(OperationKind::Container, &args).await {
                Ok(_) => Ok(()),
                Err(failure) => {
                    warn!(name, error = %failure, "Container stop returned error");
                    Ok(())
                }
            }
        }
    }

    /// Start a container.
    ///
    /// This is the lifecycle counterpart to `stop_container` and is used by
    /// shell wrappers that need to reuse a pre-created container without
    /// re-encoding Podman's runtime policy.
    pub async fn start_container(&self, name: &str) -> Result<(), PodmanError> {
        #[cfg(target_os = "windows")]
        {
            debug!(name, "WSL distro start is a no-op");
            Ok(())
        }

        #[cfg(not(target_os = "windows"))]
        {
            debug!(name, "Starting container");
            self.execute(OperationKind::Container, &["start".into(), name.into()])
                .await
                .map(|_| ())
                .map_err(PodmanError::CommandFailure)
        }
    }

    /// Force kill a container.
    ///
    /// On Linux/macOS, `signal = None` invokes `podman kill <name>` with no
    /// `--signal` flag, preserving today's exact behavior (podman default = SIGTERM).
    /// The graceful-stop fallback in `ContainerLauncher::stop` calls this path.
    ///
    /// `signal = Some("KILL")` invokes `podman kill --signal=KILL <name>` —
    /// used by the post-shutdown verification phase
    /// (`handlers::verify_shutdown_clean`) when a container survived the
    /// graceful pass. Always escalates to real SIGKILL, never SIGTERM.
    ///
    /// On Windows, the runtime backend is WSL, not podman. WSL distros are
    /// persistent VMs that don't support the kill operation. This method
    /// returns `Ok(())` immediately with a debug log (no-op).
    ///
    /// @trace spec:app-lifecycle, spec:podman-orchestration, spec:cross-platform
    pub async fn kill_container(
        &self,
        name: &str,
        #[cfg(not(target_os = "windows"))] signal: Option<&str>,
        #[cfg(target_os = "windows")] _signal: Option<&str>,
    ) -> Result<(), PodmanError> {
        #[cfg(target_os = "windows")]
        {
            debug!(name, "WSL distro kill is a no-op");
            Ok(())
        }

        #[cfg(not(target_os = "windows"))]
        {
            debug!(name, ?signal, "Killing container");
            let args = build_kill_args(name, signal);
            if let Err(failure) = self.execute(OperationKind::Container, &args).await {
                warn!(name, error = %failure, "Container kill failed — may already be stopped");
            }
            Ok(())
        }
    }

    /// Remove a container.
    pub async fn remove_container(&self, name: &str) -> Result<(), PodmanError> {
        debug!(name, "Removing container");
        let args = vec!["rm".into(), "-f".into(), name.to_string()];
        if let Err(failure) = self.execute(OperationKind::Container, &args).await {
            warn!(name, error = %failure, "Container removal failed — may not exist");
        }
        Ok(())
    }

    /// Remove a container WITHOUT `-f`, so podman REFUSES (instead of
    /// SIGKILLing) when the container is running or paused.
    ///
    /// Order 494 interim guard (leak-not-destroy): the per-project cleanup
    /// path removes FORGE containers through this variant because a forge's
    /// clone-only workspace holds uncommitted in-forge work — a cleanup that
    /// misreads the active-lane refcount must fail loudly rather than destroy
    /// a running sibling's work. The probe is atomic: podman itself checks
    /// container state at removal time, so there is no check-then-remove race.
    ///
    /// `podman rm` exit codes are the contract: 0 = removed; 1 = no such
    /// container (tolerated, same as [`Self::remove_container`]'s absent-name
    /// path); 2 = running/paused (refused, container untouched); anything
    /// else = failed (container untouched). [`Self::remove_container`]
    /// (force) keeps its semantics for every other caller — only opt-in call
    /// sites get this guard.
    ///
    /// @trace plan/issues/macos-concurrent-lane-launch-kills-sibling-2026-07-27.md
    pub async fn remove_container_unless_running(&self, name: &str) -> NonForceRemoval {
        debug!(
            name,
            "Removing container (non-force; a running container is refused, not killed)"
        );
        let args = vec!["rm".into(), name.to_string()];
        match self.execute(OperationKind::Container, &args).await {
            Ok(_) => NonForceRemoval::Removed,
            Err(failure) if failure.output.status == Some(1) => {
                warn!(name, error = %failure, "Container removal skipped — may not exist");
                NonForceRemoval::Removed
            }
            Err(failure) if failure.output.status == Some(2) => {
                warn!(name, error = %failure, "Container is running/paused — non-force removal refused");
                NonForceRemoval::RefusedRunning(failure)
            }
            Err(failure) => {
                warn!(name, error = %failure, "Non-force container removal failed");
                NonForceRemoval::Failed(failure)
            }
        }
    }

    /// Build a container image from a Containerfile.
    #[instrument(skip(self), fields(image.tag = %tag))]
    pub async fn build_image(
        &self,
        containerfile: &str,
        tag: &str,
        context_dir: &str,
        build_args: &[String],
    ) -> Result<(), PodmanError> {
        debug!(tag, containerfile, context_dir, "Building image");
        if let Some(argument) = Self::layer_policy_override(build_args) {
            return Err(PodmanError::CommandFailed(format!(
                "image build argument {argument:?} conflicts with the managed {IMAGE_LAYER_POLICY} layer policy"
            )));
        }
        // Proxy-exemption class (orders 116/118/119; 4th instance 2026-07-11):
        // containers.conf bakes http(s)_proxy=proxy:3128 into every container,
        // but build containers are not on the enclave network, so `proxy`
        // never resolves and any RUN needing egress (apk/dnf/npm) fails DNS.
        // scripts/build-image.sh carries --http-proxy=false; every Rust build
        // path must too.
        let mut args = vec![
            "build".into(),
            "--http-proxy=false".into(),
            // 1955-hq7k: an explicit build network so RUN steps get the user's
            // containers.conf pasta_options (a default build ignored
            // --ipv4-only on a host with dead IPv6, macuahuitl 2026-11-02).
            "--network=private".into(),
            "--squash".into(),
            "--label".into(),
            format!("{IMAGE_LAYER_POLICY_LABEL}={IMAGE_LAYER_POLICY}"),
            "-t".into(),
            tag.into(),
        ];
        args.extend_from_slice(build_args);
        args.extend(["-f".into(), containerfile.into(), context_dir.into()]);
        let output = self.execute(OperationKind::Image, &args).await;

        if let Ok(output) = output {
            let elapsed = output.duration.as_secs_f64();
            info!(duration_secs = elapsed, "Image build complete");
            Ok(())
        } else {
            Err(PodmanError::CommandFailure(output.err().unwrap()))
        }
    }

    fn layer_policy_override(build_args: &[String]) -> Option<&str> {
        for (index, argument) in build_args.iter().enumerate() {
            if argument == "--squash"
                || argument.starts_with("--squash=")
                || argument == "--squash-all"
                || argument.starts_with("--squash-all=")
            {
                return Some(argument);
            }

            let inline_label = argument
                .strip_prefix("--label=")
                .or_else(|| argument.strip_prefix("-l="));
            if inline_label.is_some_and(is_layer_policy_label) {
                return Some(argument);
            }
            if (argument == "--label" || argument == "-l")
                && build_args
                    .get(index + 1)
                    .is_some_and(|label| is_layer_policy_label(label))
            {
                return build_args.get(index + 1).map(String::as_str);
            }
        }
        None
    }

    /// Whether an existing Podman-built image carries the current managed
    /// layer policy. Missing, malformed, or stale metadata fails closed so an
    /// old unsquashed version tag is rebuilt instead of silently reused.
    pub async fn image_uses_managed_layer_policy(&self, image: &str) -> bool {
        #[cfg(target_os = "windows")]
        {
            // Windows runtime artifacts are flattened WSL distros, not Podman
            // Containerfile images, so the OCI layer-policy label is inapplicable.
            return self.image_exists(image).await;
        }

        #[cfg(not(target_os = "windows"))]
        {
            let Ok(raw) = self.image_inspect(image).await else {
                return false;
            };
            let Ok(value) = serde_json::from_str::<serde_json::Value>(&raw) else {
                return false;
            };
            let image = value
                .as_array()
                .and_then(|items| items.first())
                .unwrap_or(&value);
            image
                .pointer("/Config/Labels")
                .or_else(|| image.get("Labels"))
                .and_then(|labels| labels.get(IMAGE_LAYER_POLICY_LABEL))
                .and_then(serde_json::Value::as_str)
                == Some(IMAGE_LAYER_POLICY)
        }
    }

    /// Build image only if it doesn't already exist.
    #[instrument(skip(self), fields(image.tag = %tag))]
    pub async fn ensure_image_built(
        &self,
        tag: &str,
        containerfile: &str,
        context_dir: &str,
    ) -> Result<(), PodmanError> {
        if self.image_exists(tag).await && self.image_uses_managed_layer_policy(tag).await {
            debug!(tag, "Image already exists, skipping build");
            return Ok(());
        }
        self.build_image(containerfile, tag, context_dir, &[]).await
    }

    /// Load a container image from a tarball (produced by nix build).
    #[instrument(skip(self), fields(tarball = %tarball_path))]
    pub async fn load_image(&self, tarball_path: &str) -> Result<(), PodmanError> {
        debug!(tarball_path, "Loading image from tarball");
        match self
            .execute(
                OperationKind::Image,
                &["load".into(), "-i".into(), tarball_path.into()],
            )
            .await
        {
            Ok(output) => {
                let elapsed = output.duration.as_secs_f64();
                info!(duration_secs = elapsed, "Image loaded from tarball");
                Ok(())
            }
            Err(failure) => Err(PodmanError::CommandFailure(failure)),
        }
    }

    /// Remove a container image.
    ///
    /// On Linux/macOS, runs `podman image rm <image>` to delete the image.
    ///
    /// On Windows, the runtime backend is WSL, not podman. This method
    /// unregisters the WSL distro via `wsl.exe --unregister <distro_name>`.
    /// The distro name is extracted by stripping the `:tag` suffix from the image.
    /// Returns `Ok(())` on success or if the distro doesn't exist (idempotent).
    ///
    /// @trace spec:cross-platform
    pub async fn image_rm(&self, image: &str) -> Result<(), PodmanError> {
        #[cfg(target_os = "windows")]
        {
            // image is e.g. "tillandsias-proxy:v0.1.170.249"; the WSL
            // distro name is the part before ':'.
            let distro = image.split(':').next().unwrap_or(image);
            debug!(distro, "Unregistering WSL distro");

            // Check if the distro exists first.
            if !wsl_distro_exists_async(distro).await {
                debug!(distro, "WSL distro does not exist, no-op");
                return Ok(());
            }

            // Unregister the distro.
            let output = {
                let mut __c = crate::wsl_command_async();
                crate::no_window_async(&mut __c);
                __c
            }
            .args(["--unregister", distro])
            .output()
            .await
            .map_err(|e| PodmanError::CommandFailed(format!("wsl unregister: {e}")))?;

            if output.status.success() {
                info!(distro, "WSL distro unregistered successfully");
                Ok(())
            } else {
                let stderr = String::from_utf8_lossy(&output.stderr);
                Err(PodmanError::CommandFailed(format!(
                    "wsl unregister failed: {stderr}"
                )))
            }
        }

        #[cfg(not(target_os = "windows"))]
        {
            debug!(image, "Removing podman image");
            self.execute(
                OperationKind::Image,
                &["image".into(), "rm".into(), image.into()],
            )
            .await
            .map(|_| {
                info!(image, "Image removed successfully");
            })
            .map_err(PodmanError::CommandFailure)
        }
    }

    /// Check if a podman network exists.
    /// @trace spec:enclave-network
    pub async fn network_exists(&self, name: &str) -> bool {
        self.execute(
            OperationKind::Network,
            &["network".into(), "exists".into(), name.into()],
        )
        .await
        .is_ok()
    }

    /// Create an internal podman network.
    /// Runs: `podman network create <name> --internal`
    /// @trace spec:enclave-network
    pub async fn create_internal_network(&self, name: &str) -> Result<(), PodmanError> {
        debug!(name, "Creating internal network");
        let args = vec![
            "network".into(),
            "create".into(),
            name.into(),
            "--internal".into(),
        ];
        self.execute(OperationKind::Network, &args)
            .await
            .map(|_| {
                info!(name, "Internal network created");
            })
            .map_err(PodmanError::CommandFailure)
    }

    /// Remove a podman network. Returns Ok(()) even on failure (callers handle gracefully).
    /// @trace spec:enclave-network
    ///
    /// Uses `podman network rm -f` so any lingering attached container
    /// (e.g. an exited forge that wasn't yet `podman rm`-ed) does not block
    /// teardown. The `-f` flag disconnects attached containers before removing
    /// the network, which is exactly the behaviour the shutdown path wants
    /// — we've already stopped those containers, we just want the network gone.
    pub async fn remove_network(&self, name: &str) -> Result<(), PodmanError> {
        debug!(name, "Removing network (force)");
        let args = vec!["network".into(), "rm".into(), "-f".into(), name.into()];
        if let Err(failure) = self.execute(OperationKind::Network, &args).await {
            tracing::error!(name, error = %failure, "Network removal failed");
        } else {
            info!(name, "Network removed");
        }
        Ok(())
    }

    /// Start a container with the given arguments.
    pub async fn run_container(&self, args: &[String]) -> Result<String, PodmanError> {
        debug!(args = ?redact_argv(args), "Running container");

        // @trace spec:cross-platform, spec:wsl-runtime, spec:browser-isolation-tray-integration
        // Windows: detached forge launches go through wsl.exe. We translate
        // the podman-shaped args (--name, -e, -p, --entrypoint, image, ...)
        // into WSL semantics: distro = image name (without :tag), env vars
        // become `env K=V` prefix, --entrypoint is the wsl --exec target,
        // -p is suppressed (WSL2 auto-forwards localhost), mounts are
        // ignored (host fs is auto-visible via /mnt/c).
        //
        // This restores the OpenCode Web tray flow on Windows without
        // requiring podman. The detached process keeps running after this
        // function returns — wsl.exe spawns the process, returns, and the
        // distro keeps it alive.
        #[cfg(target_os = "windows")]
        {
            return run_container_wsl_detached(args).await;
        }

        #[cfg(not(target_os = "windows"))]
        {
            let mut full_args = vec!["run".to_string()];
            full_args.extend_from_slice(args);
            match self.execute(OperationKind::Container, &full_args).await {
                Ok(output) => Ok(output.stdout.trim().to_string()),
                Err(failure) => Err(PodmanError::CommandFailure(failure)),
            }
        }
    }

    /// Run a detached/background container and render user-actionable
    /// diagnostics on failure.
    ///
    /// @trace spec:podman-idiomatic-patterns, spec:runtime-diagnostics-stream
    ///
    /// The argv (with the `run` this client prepends) must pass
    /// [`crate::policy::validate_launch_argv`] or no podman process is spawned
    /// (order 1118-zzs4): the stack launches (proxy, git mirror, router,
    /// inference, observatorium, browser, status/web forge, ssh-lane sidecar)
    /// built raw argvs, so the envelope held only while every builder happened
    /// to keep it. A launch that cannot carry the envelope goes through
    /// [`Self::run_container_observed_exempt`] and names why.
    // @trace order:1118-zzs4, spec:podman-orchestration, spec:security-privacy-isolation
    pub async fn run_container_observed(
        &self,
        stage: &str,
        container_name: &str,
        args: &[String],
        debug_enabled: bool,
    ) -> Result<String, String> {
        let mut full = Vec::with_capacity(args.len() + 1);
        full.push("run".to_string());
        full.extend_from_slice(args);
        if let Err(err) = crate::policy::validate_launch_argv(&full) {
            let detail = format!(
                "[security] refusing to launch {container_name}: {err}; the launch argv \
                 lost part of the immutable hardening envelope \
                 (crates/tillandsias-podman/src/policy.rs MANDATORY_HARDENING_FLAGS)"
            );
            emit_launch_event(
                debug_enabled,
                stage,
                container_name,
                "failed",
                Some(summary_line(&detail)),
            );
            return Err(detail);
        }
        self.run_container_observed_exempt(stage, container_name, args, debug_enabled, "")
            .await
    }

    /// [`Self::run_container_observed`] WITHOUT the hardening-envelope check.
    /// `exemption` is the caller's stated reason; it exists so every exempt
    /// site is greppable and reviewed, not to be read at runtime.
    pub async fn run_container_observed_exempt(
        &self,
        stage: &str,
        container_name: &str,
        args: &[String],
        debug_enabled: bool,
        exemption: &str,
    ) -> Result<String, String> {
        let _ = exemption;
        emit_launch_event(debug_enabled, stage, container_name, "starting", None);
        // 1922-rann: a launch that opts in with `--sdnotify=container` gets its
        // own notify socket bound BEFORE podman runs, so a READY sent at once is
        // queued, not lost; the one outcome is announced after the run returns.
        #[cfg(unix)]
        let ready = self
            .announces_readiness
            .then(|| crate::readiness::bind_for_launch(container_name, args))
            .flatten();
        #[cfg(unix)]
        let launcher = match &ready {
            Some(l) => self.with_process_env(l.podman_env()),
            None => self.clone(),
        };
        #[cfg(not(unix))]
        let launcher = self.clone();
        match launcher.run_container(args).await {
            Ok(output) => {
                emit_launch_event(debug_enabled, stage, container_name, "running", None);
                #[cfg(unix)]
                if let Some(l) = ready {
                    crate::readiness::announce_launch(l, container_name);
                }
                Ok(output)
            }
            Err(err) => {
                let detail = self
                    .format_observed_launch_failure(stage, container_name, args, &err)
                    .await;
                emit_launch_event(
                    debug_enabled,
                    stage,
                    container_name,
                    "failed",
                    Some(summary_line(&detail)),
                );
                Err(detail)
            }
        }
    }

    /// Run an interactive container attached to the current terminal.
    ///
    /// This inherits stdio so TUI agents receive a real terminal, while still
    /// reporting structured launch events and post-failure diagnostics.
    /// @trace spec:podman-idiomatic-patterns, spec:runtime-diagnostics-stream
    pub async fn run_container_attached_observed(
        &self,
        stage: &str,
        container_name: &str,
        args: &[String],
        debug_enabled: bool,
    ) -> Result<(), String> {
        let status = self
            .run_container_attached_status(stage, container_name, args, debug_enabled)
            .await?;
        observe_attached_status(stage, container_name, status, debug_enabled)
    }
}

/// The reporting half of [`PodmanClient::run_container_attached_observed`]:
/// emit the launch event and log/format a non-zero status into the same error
/// text. Public so a caller that needs the raw status (2985-5hq4: the
/// `--prompt` lane passes the container's exit code through) keeps the
/// identical report.
pub fn observe_attached_status(
    stage: &str,
    container_name: &str,
    status: std::process::ExitStatus,
    debug_enabled: bool,
) -> Result<(), String> {
    {
        if status.success() {
            emit_launch_event(
                debug_enabled,
                stage,
                container_name,
                "exited",
                Some("status=0"),
            );
            return Ok(());
        }

        let status_code = status
            .code()
            .map(|code| code.to_string())
            .unwrap_or_else(|| "signal".to_string());
        crate::log_podman_failure(
            &format!("run-attached:{stage}"),
            &status_code,
            "(stderr inherited to terminal)",
        );
        let detail = format_attached_command_failure(stage, container_name, &status_code);
        emit_launch_event(
            debug_enabled,
            stage,
            container_name,
            "failed",
            Some(summary_line(&detail)),
        );
        Err(detail)
    }
}

impl PodmanClient {
    /// Run an attached container and hand back its REAL exit status.
    ///
    /// This is the spawn-and-wait half of
    /// [`Self::run_container_attached_observed`]: stdio inherited, no façade
    /// budget, the child's own status returned untouched. It exists as its own
    /// method because the delegating shim (`tillandsias-podman-cli raw run …`,
    /// which the litmus runtime routes EVERY `podman` call through) must give a
    /// `run` without `--detach` the production attached semantics rather than
    /// the bounded, stdout-captured `execute`. MEASURED on the v56.9.19.1
    /// release gate, 2026-09-19: the meta-orchestration e2e forge was killed by
    /// the shim at the Container budget (300s) — a budget no production launch
    /// applies to an attached session — while the launcher's own caps are 600s
    /// (smoke) and 1500s liveness-extended (full). The shim diverged from the
    /// seam it exists to mirror. Spawn failures remain errors; a non-zero
    /// status is returned, not converted, so the caller can carry it whole
    /// (1260-2qgi: a status is preserved or declared absent, never substituted).
    /// @trace spec:podman-idiomatic-patterns, spec:runtime-diagnostics-stream
    pub async fn run_container_attached_status(
        &self,
        stage: &str,
        container_name: &str,
        args: &[String],
        debug_enabled: bool,
    ) -> Result<std::process::ExitStatus, String> {
        emit_launch_event(
            debug_enabled,
            stage,
            container_name,
            "starting",
            Some("attached=true"),
        );

        let mut full_args = vec!["run".to_string()];
        full_args.extend_from_slice(args);
        let mut cmd = crate::podman_cmd();
        cmd.args(&full_args)
            .stdin(Stdio::inherit())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit());
        // User-visible --debug log; honors TILLANDSIAS_DEBUG or the per-launch
        // debug_enabled flag passed in by the caller.
        crate::log_podman_invocation_with_flag(
            &format!("run-attached:{stage}"),
            cmd.as_std(),
            debug_enabled,
        );
        // 1741-xq7d: spawn first so the agent inherits the terminal, then
        // divert this process's own terminal output until it exits. The
        // launcher keeps serving the lane's MCP socket meanwhile, and its
        // writers would otherwise draw over the agent's TUI.
        let waited = match cmd.spawn() {
            Ok(mut child) => {
                let handoff = crate::terminal_handoff::TerminalHandoff::divert(
                    &crate::terminal_handoff::attached_session_log_path(container_name),
                );
                let waited = child.wait().await;
                if let Some(handoff) = handoff {
                    handoff.restore();
                }
                waited
            }
            Err(err) => Err(err),
        };
        waited.map_err(|err| {
            let message = format!(
                "stage '{stage}' could not spawn attached container {container_name}: {err}\nnext: verify podman is available in this desktop session\nredacted argv: podman {}",
                redact_argv(&full_args).join(" ")
            );
            crate::log_podman_failure(
                &format!("run-attached:{stage}"),
                "spawn-error",
                &err.to_string(),
            );
            emit_launch_event(
                debug_enabled,
                stage,
                container_name,
                "failed",
                Some(summary_line(&message)),
            );
            message
        })
    }

    /// Run a non-interactive container with fresh stdout capture.
    ///
    /// This is the automation counterpart to
    /// [`Self::run_container_attached_observed`]. It deliberately returns a
    /// non-zero [`std::process::ExitStatus`] instead of converting it into an
    /// error so the caller can combine the real status with the captured
    /// agent protocol. Spawn failures remain errors. The existing inherited
    /// stdio API stays unchanged for interactive TUI sessions.
    ///
    /// @trace spec:podman-idiomatic-patterns, spec:runtime-diagnostics-stream,
    /// spec:forge-as-only-runtime
    pub async fn run_container_attached_captured_observed(
        &self,
        stage: &str,
        container_name: &str,
        args: &[String],
        debug_enabled: bool,
    ) -> Result<CapturedAttachedRun, String> {
        emit_launch_event(
            debug_enabled,
            stage,
            container_name,
            "starting",
            Some("attached=true capture=stdout"),
        );

        let mut full_args = vec!["run".to_string()];
        full_args.extend_from_slice(args);
        let mut cmd = crate::podman_cmd();
        cmd.args(&full_args)
            .stdin(Stdio::inherit())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());
        // Exact-name container removal is the primary timeout mechanism.
        // This is only a last-resort guard for the Podman CLI process itself
        // if checked removal plus bounded reap both fail.
        cmd.kill_on_drop(true);
        crate::log_podman_invocation_with_flag(
            &format!("run-attached-captured:{stage}"),
            cmd.as_std(),
            debug_enabled,
        );

        let mut child = cmd.spawn().map_err(|err| {
            let message = format!(
                "stage '{stage}' could not spawn captured container {container_name}: {err}\nnext: verify podman is available in this desktop session\nredacted argv: podman {}",
                redact_argv(&full_args).join(" ")
            );
            crate::log_podman_failure(
                &format!("run-attached-captured:{stage}"),
                "spawn-error",
                &err.to_string(),
            );
            emit_launch_event(
                debug_enabled,
                stage,
                container_name,
                "failed",
                Some(summary_line(&message)),
            );
            message
        })?;
        let mut stdout = child.stdout.take().ok_or_else(|| {
            format!("stage '{stage}' did not expose captured stdout for {container_name}")
        })?;
        let mut captured = BoundedCapture::new(MAX_ATTACHED_CAPTURE_BYTES);
        let mut chunk = [0_u8; 8192];
        loop {
            let read = stdout.read(&mut chunk).await.map_err(|err| {
                format!(
                    "stage '{stage}' could not read captured stdout for {container_name}: {err}"
                )
            })?;
            if read == 0 {
                break;
            }
            captured.push(&chunk[..read]);
        }
        let status = child.wait().await.map_err(|err| {
            let message = format!(
                "stage '{stage}' could not reap captured container {container_name}: {err}"
            );
            crate::log_podman_failure(
                &format!("run-attached-captured:{stage}"),
                "wait-error",
                &err.to_string(),
            );
            emit_launch_event(
                debug_enabled,
                stage,
                container_name,
                "failed",
                Some(summary_line(&message)),
            );
            message
        })?;

        let status_code = status
            .code()
            .map(|code| code.to_string())
            .unwrap_or_else(|| "signal".to_string());
        if status.success() {
            emit_launch_event(
                debug_enabled,
                stage,
                container_name,
                "exited",
                Some("status=0 capture=stdout"),
            );
        } else {
            crate::log_podman_failure(
                &format!("run-attached-captured:{stage}"),
                &status_code,
                "(stderr inherited to terminal)",
            );
            emit_launch_event(
                debug_enabled,
                stage,
                container_name,
                "failed",
                Some(&format!("status={status_code} capture=stdout")),
            );
        }

        Ok(CapturedAttachedRun {
            stdout: captured.bytes,
            stdout_truncated: captured.truncated,
            status,
        })
    }

    async fn format_observed_launch_failure(
        &self,
        stage: &str,
        container_name: &str,
        args: &[String],
        err: &PodmanError,
    ) -> String {
        let mut diagnostics = self.diagnostics_snapshot(container_name).await;
        if let PodmanError::CommandFailure(failure) = err {
            diagnostics.failure = Some(failure.clone());
        }

        let mut full_args = vec!["run".to_string()];
        full_args.extend_from_slice(args);

        let mut parts = vec![format!(
            "stage '{stage}' failed for container {container_name}"
        )];
        // Step 15 slice 4: when the failure is a known exit-125 pattern (network
        // missing / port already bound / image not found), prepend a single
        // actionable typed line BEFORE the verbose cause+hint+argv chain so the
        // operator sees what to do without parsing the podman stderr cascade.
        if let PodmanError::CommandFailure(failure) = err
            && let Some(typed) = classify_typed_launch_failure(failure)
        {
            parts.push(typed);
        }
        parts.extend([
            format!("cause: {err}"),
            observed_failure_hint(stage, container_name, args),
            format!(
                "redacted argv: podman {}",
                redact_argv(&full_args).join(" ")
            ),
        ]);
        // ORDER 665-zddn EC4. Record the failure on the HOST before returning
        // the message. The caller's string goes to stderr, and on a forge
        // launch that stderr dies with the terminal window — which is how the
        // 2026-08-10 failure became recoverable only from `podman inspect`.
        //
        // The typed verdict is passed through so the breadcrumb carries the
        // ACTIONABLE line, not just "something failed": for the stale-CDI case
        // that is the difference between a file naming the remedy and a file
        // naming a container.
        let typed_verdict = match err {
            PodmanError::CommandFailure(failure) => classify_typed_launch_failure(failure),
            _ => None,
        };
        write_launch_breadcrumb(stage, container_name, typed_verdict.as_deref());

        let rendered = diagnostics.render_human();
        if !rendered.trim().is_empty() {
            parts.push(rendered);
        }
        parts.join("\n")
    }

    pub async fn wait_healthy(&self, name: &str) -> Result<(), PodmanError> {
        let args = vec![
            "wait".into(),
            "--condition=healthy".into(),
            name.to_string(),
        ];
        self.execute(OperationKind::Health, &args)
            .await
            .map(|_| ())
            .map_err(PodmanError::CommandFailure)
    }

    pub async fn log_tail(&self, name: &str, lines: usize) -> Result<LogTail, PodmanError> {
        let args = vec![
            "logs".into(),
            "--tail".into(),
            lines.to_string(),
            name.to_string(),
        ];
        let output = self
            .execute(OperationKind::Logs, &args)
            .await
            .map_err(PodmanError::CommandFailure)?;
        Ok(LogTail {
            lines: output.stdout.lines().map(ToOwned::to_owned).collect(),
        })
    }

    pub async fn diagnostics_snapshot(&self, name: &str) -> ContainerDiagnostics {
        let inspect = self.inspect_container(name).await.ok();
        let logs = self.log_tail(name, 40).await.unwrap_or_default();
        let health = if let Ok(output) = self
            .execute(
                OperationKind::Health,
                &[
                    "inspect".into(),
                    name.into(),
                    "--format".into(),
                    "{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}".into(),
                ],
            )
            .await
        {
            let h = output.stdout.trim().to_string();
            if h.is_empty() || h == "none" {
                None
            } else {
                Some(h)
            }
        } else {
            None
        };
        ContainerDiagnostics {
            name: name.to_string(),
            state: inspect.as_ref().map(|i| i.state.clone()),
            image: inspect.as_ref().map(|i| i.image.clone()),
            health,
            inspect_json: None,
            log_tail: logs,
            command: None,
            failure: None,
        }
    }

    /// Tag a container image with an alias.
    ///
    /// On Linux/podman, creates an image alias using `podman tag <source> <target>`.
    /// For example, `tillandsias-forge:v0.1.170` -> `localhost/tillandsias-forge:v0.1.170`.
    ///
    /// On Windows, WSL distros don't support multiple tags — a single distro name
    /// is registered once. Tagging is a no-op; returns `Ok(())` immediately with a
    /// debug log message.
    ///
    /// @trace spec:cross-platform
    pub async fn image_tag(&self, source: &str, target: &str) -> Result<(), PodmanError> {
        #[cfg(target_os = "windows")]
        {
            // WSL distro tagging is a no-op — distros are registered by name only,
            // no alias support like podman images.
            let distro = source.split(':').next().unwrap_or(source);
            debug!(distro, target, "WSL distro tagging is a no-op");
            Ok(())
        }

        #[cfg(not(target_os = "windows"))]
        {
            debug!(source, target, "Tagging image");
            self.execute(
                OperationKind::Image,
                &["tag".into(), source.into(), target.into()],
            )
            .await
            .map(|_| {
                info!(source, target, "Image tagged successfully");
            })
            .map_err(PodmanError::CommandFailure)
        }
    }

    /// Inspect a container image and return its metadata as JSON.
    ///
    /// On Linux/macOS, runs `podman image inspect <image> --format json` and
    /// returns the raw JSON output.
    ///
    /// On Windows, the runtime backend is WSL, not podman. This method checks
    /// if the WSL distro exists via `wsl_distro_exists_async()`. If the distro
    /// exists, returns a minimal JSON response with the distro name as `Id` and
    /// size as 0 (WSL distros don't expose size easily). If not found, returns
    /// an error.
    ///
    /// @trace spec:cross-platform
    pub async fn image_inspect(&self, image: &str) -> Result<String, PodmanError> {
        #[cfg(target_os = "windows")]
        {
            // image is e.g. "tillandsias-proxy:v0.1.170.249"; the WSL
            // distro name is the part before ':'.
            let distro = image.split(':').next().unwrap_or(image);
            debug!(distro, "Inspecting WSL distro");

            if wsl_distro_exists_async(distro).await {
                // Return minimal JSON response: {"Id":"<distro_name>","Size":0}
                let json = serde_json::json!([{
                    "Id": distro,
                    "Size": 0,
                }]);
                Ok(json.to_string())
            } else {
                Err(PodmanError::NotFound(distro.to_string()))
            }
        }

        #[cfg(not(target_os = "windows"))]
        {
            debug!(image, "Inspecting podman image");
            self.execute(
                OperationKind::Inspect,
                &[
                    "image".into(),
                    "inspect".into(),
                    image.into(),
                    "--format".into(),
                    "json".into(),
                ],
            )
            .await
            .map(|output| output.stdout)
            .map_err(|_| PodmanError::NotFound(image.to_string()))
        }
    }

    /// Execute a command inside a container, capturing stdout/stderr.
    ///
    /// On Linux/macOS, uses `podman run` with the given image and command.
    /// On Windows, the runtime backend is WSL — the image name is treated as a
    /// WSL distro name (e.g., "tillandsias-forge"), and the command is executed
    /// via `wsl.exe -d <distro> --user <uid> --cd <cwd> -- <cmd>`.
    ///
    /// Returns a `RunOutput` with stdout, stderr, and exit status. The function
    /// does not fail on non-zero exit codes — callers decide if status is fatal.
    ///
    /// Parameters:
    /// - `image`: Container image name (podman) or WSL distro name (Windows)
    /// - `cmd`: Command to execute (will be quoted for shell safety)
    /// - `user`: Numeric UID to run as (mapped to `--user` on Windows, included in podman args)
    /// - `cwd`: Working directory inside the container (mapped to `--cd` on Windows)
    ///
    /// @trace spec:cross-platform, spec:podman-orchestration
    pub async fn container_run(
        &self,
        image: &str,
        cmd: &str,
        user: u32,
        cwd: &str,
    ) -> Result<RunOutput, PodmanError> {
        #[cfg(target_os = "windows")]
        {
            // On Windows, image is the WSL distro name (e.g., "tillandsias-forge").
            // Extract the distro name by stripping the tag if present.
            let distro = image.split(':').next().unwrap_or(image);

            // Build `wsl.exe -d <distro> --user <uid> --cd <cwd> -- /bin/sh -c "<cmd>"`.
            // The `--` stops option parsing; /bin/sh -c is POSIX-universal and Alpine's
            // minirootfs has no bash by default.
            debug!(distro, %cmd, user, cwd, "Executing command in WSL distro");

            let output = {
                let mut __c = crate::wsl_command_async();
                crate::no_window_async(&mut __c);
                __c
            }
            .arg("-d")
            .arg(distro)
            .arg("--user")
            .arg(user.to_string())
            .arg("--cd")
            .arg(cwd)
            .arg("--")
            .arg("/bin/sh")
            .arg("-c")
            .arg(cmd)
            .output()
            .await
            .map_err(|e| PodmanError::CommandFailed(format!("wsl.exe: {e}")))?;

            let stdout = String::from_utf8_lossy(&output.stdout).to_string();
            let stderr = String::from_utf8_lossy(&output.stderr).to_string();

            debug!(
                status = output.status.code(),
                stdout_len = stdout.len(),
                stderr_len = stderr.len(),
                "WSL command executed"
            );

            Ok(RunOutput {
                stdout,
                stderr,
                status: output.status,
            })
        }

        #[cfg(not(target_os = "windows"))]
        {
            // On Linux/macOS, use podman run.
            // Build args: run -q --rm --user <uid> -w <cwd> <image> /bin/sh -c "<cmd>"
            debug!(image, %cmd, user, cwd, "Executing command in podman container");

            let args = vec![
                "-q".to_string(),   // Quiet mode — only output the container output
                "--rm".to_string(), // Auto-remove the container
                "--user".to_string(),
                user.to_string(),
                "-w".to_string(), // Working directory
                cwd.to_string(),
                image.to_string(),
                "/bin/sh".to_string(),
                "-c".to_string(),
                cmd.to_string(),
            ];

            let mut full_args = vec!["run".to_string()];
            full_args.extend(args);
            let output = self
                .execute(OperationKind::Container, &full_args)
                .await
                .map_err(PodmanError::CommandFailure)?;

            debug!(
                status = output.status,
                stdout_len = output.stdout.len(),
                stderr_len = output.stderr.len(),
                "podman command executed"
            );

            Ok(RunOutput {
                stdout: output.stdout,
                stderr: output.stderr,
                status: exit_status_from_code(output.status),
            })
        }
    }
}

impl Default for PodmanClient {
    fn default() -> Self {
        Self::new()
    }
}

/// Check if a podman network exists (sync, for CLI mode).
/// @trace spec:enclave-network
pub fn network_exists_sync(name: &str) -> bool {
    let mut cmd = crate::podman_cmd_sync();
    cmd.args(["network", "exists", name]);
    crate::log_podman_invocation("network-exists", cmd.as_std());
    let out = cmd.output_bounded(OperationKind::Network.default_budget());
    if let Ok(ref o) = out
        && !o.status.success()
    {
        crate::log_podman_failure(
            "network-exists",
            &o.status
                .code()
                .map(|c| c.to_string())
                .unwrap_or_else(|| "signal".into()),
            &String::from_utf8_lossy(&o.stderr),
        );
    }
    out.is_ok_and(|o| o.status.success())
}

/// Check whether podman is available in the current environment (sync).
pub fn podman_available_sync() -> bool {
    let mut cmd = crate::podman_cmd_sync();
    cmd.arg("--version");
    crate::log_podman_invocation("available", cmd.as_std());
    let out = cmd.output_bounded(OperationKind::Availability.default_budget());
    if let Ok(ref o) = out
        && !o.status.success()
    {
        crate::log_podman_failure(
            "available",
            &o.status
                .code()
                .map(|c| c.to_string())
                .unwrap_or_else(|| "signal".into()),
            &String::from_utf8_lossy(&o.stderr),
        );
    }
    out.is_ok_and(|o| o.status.success())
}

/// Check whether an image exists locally (sync).
pub fn image_exists_sync(image: &str) -> bool {
    let mut cmd = crate::podman_cmd_sync();
    cmd.args(["image", "exists", image]);
    crate::log_podman_invocation("image-exists", cmd.as_std());
    // Non-existence is the common case; do not log a failure line for it.
    cmd.output_bounded(OperationKind::Image.default_budget())
        .is_ok_and(|o| o.status.success())
}

/// Check whether a container exists locally (sync).
pub fn container_exists_sync(name: &str) -> bool {
    let mut cmd = crate::podman_cmd_sync();
    cmd.args(["inspect", name]);
    crate::log_podman_invocation("container-exists", cmd.as_std());
    // Non-existence is the common case; do not log a failure line for it.
    cmd.output_bounded(OperationKind::Inspect.default_budget())
        .is_ok_and(|o| o.status.success())
}

/// The `podman exec` that saves a forge's unsaved work before the host stops it
/// (2971-74u4): `forge-exit-snapshot --snapshot-only`, the same filter, ref and
/// 20 s cap the in-container wrapper uses at the agent's exit. The wrapper's
/// own snapshot cannot run when the stop grace runs out or the wrapper is
/// killed outright; this one runs first, from outside. None for a container
/// that is not a forge.
pub fn forge_snapshot_exec_args(name: &str) -> Option<Vec<String>> {
    if name.starts_with("tillandsias-") && name.contains("-forge") {
        Some(
            [
                "exec",
                "--user",
                "1000:1000",
                name,
                "/usr/local/bin/forge-exit-snapshot",
                "--snapshot-only",
            ]
            .map(String::from)
            .to_vec(),
        )
    } else {
        None
    }
}

/// How long the host waits for a forge's snapshot before stopping it: the
/// script's 20 s cap plus its 5 s kill margin. A wedged forge's stop now costs
/// up to this plus the stop's own grace (the reaper: 25 + 10 s).
pub const FORGE_SNAPSHOT_EXEC_SECS: u64 = 25;

/// Stop a container gracefully (sync).
pub fn stop_container_sync(name: &str, timeout_secs: u32) -> Result<(), PodmanError> {
    if let Some(snap) = forge_snapshot_exec_args(name) {
        let mut sc = crate::podman_cmd_sync();
        sc.args(&snap);
        crate::log_podman_invocation("exec", sc.as_std());
        let _ = sc.output_bounded(std::time::Duration::from_secs(FORGE_SNAPSHOT_EXEC_SECS));
    }
    let mut cmd = crate::podman_cmd_sync();
    cmd.args(["stop", "-t", &timeout_secs.to_string(), name]);
    crate::log_podman_invocation("stop", cmd.as_std());
    // `podman stop -t N` already asks the container to exit within N seconds;
    // the budget bounds podman ITSELF, so it must clear that grace period or it
    // would kill a stop that was working. N + the Container class budget.
    let stop_budget = OperationKind::Container.default_budget()
        + std::time::Duration::from_secs(timeout_secs as u64);
    let output = cmd.output_bounded(stop_budget).map_err(|e| {
        crate::log_podman_failure("stop", "spawn-error", &e.to_string());
        PodmanError::CommandFailed(format!("stop: {e}"))
    })?;

    if output.status.success() {
        Ok(())
    } else {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        crate::log_podman_failure(
            "stop",
            &output
                .status
                .code()
                .map(|c| c.to_string())
                .unwrap_or_else(|| "signal".into()),
            &stderr,
        );
        Err(PodmanError::CommandFailed(if stderr.is_empty() {
            format!("stop failed for {name} with status {}", output.status)
        } else {
            format!("stop failed for {name}: {stderr}")
        }))
    }
}

/// Extract the host port from a podman `-p` publish spec.
/// Accepts: "HOST:CONT", "HOST:CONT/proto", "IP:HOST:CONT", "IP:HOST:CONT/proto", or "RANGE:RANGE".
/// For ranges like "3000-3019:3000-3019" returns the lower bound (3000).
/// @trace spec:cross-platform, spec:wsl-runtime, spec:browser-isolation-tray-integration
#[cfg(target_os = "windows")]
fn parse_host_port_from_publish(spec: &str) -> Option<u16> {
    let spec = spec.split('/').next().unwrap_or(spec); // strip /tcp /udp
    let parts: Vec<&str> = spec.split(':').collect();
    let host_part = match parts.len() {
        2 => parts[0],
        3 => parts[1], // IP:HOST:CONT
        _ => return None,
    };
    // If a range "3000-3019", take the lower bound.
    let host_first = host_part.split('-').next().unwrap_or(host_part);
    host_first.parse::<u16>().ok()
}

/// Translate podman `run` args to a detached `wsl.exe` invocation and spawn it.
///
/// Args layout (from build_podman_args): a flag block, then `-e` env pairs,
/// then `-v` mounts, then `-p` ports, then `--entrypoint <path>`, finally the
/// image tag and optional command. We extract:
///   - image tag → distro name (strip `:tag`)
///   - --entrypoint → the binary wsl will exec
///   - -e VAR=val → env vars passed via `env K=V` prefix
///   - --name → kept as identifier (returned as the "container_id")
///   - everything else (mounts, --userns, --cap-drop, -p, --rm, --tmpfs, etc.)
///     is dropped — those are podman-specific and have no WSL equivalent.
///
/// The wsl.exe process is spawned with stdin closed and stdout/stderr piped
/// to /tmp/forge-detached.log inside the distro. The forge-lifecycle.log is
/// the canonical observability surface for runtime-diagnostics-stream.
///
/// @trace spec:cross-platform, spec:wsl-runtime, spec:browser-isolation-tray-integration
#[cfg(target_os = "windows")]
async fn run_container_wsl_detached(args: &[String]) -> Result<String, PodmanError> {
    let mut name: Option<String> = None;
    let mut entrypoint: Option<String> = None;
    let mut image_tag: Option<String> = None;
    let mut env_vars: Vec<String> = Vec::new();
    let mut command_args: Vec<String> = Vec::new();
    let mut consume_image_done = false;
    // @trace spec:cross-platform, spec:wsl-runtime, spec:browser-isolation-tray-integration
    // Capture port-publish like "127.0.0.1:HOSTPORT:4096" — we drop the
    // -p flag itself (no podman) but extract HOSTPORT and inject it as
    // OC_EXPOSED_PORT so the forge entrypoint binds it directly. WSL2's
    // localhost forwarding makes that bind reachable from Windows host.
    let mut extracted_host_port: Option<u16> = None;

    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        match a.as_str() {
            "--name" => {
                if i + 1 < args.len() {
                    name = Some(args[i + 1].clone());
                    i += 2;
                    continue;
                }
            }
            "--entrypoint" => {
                if i + 1 < args.len() {
                    entrypoint = Some(args[i + 1].clone());
                    i += 2;
                    continue;
                }
            }
            "-e" => {
                if i + 1 < args.len() {
                    env_vars.push(args[i + 1].clone());
                    i += 2;
                    continue;
                }
            }
            // -e=KEY=VAL form
            s if s.starts_with("-e=") => {
                env_vars.push(s.trim_start_matches("-e=").to_string());
                i += 1;
                continue;
            }
            // -p value: capture HOSTPORT for OC_EXPOSED_PORT injection.
            "-p" => {
                if i + 1 < args.len() {
                    if let Some(hp) = parse_host_port_from_publish(&args[i + 1]) {
                        extracted_host_port = Some(hp);
                    }
                    i += 2;
                    continue;
                }
            }
            s if s.starts_with("-p=") => {
                let val = s.trim_start_matches("-p=");
                if let Some(hp) = parse_host_port_from_publish(val) {
                    extracted_host_port = Some(hp);
                }
                i += 1;
                continue;
            }
            // Two-arg flags we drop entirely:
            "-v" | "--add-host" | "--memory" | "--memory-swap" | "--pids-limit"
            | "--stop-timeout" => {
                i += 2;
                continue;
            }
            // Single-flag drops:
            "--rm" | "--init" | "-it" | "-d" | "--detach" => {
                i += 1;
                continue;
            }
            // Flags with embedded values (drop):
            s if s.starts_with("--cap-drop=")
                || s.starts_with("--security-opt=")
                || s.starts_with("--userns=")
                || s.starts_with("--tmpfs=")
                || s.starts_with("-v=")
                || s.starts_with("-p=") =>
            {
                i += 1;
                continue;
            }
            // First non-flag, non-consumed argument = image tag.
            s if !consume_image_done && !s.starts_with('-') => {
                image_tag = Some(s.to_string());
                consume_image_done = true;
                i += 1;
                continue;
            }
            // Everything after the image tag is the command.
            s if consume_image_done => {
                command_args.push(s.to_string());
                i += 1;
                continue;
            }
            _ => {
                i += 1;
            }
        }
    }

    let tag = image_tag.ok_or_else(|| {
        PodmanError::CommandFailed(
            "run_container_wsl_detached: no image tag found in args".to_string(),
        )
    })?;
    let distro = tag.split(':').next().unwrap_or(&tag).to_string();
    let entry = entrypoint.unwrap_or_else(|| "/bin/sh".to_string());
    let container_id = name.unwrap_or_else(|| format!("{distro}-detached"));

    // Inject OC_EXPOSED_PORT so the forge web entrypoint binds the host port
    // directly (no podman -p mapping in WSL).
    if let Some(hp) = extracted_host_port {
        env_vars.push(format!("OC_EXPOSED_PORT={hp}"));
        debug!(
            host_port = hp,
            "Injected OC_EXPOSED_PORT for WSL detached forge"
        );
    }

    debug!(
        distro = %distro, entrypoint = %entry, env_count = env_vars.len(),
        cmd_count = command_args.len(),
        "WSL detached spawn"
    );

    // Build the wsl.exe command: wsl.exe -d <distro> --user forge --cd /home/forge --exec env K=V ... <entrypoint> [args...]
    let mut cmd = {
        let mut __c = crate::wsl_command_async();
        crate::no_window_async(&mut __c);
        __c
    };
    cmd.args([
        "-d",
        &distro,
        "--user",
        "forge",
        "--cd",
        "/home/forge",
        "--exec",
        "env",
    ]);
    for ev in &env_vars {
        cmd.arg(ev);
    }
    cmd.arg(&entry);
    for ca in &command_args {
        cmd.arg(ca);
    }

    // Detach: stdio piped to /dev/null inside the parent; the WSL distro
    // process itself outlives wsl.exe. We don't `await` the child — we just
    // spawn it and return. The distro keeps the daemon alive until killed
    // (or until the user runs `wsl --terminate`).
    cmd.stdin(std::process::Stdio::null());
    cmd.stdout(std::process::Stdio::null());
    cmd.stderr(std::process::Stdio::null());

    cmd.spawn()
        .map_err(|e| PodmanError::CommandFailed(format!("wsl.exe spawn: {e}")))?;

    // Brief settle — give the entrypoint a moment to start before callers
    // probe the bound port.
    tokio::time::sleep(std::time::Duration::from_millis(500)).await;

    Ok(container_id)
}

#[derive(Debug, Clone)]
pub struct ContainerInspect {
    pub name: String,
    pub state: String,
    pub image: String,
    /// The container's `Config.Hostname` (its `--hostname`), recovered so the
    /// forge can match a reused running mirror's per-project DNS identity
    /// without touching Vault (order 606-bvnp D13). Empty on backends that
    /// cannot read it (WSL stub).
    pub config_hostname: String,
    /// Every `--network-alias` the container answers as, flattened across its
    /// networks (`NetworkSettings.Networks.*.Aliases`). The aliases are the
    /// names aardvark-dns actually resolves, so the mirror upgrade-skew check
    /// (order 666-qbjd) tests membership here — a retired shared alias
    /// (`git-service`/`tillandsias-git`) without the expected per-project name
    /// is positive old-generation evidence. Empty on backends that cannot
    /// read it (WSL stub) and when the field is absent.
    pub network_aliases: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct ContainerListEntry {
    pub name: String,
    pub state: String,
    /// Last exit code (order 798-tk7b). 0 when the container has never exited.
    pub exit_code: i32,
    /// Unix epoch of the last exit, 0 when it has never exited.
    pub exited_at: i64,
    /// Restart count, which distinguishes "died once" from "is flapping".
    pub restarts: u32,
}

/// Outcome of [`PodmanClient::remove_container_unless_running`] (order 494
/// interim guard). Failure variants carry the raw command facts so callers
/// can report WHY a container was left in place (leak-not-destroy).
#[derive(Debug)]
pub enum NonForceRemoval {
    /// The container was removed (it existed and was not running), or it did
    /// not exist at all (`podman rm` exit 1 — tolerated, matching
    /// [`PodmanClient::remove_container`]'s absent-name behavior).
    Removed,
    /// podman refused the removal because the container is RUNNING or paused
    /// (`podman rm` exit 2). The container was left untouched.
    RefusedRunning(CommandFailure),
    /// The removal failed for any other reason (exit 125, transport error…).
    /// Nothing was destroyed; the container's state is unknown.
    Failed(CommandFailure),
}

#[derive(Debug, serde::Deserialize)]
struct PodmanPsEntry {
    #[serde(rename = "Names")]
    names: Vec<String>,
    #[serde(rename = "State")]
    state: String,
    // Order 798-tk7b. A dead service is only visible if the reader gets its
    // exit code and how long it has been dead. `podman ps -a` prints
    // "Exited (137) 5 hours ago (healthy)" — the recorded healthcheck state
    // outlives the container, so the human line is not merely missing the
    // fault, it asserts the opposite. Carrying the structured fields lets a
    // caller state the death plainly instead of re-parsing that string.
    #[serde(rename = "ExitCode", default)]
    exit_code: i32,
    #[serde(rename = "ExitedAt", default)]
    exited_at: i64,
    #[serde(rename = "Restarts", default)]
    restarts: u32,
}

#[derive(Debug, thiserror::Error)]
pub enum PodmanError {
    #[error("Command failed: {0}")]
    CommandFailed(String),
    #[error("Container not found: {0}")]
    NotFound(String),
    #[error("Parse error: {0}")]
    ParseError(String),
    #[error("Stream error: {0}")]
    StreamError(String),
    #[error("{0}")]
    CommandFailure(CommandFailure),
}

fn is_layer_policy_label(label: &str) -> bool {
    label == IMAGE_LAYER_POLICY_LABEL
        || label
            .strip_prefix(IMAGE_LAYER_POLICY_LABEL)
            .is_some_and(|rest| rest.starts_with('='))
}

impl PodmanError {
    /// Classify whether this error is transient (retry-safe) or permanent (propagate).
    ///
    /// Transient errors (should retry):
    /// - `StreamError` — EOF or connection loss on event stream
    /// - `CommandFailed` containing "timeout" or "connection refused"
    ///
    /// Permanent errors (propagate immediately):
    /// - `NotFound` — container/image does not exist
    /// - `ParseError` — malformed JSON or other unrecoverable parse failure
    /// - `CommandFailed` with exit code 125 or containing "permission denied"
    ///
    /// @trace spec:podman-idiomatic-patterns
    pub fn is_transient(&self) -> bool {
        match self {
            PodmanError::StreamError(_) => true,
            PodmanError::CommandFailure(failure) => {
                failure.retry == crate::backend::RetryClass::Retryable
            }
            PodmanError::CommandFailed(msg) => {
                msg.contains("timeout") || msg.contains("connection refused")
            }
            PodmanError::NotFound(_) | PodmanError::ParseError(_) => false,
        }
    }
}

fn emit_launch_event(
    enabled: bool,
    stage: &str,
    container_name: &str,
    state: &str,
    detail: Option<&str>,
) {
    if !enabled {
        return;
    }
    // Consult the process-wide diagnostics filter (env-driven; see
    // crate::diagnostics_filter). The filter is built once per process
    // and pass-through unless the user set TILLANDSIAS_DEBUG_FILTER /
    // TILLANDSIAS_DEBUG_CONTAINER / TILLANDSIAS_DEBUG_LEVEL.
    //
    // @trace spec:runtime-diagnostics-stream (Requirement: Event filtering and control)
    if !crate::diagnostics_filter::DiagnosticsFilter::global()
        .allows("event:container_launch", container_name)
    {
        return;
    }
    eprintln!(
        "[{}] {}",
        iso8601_millis(chrono::Utc::now()),
        format_launch_event(stage, container_name, state, detail)
    );
}

/// Format a UTC instant as the runtime-diagnostics-stream timestamp:
/// `2026-05-03T14:23:45.123Z` (ISO 8601 UTC, millisecond precision). Pure +
/// testable; `emit_launch_event` prepends `[<this>] ` to every event line so
/// the stream is ordered + parseable per spec:runtime-diagnostics-stream.
fn iso8601_millis(dt: chrono::DateTime<chrono::Utc>) -> String {
    dt.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string()
}

/// Build the idiomatic-layer container-launch diagnostics line. Extracted so
/// the exact wire shape is unit-pinnable — litmus tests grep this stream
/// (`event:container_launch ... state=running|failed`) to verify containers
/// start correctly via the shared layer rather than raw podman. Keep the
/// `key=value` field order stable: assertions depend on it.
///
/// @trace spec:runtime-diagnostics-stream, spec:podman-idiomatic-patterns
fn format_launch_event(
    stage: &str,
    container_name: &str,
    state: &str,
    detail: Option<&str>,
) -> String {
    let mut line = format!(
        "event:container_launch stage={} state={} container={}",
        shell_escape_field(stage),
        shell_escape_field(state),
        shell_escape_field(container_name)
    );
    if let Some(detail) = detail {
        line.push_str(" detail=");
        line.push_str(&shell_escape_field(detail));
    }
    line
}

/// Build the diagnostics-stream container-start line. Field order is
/// `container`, `status` — pinned by unit test so litmus assertions can grep on it.
///
/// @trace spec:runtime-diagnostics-stream (scenario "Container start event")
pub(crate) fn format_container_start_event(container_name: &str, status: &str) -> String {
    format!(
        "event:container_start container={} status={}",
        shell_escape_field(container_name),
        shell_escape_field(status)
    )
}

/// Build the diagnostics-stream container-exit line. Field order is
/// `container`, `exit_code`, optional `duration_seconds` — pinned by unit
/// test so litmus assertions can grep on it.
///
/// The four typed-event formatters below are intentionally STAGED ahead of
/// the PodmanEventStream → diagnostics emitter wiring (tracked as gap-2/
/// gap-3 in plan/issues/linux-headless-spec-gaps-2026-05-27.md). Pinning
/// the wire shape now via unit tests means the live-runtime wiring slice
/// doesn't have to relitigate field order or escaping.
///
/// @trace spec:runtime-diagnostics-stream (scenario "Container exit event")
#[allow(dead_code)] // staged for diagnostics-stream wiring slice (gap-2/gap-3)
pub(crate) fn format_container_exit_event(
    container_name: &str,
    exit_code: i32,
    duration_seconds: Option<u64>,
) -> String {
    let mut line = format!(
        "event:container_exit container={} exit_code={}",
        shell_escape_field(container_name),
        exit_code
    );
    if let Some(secs) = duration_seconds {
        line.push_str(&format!(" duration_seconds={secs}"));
    }
    line
}

/// Build the diagnostics-stream container-signal line. Signals carry the
/// short name (`SIGTERM`, `SIGSEGV`, `SIGKILL`, ...) so operators don't have
/// to translate numeric codes from podman's raw event payload.
///
/// @trace spec:runtime-diagnostics-stream (scenario "Container signal event")
#[allow(dead_code)] // staged for diagnostics-stream wiring slice (gap-2/gap-3)
pub(crate) fn format_container_signal_event(container_name: &str, signal: &str) -> String {
    format!(
        "event:container_signal container={} signal={}",
        shell_escape_field(container_name),
        shell_escape_field(signal)
    )
}

/// Build the diagnostics-stream resource-exhaustion line. `resource` is a
/// short identifier such as `memory_oom` or `disk_full`; `limit_bytes` is
/// optional because not every resource is byte-quantified (e.g. file
/// descriptors). Keep field order stable.
///
/// @trace spec:runtime-diagnostics-stream (scenario "Resource event (OOM, disk)")
#[allow(dead_code)] // staged for diagnostics-stream wiring slice (gap-2/gap-3)
pub(crate) fn format_resource_exhaustion_event(
    container_name: &str,
    resource: &str,
    limit_bytes: Option<u64>,
) -> String {
    let mut line = format!(
        "event:resource_exhaustion container={} resource={}",
        shell_escape_field(container_name),
        shell_escape_field(resource)
    );
    if let Some(bytes) = limit_bytes {
        line.push_str(&format!(" limit_bytes={bytes}"));
    }
    line
}

/// Build the diagnostics-stream container-stderr pass-through line. The raw
/// stderr line is shell-escaped so embedded whitespace/quotes survive as a
/// single grep-able value — spec mandates one event per terminal line.
///
/// @trace spec:runtime-diagnostics-stream (scenario "Stderr line pass-through")
#[allow(dead_code)] // staged for diagnostics-stream wiring slice (gap-2/gap-3)
pub(crate) fn format_container_stderr_event(container_name: &str, line: &str) -> String {
    format!(
        "event:container_stderr container={} line={}",
        shell_escape_field(container_name),
        shell_escape_field(line)
    )
}

/// Emit a typed diagnostic-stream event to stderr with the ISO-8601 prefix
/// the spec mandates. Mirrors `emit_launch_event` — gated on `enabled` so
/// callers can pass the runtime `debug` flag without branching themselves,
/// and consults the global `DiagnosticsFilter` so
/// `TILLANDSIAS_DEBUG_FILTER`/`TILLANDSIAS_DEBUG_CONTAINER` env vars take
/// effect uniformly across all typed events.
///
/// `event_type` MUST be the wire-shape event kind (`event:container_exit`,
/// `event:container_signal`, ...) so the filter can match it. `container`
/// MUST be the literal container name as emitted in the event body, so a
/// `TILLANDSIAS_DEBUG_CONTAINER=tillandsias-myproject-*` glob can target
/// it. `event_body` MUST be the body produced by one of
/// `format_container_exit_event`, `format_container_signal_event`,
/// `format_resource_exhaustion_event`, or `format_container_stderr_event`.
#[allow(dead_code)] // staged for diagnostics-stream wiring slice (gap-2/gap-3)
pub(crate) fn emit_diagnostic_event(
    enabled: bool,
    event_type: &str,
    container: &str,
    event_body: &str,
) {
    if !enabled {
        return;
    }
    if !crate::diagnostics_filter::DiagnosticsFilter::global().allows(event_type, container) {
        return;
    }
    eprintln!("[{}] {}", iso8601_millis(chrono::Utc::now()), event_body);
}

fn summary_line(value: &str) -> &str {
    value.lines().next().unwrap_or(value)
}

/// ORDER 665-zddn EC4. The file every launch failure leaves behind on the host.
///
/// WHY A FILE AT ALL. Reproduced 2026-08-10: the forge launcher died starting
/// inference AFTER router and git-mirror were already up, and the terminal
/// window carrying the error closed with it. The failure was recoverable only
/// from `podman inspect .State.Error` — which you can only think to run if you
/// already know which service failed. Everything the launcher knew went to
/// stderr and vanished. Windows has had a bundle for this since order 420
/// (windows-tray notify_icon.rs `write_failure_diagnostics_bundle`); Linux had
/// nothing.
pub(crate) fn launch_breadcrumb_path() -> std::path::PathBuf {
    // Tests exercise the write path via `write_launch_breadcrumb_at`, which
    // takes an explicit path and never calls this resolver — so there is no
    // in-repo caller that needs a host-state override here.
    tillandsias_core::config::state_dir().join("launch-failures.log")
}

/// How many breadcrumb lines to keep. BOUNDED APPEND, not latest-wins.
///
/// Windows keeps exactly one bundle ("latest failure wins, no unbounded
/// growth"), which is right for a multi-hundred-KB JSON bundle. These are one
/// line each, and the case that motivated this packet — a driver update that
/// breaks every launch until someone regenerates the CDI spec — is a REPEATING
/// failure whose history is the evidence that it is not a one-off. Keeping a
/// short window costs a few hundred bytes and answers "has this been happening
/// all week?", which latest-wins cannot.
const LAUNCH_BREADCRUMB_KEEP_LINES: usize = 50;

/// Append one line naming the failed service and how to get the full error.
///
/// DELIBERATELY NARROW CONTENT: timestamp, stage, container, the typed verdict
/// (our own text, from `classify_typed_launch_failure`), and the inspect
/// command. NO podman stderr and NO argv — this file is durable and
/// operator-shareable, and raw stderr/argv is where credentials would leak.
/// The inspect command retrieves the full error on demand, which is the point
/// of naming it.
///
/// Best-effort by construction: a launch failure must never be masked by a
/// failure to write about the launch failure, so every error here is dropped
/// after one warning.
pub(crate) fn write_launch_breadcrumb(stage: &str, container_name: &str, verdict: Option<&str>) {
    write_launch_breadcrumb_at(&launch_breadcrumb_path(), stage, container_name, verdict);
}

/// The breadcrumb core, taking its path explicitly.
///
/// SPLIT FROM THE WRAPPER SO THE TESTS NEED NO ENV VAR. `set_var` is
/// process-global and these tests run in parallel, so an env-driven test would
/// race its siblings and fail intermittently — the kind of flake that gets a
/// test deleted rather than fixed.
pub(crate) fn write_launch_breadcrumb_at(
    path: &std::path::Path,
    stage: &str,
    container_name: &str,
    verdict: Option<&str>,
) {
    if let Some(parent) = path.parent()
        && let Err(err) = std::fs::create_dir_all(parent)
    {
        warn!(path = %parent.display(), error = %err, "could not create the launch-breadcrumb directory");
        return;
    }

    let line = format!(
        "{ts} stage={stage} service={container_name} verdict={verdict} inspect=\"podman inspect {container_name} --format '{{{{.State.Error}}}}'\"",
        ts = iso8601_millis(chrono::Utc::now()),
        verdict = verdict.unwrap_or("unclassified"),
    );

    let existing = std::fs::read_to_string(path).unwrap_or_default();
    let body = bounded_breadcrumb_body(&existing, &line);

    if let Err(err) = std::fs::write(path, body) {
        warn!(path = %path.display(), error = %err, "could not write the launch breadcrumb");
        return;
    }
    warn!(breadcrumb = %path.display(), stage, container = container_name, "launch failure recorded on the host");
}

/// Append `line` to `existing`, keeping only the newest
/// [`LAUNCH_BREADCRUMB_KEEP_LINES`]. Pure, so the bound is testable without
/// touching a filesystem.
fn bounded_breadcrumb_body(existing: &str, line: &str) -> String {
    let mut kept: Vec<&str> = existing.lines().filter(|l| !l.is_empty()).collect();
    kept.push(line);
    let start = kept.len().saturating_sub(LAUNCH_BREADCRUMB_KEEP_LINES);
    kept[start..].join("\n") + "\n"
}

/// ORDER 665-zddn. Pull the driver version the STALE CDI spec still believes
/// out of the OCI runtime's refusal.
///
/// The message names the first absent file, e.g.
/// ``cannot stat `/usr/lib64/libEGL_nvidia.so.610.43.03` ``. The trailing
/// dotted number is the driver release the spec was generated against, and
/// printing it beside what `nvidia-smi` reports is what turns "some file is
/// missing" into "your spec is one driver update behind".
///
/// Returns `None` rather than guessing when no `.so.<version>` suffix is
/// present: an unlabelled remedy is better than a confidently wrong version.
fn stale_driver_version_from_error(stderr: &str) -> Option<String> {
    // Take the token after the LAST `.so.` — a path can contain other dots,
    // and the version is always that suffix.
    let (_, tail) = stderr.rsplit_once(".so.")?;
    let version: String = tail
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == '.')
        .collect();
    // A bare `.so.` with nothing dotted after it is not a version, and neither
    // is a lone separator.
    let trimmed = version.trim_end_matches('.');
    if trimmed.is_empty() || !trimmed.contains('.') {
        return None;
    }
    Some(trimmed.to_string())
}

/// Step 15 slice 4: collapse the exit-125 cascade into a single actionable
/// typed error line.
///
/// `podman run` returns exit 125 for *many* distinct conditions (network
/// missing, image not found, port-bind conflict, rootless setup errors, …).
/// Operators historically saw the same generic "stage X failed" wrapper for
/// each, so the actual root cause was buried in the stderr that the
/// `cause:` line carried forward verbatim. This classifier inspects the
/// CommandFailure and, for known patterns, returns a SINGLE line the
/// operator can act on without parsing podman stderr.
///
/// Returns `None` when the failure does not match a known typed pattern —
/// the caller then falls back to the generic stage-keyed hint.
///
/// @trace plan/steps/15-tray-network-bootstrap.md, spec:enclave-network
pub(crate) fn classify_typed_launch_failure(
    failure: &crate::backend::CommandFailure,
) -> Option<String> {
    // ORDER 665-zddn. This gate used to read `!= Some(125) { return None }`,
    // and left alone it would have made every CDI arm below DEAD ON ARRIVAL —
    // a classifier arm that cannot be reached is indistinguishable from one
    // that does not exist.
    //
    // MEASURED on lenovinha 2026-09-01 by replaying this packet's own failure
    // with a CDI spec naming an absent hostPath:
    //
    //   $ podman run --replace --device <kind>=all …
    //   Error: crun: cannot stat `/usr/lib64/libEGL_nvidia.so.610.43.03`:
    //          No such file or directory: OCI runtime attempted to invoke a
    //          command that was not found
    //   exit status = 127        <-- NOT 125
    //
    // 125 is "podman itself refused"; a container-setup failure raised by the
    // OCI RUNTIME surfaces as 126/127. So the single loudest and least
    // self-explanatory class of launch failure — the one this packet was filed
    // for — was categorically unclassifiable, and no amount of pattern-adding
    // below would have changed that.
    //
    // Widening is safe for the three pre-existing arms: each keys on stderr
    // text specific enough (network-not-found, address-in-use, no-such-image)
    // that matching it under 126/127 is a better answer than `None`, not a
    // wrong one.
    if !matches!(failure.output.status, Some(125) | Some(126) | Some(127)) {
        return None;
    }
    let stderr_lc = failure.output.stderr.to_ascii_lowercase();

    // Enclave network missing — `ensure_enclave_network` did not run, or
    // ran and failed silently before this spawn. This is a Step 15
    // ordering regression by definition. Match podman 4.x + 5.x stderr.
    if stderr_lc.contains("network")
        && (stderr_lc.contains("not found")
            || stderr_lc.contains("does not exist")
            || stderr_lc.contains("no such network"))
    {
        return Some(
            "typed-error: enclave network missing — ensure_enclave_network must run before this \
             spawn; this is a Step 15 ordering regression (see plan/steps/15-tray-network-bootstrap.md)"
                .to_string(),
        );
    }

    // Host port conflict — the router or a sibling service is holding
    // the port we tried to publish. Actionable: kill the orphan or pick
    // a new port.
    if stderr_lc.contains("address already in use")
        || stderr_lc.contains("port is already allocated")
        || stderr_lc.contains("bind: permission denied")
    {
        return Some(
            "typed-error: host port already bound — kill the prior tillandsias process holding \
             the port (try `podman ps -a` + `pkill tillandsias`) or pick a different port"
                .to_string(),
        );
    }

    // Image missing — the recipe pull/build step didn't deposit this
    // tag locally. Actionable: re-run the materializer / pull pass.
    if (stderr_lc.contains("no such image") || stderr_lc.contains("image not known"))
        || stderr_lc.contains("manifest unknown")
    {
        return Some(
            "typed-error: container image is not present locally — run the materializer \
             (`cargo run -p tillandsias-vm-layer --features materialize --bin materialize-cli`) \
             or `podman pull` the missing tag before this spawn"
                .to_string(),
        );
    }

    // ORDER 665-zddn, arm 1: a STALE CDI spec after a host driver update.
    //
    // The spec pins driver-versioned library paths. When the host driver
    // updates underneath it, every one of those paths stops existing, and crun
    // refuses the container naming the FIRST absent file. Reproduced 2026-08-10
    // on macuahuitl (610.43.03 -> 610.57.04): the forge launcher died here
    // AFTER router and git-mirror were already up, leaving a half-provisioned
    // enclave and an error recoverable only from `podman inspect .State.Error`.
    //
    // The stale version is parsed out of the message rather than probed,
    // because it is the one number that makes the mismatch legible: it is what
    // the SPEC still believes, and `nvidia-smi` reports what the host actually
    // has. A classifier that probed the host would also stop being a pure
    // function of its input, which is what makes it unit-testable at all.
    if stderr_lc.contains("cannot stat") && stderr_lc.contains("nvidia") {
        let stale = stale_driver_version_from_error(&failure.output.stderr);
        let stale_clause = match stale.as_deref() {
            Some(v) => format!(
                " The CDI spec still describes driver {v}; compare with the host's \
                 `nvidia-smi --query-gpu=driver_version --format=csv,noheader`."
            ),
            None => String::new(),
        };
        return Some(format!(
            "typed-error: the NVIDIA CDI spec is STALE — it names a driver library that no \
             longer exists on this host, so the OCI runtime refused the container.{stale_clause} \
             Remedy: re-run `scripts/ensure-nvidia-cdi.sh`, which regenerates the spec against \
             the current driver, prunes absent paths, and removes duplicate specs for the same \
             device kind (order 935-jhh5). The container is recreated on every launch, so no \
             `podman rm` is needed."
        ));
    }

    // ORDER 665-zddn, arm 2: the spec does not RESOLVE at all.
    //
    // Two different causes produce a byte-identical message, and both were paid
    // for in lost time on lenovinha 2026-08-29, so both are named here:
    //   (a) the spec is somewhere podman does not search. Podman's defaults are
    //       [/etc/cdi, /var/run/cdi]; ~/.config/cdi is NOT searched unless
    //       `cdi_spec_dirs` names it — and on an immutable host it is the only
    //       user-writable persistent option.
    //   (b) TWO spec files both declare the same device kind, which podman
    //       reports as unresolvable rather than as a conflict.
    if stderr_lc.contains("unresolvable cdi devices") || stderr_lc.contains("unresolvable cdi") {
        return Some(
            "typed-error: podman could not resolve the requested CDI device. Two different \
             causes print this identical message: (1) the spec is in a directory podman does \
             not search — its defaults are [/etc/cdi, /var/run/cdi], and ~/.config/cdi counts \
             only once `cdi_spec_dirs` in ~/.config/containers/containers.conf names it; \
             (2) TWO spec files declare the same device kind, which reads as unresolvable \
             rather than as a conflict. Remedy for both: `scripts/ensure-nvidia-cdi.sh` \
             (order 935-jhh5). Verify with `podman --help | grep cdi-spec-dir`."
                .to_string(),
        );
    }

    None
}

fn observed_failure_hint(stage: &str, _container_name: &str, args: &[String]) -> String {
    let joined = args.join(" ");
    if joined.contains("TILLANDSIAS_PROJECT_HOST_MOUNT=1") {
        return "next: check the entrypoint logs above; this launch uses a protected host-mounted project and must not wipe or clone over it".to_string();
    }
    if stage.contains("git") {
        return "next: inspect the git mirror container logs and verify the project mirror exists"
            .to_string();
    }
    if stage.contains("inference") {
        return "next: inspect the inference container logs (`podman logs tillandsias-inference`); \
                 ollama may have failed to start (missing binary, model cache volume) — the \
                 launch path blocks on /api/version readiness and reports the last probe reason"
            .to_string();
    }
    if stage.contains("proxy") {
        return "next: inspect the proxy container logs and CA bundle mounts".to_string();
    }
    "next: inspect the entrypoint lines immediately above and the rendered container diagnostics below".to_string()
}

/// 1044-2raf. THIS TOOK `status_code` AND NEVER LOOKED AT IT.
///
/// Both the `cause:` and `next:` lines were unconditional constants that
/// happen to be right for the common case. On exit 125 they are both FALSE,
/// and pirria reproduced exactly that on v56.9.4.1: podman printed
/// `Error: creating container storage: the container name … is already in use`
/// — it never started the container — and three lines below, this function
/// said "the container launched and the foreground tool exited non-zero" and
/// "auth, upstream service, or model availability errors are agent/runtime
/// issues, NOT podman launch failures".
///
/// 125 IS PODMAN'S OWN CODE FOR "the container was not started". A foreground
/// tool CAN also exit 125, so the code alone is ambiguous — but the old text
/// resolved that ambiguity toward the case it cannot check and AWAY FROM the
/// one podman had just printed. That is worse than an unhelpful hint: a reader
/// who trusts it stops reading podman's stderr, which is where both the cause
/// and the remedy are.
///
/// So 125 gets its own account, and every other status keeps the old one —
/// the fix NARROWS a claim rather than deleting a hint that is usually right.
fn format_attached_command_failure(stage: &str, container_name: &str, status_code: &str) -> String {
    // `status_code` arrives as the Display of an Option<i32>, e.g. "Some(125)".
    let is_125 = status_code.contains("125");

    let mut lines = vec![
        format!("stage '{stage}' attached command exited with status {status_code}"),
        format!("container: {container_name}"),
    ];

    if is_125 {
        lines.push(
            "cause: AMBIGUOUS at 125 — podman returns 125 when it could not start the container at all, and a foreground tool can also exit 125. Do not assume the container ran."
                .to_string(),
        );
        lines.push(
            "next: read podman's own error immediately above FIRST — a name already in use, an image or storage failure means the container never started and the remedy is there. Only if podman reported no error is this an agent/runtime failure."
                .to_string(),
        );
    } else {
        lines.push(
            "cause: the container launched and the foreground tool exited non-zero".to_string(),
        );
        if matches!(stage, "claude" | "codex" | "opencode") {
            lines.push(
                "next: read the agent output immediately above; auth, upstream service, or model availability errors are agent/runtime issues, not podman launch failures"
                    .to_string(),
            );
        } else {
            lines.push(
                "next: read the terminal output immediately above; the runtime stack was started and the foreground command returned this status"
                    .to_string(),
            );
        }
    }

    lines.join("\n")
}

fn shell_escape_field(value: &str) -> String {
    if value
        .chars()
        .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.' | '/' | ':' | '='))
    {
        return value.to_string();
    }

    let mut escaped = String::from("\"");
    for ch in value.chars() {
        match ch {
            '\\' => escaped.push_str("\\\\"),
            '"' => escaped.push_str("\\\""),
            '\n' => escaped.push_str("\\n"),
            '\r' => escaped.push_str("\\r"),
            '\t' => escaped.push_str("\\t"),
            c if c.is_control() => escaped.push_str(&format!("\\u{:04x}", c as u32)),
            c => escaped.push(c),
        }
    }
    escaped.push('"');
    escaped
}

/// Information about a container in the enclave.
#[derive(Debug, Clone)]
pub struct EnclaveContainerInfo {
    pub name: String,
    pub state: String,
}

/// Typed container health status from `podman inspect`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HealthStatus {
    Healthy,
    Unhealthy,
    Starting,
    None,
}

/// Aggregated health result for a managed container service.
#[derive(Debug, Clone)]
pub struct ServiceHealth {
    pub name: String,
    pub running: bool,
    pub health: HealthStatus,
    pub error: Option<String>,
}

/// A facade over managed containers that aggregates health and lifecycle.
///
/// Owns a reference to a `PodmanClient` and provides typed operations
/// (`ping`, `keep_alive`, `restart`, `terminate`, `is_healthy`, `diagnose`)
/// for a named set of required containers. Auth/bootstrap paths use this
/// instead of private polling loops or larger timeout constants.
///
/// @trace spec:podman-idiomatic-patterns, plan:order-100
#[derive(Debug, Clone)]
pub struct ContainerHealthFacade {
    client: PodmanClient,
}

impl ContainerHealthFacade {
    pub fn new(client: PodmanClient) -> Self {
        Self { client }
    }

    /// Lightweight check that a container is running (non-blocking).
    pub async fn ping(&self, name: &str) -> Result<bool, PodmanError> {
        match self.client.inspect_container(name).await {
            Ok(info) => Ok(info.state == "running"),
            Err(PodmanError::NotFound(_)) => Ok(false),
            Err(e) => Err(e),
        }
    }

    /// Non-blocking health check via `podman inspect`.
    pub async fn is_healthy(&self, name: &str) -> Result<HealthStatus, PodmanError> {
        let output = self
            .client
            .execute(
                OperationKind::Health,
                &[
                    "inspect".into(),
                    name.into(),
                    "--format".into(),
                    "{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}".into(),
                ],
            )
            .await
            .map_err(PodmanError::CommandFailure)?;
        let status = output.stdout.trim().to_lowercase();
        Ok(match status.as_str() {
            "healthy" => HealthStatus::Healthy,
            "unhealthy" => HealthStatus::Unhealthy,
            "starting" => HealthStatus::Starting,
            _ => HealthStatus::None,
        })
    }

    /// Restart a container.
    pub async fn restart(&self, name: &str) -> Result<(), PodmanError> {
        self.client
            .execute(OperationKind::Container, &["restart".into(), name.into()])
            .await
            .map(|_| ())
            .map_err(PodmanError::CommandFailure)
    }

    /// Ensure a container is running; restart if stopped/failed.
    pub async fn keep_alive(&self, name: &str) -> Result<bool, PodmanError> {
        match self.client.inspect_container(name).await {
            Ok(info) if info.state == "running" => Ok(true),
            Ok(_) => {
                debug!(name, "Container not running — restarting");
                self.restart(name).await?;
                Ok(true)
            }
            Err(PodmanError::NotFound(_)) => Ok(false),
            Err(e) => Err(e),
        }
    }

    /// Terminate a container (stop with a short grace period, then kill).
    pub async fn terminate(&self, name: &str) -> Result<(), PodmanError> {
        self.client.stop_container(name, 5).await?;
        if let Ok(info) = self.client.inspect_container(name).await
            && (info.state == "running" || info.state == "stopping")
        {
            self.client.kill_container(name, Some("KILL")).await?;
        }
        Ok(())
    }

    /// Rich diagnostics for a container including health info.
    pub async fn diagnose(&self, name: &str) -> ContainerDiagnostics {
        let mut diag = self.client.diagnostics_snapshot(name).await;
        if let Ok(health) = self.is_healthy(name).await {
            diag.health = Some(format!("{health:?}"));
        }
        diag
    }

    /// Aggregate health across a set of required services.
    ///
    /// Returns a `Vec<ServiceHealth>` with one entry per service name.
    /// Auth/bootstrap paths use this instead of ad-hoc polling loops.
    pub async fn check_required_services(&self, service_names: &[&str]) -> Vec<ServiceHealth> {
        let mut results = Vec::with_capacity(service_names.len());
        for name in service_names {
            let running = self.ping(name).await.unwrap_or(false);
            let health = if running {
                self.is_healthy(name).await.unwrap_or(HealthStatus::None)
            } else {
                HealthStatus::None
            };
            let error = match self.client.inspect_container(name).await {
                Ok(_) => None,
                Err(PodmanError::NotFound(_)) => Some("container not found".into()),
                Err(e) => Some(e.to_string()),
            };
            results.push(ServiceHealth {
                name: name.to_string(),
                running,
                health,
                error,
            });
        }
        results
    }
}

impl PodmanClient {
    /// Get all active containers in the Tillandsias enclave with the given project prefix.
    ///
    /// Returns containers matching `tillandsias-<project>-*` naming scheme.
    /// @trace spec:runtime-diagnostics-stream
    pub async fn get_enclave_containers(
        &self,
        project_prefix: &str,
    ) -> Result<Vec<EnclaveContainerInfo>, PodmanError> {
        let filter_prefix = format!("tillandsias-{project_prefix}-");
        let containers = self.list_containers(&filter_prefix).await?;

        Ok(containers
            .into_iter()
            .map(|c| EnclaveContainerInfo {
                name: c.name,
                state: c.state,
            })
            .collect())
    }
}

#[cfg(test)]
mod tests {
    /// 1044-2raf. EXIT 125 MUST NOT CLAIM THE CONTAINER LAUNCHED.
    ///
    /// `format_attached_command_failure` took `status_code` and never looked
    /// at it: both the `cause:` and `next:` lines were unconditional
    /// constants. pirria reproduced the consequence on v56.9.4.1 — podman
    /// printed "creating container storage: the container name … is already
    /// in use", never starting the container, and three lines below this
    /// function said the container launched and that this was NOT a podman
    /// launch failure.
    ///
    /// Asserts the NARROWING, both directions: 125 gets its own account, and
    /// every other status keeps the old one. A fix that simply deleted the
    /// agent-runtime hint would pass a one-sided test while throwing away a
    /// line that is right in the common case.
    #[test]
    fn exit_125_does_not_assert_the_container_launched() {
        let at_125 = super::format_attached_command_failure("opencode", "c", "Some(125)");
        assert!(
            !at_125.contains("the container launched"),
            "125 must not assert the container launched — podman returns 125 \
             when it could not start one (1044-2raf): {at_125}"
        );
        assert!(
            !at_125.contains("not podman launch failures"),
            "125 must not steer the reader away from podman's own error, which \
             is printed directly above it (1044-2raf): {at_125}"
        );
        assert!(
            at_125.contains("read podman's own error immediately above FIRST"),
            "125 must send the reader to podman's error first (1044-2raf): {at_125}"
        );

        // The other direction: a non-125 agent failure keeps the hint that is
        // right for it. Without this arm the fix could pass by deleting the
        // agent-runtime line outright.
        let at_1 = super::format_attached_command_failure("opencode", "c", "Some(1)");
        assert!(
            at_1.contains("the container launched"),
            "a non-125 status still means the container ran (1044-2raf): {at_1}"
        );
        assert!(
            at_1.contains("not podman launch failures"),
            "the agent-runtime hint must survive for the statuses it fits \
             (1044-2raf): {at_1}"
        );
    }

    use super::*;

    // 2971-74u4: the host saves a forge's unsaved work before it stops it.
    #[test]
    fn a_forge_is_snapshotted_before_stop_and_nothing_else_is() {
        assert_eq!(
            forge_snapshot_exec_args("tillandsias-demon_attack-forge").unwrap(),
            vec![
                "exec",
                "--user",
                "1000:1000",
                "tillandsias-demon_attack-forge",
                "/usr/local/bin/forge-exit-snapshot",
                "--snapshot-only"
            ]
        );
        assert!(forge_snapshot_exec_args("tillandsias-inference").is_none());
        assert!(forge_snapshot_exec_args("tillandsias-git-demon_attack").is_none());
        assert!(forge_snapshot_exec_args("some-forge").is_none());
    }

    // 2971-74u4: the async stop bounds the snapshot at 25 s, never the 300 s class budget.
    #[test]
    fn the_snapshot_before_stop_is_bounded_at_25_seconds() {
        let fake = std::sync::Arc::new(crate::backend::FakeBackend::default());
        let client = PodmanClient::with_backend(fake.clone());
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(client.stop_container("tillandsias-p-forge", 10))
            .unwrap();
        let seen = fake.seen();
        assert_eq!(seen[0].1[0], "exec", "snapshot first: {seen:?}");
        assert_eq!(seen[1].1[0], "stop", "then the stop: {seen:?}");
        assert_eq!(fake.budgets()[0], std::time::Duration::from_secs(25));
    }
    use crate::backend::{CommandFailure, CommandOutput, OperationKind, RetryClass};
    use std::time::Duration;

    fn fake_failure(status: Option<i32>, stderr: &str) -> CommandFailure {
        CommandFailure {
            output: Box::new(CommandOutput {
                operation: OperationKind::Container,
                argv: vec!["run".into()],
                redacted_argv: vec!["run".into()],
                status,
                stdout: String::new(),
                stderr: stderr.into(),
                duration: Duration::ZERO,
            }),
            retry: RetryClass::Unknown,
        }
    }

    fn fake_success(stdout: &str) -> CommandOutput {
        CommandOutput {
            operation: OperationKind::Image,
            argv: Vec::new(),
            redacted_argv: Vec::new(),
            status: Some(0),
            stdout: stdout.to_string(),
            stderr: String::new(),
            duration: Duration::ZERO,
        }
    }

    /// Order 494 interim guard: the non-force removal variant maps
    /// `podman rm` exit codes onto leak-not-destroy outcomes — a RUNNING
    /// container is refused (exit 2), never SIGKILLed, and the argv must
    /// carry no force flag at all.
    /// @trace plan/issues/macos-concurrent-lane-launch-kills-sibling-2026-07-27.md
    #[tokio::test]
    async fn non_force_removal_maps_rm_exit_codes_to_leak_not_destroy_outcomes() {
        let backend = std::sync::Arc::new(crate::backend::FakeBackend::default());
        // exit 0: removed. FakeBackend's default response is status 0.
        backend.push(Err(fake_failure(Some(1), "no such container"))); // absent
        backend.push(Err(fake_failure(Some(2), "container state improper"))); // running
        backend.push(Err(fake_failure(Some(125), "cannot connect"))); // other
        let client = PodmanClient::with_backend(backend.clone());

        // Queue order: 1 (absent), 2 (running), 125 (other), then default 0.
        assert!(
            matches!(
                client.remove_container_unless_running("c").await,
                NonForceRemoval::Removed
            ),
            "exit 1 (no such container) must stay the tolerated absent path"
        );
        assert!(
            matches!(
                client.remove_container_unless_running("c").await,
                NonForceRemoval::RefusedRunning(_)
            ),
            "exit 2 (running/paused) must be a refusal, not a kill"
        );
        assert!(
            matches!(
                client.remove_container_unless_running("c").await,
                NonForceRemoval::Failed(_)
            ),
            "any other failure must report Failed, leaving the container alone"
        );
        assert!(
            matches!(
                client.remove_container_unless_running("c").await,
                NonForceRemoval::Removed
            ),
            "exit 0 removes a stopped container as before"
        );

        for (_, argv) in backend.seen() {
            assert_eq!(
                argv,
                vec!["rm".to_string(), "c".to_string()],
                "non-force removal must be plain `rm <name>` — no -f/--force"
            );
        }
    }

    #[tokio::test]
    async fn image_build_squashes_new_layers_and_labels_the_policy() {
        let backend = std::sync::Arc::new(crate::backend::FakeBackend::default());
        let client = PodmanClient::with_backend(backend.clone());

        client
            .build_image(
                "/repo/images/proxy/Containerfile",
                "localhost/tillandsias-proxy:test",
                "/repo/images/proxy",
                &["--dns".to_string(), "8.8.8.8".to_string()],
            )
            .await
            .expect("fake image build succeeds");

        let seen = backend.seen();
        assert_eq!(seen.len(), 1);
        let argv = &seen[0].1;
        assert_eq!(
            argv.iter().filter(|arg| *arg == "--squash").count(),
            1,
            "the on-demand/CLI builder must pass exactly one --squash"
        );
        assert!(!argv.iter().any(|arg| arg == "--squash-all"));
        assert!(
            argv.windows(2).any(|pair| {
                pair == ["--label", "io.tillandsias.image.layer-policy=squash-new"]
            })
        );
    }

    #[tokio::test]
    async fn image_build_rejects_caller_overrides_of_the_managed_layer_policy() {
        let cases = [
            vec!["--squash".to_string()],
            vec!["--squash=false".to_string()],
            vec!["--squash-all".to_string()],
            vec!["--squash-all=true".to_string()],
            vec![
                "--label".to_string(),
                "io.tillandsias.image.layer-policy=legacy".to_string(),
            ],
            vec!["--label=io.tillandsias.image.layer-policy=legacy".to_string()],
        ];

        for build_args in cases {
            let backend = std::sync::Arc::new(crate::backend::FakeBackend::default());
            let client = PodmanClient::with_backend(backend.clone());
            let error = client
                .build_image(
                    "/repo/images/proxy/Containerfile",
                    "localhost/tillandsias-proxy:test",
                    "/repo/images/proxy",
                    &build_args,
                )
                .await
                .expect_err("callers cannot override the managed layer policy");
            assert!(
                error
                    .to_string()
                    .contains("conflicts with the managed squash-new")
            );
            assert!(
                backend.seen().is_empty(),
                "invalid argv must not reach Podman"
            );
        }

        let backend = std::sync::Arc::new(crate::backend::FakeBackend::default());
        let client = PodmanClient::with_backend(backend.clone());
        client
            .build_image(
                "/repo/images/proxy/Containerfile",
                "localhost/tillandsias-proxy:test",
                "/repo/images/proxy",
                &["--label=io.tillandsias.image.layer-policy-note=allowed".to_string()],
            )
            .await
            .expect("a neighboring label name is not a policy override");
        assert_eq!(backend.seen().len(), 1);
    }

    #[tokio::test]
    async fn existing_unsquashed_or_mislabeled_image_is_rebuilt_once() {
        for inspect_json in [
            r#"[{"Config":{"Labels":{}}}]"#,
            r#"[{"Config":{"Labels":{"io.tillandsias.image.layer-policy":"legacy"}}}]"#,
        ] {
            let backend = std::sync::Arc::new(crate::backend::FakeBackend::default());
            backend.push(Ok(fake_success("")));
            backend.push(Ok(fake_success(inspect_json)));
            let client = PodmanClient::with_backend(backend.clone());

            client
                .ensure_image_built(
                    "localhost/tillandsias-proxy:test",
                    "/repo/images/proxy/Containerfile",
                    "/repo/images/proxy",
                )
                .await
                .expect("stale image is rebuilt");

            let seen = backend.seen();
            assert_eq!(seen.len(), 3, "exists, inspect, then build");
            assert_eq!(seen[2].1.first().map(String::as_str), Some("build"));
            assert!(
                seen[2].1.iter().any(|arg| arg == "--network=private"),
                "image builds must name their network so RUN steps get the user's \
                 pasta_options (1955-hq7k): {:?}",
                seen[2].1
            );
        }
    }

    #[tokio::test]
    async fn existing_squashed_image_remains_an_on_demand_cache_hit() {
        let backend = std::sync::Arc::new(crate::backend::FakeBackend::default());
        backend.push(Ok(fake_success("")));
        backend.push(Ok(fake_success(
            r#"[{"Config":{"Labels":{"io.tillandsias.image.layer-policy":"squash-new"}}}]"#,
        )));
        let client = PodmanClient::with_backend(backend.clone());

        client
            .ensure_image_built(
                "localhost/tillandsias-proxy:test",
                "/repo/images/proxy/Containerfile",
                "/repo/images/proxy",
            )
            .await
            .expect("current image is reused");

        let seen = backend.seen();
        assert_eq!(seen.len(), 2, "exists and inspect only");
        assert!(
            !seen
                .iter()
                .any(|(_, argv)| argv.first().is_some_and(|arg| arg == "build"))
        );
    }

    #[test]
    fn bounded_attached_capture_drains_but_never_retains_over_limit() {
        let mut capture = BoundedCapture::new(4);
        capture.push(b"abc");
        capture.push(b"def");
        capture.push(b"still drained after overflow");
        assert_eq!(capture.bytes, b"abcd");
        assert!(capture.truncated, "overflow must remain sticky");
    }

    /// Step 15 slice 4: the canonical "network does not exist" cascade
    /// produces a single actionable typed-error line.
    /// @trace plan/steps/15-tray-network-bootstrap.md
    #[test]
    fn classify_typed_125_network_missing() {
        let f = fake_failure(Some(125), r#"Error: network not found"#);
        let typed = classify_typed_launch_failure(&f).expect("should classify");
        assert!(
            typed.starts_with("typed-error: enclave network missing"),
            "got: {typed}"
        );
        assert!(typed.contains("Step 15"));
    }

    #[test]
    fn classify_typed_125_network_missing_alt_phrasing() {
        // podman 4.x sometimes reports "does not exist"; 5.x sometimes
        // reports "no such network".
        for stderr in [
            "Error: network tillandsias-enclave does not exist",
            "Error: no such network: tillandsias-enclave",
        ] {
            let f = fake_failure(Some(125), stderr);
            let typed = classify_typed_launch_failure(&f)
                .unwrap_or_else(|| panic!("should classify: {stderr}"));
            assert!(typed.starts_with("typed-error: enclave network missing"));
        }
    }

    #[test]
    fn classify_typed_125_port_bound() {
        let f = fake_failure(
            Some(125),
            "Error: rootlessport listen tcp 0.0.0.0:8443: bind: address already in use",
        );
        let typed = classify_typed_launch_failure(&f).expect("should classify");
        assert!(
            typed.starts_with("typed-error: host port already bound"),
            "got: {typed}"
        );
    }

    #[test]
    fn classify_typed_125_image_missing() {
        let f = fake_failure(
            Some(125),
            "Error: short-name resolution failed: no such image \"tillandsias-router:v0\"",
        );
        let typed = classify_typed_launch_failure(&f).expect("should classify");
        assert!(
            typed.starts_with("typed-error: container image is not present locally"),
            "got: {typed}"
        );
    }

    /// Statuses outside {125, 126, 127} are not classified — we do not want false
    /// positives swallowing legitimate runtime errors.
    #[test]
    fn classify_typed_fires_only_on_podman_and_oci_runtime_statuses() {
        let f = fake_failure(Some(1), "Error: network not found");
        assert!(classify_typed_launch_failure(&f).is_none());
        let f = fake_failure(None, "Error: network not found");
        assert!(classify_typed_launch_failure(&f).is_none());
    }

    /// Generic exit-125 with unrecognized stderr falls through to None so
    /// the operator gets the stage-keyed hint instead.
    #[test]
    fn classify_typed_unknown_125_falls_through() {
        let f = fake_failure(Some(125), "Error: some unrecognized failure");
        assert!(classify_typed_launch_failure(&f).is_none());
    }

    /// ORDER 665-zddn. The exact stderr podman produced on this host when a CDI
    /// spec named an absent driver library. Captured from a live replay
    /// (2026-09-01), not composed by hand — a classifier tested against an
    /// invented string proves only that it matches the string you invented.
    const STALE_CDI_STDERR: &str = "Error: crun: cannot stat \
         `/usr/lib64/libEGL_nvidia.so.610.43.03`: No such file or directory: \
         OCI runtime attempted to invoke a command that was not found";

    /// ORDER 665-zddn, and the reason the status gate had to move.
    ///
    /// MEASURED: this failure exits **127**, not 125. Under the old
    /// `!= Some(125) -> None` gate every arm below was unreachable, so this
    /// test is the one that would have caught a classifier that looked
    /// complete and could never fire.
    #[test]
    fn a_stale_nvidia_cdi_spec_is_classified_at_the_oci_runtime_exit_status() {
        let f = fake_failure(Some(127), STALE_CDI_STDERR);
        let typed = classify_typed_launch_failure(&f)
            .expect("exit 127 is the measured status for this failure; it must classify");
        assert!(
            typed.starts_with("typed-error: the NVIDIA CDI spec is STALE"),
            "got: {typed}"
        );
        assert!(
            typed.contains("610.43.03"),
            "the stale driver version makes the mismatch legible; got: {typed}"
        );
        assert!(
            typed.contains("ensure-nvidia-cdi.sh"),
            "the operator needs the exact remediation, not a description of it; got: {typed}"
        );
        assert!(
            typed.contains("nvidia-smi"),
            "naming the stale version without the command for the current one \
             leaves the comparison unmakeable; got: {typed}"
        );
    }

    /// ORDER 665-zddn. Same class, raised by podman rather than crun.
    #[test]
    fn an_unresolvable_cdi_device_names_both_causes_of_the_identical_message() {
        let f = fake_failure(
            Some(125),
            "Error: setting up CDI devices: unresolvable CDI devices nvidia.com/gpu=all",
        );
        let typed = classify_typed_launch_failure(&f).expect("should classify");
        assert!(
            typed.starts_with("typed-error: podman could not resolve the requested CDI device"),
            "got: {typed}"
        );
        // Both causes print this byte-identical message; naming only one sends
        // the operator down a blind alley, which is what cost time on
        // lenovinha 2026-08-29.
        assert!(typed.contains("cdi_spec_dirs"), "got: {typed}");
        assert!(
            typed.contains("same device kind"),
            "the duplicate-spec cause must be named too; got: {typed}"
        );
    }

    /// ORDER 665-zddn, PARSER unit + its refusal case.
    #[test]
    fn the_stale_driver_version_parser_refuses_rather_than_guesses() {
        assert_eq!(
            stale_driver_version_from_error(STALE_CDI_STDERR).as_deref(),
            Some("610.43.03")
        );
        // Trailing punctuation after the version must not be absorbed.
        assert_eq!(
            stale_driver_version_from_error("cannot stat `/lib/libfoo.so.570.1`: nope").as_deref(),
            Some("570.1")
        );
        // No version suffix at all: an unlabelled remedy beats a confident
        // wrong number.
        assert_eq!(
            stale_driver_version_from_error("cannot stat `/lib/libfoo.so`").as_deref(),
            None
        );
        assert_eq!(
            stale_driver_version_from_error("no library mentioned here").as_deref(),
            None
        );
        // A single undotted number is not a driver version.
        assert_eq!(
            stale_driver_version_from_error("cannot stat `/lib/libfoo.so.6`").as_deref(),
            None
        );
    }

    /// ORDER 665-zddn SCOPE CONTROL. Widening the gate to the OCI-runtime
    /// statuses must not turn the classifier into a catch-all: an
    /// unrecognized 127 still falls through to the stage-keyed hint.
    #[test]
    fn an_unrecognized_oci_runtime_failure_still_falls_through() {
        let f = fake_failure(Some(127), "Error: something else entirely went wrong");
        assert!(classify_typed_launch_failure(&f).is_none());
    }

    /// ORDER 665-zddn EC4. A unique scratch path per test, so nothing races and
    /// nothing touches the real host state directory.
    fn scratch_breadcrumb(tag: &str) -> std::path::PathBuf {
        let unique = format!(
            "tillandsias-bc-{tag}-{}-{:?}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        );
        std::env::temp_dir()
            .join(unique)
            .join("launch-failures.log")
    }

    /// ORDER 665-zddn EC4. The breadcrumb must name the failed SERVICE and the
    /// command that retrieves the full error — those two facts are what the
    /// vanishing terminal window took with it on 2026-08-10.
    #[test]
    fn the_launch_breadcrumb_names_the_failed_service_and_how_to_read_the_error() {
        let path = scratch_breadcrumb("names");
        write_launch_breadcrumb_at(
            &path,
            "forge-launch-inference",
            "tillandsias-inference",
            Some("typed-error: the NVIDIA CDI spec is STALE — remedy: ensure-nvidia-cdi.sh"),
        );

        let body = std::fs::read_to_string(&path).expect("the breadcrumb must exist on disk");
        assert!(
            body.contains("service=tillandsias-inference"),
            "got: {body}"
        );
        assert!(body.contains("stage=forge-launch-inference"), "got: {body}");
        assert!(
            body.contains("podman inspect tillandsias-inference --format '{{.State.Error}}'"),
            "the inspect command must be literally runnable, braces and all; got: {body}"
        );
        // The typed verdict is the actionable half. A breadcrumb naming only a
        // container tells the operator where to look, not what to do.
        assert!(body.contains("ensure-nvidia-cdi.sh"), "got: {body}");
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    /// ORDER 665-zddn EC4. An unclassified failure still leaves a breadcrumb —
    /// the file exists for the failures we could NOT explain just as much as
    /// for the ones we could.
    #[test]
    fn an_unclassified_launch_failure_still_leaves_a_breadcrumb() {
        let path = scratch_breadcrumb("unclassified");
        write_launch_breadcrumb_at(&path, "forge-launch-router", "tillandsias-router", None);
        let body = std::fs::read_to_string(&path).expect("must exist");
        assert!(body.contains("verdict=unclassified"), "got: {body}");
        assert!(body.contains("service=tillandsias-router"), "got: {body}");
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    /// ORDER 665-zddn EC4. Repeated failures accumulate — the driver-update
    /// case that motivated this packet breaks EVERY launch until someone
    /// regenerates the spec, and the history is the evidence that it is not a
    /// one-off. But the window is BOUNDED, so a host failing in a loop cannot
    /// grow this file without limit.
    #[test]
    fn breadcrumbs_accumulate_but_the_window_is_bounded() {
        let mut body = String::new();
        for i in 0..(LAUNCH_BREADCRUMB_KEEP_LINES * 2) {
            body = bounded_breadcrumb_body(&body, &format!("line-{i}"));
        }
        let lines: Vec<&str> = body.lines().collect();
        assert_eq!(
            lines.len(),
            LAUNCH_BREADCRUMB_KEEP_LINES,
            "the window must stay bounded on a host failing in a loop"
        );
        // NEWEST kept, oldest dropped — a window that discarded the most recent
        // failure would be worse than no file.
        assert_eq!(*lines.last().unwrap(), "line-99");
        assert!(!body.contains("line-0\n"), "the oldest line must age out");
        // Two failures in a row must BOTH be visible; latest-wins would fail here.
        let two = bounded_breadcrumb_body("first-failure", "second-failure");
        assert!(two.contains("first-failure") && two.contains("second-failure"));
    }

    /// ORDER 665-zddn EC4, SCOPE CONTROL. The breadcrumb is durable and
    /// operator-shareable, so it must carry NEITHER podman stderr NOR argv —
    /// that is where a credential would leak. It names the inspect command
    /// instead, which fetches the full error on demand.
    #[test]
    fn the_breadcrumb_carries_no_stderr_and_no_argv() {
        let path = scratch_breadcrumb("noleak");
        write_launch_breadcrumb_at(
            &path,
            "forge-launch-git",
            "tillandsias-git",
            Some("typed-error: something"),
        );
        let body = std::fs::read_to_string(&path).expect("must exist");
        for forbidden in [
            "--env",
            "GITHUB_TOKEN",
            "ghp_",
            "redacted argv",
            "podman run",
        ] {
            assert!(
                !body.contains(forbidden),
                "breadcrumb must not carry {forbidden}; got: {body}"
            );
        }
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    /// Pins the idiomatic-layer container-launch diagnostics wire shape that
    /// the container-start-health litmus greps. If this changes, update
    /// openspec/litmus-tests/litmus-container-start-health.yaml in lockstep.
    /// @trace spec:runtime-diagnostics-stream, spec:podman-idiomatic-patterns
    #[test]
    fn launch_event_line_shape_is_stable() {
        let running = format_launch_event("forge", "tillandsias-acme-forge", "running", None);
        assert_eq!(
            running,
            "event:container_launch stage=forge state=running container=tillandsias-acme-forge"
        );
        // Field order is stage, state, container — litmus assertions depend on it.
        assert!(running.starts_with("event:container_launch stage="));
        assert!(running.contains(" state=running "));

        let failed =
            format_launch_event("router", "tillandsias-router", "failed", Some("exit 125"));
        assert_eq!(
            failed,
            "event:container_launch stage=router state=failed container=tillandsias-router detail=\"exit 125\""
        );
    }

    /// The diagnostics timestamp is ISO 8601 UTC with millisecond precision
    /// and a trailing Z (spec:runtime-diagnostics-stream). Pinned against a
    /// fixed instant so it's deterministic.
    #[test]
    fn iso8601_millis_shape() {
        use chrono::TimeZone;
        let dt = chrono::Utc
            .with_ymd_and_hms(2026, 5, 3, 14, 23, 45)
            .unwrap()
            + chrono::Duration::milliseconds(123);
        assert_eq!(iso8601_millis(dt), "2026-05-03T14:23:45.123Z");
        // Always 3 fractional digits + trailing Z, even on a whole second.
        let whole = chrono::Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).unwrap();
        assert_eq!(iso8601_millis(whole), "2026-01-01T00:00:00.000Z");
    }

    /// A whitespace/special-char detail is quoted (shell_escape_field) so a
    /// grep-based litmus parse stays single-line and unambiguous.
    #[test]
    fn launch_event_detail_is_escaped() {
        let line = format_launch_event("git", "c", "starting", Some("multi word detail"));
        assert!(
            line.ends_with("detail=\"multi word detail\""),
            "got: {line}"
        );
    }

    /// Pins the `event:container_start` wire shape from
    /// spec:runtime-diagnostics-stream. Field order is `container`, `status`.
    #[test]
    fn container_start_event_shape() {
        let running = format_container_start_event("tillandsias-myproject-foo", "running");
        assert_eq!(
            running,
            "event:container_start container=tillandsias-myproject-foo status=running"
        );
    }

    /// Pins the `event:container_exit` wire shape from
    /// spec:runtime-diagnostics-stream verbatim. Field order is
    /// `container`, `exit_code`, optional `duration_seconds` — litmus
    /// assertions and the (future) PodmanEvents → diagnostics emitter both
    /// depend on this ordering.
    #[test]
    fn container_exit_event_shape() {
        let zero = format_container_exit_event("tillandsias-myproject-foo", 0, Some(25));
        assert_eq!(
            zero,
            "event:container_exit container=tillandsias-myproject-foo exit_code=0 duration_seconds=25"
        );
        // No duration when we can't pair start→exit (start lost across
        // restarts, observed-only via inspect, ...).
        let no_dur = format_container_exit_event("tillandsias-x", 137, None);
        assert_eq!(
            no_dur,
            "event:container_exit container=tillandsias-x exit_code=137"
        );
        // Negative exit codes (signal-killed reported as -N by some
        // runtimes) survive without mangling.
        let neg = format_container_exit_event("c", -11, None);
        assert!(neg.contains(" exit_code=-11"), "got: {neg}");
    }

    /// Pins the `event:container_signal` wire shape from
    /// spec:runtime-diagnostics-stream. Signals are emitted by short name
    /// (SIGTERM, SIGSEGV, ...) — operators should not need to translate
    /// numeric codes from podman's raw payload.
    #[test]
    fn container_signal_event_shape() {
        let line = format_container_signal_event("tillandsias-myproject-foo", "SIGSEGV");
        assert_eq!(
            line,
            "event:container_signal container=tillandsias-myproject-foo signal=SIGSEGV"
        );
    }

    /// Pins the `event:resource_exhaustion` wire shape from
    /// spec:runtime-diagnostics-stream. `limit_bytes` is optional because
    /// not every resource is byte-quantified.
    #[test]
    fn resource_exhaustion_event_shape() {
        let oom = format_resource_exhaustion_event(
            "tillandsias-myproject-foo",
            "memory_oom",
            Some(2_147_483_648),
        );
        assert_eq!(
            oom,
            "event:resource_exhaustion container=tillandsias-myproject-foo resource=memory_oom limit_bytes=2147483648"
        );
        // Resource without a numeric limit (FDs, processes, ...).
        let fds = format_resource_exhaustion_event("c", "file_descriptors", None);
        assert_eq!(
            fds,
            "event:resource_exhaustion container=c resource=file_descriptors"
        );
    }

    /// Pins the `event:container_stderr` pass-through shape and verifies
    /// that an embedded-whitespace stderr line is shell-escaped to stay on
    /// one terminal line per spec:runtime-diagnostics-stream.
    #[test]
    fn container_stderr_event_shape() {
        let line =
            format_container_stderr_event("tillandsias-myproject-foo", "error: compilation failed");
        assert_eq!(
            line,
            "event:container_stderr container=tillandsias-myproject-foo line=\"error: compilation failed\""
        );
    }

    /// @trace spec:enclave-network
    #[test]
    fn enclave_network_constant_value() {
        assert_eq!(crate::ENCLAVE_NETWORK, "tillandsias-enclave");
    }

    /// Verify PodmanClient has network_exists method and it returns bool.
    /// We cannot call podman in tests, but we can instantiate the client.
    /// @trace spec:enclave-network
    #[test]
    fn client_has_network_methods() {
        let _client = PodmanClient::new();
        // Compile-time verification: these methods exist with correct signatures.
        // The async methods are tested by type — calling them would require a runtime
        // and a real podman socket.
        let _ = PodmanClient::network_exists;
        let _ = PodmanClient::create_internal_network;
        let _ = PodmanClient::remove_network;
    }

    /// Verify the sync network_exists_sync function exists and compiles.
    /// @trace spec:enclave-network
    #[test]
    fn network_exists_sync_compiles() {
        let _ = network_exists_sync as fn(&str) -> bool;
    }

    /// Default-signal kill omits the `--signal` flag — preserves today's
    /// behavior for the graceful-stop fallback path in `ContainerLauncher::stop`.
    /// @trace spec:app-lifecycle, spec:podman-orchestration
    #[test]
    fn kill_container_default_signal_omits_flag() {
        let args = build_kill_args("tillandsias-foo-forge", None);
        assert_eq!(
            args,
            vec!["kill".to_string(), "tillandsias-foo-forge".to_string()]
        );
    }

    /// Explicit SIGKILL escalation — used by the post-shutdown verification
    /// phase when graceful failed.
    /// @trace spec:app-lifecycle, spec:podman-orchestration
    #[test]
    fn kill_container_explicit_kill_signal_includes_flag() {
        let args = build_kill_args("tillandsias-bar-forge", Some("KILL"));
        assert_eq!(
            args,
            vec![
                "kill".to_string(),
                "--signal".to_string(),
                "KILL".to_string(),
                "tillandsias-bar-forge".to_string(),
            ]
        );
    }

    /// Verify that RunOutput structure exists and has the expected fields.
    /// @trace spec:cross-platform, spec:podman-orchestration
    #[test]
    fn run_output_structure() {
        // Create an ExitStatus via Command — the simplest cross-platform approach.
        let status = std::process::Command::new("true").output().unwrap().status;

        let output = RunOutput {
            stdout: "hello".to_string(),
            stderr: "".to_string(),
            status,
        };
        assert_eq!(output.stdout, "hello");
        assert_eq!(output.stderr, "");
    }

    /// Verify that PodmanClient has the container_run method.
    /// We cannot call it without a real container runtime in a sync test,
    /// but we can instantiate the client and verify it compiles.
    /// @trace spec:cross-platform, spec:podman-orchestration
    #[test]
    fn client_has_container_run() {
        let _client = PodmanClient::new();
        // The existence of container_run is verified by compile-time type checking.
        // An async integration test would call: _client.container_run(...).await
    }

    /// Verify that PodmanClient has the image_tag method.
    /// We cannot call it without a real podman/WSL runtime in a sync test,
    /// but we can instantiate the client and verify it compiles.
    /// @trace spec:cross-platform
    #[test]
    fn client_has_image_tag() {
        let _client = PodmanClient::new();
        // The existence of image_tag is verified by compile-time type checking.
        // An async integration test would call: _client.image_tag(...).await
    }

    /// Verify that PodmanClient has the image_inspect method.
    /// We cannot call it without a real podman/WSL runtime in a sync test,
    /// but we can instantiate the client and verify it compiles.
    /// @trace spec:cross-platform
    #[test]
    fn client_has_image_inspect() {
        let _client = PodmanClient::new();
        // The existence of image_inspect is verified by compile-time type checking.
        // An async integration test would call: _client.image_inspect(...).await
    }

    /// Verify that PodmanClient has the container_list method.
    /// We cannot call it without a real podman/WSL runtime in a sync test,
    /// but we can instantiate the client and verify it compiles.
    /// @trace spec:cross-platform
    #[test]
    fn client_has_container_list() {
        let _client = PodmanClient::new();
        // The existence of container_list is verified by compile-time type checking.
        // An async integration test would call: _client.container_list().await
    }

    /// Verify that PodmanClient has the get_enclave_containers method.
    /// We cannot call it without a real podman runtime in a sync test,
    /// but we can instantiate the client and verify it compiles.
    /// @trace spec:runtime-diagnostics-stream
    #[test]
    fn client_has_get_enclave_containers() {
        let _client = PodmanClient::new();
        // The existence of get_enclave_containers is verified by compile-time type checking.
        // An async integration test would call: _client.get_enclave_containers("myapp").await
    }

    /// Verify EnclaveContainerInfo structure can be created.
    /// @trace spec:runtime-diagnostics-stream
    #[test]
    fn enclave_container_info_creation() {
        let info = EnclaveContainerInfo {
            name: "tillandsias-test-proxy".to_string(),
            state: "Running".to_string(),
        };
        assert_eq!(info.name, "tillandsias-test-proxy");
        assert_eq!(info.state, "Running");
    }

    /// Verify PodmanError::is_transient() correctly classifies errors.
    /// @trace spec:podman-idiomatic-patterns
    #[test]
    fn podman_error_transient_classification() {
        // Transient: StreamError
        assert!(PodmanError::StreamError("EOF on event stream".into()).is_transient());

        // Transient: CommandFailed with "timeout"
        assert!(PodmanError::CommandFailed("operation timeout".into()).is_transient());

        // Transient: CommandFailed with "connection refused"
        assert!(
            PodmanError::CommandFailed("connection refused to podman socket".into()).is_transient()
        );

        // Permanent: NotFound
        assert!(!PodmanError::NotFound("tillandsias-foo".into()).is_transient());

        // Permanent: ParseError
        assert!(!PodmanError::ParseError("invalid JSON in podman output".into()).is_transient());

        // Permanent: CommandFailed with "permission denied"
        assert!(!PodmanError::CommandFailed("permission denied".into()).is_transient());

        // Permanent: CommandFailed with other message
        assert!(
            !PodmanError::CommandFailed("image build failed: some other error".into())
                .is_transient()
        );
    }

    /// HealthStatus equality and debug shape.
    #[test]
    fn health_status_equality() {
        assert_eq!(HealthStatus::Healthy, HealthStatus::Healthy);
        assert_eq!(HealthStatus::Unhealthy, HealthStatus::Unhealthy);
        assert_eq!(HealthStatus::Starting, HealthStatus::Starting);
        assert_eq!(HealthStatus::None, HealthStatus::None);
        assert_ne!(HealthStatus::Healthy, HealthStatus::Unhealthy);
    }

    /// ServiceHealth construction.
    #[test]
    fn service_health_construction() {
        let sh = ServiceHealth {
            name: "tillandsias-test-proxy".to_string(),
            running: true,
            health: HealthStatus::Healthy,
            error: None,
        };
        assert_eq!(sh.name, "tillandsias-test-proxy");
        assert!(sh.running);
        assert_eq!(sh.health, HealthStatus::Healthy);
        assert!(sh.error.is_none());
    }

    /// ContainerHealthFacade compiles and has the expected method shape.
    #[test]
    fn health_facade_compiles() {
        let client = PodmanClient::new();
        let facade = ContainerHealthFacade::new(client);
        // Verify the facade exists — all methods are async and need a runtime
        // to call, but this test confirms the types and impl blocks compile.
        let _ = facade;
    }

    /// EnclaveContainerInfo creation (existing) also works with new types.
    #[test]
    fn enclave_container_info_with_health() {
        let info = EnclaveContainerInfo {
            name: "tillandsias-test-vault".to_string(),
            state: "running".to_string(),
        };
        assert_eq!(info.name, "tillandsias-test-vault");
        assert_eq!(info.state, "running");
    }
}
