// @trace spec:local-web-preview, order:1637-5765
//
// toolchain_exec.rs — run an opt-in toolchain (Flutter) for a live forge lane in
// a SIBLING container, streamed back over the lane's own MCP socket.
//
// WHY A SIBLING. The Flutter SDK is 2.5 GB unpacked (measured 2026-10-14,
// plan/evidence/1637-5765-flutter-host-measurement-2026-10-14/). Baking it into
// the forge image makes every user pay for it; installing it per project into
// the cache volume costs 2.5 GB per project. One shared image, built on the
// first `flutter` call, costs it once and only for users who ask.
//
// THE TWO ENTRY POINTS, both reached from the forge's `flutter` shim:
//
//   tools/call toolchain_prepare {toolchain, force?}   request/response, never
//       blocks: {state: ready|preparing|failed, retry_after_s?, step?, total?,
//       elapsed_s?, reason?}. The first call starts the image build on a
//       detached thread; later calls report its progress from the build log.
//       A multi-minute build is therefore never a silent hang (1660-kuaa
//       class). After a failed build the failure marker (1776-brk3) answers:
//       busy with retry_after_s until the automatic retry, failed once none is
//       left, and no build thread in between; force: true retries now
//       (1776-v1t4).
//
//   tillandsias/exec {toolchain, argv, cwd, tty, rows, cols}   STREAMING:
//       after a one-line JSON-RPC result the connection carries NDJSON frames
//       until the command exits. Up (shim -> host):
//           {"in": "<base64>"}  {"eof": true}  {"sig": "INT"|"TERM"|"HUP"}
//           {"winch": [rows, cols]}
//       Down (host -> shim):
//           {"out": "<base64>", "fd": 1|2}  {"exit": <code>}
//           {"hb": 1} every heartbeat_s (in the result) while the program runs;
//       the shim calls four missed beats a silent host (2069-f58n).
//       A tty session merges stdout/stderr on fd 1 through a host pty, so
//       Ctrl-C and `r`/`R` reach `flutter run` as bytes; a non-tty session
//       keeps the streams apart and forwards signals to podman, whose
//       sig-proxy hands them to the container.
//
// LIFETIME. The container runs `--rm` and belongs to the connection: when the
// shim disconnects (the forge exited, or the agent's process died) the host
// stops podman, which removes the container. Nothing outlives the lane.
//
// CONFINEMENT. Only the lane that accepted the connection is served (listener
// attribution, order 505). The project root and the cache volume are read from
// that lane's LIVE forge, never from the request; `cwd` is a relative path the
// host checks before it is joined to the project root. The image, its network
// (the internal enclave, egress only through the proxy) and every podman flag
// are chosen here; the request supplies only flutter's own argv.

use base64::Engine as _;
use serde_json::{Value, json};
use std::io::{BufRead, Read, Write};
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::process::{Child, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// The toolchains this module can run. Closed: a name is an image this crate
/// builds, never a request-chosen image.
const TOOLCHAINS: &[&str] = &["flutter", "lean", "blender"];

/// 3037-sp91: the blender image serves one program, Blender as a Python
/// module (the bpy wheel) on the interpreter it needs. The request names it as
/// argv[0]; like lean, this keeps requests to the front door and is not the
/// confinement (a script runs arbitrary Python): the container is.
const BLENDER_PROGRAMS: &[&str] = &["blender-python"];

/// 2959-c7x8: the programs the lean image serves. The request names one as
/// argv[0]; the image's entry (tillandsias-lean) prepares the caches, then
/// execs it. This list keeps requests to the image's own front doors; it is
/// NOT the confinement: `lake env <anything>` and a lakefile both run
/// arbitrary programs. The container is the boundary (no capabilities, the
/// enclave network, only this project's own volumes).
const LEAN_PROGRAMS: &[&str] = &["lean", "lake", "elan", "lean-lsp-mcp"];

/// 2959-c7x8: NOTHING Lean is shared between projects (coordinator rulings on
/// doris's reviews of #2570, integrity). A shared, writable elan home would
/// let one project replace the `lean` that checks another's proofs. Mathlib's
/// downloaded .ltar files are named by a hash of their INPUTS and trusted by
/// name (Cache/IO.lean filterExists), so a shared download cache would let
/// one project plant a compiled module another unpacks unchecked. Both live
/// on the project's own cache volume; the cost is ~0.48 GB of downloads per
/// project.
const LEAN_PROJECT_DIR: &str = "/home/forge/.cache/tillandsias-project/lean";
/// Default cap on a project's Mathlib download cache; `[forge] lean_cache_cap_gb`.
/// One revision is ~0.48 GB (measured), so 5 GB keeps about ten.
pub(crate) const LEAN_CACHE_CAP_GB_DEFAULT: u32 = 5;
/// lean-lsp-mcp's tools that call web services. Off: proof goals never leave
/// the enclave (operator decision 2026-12-19).
const LEAN_MCP_REMOTE_TOOLS: &str =
    "lean_leansearch,lean_loogle,lean_leanfinder,lean_hammer_premise";

/// Where the forge mounts its tool cache; PUB_CACHE lives under it
/// (lib-common.sh: PROJECT_CACHE=/home/forge/.cache/tillandsias-project).
const FORGE_CACHE_DIR: &str = "/home/forge/.cache/tillandsias-project";

const MAX_ARGS: usize = 256;
const MAX_ARG_BYTES: usize = 4096;
/// Bytes per output frame before base64; keeps each NDJSON line far below the
/// socket's 4 MiB line cap.
const OUT_CHUNK: usize = 32 * 1024;

pub(crate) fn image_tag(toolchain: &str) -> String {
    crate::versioned_image_tag(toolchain, crate::VERSION.trim())
}

fn known_toolchain(params: &Value) -> Result<&'static str, String> {
    let name = params["toolchain"].as_str().unwrap_or("");
    TOOLCHAINS
        .iter()
        .copied()
        .find(|t| *t == name)
        .ok_or_else(|| {
            "invalid_toolchain: expected \"flutter\", \"lean\" or \"blender\"".to_string()
        })
}

// ── toolchain_prepare ─────────────────────────────────────────────────────

/// One build at a time per toolchain, owned by this process. The image lock in
/// ensure_image_exists still serialises builds across processes.
struct Preparing {
    started: Instant,
    outcome: Option<Result<(), String>>,
}

/// 2959-c7x8 (doris review of #2570): one slot PER TOOLCHAIN. With one shared
/// slot, lean answered "preparing" while only flutter was building, and took
/// flutter's failure reason as its own.
pub(crate) struct PrepareSlots {
    flutter: Mutex<Option<Preparing>>,
    lean: Mutex<Option<Preparing>>,
    blender: Mutex<Option<Preparing>>,
}

impl PrepareSlots {
    pub(crate) const fn new() -> Self {
        Self {
            flutter: Mutex::new(None),
            lean: Mutex::new(None),
            blender: Mutex::new(None),
        }
    }
    fn get(&self, toolchain: &str) -> &Mutex<Option<Preparing>> {
        match toolchain {
            "lean" => &self.lean,
            "blender" => &self.blender,
            _ => &self.flutter,
        }
    }
}

static PREPARING: PrepareSlots = PrepareSlots::new();

pub(crate) fn image_present(tag: &str) -> Result<bool, String> {
    let out = crate::podman_command()
        .args(["image", "exists", tag])
        .output_bounded(Duration::from_secs(10))
        .map_err(|_| "runtime_unavailable: podman did not answer (image exists)".to_string())?;
    Ok(out.status.success())
}

/// 3047-9htp: the source digest an image was built from (its
/// `io.tillandsias.image.source-digest` label); `None` when podman has no such
/// image or the image carries no label.
fn image_source_digest(tag: &str) -> Option<String> {
    let format = format!(
        "{{{{index .Labels \"{}\"}}}}",
        tillandsias_core::image_builder::SOURCE_DIGEST_LABEL
    );
    let out = crate::podman_command()
        .args(["image", "inspect", "--format", &format, tag])
        .output_bounded(Duration::from_secs(10))
        .ok()?;
    let label = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (out.status.success() && !label.is_empty() && label != "<no value>").then_some(label)
}

/// 3047-9htp: whether a present image is the one the current context builds.
/// A context whose digest cannot be computed keeps the old answer (current);
/// an image with no readable label is stale.
fn image_is_current(image_digest: Option<&str>, context_digest: Option<&str>) -> bool {
    match context_digest {
        None => true,
        Some(want) => image_digest == Some(want),
    }
}

/// 3047-9htp: the toolchain's image exists AND was built from the current
/// embedded context (a Containerfile change within one VERSION makes it stale).
pub(crate) fn image_ready(toolchain: &str, debug: bool) -> Result<bool, String> {
    let tag = image_tag(toolchain);
    if !image_present(&tag)? {
        return Ok(false);
    }
    let host = LiveHost { debug };
    Ok(image_is_current(
        host.image_source_digest(&tag).as_deref(),
        host.current_digest(toolchain).as_deref(),
    ))
}

/// What prepare does next, decided from the failure marker an earlier build
/// left (1776-brk3), so a failed build is never respawned on every call
/// (1776-v1t4).
#[derive(Debug, Clone, PartialEq, Eq)]
enum PrepareAction {
    /// Start the build on its thread.
    Build,
    /// A failed build waits for its automatic retry. The operator's ruling
    /// (2026-10-17): the agent is told "busy, try again in N", not an error,
    /// and nothing tells it about retries.
    Busy { retry_after_s: u64 },
    /// Declared failed: no automatic retry is left.
    Failed(String),
}

fn prepare_action(
    marker: Option<&crate::image_ensure_marker::FailureMarker>,
    current_digest: Option<&str>,
    force: bool,
    now: u64,
) -> PrepareAction {
    use crate::image_ensure_marker::Breaker;
    let Some(m) = marker else {
        return PrepareAction::Build;
    };
    if force {
        return PrepareAction::Build;
    }
    // Inputs that cannot be read now are judged as the marker's own.
    let digest = current_digest.unwrap_or(&m.source_digest);
    match crate::image_ensure_marker::decide(Some(m), digest) {
        Breaker::Proceed | Breaker::InputsChanged => PrepareAction::Build,
        Breaker::Refuse => PrepareAction::Failed(crate::image_ensure_marker::refusal(m, now)),
        // A background retry is scheduled (1776-brk3). Until it is due the
        // agent is told busy; once it is due and the marker still stands, the
        // ensure that scheduled it is gone, so prepare resumes the budget (the
        // image lock keeps a live retry and this one from both building).
        Breaker::Resume => match m.next_retry_at {
            Some(t) if now < t => PrepareAction::Busy {
                retry_after_s: crate::image_ensure_marker::busy_retry_after_secs(m, now)
                    .unwrap_or(1),
            },
            _ => PrepareAction::Build,
        },
    }
}

/// What prepare needs from the host; the tests fake it.
trait PrepareHost {
    fn image_present(&self, tag: &str) -> Result<bool, String>;
    /// 3047-9htp: the source digest the present image was built from.
    fn image_source_digest(&self, tag: &str) -> Option<String>;
    fn marker(&self, toolchain: &str) -> Option<crate::image_ensure_marker::FailureMarker>;
    fn clear_marker(&self, toolchain: &str);
    fn current_digest(&self, toolchain: &str) -> Option<String>;
    /// Start the build; `done` is called with its outcome.
    fn spawn_build(
        &self,
        toolchain: &'static str,
        tag: String,
        done: Box<dyn FnOnce(Result<(), String>) + Send>,
    );
}

struct LiveHost {
    debug: bool,
}

impl PrepareHost for LiveHost {
    fn image_present(&self, tag: &str) -> Result<bool, String> {
        image_present(tag)
    }
    fn image_source_digest(&self, tag: &str) -> Option<String> {
        image_source_digest(tag)
    }
    fn marker(&self, toolchain: &str) -> Option<crate::image_ensure_marker::FailureMarker> {
        crate::image_ensure_marker_dir()
            .and_then(|d| crate::image_ensure_marker::load(&d, toolchain))
    }
    fn clear_marker(&self, toolchain: &str) {
        if let Some(d) = crate::image_ensure_marker_dir() {
            let _ = crate::image_ensure_marker::clear(&d, toolchain);
        }
    }
    fn current_digest(&self, toolchain: &str) -> Option<String> {
        let version = crate::VERSION.trim();
        let root = crate::resolve_runtime_asset_root(version, self.debug).ok()?;
        crate::ensure_image_identity(&root, toolchain, version)
            .ok()
            .map(|(identity, _)| identity.source_digest)
    }
    fn spawn_build(
        &self,
        toolchain: &'static str,
        tag: String,
        done: Box<dyn FnOnce(Result<(), String>) + Send>,
    ) {
        let debug = self.debug;
        std::thread::spawn(move || {
            done(
                crate::resolve_runtime_asset_root(crate::VERSION.trim(), debug)
                    .and_then(|root| crate::ensure_image_exists(&root, toolchain, &tag, debug)),
            )
        });
    }
}

/// Non-blocking: start the image build if needed and report where it is.
/// `force: true` clears a failed build's marker and builds now.
pub(crate) fn prepare(params: &Value, debug: bool) -> Value {
    prepare_with(
        params,
        &LiveHost { debug },
        &PREPARING,
        crate::unix_now_secs(),
    )
}

fn prepare_with(
    params: &Value,
    host: &dyn PrepareHost,
    slots: &'static PrepareSlots,
    now: u64,
) -> Value {
    let toolchain = match known_toolchain(params) {
        Ok(t) => t,
        Err(reason) => return json!({"state": "failed", "reason": reason}),
    };
    let preparing = slots.get(toolchain);
    let force = params["force"].as_bool() == Some(true);
    let tag = image_tag(toolchain);
    let mut slot = preparing.lock().unwrap_or_else(|p| p.into_inner());
    match host.image_present(&tag) {
        // 3047-9htp: ready only if it was built from the current context; a
        // stale one is rebuilt below (the ensure path rebuilds on a label
        // mismatch).
        Ok(true)
            if image_is_current(
                host.image_source_digest(&tag).as_deref(),
                host.current_digest(toolchain).as_deref(),
            ) =>
        {
            *slot = None;
            return json!({"state": "ready", "image": tag});
        }
        Ok(_) => {}
        Err(reason) => return json!({"state": "failed", "reason": reason}),
    }
    let marker = host.marker(toolchain);
    if let Some(p) = slot.as_ref() {
        match &p.outcome {
            // In flight.
            None => return preparing_reply(toolchain, p.started.elapsed().as_secs()),
            // A failure that left no marker (a full store refuses before it
            // builds, and records none): say it once, as before.
            Some(Err(reason)) if marker.is_none() && !force => {
                let reason = reason.clone();
                *slot = None;
                return json!({"state": "failed", "reason": reason});
            }
            // Finished: the marker, if any, decides what comes next.
            Some(_) => *slot = None,
        }
    }
    let digest = marker.as_ref().and_then(|_| host.current_digest(toolchain));
    match prepare_action(marker.as_ref(), digest.as_deref(), force, now) {
        PrepareAction::Busy { retry_after_s } => {
            return json!({
                "state": "preparing",
                "toolchain": toolchain,
                "retry_after_s": retry_after_s,
                "message": format!(
                    "{toolchain} is not ready yet: its toolchain image is still being prepared; try again in {} min; {}",
                    retry_after_s.div_ceil(60),
                    tillandsias_browser_mcp::server::wait_advice(retry_after_s, "toolchain.prepare")
                ),
            });
        }
        PrepareAction::Failed(reason) => return json!({"state": "failed", "reason": reason}),
        PrepareAction::Build => {}
    }
    if force && marker.is_some() {
        host.clear_marker(toolchain);
    }
    *slot = Some(Preparing {
        started: Instant::now(),
        outcome: None,
    });
    // Released before the spawn: the build's completion takes this lock, and
    // a build that ends at once must not wait on its own caller.
    drop(slot);
    host.spawn_build(
        toolchain,
        tag,
        Box::new(move |result| {
            let mut slot = preparing.lock().unwrap_or_else(|p| p.into_inner());
            if let Some(p) = slot.as_mut() {
                p.outcome = Some(result.map_err(|e| {
                    // A named refusal (a full store) is the agent's to act on.
                    if e.starts_with("refused:") {
                        e
                    } else {
                        "runtime_unavailable: the toolchain image build failed on the host; see the tray log"
                            .to_string()
                    }
                }));
            }
        }),
    );
    preparing_reply(toolchain, 0)
}

/// How often a caller polls while a build runs (the browser.open
/// "preparing" reply's interval, 1776-pr0g).
const PREPARING_RETRY_AFTER_S: u64 = tillandsias_browser_mcp::server::PREPARING_RETRY_AFTER_S;

fn preparing_reply(toolchain: &str, elapsed: u64) -> Value {
    let mut answer = json!({
        "state": "preparing",
        "toolchain": toolchain,
        "elapsed_s": elapsed,
        "retry_after_s": PREPARING_RETRY_AFTER_S,
        "message": format!("Preparing {toolchain} (one time, a few minutes): building the shared toolchain image; {}",
            tillandsias_browser_mcp::server::wait_advice(PREPARING_RETRY_AFTER_S, "toolchain.prepare")),
    });
    // 1776-pr0g: the one parser every on-demand image uses.
    if let Some((step, total, what)) = crate::image_build_progress::image_build_progress(toolchain)
    {
        answer["step"] = json!(step);
        answer["total"] = json!(total);
        answer["doing"] = json!(what);
    } else {
        answer["doing"] = json!(crate::image_build_progress::STEP_UNKNOWN);
    }
    answer
}

// ── tillandsias/exec ──────────────────────────────────────────────────────

/// A validated exec request. Everything podman sees comes from here or from
/// the live forge, never straight from the request.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ExecRequest {
    pub toolchain: &'static str,
    pub argv: Vec<String>,
    pub cwd: String,
    /// 2017-flwt: `cwd` is relative to the project checkout, or (cache) to the
    /// forge's persistent project cache, where only `worktrees/<name>/...`
    /// is accepted.
    pub cwd_in_cache: bool,
    pub tty: bool,
    pub rows: u16,
    pub cols: u16,
    /// 3023-hik5: the lean session's memory request.
    pub memory: LeanMemory,
    /// Whether a blender session gets the graphics card. A script that only
    /// joins pictures or builds a scene says no, and then waits for nobody.
    /// `None` is a client from before this setting: it cannot say no, so it
    /// still gets a session without the card where there is none to give.
    pub gpu: Option<bool>,
    /// The GPU memory it will use, when it says.
    pub gpu_need: Option<u64>,
}

/// 3023-hik5: how much memory a lean session asks for. A queued heavy job
/// (the forge front passes the queue's class) or an explicit request may go
/// past the 16 GiB default, never past three quarters of the host.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LeanMemory {
    Normal,
    Heavy,
    Mib(u64),
}

/// `cwd` is relative to the project root: no absolute path, no `..`, no empty
/// or `.` component, no NUL. The empty string is the root itself.
fn safe_cwd(cwd: &str) -> Result<String, String> {
    if cwd.is_empty() || cwd == "." {
        return Ok(String::new());
    }
    let ok = !cwd.starts_with('/')
        && !cwd.contains('\0')
        && cwd
            .trim_end_matches('/')
            .split('/')
            .all(|c| !c.is_empty() && c != "." && c != "..");
    if ok {
        Ok(cwd.trim_end_matches('/').to_string())
    } else {
        Err("invalid_cwd: expected a path relative to the project root, without '..'".into())
    }
}

