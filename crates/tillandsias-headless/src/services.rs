// @trace spec:mcp-tool-socket, order:3040-3hhg
//! Project-declared long-lived service containers, one per forge and name.
//!
//! A project declares a service in its committed `.tillandsias/config.toml`
//! (`[[services]]`: name, toolchain, command, port, memory_mib); the host reads
//! it from the mirror, so a forge cannot widen it at runtime. A forge asks for
//! it with `services.ensure`; the host:
//!
//! - admits it only when its budget fits the host now, by the one-shot rule of
//!   3030-wjgj (MemAvailable, and all one-shot ceilings within three quarters
//!   of the host), and holds that reservation for the service's life;
//! - runs it in the toolchain image with a lean session's confinement, mounts
//!   and caches, under the image's entry, `--memory` at the budget, in the
//!   FORGE's network namespace (`--network container:<forge>`): it listens on
//!   the forge's loopback, reachable from that forge and nothing else;
//! - answers `running` only once the port accepts (bounded, 120 s), and
//!   `not-ready` with the first stderr line as soon as the container stops
//!   first (3048-d522); build a service binary static (crt-static, 3050-h75w) or inside the
//!   toolchain image: a forge-built one needs the forge's newer glibc;
//! - restarts it when its command exits (5 s doubling to 5 min, reset after
//!   10 min up): recycling inside the service is the project's supervisor's;
//! - removes it when the forge exits, or on `services.stop`.
//!
//! Why: a Lean process keeps exact?'s lemma table warm only while it lives
//! (lean-forge, 2026-12-21: 4.6 s on first use, then three calls in 153 ms),
//! and the 16 GiB normal-call pool is the wrong place for a 16 GB slot.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tillandsias_core::config::ServiceConfig;

use crate::toolchain_exec::{ExecRequest, LeanMemory, OneShotReservation};

/// The toolchains a service may run in.
const TOOLCHAINS: &[&str] = &["lean"];
const MIN_MIB: u32 = 512;
const MAX_MIB: u32 = 65536;
/// How long `services.ensure` waits for the port to accept.
pub(crate) const READY_BOUND: Duration = Duration::from_secs(120);
/// How long a refused service is told to wait.
const RETRY_AFTER_S: u64 = 60;

/// A declaration checked for use: the toolchain is one the host supports,
/// the name is a container-name fragment, the port and budget are in range.
pub(crate) fn validate(c: &ServiceConfig) -> Result<(), String> {
    let name_ok = !c.name.is_empty()
        && c.name.len() <= 32
        && c.name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
    if !name_ok {
        return Err(format!(
            "invalid_service: name {:?} must be 1-32 of [a-z0-9-]",
            c.name
        ));
    }
    if !TOOLCHAINS.contains(&c.toolchain.as_str()) {
        return Err(format!(
            "invalid_service: {}: toolchain {:?} is not one of {TOOLCHAINS:?}",
            c.name, c.toolchain
        ));
    }
    if c.command.is_empty() || c.command.iter().any(String::is_empty) {
        return Err(format!(
            "invalid_service: {}: command must be a non-empty argv",
            c.name
        ));
    }
    if c.port < 1024 {
        return Err(format!(
            "invalid_service: {}: port {} must be 1024 or above",
            c.name, c.port
        ));
    }
    if !(MIN_MIB..=MAX_MIB).contains(&c.memory_mib) {
        return Err(format!(
            "invalid_service: {}: memory_mib {} must be {MIN_MIB}..={MAX_MIB}",
            c.name, c.memory_mib
        ));
    }
    Ok(())
}

/// The service's container: one per project, forge and name.
pub(crate) fn container_name(project: &str, forge_id: &str, name: &str) -> String {
    let short: String = forge_id.chars().take(12).collect();
    format!("tillandsias-{project}-svc-{name}-{short}")
}

