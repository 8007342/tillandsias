//! @trace spec:podman-orchestration, spec:security-privacy-isolation, spec:fix-podman-machine-host-aliases, spec:fix-windows-image-routing, spec:subdomain-naming-flip
//! @trace spec:podman-container-spec, spec:podman-container-handle, spec:podman-idiomatic-patterns

use tracing::{debug, info};

use crate::container_spec::{ContainerHandle, ContainerSpec, MountMode};
use tillandsias_core::config::ResolvedConfig;
#[cfg(test)]
use tillandsias_core::config::SecurityConfig;
use tillandsias_core::genus::TillandsiaGenus;
use tillandsias_core::state::ContainerInfo;

use crate::client::{PodmanClient, PodmanError};
use crate::gpu::detect_gpu_devices;

/// Builds and executes container launch commands with security hardening.
pub struct ContainerLauncher {
    client: PodmanClient,
}

impl ContainerLauncher {
    pub fn new(client: PodmanClient) -> Self {
        Self { client }
    }

    /// Build the typed podman launch spec for a forge container.
    pub fn build_container_spec(
        &self,
        project_name: &str,
        container_name: &str,
        config: &ResolvedConfig,
        project_path: &std::path::Path,
        cache_dir: &std::path::Path,
        port_range: (u16, u16),
    ) -> ContainerSpec {
        let mut spec = ContainerSpec::new(config.image.clone())
            .name(container_name)
            .hostname(format!("forge-{project_name}"))
            .detached()
            // 4096, not 512 (667-se87/959-fpc5): 512 is reachable by one
            // installer fork storm on floor hardware. NOTE this builder has
            // no production callers today (2026-09-02 census) — it is
            // value-aligned anyway so a future caller cannot silently
            // inherit the retired ceiling.
            .memory_budget(tillandsias_core::forge_budget::ForgeBudget::for_this_host());

        // GPU passthrough (Linux only, silent when absent)
        if cfg!(target_os = "linux") {
            for device_flag in detect_gpu_devices() {
                spec = spec.option(device_flag);
            }
        }

        let port_mapping = format!(
            "{}-{}:{}-{}",
            port_range.0, port_range.1, port_range.0, port_range.1
        );
        spec = spec.publish(port_mapping);

        let project_mount = crate::container_spec::path_to_string(project_path);
        spec = spec.volume(project_mount, "/var/home/forge/src", MountMode::ReadWrite);

        let cache_mount = crate::container_spec::path_to_string(cache_dir);
        spec = spec.volume(
            cache_mount,
            "/var/home/forge/.cache/tillandsias",
            MountMode::ReadWrite,
        );

        let nix_cache = cache_dir.join("nix");
        if nix_cache.exists() || cfg!(target_os = "linux") {
            spec = spec.volume(
                nix_cache.display().to_string(),
                "/var/home/forge/.cache/tillandsias/nix",
                MountMode::ReadWrite,
            );
        }

        for mount in &config.mounts {
            spec = spec.volume(
                mount.host.clone(),
                mount.container.clone(),
                match mount.mode.as_str() {
                    "ro" => MountMode::ReadOnly,
                    "rw" => MountMode::ReadWrite,
                    other => MountMode::Custom(other.to_string()),
                },
            );
        }
        spec = spec
            .tmpfs("/tmp:size=256m,mode=1777")
            .tmpfs("/run/user/1000:size=64m,mode=0700")
            .tmpfs("/opt/cheatsheets:size=8m,mode=0755,U")
            .env("TILLANDSIAS_CHEATSHEETS", "/opt/cheatsheets");

        spec
    }

    /// Build the full argument list for `podman run`.
    pub fn build_run_args(
        &self,
        project_name: &str,
        container_name: &str,
        config: &ResolvedConfig,
        project_path: &std::path::Path,
        cache_dir: &std::path::Path,
        port_range: (u16, u16),
    ) -> Vec<String> {
        self.build_container_spec(
            project_name,
            container_name,
            config,
            project_path,
            cache_dir,
            port_range,
        )
        .build_run_args()
    }