pub(crate) fn parse_exec(params: &Value) -> Result<ExecRequest, String> {
    let toolchain = known_toolchain(params)?;
    let argv = params["argv"]
        .as_array()
        .ok_or("invalid_argv: expected an array of strings")?;
    if argv.len() > MAX_ARGS {
        return Err(format!("invalid_argv: at most {MAX_ARGS} arguments"));
    }
    let argv = argv
        .iter()
        .map(|a| {
            a.as_str()
                .filter(|s| s.len() <= MAX_ARG_BYTES && !s.contains('\0'))
                .map(str::to_string)
                .ok_or_else(|| {
                    format!("invalid_argv: each argument a string of at most {MAX_ARG_BYTES} bytes")
                })
        })
        .collect::<Result<Vec<_>, _>>()?;
    if toolchain == "lean"
        && !LEAN_PROGRAMS.contains(&argv.first().map(String::as_str).unwrap_or(""))
    {
        return Err(
            "invalid_argv: the lean toolchain runs lean, lake, elan or lean-lsp-mcp as argv[0]"
                .into(),
        );
    }
    if toolchain == "blender"
        && !BLENDER_PROGRAMS.contains(&argv.first().map(String::as_str).unwrap_or(""))
    {
        return Err("invalid_argv: the blender toolchain runs blender-python as argv[0]".into());
    }
    let cwd = safe_cwd(params["cwd"].as_str().unwrap_or(""))?;
    // 2017-flwt: a git worktree on the disk-backed project cache, so a forge
    // need not put every worktree on the small source tmpfs. Only under
    // `worktrees/`: the rest of the cache is tool state, not source.
    let cwd_in_cache = match params["cwd_root"].as_str().unwrap_or("project") {
        "project" => false,
        "cache" => {
            let mut parts = cwd.split('/');
            if parts.next() != Some("worktrees") || parts.next().is_none() {
                return Err(
                    "invalid_cwd: a cache cwd must be under worktrees/<name> in the project cache"
                        .into(),
                );
            }
            true
        }
        _ => return Err("invalid_cwd_root: expected \"project\" or \"cache\"".into()),
    };
    let dim = |key: &str, default: u16| {
        params[key]
            .as_u64()
            .and_then(|v| u16::try_from(v).ok())
            .filter(|v| *v > 0)
            .unwrap_or(default)
    };
    Ok(ExecRequest {
        toolchain,
        argv,
        cwd,
        cwd_in_cache,
        tty: params["tty"].as_bool().unwrap_or(false),
        rows: dim("rows", 24),
        cols: dim("cols", 80),
        memory: parse_lean_memory(params)?,
        gpu: params["gpu"].as_bool(),
        gpu_need: params["gpu_need_mib"]
            .as_u64()
            .filter(|m| (1..=1 << 20).contains(m))
            .map(|m| m << 20),
    })
}

/// 3023-hik5: `memory_mib` (a positive integer) wins over `memory_class`
/// ("heavy"; anything else is the default).
fn parse_lean_memory(params: &Value) -> Result<LeanMemory, String> {
    if !params["memory_mib"].is_null() {
        return params["memory_mib"]
            .as_u64()
            .filter(|m| *m > 0)
            .map(LeanMemory::Mib)
            .ok_or_else(|| "invalid_memory_mib: expected a positive integer".into());
    }
    Ok(match params["memory_class"].as_str() {
        Some("heavy") => LeanMemory::Heavy,
        _ => LeanMemory::Normal,
    })
}

/// The port a routed dev server listens on INSIDE its own container. Every
/// session has its own network namespace, so a fixed port never collides; the
/// router, not the agent, maps a hostname to it.
const DEV_SERVER_PORT: u16 = 8080;

/// `flutter run -d web-server …` serves the app for a browser and hot-reloads
/// into it. Such a session is routed: its listen flags are the host's
/// (all interfaces, DEV_SERVER_PORT), any the agent passed are replaced.
/// CanvasKit is served from the SDK (`--no-web-resources-cdn`): a browser.open
/// window resolves only its project's hosts, so the default gstatic CDN load
/// fails and the app never starts (measured 2026-10-14, 1637-5765).
/// Returns the rewritten argv, or None for any other command.
pub(crate) fn dev_server_argv(argv: &[String]) -> Option<Vec<String>> {
    if argv.first().map(String::as_str) != Some("run") {
        return None;
    }
    let mut web_server = false;
    let mut out = Vec::with_capacity(argv.len() + 2);
    let mut i = 0;
    while i < argv.len() {
        let a = &argv[i];
        let device = if a == "-d" || a == "--device-id" {
            argv.get(i + 1).map(String::as_str)
        } else {
            a.strip_prefix("--device-id=")
                .or_else(|| a.strip_prefix("-d").filter(|v| !v.is_empty()))
        };
        if device == Some("web-server") {
            web_server = true;
        }
        if a == "--web-hostname" || a == "--web-port" {
            i += 2;
            continue;
        }
        if a.starts_with("--web-hostname=")
            || a.starts_with("--web-port=")
            || a == "--web-resources-cdn"
            || a == "--no-web-resources-cdn"
        {
            i += 1;
            continue;
        }
        out.push(a.clone());
        i += 1;
    }
    if !web_server {
        return None;
    }
    out.push("--web-hostname=0.0.0.0".into());
    out.push(format!("--web-port={DEV_SERVER_PORT}"));
    out.push("--no-web-resources-cdn".into());
    Some(out)
}

/// `flutter build web` bakes the CanvasKit/font source into the bundle, and a
/// stock build loads them from gstatic, which the project-only network of a
/// browser.open window and the managed preview refuse, so the app never starts
/// (1788-qlwq slice 12, kumbia-kombat FORGE_DIAGNOSTICS.md 2026-10-18). The
/// default becomes `--no-web-resources-cdn`; unlike the dev server, a CDN flag
/// the caller chose is kept, because a built bundle may be deployed where the
/// CDN is reachable. Returns the rewritten argv, or None to leave it alone.
pub(crate) fn web_build_argv(argv: &[String]) -> Option<Vec<String>> {
    let mut words = argv.iter().filter(|a| !a.starts_with('-'));
    if words.next().map(String::as_str) != Some("build")
        || words.next().map(String::as_str) != Some("web")
    {
        return None;
    }
    if argv
        .iter()
        .any(|a| a == "--web-resources-cdn" || a == "--no-web-resources-cdn")
    {
        return None;
    }
    let mut out = argv.to_vec();
    out.push("--no-web-resources-cdn".into());
    Some(out)
}

/// The forge's tool-cache volume, read from the LIVE forge's mounts.
pub(crate) fn forge_cache_volume(forge_id: &str) -> Result<String, String> {
    let out = crate::podman_command()
        .args(["inspect", "--type", "container", forge_id])
        .output_bounded(Duration::from_secs(10))
        .map_err(|_| "runtime_unavailable: podman did not answer (inspect)".to_string())?;
    let rows: Vec<Value> = serde_json::from_slice(&out.stdout)
        .map_err(|_| "live_worktree_unavailable: invalid forge inspect".to_string())?;
    rows.first()
        .and_then(|r| r["Mounts"].as_array())
        .into_iter()
        .flatten()
        .find(|m| m["Destination"] == FORGE_CACHE_DIR && m["Type"] == "volume")
        .and_then(|m| m["Name"].as_str())
        .map(str::to_string)
        .ok_or_else(|| "live_worktree_unavailable: forge has no tool cache volume".into())
}

/// The podman argv for one session. Pure, so the confinement is unit-tested.
pub(crate) fn build_exec_args(
    req: &ExecRequest,
    project: &str,
    name: &str,
    source_volume: &str,
    cache_volume: &str,
    forge_id: &str,
    proxy_env: &[String],
) -> Vec<String> {
    let guest_root = format!("/home/forge/src/{project}");
    let workdir = session_workdir(req, project);
    let mut args: Vec<String> = vec![
        "run".into(),
        "--rm".into(),
        "--interactive".into(),
        "--name".into(),
        name.into(),
        "--network".into(),
        crate::ENCLAVE_NET.into(),
        "--cap-drop=ALL".into(),
        "--security-opt=no-new-privileges".into(),
        "--security-opt=label=disable".into(),
        "--userns=keep-id".into(),
        "--pids-limit=1024".into(),
        "--label".into(),
        format!("tillandsias.toolchain={}", req.toolchain),
        "--label".into(),
        format!("tillandsias.toolchain.forge={forge_id}"),
        // The forge's own project directory, read-write, at the forge's path,
        // so paths in flutter's output mean the same thing in the forge.
        "--mount".into(),
        format!("type=volume,source={source_volume},target={guest_root},volume-subpath={project}"),
        // The forge's tool cache: PUB_CACHE (217 MB measured) stays on disk,
        // never on the RAM project volume.
        "--mount".into(),
        format!("type=volume,source={cache_volume},target={FORGE_CACHE_DIR}"),
        "--env".into(),
        format!("PUB_CACHE={FORGE_CACHE_DIR}/pub"),
        "--workdir".into(),
        workdir,
    ];
    if req.toolchain == "lean" {
        args.extend(lean_args(
            lean_cache_cap_gb(),
            &lean_memory_for(host_mem_total_bytes(), req.memory),
        ));
    }
    if req.tty {
        args.push("--tty".into());
        args.push("--env".into());
        args.push("TERM=xterm-256color".into());
    }
    args.extend(proxy_env.iter().cloned());
    args.push(image_tag(req.toolchain));
    // lean: the image's entry, then the program the request named (argv[0],
    // checked against LEAN_PROGRAMS by parse_exec).
    // blender: argv[0] is the program itself (checked against BLENDER_PROGRAMS).
    match req.toolchain {
        "lean" => args.push("tillandsias-lean".into()),
        "blender" => {}
        other => args.push(other.into()),
    }
    args.extend(req.argv.iter().cloned());
    args
}

/// memo 2026-12-27 (Radeon 780M): what a blender session needs to render
/// Workbench and EEVEE on a WSL2 host's GPU, through Mesa's D3D12 OpenGL. Both
/// paths or nothing; neither exists on bare-metal Linux or in the macOS VM.
/// The whole `/usr/lib/wsl` tree, because the vendor's driver is in its
/// `drivers/` and without it Mesa falls back to software. No `/dev/dri` node:
/// Blender's headless EGL context did not need one.
pub(crate) fn blender_gpu_args(dxg_present: bool, wsl_tree_present: bool) -> Vec<String> {
    if !(dxg_present && wsl_tree_present) {
        return Vec::new();
    }
    [
        "--device=/dev/dxg",
        "--volume=/usr/lib/wsl:/usr/lib/wsl:ro",
        "--env=LD_LIBRARY_PATH=/usr/lib/wsl/lib",
        "--env=GALLIUM_DRIVER=d3d12",
    ]
    .map(String::from)
    .to_vec()
}

/// The podman options for a card, and what the caller is told about it.
type GivenCard = (Vec<String>, Option<String>);

/// 3115-jwkn, 3123-4nhd: what gives one blender session a graphics card, and what
/// its caller is told; or why nothing does. In order:
///  1 a WSL2 host's D3D12 path, alone, also with an NVIDIA card: the two must
///    not mix, because `GALLIUM_DRIVER` and the CDI libraries select different
///    drivers;
///  2 NVIDIA through CDI;
///  3 one other card's render node, a discrete card first.
///
/// `attach` starts a container with the NVIDIA device once: some hosts refuse it
/// under keep-id (2284-p6is). `prove` answers which driver Blender gets from a
/// node; its outer error ends the session, its inner one tries the next node.
fn blender_gpu(
    wsl: Vec<String>,
    has_cdi: bool,
    nodes: &crate::render_node::Nodes,
    attach: impl FnOnce() -> Result<(), String>,
    mut prove: impl FnMut(&crate::render_node::RenderNode) -> Result<Result<String, String>, Refused>,
) -> Result<Result<GivenCard, String>, Refused> {
    if !wsl.is_empty() {
        return Ok(Ok((wsl, None)));
    }
    let mut causes = Vec::new();
    if has_cdi {
        match attach() {
            Ok(()) => {
                let args = vec!["--device".into(), crate::gpu_fallback::CDI_GPU.into()];
                return Ok(Ok((args, None)));
            }
            Err(cause) => causes.push(format!(
                "podman could not give Blender this computer's NVIDIA card ({})",
                cause.trim()
            )),
        }
    }
    for node in &nodes.usable {
        match prove(node)? {
            Ok(renderer) => {
                let instead = causes.first().map(|c| format!("{c}; ")).unwrap_or_default();
                let said = format!(
                    "[tillandsias] {instead}Blender uses {renderer}, {}.{}",
                    node.name(),
                    crate::render_node::harmless_noise(&renderer)
                );
                return Ok(Ok((node.args(), Some(said))));
            }
            Err(cause) => causes.push(format!("{}: {}", node.name(), cause.trim())),
        }
    }
    if causes.is_empty() {
        causes.push(nodes.none_usable());
    }
    Ok(Err(causes.join("; ")))
}

/// The podman argv of one trial: this session's image and id mapping.
fn trial_args(image: &str, gpu: &[String], program: &[&str]) -> Vec<String> {
    let own = |s: &str| s.to_string();
    [
        "run",
        "--rm",
        "--network=none",
        "--cap-drop=ALL",
        "--security-opt=no-new-privileges",
        "--security-opt=label=disable",
        "--userns=keep-id",
    ]
    .into_iter()
    .map(own)
    .chain(gpu.iter().cloned())
    .chain([own(image)])
    .chain(program.iter().map(|s| own(s)))
    .collect()
}

/// One trial's stdout, or podman's last word.
fn trial(image: &str, gpu: &[String], program: &[&str]) -> Result<String, String> {
    let out = crate::podman_command()
        .args(trial_args(image, gpu, program))
        .output_bounded(Duration::from_secs(20))
        .map_err(|e| e.to_string())?;
    if out.status.success() {
        return Ok(String::from_utf8_lossy(&out.stdout).into_owned());
    }
    let err = String::from_utf8_lossy(&out.stderr);
    Err(err
        .lines()
        .map(str::trim)
        .rfind(|l| !l.is_empty())
        .unwrap_or("podman gave no reason")
        .to_string())
}

fn try_nvidia(image: &str) -> Result<(), String> {
    let cdi = ["--device".to_string(), crate::gpu_fallback::CDI_GPU.into()];
    trial(image, &cdi, &["true"]).map(drop)
}

/// The driver Blender really gets from this node (0.7 s).
fn try_node(image: &str, node: &crate::render_node::RenderNode) -> Result<String, String> {
    let program = ["blender-python", "-c", crate::render_node::PROBE];
    crate::render_node::probed(&trial(image, &node.args(), &program)?)
}

/// What a blender session is told while it waits for the card.
fn gpu_wait_notice(ahead: usize) -> String {
    format!(
        "[tillandsias] waiting for the graphics card: {ahead} job(s) ahead. One job uses it at a time, \
         because several at once can freeze this computer. A script that needs no GPU skips the wait \
         with TILLANDSIAS_GPU=0."
    )
}

fn gpu_room_notice(evicted: &[crate::gpu_queue::Evicted]) -> Option<String> {
    let names: Vec<_> = evicted.iter().map(|e| e.name.as_str()).collect();
    (!names.is_empty()).then(|| {
        format!(
            "[tillandsias] unloaded idle local models to make room on the graphics card: {}. \
             Each loads again on its next request.",
            names.join(", ")
        )
    })
}

/// EX_TEMPFAIL: not now, try again. Never 69, which the forge's front reads as
/// "no host toolchain" and answers by running the script without a GPU.
const TRY_LATER: i32 = 75;

fn gpu_memory_short(need: u64, free: u64) -> Refused {
    let gib = |b: u64| b as f64 / (1u64 << 30) as f64;
    Refused {
        code: TRY_LATER,
        why: format!(
            "runtime_busy: this session needs {:.1} GiB of graphics memory and {:.1} GiB is free, with no idle \
             model left to unload. A render that runs out can freeze this computer, so it was not started. \
             gpu.status lists the holders. Retry later, or set TILLANDSIAS_GPU_NEED_MIB when the job needs less.",
            gib(need),
            gib(free)
        ),
    }
}

/// EX_OSERR: the computer needs a restart; trying again does not help. Not 69,
/// for the reason above.
const DRIVER_FAULT: i32 = 71;

/// A session that did not decline the card has asked for it, so it is refused
/// rather than run slowly on the processor.
fn gpu_faulty(why: &str) -> Refused {
    Refused {
        code: DRIVER_FAULT,
        why: format!(
            "{why} This session was not started, and retrying does not help. \
             A script that needs no GPU runs with TILLANDSIAS_GPU=0."
        ),
    }
}

/// This session would have to draw in software. The forge's front uses the same
/// code when the host cannot run Blender at all, so that one number means it.
const NO_CARD: i32 = 72;

/// Rendering without a graphics card takes far too long to be of use, so a
/// session that asked for one is refused at once, never started slowly.
fn gpu_missing(cause: &str) -> Refused {
    Refused {
        code: NO_CARD,
        why: format!(
            "gpu_required: {cause}. This session was not started, because drawing in software is too slow. \
             A script that needs no GPU runs with TILLANDSIAS_GPU=0."
        ),
    }
}

/// What a session that did not get the card is told, or its refusal. Only a
/// client too old to say `TILLANDSIAS_GPU=0` goes on: refused, its scripts that
/// draw nothing would have no way to run.
fn without_card(must_have_gpu: bool, cause: &str) -> Result<String, Refused> {
    if must_have_gpu {
        return Err(gpu_missing(cause));
    }
    Ok(format!(
        "[tillandsias] {cause}; this session runs without it, so Blender draws in software."
    ))
}

/// Wait for one blender session's turn on the card. `talk` sends the caller a
/// message and answers whether it is still there.
fn gpu_turn(
    need: u64,
    talk: &mut dyn FnMut(Option<&str>) -> bool,
) -> Result<crate::gpu_queue::GpuTurn, Refused> {
    use crate::gpu_queue::{NoTurn, wait_for_gpu_while};
    let talk = std::cell::RefCell::new(talk);
    let turn = wait_for_gpu_while(
        Some(need),
        &mut |ahead| {
            (talk.borrow_mut())(Some(&gpu_wait_notice(ahead)));
        },
        &mut || (talk.borrow_mut())(None),
    );
    match turn {
        Ok(t) => {
            crate::imagegen_warm::release("a Blender session takes the GPU");
            Ok(t)
        }
        Err(NoTurn::GaveUp) => Err(Refused::cancelled()),
        Err(NoTurn::Fault(why)) => Err(gpu_faulty(&why)),
    }
}

/// With the turn held, make room on the card that `arbiter` measures.
fn gpu_room(
    arbiter: &crate::gpu_queue::Arbiter,
    need: u64,
    talk: &mut dyn FnMut(Option<&str>) -> bool,
) -> Result<(), Refused> {
    let evicted = arbiter
        .admit_render(need)
        .map_err(|free| gpu_memory_short(need, free))?;
    // Measuring asks the driver. One that hung just then gave no figure, which
    // reads like a host that cannot measure; it is not one to render on.
    if let Some(why) = crate::nvidia::fault() {
        return Err(gpu_faulty(&why));
    }
    if !talk(gpu_room_notice(&evicted).as_deref()) {
        return Err(Refused::cancelled());
    }
    Ok(())
}

/// The session is over, but is its container? Killing podman's client does not
/// end a render that hangs inside the driver. The next job must not get the
/// card then, so that is remembered as a driver fault before the turn ends.
/// Only a process still alive after SIGKILL proves it: podman may just be slow.
fn settle_gpu_container(name: &str) {
    let podman = |args: &[&str], secs| {
        crate::podman_command()
            .args(args)
            .output_bounded(Duration::from_secs(secs))
    };
    // Exit 1 is podman's "no such container"; anything else is not proof.
    let gone =
        || podman(&["container", "exists", name], 10).is_ok_and(|o| o.status.code() == Some(1));
    if gone() {
        return;
    }
    let main = podman(&["inspect", "--format", "{{.State.Pid}}", name], 10)
        .ok()
        .and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse().ok())
        .filter(|pid: &u32| *pid > 0)
        .and_then(|pid| Some((pid, process_start(pid)?)));
    let _ = podman(&["rm", "--force", "--time", "5", name], 30);
    if gone() {
        return;
    }
    if main.is_some_and(|(pid, start)| process_start(pid) == Some(start)) {
        crate::nvidia::remember(&format!(
            "gpu_driver_fault: {name} still holds the graphics card and cannot be stopped. \
             Save your work and restart the computer soon: the screen may freeze."
        ));
        tracing::error!(container = %name, "a GPU container cannot be stopped; no GPU job starts now");
    } else {
        tracing::warn!(container = %name, "podman did not confirm that a GPU container is gone; its process is");
    }
}