/// `podman run` for a service: a lean session's arguments (confinement,
/// mounts, caches, lean environment), detached, in the forge's network
/// namespace, `--memory` at the budget, and the command under the image's
/// entry. The project directory is the working directory.
pub(crate) fn build_run_args(
    svc: &ServiceConfig,
    project: &str,
    source_volume: &str,
    cache_volume: &str,
    forge_id: &str,
    proxy_env: &[String],
) -> Vec<String> {
    let toolchain: &'static str = if svc.toolchain == "lean" { "lean" } else { "" };
    let req = ExecRequest {
        toolchain,
        argv: svc.command.clone(),
        cwd: String::new(),
        cwd_in_cache: false,
        tty: false,
        rows: 0,
        cols: 0,
        memory: LeanMemory::Mib(u64::from(svc.memory_mib)),
        gpu: Some(false),
        gpu_need: None,
    };
    let name = container_name(project, forge_id, &svc.name);
    let mut args = crate::toolchain_exec::build_exec_args(
        &req,
        project,
        &name,
        source_volume,
        cache_volume,
        forge_id,
        proxy_env,
    );
    // Detached, not interactive or removed on exit: the host restarts it.
    args.retain(|a| a != "--rm");
    for a in args.iter_mut() {
        if a == "--interactive" {
            *a = "--detach".into();
        } else if a.starts_with("--memory=") {
            *a = format!("--memory={}m", svc.memory_mib);
        }
    }
    // The forge's network namespace instead of the enclave network: the
    // service is on the forge's loopback only.
    if let Some(i) = args.iter().position(|a| a == "--network") {
        args[i + 1] = format!("container:{forge_id}");
    }
    // Labels before the image, which build_exec_args put after its options.
    let image = crate::toolchain_exec::image_tag(toolchain);
    let at = args.iter().position(|a| *a == image).unwrap_or(args.len());
    // 3043-bfsk: the service entry, not the one-shot one, whose program gate
    // admits only lean, lake, elan and lean-lsp-mcp. The command is the
    // project's committed declaration, validated above.
    if toolchain == "lean" && args.get(at + 1).map(String::as_str) == Some("tillandsias-lean") {
        args[at + 1] = "tillandsias-lean-service".into();
    }
    args.splice(
        at..at,
        [
            "--label".to_string(),
            format!("tillandsias.service={}", svc.name),
        ],
    );
    args
}

/// One enclave endpoint a service may need: the container that
/// serves it, the port it listens on, and the variable that carries its IP
/// URL (3054-bviw, 3060-g5bw).
#[derive(Debug, Clone, Copy)]
pub(crate) struct Endpoint {
    pub container: &'static str,
    pub port: u16,
    pub var: &'static str,
}

/// The endpoint table. A new host endpoint is one row here.
const ENDPOINTS: &[Endpoint] = &[
    Endpoint {
        container: crate::inference_freshness::INFERENCE_CONTAINER,
        port: 13305,
        var: "TILLANDSIAS_INFERENCE_URL",
    },
    Endpoint {
        container: "tillandsias-proxy",
        port: 3128,
        var: "TILLANDSIAS_PROXY_URL",
    },
];

/// The service's environment: the proxy variables every toolchain container
/// gets, plus each enclave endpoint as an IP URL resolved on the host now. A
/// static (crt-static) service cannot resolve `inference` or `proxy`, so it
/// reads these instead.
fn service_env_args() -> Vec<String> {
    let mut env = crate::proxy_env_args();
    env.extend(endpoint_env_args(&|c| enclave_ip(c)));
    env
}

/// `--env NAME=http://<ip>:<port>` for each endpoint whose IP is known; an
/// endpoint that is not running is left out, never given a guessed address.
pub(crate) fn endpoint_env_args(ip_of: &dyn Fn(&str) -> Option<std::net::IpAddr>) -> Vec<String> {
    endpoint_env_args_from(ENDPOINTS, ip_of)
}

/// [`endpoint_env_args`] over a given table.
pub(crate) fn endpoint_env_args_from(
    table: &[Endpoint],
    ip_of: &dyn Fn(&str) -> Option<std::net::IpAddr>,
) -> Vec<String> {
    let mut args = Vec::new();
    for Endpoint {
        container,
        port,
        var,
    } in table
    {
        if let Some(ip) = ip_of(container) {
            let host = match ip {
                std::net::IpAddr::V6(v6) => format!("[{v6}]"),
                std::net::IpAddr::V4(v4) => v4.to_string(),
            };
            args.push("--env".into());
            args.push(format!("{var}=http://{host}:{port}"));
        }
    }
    args
}

/// The container's IP on the enclave network, from podman.
fn enclave_ip(container: &str) -> Option<std::net::IpAddr> {
    let o = podman(
        &[
            "container".into(),
            "inspect".into(),
            "--format".into(),
            format!(
                "{{{{(index .NetworkSettings.Networks \"{}\").IPAddress}}}}",
                tillandsias_podman::ENCLAVE_NETWORK
            ),
            container.into(),
        ],
        Duration::from_secs(10),
    )?;
    if !o.status.success() {
        return None;
    }
    String::from_utf8_lossy(&o.stdout).trim().parse().ok()
}

/// The readiness probe, run in the service container: the port accepts.
pub(crate) fn probe_args(container: &str, port: u16) -> Vec<String> {
    vec![
        "exec".into(),
        container.into(),
        "bash".into(),
        "-c".into(),
        format!("exec 3<>/dev/tcp/127.0.0.1/{port}"),
    ]
}