    /// Launch a container environment for a project.
    pub async fn launch(
        &self,
        project_name: &str,
        genus: TillandsiaGenus,
        config: &ResolvedConfig,
        project_path: &std::path::Path,
        cache_dir: &std::path::Path,
        port_range: (u16, u16),
    ) -> Result<ContainerHandle, PodmanError> {
        let container_name = ContainerInfo::container_name(project_name, genus);

        info!(
            container = %container_name,
            image = %config.image,
            port_range = ?port_range,
            "Launching container"
        );

        // Ensure image exists, pull if needed
        if !self.client.image_exists(&config.image).await {
            debug!(image = %config.image, "Image not found locally, pulling...");
            self.client.pull_image(&config.image).await?;
        }

        // Ensure cache directories exist
        std::fs::create_dir_all(cache_dir).ok();
        std::fs::create_dir_all(cache_dir.join("nix")).ok();

        let spec = self.build_container_spec(
            project_name,
            &container_name,
            config,
            project_path,
            cache_dir,
            port_range,
        );
        let args = spec.build_run_args();

        if let Err(err) = self.client.run_container(&args).await {
            let mut snapshot = self.client.diagnostics_snapshot(&container_name).await;
            if let PodmanError::CommandFailure(failure) = &err {
                snapshot.failure = Some(failure.clone());
            }
            tracing::error!(
                container = %container_name,
                diagnostics = %snapshot.render_human(),
                "Container launch failed"
            );
            return Err(err);
        }

        let info = ContainerInfo {
            name: container_name,
            project_name: project_name.to_string(),
            genus,
            state: tillandsias_core::event::ContainerState::Creating,
            port_range,
            container_type: tillandsias_core::state::ContainerType::Forge,
            display_emoji: genus.flower().to_string(),
        };

        Ok(ContainerHandle::new(info, spec))
    }

    /// Graceful stop: SIGTERM → 10s grace → SIGKILL.
    pub async fn stop(&self, container_name: &str) -> Result<(), PodmanError> {
        // First try graceful stop with 10s timeout
        match tokio::time::timeout(
            std::time::Duration::from_secs(12),
            self.client.stop_container(container_name, 10),
        )
        .await
        {
            Ok(result) => result,
            Err(_) => {
                // Timeout — force kill. Pass `None` so podman uses its
                // default signal (SIGTERM); the dedicated SIGKILL escalation
                // is the verification phase's job, not this fallback's.
                // @trace spec:app-lifecycle, spec:podman-orchestration
                self.client.kill_container(container_name, None).await
            }
        }
    }

    /// Destroy: stop + remove cache for the project.
    pub async fn destroy(
        &self,
        container_name: &str,
        cache_dir: &std::path::Path,
        project_name: &str,
    ) -> Result<(), PodmanError> {
        self.stop(container_name).await?;
        self.client.remove_container(container_name).await?;

        // Remove project-specific cache (never touch ~/src!)
        let project_cache = cache_dir.join(project_name);
        if project_cache.exists() {
            std::fs::remove_dir_all(&project_cache).ok();
        }

        Ok(())
    }
}

/// Query port mappings from running tillandsias containers via podman.
///
/// Returns a list of `(start, end)` port ranges currently occupied by
/// tillandsias containers on the host. Falls back to an empty list if
/// podman is unavailable or returns an error.
pub fn query_occupied_ports() -> Vec<(u16, u16)> {
    let mut cmd = crate::podman_cmd_sync();
    cmd.args([
        "ps",
        "--filter",
        "name=tillandsias-",
        "--format",
        "{{.Ports}}",
    ]);
    crate::log_podman_invocation("ports-query", cmd.as_std());
    let output = cmd.output_bounded(crate::OperationKind::Container.default_budget());

    match output {
        Ok(out) if out.status.success() => {
            let stdout = String::from_utf8_lossy(&out.stdout);
            parse_port_output(&stdout)
        }
        Ok(out) => {
            crate::log_podman_failure(
                "ports-query",
                &out.status
                    .code()
                    .map(|c| c.to_string())
                    .unwrap_or_else(|| "signal".into()),
                &String::from_utf8_lossy(&out.stderr),
            );
            vec![]
        }
        Err(e) => {
            crate::log_podman_failure("ports-query", "spawn-error", &e.to_string());
            vec![]
        }
    }
}

/// Parse podman port output like "0.0.0.0:3000-3019->3000-3019/tcp, 3000-3019/tcp"
///
/// Only extracts host-side port mappings (the part before `->`) so we know
/// which host ports are actually bound.
fn parse_port_output(output: &str) -> Vec<(u16, u16)> {
    let mut ranges = vec![];
    for line in output.lines() {
        for part in line.split(", ") {
            // Look for host port mappings: "0.0.0.0:3000-3019->3000-3019/tcp"
            if let Some(host_part) = part.split("->").next() {
                // Strip IP prefix: "0.0.0.0:3000-3019" -> "3000-3019"
                let port_part = host_part.rsplit(':').next().unwrap_or(host_part);
                if let Some((start, end)) = port_part.split_once('-')
                    && let (Ok(s), Ok(e)) = (start.parse::<u16>(), end.parse::<u16>())
                {
                    ranges.push((s, e));
                }
            }
        }
    }
    ranges
}