/// When a process started, in clock ticks since boot; with its id, that names
/// one process even after the id is used again. `None` when it is gone.
fn process_start(pid: u32) -> Option<u64> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // The name, in parentheses, may hold spaces; field 22 is 20th after it.
    let after = &stat[stat.rfind(')')? + 1..];
    after.split_whitespace().nth(19)?.parse().ok()
}

/// Podman options go before the image, never after it.
pub(crate) fn insert_before_image(args: &mut Vec<String>, image: &str, extra: Vec<String>) {
    if let Some(at) = args.iter().position(|a| a == image) {
        args.splice(at..at, extra);
    }
}

/// 2959-c7x8: the lean session's caches, all on the project's own durable
/// cache (already mounted by build_exec_args): toolchains (ELAN_HOME),
/// Mathlib's downloads (MATHLIB_CACHE_DIR) and .lake (lean-setup.lua links it
/// there), never the ~/src tmpfs and never another project's. The remote
/// premise search tools stay off whatever the image says.
pub(crate) fn lean_args(cap_gb: u32, memory: &str) -> Vec<String> {
    let mut a = vec![format!("--memory={memory}")];
    for kv in [
        format!("ELAN_HOME={LEAN_PROJECT_DIR}/elan"),
        format!("MATHLIB_CACHE_DIR={LEAN_PROJECT_DIR}/mathlib"),
        format!("TILLANDSIAS_LEAN_LAKE_DIR={LEAN_PROJECT_DIR}/lake"),
        format!("TILLANDSIAS_LEAN_CACHE_CAP_GB={cap_gb}"),
        format!("LEAN_MCP_DISABLED_TOOLS={LEAN_MCP_REMOTE_TOOLS}"),
    ] {
        a.push("--env".to_string());
        a.push(kv);
    }
    a
}

/// The session's working directory in the toolchain container.
fn session_workdir(req: &ExecRequest, project: &str) -> String {
    let guest_root = format!("/home/forge/src/{project}");
    if req.cwd_in_cache {
        format!("{FORGE_CACHE_DIR}/{}", req.cwd)
    } else if req.cwd.is_empty() {
        guest_root
    } else {
        format!("{guest_root}/{}", req.cwd)
    }
}

// 3025-9dji: ONE long-lived lean container per forge. Every lake/lean call
// used to start its own container, reloading Mathlib each time, and two
// starts timed out under load on macuahuitl (exit 69). A normal call now
// `podman exec`s into the forge's pool container, started on the first call
// and removed when the forge exits (a `podman wait` on the forge, no
// polling). A heavy call (3023-hik5: memory_class heavy or memory_mib)
// keeps a one-shot container sized for it, so the pool keeps today's cap.

/// A call that runs in the forge's shared lean container.
pub(crate) fn uses_lean_pool(req: &ExecRequest) -> bool {
    // 3030-wjgj: an explicit request (a queued job's declared ceiling) fits
    // the pool only when it is no larger than one pool slot.
    req.toolchain == "lean"
        && match req.memory {
            LeanMemory::Normal => true,
            LeanMemory::Mib(m) => m <= LEAN_POOL_CALL_MIB,
            LeanMemory::Heavy => false,
        }
}

/// The forge's lean pool container: one name per project and forge.
pub(crate) fn lean_pool_name(project: &str, forge_id: &str) -> String {
    let short: String = forge_id.chars().take(12).collect();
    format!("tillandsias-{project}-lean-pool-{short}")
}

/// `podman run` for the pool: the session's confinement, mounts and lean
/// environment (from [`build_exec_args`]), detached, idle until a call.
pub(crate) fn build_pool_start_args(
    req: &ExecRequest,
    project: &str,
    pool: &str,
    source_volume: &str,
    cache_volume: &str,
    forge_id: &str,
    proxy_env: &[String],
) -> Vec<String> {
    let idle = ExecRequest {
        argv: Vec::new(),
        cwd: String::new(),
        cwd_in_cache: false,
        tty: false,
        memory: LeanMemory::Normal,
        ..req.clone()
    };
    let mut args = build_exec_args(
        &idle,
        project,
        pool,
        source_volume,
        cache_volume,
        forge_id,
        proxy_env,
    );
    // 3045-em32: the pool holds several calls, so it gets the pool's memory,
    // not one session's.
    let pool_memory = format!("--memory={}", lean_pool_limit(host_mem_total_bytes()));
    for a in args.iter_mut() {
        if a.starts_with("--memory=") {
            *a = pool_memory.clone();
        }
    }
    // Detached instead of interactive; the entry is replaced by an idle
    // process, so the image's per-call setup runs in each exec.
    let entry = args.pop();
    debug_assert_eq!(entry.as_deref(), Some("tillandsias-lean"));
    let image = args.pop().unwrap_or_default();
    if let Some(i) = args.iter().position(|a| a == "--interactive") {
        args[i] = "--detach".into();
    }
    args.extend([
        "--label".into(),
        "tillandsias.toolchain.pool=lean".into(),
        "--entrypoint".into(),
        "sleep".into(),
        image,
        "infinity".into(),
    ]);
    args
}

/// `podman exec` of one call into the pool. The call records its pid (it is
/// the leader of its own process group inside the container) so a departed
/// caller's whole check can be killed: a killed `podman exec` client does
/// not stop the process it started.
pub(crate) fn build_pool_exec_args(
    req: &ExecRequest,
    project: &str,
    pool: &str,
    call: &str,
) -> Vec<String> {
    let mut args: Vec<String> = vec!["exec".into(), "--interactive".into()];
    if req.tty {
        args.extend(["--tty".into(), "--env".into(), "TERM=xterm-256color".into()]);
    }
    args.extend([
        "--workdir".into(),
        session_workdir(req, project),
        pool.into(),
        "sh".into(),
        "-c".into(),
        pool_call_script(call),
        "sh".into(),
    ]);
    args.extend(req.argv.iter().cloned());
    args
}

/// The shell one pool call runs. It records its pid (the group leader, for
/// [`kill_pool_call`]) and, 3030-wjgj, names an OOM kill: a call killed by
/// the pool's memcg used to reach the caller as a bare exit 137 after
/// minutes. `oom_kill` in the pool's `memory.events` rising across the call,
/// with exit 137, is the kernel's own record that the memcg killed it.
pub(crate) fn pool_call_script(call: &str) -> String {
    format!(
        "echo $$ > /tmp/tl-lean-call-{call}.pid; {}",
        oom_named_script(
            "the forge's shared lean container",
            "retry with memory_class heavy for a container of its own"
        )
    )
}

/// 3030-wjgj: the same OOM naming for a call in a container of its own
/// (heavy, sized, or a pool overflow), which also ended as a bare exit 137.
pub(crate) fn one_shot_call_script() -> String {
    oom_named_script(
        "this lean call's own container",
        "retry with memory_class heavy, or a larger memory_mib",
    )
}

/// Run `tillandsias-lean "$@"` and, when it exits 137 with the container's
/// memcg `oom_kill` count risen, say so on stderr. The exit code is kept.
fn oom_named_script(whose: &str, remedy: &str) -> String {
    format!(
        "k() {{ sed -n 's/^oom_kill //p' /sys/fs/cgroup/memory.events 2>/dev/null; }}; \
         b=$(k); tillandsias-lean \"$@\"; rc=$?; \
         if [ \"$rc\" -eq 137 ] && [ \"$(k)\" != \"$b\" ]; then \
         echo \"oom-killed: {whose} reached its memory limit \
         ($(cat /sys/fs/cgroup/memory.max 2>/dev/null)); {remedy}\" >&2; fi; exit $rc"
    )
}

/// 3030-wjgj: replace a one-shot lean session's entry (`tillandsias-lean`,
/// right before the request's argv) with [`one_shot_call_script`]. The image
/// has no ENTRYPOINT, so the command is ours to wrap.
pub(crate) fn wrap_one_shot(args: &mut Vec<String>, argv_len: usize) {
    let Some(at) = args.len().checked_sub(argv_len + 1) else {
        return;
    };
    if args[at] != "tillandsias-lean" {
        return;
    }
    args.splice(
        at..=at,
        [
            "sh".to_string(),
            "-c".to_string(),
            one_shot_call_script(),
            "sh".to_string(),
        ],
    );
}

/// Memory reserved by the lean one-shots running now, in bytes.
static ONE_SHOT_RESERVED: Mutex<u64> = Mutex::new(0);

/// A one-shot's reservation; dropping it releases the memory.
pub(crate) struct OneShotReservation(u64);

impl Drop for OneShotReservation {
    fn drop(&mut self) {
        let mut r = ONE_SHOT_RESERVED.lock().unwrap_or_else(|p| p.into_inner());
        *r = r.saturating_sub(self.0);
    }
}

/// 3030-wjgj: does a one-shot with memory ceiling `need` fit? Two tests,
/// both on bytes: the ceiling must fit in what the kernel says is available
/// now (MemAvailable), and all one-shot ceilings together must stay within
/// three quarters of the host (the most any single lean session may take).
/// The second covers one-shots started moments ago that have not grown yet,
/// which MemAvailable cannot see.
pub(crate) fn one_shot_fits(need: u64, available: u64, reserved: u64, total: u64) -> bool {
    need <= available && reserved.saturating_add(need) <= total / 4 * 3
}

/// 3080-ia7n: the one-shot reservations held now, in bytes (the figure
/// `one_shot_fits` sums against three quarters of the host).
pub(crate) fn one_shot_reserved_now() -> u64 {
    *ONE_SHOT_RESERVED.lock().unwrap_or_else(|p| p.into_inner())
}

/// Reserve `need` for a one-shot, or `None` when it does not fit now. Unknown
/// host memory admits (the guard never invents a refusal it cannot measure).
pub(crate) fn admit_one_shot(need: u64) -> Option<OneShotReservation> {
    admit_one_shot_at(need, host_mem_available_bytes(), host_mem_total_bytes())
}

/// [`admit_one_shot`] against given host figures. 3042-ramx: the studio's RAM
/// admission shares this rule and these reservations, so a lean one-shot and
/// a studio job never both count on the same free memory.
pub(crate) fn admit_one_shot_at(
    need: u64,
    available: Option<u64>,
    total: Option<u64>,
) -> Option<OneShotReservation> {
    let mut r = ONE_SHOT_RESERVED.lock().unwrap_or_else(|p| p.into_inner());
    if let (Some(available), Some(total)) = (available, total)
        && !one_shot_fits(need, available, *r, total)
    {
        return None;
    }
    *r += need;
    Some(OneShotReservation(need))
}

/// MemAvailable from /proc/meminfo, in bytes.
fn host_mem_available_bytes() -> Option<u64> {
    let s = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kib: u64 = s
        .lines()
        .find(|l| l.starts_with("MemAvailable:"))?
        .split_whitespace()
        .nth(1)?
        .parse()
        .ok()?;
    Some(kib * 1024)
}

/// `"10752m"` (podman's --memory form) in bytes; 16 GiB when it does not parse.
pub(crate) fn memory_arg_bytes(m: &str) -> u64 {
    m.trim_end_matches('m').parse::<u64>().unwrap_or(16 * 1024) << 20
}

/// How long a refused one-shot is told to wait before asking again.
pub(crate) const ONE_SHOT_RETRY_AFTER_S: u64 = 60;

/// 3030-wjgj: the memory one normal call is admitted with. A Mathlib-importing
/// `lake env lean` holds 3-4 GB RSS (macuahuitl, 2026-12-21); 5 GiB leaves it
/// headroom, so a 16 GiB pool admits three at once.
const LEAN_POOL_CALL_MIB: u64 = 5 * 1024;

/// How many normal calls the pool runs at once: its memory over
/// [`LEAN_POOL_CALL_MIB`], at least one.
pub(crate) fn lean_pool_slots(mem_total_bytes: Option<u64>) -> usize {
    let limit = lean_pool_limit(mem_total_bytes);
    let mib: u64 = limit.trim_end_matches('m').parse().unwrap_or(16 * 1024);
    usize::try_from(mib / LEAN_POOL_CALL_MIB)
        .unwrap_or(1)
        .max(1)
}

/// Calls running in each pool now.
static POOL_INFLIGHT: std::sync::LazyLock<Mutex<std::collections::HashMap<String, usize>>> =
    std::sync::LazyLock::new(|| Mutex::new(std::collections::HashMap::new()));

/// A held slot in one pool; dropping it frees the slot.
pub(crate) struct PoolSlot(String);

impl Drop for PoolSlot {
    fn drop(&mut self) {
        let mut m = POOL_INFLIGHT.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(n) = m.get_mut(&self.0) {
            *n = n.saturating_sub(1);
        }
    }
}

/// 3030-wjgj: a slot in `pool` when fewer than `slots` calls run in it.
/// `None` sends the call to a one-shot container of its own instead: every
/// normal call shared the pool's ONE memcg, and three concurrent Mathlib
/// imports OOM-killed `lean` seven times in 20 minutes on macuahuitl.
pub(crate) fn admit_to_pool(pool: &str, slots: usize) -> Option<PoolSlot> {
    let mut m = POOL_INFLIGHT.lock().unwrap_or_else(|p| p.into_inner());
    let n = m.entry(pool.to_string()).or_insert(0);
    if *n >= slots {
        return None;
    }
    *n += 1;
    Some(PoolSlot(pool.to_string()))
}

/// Pools this host process already watches (one `podman wait` each).
static WATCHED_POOLS: std::sync::LazyLock<Mutex<std::collections::HashSet<String>>> =
    std::sync::LazyLock::new(|| Mutex::new(std::collections::HashSet::new()));