/// The pause before restart `n` (0-based): 5 s doubling to 5 min.
pub(crate) fn restart_pause(n: u32) -> Duration {
    Duration::from_secs((5u64 << n.min(6)).min(300))
}

/// A service the host started and supervises.
struct Running {
    /// Dropping it releases the service's memory reservation.
    _reservation: Option<OneShotReservation>,
    /// Set by `services.stop` and the forge watch: the supervisor stops.
    stopped: Arc<std::sync::atomic::AtomicBool>,
    port: u16,
}

static RUNNING: std::sync::LazyLock<Mutex<HashMap<String, Running>>> =
    std::sync::LazyLock::new(|| Mutex::new(HashMap::new()));

fn podman(args: &[String], bound: Duration) -> Option<std::process::Output> {
    crate::podman_command()
        .args(args)
        .output_bounded(bound)
        .ok()
}

fn is_running(container: &str) -> bool {
    podman(
        &[
            "container".into(),
            "inspect".into(),
            "--format".into(),
            "{{.State.Running}}".into(),
            container.into(),
        ],
        Duration::from_secs(10),
    )
    .is_some_and(|o| o.status.success() && String::from_utf8_lossy(&o.stdout).trim() == "true")
}

fn accepts(container: &str, port: u16) -> bool {
    podman(&probe_args(container, port), Duration::from_secs(5)).is_some_and(|o| o.status.success())
}

fn remove(container: &str) {
    let _ = podman(
        &[
            "rm".into(),
            "--force".into(),
            "--time".into(),
            "5".into(),
            container.into(),
        ],
        Duration::from_secs(30),
    );
}

/// The last `lines` lines of the service's output.
pub(crate) fn logs(container: &str, lines: u32) -> String {
    podman(
        &[
            "logs".into(),
            "--tail".into(),
            lines.to_string(),
            container.into(),
        ],
        Duration::from_secs(10),
    )
    .map(|o| {
        let mut s = String::from_utf8_lossy(&o.stdout).into_owned();
        s.push_str(&String::from_utf8_lossy(&o.stderr));
        s
    })
    .unwrap_or_default()
}

/// The declaration named `name` in the project's committed config.
fn declared(project: &str, name: &str) -> Result<ServiceConfig, String> {
    let cfg = crate::project_config_from_mirror(project).ok_or_else(|| {
        format!("unknown_service: {project} declares no [[services]] in its committed .tillandsias/config.toml")
    })?;
    let svc = cfg
        .services
        .into_iter()
        .find(|s| s.name == name)
        .ok_or_else(|| format!("unknown_service: {project} declares no service named {name:?}"))?;
    validate(&svc)?;
    Ok(svc)
}

/// What a forge's `services.*` call resolved to.
struct Target {
    svc: ServiceConfig,
    forge_id: String,
    container: String,
    source_volume: String,
}

fn target(project: &str, instance: &str, name: &str) -> Result<Target, String> {
    let svc = declared(project, name)?;
    let live = crate::local_web_preview::resolve_live_source(project, instance)?;
    let container = container_name(project, &live.forge_id, &svc.name);
    Ok(Target {
        svc,
        forge_id: live.forge_id,
        container,
        source_volume: live.volume,
    })
}

fn state_json(state: &str, t: &Target, extra: serde_json::Value) -> serde_json::Value {
    let mut v = serde_json::json!({
        "service": t.svc.name,
        "state": state,
        "endpoint": format!("127.0.0.1:{}", t.svc.port),
    });
    if let (Some(o), Some(e)) = (v.as_object_mut(), extra.as_object()) {
        o.extend(e.clone());
    }
    v
}