/// Default ephemeral port range for OpenCode Web sessions (inclusive).
pub const DEFAULT_WEB_PORT_START: u16 = 17000;
/// Default ephemeral port range end for OpenCode Web sessions (inclusive).
pub const DEFAULT_WEB_PORT_END: u16 = 17999;

/// Allocate a single free host port within the given inclusive range.
///
/// Iterates from `range_start` to `range_end` inclusive, returning the first
/// port P such that:
///   (a) P is not listed in `occupied`, and
///   (b) a TCP bind to `127.0.0.1:P` succeeds (the port is free on the host).
///
/// The TCP probe binds a `TcpListener` within a short-lived scope and drops it
/// immediately, releasing the port before returning. Returns `None` if no port
/// in the range satisfies both conditions.
fn allocate_single_port_with_probe(
    range_start: u16,
    range_end: u16,
    occupied: &[u16],
    mut probe: impl FnMut(u16) -> bool,
) -> Option<u16> {
    for port in range_start..=range_end {
        if occupied.contains(&port) {
            continue;
        }
        if probe(port) {
            return Some(port);
        }
    }
    None
}

// @trace spec:browser-isolation-tray-integration, spec:host-chromium-on-demand
pub fn allocate_single_port(range_start: u16, range_end: u16, occupied: &[u16]) -> Option<u16> {
    allocate_single_port_with_probe(range_start, range_end, occupied, |port| {
        // Short-lived TCP bind probe — dropped immediately on scope exit.
        std::net::TcpListener::bind(("127.0.0.1", port)).is_ok()
    })
}