/// Start the pool unless it runs, and watch its forge: when the forge exits,
/// the pool is removed. Serialized, so two first calls start one pool.
fn ensure_lean_pool(pool: &str, forge_id: &str, start: &[String]) -> Result<(), String> {
    let mut watched = WATCHED_POOLS.lock().unwrap_or_else(|p| p.into_inner());
    let running = crate::podman_command()
        .args([
            "container",
            "inspect",
            "--format",
            "{{.State.Running}}",
            pool,
        ])
        .output_bounded(Duration::from_secs(10))
        .map(|o| o.status.success() && String::from_utf8_lossy(&o.stdout).trim() == "true")
        .unwrap_or(false);
    if !running {
        let _ = crate::podman_command()
            .args(["rm", "--force", "--time", "0", pool])
            .output_bounded(Duration::from_secs(30));
        let out = crate::podman_command()
            .args(start)
            .output_bounded(Duration::from_secs(120))
            .map_err(|_| {
                "runtime_unavailable: podman did not answer (lean pool start)".to_string()
            })?;
        if !out.status.success() {
            return Err(format!(
                "runtime_unavailable: the lean pool container did not start: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        watched.remove(pool);
    }
    if watched.insert(pool.to_string()) {
        let (pool, forge) = (pool.to_string(), forge_id.to_string());
        std::thread::spawn(move || {
            // Blocks until the forge is gone, in bounded hour-long waits. A
            // wait that returns early (podman erred) re-arms unless the
            // forge's own state says it is gone (3051-bn5c).
            const BOUND: Duration = Duration::from_secs(3600);
            crate::services::watch_until_gone(
                || {
                    let _ = crate::podman_command()
                        .args(["wait", &forge])
                        .output_bounded(BOUND);
                },
                || crate::services::forge_state(&forge),
                || false,
                Duration::from_secs(5),
            );
            let _ = crate::podman_command()
                .args(["rm", "--force", "--time", "0", &pool])
                .output_bounded(Duration::from_secs(30));
            WATCHED_POOLS
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .remove(&pool);
            tracing::info!(spec = "local-web-preview", pool = %pool, "lean pool removed: its forge exited");
        });
    }
    Ok(())
}

/// Kill a departed call's process group inside the pool (3022-5sq8 per call).
fn kill_pool_call(pool: &str, call: &str) {
    let script = format!(
        "f=/tmp/tl-lean-call-{call}.pid; p=$(cat \"$f\" 2>/dev/null) || exit 0; \
         kill -KILL -- -\"$p\" 2>/dev/null || kill -KILL \"$p\" 2>/dev/null; rm -f \"$f\""
    );
    let _ = crate::podman_command()
        .args(["exec", pool, "sh", "-c", &script])
        .output_bounded(Duration::from_secs(15));
}

/// The memory ceiling of a lean session: the research's 16 GiB (measured
/// peak 13.9 GB cgroup, page cache included, for a parallel Mathlib-backed
/// build), but never more than three quarters of the host, so a small host
/// keeps room for itself. Unknown memory: 16 GiB.
pub(crate) fn lean_memory_limit(mem_total_bytes: Option<u64>) -> String {
    const MIB: u64 = 1024 * 1024;
    let cap = 16 * 1024 * MIB;
    let limit = mem_total_bytes.map_or(cap, |t| (t / 4 * 3).min(cap));
    format!("{}m", (limit / MIB).max(1024))
}

/// 3045-em32: the memory of the forge's shared lean pool, which runs
/// [`lean_pool_slots`] normal calls at once: the larger of the session limit
/// ([`lean_memory_limit`]) and half the host, so a big host runs more calls
/// (64 GB: 32 GiB, six) and a small one keeps today's figure. Unknown
/// memory: the session limit.
pub(crate) fn lean_pool_limit(mem_total_bytes: Option<u64>) -> String {
    const MIB: u64 = 1024 * 1024;
    let session = memory_arg_bytes(&lean_memory_limit(mem_total_bytes));
    let half = mem_total_bytes.map_or(0, |t| t / 2);
    format!("{}m", (session.max(half) / MIB).max(1024))
}

/// 3044-77rg: what the job queue's heavy class may grow to on a host with
/// `total` bytes: its ceiling from `job_classes.toml`, so a heavy one-shot
/// and a queued heavy job agree on one size.
fn queue_heavy_ceiling_mib(total: u64) -> Option<u64> {
    let host = crate::job_queue::HostFigures {
        mem_total: total,
        forge_slots: 1,
    };
    crate::job_queue::class_limits(&crate::job_queue::Policy::shipped(), host)
        .into_iter()
        .find(|c| c.name == "heavy")
        .map(|c| c.ceiling >> 20)
}

/// 3023-hik5: the memory of one lean session. Normal keeps
/// [`lean_memory_limit`]; heavy takes the job queue's heavy ceiling (3044-77rg;
/// before, three quarters of the host, above what the queue reserves), never
/// less than a normal session, with
/// no 16 GiB cap (leanchecker was OOM-killed at 16 GiB on a 62 GB host); an
/// explicit request wins and is clamped to three quarters. Unknown host
/// memory: every kind falls back to the default.
pub(crate) fn lean_memory_for(mem_total_bytes: Option<u64>, memory: LeanMemory) -> String {
    const MIB: u64 = 1024 * 1024;
    let Some(total) = mem_total_bytes else {
        return lean_memory_limit(None);
    };
    let most = total / 4 * 3 / MIB;
    let mib = match memory {
        LeanMemory::Normal => return lean_memory_limit(Some(total)),
        // Never below a normal session: on a small host the queue's heavy
        // ceiling (half the host) is under the session's three quarters.
        LeanMemory::Heavy => queue_heavy_ceiling_mib(total)
            .unwrap_or(most)
            .max(memory_arg_bytes(&lean_memory_limit(Some(total))) / MIB)
            .min(most),
        LeanMemory::Mib(m) => m.min(most),
    };
    format!("{}m", mib.max(1024))
}

/// MemTotal from /proc/meminfo, in bytes.
fn host_mem_total_bytes() -> Option<u64> {
    let s = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kib: u64 = s
        .lines()
        .find(|l| l.starts_with("MemTotal:"))?
        .split_whitespace()
        .nth(1)?
        .parse()
        .ok()?;
    Some(kib * 1024)
}

/// The configured cap on the shared Mathlib cache, in GB.
fn lean_cache_cap_gb() -> u32 {
    tillandsias_core::config::load_global_config()
        .forge
        .lean_cache_cap_gb
        .filter(|g| *g > 0)
        .unwrap_or(LEAN_CACHE_CAP_GB_DEFAULT)
}

/// Serialises frames from the output threads onto the one socket.
#[derive(Clone)]
struct Frames(Arc<Mutex<UnixStream>>);

impl Frames {
    fn send(&self, frame: &Value) -> bool {
        let mut w = self.0.lock().unwrap_or_else(|p| p.into_inner());
        writeln!(w, "{frame}").is_ok()
    }
}

fn pump_output(mut src: impl Read, fd: u8, frames: Frames) {
    let mut buf = vec![0u8; OUT_CHUNK];
    loop {
        match src.read(&mut buf) {
            // EIO is how a pty master reports that the slave side closed.
            Ok(0) | Err(_) => return,
            Ok(n) => {
                let data = base64::engine::general_purpose::STANDARD.encode(&buf[..n]);
                if !frames.send(&json!({"out": data, "fd": fd})) {
                    return;
                }
            }
        }
    }
}

fn signal_child(child: &Child, sig: nix::sys::signal::Signal) {
    if let Ok(pid) = i32::try_from(child.id()) {
        let _ = nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid), sig);
    }
}

fn set_winsize(master: &OwnedFd, rows: u16, cols: u16) {
    let ws = nix::libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    // SAFETY: TIOCSWINSZ on a pty master we own, with a valid winsize.
    unsafe {
        nix::libc::ioctl(master.as_raw_fd(), nix::libc::TIOCSWINSZ, &ws);
    }
}

/// Run one session. `reader` is the connection's buffered read half (the
/// request line already consumed); `writer` its write half. Returns when the
/// command has exited or the shim has gone.
pub(crate) fn serve_exec(
    project: &str,
    instance: &str,
    id: &Value,
    params: &Value,
    reader: impl BufRead + Send + 'static,
    writer: UnixStream,
) {
    let frames = Frames(Arc::new(Mutex::new(writer)));
    let fail = |reason: String| {
        frames.send(&json!({
            "jsonrpc": "2.0", "id": id,
            "error": {"code": -32000, "message": reason},
        }));
    };
    let mut req = match parse_exec(params) {
        Ok(r) => r,
        Err(reason) => return fail(reason),
    };
    // The dev-server and web-build rewrites are Flutter's own argv.
    let flutter = req.toolchain == "flutter";
    let dev_server = flutter.then(|| dev_server_argv(&req.argv)).flatten();
    if let Some(argv) = &dev_server {
        req.argv = argv.clone();
    } else if flutter && let Some(argv) = web_build_argv(&req.argv) {
        req.argv = argv;
    }
    match image_present(&image_tag(req.toolchain)) {
        Ok(true) => {}
        Ok(false) => {
            return fail(format!(
                "runtime_not_ready: the {} image is not prepared yet; call toolchain_prepare until it is ready, waiting its retry_after_s between calls and doubling that each time",
                req.toolchain
            ));
        }
        Err(reason) => return fail(reason),
    }
    let live = match crate::local_web_preview::resolve_live_source(project, instance) {
        Ok(l) => l,
        Err(reason) => return fail(reason),
    };
    let cache = match forge_cache_volume(&live.forge_id) {
        Ok(c) => c,
        Err(reason) => return fail(reason),
    };
    let name = format!(
        "tillandsias-{project}-{}-{}-{}",
        req.toolchain,
        std::process::id(),
        SESSION.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
    );
    let proxy = crate::proxy_env_args();
    // 3025-9dji: a normal lean call runs in the forge's one long-lived lean
    // container; a heavy one (or any other toolchain) keeps its own.
    let mut on_disconnect: Option<Box<dyn Fn() + Send + Sync>> = None;
    // 3030-wjgj: a one-shot's memory reservation, held until the session ends.
    let mut reservation: Option<OneShotReservation> = None;
    // 3030-wjgj: held until the session ends; a full pool sends the call to
    // a one-shot container.
    let pool = lean_pool_name(project, &live.forge_id);
    let slot = if uses_lean_pool(&req) {
        admit_to_pool(&pool, lean_pool_slots(host_mem_total_bytes()))
    } else {
        None
    };
    // The card is taken, and its flags added, once the session has begun: the
    // wait can be long, and the caller must hear from it.
    let takes_gpu = req.toolchain == "blender" && req.gpu != Some(false);
    let must_have_gpu = req.gpu == Some(true);
    let args = if slot.is_some() {
        let start = build_pool_start_args(
            &req,
            project,
            &pool,
            &live.volume,
            &cache,
            &live.forge_id,
            &proxy,
        );
        if let Err(reason) = ensure_lean_pool(&pool, &live.forge_id, &start) {
            return fail(reason);
        }
        let call = format!(
            "{}-{}",
            std::process::id(),
            SESSION.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        );
        let pool2 = pool.clone();
        let call2 = call.clone();
        on_disconnect = Some(Box::new(move || kill_pool_call(&pool2, &call2)));
        build_pool_exec_args(&req, project, &pool, &call)
    } else {
        let mut a = build_exec_args(
            &req,
            project,
            &name,
            &live.volume,
            &cache,
            &live.forge_id,
            &proxy,
        );
        if req.toolchain == "lean" {
            // 3030-wjgj: a one-shot (heavy, sized, or a pool overflow) starts
            // only when its ceiling fits the host now; never to be killed.
            let need = memory_arg_bytes(&lean_memory_for(host_mem_total_bytes(), req.memory));
            match admit_one_shot(need) {
                Some(r) => reservation = Some(r),
                None => {
                    return fail(format!(
                        "runtime_busy: this lean call needs a container of its own with {} MiB, \
                         and the host has not that much memory free now; retry_after_s={ONE_SHOT_RETRY_AFTER_S}",
                        need >> 20
                    ));
                }
            }
            wrap_one_shot(&mut a, req.argv.len());
        }
        a
    };

    let args = std::cell::RefCell::new(args);
    // Held until the session's container is gone.
    let turn = std::cell::RefCell::new(None);
    let wsl = blender_gpu_args(
        std::path::Path::new("/dev/dxg").exists(),
        std::path::Path::new("/usr/lib/wsl").is_dir(),
    );
    let has_cdi = crate::imagegen_studio::host_has_cdi_gpu();
    let nodes = if takes_gpu && wsl.is_empty() {
        crate::render_node::find()
    } else {
        Default::default()
    };
    let main_card = has_cdi || !wsl.is_empty();
    let has_card = main_card || !nodes.usable.is_empty();
    let before = (takes_gpu && (has_card || must_have_gpu)).then(|| {
        let (args, turn) = (&args, &turn);
        move |talk: &mut dyn FnMut(Option<&str>) -> bool| {
            let host = crate::gpu_queue::arbiter();
            // Room is made and judged on the card the session will use.
            let on = |node: &crate::render_node::RenderNode| {
                host.measuring(std::sync::Arc::new(node.clone()))
            };
            // No card is known at once: nobody waits in line to hear it.
            let held = if has_card {
                let need = match nodes.usable.first() {
                    Some(n) if !main_card => on(n).render_need(req.gpu_need),
                    _ => host.render_need(req.gpu_need),
                };
                let turn = gpu_turn(need, talk)?;
                if main_card {
                    gpu_room(&host, need, talk)?;
                }
                Some(turn)
            } else {
                None
            };
            let image = image_tag("blender");
            let given = blender_gpu(
                wsl,
                has_cdi,
                &nodes,
                || try_nvidia(&image),
                |node| {
                    let card = on(node);
                    gpu_room(&card, card.render_need(req.gpu_need), talk)?;
                    Ok(try_node(&image, node))
                },
            )?;
            match given {
                Ok((gpu, said)) => {
                    insert_before_image(&mut args.borrow_mut(), &image, gpu);
                    *turn.borrow_mut() = held;
                    if !talk(said.as_deref()) {
                        return Err(Refused::cancelled());
                    }
                }
                // Without the device there is nothing to hold the turn for.
                Err(cause) => {
                    drop(held);
                    if !talk(Some(&without_card(must_have_gpu, &cause)?)) {
                        return Err(Refused::cancelled());
                    }
                }
            }
            Ok(())
        }
    });

    let spawn = |stdin: Stdio, stdout: Stdio, stderr: Stdio| {
        let mut cmd = crate::podman_command();
        cmd.args(args.borrow().iter())
            .stdin(stdin)
            .stdout(stdout)
            .stderr(stderr);
        cmd.spawn_caller_owned_lifetime()
    };
    // A dev server gets a hostname for this session. Caddy resolves the
    // upstream per request, so the route may precede the container's DNS name.
    let notice = match &dev_server {
        Some(_) => match crate::local_web_preview::add_dev_route(
            req.toolchain,
            project,
            &name,
            DEV_SERVER_PORT,
            false,
        ) {
            Ok(url) => Some(format!(
                "Dev server routed: open {url} in a browser (browser.open) and hot reload reaches it."
            )),
            Err(reason) => return fail(reason),
        },
        None => None,
    };
    let session = Session {
        tty: req.tty,
        rows: req.rows,
        cols: req.cols,
        label: format!("{project}/{name}"),
        notice,
        heartbeat: HEARTBEAT,
        on_disconnect,
    };
    run_session(&frames, id, reader, &session, before, spawn);
    if let Some(t) = turn.take() {
        settle_gpu_container(&name);
        drop(t);
    }
    // The session has ended: free its pool slot and one-shot reservation.
    drop((slot, reservation));
    if dev_server.is_some()
        && let Err(reason) =
            crate::local_web_preview::remove_dev_route(req.toolchain, project, &name, false)
    {
        tracing::warn!(
            spec = "local-web-preview",
            project = %project,
            reason = %reason,
            "dev server route not removed"
        );
    }
}

/// What the engine needs to know about one session beyond its argv.
struct Session {
    tty: bool,
    rows: u16,
    cols: u16,
    /// For logs only.
    label: String,
    /// Sent to the shim once, right after the session starts.
    notice: Option<String>,
    /// How often the host proves it is alive while the program is quiet
    /// (2069-f58n). Advertised in the result as `heartbeat_s`.
    heartbeat: Duration,
    /// 3025-9dji: run after the shim disconnects and podman is stopped. A
    /// call `podman exec`ed into the shared lean container survives its
    /// podman client, so this kills the call's process group inside it.
    on_disconnect: Option<Box<dyn Fn() + Send + Sync>>,
}

/// Why a session that had begun did not start its program.
#[derive(Debug, PartialEq)]
struct Refused {
    code: i32,
    /// Empty when the caller asked to stop.
    why: String,
}

impl Refused {
    fn cancelled() -> Self {
        Refused {
            code: 130,
            why: String::new(),
        }
    }
}

/// Whether a frame from a waiting caller means "stop": a forwarded signal, or
/// Ctrl-C typed in a terminal session.
fn asks_to_stop(frame: &Value, tty: bool) -> bool {
    frame["sig"].is_string()
        || (tty
            && frame["in"]
                .as_str()
                .and_then(|d| base64::engine::general_purpose::STANDARD.decode(d).ok())
                .is_some_and(|b| b.contains(&3)))
}

/// The session engine: spawn through `spawn` (podman in production, any
/// program in tests), answer the JSON-RPC request, then pump frames until the
/// program exits (send `{"exit"}`) or the shim disconnects (stop it).
///
/// `before`, when given, runs first and may take long (a wait for the graphics
/// card). The request is answered before it, so the shim gets heartbeats and
/// notices instead of silence; its argument sends a notice and answers whether
/// the caller is still there. A refusal ends the session with its exit code.
fn run_session<B, F>(
    frames: &Frames,
    id: &Value,
    reader: impl BufRead + Send + 'static,
    session: &Session,
    before: Option<B>,
    spawn: F,
) where
    B: FnOnce(&mut dyn FnMut(Option<&str>) -> bool) -> Result<(), Refused>,
    F: FnOnce(Stdio, Stdio, Stdio) -> std::io::Result<Child>,
{
    let fail = |reason: &str| {
        frames.send(&json!({
            "jsonrpc": "2.0", "id": id,
            "error": {"code": -32000, "message": reason},
        }));
    };
    let answer = json!({
        "jsonrpc": "2.0", "id": id,
        "result": {
            "session": session.label,
            "tty": session.tty,
            "heartbeat_s": session.heartbeat.as_secs_f64(),
        },
    });
    // Input: frames from the shim, until EOF or the child exits. A reader
    // thread owns the socket's read half; the child is polled below.
    let rx = read_frames(reader);
    // Some once the request is answered.
    let mut beating: Option<StopOnDrop> = None;
    // What the caller sent while it waited, for the program once it runs.
    let mut held = std::collections::VecDeque::new();
    if let Some(before) = before {
        if !frames.send(&answer) {
            return;
        }
        beating = Some(start_beating(frames, session.heartbeat));
        let mut here = true;
        let ready = before(&mut |notice| {
            while here {
                match rx.try_recv() {
                    Ok(Some(f)) if asks_to_stop(&f, session.tty) => here = false,
                    Ok(Some(f)) => held.push_back(f),
                    Err(std::sync::mpsc::TryRecvError::Empty) => break,
                    Ok(None) | Err(_) => here = false,
                }
            }
            if here && let Some(n) = notice {
                here = frames.send(&json!({"notice": n}));
            }
            here
        });
        if let Err(no) = ready {
            tracing::info!(
                spec = "local-web-preview",
                session = %session.label,
                code = no.code,
                why = %no.why,
                "toolchain session not started"
            );
            if !no.why.is_empty() {
                frames.send(&json!({"notice": no.why}));
            }
            frames.send(&json!({"exit": no.code}));
            return;
        }
    }
    let mut master: Option<OwnedFd> = None;
    let spawned = if session.tty {
        let winsize = nix::pty::Winsize {
            ws_row: session.rows,
            ws_col: session.cols,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let Ok(pty) = nix::pty::openpty(Some(&winsize), None) else {
            return fail("runtime_unavailable: could not allocate a terminal");
        };
        let slave = pty.slave;
        let (Ok(s1), Ok(s2)) = (slave.try_clone(), slave.try_clone()) else {
            return fail("runtime_unavailable: could not allocate a terminal");
        };
        master = Some(pty.master);
        // The slave copies move into the child's Stdio and are dropped with
        // the spawn's Command, so the master reads EIO when the child exits.
        spawn(Stdio::from(slave), Stdio::from(s1), Stdio::from(s2))
    } else {
        spawn(Stdio::piped(), Stdio::piped(), Stdio::piped())
    };
    let mut child = match spawned {
        Ok(c) => c,
        Err(_) if beating.is_some() => {
            frames.send(&json!({"notice": "runtime_unavailable: could not start the toolchain"}));
            frames.send(&json!({"exit": 69}));
            return;
        }
        Err(_) => return fail("runtime_unavailable: could not start the toolchain"),
    };
    tracing::info!(
        spec = "local-web-preview",
        session = %session.label,
        tty = session.tty,
        "toolchain session started"
    );
    if beating.is_none() {
        if !frames.send(&answer) {
            signal_child(&child, nix::sys::signal::Signal::SIGTERM);
            let _ = child.wait();
            return;
        }
        beating = Some(start_beating(frames, session.heartbeat));
    }
    let _stop_beating = beating;
    if let Some(notice) = &session.notice {
        frames.send(&json!({"notice": notice}));
    }
    // Output: the pty master, or stdout and stderr separately.
    let mut pumps = Vec::new();
    let mut stdin_sink: Option<Box<dyn Write + Send>> = None;
    if let Some(m) = master.as_ref() {
        let (Ok(rd), Ok(wr)) = (m.try_clone(), m.try_clone()) else {
            signal_child(&child, nix::sys::signal::Signal::SIGTERM);
            let _ = child.wait();
            return;
        };
        let f = frames.clone();
        pumps.push(std::thread::spawn(move || {
            pump_output(std::fs::File::from(rd), 1, f)
        }));
        stdin_sink = Some(Box::new(std::fs::File::from(wr)));
    } else {
        if let Some(out) = child.stdout.take() {
            let f = frames.clone();
            pumps.push(std::thread::spawn(move || pump_output(out, 1, f)));
        }
        if let Some(err) = child.stderr.take() {
            let f = frames.clone();
            pumps.push(std::thread::spawn(move || pump_output(err, 2, f)));
        }
        if let Some(stdin) = child.stdin.take() {
            stdin_sink = Some(Box::new(stdin));
        }
    }

    let status = loop {
        if let Ok(Some(status)) = child.try_wait() {
            break Some(status);
        }
        let next = match held.pop_front() {
            Some(frame) => Ok(Some(frame)),
            None => rx.recv_timeout(Duration::from_millis(100)),
        };
        match next {
            Ok(Some(frame)) => {
                if let Some(data) = frame["in"].as_str()
                    && let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(data)
                    && let Some(sink) = stdin_sink.as_mut()
                {
                    let _ = sink.write_all(&bytes);
                    let _ = sink.flush();
                } else if frame["eof"] == true {
                    if session.tty {
                        // ^D at line start: the terminal's own end of input.
                        if let Some(sink) = stdin_sink.as_mut() {
                            let _ = sink.write_all(b"\x04");
                        }
                    } else {
                        stdin_sink = None;
                    }
                } else if let Some(sig) = frame["sig"].as_str() {
                    use nix::sys::signal::Signal;
                    let sig = match sig {
                        "INT" => Some(Signal::SIGINT),
                        "TERM" => Some(Signal::SIGTERM),
                        "HUP" => Some(Signal::SIGHUP),
                        _ => None,
                    };
                    if let Some(sig) = sig {
                        signal_child(&child, sig);
                    }
                } else if let Some(dims) = frame["winch"].as_array()
                    && let (Some(r), Some(c)) = (dims.first(), dims.get(1))
                    && let (Some(r), Some(c)) = (r.as_u64(), c.as_u64())
                    && let Some(m) = master.as_ref()
                {
                    set_winsize(
                        m,
                        r.min(u16::MAX as u64) as u16,
                        c.min(u16::MAX as u64) as u16,
                    );
                    // podman holds no controlling terminal here, so the kernel
                    // sends it no SIGWINCH; it re-reads the size on this one.
                    signal_child(&child, nix::sys::signal::Signal::SIGWINCH);
                }
            }
            Ok(None) | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                // The shim is gone: the forge exited or the agent's process
                // died. Stop podman; `--rm` removes the container.
                signal_child(&child, nix::sys::signal::Signal::SIGTERM);
                let deadline = Instant::now() + Duration::from_secs(10);
                while Instant::now() < deadline {
                    if let Ok(Some(_)) = child.try_wait() {
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(100));
                }
                let _ = child.kill();
                let _ = child.wait();
                if let Some(stop) = &session.on_disconnect {
                    stop();
                }
                tracing::info!(
                    spec = "local-web-preview",
                    session = %session.label,
                    "toolchain session ended: the forge side disconnected"
                );
                return;
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
        }
    };
    drop(stdin_sink);
    drop(master);
    for p in pumps {
        let _ = p.join();
    }
    let code = status.and_then(|s| s.code()).unwrap_or(1);
    frames.send(&json!({"exit": code}));
    tracing::info!(
        spec = "local-web-preview",
        session = %session.label,
        code,
        "toolchain session finished"
    );
}

/// 2069-f58n: the session heartbeat. The shim treats four missed beats as a
/// silent host and fails with `host_lane=silent`.
const HEARTBEAT: Duration = Duration::from_secs(5);

/// Stops the heartbeat thread when the session ends, on every return path.
struct StopOnDrop(Arc<std::sync::atomic::AtomicBool>);

impl Drop for StopOnDrop {
    fn drop(&mut self) {
        self.0.store(false, std::sync::atomic::Ordering::Relaxed);
    }
}

/// The shim's frames, read on their own thread; `None` is the end of them.
fn read_frames(
    mut reader: impl BufRead + Send + 'static,
) -> std::sync::mpsc::Receiver<Option<Value>> {
    let (tx, rx) = std::sync::mpsc::channel::<Option<Value>>();
    std::thread::spawn(move || {
        loop {
            let mut line = String::new();
            match (&mut reader).take(1 << 20).read_line(&mut line) {
                Ok(0) | Err(_) => {
                    let _ = tx.send(None);
                    return;
                }
                Ok(_) => {
                    if let Ok(v) = serde_json::from_str::<Value>(line.trim())
                        && tx.send(Some(v)).is_err()
                    {
                        return;
                    }
                }
            }
        }
    });
    rx
}

/// Prove the host alive every `every` until the guard is dropped.
fn start_beating(frames: &Frames, every: Duration) -> StopOnDrop {
    let beating = Arc::new(std::sync::atomic::AtomicBool::new(true));
    {
        let (f, beating) = (frames.clone(), beating.clone());
        std::thread::spawn(move || {
            while beating.load(std::sync::atomic::Ordering::Relaxed) {
                std::thread::sleep(every);
                if !beating.load(std::sync::atomic::Ordering::Relaxed) || !f.send(&json!({"hb": 1}))
                {
                    return;
                }
            }
        });
    }
    StopOnDrop(beating)
}

static SESSION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

#[cfg(test)]
mod tests {
    use super::*;
    use crate::image_ensure_marker::FailureMarker;
    use std::cell::{Cell, RefCell};

    const NOW: u64 = 1_800_000_000;

    /// A host with no image, an optional marker, and a counted spawn whose
    /// build ends with `outcome` at once.
    struct FakeHost {
        marker: RefCell<Option<FailureMarker>>,
        digest: String,
        /// 3047-9htp: the present image's source digest; None: no image.
        present: Option<String>,
        spawns: Cell<usize>,
        cleared: Cell<usize>,
        outcome: Result<(), String>,
    }

    impl FakeHost {
        fn new(marker: Option<FailureMarker>, outcome: Result<(), String>) -> Self {
            Self {
                marker: RefCell::new(marker),
                digest: "sha256:inputs".into(),
                present: None,
                spawns: Cell::new(0),
                cleared: Cell::new(0),
                outcome,
            }
        }
    }

    impl PrepareHost for FakeHost {
        fn image_present(&self, _tag: &str) -> Result<bool, String> {
            Ok(self.present.is_some())
        }
        fn image_source_digest(&self, _tag: &str) -> Option<String> {
            self.present.clone().filter(|d| !d.is_empty())
        }
        fn marker(&self, _toolchain: &str) -> Option<FailureMarker> {
            self.marker.borrow().clone()
        }
        fn clear_marker(&self, _toolchain: &str) {
            self.cleared.set(self.cleared.get() + 1);
            *self.marker.borrow_mut() = None;
        }
        fn current_digest(&self, _toolchain: &str) -> Option<String> {
            Some(self.digest.clone())
        }
        fn spawn_build(
            &self,
            _toolchain: &'static str,
            _tag: String,
            done: Box<dyn FnOnce(Result<(), String>) + Send>,
        ) {
            self.spawns.set(self.spawns.get() + 1);
            done(self.outcome.clone());
        }
    }

    fn marker(next_retry_at: Option<u64>) -> FailureMarker {
        FailureMarker {
            image: "flutter".into(),
            source_digest: "sha256:inputs".into(),
            attempts: 1,
            first_failed_at: NOW - 60,
            last_failed_at: NOW - 60,
            next_retry_at,
            cause: "Build exited with status 1: STEP 4/9 failed".into(),
            log: "/cache/image-build-flutter.log".into(),
            tillandsias_version: crate::image_ensure_marker::current_version().into(),
        }
    }

    fn flutter(force: bool) -> Value {
        json!({"toolchain": "flutter", "force": force})
    }

    /// 3047-9htp: an image built from an older context (same VERSION tag) is
    /// rebuilt, not reported ready. Red before: prepare answered ready for any
    /// present tag, so images/lean/* changes never reached a host that had
    /// built that VERSION (3043-bfsk's service entry, macuahuitl).
    #[test]
    fn toolchain_prepare_rebuilds_an_image_whose_context_changed() {
        static SLOT_STALE: PrepareSlots = PrepareSlots::new();
        let mut host = FakeHost::new(None, Ok(()));
        host.present = Some("sha256:older-inputs".into());
        let reply = prepare_with(&flutter(false), &host, &SLOT_STALE, NOW);
        assert_ne!(reply["state"], "ready", "{reply}");
        assert_eq!(host.spawns.get(), 1, "a stale image is rebuilt: {reply}");

        static SLOT_UNLABELLED: PrepareSlots = PrepareSlots::new();
        let mut host = FakeHost::new(None, Ok(()));
        host.present = Some(String::new());
        prepare_with(&flutter(false), &host, &SLOT_UNLABELLED, NOW);
        assert_eq!(host.spawns.get(), 1, "an image with no label is stale");

        static SLOT_CURRENT: PrepareSlots = PrepareSlots::new();
        let mut host = FakeHost::new(None, Ok(()));
        host.present = Some("sha256:inputs".into());
        let reply = prepare_with(&flutter(false), &host, &SLOT_CURRENT, NOW);
        assert_eq!(reply["state"], "ready", "{reply}");
        assert_eq!(host.spawns.get(), 0, "a current image is not rebuilt");

        // No computable context digest: today's answer.
        assert!(image_is_current(Some("sha256:x"), None));
        assert!(image_is_current(None, None));
        assert!(!image_is_current(None, Some("sha256:x")));
    }

    /// 1776-v1t4: after a failed build, prepare answers from the marker and
    /// spawns nothing until the marker allows a retry, it is forced, or the
    /// inputs change. The operator's ruling: while a retry is pending the agent
    /// is told busy with retry_after_s, never an error.
    #[test]
    fn toolchain_prepare_does_not_respawn_after_failure() {
        // A retry pending in 9 minutes: busy, no thread, no word of a failure.
        static SLOT_BUSY: PrepareSlots = PrepareSlots::new();
        let host = FakeHost::new(Some(marker(Some(NOW + 540))), Ok(()));
        for _ in 0..3 {
            let reply = prepare_with(&flutter(false), &host, &SLOT_BUSY, NOW);
            assert_eq!(reply["state"], "preparing", "{reply}");
            assert_eq!(reply["retry_after_s"], 540, "{reply}");
            assert!(
                reply["message"]
                    .as_str()
                    .unwrap()
                    .contains("try again in 9 min")
            );
            assert!(!reply.to_string().contains("fail"), "{reply}");
        }
        assert_eq!(
            host.spawns.get(),
            0,
            "no build thread while the marker refuses"
        );

        // force: true clears the marker and builds once.
        let reply = prepare_with(&flutter(true), &host, &SLOT_BUSY, NOW);
        assert_eq!(reply["state"], "preparing");
        assert_eq!((host.spawns.get(), host.cleared.get()), (1, 1));

        // Retry due: one build.
        static SLOT_DUE: PrepareSlots = PrepareSlots::new();
        let host = FakeHost::new(Some(marker(Some(NOW - 1))), Ok(()));
        prepare_with(&flutter(false), &host, &SLOT_DUE, NOW);
        assert_eq!(host.spawns.get(), 1);

        // Inputs changed since the failure: one build.
        static SLOT_NEW: PrepareSlots = PrepareSlots::new();
        let mut host = FakeHost::new(Some(marker(Some(NOW + 540))), Ok(()));
        host.digest = "sha256:edited".into();
        prepare_with(&flutter(false), &host, &SLOT_NEW, NOW);
        assert_eq!(host.spawns.get(), 1);

        // Declared failed (no retry left): failed with the named refusal.
        static SLOT_DEAD: PrepareSlots = PrepareSlots::new();
        let host = FakeHost::new(Some(marker(None)), Ok(()));
        let reply = prepare_with(&flutter(false), &host, &SLOT_DEAD, NOW);
        assert_eq!(reply["state"], "failed");
        assert!(
            reply["reason"]
                .as_str()
                .unwrap()
                .starts_with("refused:image-ensure:flutter:build-failed-previously"),
            "{reply}"
        );
        assert_eq!(host.spawns.get(), 0);

        // NEGATIVE CONTROL: no marker builds, and a build that failed WITHOUT
        // leaving one (the disk refusal) is reported once, then built again.
        static SLOT_NONE: PrepareSlots = PrepareSlots::new();
        let host = FakeHost::new(
            None,
            Err("refused:image-ensure:flutter:disk:1MiB/7168MiB".into()),
        );
        let first = prepare_with(&flutter(false), &host, &SLOT_NONE, NOW);
        assert_eq!(first["state"], "preparing");
        assert_eq!(first["retry_after_s"], PREPARING_RETRY_AFTER_S);
        let second = prepare_with(&flutter(false), &host, &SLOT_NONE, NOW);
        assert_eq!(second["state"], "failed");
        assert!(
            second["reason"].as_str().unwrap().contains(":disk:"),
            "{second}"
        );
        prepare_with(&flutter(false), &host, &SLOT_NONE, NOW);
        assert_eq!(host.spawns.get(), 2);
    }

    /// 2959-c7x8 (doris review): flutter's build state is not lean's. A
    /// flutter build that failed without a marker must not answer for lean,
    /// and lean must start its own build.
    #[test]
    fn each_toolchain_prepares_in_its_own_slot() {
        static SLOTS: PrepareSlots = PrepareSlots::new();
        let host = FakeHost::new(None, Err("refused:disk:flutter-needs-6GiB".into()));
        prepare_with(&flutter(false), &host, &SLOTS, NOW);
        assert_eq!(host.spawns.get(), 1);
        let lean = prepare_with(&json!({"toolchain": "lean"}), &host, &SLOTS, NOW);
        assert_eq!(lean["state"], "preparing", "{lean}");
        assert_eq!(lean["toolchain"], "lean", "{lean}");
        assert!(!lean.to_string().contains("flutter-needs"), "{lean}");
        assert_eq!(host.spawns.get(), 2, "lean starts its own build");
        // Flutter's own failure is still reported to flutter.
        let f = prepare_with(&flutter(false), &host, &SLOTS, NOW);
        assert_eq!(f["state"], "failed", "{f}");
    }

    fn req(argv: &[&str], cwd: &str, tty: bool) -> Value {
        json!({"toolchain": "flutter", "argv": argv, "cwd": cwd, "tty": tty})
    }

    #[test]
    fn exec_request_is_validated() {
        let ok = parse_exec(&req(&["build", "web"], "apps/game", false)).unwrap();
        assert_eq!(ok.toolchain, "flutter");
        assert_eq!(ok.argv, vec!["build", "web"]);
        assert_eq!(ok.cwd, "apps/game");
        assert_eq!((ok.rows, ok.cols), (24, 80));
        assert_eq!(parse_exec(&req(&[], "", true)).unwrap().cwd, "");
        assert_eq!(parse_exec(&req(&[], ".", true)).unwrap().cwd, "");
        for cwd in ["/etc", "../other", "a/../../b", "a//b", "a/./b", "a\0b"] {
            let err = parse_exec(&req(&["build"], cwd, false)).unwrap_err();
            assert!(err.starts_with("invalid_cwd:"), "{cwd}: {err}");
        }
        let err = parse_exec(&json!({"toolchain": "bash", "argv": []})).unwrap_err();
        assert!(err.starts_with("invalid_toolchain:"), "{err}");
        let err = parse_exec(&json!({"toolchain": "flutter", "argv": [1]})).unwrap_err();
        assert!(err.starts_with("invalid_argv:"), "{err}");
        let many: Vec<String> = (0..=MAX_ARGS).map(|i| i.to_string()).collect();
        let err = parse_exec(&json!({"toolchain": "flutter", "argv": many})).unwrap_err();
        assert!(err.starts_with("invalid_argv:"), "{err}");
    }

    /// 2017-flwt: a worktree under the project cache is accepted and runs
    /// there (the cache volume is mounted at the same path in the sibling);
    /// anything else in the cache, or an unknown root, is refused by name.
    #[test]
    fn a_cache_worktree_cwd_runs_under_the_cache_mount_and_nothing_else_does() {
        let mut v = req(&["analyze"], "worktrees/feature-x/app", false);
        v["cwd_root"] = json!("cache");
        let r = parse_exec(&v).unwrap();
        assert!(r.cwd_in_cache);
        let args = build_exec_args(&r, "demo", "n", "src-vol", "cache-vol", "f", &[]);
        assert!(
            args.join(" ").contains(
                "--workdir /home/forge/.cache/tillandsias-project/worktrees/feature-x/app"
            ),
            "{args:?}"
        );
        for cwd in [
            "",
            "pub",
            "worktrees",
            "tmp/x",
            "../src",
            "worktrees/../pub",
        ] {
            let mut v = req(&["analyze"], cwd, false);
            v["cwd_root"] = json!("cache");
            let err = parse_exec(&v).unwrap_err();
            assert!(err.starts_with("invalid_cwd:"), "{cwd}: {err}");
        }
        let mut v = req(&["analyze"], "app", false);
        v["cwd_root"] = json!("/etc");
        assert!(parse_exec(&v).unwrap_err().starts_with("invalid_cwd_root:"));
        // The default is still the project checkout.
        assert!(
            !parse_exec(&req(&["analyze"], "app", false))
                .unwrap()
                .cwd_in_cache
        );
    }

    /// 2959-c7x8: lean is a known toolchain, and it runs only the programs
    /// its image serves (its front doors; the container is the confinement).
    #[test]
    fn lean_runs_only_its_own_programs() {
        let lean = |argv: &[&str]| json!({"toolchain": "lean", "argv": argv, "cwd": "proofs"});
        for program in ["lean", "lake", "elan", "lean-lsp-mcp"] {
            let ok = parse_exec(&lean(&[program, "--version"])).unwrap();
            assert_eq!(ok.toolchain, "lean");
            assert_eq!(ok.argv[0], program);
        }
        for bad in [&["bash", "-c", "id"][..], &["--version"][..], &[][..]] {
            let err = parse_exec(&lean(bad)).unwrap_err();
            assert!(err.starts_with("invalid_argv:"), "{bad:?}: {err}");
        }
        let err = parse_exec(&json!({"toolchain": "coq", "argv": []})).unwrap_err();
        assert_eq!(
            err,
            "invalid_toolchain: expected \"flutter\", \"lean\" or \"blender\""
        );
    }

    /// 3037-sp91: blender is a known toolchain with its own prepare slot; it
    /// runs only blender-python, and the session's program is argv itself (no
    /// entry in front), on the project checkout and the forge's tool cache.
    #[test]
    fn blender_runs_blender_python_from_its_own_image() {
        let b = |argv: &[&str]| json!({"toolchain": "blender", "argv": argv, "cwd": "lean/art"});
        let ok = parse_exec(&b(&["blender-python", "tools/blockout_centilean.py"])).unwrap();
        assert_eq!(
            ok.toolchain, "blender",
            "red on linux-next before 3037-sp91"
        );
        for bad in [&["python3", "x.py"][..], &["bash", "-c", "id"][..], &[][..]] {
            let err = parse_exec(&b(bad)).unwrap_err();
            assert!(err.starts_with("invalid_argv:"), "{bad:?}: {err}");
        }
        let args = build_exec_args(&ok, "lean", "s1", "vol", "cache", "forge1", &[]);
        let at = args
            .iter()
            .position(|a| a.starts_with("localhost/tillandsias-blender:v"))
            .unwrap_or_else(|| panic!("no blender image in {args:?}"));
        assert_eq!(
            &args[at + 1..],
            &["blender-python", "tools/blockout_centilean.py"]
        );
        assert!(
            args.iter().any(|a| a == "/home/forge/src/lean/lean/art"),
            "{args:?}"
        );
        assert!(
            !args.iter().any(|a| a.starts_with("--memory=")),
            "no lean ceiling: {args:?}"
        );
        // The GPU delivery is all or nothing, and lands before the image.
        for (dxg, tree) in [(false, false), (true, false), (false, true)] {
            assert!(blender_gpu_args(dxg, tree).is_empty(), "{dxg} {tree}");
        }
        let mut with_gpu = args.clone();
        let gpu = blender_gpu_args(true, true);
        assert!(gpu.contains(&"--device=/dev/dxg".to_string()));
        insert_before_image(&mut with_gpu, &image_tag("blender"), gpu.clone());
        assert_eq!(with_gpu[..at], args[..at]);
        assert_eq!(with_gpu[at..at + gpu.len()], gpu[..]);
        assert_eq!(with_gpu[at + gpu.len()..], args[at..]);
        let slots = PrepareSlots::new();
        assert!(!std::ptr::eq(slots.get("blender"), slots.get("flutter")));
        assert!(!std::ptr::eq(slots.get("blender"), slots.get("lean")));
    }

    /// 3115-jwkn: the NVIDIA card reaches a blender session, before the image;
    /// a host without one is not even asked, and a refused device costs the
    /// session its GPU, not its start.
    #[test]
    fn a_blender_session_gets_the_graphics_card_or_says_why_not() {
        let req = parse_exec(
            &json!({"toolchain": "blender", "argv": ["blender-python", "x.py"], "cwd": "."}),
        )
        .unwrap();
        let image = image_tag("blender");
        let plain = build_exec_args(&req, "lean", "s1", "vol", "cache", "forge1", &[]);
        let at = plain.iter().position(|a| *a == image).unwrap();

        use crate::render_node::{Nodes, RenderNode};
        let empty = Nodes::default();
        let unasked = |_: &RenderNode| -> Result<Result<String, String>, Refused> {
            panic!("no node to prove")
        };
        let no_cdi = || panic!("no CDI file, so no trial");
        let none = blender_gpu(vec![], false, &empty, no_cdi, unasked).unwrap();
        assert_eq!(none.unwrap_err(), "this computer has no graphics card");

        let (gpu, quiet) = blender_gpu(vec![], true, &empty, || Ok(()), unasked)
            .unwrap()
            .unwrap();
        assert!(quiet.is_none());
        assert_eq!(gpu, ["--device", "nvidia.com/gpu=all"]);
        let mut with_gpu = plain.clone();
        insert_before_image(&mut with_gpu, &image, gpu);
        assert_eq!(with_gpu[..at], plain[..at]);
        assert_eq!(with_gpu[at..at + 2], ["--device", "nvidia.com/gpu=all"]);
        assert_eq!(with_gpu[at + 2..], plain[at..]);

        let refuses = || Err("mount_setattr refused\n".to_string());
        let said = blender_gpu(vec![], true, &empty, refuses, unasked).unwrap();
        let said = said.unwrap_err();
        assert!(said.contains("(mount_setattr refused)"), "{said}");
        // Its own code: not 69 (the front's "no host lane"), 71 or 75.
        let r = without_card(true, &said).unwrap_err();
        assert_eq!(r.code, 72);
        assert!(r.why.starts_with("gpu_required: podman") && r.why.contains("TILLANDSIAS_GPU=0"));

        let old_client = without_card(false, &said).unwrap();
        assert!(old_client.contains("(mount_setattr refused)"));

        // WSL2 takes its own path, without the NVIDIA trial.
        let wsl = blender_gpu_args(true, true);
        let no_trial = || panic!("no trial under WSL2");
        let given = blender_gpu(wsl.clone(), true, &empty, no_trial, unasked).unwrap();
        assert_eq!(given.unwrap(), (wsl, None));

        // Another card: the first node that gives a real driver, and it is named.
        let two = Nodes {
            usable: ["renderD129", "renderD128"].map(RenderNode::named).into(),
            ..Nodes::default()
        };
        let second = |n: &RenderNode| {
            Ok(match n.name().as_str() {
                "renderD128" => Ok("AMD Radeon".to_string()),
                _ => Err("Blender would still draw in software, with llvmpipe".to_string()),
            })
        };
        let (gpu, said) = blender_gpu(vec![], true, &two, refuses, second)
            .unwrap()
            .unwrap();
        assert_eq!(gpu[..2], ["--device", "/dev/dri/renderD128"]);
        let said = said.unwrap();
        assert!(said.contains("mount_setattr refused"), "{said}");
        assert!(
            said.ends_with("Blender uses AMD Radeon, renderD128."),
            "{said}"
        );
        // Attached is not enough: software drawing on every node is a refusal.
        let soft = |_: &RenderNode| Ok(Err("Blender would still draw in software".to_string()));
        let why = blender_gpu(vec![], false, &two, no_cdi, soft)
            .unwrap()
            .unwrap_err();
        assert!(why.contains("renderD129: Blender would still draw in software; renderD128: "));
        // No room on it ends the session instead of trying a weaker card.
        let full = |_: &RenderNode| Err(gpu_memory_short(6 << 30, 1 << 30));
        let r = blender_gpu(vec![], false, &two, no_cdi, full).unwrap_err();
        assert_eq!(r.code, 75);

        // The trial must meet the refusal the session would meet.
        let cdi = ["--device".to_string(), "nvidia.com/gpu=all".into()];
        let trial = trial_args(&image, &cdi, &["true"]);
        for flag in ["--userns=keep-id", "--cap-drop=ALL", "nvidia.com/gpu=all"] {
            assert!(trial.iter().any(|a| a == flag), "{flag}: {trial:?}");
        }
        assert_eq!(trial[trial.len() - 2..], [image, "true".to_string()]);
    }

    /// The real podman on a host with an NVIDIA card and a prepared image.
    #[test]
    #[ignore = "needs an NVIDIA host with the blender image"]
    fn live_the_nvidia_trial_starts_and_a_missing_image_is_reported() {
        try_nvidia(&image_tag("blender")).unwrap();
        assert!(try_nvidia("localhost/no-such-image:none").is_err());
    }

    /// Needs the blender image and an AMD or Intel card.
    #[test]
    #[ignore]
    fn live_a_render_node_gives_blender_a_real_driver() {
        let nodes = crate::render_node::find();
        let node = nodes
            .usable
            .first()
            .expect("a render node that is not NVIDIA's");
        let renderer = try_node(&image_tag("blender"), node).unwrap();
        println!("{} {renderer}", node.name());
        use crate::gpu_queue::VramMeter;
        println!(
            "total {:?} free {:?}",
            node.total_bytes(),
            node.free_bytes()
        );
        assert!(node.free_bytes().is_some());
    }

    /// 2959-c7x8: a lean session keeps elan's and Mathlib's homes and .lake on
    /// its own durable project cache and mounts no shared volume, a memory
    /// ceiling and the remote premise search tools off; its program is the
    /// image's entry followed by the requested program.
    #[test]
    fn lean_exec_args_carry_the_caches_and_keep_remote_search_off() {
        let r =
            parse_exec(&json!({"toolchain": "lean", "argv": ["lake", "build"], "cwd": "proofs"}))
                .unwrap();
        let args = build_exec_args(
            &r,
            "demo",
            "tillandsias-demo-lean-1-0",
            "tillandsias-source-abc",
            "tillandsias-forge-cache-demo",
            "f0rge",
            &[],
        );
        let joined = args.join(" ");
        // Integrity (coordinator ruling): nothing shared between projects.
        // The only volumes are the project's own source and cache.
        let mounts: Vec<&String> = args
            .iter()
            .zip(args.iter().skip(1))
            .filter(|(k, _)| *k == "--mount")
            .map(|(_, v)| v)
            .collect();
        assert_eq!(mounts.len(), 2, "{mounts:?}");
        assert!(
            mounts
                .iter()
                .all(|m| m.contains("source=tillandsias-source-abc")
                    || m.contains("source=tillandsias-forge-cache-demo")),
            "{mounts:?}"
        );
        assert!(!joined.contains("tillandsias-lean-cache"), "{joined}");
        for env in [
            "ELAN_HOME=/home/forge/.cache/tillandsias-project/lean/elan",
            "MATHLIB_CACHE_DIR=/home/forge/.cache/tillandsias-project/lean/mathlib",
            "TILLANDSIAS_LEAN_LAKE_DIR=/home/forge/.cache/tillandsias-project/lean/lake",
            "LEAN_MCP_DISABLED_TOOLS=lean_leansearch,lean_loogle,lean_leanfinder,lean_hammer_premise",
        ] {
            assert!(args.iter().any(|a| a == env), "missing {env}: {joined}");
        }
        assert!(
            args.iter()
                .any(|a| a.starts_with("TILLANDSIAS_LEAN_CACHE_CAP_GB="))
        );
        assert!(args.iter().any(|a| a.starts_with("--memory=")));
        // Toolchains are per project: nothing on the shared volume is run.
        assert!(
            !args
                .iter()
                .any(|a| a.starts_with("ELAN_HOME=/home/forge/.cache/tillandsias-lean"))
        );
        // Memory: 16 GiB, or three quarters of a smaller host.
        const GIB: u64 = 1024 * 1024 * 1024;
        assert_eq!(lean_memory_limit(None), "16384m");
        assert_eq!(lean_memory_limit(Some(62 * GIB)), "16384m");
        assert_eq!(lean_memory_limit(Some(4 * GIB)), "3072m");
        // 3023-hik5: heavy goes to three quarters with no ceiling; an explicit
        // request is clamped to it; normal is unchanged.
        // 3044-77rg: heavy is the queue's heavy ceiling on the host, below the
        // three quarters it took before (47616m here, 47929 MiB on macuahuitl).
        let heavy = lean_memory_for(Some(62 * GIB), LeanMemory::Heavy);
        let queue = crate::job_queue::class_limits(
            &crate::job_queue::Policy::shipped(),
            crate::job_queue::HostFigures {
                mem_total: 62 * GIB,
                forge_slots: 1,
            },
        )
        .into_iter()
        .find(|c| c.name == "heavy")
        .expect("a heavy class")
        .ceiling;
        assert_eq!(heavy, format!("{}m", queue >> 20));
        assert_eq!(heavy, "31744m", "half of 62 GiB: the queue's 50% cap");
        let on_64 = memory_arg_bytes(&lean_memory_for(Some(64 * GIB), LeanMemory::Heavy));
        assert!(on_64 < 47_929 << 20, "{on_64}");
        assert_eq!(
            lean_memory_for(Some(62 * GIB), LeanMemory::Normal),
            "16384m"
        );
        assert_eq!(
            lean_memory_for(Some(62 * GIB), LeanMemory::Mib(30_000)),
            "30000m"
        );
        assert_eq!(
            lean_memory_for(Some(62 * GIB), LeanMemory::Mib(99_999)),
            "47616m"
        );
        assert_eq!(lean_memory_for(Some(4 * GIB), LeanMemory::Heavy), "3072m");
        assert_eq!(lean_memory_for(None, LeanMemory::Heavy), "16384m");
        assert_eq!(
            parse_lean_memory(&serde_json::json!({"memory_class": "heavy"})),
            Ok(LeanMemory::Heavy)
        );
        assert_eq!(
            parse_lean_memory(&serde_json::json!({"memory_mib": 2048, "memory_class": "heavy"})),
            Ok(LeanMemory::Mib(2048))
        );
        assert_eq!(
            parse_lean_memory(&serde_json::json!({})),
            Ok(LeanMemory::Normal)
        );
        assert!(parse_lean_memory(&serde_json::json!({"memory_mib": "lots"})).is_err());
        assert!(parse_lean_memory(&serde_json::json!({"memory_mib": 0})).is_err());
        assert!(joined.contains("--network tillandsias-enclave"));
        let tail = &args[args.len() - 4..];
        assert!(
            tail[0].starts_with("localhost/tillandsias-lean:v"),
            "{tail:?}"
        );
        assert_eq!(&tail[1..], &["tillandsias-lean", "lake", "build"]);
        assert!(!args.iter().any(|a| a == "-v" || a == "--volume"));
        // The cap is passed as configured.
        assert!(
            lean_args(7, "16384m")
                .iter()
                .any(|a| a == "TILLANDSIAS_LEAN_CACHE_CAP_GB=7")
        );
        // The cap is now per project (one revision ~0.48 GB): it keeps a few
        // revisions, and is not the old 20 GB sized for every project at once.
        assert!(
            (1..=5).contains(&LEAN_CACHE_CAP_GB_DEFAULT),
            "{LEAN_CACHE_CAP_GB_DEFAULT}"
        );
        // A flutter session carries none of it.
        let f = parse_exec(&req(&["analyze"], "", false)).unwrap();
        let fa = build_exec_args(&f, "demo", "n", "s", "c", "f", &[]).join(" ");
        assert!(!fa.contains("tillandsias-lean"), "{fa}");
    }

    #[test]
    fn exec_args_confine_the_session_to_the_lane() {
        let r = parse_exec(&req(&["pub", "add", "flame"], "app", true)).unwrap();
        let args = build_exec_args(
            &r,
            "demo",
            "tillandsias-demo-flutter-1-0",
            "tillandsias-source-abc",
            "tillandsias-forge-cache-demo",
            "f0rge",
            &["--env".into(), "HTTPS_PROXY=http://proxy:3128".into()],
        );
        let joined = args.join(" ");
        assert!(args.starts_with(&["run".into(), "--rm".into(), "--interactive".into()]));
        assert!(joined.contains("--network tillandsias-enclave"), "{joined}");
        assert!(joined.contains(
            "type=volume,source=tillandsias-source-abc,target=/home/forge/src/demo,volume-subpath=demo"
        ));
        assert!(joined.contains(
            "type=volume,source=tillandsias-forge-cache-demo,target=/home/forge/.cache/tillandsias-project"
        ));
        assert!(joined.contains("--workdir /home/forge/src/demo/app"));
        assert!(joined.contains("--cap-drop=ALL"));
        assert!(joined.contains("--tty"));
        assert!(joined.contains("HTTPS_PROXY=http://proxy:3128"));
        assert!(joined.contains("tillandsias.toolchain.forge=f0rge"));
        // The image and the program are the module's; the request supplies
        // only what follows them.
        let tail = &args[args.len() - 5..];
        assert!(
            tail[0].starts_with("localhost/tillandsias-flutter:v"),
            "{tail:?}"
        );
        assert_eq!(&tail[1..], &["flutter", "pub", "add", "flame"]);
        // No host path is ever bind-mounted.
        assert!(!args.iter().any(|a| a == "-v" || a == "--volume"));
    }

    /// A session that waits for nothing.
    type NoWait = fn(&mut dyn FnMut(Option<&str>) -> bool) -> Result<(), Refused>;

    /// A fake lane host: answers toolchain_prepare with `ready` and runs each
    /// exec session through the REAL engine, with `sh -c <script>` in place
    /// of podman. Returns the socket path.
    fn fake_host(dir: &std::path::Path, script: &'static str) -> std::path::PathBuf {
        fake_host_with(dir, script, HEARTBEAT)
    }

    /// [`fake_host`] with a chosen session heartbeat.
    fn fake_host_with(
        dir: &std::path::Path,
        script: &'static str,
        heartbeat: Duration,
    ) -> std::path::PathBuf {
        let sock = dir.join("mcp.sock");
        let listener = std::os::unix::net::UnixListener::bind(&sock).unwrap();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                std::thread::spawn(move || {
                    let writer = stream.try_clone().unwrap();
                    let mut reader = std::io::BufReader::new(stream);
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap_or(0) == 0 {
                        return;
                    }
                    let req: Value = serde_json::from_str(line.trim()).unwrap();
                    let frames = Frames(Arc::new(Mutex::new(writer)));
                    if req["method"] == "tillandsias/exec" {
                        let parsed = parse_exec(&req["params"]).unwrap();
                        let session = Session {
                            tty: parsed.tty,
                            rows: parsed.rows,
                            cols: parsed.cols,
                            label: "test".into(),
                            notice: Some("hello from the host".into()),
                            heartbeat,
                            on_disconnect: None,
                        };
                        let argv = parsed.argv.clone();
                        run_session(
                            &frames,
                            &req["id"],
                            reader,
                            &session,
                            None::<NoWait>,
                            |i, o, e| {
                                use std::os::unix::process::CommandExt;
                                let mut cmd = std::process::Command::new("sh");
                                // A gate run in the background (`cmd &`, nohup)
                                // starts this test binary with SIGINT ignored, and
                                // an ignored-on-entry signal cannot be trapped by a
                                // non-interactive sh: the INT trap silently never
                                // fires and the script loops forever (1907, a
                                // 9-hour land-queue hang). Give the fake toolchain
                                // default dispositions, as a terminal would.
                                // SAFETY: only async-signal-safe sigaction calls.
                                unsafe {
                                    cmd.pre_exec(|| {
                                        use nix::sys::signal::{SigHandler, Signal, signal};
                                        for sig in [Signal::SIGINT, Signal::SIGTERM, Signal::SIGHUP]
                                        {
                                            let _ = signal(sig, SigHandler::SigDfl);
                                        }
                                        Ok(())
                                    });
                                }
                                cmd.arg("-c")
                                    .arg(script)
                                    .arg("flutter")
                                    .args(&argv)
                                    .stdin(i)
                                    .stdout(o)
                                    .stderr(e)
                                    .spawn()
                            },
                        );
                    } else {
                        frames.send(&json!({"jsonrpc": "2.0", "id": req["id"], "result": tillandsias_browser_mcp::framing::tool_result_content(json!({"state": "ready"}))}));
                    }
                });
            }
        });
        sock
    }

    /// A lane host that answers every toolchain_prepare with `reply`.
    fn fake_prepare_host(dir: &std::path::Path, reply: Value) -> std::path::PathBuf {
        let sock = dir.join("mcp.sock");
        let listener = std::os::unix::net::UnixListener::bind(&sock).unwrap();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let mut writer = stream.try_clone().unwrap();
                let mut reader = std::io::BufReader::new(stream);
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 {
                    continue;
                }
                let req: Value = serde_json::from_str(line.trim()).unwrap();
                let answer = json!({"jsonrpc": "2.0", "id": req["id"], "result": tillandsias_browser_mcp::framing::tool_result_content(reply.clone())});
                let _ = writeln!(writer, "{answer}");
            }
        });
        sock
    }

    /// Run one session with a wait in front, as a client on a socket sees it.
    fn waiting_session(
        tty: bool,
        before: impl FnOnce(&mut dyn FnMut(Option<&str>) -> bool) -> Result<(), Refused>
        + Send
        + 'static,
        script: &'static str,
    ) -> (UnixStream, std::thread::JoinHandle<()>) {
        let (client, host) = UnixStream::pair().unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(20)))
            .unwrap();
        let h = std::thread::spawn(move || {
            let reader = std::io::BufReader::new(host.try_clone().unwrap());
            let session = Session {
                tty,
                rows: 24,
                cols: 80,
                label: "test".into(),
                notice: None,
                heartbeat: Duration::from_millis(50),
                on_disconnect: None,
            };
            run_session(
                &Frames(Arc::new(Mutex::new(host))),
                &json!(1),
                reader,
                &session,
                Some(before),
                |i, o, e| {
                    std::process::Command::new("sh")
                        .args(["-c", script])
                        .stdin(i)
                        .stdout(o)
                        .stderr(e)
                        .spawn()
                },
            );
        });
        (client, h)
    }

    /// Every frame until the exit code, and that code.
    fn until_exit(client: &UnixStream) -> (Vec<Value>, i64) {
        let mut seen = Vec::new();
        for line in std::io::BufReader::new(client).lines() {
            let v: Value = serde_json::from_str(&line.unwrap()).unwrap();
            if let Some(code) = v["exit"].as_i64() {
                return (seen, code);
            }
            seen.push(v);
        }
        panic!("the session ended without an exit code: {seen:?}");
    }

    /// The shim gives up on a host that is silent for two minutes, and a wait
    /// for the card can be longer: it is answered first, then kept informed.
    /// What it typed meanwhile reaches the program.
    #[test]
    fn a_session_that_waits_answers_first_and_keeps_beating() {
        let (client, h) = waiting_session(
            false,
            |talk| {
                assert!(talk(Some("2 ahead")));
                let end = Instant::now() + Duration::from_millis(400);
                while Instant::now() < end {
                    assert!(talk(None));
                    std::thread::sleep(Duration::from_millis(20));
                }
                Ok(())
            },
            "cat",
        );
        let typed = base64::engine::general_purpose::STANDARD.encode("frame 7");
        writeln!(&client, "{}", json!({"in": typed})).unwrap();
        writeln!(&client, "{}", json!({"eof": true})).unwrap();
        let (seen, code) = until_exit(&client);
        h.join().unwrap();
        assert_eq!(code, 0);
        assert!(seen[0]["result"]["heartbeat_s"].is_number(), "{seen:?}");
        assert_eq!(seen[1]["notice"], "2 ahead");
        let out = seen.iter().position(|v| v["out"] == typed.as_str());
        let beats = seen.iter().take(out.expect("its input came back"));
        assert!(beats.filter(|v| v["hb"] == 1).count() >= 3, "{seen:?}");
    }

    /// A refusal says why, ends with its own code, and starts no program. The
    /// code is never 69: the front answers that one by dropping the GPU.
    #[test]
    fn a_refused_wait_starts_nothing_and_says_try_later() {
        let (client, h) = waiting_session(
            false,
            |_| Err(gpu_memory_short(6 << 30, 3 << 30)),
            "echo started",
        );
        let (seen, code) = until_exit(&client);
        h.join().unwrap();
        assert_eq!(code, 75);
        let why = seen.iter().find_map(|v| v["notice"].as_str()).unwrap();
        assert!(why.starts_with("runtime_busy: ") && why.contains("3.0 GiB is free"));
        assert!(!seen.iter().any(|v| v["out"].is_string()), "{seen:?}");
    }

    /// Told to restart, not to retry, and never 69 (a silent CPU render).
    #[test]
    fn a_damaged_driver_refuses_the_session_and_names_the_way_out() {
        let r = gpu_faulty("gpu_driver_fault: x.");
        assert_eq!(r.code, 71);
        assert!(r.why.starts_with("gpu_driver_fault: x. "));
        assert!(r.why.contains("not started") && r.why.contains("TILLANDSIAS_GPU=0"));
    }

    #[test]
    fn a_process_is_known_by_its_start_until_it_is_gone() {
        let mut c = std::process::Command::new("sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let first = process_start(c.id());
        assert!(first.is_some() && first == process_start(c.id()));
        c.kill().unwrap();
        c.wait().unwrap();
        assert_ne!(process_start(c.id()), first);
    }

    /// Ctrl-C, a forwarded signal and a closed connection all end the wait.
    #[test]
    fn a_waiting_caller_can_leave() {
        let wait = |talk: &mut dyn FnMut(Option<&str>) -> bool| {
            let end = Instant::now() + Duration::from_secs(10);
            while Instant::now() < end {
                if !talk(None) {
                    return Err(Refused::cancelled());
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            Ok(())
        };
        let ctrl_c = json!({"in": base64::engine::general_purpose::STANDARD.encode("\x03")});
        for (tty, frame) in [(false, json!({"sig": "TERM"})), (true, ctrl_c)] {
            let (client, h) = waiting_session(tty, wait, "echo started");
            writeln!(&client, "{frame}").unwrap();
            let (seen, code) = until_exit(&client);
            h.join().unwrap();
            assert_eq!(code, 130);
            assert!(!seen.iter().any(|v| v["out"].is_string()), "{seen:?}");
        }
        let started = Instant::now();
        let (client, h) = waiting_session(false, wait, "echo started");
        drop(client);
        h.join().unwrap();
        assert!(started.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn a_blender_session_takes_the_card_unless_it_says_no() {
        let ask = |extra: Value| {
            let mut p =
                json!({"toolchain": "blender", "argv": ["blender-python", "x.py"], "cwd": "."});
            for (k, v) in extra.as_object().unwrap() {
                p[k] = v.clone();
            }
            let r = parse_exec(&p).unwrap();
            (r.gpu, r.gpu_need)
        };
        // A forge from before this setting says neither, and is known by that.
        assert_eq!(ask(json!({})), (None, None));
        assert_eq!(ask(json!({"gpu": true})), (Some(true), None));
        assert_eq!(ask(json!({"gpu": false})), (Some(false), None));
        assert_eq!(ask(json!({"gpu_need_mib": 2048})), (None, Some(2 << 30)));
        assert_eq!(ask(json!({"gpu_need_mib": 0})), (None, None));
        assert_eq!(ask(json!({"gpu_need_mib": u64::MAX})), (None, None));
    }

    /// The forge's real client, from environment to request.
    #[test]
    fn shim_passes_the_gpu_settings_for_blender_only() {
        for (toolchain, said, gpu, need) in [
            ("blender", "0", json!(false), json!(2048)),
            // Always said, so that the host can tell this client from an old one.
            ("blender", "", json!(true), json!(2048)),
            ("flutter", "0", Value::Null, Value::Null),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let sock = dir.path().join("mcp.sock");
            let listener = std::os::unix::net::UnixListener::bind(&sock).unwrap();
            let h = std::thread::spawn(move || {
                loop {
                    let mut s = listener.accept().unwrap().0;
                    let mut line = String::new();
                    std::io::BufReader::new(s.try_clone().unwrap())
                        .read_line(&mut line)
                        .unwrap();
                    let req: Value = serde_json::from_str(&line).unwrap();
                    if req["method"] == "tillandsias/exec" {
                        writeln!(s, "{}", json!({"id": 1, "result": {}})).unwrap();
                        writeln!(s, "{}", json!({"exit": 0})).unwrap();
                        return req["params"].clone();
                    }
                    let ready = tillandsias_browser_mcp::framing::tool_result_content(
                        json!({"state": "ready"}),
                    );
                    writeln!(s, "{}", json!({"id": 1, "result": ready})).unwrap();
                }
            });
            let Some(mut cmd) = shim(dir.path(), &sock, &["x"]) else {
                eprintln!("skip: no python3");
                return;
            };
            let out = cmd
                .env("TILLANDSIAS_LANE_TOOLCHAIN", toolchain)
                .env("TILLANDSIAS_GPU", said)
                .env("TILLANDSIAS_GPU_NEED_MIB", "2048")
                .output()
                .unwrap();
            assert!(out.status.success(), "{out:?}");
            let p = h.join().unwrap();
            assert_eq!((&p["gpu"], &p["gpu_need_mib"]), (&gpu, &need), "{p}");
        }
    }

    /// 1776-v1t4: a host that answers "busy, try again in 9 min" makes the
    /// shim say so and exit EX_TEMPFAIL (75), instead of holding the agent's
    /// command for nine minutes or reporting a failure.
    #[test]
    fn shim_reports_a_long_wait_as_busy_and_exits_75() {
        let dir = tempfile::tempdir().unwrap();
        let sock = fake_prepare_host(
            dir.path(),
            json!({
                "state": "preparing",
                "toolchain": "flutter",
                "retry_after_s": 540,
                "message": "flutter is not ready yet: its toolchain image is still being prepared; try again in 9 min",
            }),
        );
        let Some(mut cmd) = shim(dir.path(), &sock, &["--version"]) else {
            eprintln!("skip: no python3");
            return;
        };
        let started = Instant::now();
        let out = cmd.output().unwrap();
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(75), "{stderr}");
        assert!(stderr.contains("try again in 9 min"), "{stderr}");
        assert!(!stderr.to_lowercase().contains("fail"), "{stderr}");
        assert!(
            started.elapsed() < Duration::from_secs(20),
            "it did not wait"
        );
    }

    fn shim(
        dir: &std::path::Path,
        sock: &std::path::Path,
        args: &[&str],
    ) -> Option<std::process::Command> {
        let python = ["/usr/bin/python3", "/usr/local/bin/python3"]
            .into_iter()
            .find(|p| std::path::Path::new(p).exists())?;
        let shim = std::path::PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("../../images/default/cli/flutter-lane");
        let mut cmd = std::process::Command::new(python);
        cmd.arg(shim)
            .args(args)
            .env("TILLANDSIAS_CONTROL_SOCKET", sock)
            .env("TILLANDSIAS_PROJECT", "demo")
            .env("TILLANDSIAS_PROJECT_ROOT", dir)
            .current_dir(dir);
        Some(cmd)
    }

    /// A lane host that records the first request line and refuses it.
    fn recording_host(dir: &std::path::Path) -> (std::path::PathBuf, std::path::PathBuf) {
        let sock = dir.join("rec.sock");
        let log = dir.join("request.json");
        let listener = std::os::unix::net::UnixListener::bind(&sock).unwrap();
        let log2 = log.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let mut writer = stream.try_clone().unwrap();
                let mut reader = std::io::BufReader::new(stream);
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 {
                    continue;
                }
                let req: Value = serde_json::from_str(line.trim()).unwrap();
                if req["method"] == "tillandsias/exec" {
                    std::fs::write(&log2, line.trim()).unwrap();
                    let _ = writeln!(
                        writer,
                        "{}",
                        json!({"jsonrpc": "2.0", "id": req["id"], "error": {"code": -1, "message": "recorded"}})
                    );
                } else {
                    let _ = writeln!(
                        writer,
                        "{}",
                        json!({"jsonrpc": "2.0", "id": req["id"], "result": tillandsias_browser_mcp::framing::tool_result_content(json!({"state": "ready"}))})
                    );
                }
            }
        });
        (sock, log)
    }

    /// 2017-flwt: from a worktree under <cache>/worktrees the shim asks the
    /// host to run there (cwd_root=cache); from a directory that is neither
    /// the project nor a cache worktree it refuses by name and asks nothing.
    #[test]
    fn shim_sends_a_cache_worktree_cwd_and_refuses_other_paths() {
        let dir = tempfile::tempdir().unwrap();
        let project = dir.path().join("src");
        let cache = dir.path().join("cache");
        let wt = cache.join("worktrees/feature-x/app");
        let elsewhere = cache.join("tmp");
        for d in [&project, &wt, &elsewhere] {
            std::fs::create_dir_all(d).unwrap();
        }
        let (sock, log) = recording_host(dir.path());
        let Some(mut cmd) = shim(&project, &sock, &["analyze"]) else {
            eprintln!("skip: no python3");
            return;
        };
        let out = cmd
            .env("TILLANDSIAS_PROJECT_CACHE", &cache)
            .current_dir(&wt)
            .output()
            .unwrap();
        let sent: Value =
            serde_json::from_str(&std::fs::read_to_string(&log).unwrap_or_else(|_| {
                panic!("no exec request: {}", String::from_utf8_lossy(&out.stderr))
            }))
            .unwrap();
        assert_eq!(sent["params"]["cwd_root"], "cache", "{sent}");
        assert_eq!(sent["params"]["cwd"], "worktrees/feature-x/app", "{sent}");
        std::fs::remove_file(&log).unwrap();

        let Some(mut cmd) = shim(&project, &sock, &["analyze"]) else {
            return;
        };
        let out = cmd
            .env("TILLANDSIAS_PROJECT_CACHE", &cache)
            .current_dir(&elsewhere)
            .output()
            .unwrap();
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_ne!(out.status.code(), Some(0), "{stderr}");
        assert!(stderr.contains("worktrees/<name>"), "{stderr}");
        assert!(!log.exists(), "a refused path still reached the host");

        // The checkout itself is unchanged: cwd_root=project.
        let Some(mut cmd) = shim(&project, &sock, &["analyze"]) else {
            return;
        };
        let _ = cmd
            .env("TILLANDSIAS_PROJECT_CACHE", &cache)
            .output()
            .unwrap();
        let sent: Value = serde_json::from_str(&std::fs::read_to_string(&log).unwrap()).unwrap();
        assert_eq!(sent["params"]["cwd_root"], "project", "{sent}");
        assert_eq!(sent["params"]["cwd"], "", "{sent}");
    }

    #[test]
    fn shim_streams_stdin_stdout_stderr_and_the_exit_code() {
        let dir = tempfile::tempdir().unwrap();
        let sock = fake_host(
            dir.path(),
            r#"read line; echo "got $line args=$*"; echo err-line >&2; exit 3"#,
        );
        // `run` is interactive (r/R/q), so its piped stdin is forwarded.
        let Some(mut cmd) = shim(dir.path(), &sock, &["run", "-d", "web-server"]) else {
            eprintln!("skip: no python3 on this host");
            return;
        };
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(b"hello\n").unwrap();
        let out = child.wait_with_output().unwrap();
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(
            out.status.code(),
            Some(3),
            "stdout={stdout} stderr={stderr}"
        );
        assert_eq!(stdout, "got hello args=run -d web-server\n");
        assert_eq!(stderr, "hello from the host\nerr-line\n");
    }

    /// A one-shot command never reads stdin (1637-5765): `bash -s <<EOF`
    /// with a `flutter create` line must run the lines after it, not hand
    /// them to flutter and exit 0. The toolchain sees EOF, and the shim
    /// leaves the caller's stdin where it was.
    #[test]
    fn shim_leaves_stdin_unread_for_a_one_shot_command() {
        use std::io::{Seek, SeekFrom};
        let dir = tempfile::tempdir().unwrap();
        let sock = fake_host(
            dir.path(),
            r#"if read line; then echo "swallowed $line"; else echo "eof args=$*"; fi"#,
        );
        let Some(mut cmd) = shim(dir.path(), &sock, &["create", "app"]) else {
            eprintln!("skip: no python3 on this host");
            return;
        };
        let mut script = tempfile::tempfile().unwrap();
        script.write_all(b"echo after-flutter\n").unwrap();
        script.seek(SeekFrom::Start(0)).unwrap();
        let mut probe = script.try_clone().unwrap();
        let out = cmd
            .stdin(Stdio::from(script))
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert_eq!(out.status.code(), Some(0), "stdout={stdout}");
        assert_eq!(stdout, "eof args=create app\n");
        assert_eq!(
            probe.stream_position().unwrap(),
            0,
            "the shim read the caller's stdin"
        );
    }

    #[test]
    fn shim_forwards_ctrl_c_to_the_toolchain() {
        let dir = tempfile::tempdir().unwrap();
        let sock = fake_host(
            dir.path(),
            r#"trap 'echo stopped-by-int; exit 7' INT; echo ready; while :; do sleep 0.05; done"#,
        );
        let Some(mut cmd) = shim(dir.path(), &sock, &["run", "-d", "web-server"]) else {
            eprintln!("skip: no python3 on this host");
            return;
        };
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        // Hard deadline: a lost INT must fail this test, not hang the gate.
        // Killing the shim closes its stdout (unblocking the reads below) and
        // makes the fake host stop the toolchain.
        let shim_pid = nix::unistd::Pid::from_raw(child.id() as i32);
        let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
        let watchdog = std::thread::spawn(move || {
            if done_rx.recv_timeout(Duration::from_secs(30)).is_err() {
                let _ = nix::sys::signal::kill(shim_pid, nix::sys::signal::Signal::SIGKILL);
                return true;
            }
            false
        });
        let mut stdout = std::io::BufReader::new(child.stdout.take().unwrap());
        let mut first = String::new();
        stdout.read_line(&mut first).unwrap();
        assert_eq!(first, "ready\n");
        signal_child(&child, nix::sys::signal::Signal::SIGINT);
        let mut rest = String::new();
        let _ = stdout.read_to_string(&mut rest);
        let status = child.wait().unwrap();
        let _ = done_tx.send(());
        assert!(
            !watchdog.join().unwrap(),
            "the toolchain never stopped on Ctrl-C within 30 s (INT lost); output: {first:?}{rest:?}"
        );
        assert_eq!(rest, "stopped-by-int\n");
        assert_eq!(status.code(), Some(7));
    }

    #[test]
    fn a_departed_shim_stops_the_toolchain() {
        let dir = tempfile::tempdir().unwrap();
        let marker = dir.path().join("still-running");
        let script: &'static str = Box::leak(
            format!(
                "echo ready; trap 'exit 0' TERM; while :; do touch '{}'; sleep 0.05; done",
                marker.display()
            )
            .into_boxed_str(),
        );
        let sock = fake_host(dir.path(), script);
        let Some(mut cmd) = shim(dir.path(), &sock, &["run"]) else {
            eprintln!("skip: no python3 on this host");
            return;
        };
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut stdout = std::io::BufReader::new(child.stdout.take().unwrap());
        let mut first = String::new();
        stdout.read_line(&mut first).unwrap();
        assert_eq!(first, "ready\n");
        // The forge side dies without a word: SIGKILL, no frames.
        child.kill().unwrap();
        child.wait().unwrap();
        // The host notices the disconnect and stops the program.
        std::thread::sleep(Duration::from_millis(600));
        std::fs::remove_file(&marker).unwrap();
        std::thread::sleep(Duration::from_millis(400));
        assert!(
            !marker.exists(),
            "the toolchain kept running after its shim was gone"
        );
    }

    /// 3025-9dji: two normal lake calls from one forge run in ONE container
    /// (today each started its own); a heavy call keeps its own, sized for it.
    /// 3030-wjgj: a 16 GiB pool admits three Mathlib-sized calls (5 GiB
    /// each); a fourth goes to a one-shot container instead of the pool's
    /// one memcg, and a finished call frees its slot. Red before: there was
    /// no admission, every normal call joined the pool.
    #[test]
    fn a_full_pool_sends_the_next_call_to_a_one_shot_container() {
        const GIB: u64 = 1 << 30;
        // 3045-em32: the pool scales with the host (half of it on a big one).
        assert_eq!(lean_pool_slots(Some(64 * GIB)), 6);
        assert_eq!(lean_pool_limit(Some(64 * GIB)), "32768m");
        assert_eq!(
            lean_memory_limit(Some(64 * GIB)),
            "16384m",
            "a session is unchanged"
        );
        assert_eq!(lean_pool_slots(None), 3);
        assert_eq!(lean_pool_slots(Some(14 * GIB)), 2);
        assert_eq!(lean_pool_slots(Some(4 * GIB)), 1);
        let pool = "tillandsias-p-lean-pool-admit-test";
        let held: Vec<_> = (0..3).map(|_| admit_to_pool(pool, 3)).collect();
        assert!(held.iter().all(Option::is_some));
        assert!(
            admit_to_pool(pool, 3).is_none(),
            "a fourth call must not join"
        );
        drop(held);
        assert!(
            admit_to_pool(pool, 3).is_some(),
            "a finished call frees its slot"
        );
    }

    /// 3030-wjgj: an exec the pool's memcg killed names itself to the caller
    /// (exit 137 with oom_kill rising), and keeps the pid file the
    /// disconnect kill reads and the call's own exit code.
    #[test]
    fn an_oom_killed_pool_call_says_so() {
        let s = pool_call_script("7-9");
        assert!(s.starts_with("echo $$ > /tmp/tl-lean-call-7-9.pid;"), "{s}");
        assert!(s.contains("/sys/fs/cgroup/memory.events"), "{s}");
        assert!(s.contains("-eq 137") && s.contains("oom-killed:"), "{s}");
        assert!(
            s.contains("memory_class heavy") && s.ends_with("exit $rc"),
            "{s}"
        );
    }

    /// 3030-wjgj follow-up: an overflow one-shot is started only when its
    /// ceiling fits what the host has free; never to be killed. Red before:
    /// one-shots started whatever the host had.
    #[test]
    fn a_one_shot_starts_only_when_its_ceiling_fits_the_host() {
        const GIB: u64 = 1 << 30;
        let total = 14 * GIB;
        let need = memory_arg_bytes("10752m");
        assert_eq!(need, 10752 << 20);
        assert!(one_shot_fits(need, 11 * GIB, 0, total), "yoga, idle");
        assert!(
            !one_shot_fits(need, 9 * GIB, 0, total),
            "less available than the ceiling"
        );
        // Started moments ago, not grown yet: MemAvailable still looks free,
        // the reservations say otherwise.
        assert!(!one_shot_fits(need, 11 * GIB, need, total));
        assert!(one_shot_fits(4 * GIB, 11 * GIB, 4 * GIB, total));
    }

    /// 3030-wjgj follow-up: a one-shot names its own OOM kill too, and its
    /// command (the image has no ENTRYPOINT) is wrapped in place, argv kept.
    #[test]
    fn a_one_shot_names_its_oom_kill_and_keeps_its_argv() {
        let s = one_shot_call_script();
        assert!(
            s.contains("-eq 137") && s.contains("oom-killed: this lean call's own container"),
            "{s}"
        );
        assert!(!s.contains("tl-lean-call-"), "no pool pid file: {s}");
        let req = parse_exec(
            &json!({"toolchain": "lean", "argv": ["lake", "build"], "memory_class": "heavy"}),
        )
        .unwrap();
        let mut a = build_exec_args(&req, "demo", "n", "v", "c", "0123456789abcdef", &[]);
        let image = a
            .iter()
            .position(|x| x.starts_with("localhost/tillandsias-lean:"))
            .unwrap();
        wrap_one_shot(&mut a, req.argv.len());
        assert_eq!(a[image + 1..image + 3], ["sh", "-c"]);
        assert_eq!(a[image + 4], "sh");
        assert_eq!(a[a.len() - 2..], ["lake", "build"]);
        assert!(!a.contains(&"tillandsias-lean".to_string()));
    }

    #[test]
    fn two_normal_lean_calls_share_one_container() {
        let call = |params: Value| parse_exec(&params).unwrap();
        let a = call(json!({"toolchain": "lean", "argv": ["lake", "build"]}));
        let b = call(
            json!({"toolchain": "lean", "argv": ["lake", "env", "lean", "X.lean"], "cwd": "sub"}),
        );
        let heavy =
            call(json!({"toolchain": "lean", "argv": ["lake", "build"], "memory_class": "heavy"}));
        let sized =
            call(json!({"toolchain": "lean", "argv": ["lake", "build"], "memory_mib": 30000}));
        assert!(uses_lean_pool(&a) && uses_lean_pool(&b));
        assert!(!uses_lean_pool(&heavy) && !uses_lean_pool(&sized));
        // 3030-wjgj: a queued build job's 18.7 GiB ceiling gets its own
        // container; a request that fits one slot may share.
        let build_job =
            call(json!({"toolchain": "lean", "argv": ["lake", "build"], "memory_mib": 19149}));
        let small =
            call(json!({"toolchain": "lean", "argv": ["lake", "build"], "memory_mib": 4096}));
        assert!(!uses_lean_pool(&build_job) && uses_lean_pool(&small));
        let pool = lean_pool_name("demo", "0123456789abcdef");
        assert_eq!(pool, "tillandsias-demo-lean-pool-0123456789ab");
        let ea = build_pool_exec_args(&a, "demo", &pool, "1-1");
        let eb = build_pool_exec_args(&b, "demo", &pool, "1-2");
        for e in [&ea, &eb] {
            assert_eq!(e[0], "exec", "{e:?}");
            assert!(e.contains(&pool), "both calls target the one pool: {e:?}");
        }
        assert!(
            eb.windows(2)
                .any(|w| w == ["--workdir", "/home/forge/src/demo/sub"])
        );
        assert_eq!(ea[ea.len() - 2..], ["lake", "build"]);
        assert!(ea.iter().any(|x| x.contains("/tmp/tl-lean-call-1-1.pid")));

        let start = build_pool_start_args(&a, "demo", &pool, "src", "cache", "f0rge", &[]);
        let j = start.join(" ");
        assert_eq!(start[0], "run");
        assert!(
            j.contains("--detach") && !j.contains("--interactive"),
            "{j}"
        );
        assert!(j.contains(&format!("--name {pool}")), "{j}");
        assert!(j.contains("tillandsias.toolchain.forge=f0rge"));
        // 3045-em32: the pool's memory, not one session's, exactly once.
        let pool_memory = format!("--memory={}", lean_pool_limit(host_mem_total_bytes()));
        assert_eq!(
            start.iter().filter(|x| x.starts_with("--memory=")).count(),
            1,
            "{j}"
        );
        assert!(start.contains(&pool_memory), "{pool_memory}: {j}");
        assert!(
            j.contains("--entrypoint sleep localhost/tillandsias-lean:v"),
            "{j}"
        );
        assert_eq!(start.last().map(String::as_str), Some("infinity"));
        assert!(
            !start.iter().any(|x| x == "lake"),
            "no call's argv in the pool: {j}"
        );
    }

    /// 3022-5sq8: `timeout N lake ...` kills only the `lake` front, never the
    /// lane client it started; the orphaned client held the socket open and
    /// the Lean container ran on (7+ minutes on macuahuitl). The client now
    /// dies with its parent, which closes the socket and stops the program.
    #[test]
    fn a_killed_caller_stops_the_toolchain() {
        let dir = tempfile::tempdir().unwrap();
        let marker = dir.path().join("still-running");
        let script: &'static str = Box::leak(
            format!(
                "echo ready; trap 'exit 0' TERM; while :; do touch '{}'; sleep 0.05; done",
                marker.display()
            )
            .into_boxed_str(),
        );
        let sock = fake_host(dir.path(), script);
        let Some(inner) = shim(dir.path(), &sock, &["run"]) else {
            eprintln!("skip: no python3 on this host");
            return;
        };
        // The caller: a parent that starts the shim and waits, like the lean
        // front's os.execute. It prints the shim's pid so an orphan can be reaped.
        let mut caller = std::process::Command::new("/bin/sh");
        caller
            .arg("-c")
            .arg("\"$0\" \"$@\" & echo \"$!\" >&2; wait")
            .arg(inner.get_program())
            .args(inner.get_args())
            .current_dir(dir.path());
        for (k, v) in inner.get_envs() {
            if let Some(v) = v {
                caller.env(k, v);
            }
        }
        let mut child = caller
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut err = std::io::BufReader::new(child.stderr.take().unwrap());
        let mut pid = String::new();
        err.read_line(&mut pid).unwrap();
        let shim_pid = nix::unistd::Pid::from_raw(pid.trim().parse().unwrap());
        let mut stdout = std::io::BufReader::new(child.stdout.take().unwrap());
        let mut first = String::new();
        stdout.read_line(&mut first).unwrap();
        assert_eq!(first, "ready\n", "premise: the toolchain started");
        // The caller dies (timeout's TERM, or a SIGKILL); the shim is not signalled.
        child.kill().unwrap();
        child.wait().unwrap();
        std::thread::sleep(Duration::from_millis(800));
        let _ = std::fs::remove_file(&marker);
        std::thread::sleep(Duration::from_millis(400));
        let ran_on = marker.exists();
        let _ = nix::sys::signal::kill(shim_pid, nix::sys::signal::Signal::SIGKILL);
        assert!(
            !ran_on,
            "the toolchain kept running after its caller was killed"
        );
    }

    #[test]
    fn a_tty_session_gives_the_toolchain_a_terminal_input_and_resize() {
        let dir = tempfile::tempdir().unwrap();
        let sock = fake_host(
            dir.path(),
            r#"tty -s && echo is-a-tty; read line; echo "got:$line"; stty size; exit 4"#,
        );
        let mut s = UnixStream::connect(&sock).unwrap();
        let req = json!({"jsonrpc": "2.0", "id": 9, "method": "tillandsias/exec",
            "params": {"toolchain": "flutter", "argv": [], "tty": true, "rows": 24, "cols": 80}});
        writeln!(s, "{req}").unwrap();
        let mut reader = std::io::BufReader::new(s.try_clone().unwrap());
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        let first: Value = serde_json::from_str(line.trim()).unwrap();
        assert_eq!(first["result"]["tty"], true, "{first}");
        writeln!(s, "{}", json!({"winch": [40, 100]})).unwrap();
        std::thread::sleep(Duration::from_millis(200));
        let input = base64::engine::general_purpose::STANDARD.encode(b"abc\r");
        writeln!(s, "{}", json!({"in": input})).unwrap();
        let mut output = Vec::new();
        let code = loop {
            line.clear();
            if reader.read_line(&mut line).unwrap() == 0 {
                panic!(
                    "no exit frame; output so far: {}",
                    String::from_utf8_lossy(&output)
                );
            }
            let f: Value = serde_json::from_str(line.trim()).unwrap();
            if let Some(out) = f["out"].as_str() {
                assert_eq!(f["fd"], 1, "a tty session merges onto fd 1");
                output.extend(
                    base64::engine::general_purpose::STANDARD
                        .decode(out)
                        .unwrap(),
                );
            } else if let Some(code) = f["exit"].as_i64() {
                break code;
            }
        };
        let text = String::from_utf8_lossy(&output);
        assert_eq!(code, 4, "{text}");
        assert!(text.contains("is-a-tty"), "{text}");
        assert!(text.contains("got:abc"), "{text}");
        assert!(
            text.contains("40 100"),
            "the resize did not reach the terminal: {text}"
        );
    }

    #[test]
    fn a_web_server_run_is_routed_with_host_chosen_listen_flags() {
        let v = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let routed = dev_server_argv(&v(&["run", "-d", "web-server"])).unwrap();
        assert_eq!(
            routed,
            v(&[
                "run",
                "-d",
                "web-server",
                "--web-hostname=0.0.0.0",
                "--web-port=8080",
                "--no-web-resources-cdn"
            ])
        );
        // The agent's own listen flags are replaced, in both spellings, and
        // a CDN request is overridden: the window cannot reach the CDN.
        let routed = dev_server_argv(&v(&[
            "run",
            "--device-id=web-server",
            "--web-port",
            "5000",
            "--web-hostname=127.0.0.1",
            "--web-resources-cdn",
            "--release",
        ]))
        .unwrap();
        assert_eq!(
            routed,
            v(&[
                "run",
                "--device-id=web-server",
                "--release",
                "--web-hostname=0.0.0.0",
                "--web-port=8080",
                "--no-web-resources-cdn"
            ])
        );
        assert!(dev_server_argv(&v(&["run", "-dweb-server"])).is_some());
        // Anything else is not a dev server and is left alone.
        assert_eq!(dev_server_argv(&v(&["run", "-d", "chrome"])), None);
        assert_eq!(dev_server_argv(&v(&["build", "web"])), None);
        assert_eq!(dev_server_argv(&v(&["pub", "add", "flame"])), None);
        assert_eq!(dev_server_argv(&[]), None);
    }

    #[test]
    fn a_web_build_defaults_to_the_sdk_served_canvaskit_and_keeps_a_chosen_cdn_flag() {
        let v = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(
            web_build_argv(&v(&["build", "web", "--release"])),
            Some(v(&["build", "web", "--release", "--no-web-resources-cdn"]))
        );
        assert_eq!(
            web_build_argv(&v(&["--verbose", "build", "web"])),
            Some(v(&["--verbose", "build", "web", "--no-web-resources-cdn"]))
        );
        // NEGATIVE CONTROL: a CDN choice the caller made is passed through.
        assert_eq!(
            web_build_argv(&v(&["build", "web", "--web-resources-cdn"])),
            None
        );
        assert_eq!(
            web_build_argv(&v(&["build", "web", "--no-web-resources-cdn"])),
            None
        );
        // Other builds and commands are left alone.
        assert_eq!(web_build_argv(&v(&["build", "apk"])), None);
        assert_eq!(web_build_argv(&v(&["run", "-d", "web-server"])), None);
        assert_eq!(web_build_argv(&v(&["pub", "get"])), None);
        assert_eq!(web_build_argv(&[]), None);
    }

    /// 1788-qlwq slice 13: the forge's standalone `dart` is the Dart its
    /// Flutter bundles. kumbia-kombat measured 3.12.1 against Flutter
    /// 3.47.7's 3.13.5, so `dart run` refused the project's SDK constraint.
    /// A Flutter bump fails here until its bundled Dart is added to the table
    /// and lib-common.sh's DART_SDK_VERSION follows.
    #[test]
    fn the_forge_dart_pin_is_the_dart_the_flutter_image_bundles() {
        let root = std::path::PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("../..");
        let read = |p: &str| std::fs::read_to_string(root.join(p)).unwrap();
        let containerfile = read("images/flutter/Containerfile");
        let flutter = containerfile
            .lines()
            .find_map(|l| l.strip_prefix("ARG FLUTTER_VERSION="))
            .expect("images/flutter/Containerfile pins FLUTTER_VERSION")
            .trim();
        // From the Flutter release notes (releases_linux.json dart_sdk_version).
        let bundled = match flutter {
            "3.47.7" => "3.13.5",
            other => panic!("add the Dart that Flutter {other} bundles to this table"),
        };
        let lib = read("images/default/lib-common.sh");
        let pinned = lib
            .lines()
            .find_map(|l| l.strip_prefix("DART_SDK_VERSION=\""))
            .and_then(|v| v.strip_suffix('"'))
            .expect("lib-common.sh pins DART_SDK_VERSION=\"…\"");
        assert_eq!(
            pinned, bundled,
            "standalone dart must match Flutter {flutter}"
        );
        assert!(
            lib.contains("/release/${DART_SDK_VERSION}/sdk/"),
            "ensure_dart_sdk fetches the pinned version"
        );
    }

    /// 1788-qlwq slice 13: a bump reaches an EXISTING forge. The SDK lives in
    /// the persistent project cache, and ensure_dart_sdk used to skip whenever
    /// any dart was there, so a pin bump never upgraded it. The real function
    /// runs here with stub curl/unzip.
    #[test]
    #[cfg(unix)]
    fn ensure_dart_sdk_replaces_a_stale_cached_sdk_and_keeps_it_when_the_fetch_fails() {
        let root = std::path::PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("../..");
        let lib = root.join("images/default/lib-common.sh");
        let t = tempfile::tempdir().unwrap();
        let bin = t.path().join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let w = |name: &str, body: &str| {
            use std::os::unix::fs::PermissionsExt;
            let p = bin.join(name);
            std::fs::write(&p, body).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        };
        // curl: log the URL; fail when CURL_FAIL is set; else write the archive.
        w(
            "curl",
            "#!/bin/sh\nfor a; do case \"$a\" in https://*) echo \"$a\" >> \"$LOG\";; esac; done\n\
             [ -z \"$CURL_FAIL\" ] || exit 22\n\
             while [ $# -gt 0 ]; do [ \"$1\" = -o ] && { echo zip > \"$2\"; }; shift; done\n",
        );
        // unzip -qo <archive> -d <dir>: lay down an SDK carrying the new version.
        w(
            "unzip",
            "#!/bin/sh\nd=\"$4\"\nmkdir -p \"$d/dart-sdk/bin\"\n\
             printf '#!/bin/sh\\n' > \"$d/dart-sdk/bin/dart\"; chmod +x \"$d/dart-sdk/bin/dart\"\n\
             echo NEW > \"$d/dart-sdk/version\"\n",
        );
        let run = |cache_version: Option<&str>, fail: bool| -> (String, String) {
            let cache = t.path().join("cache");
            let _ = std::fs::remove_dir_all(&cache);
            if let Some(v) = cache_version {
                let sdk = cache.join("dart/dart-sdk");
                std::fs::create_dir_all(sdk.join("bin")).unwrap();
                std::fs::write(sdk.join("bin/dart"), "#!/bin/sh\n").unwrap();
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(
                    sdk.join("bin/dart"),
                    std::fs::Permissions::from_mode(0o755),
                )
                .unwrap();
                std::fs::write(sdk.join("version"), format!("{v}\n")).unwrap();
            }
            let log = t.path().join("curl.log");
            let _ = std::fs::remove_file(&log);
            let script = format!(
                "trace_lifecycle() {{ :; }}\n_forge_uname_arch() {{ echo aarch64; }}\n\
                 eval \"$(sed -n '/^DART_SDK_VERSION=/p;/^ensure_dart_sdk()/,/^}}/p' '{}')\"\n\
                 ensure_dart_sdk\n",
                lib.display()
            );
            let out = std::process::Command::new("bash")
                .arg("-c")
                .arg(&script)
                .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
                .env("PROJECT_CACHE", &cache)
                .env("LOG", &log)
                .env("CURL_FAIL", if fail { "1" } else { "" })
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{}",
                String::from_utf8_lossy(&out.stderr)
            );
            (
                std::fs::read_to_string(&log).unwrap_or_default(),
                std::fs::read_to_string(cache.join("dart/dart-sdk/version"))
                    .unwrap_or_default()
                    .trim()
                    .to_string(),
            )
        };
        let lib_text = std::fs::read_to_string(&lib).unwrap();
        let pin = lib_text
            .lines()
            .find_map(|l| l.strip_prefix("DART_SDK_VERSION=\""))
            .and_then(|v| v.strip_suffix('"'))
            .expect("DART_SDK_VERSION pin");
        // A stale cached SDK is replaced with the pinned one.
        let (fetched, version) = run(Some("3.12.1"), false);
        assert!(
            fetched.contains(&format!(
                "/release/{pin}/sdk/dartsdk-linux-arm64-release.zip"
            )),
            "{fetched}"
        );
        assert_eq!(version, "NEW");
        // NEGATIVE CONTROL: the pinned SDK already there is not fetched again.
        let (fetched, version) = run(Some(pin), false);
        assert_eq!(fetched, "", "a current SDK is never refetched");
        assert_eq!(version, pin);
        // A failed fetch keeps the old SDK working rather than deleting it.
        let (_, version) = run(Some("3.12.1"), true);
        assert_eq!(version, "3.12.1");
    }

    /// 1776-pr0g: prepare reads progress through the one shared parser,
    /// which also reads a multi-stage build's prefixed STEP line.
    #[test]
    fn image_build_progress_is_the_toolchain_parser() {
        let dir = std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR");
        let src = std::fs::read_to_string(std::path::Path::new(&dir).join("src/toolchain_exec.rs"))
            .expect("read toolchain_exec.rs");
        assert!(src.contains(concat!(
            "image_build_progress::",
            "image_build_progress(toolchain)"
        )));
        assert!(
            !src.contains(concat!("fn parse_", "step(")),
            "no private parser remains"
        );
        let log = "[tillandsias] building image flutter (t, digest_missing); x\n[2/3] STEP 12/14: COPY . .\n";
        assert_eq!(
            crate::image_build_progress::progress_in_log("flutter", log),
            Some((12, 14, "copying files".to_string()))
        );
    }

    /// 2069-f58n: a lane host that accepts, reads each request, answers
    /// `toolchain_prepare` with ready when `ready_prepare`, answers an exec
    /// with `exec_reply` when given, then holds the connection open and says
    /// nothing more: the half-dead host of a tray handover.
    fn silent_host(
        dir: &std::path::Path,
        ready_prepare: bool,
        exec_reply: Option<Value>,
    ) -> std::path::PathBuf {
        let sock = dir.join("silent.sock");
        let listener = std::os::unix::net::UnixListener::bind(&sock).unwrap();
        std::thread::spawn(move || {
            let mut held = Vec::new();
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let mut writer = stream.try_clone().unwrap();
                let mut reader = std::io::BufReader::new(stream);
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 {
                    continue;
                }
                let req: Value = serde_json::from_str(line.trim()).unwrap();
                let answer = if req["method"] == "tillandsias/exec" {
                    exec_reply
                        .clone()
                        .map(|r| json!({"jsonrpc": "2.0", "id": req["id"], "result": r}))
                } else if ready_prepare {
                    Some(
                        json!({"jsonrpc": "2.0", "id": req["id"], "result": tillandsias_browser_mcp::framing::tool_result_content(json!({"state": "ready"}))}),
                    )
                } else {
                    None
                };
                if let Some(a) = answer {
                    let _ = writeln!(writer, "{a}");
                }
                held.push((reader, writer));
            }
        });
        sock
    }

    /// Run `cmd` for at most `limit`; a run past it is killed and reported
    /// as `None`, so a regression to the old hang fails instead of hanging.
    fn output_within(
        mut cmd: std::process::Command,
        limit: Duration,
    ) -> Option<std::process::Output> {
        let mut child = cmd
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + limit;
        while Instant::now() < deadline {
            if let Ok(Some(_)) = child.try_wait() {
                return Some(child.wait_with_output().unwrap());
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        let _ = child.kill();
        let _ = child.wait();
        None
    }

    /// The shim's "the host cannot run it" exit (EX_UNAVAILABLE).
    const UNAVAILABLE_EXIT: i32 = 69;

    /// 2069-f58n: a host that accepted the prepare request and never answered
    /// held the client in S with 0 s CPU for 40 min. It must name the silent
    /// host and exit 69 within the reply timeout.
    #[test]
    fn shim_names_a_host_that_accepts_and_never_answers() {
        let dir = tempfile::tempdir().unwrap();
        let sock = silent_host(dir.path(), false, None);
        let Some(mut cmd) = shim(dir.path(), &sock, &["test", "-j", "2"]) else {
            eprintln!("skip: no python3");
            return;
        };
        cmd.env("TILLANDSIAS_FLUTTER_LANE_REPLY_TIMEOUT_S", "1");
        let out = output_within(cmd, Duration::from_secs(20))
            .expect("the shim hung on a host that never answered");
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(UNAVAILABLE_EXIT), "{stderr}");
        assert!(stderr.contains("host_lane=silent"), "{stderr}");
        assert!(stderr.contains("toolchain_prepare"), "{stderr}");
    }

    /// 2069-f58n: a session the host started with a heartbeat promise, then
    /// went silent on, is named as such instead of held forever.
    #[test]
    fn shim_names_a_host_that_goes_silent_mid_session() {
        let dir = tempfile::tempdir().unwrap();
        let sock = silent_host(
            dir.path(),
            true,
            Some(json!({"session": "test", "tty": false, "heartbeat_s": 0.25})),
        );
        let Some(cmd) = shim(dir.path(), &sock, &["test", "-j", "2"]) else {
            eprintln!("skip: no python3");
            return;
        };
        let out = output_within(cmd, Duration::from_secs(20))
            .expect("the shim hung on a session that went silent");
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(UNAVAILABLE_EXIT), "{stderr}");
        assert!(stderr.contains("host_lane=silent"), "{stderr}");
    }

    /// 2069-f58n: the host's heartbeat keeps a long, quiet, healthy session
    /// alive past the client's silence limit (four heartbeats).
    #[test]
    fn a_quiet_session_survives_on_heartbeats() {
        let dir = tempfile::tempdir().unwrap();
        let sock = fake_host_with(dir.path(), "sleep 3; echo done", Duration::from_millis(250));
        let Some(cmd) = shim(dir.path(), &sock, &["test"]) else {
            eprintln!("skip: no python3");
            return;
        };
        let out = output_within(cmd, Duration::from_secs(20)).expect("the shim hung");
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(0), "{stderr}");
        assert_eq!(String::from_utf8_lossy(&out.stdout), "done\n", "{stderr}");
    }
}