/// `services.ensure`: start the service unless it runs, then wait for its
/// port. `running`, `not-ready` (with the log tail) or an error.
pub(crate) fn ensure(
    project: &str,
    instance: &str,
    name: &str,
    debug: bool,
) -> Result<serde_json::Value, String> {
    let t = target(project, instance, name)?;
    // 3047-9htp: present AND built from the current context; a stale image
    // (its Containerfile changed within one VERSION) is rebuilt by prepare.
    if !crate::toolchain_exec::image_ready(&t.svc.toolchain, debug)? {
        return Err(format!(
            "runtime_not_ready: the {} image is not prepared, or was built from an older \
             image context; call toolchain.prepare first",
            t.svc.toolchain
        ));
    }
    {
        let mut running = RUNNING.lock().unwrap_or_else(|p| p.into_inner());
        let supervised = running.contains_key(&t.container);
        if !supervised || !is_running(&t.container) {
            if supervised {
                // Its supervisor is restarting it; do not start a second one.
                drop(running);
                return Ok(wait_ready(&t));
            }
            let need = u64::from(t.svc.memory_mib) << 20;
            let reservation = match crate::toolchain_exec::admit_one_shot(need) {
                Some(r) => Some(r),
                None => {
                    return Err(format!(
                        "runtime_busy: service {} needs {} MiB and the host has not that much memory free now; retry_after_s={RETRY_AFTER_S}",
                        t.svc.name, t.svc.memory_mib
                    ));
                }
            };
            let cache = crate::toolchain_exec::forge_cache_volume(&t.forge_id)?;
            let args = build_run_args(
                &t.svc,
                project,
                &t.source_volume,
                &cache,
                &t.forge_id,
                &service_env_args(),
            );
            remove(&t.container);
            let out = podman(&args, Duration::from_secs(120))
                .ok_or("runtime_unavailable: podman did not answer (service start)")?;
            if !out.status.success() {
                return Err(format!(
                    "runtime_unavailable: service {} did not start: {}",
                    t.svc.name,
                    String::from_utf8_lossy(&out.stderr).trim()
                ));
            }
            let stopped = Arc::new(std::sync::atomic::AtomicBool::new(false));
            running.insert(
                t.container.clone(),
                Running {
                    _reservation: reservation,
                    stopped: stopped.clone(),
                    port: t.svc.port,
                },
            );
            supervise(t.container.clone(), t.forge_id.clone(), stopped, args);
        }
    }
    Ok(wait_ready(&t))
}

fn wait_ready(t: &Target) -> serde_json::Value {
    let ready = wait_ready_with(
        || accepts(&t.container, t.svc.port),
        || is_running(&t.container),
        || stderr_logs(&t.container, 40),
        READY_BOUND,
        Duration::from_secs(1),
    );
    match ready {
        Ready::Running => state_json("running", t, serde_json::json!({})),
        Ready::Exited(first) => state_json(
            "not-ready",
            t,
            serde_json::json!({
                "why": format!("the service exited before its port accepted: {first}"),
                "first_error": first,
                "log_tail": logs(&t.container, 40),
            }),
        ),
        Ready::TimedOut => state_json(
            "not-ready",
            t,
            serde_json::json!({
                "why": format!("the port did not accept within {} s", READY_BOUND.as_secs()),
                "log_tail": logs(&t.container, 40),
            }),
        ),
    }
}

/// How a wait for a service's port ended.
#[derive(Debug, PartialEq)]
pub(crate) enum Ready {
    Running,
    /// The container stopped first; its first error line (3048-d522).
    Exited(String),
    TimedOut,
}

/// Poll until the port accepts, the container stops, or `bound` passes.
/// A stopped container is reported at once with its first stderr line: a
/// forge-built binary in an older-glibc image ("GLIBC_2.39 not found") used
/// to read as a bare not-ready after the whole bound (macuahuitl, 2026-12-22).
pub(crate) fn wait_ready_with(
    accepts: impl Fn() -> bool,
    running: impl Fn() -> bool,
    stderr: impl Fn() -> String,
    bound: Duration,
    tick: Duration,
) -> Ready {
    let began = Instant::now();
    while began.elapsed() < bound {
        if accepts() {
            return Ready::Running;
        }
        if !running() {
            return Ready::Exited(first_error_line(&stderr()));
        }
        std::thread::sleep(tick);
    }
    Ready::TimedOut
}

/// The first non-blank line of a service's stderr, or a note that it wrote none.
pub(crate) fn first_error_line(stderr: &str) -> String {
    stderr
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .map_or_else(|| "(no stderr output)".to_string(), str::to_string)
}

/// The last `lines` lines of the service's stderr alone.
fn stderr_logs(container: &str, lines: u32) -> String {
    podman(
        &[
            "logs".into(),
            "--tail".into(),
            lines.to_string(),
            container.into(),
        ],
        Duration::from_secs(10),
    )
    .map(|o| String::from_utf8_lossy(&o.stderr).into_owned())
    .unwrap_or_default()
}