/// Allocate a non-overlapping port range for a new environment.
pub fn allocate_port_range(base: (u16, u16), existing_ranges: &[(u16, u16)]) -> (u16, u16) {
    let range_size = base.1 - base.0;
    let mut candidate = base;

    loop {
        let overlaps = existing_ranges
            .iter()
            .any(|existing| candidate.0 <= existing.1 && candidate.1 >= existing.0);

        if !overlaps {
            return candidate;
        }

        // Shift up by range_size + 1
        candidate = (candidate.0 + range_size + 1, candidate.1 + range_size + 1);

        // Safety: don't exceed valid port range
        if candidate.1 >= 65500 {
            return candidate; // Best effort
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_args_has_security_flags() {
        let launcher = ContainerLauncher::new(PodmanClient::new());
        let config = ResolvedConfig {
            image: "test:latest".to_string(),
            port_range: "3000-3019".to_string(),
            security: SecurityConfig {
                cap_drop_all: true,
                no_new_privileges: true,
                userns_keep_id: true,
            },
            mounts: vec![],
            runtime: None,
        };

        let args = launcher.build_run_args(
            "test",
            "tillandsias-test-aeranthos",
            &config,
            std::path::Path::new("/tmp/test-project"),
            std::path::Path::new("/tmp/cache"),
            (3000, 3019),
        );

        assert!(args.contains(&"--cap-drop=ALL".to_string()));
        assert!(args.contains(&"--security-opt=no-new-privileges".to_string()));
        assert!(args.contains(&"--userns=keep-id".to_string()));
        assert!(args.contains(&"--security-opt=label=disable".to_string()));
        assert!(args.contains(&"--init".to_string()));
        assert!(args.contains(&"--rm".to_string()));
        assert!(args.contains(&"-d".to_string()));
    }

    /// ORDER 1469-q2r3: the launcher's real run argv carries the ForgeBudget
    /// flags, asserted on the argv rather than on podman_args().
    #[test]
    fn build_args_carries_the_forge_budget() {
        let launcher = ContainerLauncher::new(PodmanClient::new());
        let config = ResolvedConfig {
            image: "test:latest".to_string(),
            port_range: "3000-3019".to_string(),
            security: SecurityConfig {
                cap_drop_all: true,
                no_new_privileges: true,
                userns_keep_id: true,
            },
            mounts: vec![],
            runtime: None,
        };
        let args = launcher.build_run_args(
            "test",
            "tillandsias-test-aeranthos",
            &config,
            std::path::Path::new("/tmp/test-project"),
            std::path::Path::new("/tmp/cache"),
            (3000, 3019),
        );
        let budget = tillandsias_core::forge_budget::ForgeBudget::for_this_host().podman_args();
        assert!(
            budget.iter().any(|a| a == "--pids-limit=-1")
                && !budget.iter().any(|a| a.starts_with("--memory=")),
            "{budget:?}"
        );
        for flag in &budget {
            assert!(
                args.contains(flag),
                "launcher argv is missing budget flag {flag}; argv={args:?}"
            );
        }
    }

    #[test]
    fn build_args_has_container_name() {
        let launcher = ContainerLauncher::new(PodmanClient::new());
        let config = ResolvedConfig {
            image: "test:latest".to_string(),
            port_range: "3000-3019".to_string(),
            security: SecurityConfig::default(),
            mounts: vec![],
            runtime: None,
        };

        let args = launcher.build_run_args(
            "my-app",
            "tillandsias-my-app-aeranthos",
            &config,
            std::path::Path::new("/tmp/test"),
            std::path::Path::new("/tmp/cache"),
            (3000, 3019),
        );

        let name_idx = args.iter().position(|a| a == "--name").unwrap();
        assert_eq!(args[name_idx + 1], "tillandsias-my-app-aeranthos");
    }

    #[test]
    fn build_args_has_port_mapping() {
        let launcher = ContainerLauncher::new(PodmanClient::new());
        let config = ResolvedConfig {
            image: "test:latest".to_string(),
            port_range: "3000-3019".to_string(),
            security: SecurityConfig::default(),
            mounts: vec![],
            runtime: None,
        };

        let args = launcher.build_run_args(
            "test",
            "test",
            &config,
            std::path::Path::new("/tmp/test"),
            std::path::Path::new("/tmp/cache"),
            (3000, 3019),
        );

        assert!(args.contains(&"3000-3019:3000-3019".to_string()));
    }

    #[test]
    fn allocate_port_range_no_conflicts() {
        let range = allocate_port_range((3000, 3019), &[]);
        assert_eq!(range, (3000, 3019));
    }

    #[test]
    fn allocate_port_range_with_conflict() {
        let range = allocate_port_range((3000, 3019), &[(3000, 3019)]);
        assert_eq!(range, (3020, 3039));
    }

    #[test]
    fn allocate_port_range_multiple_conflicts() {
        let range = allocate_port_range((3000, 3019), &[(3000, 3019), (3020, 3039)]);
        assert_eq!(range, (3040, 3059));
    }

    #[test]
    fn parse_port_output_standard() {
        let output = "0.0.0.0:3000-3019->3000-3019/tcp\n";
        let ranges = parse_port_output(output);
        assert_eq!(ranges, vec![(3000, 3019)]);
    }

    #[test]
    fn parse_port_output_multiple_mappings() {
        let output = "0.0.0.0:3000-3019->3000-3019/tcp, 0.0.0.0:3020-3039->3020-3039/tcp\n";
        let ranges = parse_port_output(output);
        assert_eq!(ranges, vec![(3000, 3019), (3020, 3039)]);
    }

    #[test]
    fn parse_port_output_multiline() {
        let output = "0.0.0.0:3000-3019->3000-3019/tcp\n0.0.0.0:3020-3039->3020-3039/tcp\n";
        let ranges = parse_port_output(output);
        assert_eq!(ranges, vec![(3000, 3019), (3020, 3039)]);
    }

    #[test]
    fn parse_port_output_empty() {
        let ranges = parse_port_output("");
        assert!(ranges.is_empty());
    }

    #[test]
    fn parse_port_output_no_arrow() {
        // Container-only ports without host mapping should be ignored
        let output = "3000-3019/tcp\n";
        let ranges = parse_port_output(output);
        assert!(ranges.is_empty());
    }

    #[test]
    fn container_naming_convention() {
        let name = ContainerInfo::container_name("my-project", TillandsiaGenus::Ionantha);
        assert_eq!(name, "tillandsias-my-project-ionantha");
    }

    #[test]
    fn allocate_single_port_first_free() {
        let p = allocate_single_port_with_probe(17000, 17000, &[], |_| true)
            .expect("expected a free port in the default web range");
        assert_eq!(p, 17000);
    }

    #[test]
    fn allocate_single_port_skips_occupied() {
        let p = allocate_single_port_with_probe(17000, 17010, &[17000, 17001, 17002], |_| true)
            .expect("expected a free port above the occupied prefix");
        assert!(p >= 17003, "port {p} should be >= 17003");
    }

    #[test]
    fn allocate_single_port_distinct() {
        let mut occupied: Vec<u16> = Vec::new();
        let first = allocate_single_port_with_probe(17000, 17010, &occupied, |_| true)
            .expect("first allocation should succeed");
        occupied.push(first);
        let second = allocate_single_port_with_probe(17000, 17010, &occupied, |_| true)
            .expect("second allocation should succeed");
        assert_ne!(
            first, second,
            "successive allocations with first pushed into occupied must differ"
        );
    }

    #[test]
    fn allocate_single_port_exhausted() {
        let result = allocate_single_port_with_probe(17000, 17000, &[17000], |_| true);
        assert!(
            result.is_none(),
            "single-port range fully occupied should yield None"
        );
    }
}