/// Restart the container whenever it exits, until stopped; remove it when
/// the forge exits. Two threads, each blocked in one `podman wait`.
fn supervise(
    container: String,
    forge_id: String,
    stopped: Arc<std::sync::atomic::AtomicBool>,
    run_args: Vec<String>,
) {
    use std::sync::atomic::Ordering;
    let (c, s) = (container.clone(), stopped.clone());
    let _ = std::thread::Builder::new()
        .name("service-supervise".into())
        .spawn(move || {
            let mut restarts = 0u32;
            loop {
                let began = Instant::now();
                let _ = podman(
                    &["wait".into(), c.clone()],
                    Duration::from_secs(86400 * 365),
                );
                if s.load(Ordering::SeqCst) {
                    return;
                }
                if began.elapsed() >= Duration::from_secs(600) {
                    restarts = 0;
                }
                std::thread::sleep(restart_pause(restarts));
                restarts += 1;
                if s.load(Ordering::SeqCst) {
                    return;
                }
                // A removed container is re-created from its declaration
                // (3052-6fdg); a failed revive backs off and retries until
                // services.stop or the forge's exit sets `stopped`.
                let outcome = revive(
                    || {
                        podman(&["start".into(), c.clone()], Duration::from_secs(60))
                            .is_some_and(|o| o.status.success())
                    },
                    || container_exists(&c),
                    || {
                        podman(&run_args, Duration::from_secs(120))
                            .is_some_and(|o| o.status.success())
                    },
                );
                tracing::info!(spec = "mcp-tool-socket", container = %c, ?outcome, "service revive");
            }
        });
    let _ = std::thread::Builder::new()
        .name("service-forge-watch".into())
        .spawn(move || {
            // Bounded hour-long waits. An early return is NOT proof the forge
            // exited: podman wait also returns at once when podman errs. The
            // forge's own state decides (3051-bn5c).
            const BOUND: Duration = Duration::from_secs(3600);
            let fid = forge_id.clone();
            watch_until_gone(
                || {
                    let _ = podman(&["wait".into(), fid.clone()], BOUND);
                },
                || forge_state(&fid),
                || stopped.load(Ordering::SeqCst),
                Duration::from_secs(5),
            );
            stopped.store(true, Ordering::SeqCst);
            remove(&container);
            forget(&container);
        });
}

/// How one restart attempt of a service ended.
#[derive(Debug, PartialEq)]
pub(crate) enum Revive {
    Started,
    /// The container was gone, so it was created again from its declaration.
    Recreated,
    /// Neither worked; the supervisor backs off and tries again.
    Failed,
}

/// Start the stopped container; if podman says it no longer exists, create
/// it again. An unreadable answer creates nothing: a second container with
/// the same name must never be attempted on a guess.
pub(crate) fn revive(
    start: impl Fn() -> bool,
    exists: impl Fn() -> Option<bool>,
    create: impl Fn() -> bool,
) -> Revive {
    if start() {
        return Revive::Started;
    }
    match exists() {
        Some(false) if create() => Revive::Recreated,
        _ => Revive::Failed,
    }
}

/// Whether podman knows the container: `None` when it does not answer clearly.
fn container_exists(container: &str) -> Option<bool> {
    let o = podman(
        &["container".into(), "exists".into(), container.into()],
        Duration::from_secs(10),
    )?;
    // podman container exists: 0 = yes, 1 = no, anything else = error.
    match o.status.code() {
        Some(0) => Some(true),
        Some(1) => Some(false),
        _ => None,
    }
}

/// What podman says about a forge.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum ForgeState {
    Running,
    /// Stopped, or no longer known to podman.
    Gone,
    /// podman did not answer, or answered something else: decide nothing.
    Unknown,
}

pub(crate) fn forge_state(forge_id: &str) -> ForgeState {
    let out = podman(
        &[
            "container".into(),
            "inspect".into(),
            "--format".into(),
            "{{.State.Running}}".into(),
            forge_id.into(),
        ],
        Duration::from_secs(10),
    );
    match out {
        None => ForgeState::Unknown,
        Some(o) => forge_state_from(
            o.status.success(),
            &String::from_utf8_lossy(&o.stdout),
            &String::from_utf8_lossy(&o.stderr),
        ),
    }
}

/// Read one `podman container inspect --format {{.State.Running}}` answer.
pub(crate) fn forge_state_from(ok: bool, stdout: &str, stderr: &str) -> ForgeState {
    match (ok, stdout.trim()) {
        (true, "true") => ForgeState::Running,
        (true, "false") => ForgeState::Gone,
        (false, _) if stderr.to_ascii_lowercase().contains("no such container") => ForgeState::Gone,
        _ => ForgeState::Unknown,
    }
}

/// Block until the forge is gone or `stopped` is set. `wait` blocks until
/// the forge may have exited; only `state() == Gone` ends the watch, so a
/// wait that returned because podman erred never removes a live service.
pub(crate) fn watch_until_gone(
    wait: impl Fn(),
    state: impl Fn() -> ForgeState,
    stopped: impl Fn() -> bool,
    pause: Duration,
) {
    loop {
        if stopped() {
            return;
        }
        wait();
        if stopped() || state() == ForgeState::Gone {
            return;
        }
        std::thread::sleep(pause);
    }
}

fn forget(container: &str) {
    RUNNING
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .remove(container);
}

/// `services.status`: the declared service's state, without starting it.
pub(crate) fn status(
    project: &str,
    instance: &str,
    name: &str,
) -> Result<serde_json::Value, String> {
    let t = target(project, instance, name)?;
    let supervised = RUNNING
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .get(&t.container)
        .map(|r| r.port);
    let state = match (is_running(&t.container), supervised) {
        (true, _) if accepts(&t.container, t.svc.port) => "running",
        (true, _) => "not-ready",
        (false, Some(_)) => "restarting",
        (false, None) => "stopped",
    };
    Ok(state_json(
        state,
        &t,
        serde_json::json!({"memory_mib": t.svc.memory_mib}),
    ))
}

/// `services.stop`: stop supervising and remove the container; its memory
/// reservation is released.
pub(crate) fn stop(project: &str, instance: &str, name: &str) -> Result<serde_json::Value, String> {
    let t = target(project, instance, name)?;
    if let Some(r) = RUNNING
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .remove(&t.container)
    {
        r.stopped.store(true, std::sync::atomic::Ordering::SeqCst);
    }
    remove(&t.container);
    Ok(state_json("stopped", &t, serde_json::json!({})))
}

/// `services.logs`: the last lines of the service's output.
pub(crate) fn service_logs(
    project: &str,
    instance: &str,
    name: &str,
    lines: u32,
) -> Result<serde_json::Value, String> {
    let t = target(project, instance, name)?;
    Ok(state_json(
        if is_running(&t.container) {
            "running"
        } else {
            "stopped"
        },
        &t,
        serde_json::json!({"log": logs(&t.container, lines.clamp(1, 500))}),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lean_search() -> ServiceConfig {
        ServiceConfig {
            name: "lean-search".into(),
            toolchain: "lean".into(),
            command: vec![
                "/home/forge/.cache/tillandsias-project/cargo/target/release/lemma-finder".into(),
                "serve".into(),
                "--port".into(),
                "7701".into(),
            ],
            port: 7701,
            memory_mib: 16384,
        }
    }

    /// The declaration lean-forge commits parses from config.toml as written.
    #[test]
    fn services_parse_from_the_project_config() {
        let cfg: tillandsias_core::config::ProjectConfig = toml::from_str(
            r#"
[[services]]
name = "lean-search"
toolchain = "lean"
command = ["/home/forge/.cache/tillandsias-project/cargo/target/release/lemma-finder", "serve", "--port", "7701"]
port = 7701
memory_mib = 16384
"#,
        )
        .expect("parses");
        assert_eq!(cfg.services, vec![lean_search()]);
        assert!(validate(&cfg.services[0]).is_ok());
        let none: tillandsias_core::config::ProjectConfig = toml::from_str("").expect("empty");
        assert!(none.services.is_empty(), "no [[services]] is no services");
    }

    #[test]
    fn services_refuse_a_declaration_out_of_range() {
        let bad = |f: fn(&mut ServiceConfig)| {
            let mut s = lean_search();
            f(&mut s);
            validate(&s).unwrap_err()
        };
        assert!(bad(|s| s.name = "Lean Search".into()).contains("name"));
        assert!(bad(|s| s.toolchain = "flutter".into()).contains("toolchain"));
        assert!(bad(|s| s.command.clear()).contains("command"));
        assert!(bad(|s| s.port = 80).contains("port"));
        assert!(bad(|s| s.memory_mib = 100).contains("memory_mib"));
        assert!(bad(|s| s.memory_mib = 1 << 20).contains("memory_mib"));
    }

    /// Red before 3040-3hhg: nothing ran a lean process outside a call. The
    /// run arguments: detached, never removed on exit (the host restarts it),
    /// in the forge's network namespace, the budget as --memory, the lean
    /// session's confinement and caches, and the command under the entry.
    #[test]
    fn services_run_in_the_forge_netns_with_its_budget() {
        let forge = "0123456789abcdef0123";
        let a = build_run_args(&lean_search(), "demo", "src-vol", "cache-vol", forge, &[]);
        let has = |s: &str| a.iter().any(|x| x == s);
        assert!(
            has("--detach") && !has("--interactive") && !has("--rm"),
            "{a:?}"
        );
        let net = a.iter().position(|x| x == "--network").expect("--network");
        assert_eq!(
            a[net + 1],
            format!("container:{forge}"),
            "the forge's loopback only"
        );
        assert!(!has(crate::ENCLAVE_NET), "not on the enclave network");
        assert!(has("--memory=16384m"), "{a:?}");
        assert_eq!(a.iter().filter(|x| x.starts_with("--memory=")).count(), 1);
        assert!(has("--cap-drop=ALL"));
        assert!(a.iter().any(|x| x.contains("source=cache-vol")));
        assert!(has("tillandsias.service=lean-search"));
        let image = a
            .iter()
            .position(|x| x.starts_with("localhost/tillandsias-lean:"))
            .expect("image");
        assert!(a[..image].contains(&"tillandsias.service=lean-search".to_string()));
        assert_eq!(
            a[image + 1],
            "tillandsias-lean-service",
            "under the service entry"
        );
        assert_eq!(a[image + 2..], lean_search().command[..]);
        let name = a.iter().position(|x| x == "--name").expect("--name");
        assert_eq!(a[name + 1], "tillandsias-demo-svc-lean-search-0123456789ab");
    }

    /// 3048-d522: a service that dies at start is reported at once, with its
    /// first stderr line, not after the whole readiness bound.
    #[test]
    fn services_report_an_early_exit_with_its_first_stderr_line() {
        let glibc = "\n/srv/lemma-finder: /lib64/libc.so.6: version `GLIBC_2.39' not found (required by /srv/lemma-finder)\nsecond line\n";
        let began = Instant::now();
        let r = wait_ready_with(
            || false,
            || false,
            || glibc.to_string(),
            Duration::from_secs(120),
            Duration::from_millis(1),
        );
        assert!(began.elapsed() < Duration::from_secs(5));
        assert_eq!(
            r,
            Ready::Exited(
                "/srv/lemma-finder: /lib64/libc.so.6: version `GLIBC_2.39' not found (required by /srv/lemma-finder)".into()
            )
        );
        assert_eq!(first_error_line(" \n"), "(no stderr output)");
        // A port that accepts wins over everything; a live silent one times out.
        let ok = wait_ready_with(
            || true,
            || false,
            String::new,
            Duration::from_secs(1),
            Duration::ZERO,
        );
        assert_eq!(ok, Ready::Running);
        let slow = wait_ready_with(
            || false,
            || true,
            String::new,
            Duration::from_millis(20),
            Duration::from_millis(1),
        );
        assert_eq!(slow, Ready::TimedOut);
    }

    /// 3051-bn5c: a `podman wait` that returns at once (podman erred) while
    /// the forge still runs must not end the watch; only a gone forge does.
    /// macuahuitl 2026-12-22: the old rule removed a live lean-search.
    #[test]
    fn services_forge_watch_rearms_when_wait_returns_but_the_forge_runs() {
        use std::cell::Cell;
        let waits = Cell::new(0u32);
        let states = [
            ForgeState::Running,
            ForgeState::Unknown,
            ForgeState::Running,
            ForgeState::Gone,
        ];
        let i = Cell::new(0usize);
        watch_until_gone(
            || waits.set(waits.get() + 1),
            || {
                let s = states[i.get()];
                i.set(i.get() + 1);
                s
            },
            || false,
            Duration::ZERO,
        );
        assert_eq!(waits.get(), 4, "the watch ended before the forge was gone");
        // stopped ends it at once, with no wait.
        let w = Cell::new(0u32);
        watch_until_gone(
            || w.set(w.get() + 1),
            || ForgeState::Running,
            || true,
            Duration::ZERO,
        );
        assert_eq!(w.get(), 0);
        // The inspect answers.
        assert_eq!(forge_state_from(true, "true\n", ""), ForgeState::Running);
        assert_eq!(forge_state_from(true, "false\n", ""), ForgeState::Gone);
        assert_eq!(
            forge_state_from(false, "", "Error: no such container tillandsias-x-forge"),
            ForgeState::Gone
        );
        assert_eq!(
            forge_state_from(false, "", "Error: cannot connect to Podman"),
            ForgeState::Unknown
        );
    }

    /// 3060-g5bw: the endpoint table is the only code path. A row whose
    /// container is not running adds no variable and no error; a running one
    /// adds http://<ip>:<port>, in table order.
    #[test]
    fn an_endpoint_row_yields_a_url_only_when_its_container_runs() {
        let table = [
            Endpoint {
                container: "c-up",
                port: 8080,
                var: "T_UP_URL",
            },
            Endpoint {
                container: "c-down",
                port: 9090,
                var: "T_DOWN_URL",
            },
            Endpoint {
                container: "c-up-too",
                port: 7070,
                var: "T_UP_TOO_URL",
            },
        ];
        let ip_of = |c: &str| match c {
            "c-up" => Some("10.0.42.40".parse().unwrap()),
            "c-up-too" => Some("10.0.42.41".parse().unwrap()),
            _ => None,
        };
        assert_eq!(
            endpoint_env_args_from(&table, &ip_of),
            [
                "--env",
                "T_UP_URL=http://10.0.42.40:8080",
                "--env",
                "T_UP_TOO_URL=http://10.0.42.41:7070"
            ]
        );
        assert!(endpoint_env_args_from(&table, &|_: &str| None).is_empty());
        // The production table is that path too: the two variables of 3054.
        let all = endpoint_env_args(&|_: &str| Some("10.0.42.9".parse().unwrap()));
        assert_eq!(
            all,
            [
                "--env",
                "TILLANDSIAS_INFERENCE_URL=http://10.0.42.9:13305",
                "--env",
                "TILLANDSIAS_PROXY_URL=http://10.0.42.9:3128"
            ]
        );
    }

    /// 3054-bviw: a service gets the enclave endpoints as IP URLs, so a
    /// crt-static binary never resolves `inference`; a stopped endpoint is
    /// left out rather than guessed.
    #[test]
    fn services_get_enclave_endpoints_as_ip_urls() {
        let ip_of = |c: &str| match c {
            "tillandsias-inference" => Some("10.0.42.28".parse().unwrap()),
            _ => None,
        };
        let env = endpoint_env_args(&ip_of);
        assert_eq!(
            env,
            ["--env", "TILLANDSIAS_INFERENCE_URL=http://10.0.42.28:13305"]
        );
        let v6 = endpoint_env_args(&|c: &str| {
            (c == "tillandsias-proxy").then(|| "fd00::7".parse().unwrap())
        });
        assert_eq!(v6, ["--env", "TILLANDSIAS_PROXY_URL=http://[fd00::7]:3128"]);
        // The variables reach the container: they sit before the image.
        let a = build_run_args(
            &lean_search(),
            "demo",
            "src-vol",
            "cache-vol",
            "0123456789abcdef",
            &env,
        );
        let image = a
            .iter()
            .position(|x| x.starts_with("localhost/tillandsias-lean"))
            .expect("image");
        let var = a
            .iter()
            .position(|x| x.starts_with("TILLANDSIAS_INFERENCE_URL="))
            .expect("var");
        assert!(var < image, "{a:?}");
    }

    /// 3052-6fdg: a service whose container was removed is created again;
    /// the old supervisor gave up and forgot it, so status said stopped.
    #[test]
    fn services_supervisor_recreates_a_removed_container() {
        use std::cell::Cell;
        let created = Cell::new(0u32);
        let r = revive(
            || false,
            || Some(false),
            || {
                created.set(created.get() + 1);
                true
            },
        );
        assert_eq!((r, created.get()), (Revive::Recreated, 1));
        // A stopped container is only started.
        let c = Cell::new(0u32);
        let r = revive(
            || true,
            || panic!("no inspect when start works"),
            || {
                c.set(1);
                true
            },
        );
        assert_eq!((r, c.get()), (Revive::Started, 0));
        // podman unreadable, or the container still there: create nothing.
        for exists in [None, Some(true)] {
            let c = Cell::new(0u32);
            let r = revive(
                || false,
                || exists,
                || {
                    c.set(1);
                    true
                },
            );
            assert_eq!((r, c.get()), (Revive::Failed, 0), "{exists:?}");
        }
        // A create that fails is a failure, retried by the supervisor.
        assert_eq!(revive(|| false, || Some(false), || false), Revive::Failed);
    }

    #[test]
    fn services_restart_backs_off_and_the_probe_targets_the_port() {
        let secs: Vec<u64> = (0..8).map(|n| restart_pause(n).as_secs()).collect();
        assert_eq!(secs, [5, 10, 20, 40, 80, 160, 300, 300]);
        assert_eq!(
            probe_args("c", 7701)[2..],
            ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/7701"]
        );
    }

    /// Admission is the one-shot rule: 16 GiB does not fit a 14 GiB host.
    #[test]
    fn services_are_admitted_by_host_memory() {
        const GIB: u64 = 1 << 30;
        let need = u64::from(lean_search().memory_mib) << 20;
        assert!(!crate::toolchain_exec::one_shot_fits(
            need,
            11 * GIB,
            0,
            14 * GIB
        ));
        assert!(crate::toolchain_exec::one_shot_fits(
            need,
            40 * GIB,
            0,
            64 * GIB
        ));
    }
}
