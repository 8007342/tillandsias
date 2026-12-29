// @trace order:1252-hsrz, order:1367-q9yc, spec:ci-release
//
// lua_predicate.rs — two predicate classes, and the cacheable one CANNOT REACH
// THE SHELL because the symbol is not in its environment.
//
// Pure shims (order 1367-q9yc) expose repo-rooted `fs.read` and `expect.*`
// assertions to both classes, enabling predicates to read repo files and
// assert values without invoking a shell or impure host tools.
//
// ── WHY THIS EXISTS AND WHAT IT IS NOT ──────────────────────────────────────
//
// OPERATOR DIRECTIVE 2026-09-18: an agent inside the forge has "no place to
// recompile their own binary when adding specs or work implementation". If
// predicates are Rust, a forge agent cannot validate a spec it just wrote. That
// makes the dynamic layer a RUNTIME REQUIREMENT, not a convenience.
//
// THIS DOES NOT REOPEN 920-pxg6. That audit pinned Lua to deterministic
// data-in/data-out work and deleted a PHANTOM sandbox claim from lua_runtime.rs.
// The division of labour survives intact: Lua DECLARES and DECIDES; Rust
// (1252-fg9e, tillandsias-exec) SPAWNS, owns fds, enforces timeouts and reaps.
// Nothing here moves fork/exec into Lua — `expert.shell` hands an argv vector to
// the Rust executor and gets a value back.
//
// ── CONTAINMENT: WHAT IT IS, AND WHAT IT IS NOT ─────────────────────────────
//
// CONTAINMENT IS: (1) a small audited verb set, enumerable at runtime via
// `expert.verbs()` and pinned by a test, and (2) the forge's existing container
// boundary.
//
// SELINUX IS NOT RELIED UPON AND MUST NOT BE CITED HERE. The SELinux policies in
// this project are PROSE — not enforced, not scoped, not required anywhere.
// Claiming SELinux containment would recreate precisely the phantom that
// 920-pxg6 deleted from lua_runtime.rs. If you are reading this looking for the
// guarantee, there isn't one beyond the two items above.
//
// PROVENANCE IS NOT SOLVED HERE, and this row does not close it. Today `lua/` is
// trusted code in the checkout. A forge agent authoring a predicate for
// uncommitted work moves the boundary from "code we shipped" to "code an agent
// just wrote". Bounding blast radius by the verb set is the mitigation this
// module delivers; SIGNING OR ATTESTING predicate provenance is a separate row
// and nothing here should be read as having addressed it.
//
// ── THE CACHE PURITY TRAP, WHICH IS WHY THERE ARE TWO CLASSES ───────────────
//
// The performance case wants cached predicate results. A cached result is sound
// only if the predicate is genuinely pure — and the moment a shell verb is in
// scope, predicates OBSERVE THE WORLD and are not. Cache those and you get stale
// verdicts indistinguishable from fresh ones: a green gate that ran nothing,
// which is the failure this whole programme exists to prevent.
//
// THE ENFORCEMENT IS STRUCTURAL, NOT DOCUMENTARY. A `Cacheable` predicate's
// environment simply DOES NOT CONTAIN `expert.shell`, so calling it raises
// "attempt to call a nil value" at call time. A documented rule drifts the first
// time someone is in a hurry; an absent symbol does not.
//
// `expert.now_ms` IS ALSO WITHHELD FROM THE CACHEABLE CLASS, and that is a
// finding rather than an inherited rule. The existing runtime exposes it to
// everything, and a clock read is an observation of the world exactly as a shell
// call is: a predicate that branches on `now_ms` and is then cached returns an
// answer computed at a time that has passed. The shell verb is the loud case;
// the clock is the quiet one, and a purity boundary that admits it is not a
// purity boundary.

use crate::lua_runtime::LuaError;
use mlua::prelude::*;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

// @trace order:1534-puyz
#[path = "lua_process.rs"]
pub(crate) mod script_process;

/// Which capabilities a predicate is given, and therefore whether its result may
/// be cached. The class is what the environment is built FROM, not a label
/// attached to it afterwards.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PredicateClass {
    /// Pure: no shell, no clock. Results MAY be cached.
    Cacheable,
    /// Observes the world: shell and clock available. Results are NEVER cached.
    Observing,
}

impl PredicateClass {
    /// The audited verb set for this class, sorted. `expert.verbs()` returns
    /// exactly this, and a test pins it — so WIDENING THE CAPABILITY SET IS A
    /// VISIBLE DIFF rather than an accident.
    pub fn verbs(self) -> &'static [&'static str] {
        match self {
            // log_info is present in the pure class deliberately: it writes to
            // stderr and cannot affect the value the predicate returns, so it is
            // observationally pure with respect to the result being cached.
            PredicateClass::Cacheable => &["log_info", "verbs"],
            PredicateClass::Observing => &["log_info", "now_ms", "shell", "verbs"],
        }
    }

    /// Whether a result from this class may be served from cache.
    pub fn is_cacheable(self) -> bool {
        matches!(self, PredicateClass::Cacheable)
    }
}

/// What `expert.shell{...}` returns to Lua, mirroring tillandsias_exec::Output.
/// Three SEPARATE values plus the run identity — a predicate can tell stdout
/// from stderr, and a stale artifact from a fresh one.
pub(crate) fn shell_result_to_lua(lua: &Lua, out: tillandsias_exec::Output) -> LuaResult<LuaTable> {
    let t = lua.create_table()?;
    t.set("stdout", String::from_utf8_lossy(&out.stdout).to_string())?;
    t.set("stderr", String::from_utf8_lossy(&out.stderr).to_string())?;
    t.set("run_id", out.run.as_str().to_string())?;
    t.set("truncated", out.truncated)?;
    t.set("dropped", out.dropped)?;
    match out.completion {
        tillandsias_exec::Completion::Exited(code) => {
            t.set("status", "exited")?;
            t.set("code", code)?;
            // Same rule as proc.run: a clipped capture is not ok (1443-esm5).
            t.set("ok", code == 0 && !out.truncated)?;
        }
        tillandsias_exec::Completion::Signaled(sig) => {
            t.set("status", "signaled")?;
            t.set("signal", sig)?;
            t.set("ok", false)?;
        }
        // A killed child produced NO exit status, so none is invented. A
        // predicate that wants to branch on "timed out" reads `status`, and
        // cannot mistake it for an ordinary non-zero exit.
        tillandsias_exec::Completion::TimedOut { after } => {
            t.set("status", "timed_out")?;
            t.set("after_ms", after.as_millis() as u64)?;
            t.set("ok", false)?;
        }
    }
    Ok(t)
}

/// Fields `proc.run{...}` accepts (design section 4.1). Anything else is a
/// programmer error and RAISES: `timeout` misspelt for `timeout_ms` must not
/// silently become "no deadline" (order 1384-aixy).
pub const PROC_RUN_FIELDS: &[&str] = &[
    "argv",
    "cwd",
    "env",
    "env_unset",
    "stdin",
    "timeout_ms",
    "group",
    "detach",
    "capture_bytes",
    "allow_truncated",
];

/// The default deadline, 300 s, per the design. `timeout_ms = 0` means NO
/// deadline and has to be written out.
pub const PROC_RUN_DEFAULT_TIMEOUT_MS: u64 = 300_000;

/// A child command for `argv` whose environment comes from THE builder,
/// ORDER 2969-m5zx. A PATH a native Windows child can use, from one a script joined with `:` as
/// every other system does. `W/bin:` before the inherited `;` list glues its
/// first two entries together, so neither a stub nor bash is found. Entries end
/// at `;` and at any `:` that is not a drive's; `/c/x` becomes `C:/x`, and
/// `/usr/bin` and `/bin` are Git's own when `git_root` names it.
fn windows_path_list(list: &str, git_root: Option<&str>) -> String {
    let mut out: Vec<String> = Vec::new();
    for mut rest in list.split(';') {
        while !rest.is_empty() {
            let b = rest.as_bytes();
            let drive = b.len() > 2
                && b[0].is_ascii_alphabetic()
                && b[1] == b':'
                && matches!(b[2], b'/' | b'\\');
            let from = if drive { 2 } else { 0 };
            let end = rest[from..].find(':').map_or(rest.len(), |i| from + i);
            let entry = &rest[..end];
            rest = rest.get(end + 1..).unwrap_or("");
            match git_root {
                _ if entry.is_empty() => {}
                Some(g) if entry == "/bin" || entry.starts_with("/usr/") => {
                    out.push(format!("{g}{entry}"))
                }
                _ => out.push(host_path_str(entry).into_owned()),
            }
        }
    }
    out.join(";")
}

/// ORDER 2973-rqxz. The program Windows can start, from the path a script names:
/// `/c/x/y.sh` is `C:/x/y.sh`, and `/bin/x` and `/usr/bin/x` are Git's own.
/// Git's `bin` holds the launchers for bash and sh, `usr/bin` all the rest.
fn windows_program(program: &str, git_root: Option<&str>) -> String {
    let name = program
        .strip_prefix("/usr/bin/")
        .or_else(|| program.strip_prefix("/bin/"));
    match (name, git_root) {
        (Some(n), Some(g)) if Path::new(&format!("{g}/bin/{n}.exe")).is_file() => {
            format!("{g}/bin/{n}")
        }
        (Some(n), Some(g)) => format!("{g}/usr/bin/{n}"),
        _ => host_path_str(program).into_owned(),
    }
}

/// ORDER 2979-zyid. Git's `env` searches the PATH it is given as an argument, and
/// only in the POSIX form: `C:/x` ends at its colon there, so `env PATH=... bash`
/// finds nothing. Rewrites each `PATH=` among env's own assignments, which end at
/// the first argument that is neither an option nor a NAME=value.
fn posix_path_for_env(argv: &mut [String], git_root: Option<&str>) {
    let Some((program, args)) = argv.split_first_mut() else {
        return;
    };
    let name = program.rsplit(['/', '\\']).next().unwrap_or("");
    if name.trim_end_matches(".exe") != "env" {
        return;
    }
    for a in args
        .iter_mut()
        .take_while(|a| a.starts_with('-') || a.contains('='))
    {
        let Some(list) = a.strip_prefix("PATH=") else {
            continue;
        };
        let posix = windows_path_list(list, git_root)
            .split(';')
            .map(|e| {
                let e = e.replace('\\', "/");
                match e.split_once(":/") {
                    Some((d, rest)) if d.len() == 1 => format!("/{}/{rest}", d.to_lowercase()),
                    _ => e,
                }
            })
            .collect::<Vec<_>>()
            .join(":");
        *a = format!("PATH={posix}");
    }
}

/// Git for Windows' root, asked of git once.
fn git_root() -> Option<&'static str> {
    static ROOT: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    ROOT.get_or_init(|| {
        let o = std::process::Command::new("git")
            .arg("--exec-path")
            .output()
            .ok()?;
        // <root>/<mingw64|ucrt64>/libexec/git-core
        let root = Path::new(String::from_utf8_lossy(&o.stdout).trim())
            .ancestors()
            .nth(3)?
            .to_path_buf();
        root.join("usr/bin")
            .is_dir()
            .then(|| root.to_string_lossy().into_owned())
    })
    .as_deref()
}

/// `child_env::ChildEnv` (order 2031-dwwy, design 2029-39bt §4): EVERY Lua door
/// builds its command here — proc.run, proc.spawn, proc.chain and the legacy
/// sh.run / expert.shell — so "which variables reach a check" has one answer
/// (order 1551-nyzb: sh.run used to inherit the caller's whole environment).
/// `call` is the door's per-call `env` literals; a class-A name among them
/// refuses the call (the error names the variable and its class, never a value).
pub(crate) fn base_env_command(
    argv: Vec<String>,
    call: &[(String, String)],
    unset: &[String],
) -> Result<tillandsias_exec::Command, crate::child_env::EnvRefusal> {
    let mut argv = argv;
    if cfg!(windows)
        && let Some(program) = argv.first_mut()
    {
        *program = windows_program(program, git_root());
        posix_path_for_env(&mut argv, git_root());
    }
    Ok(crate::child_env::ChildEnv::for_call(call, unset)?.command(argv))
}

/// The cwd a door runs in when the call names none: the repository root, else
/// the process cwd. Resolve it ONCE per call and hand that same value to the
/// policy gate and to the child, or the policy judges one directory while the
/// child acts in another (order 1551-nyzb).
pub(crate) fn default_cwd() -> std::io::Result<PathBuf> {
    find_repo_root().or_else(|_| std::env::current_dir())
}

/// ORDER 1551-nyzb. `sh.run{...}` / `expert.shell{...}`: the legacy positional
/// door, held to the same three rules as `proc.run`. Both installers (the
/// predicate environment below and the script host in lua_process.rs) call
/// this, so the rules cannot drift between them again.
///
/// MEASURED BEFORE THE FIX, runner started in a directory other than the
/// repository root: `proc.run{argv={'rm','-r','victim'}}` answered
/// `consent:policy:workspace-destroy` while `sh.run{'rm','-r','victim'}`
/// exited 0 and the directory was gone — the gate was asked about the root
/// (`cwd: None`) and the child ran in the inherited cwd. So:
///
/// 1. the cwd is resolved once and is the cwd of BOTH the policy request and
///    the child;
/// 2. the child starts from the base environment, not the caller's;
/// 3. a call without `timeout_ms` gets the default deadline, and `0` means no
///    deadline and has to be written out (it used to mean "already expired").
pub(crate) fn prepare_shell(
    argv: Vec<String>,
    timeout_ms: Option<u64>,
) -> LuaResult<tillandsias_exec::Command> {
    let cwd = default_cwd().map_err(|e| {
        mlua::Error::RuntimeError(format!("sh.run: cannot resolve effective cwd: {e}"))
    })?;
    if let Some(d) = policy_gate(&argv, Some(&cwd), "sh.run", &[]) {
        return Err(mlua::Error::RuntimeError(format!(
            "{}\n  why: {}\n  remedy: {}",
            d.token,
            d.why.unwrap_or_default(),
            d.remedy.unwrap_or_default()
        )));
    }
    let mut cmd = base_env_command(argv, &[], &[])
        .map_err(|r| mlua::Error::RuntimeError(format!("sh.run: {}", r.lines())))?
        .current_dir(&cwd);
    let timeout_ms = timeout_ms.unwrap_or(PROC_RUN_DEFAULT_TIMEOUT_MS);
    if timeout_ms > 0 {
        cmd = cmd.timeout(std::time::Duration::from_millis(timeout_ms));
    }
    Ok(cmd)
}

/// ORDER 1443-isrk: ask the command policy before spawning. `None` means the
/// request is allowed; `Some` carries the deny or consent decision, and the
/// caller must NOT spawn. The host kind comes from the host's own evidence
/// (never a flag), the regime from `TILLANDSIAS_POLICY_REGIME` (default
/// `interactive`), and the workspace is the repository root.
pub fn policy_gate(
    argv: &[String],
    cwd: Option<&Path>,
    caller: &str,
    env: &[(String, String)],
) -> Option<crate::command_policy::Decision> {
    use crate::command_policy as cp;
    let here = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let root = find_repo_root().unwrap_or_else(|_| here.clone());
    let protected = cp::protected_refs(&root);
    let (seed, load) = cp::load_seed(&root, None, &protected);
    let regime = std::env::var("TILLANDSIAS_POLICY_REGIME")
        .ok()
        .filter(|r| cp::REGIMES.contains(&r.as_str()))
        .unwrap_or_else(|| "interactive".to_string());
    let req = cp::Request {
        argv: argv.to_vec(),
        cwd: cwd.map(Path::to_path_buf).unwrap_or_else(|| root.clone()),
        workspace: root.clone(),
        host_kind: cp::read_host_kind(&root).kind,
        regime,
        caller: caller.to_string(),
        env: env.to_vec(),
        script: script_rel(&root),
    };
    let d = cp::decide_execution(
        &req,
        seed.as_ref(),
        &load,
        &protected,
        &cp::ConsentCtx::from_env(&root),
    );
    cp::audit_decision(&req, &d, None);
    (d.strictness != cp::Strictness::Allow).then_some(d)
}

/// `proc.run{argv=..., cwd, env, env_unset, stdin, timeout_ms, group}` (order 1384-aixy,
/// design section 4.1): one process, run to completion, returned as a VALUE.
/// A non-zero exit, a signal and a timeout are all DATA; only programmer
/// errors raise. proc.run remains synchronous; the scoped script runner adds
/// async proc.spawn/line delivery (1534-puyz) and composition (1538-pwdr).
pub(crate) enum PreparedProc {
    Refused(LuaTable),
    Command {
        argv: Vec<String>,
        command: tillandsias_exec::Command,
    },
}

// @trace order:1538-pwdr
// No Lua values survive validation. In particular, authorization may consume
// consent only when a snapshotted stage is actually about to execute.
pub(crate) struct ProcSnapshot {
    pub argv: Vec<String>,
    pub command: tillandsias_exec::Command,
    pub cwd: PathBuf,
    pub explicit_stdin: bool,
    /// The `env` table's additions, for the policy decision (1760-nn6u).
    pub env: Vec<(String, String)>,
}

// @trace order:1534-puyz
// Validate the WHOLE call before the execution gate can consume consent.
pub(crate) fn prepare_proc(
    lua: &Lua,
    spec: LuaTable,
    caller: &str,
    managed_group: bool,
) -> LuaResult<PreparedProc> {
    authorize_proc(lua, validate_proc(spec, caller, managed_group)?, caller)
}

pub(crate) fn validate_proc(
    spec: LuaTable,
    caller: &str,
    managed_group: bool,
) -> LuaResult<ProcSnapshot> {
    let err = |m: String| mlua::Error::RuntimeError(format!("{caller}: {m}"));

    for pair in spec.clone().pairs::<LuaValue, LuaValue>() {
        let (k, _) = pair?;
        match k {
            LuaValue::String(s) => {
                let key = s.to_str()?.to_string();
                if !PROC_RUN_FIELDS.contains(&key.as_str()) {
                    return Err(err(format!(
                        "unknown field '{key}' (fields: {})",
                        PROC_RUN_FIELDS.join(", ")
                    )));
                }
            }
            _ => {
                return Err(err(
                    "positional values are not accepted; pass argv = {\"prog\", \"arg\", ...}"
                        .to_string(),
                ));
            }
        }
    }

    let argv_t: LuaTable = match spec.get::<LuaValue>("argv")? {
        LuaValue::Table(t) => t,
        LuaValue::Nil => return Err(err("argv is required".into())),
        _ => {
            return Err(err(
                "argv must be a table of strings, never a command string".into(),
            ));
        }
    };
    let mut argv: Vec<String> = Vec::new();
    for v in argv_t.clone().sequence_values::<LuaValue>() {
        match v? {
            LuaValue::String(s) => argv.push(s.to_str()?.to_string()),
            other => {
                return Err(err(format!(
                    "argv[{}] is a {}, not a string",
                    argv.len() + 1,
                    other.type_name()
                )));
            }
        }
    }
    if argv.is_empty() {
        return Err(err("argv is empty".into()));
    }
    if argv.iter().any(|arg| arg.contains('\0')) {
        return Err(err("argv strings must not contain NUL".into()));
    }
    if argv_t.pairs::<LuaValue, LuaValue>().count() != argv.len() {
        return Err(err(
            "argv must be a sequence with no holes and no named keys".into(),
        ));
    }
    // Snapshot cwd ONCE. Lua __index may return a different value on every
    // lookup; authorization must measure the exact cwd execution will use.
    let cwd_path: Option<PathBuf> = match spec.get::<LuaValue>("cwd")? {
        LuaValue::Nil => None,
        LuaValue::String(s) => {
            let p = PathBuf::from(host_path_str(&s.to_str()?).into_owned());
            if s.as_bytes().contains(&0) {
                return Err(err("cwd must not contain NUL".into()));
            }
            if !p.is_absolute() {
                return Err(err(format!(
                    "cwd '{}' is relative; pass an absolute path",
                    p.display()
                )));
            }
            Some(p)
        }
        other => {
            return Err(err(format!(
                "cwd must be a string, not a {}",
                other.type_name()
            )));
        }
    };

    let cwd = match cwd_path {
        Some(p) => p,
        None => default_cwd().map_err(|e| err(format!("cannot resolve effective cwd: {e}")))?,
    };

    let mut env_added: Vec<(String, String)> = Vec::new();
    match spec.get::<LuaValue>("env")? {
        LuaValue::Nil => {}
        LuaValue::Table(t) => {
            for pair in t.pairs::<LuaValue, LuaValue>() {
                let (LuaValue::String(k), LuaValue::String(v)) = pair? else {
                    return Err(err("env must map strings to strings".into()));
                };
                let (k, v) = (k.to_str()?.to_string(), v.to_str()?.to_string());
                if k.is_empty() || k.contains(['\0', '=']) || v.contains('\0') {
                    return Err(err(
                        "env names must be nonempty without NUL or '=', values without NUL".into(),
                    ));
                }
                let v = if cfg!(windows) && k.eq_ignore_ascii_case("PATH") {
                    windows_path_list(&v, git_root())
                } else {
                    v
                };
                env_added.push((k, v));
            }
        }
        other => {
            return Err(err(format!(
                "env must be a table, not a {}",
                other.type_name()
            )));
        }
    }
    // ORDER 2305-zm8j: names this call drops from the inherited environment.
    let mut env_unset: Vec<String> = Vec::new();
    match spec.get::<LuaValue>("env_unset")? {
        LuaValue::Nil => {}
        LuaValue::Table(t) => {
            for pair in t.pairs::<LuaValue, LuaValue>() {
                let (LuaValue::Integer(_), LuaValue::String(p)) = pair? else {
                    return Err(err("env_unset must be a list of strings".into()));
                };
                let p = p.to_str()?.to_string();
                if !crate::child_env::unset_pattern_ok(&p) {
                    return Err(err(format!(
                        "env_unset entry '{p}' must be a variable name, or a name prefix ending in one '*'"
                    )));
                }
                env_unset.push(p);
            }
        }
        other => {
            return Err(err(format!(
                "env_unset must be a list of strings, not a {}",
                other.type_name()
            )));
        }
    }
    // ORDER 2031-dwwy: the one builder; a per-call class-A literal is a
    // programmer error and raises before anything is authorised or spawned.
    let mut cmd = base_env_command(argv.clone(), &env_added, &env_unset)
        .map_err(|r| err(r.lines()))?
        .current_dir(&cwd);

    let explicit_stdin = match spec.get::<LuaValue>("stdin")? {
        LuaValue::Nil => false,
        LuaValue::String(s) => {
            cmd = cmd.stdin_bytes(s.as_bytes().to_vec());
            true
        }
        other => {
            return Err(err(format!(
                "stdin must be a string, not a {}",
                other.type_name()
            )));
        }
    };

    let timeout_ms: u64 = match spec.get::<LuaValue>("timeout_ms")? {
        LuaValue::Nil => PROC_RUN_DEFAULT_TIMEOUT_MS,
        LuaValue::Integer(i) if i >= 0 => i as u64,
        other => {
            return Err(err(format!(
                "timeout_ms must be a non-negative integer (0 = no deadline), not {other:?}"
            )));
        }
    };
    if timeout_ms > 0 {
        cmd = cmd.timeout(std::time::Duration::from_millis(timeout_ms));
    }

    let group = match spec.get::<LuaValue>("group")? {
        LuaValue::Nil => true,
        LuaValue::Boolean(b) => b,
        other => {
            return Err(err(format!(
                "group must be a boolean, not a {}",
                other.type_name()
            )));
        }
    };
    cmd = cmd.group(group);
    if managed_group && !group {
        return Err(err(format!(
            "group=false is not supported by script-owned {caller}"
        )));
    }

    // ORDER 2294-dtch. `detach = true`: the group is NOT reaped when the
    // leader exits (by itself or by a kill from the script), so a fixture can
    // see what its subject left behind. The deadline, `:kill()` and the
    // script's scope close still end the whole group. Without it every
    // "nothing survived" arm passes on a subject that leaks, because the
    // runner reaped the leak first. The caller owns killing what survives.
    // Unix only: on Windows the job object still ends descendants.
    let detach = match spec.get::<LuaValue>("detach")? {
        LuaValue::Nil => false,
        LuaValue::Boolean(b) => b,
        other => {
            return Err(err(format!(
                "detach must be a boolean, not a {}",
                other.type_name()
            )));
        }
    };
    if detach && !group {
        return Err(err(format!(
            "detach=true needs group (the default); with group=false there is no group to leave unreaped in {caller}"
        )));
    }
    cmd = cmd.detach(detach);

    // Per-fd capture cap (order 1443-esm5). Unset keeps the executor's default
    // (tillandsias_exec::DEFAULT_CAPTURE_BYTES); a clipped capture comes back
    // with truncated = true and ok = false, never as a whole one.
    match spec.get::<LuaValue>("capture_bytes")? {
        LuaValue::Nil => {}
        LuaValue::Integer(i) if i > 0 => cmd = cmd.capture_bytes(i as usize),
        other => {
            return Err(err(format!(
                "capture_bytes must be a positive integer, not {other:?}"
            )));
        }
    }

    Ok(ProcSnapshot {
        argv,
        command: cmd,
        cwd,
        explicit_stdin,
        env: env_added,
    })
}

pub(crate) fn authorize_proc(
    lua: &Lua,
    snapshot: ProcSnapshot,
    caller: &str,
) -> LuaResult<PreparedProc> {
    let ProcSnapshot {
        argv,
        command,
        cwd,
        env,
        ..
    } = snapshot;
    if let Some(d) = policy_gate(&argv, Some(&cwd), caller, &env) {
        let t = lua.create_table()?;
        let echo = lua.create_table()?;
        for (i, a) in argv.iter().enumerate() {
            echo.set(i + 1, crate::command_policy::redact(a))?;
        }
        t.set("argv", echo)?;
        t.set(
            "status",
            if d.strictness == crate::command_policy::Strictness::Deny {
                "policy_denied"
            } else {
                "policy_consent_required"
            },
        )?;
        t.set("ok", false)?;
        t.set("rule_id", d.rule_id.as_str())?;
        t.set("decision", d.token.as_str())?;
        t.set("why", d.why.unwrap_or_default())?;
        t.set("remedy", d.remedy.unwrap_or_default())?;
        return Ok(PreparedProc::Refused(t));
    }
    Ok(PreparedProc::Command { argv, command })
}

fn proc_run(lua: &Lua, spec: LuaTable) -> LuaResult<LuaTable> {
    let allow = proc_allow_truncated(&spec)?;
    let (argv, cmd) = match prepare_proc(lua, spec, "proc.run", false)? {
        PreparedProc::Refused(t) => return Ok(t),
        PreparedProc::Command { argv, command } => (argv, command),
    };
    let err = |m: String| mlua::Error::RuntimeError(format!("proc.run: {m}"));
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| err(format!("runtime: {e}")))?;
    let t0 = std::time::Instant::now();
    let result = rt.block_on(cmd.run());
    let wall_ms = t0.elapsed().as_millis() as u64;
    // NOT an implicit drop. Tokio reads a child's pipes on blocking threads
    // (Windows), and dropping the runtime WAITS for them. After an UNGROUPED
    // deadline the killed child's surviving descendants still hold those
    // pipes, so the drop blocked until they exited: measured on native
    // Windows, proc.run reported wall_ms=544 and returned to Lua 30.2 s later.
    // shutdown_background returns now and lets those threads end on their own.
    rt.shutdown_background();

    refuse_truncated(proc_result_to_lua(lua, &argv, result, wall_ms)?, allow)
}

/// ORDER 2800-b8st — a CLIPPED capture is an error unless the caller asked for one.
/// The executor keeps at most `capture_bytes` (default 8 MiB) per fd and says
/// so only in `truncated`; status stays "exited" and code 0. A decider that
/// read `r.stdout` after a clean exit judged part of its input and printed a
/// well-formed answer: measured 2026-12-11, a 9.6 MB `git diff` cut to 8 MiB
/// gave 908 violations where the streamed .sh gave 979 (2800-fxsm). So
/// proc.run RAISES on a capture that DROPPED bytes over its cap by default (a pipe
/// anomaly with nothing dropped keeps its table); a caller that wants a bounded
/// head opts in with `allow_truncated = true` and gets the clipped table,
/// still marked `truncated = true, ok = false`.
pub(crate) fn proc_allow_truncated(spec: &LuaTable) -> LuaResult<bool> {
    match spec.get::<LuaValue>("allow_truncated")? {
        LuaValue::Nil => Ok(false),
        LuaValue::Boolean(b) => Ok(b),
        other => Err(mlua::Error::RuntimeError(format!(
            "proc.run: allow_truncated must be a boolean, not {other:?}"
        ))),
    }
}

pub(crate) fn refuse_truncated(t: LuaTable, allow: bool) -> LuaResult<LuaTable> {
    if allow || !t.get::<Option<bool>>("truncated")?.unwrap_or(false) {
        return Ok(t);
    }
    let argv0: String = t
        .get::<Option<LuaTable>>("argv")?
        .and_then(|a| a.get::<Option<String>>(1).ok().flatten())
        .unwrap_or_default();
    let dropped: u64 = t.get::<Option<u64>>("dropped")?.unwrap_or(0);
    // SIZE truncation only. `truncated` also marks a PIPE anomaly: a detached
    // grandchild holds the fd, the drain grace expires, and nothing over the cap
    // was dropped (dropped = 0). That case keeps its table (ok = false), as
    // before: raising there would break every proc.run that starts a daemon, a
    // wider change than this order measured.
    if dropped == 0 {
        return Ok(t);
    }
    Err(mlua::Error::RuntimeError(format!(
        "proc.run: refused:proc-run:truncated:{argv0} — the capture exceeded its cap \
         ({dropped} byte(s) dropped), so the output is partial and cannot be judged \
         as whole (2800-b8st). remedy: split the read (one file or range at a time), \
         raise capture_bytes, or pass allow_truncated = true if a bounded head is \
         what you want"
    )))
}
pub(crate) fn proc_result_to_lua(
    lua: &Lua,
    argv: &[String],
    result: Result<tillandsias_exec::Output, tillandsias_exec::ExecError>,
    wall_ms: u64,
) -> LuaResult<LuaTable> {
    let err = |m: String| mlua::Error::RuntimeError(format!("proc.run: {m}"));

    let t = lua.create_table()?;
    let echo = lua.create_table()?;
    for (i, a) in argv.iter().enumerate() {
        echo.set(i + 1, a.as_str())?;
    }
    t.set("argv", echo)?;
    t.set("wall_ms", wall_ms)?;
    match result {
        Ok(out) => {
            t.set("run_id", out.run.as_str().to_string())?;
            t.set("stdout", lua.create_string(&out.stdout)?)?;
            t.set("stderr", lua.create_string(&out.stderr)?)?;
            t.set("truncated", out.truncated)?;
            t.set("dropped", out.dropped)?;
            match out.completion {
                tillandsias_exec::Completion::Exited(code) => {
                    t.set("status", "exited")?;
                    t.set("code", code)?;
                    // A clean exit with a CLIPPED capture is not ok: the caller
                    // would be judging output it does not have (1443-esm5).
                    t.set("ok", code == 0 && !out.truncated)?;
                }
                tillandsias_exec::Completion::Signaled(sig) => {
                    t.set("status", "signaled")?;
                    t.set("signal", sig)?;
                    t.set("ok", false)?;
                }
                tillandsias_exec::Completion::TimedOut { .. } => {
                    t.set("status", "timed_out")?;
                    t.set("ok", false)?;
                }
            }
        }
        Err(tillandsias_exec::ExecError::Spawn { source, .. }) => {
            // Operational, not a programmer error: a missing program is data.
            t.set("status", "spawn_failed")?;
            t.set("ok", false)?;
            t.set("stdout", "")?;
            t.set(
                "stderr",
                lua.create_string(format!("spawn failed: {source}"))?,
            )?;
        }
        Err(e) => return Err(err(e.to_string())),
    }
    Ok(t)
}

/// On Windows `canonicalize` returns a VERBATIM path (`\\?\C:\...`), and a
/// plain absolute path like `C:\...` never `starts_with` it, so every absolute
/// path under the root was refused as "outside the repository root" (measured
/// on native Windows while porting the archiver, order 1380-u7sq). Strip the
/// prefix for drive-letter paths only; UNC and device paths are left as they
/// are. A no-op everywhere else.
pub(crate) fn strip_verbatim(p: PathBuf) -> PathBuf {
    #[cfg(windows)]
    {
        if let Some(s) = p.to_str()
            && let Some(rest) = s.strip_prefix(r"\\?\")
            && rest.as_bytes().get(1) == Some(&b':')
        {
            return PathBuf::from(rest);
        }
    }
    p
}

/// ORDER 2453-ap8y (census item cens-a). A path a script received from Git bash on Windows is in
/// msys form, `/c/Users/...`. Natively that has a root but no drive prefix, so
/// `is_absolute()` is false and `root.join` turned it into `C:\c\Users\...`,
/// which every fs verb then refused as "outside the repository root" even for
/// a scratch dir under <repo>/target (doris's msys census, 2026-11-27: about 9
/// fixtures failed on this alone). Translate a leading `/<letter>/` (or a bare
/// `/<letter>`) to `<LETTER>:/`. Windows only; everywhere else `/c/x` is an
/// ordinary absolute path and is returned unchanged.
pub fn host_path_str(s: &str) -> std::borrow::Cow<'_, str> {
    if cfg!(windows) {
        let b = s.as_bytes();
        if b.len() >= 2
            && b[0] == b'/'
            && b[1].is_ascii_alphabetic()
            && (b.len() == 2 || b[2] == b'/')
        {
            let drive = (b[1] as char).to_ascii_uppercase();
            let rest = if b.len() == 2 { "/" } else { &s[2..] };
            return std::borrow::Cow::Owned(format!("{drive}:{rest}"));
        }
    }
    std::borrow::Cow::Borrowed(s)
}

/// The path the CONTAINMENT test compares against the (canonical) root: the
/// nearest existing ancestor of `normalized`, canonicalised, with the not-yet-
/// existing tail re-appended. `None` when it cannot be resolved; every caller
/// REFUSES on `None`, so there is no lexical fallback (order 1412-n5cp: the
/// old fallback admitted an unresolvable path, which is fail-open).
///
/// ORDER 1412-n5cp. The probe uses `symlink_metadata`, which does NOT follow
/// links. With `exists()` (which follows), a DANGLING in-root link
/// (root/x -> /outside/newfile, target absent) read as absent, became a tail
/// NAME re-appended to the canonical root, and passed containment. Measured
/// end to end, today's verbs were safe only by incident (fs.write's
/// temp-and-rename replaces the link; fs.mkdir hits EEXIST), not because the
/// sandbox refused. Now the link is the probe point, its target cannot be
/// canonicalised, and the path is refused.
///
/// ORDER 1411-b5fk. The root is canonicalised, but a request was compared only
/// after LEXICAL normalisation, so any symlinked prefix of the root failed
/// `starts_with`. On macOS `/var` is a symlink to `/private/var`, so every path
/// under a temp dir (`/var/folders/…`) was refused as "outside the repository
/// root" and `lua_std::the_archiver_sweeps_in_the_default_sandbox` failed on
/// every Mac, 3/3. Linux `/tmp` is not a symlink, so Linux was green.
pub(crate) fn containment_path(normalized: &Path) -> Option<PathBuf> {
    let mut probe = normalized.to_path_buf();
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    // symlink_metadata: a dangling link EXISTS here, so it becomes the probe
    // point instead of a tail name.
    while std::fs::symlink_metadata(&probe).is_err() {
        let name = probe.file_name()?.to_os_string();
        tail.push(name);
        if !probe.pop() {
            return None;
        }
    }
    // A dangling link, or anything else that will not resolve, is refused.
    let mut resolved = probe.canonicalize().map(strip_verbatim).ok()?;
    for name in tail.iter().rev() {
        resolved.push(name);
    }
    Some(resolved)
}

/// Resolve a path for an fs WRITE verb (order 1380-u7sq): the same rooting as
/// `fs.read`, including the symlink check, applied to the nearest EXISTING
/// ancestor because the path itself may not exist yet. Refusals name the verb
/// and the path, never the data.
fn resolve_write_path(root: &Path, path_str: &str, verb: &str) -> Result<PathBuf, String> {
    if path_str.is_empty() {
        return Err(format!("{verb}: refused — empty path"));
    }
    let host = host_path_str(path_str);
    let path = Path::new(host.as_ref());
    let normalized = if path.is_absolute() {
        normalize_path(path)
    } else {
        normalize_path(&root.join(path))
    };
    let Some(contained) = containment_path(&normalized) else {
        return Err(format!(
            "{verb}: refused — '{path_str}' cannot be resolved (a dangling or unresolvable symlink); the sandbox cannot prove it stays inside the repository root"
        ));
    };
    if !contained.starts_with(root) || contained == root {
        return Err(format!(
            "{verb}: refused — path '{path_str}' is outside the repository root (or is the root itself)"
        ));
    }
    let mut probe = normalized.clone();
    while !probe.exists() {
        if !probe.pop() {
            break;
        }
    }
    if let Ok(canon) = probe.canonicalize().map(strip_verbatim)
        && !canon.starts_with(root)
    {
        return Err(format!(
            "{verb}: refused — '{path_str}' resolves through a symlink outside the repository root"
        ));
    }
    Ok(normalized)
}

/// ORDER 1443-fpck. Under regime=fixture a write verb may not reach the real
/// checkout's git dir or leave the declared scope; the refusal is audited and
/// RAISED like every other fs refusal, carrying the verdict token, why and
/// remedy on separate lines, and nothing is written.
fn fixture_write_guard(root: &Path, target: &Path, verb: &str) -> Result<(), mlua::Error> {
    use crate::command_policy as cp;
    if std::env::var("TILLANDSIAS_POLICY_REGIME").as_deref() != Ok("fixture") {
        return Ok(());
    }
    let Some(d) = cp::fixture_write_decision(target, &cp::FixtureScope::from_env(root)) else {
        return Ok(());
    };
    let req = cp::Request {
        argv: vec![verb.to_string(), target.display().to_string()],
        cwd: root.to_path_buf(),
        workspace: root.to_path_buf(),
        host_kind: cp::read_host_kind(root).kind,
        regime: "fixture".into(),
        caller: verb.to_string(),
        env: Vec::new(),
        script: None,
    };
    cp::audit_decision(&req, &d, None);
    Err(mlua::Error::RuntimeError(format!(
        "{verb}: {}\nwhy: {}\nremedy: {}",
        d.token,
        d.why.unwrap_or_default(),
        d.remedy.unwrap_or_default()
    )))
}

/// `sun_path` capacity in bytes INCLUDING the terminating NUL: 104 on macOS
/// and the BSDs, 108 on Linux. A path of this many bytes or more cannot be
/// bound, and the kernel's own error ("path too long") names neither the
/// limit nor the length, so the refusal does (order 1576-luas; the macOS
/// TMPDIR measured 108 bytes on 1428-3kdu).
#[cfg(unix)]
pub(crate) const SUN_PATH_CAPACITY: usize = if cfg!(target_os = "linux") { 108 } else { 104 };

/// The named refusal for an over-long socket path.
pub(crate) fn sun_path_refusal(path: &Path) -> Option<String> {
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        let n = path.as_os_str().as_bytes().len();
        if n >= SUN_PATH_CAPACITY {
            return Some(format!(
                "refused — sun-path-too-long: '{}' is {n} bytes; an AF_UNIX path must be at most {} on this OS",
                path.display(),
                SUN_PATH_CAPACITY - 1
            ));
        }
    }
    #[cfg(not(unix))]
    let _ = path;
    None
}

/// A listening AF_UNIX stream socket owned by a Lua script (fs.listen_unix).
/// Dropping it closes the listener and unlinks the socket file, but only if
/// the path still holds a socket: a file the script replaced is not removed.
pub(crate) struct UnixSocketHandle {
    path: PathBuf,
    #[cfg(unix)]
    listener: Option<std::os::unix::net::UnixListener>,
}

impl UnixSocketHandle {
    pub(crate) fn bind(path: &Path) -> Result<Self, String> {
        if let Some(r) = sun_path_refusal(path) {
            return Err(r);
        }
        #[cfg(unix)]
        {
            let listener = std::os::unix::net::UnixListener::bind(path)
                .map_err(|e| format!("could not bind '{}': {e}", path.display()))?;
            Ok(Self {
                path: path.to_path_buf(),
                listener: Some(listener),
            })
        }
        #[cfg(not(unix))]
        {
            Err(format!(
                "unsupported — AF_UNIX listening sockets are not available on this platform ('{}')",
                path.display()
            ))
        }
    }

    fn close(&mut self) {
        #[cfg(unix)]
        {
            if self.listener.take().is_some() {
                use std::os::unix::fs::FileTypeExt;
                if std::fs::symlink_metadata(&self.path).is_ok_and(|m| m.file_type().is_socket()) {
                    let _ = std::fs::remove_file(&self.path);
                }
            }
        }
    }
}

impl Drop for UnixSocketHandle {
    fn drop(&mut self) {
        self.close();
    }
}

impl LuaUserData for UnixSocketHandle {
    fn add_methods<M: LuaUserDataMethods<Self>>(methods: &mut M) {
        methods.add_method("path", |_, this, ()| Ok(this.path.display().to_string()));
        methods.add_method_mut("close", |_, this, ()| {
            this.close();
            Ok(())
        });
    }
}

/// ORDER 2694-wkz5: one CONNECTED AF_UNIX stream socket owned by a Lua
/// script (fs.connect_unix). Line-oriented: `send(line)` writes the line and a
/// newline, `recv_line(timeout_ms?)` returns the next line without its newline,
/// or nil plus "timeout" / "eof". A line is capped at [`MAX_CONN_LINE_BYTES`].
/// No TCP: only AF_UNIX, and only at a path the script declared as a read
/// root (`-- @read-env NAME`), judged by script_run before this is built.
pub(crate) struct UnixConnHandle {
    #[cfg(unix)]
    stream: Option<std::io::BufReader<std::os::unix::net::UnixStream>>,
}

/// Per-line cap on fs.connect_unix reads (the lane's own MCP line cap).
#[cfg_attr(not(unix), allow(dead_code))]
pub(crate) const MAX_CONN_LINE_BYTES: usize = 8 * 1024 * 1024;

impl UnixConnHandle {
    pub(crate) fn connect(path: &Path) -> Result<Self, String> {
        if let Some(r) = sun_path_refusal(path) {
            return Err(r);
        }
        #[cfg(unix)]
        {
            let s = std::os::unix::net::UnixStream::connect(path)
                .map_err(|e| format!("could not connect '{}': {e}", path.display()))?;
            Ok(Self {
                stream: Some(std::io::BufReader::new(s)),
            })
        }
        #[cfg(not(unix))]
        {
            Err(format!(
                "unsupported — AF_UNIX sockets are not available on this platform ('{}')",
                path.display()
            ))
        }
    }
}

impl LuaUserData for UnixConnHandle {
    fn add_methods<M: LuaUserDataMethods<Self>>(methods: &mut M) {
        #[cfg(unix)]
        {
            methods.add_method_mut("send", |_, this, line: String| {
                use std::io::Write;
                let Some(r) = this.stream.as_mut() else {
                    return Err(mlua::Error::RuntimeError("send: connection closed".into()));
                };
                let s = r.get_mut();
                s.write_all(line.trim_end_matches('\n').as_bytes())
                    .and_then(|_| s.write_all(b"\n"))
                    .and_then(|_| s.flush())
                    .map_err(|e| mlua::Error::RuntimeError(format!("send: {e}")))
            });
            methods.add_method_mut(
                "recv_line",
                |lua, this, timeout_ms: Option<u64>| -> LuaResult<LuaMultiValue> {
                    use std::io::{BufRead, Read};
                    let Some(r) = this.stream.as_mut() else {
                        return (LuaValue::Nil, "eof").into_lua_multi(lua);
                    };
                    // macOS answers SO_RCVTIMEO with EINVAL once the peer has
                    // closed (darwin portability, order 2730-3iif). The read
                    // below then drains what is buffered and reports eof, so
                    // that error is not a failure of this call.
                    //
                    // Narrow by construction: 0 or nil means "block" (the 2694-wkz5
                    // API), so it never reaches the syscall as a value; anything
                    // else is Duration::from_millis(n > 0). Rust rejects a zero
                    // Duration itself as InvalidInput with NO raw os error, so it
                    // still errors here, and mlua refuses a negative or NaN before
                    // the call. The only OS EINVAL left is setsockopt on a socket
                    // the peer has shut down.
                    match r.get_ref().set_read_timeout(
                        timeout_ms
                            .filter(|m| *m > 0)
                            .map(std::time::Duration::from_millis),
                    ) {
                        Err(e) if e.raw_os_error() != Some(libc::EINVAL) => {
                            return Err(mlua::Error::RuntimeError(format!("recv_line: {e}")));
                        }
                        _ => {}
                    }
                    let mut buf = Vec::new();
                    match r
                        .by_ref()
                        .take(MAX_CONN_LINE_BYTES as u64 + 1)
                        .read_until(b'\n', &mut buf)
                    {
                        Ok(0) => (LuaValue::Nil, "eof").into_lua_multi(lua),
                        Ok(n) if n > MAX_CONN_LINE_BYTES => Err(mlua::Error::RuntimeError(
                            format!("recv_line: line exceeds {MAX_CONN_LINE_BYTES} bytes"),
                        )),
                        Ok(_) => {
                            while buf.last().is_some_and(|b| *b == b'\n' || *b == b'\r') {
                                buf.pop();
                            }
                            lua.create_string(&buf)?.into_lua_multi(lua)
                        }
                        Err(e)
                            if matches!(
                                e.kind(),
                                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                            ) =>
                        {
                            (LuaValue::Nil, "timeout").into_lua_multi(lua)
                        }
                        Err(e) => Err(mlua::Error::RuntimeError(format!("recv_line: {e}"))),
                    }
                },
            );
        }
        methods.add_method_mut("close", |_, this, ()| {
            #[cfg(unix)]
            {
                this.stream = None;
            }
            #[cfg(not(unix))]
            let _ = this;
            Ok(())
        });
    }
}

/// fs.mkdir / fs.write / fs.list / fs.exists: OBSERVING ONLY (order 1380-u7sq).
/// Rooted exactly like fs.read, so a script can touch the checkout (or the
/// root TILLANDSIAS_REPO_ROOT names, which is how the archiver's --check points
/// the whole script at its per-run scratch copy) and nothing else. A Cacheable
/// predicate is pure by construction and never gets a write verb.
fn register_fs_write_verbs(lua: &Lua) -> Result<(), LuaError> {
    let fs_table: LuaTable = lua
        .globals()
        .get("fs")
        .map_err(|e| LuaError::VmError(format!("fs table missing: {e}")))?;
    let rooted = |verb: &'static str| {
        move || -> Result<PathBuf, mlua::Error> {
            find_repo_root().map_err(|e| mlua::Error::RuntimeError(e.replace("fs.read", verb)))
        }
    };

    let root_mkdir = rooted("fs.mkdir");
    let mkdir = lua
        .create_function(move |_, path_str: String| {
            let root = root_mkdir()?;
            let p = resolve_write_path(&root, &path_str, "fs.mkdir")
                .map_err(mlua::Error::RuntimeError)?;
            fixture_write_guard(&root, &p, "fs.mkdir")?;
            std::fs::create_dir_all(&p).map_err(|e| {
                mlua::Error::RuntimeError(format!("fs.mkdir: failed to create '{path_str}': {e}"))
            })?;
            Ok(true)
        })
        .map_err(|e| LuaError::VmError(format!("fs.mkdir: {e}")))?;

    // Atomic: the bytes go to a temporary sibling and are renamed over the
    // target, so a reader never sees half a ledger and a failed write leaves
    // the old file intact.
    let root_write = rooted("fs.write");
    let write = lua
        .create_function(move |_, (path_str, data): (String, LuaString)| {
            let root = root_write()?;
            let p = resolve_write_path(&root, &path_str, "fs.write")
                .map_err(mlua::Error::RuntimeError)?;
            fixture_write_guard(&root, &p, "fs.write")?;
            let parent = p.parent().ok_or_else(|| {
                mlua::Error::RuntimeError(format!("fs.write: '{path_str}' has no parent"))
            })?;
            if !parent.is_dir() {
                return Err(mlua::Error::RuntimeError(format!(
                    "fs.write: the directory for '{path_str}' does not exist; fs.mkdir it first"
                )));
            }
            let tmp = parent.join(format!(
                ".{}.fs-write.{}",
                p.file_name().and_then(|n| n.to_str()).unwrap_or("out"),
                std::process::id()
            ));
            std::fs::write(&tmp, data.as_bytes()).map_err(|e| {
                mlua::Error::RuntimeError(format!("fs.write: failed to write '{path_str}': {e}"))
            })?;
            std::fs::rename(&tmp, &p).map_err(|e| {
                let _ = std::fs::remove_file(&tmp);
                mlua::Error::RuntimeError(format!("fs.write: failed to replace '{path_str}': {e}"))
            })?;
            Ok(true)
        })
        .map_err(|e| LuaError::VmError(format!("fs.write: {e}")))?;

    // UNSTABLE BY DESIGN, OBSERVING ONLY, NEVER MEMOIZED (operator ruling
    // 2026-09-26, recorded on 1395-ue3i): "clearly mark it as unstable and use
    // it for orchestration but not for hard tests … a test should not say
    // folder.forEachFile(verifySomething) but folder.file1.verifySomething()".
    // A Cacheable predicate never gets it (this whole function is Observing
    // only), and it does not touch the memo's read log, so no cached verdict
    // can depend on a directory's membership; hard tests name their files and
    // fs.read each one. Symlinks are EXCLUDED (never followed), and so are
    // subdirectories. No mtime: git does not preserve it (1395-xjty).
    //
    // Sorted names (not paths) of the regular files in a directory, so the
    // result is identical on every platform. An ABSENT directory is an empty
    // list plus `false`, so "no fragments yet" and "unreadable" stay distinct:
    // any other failure raises.
    let root_list = rooted("fs.list");
    let list = lua
        .create_function(move |lua, path_str: String| {
            let root = root_list()?;
            let p = resolve_write_path(&root, &path_str, "fs.list")
                .map_err(mlua::Error::RuntimeError)?;
            let t = lua.create_table()?;
            if !p.exists() {
                return Ok((t, false));
            }
            let mut names: Vec<String> = Vec::new();
            for entry in std::fs::read_dir(&p).map_err(|e| {
                mlua::Error::RuntimeError(format!("fs.list: failed to list '{path_str}': {e}"))
            })? {
                let entry = entry.map_err(|e| {
                    mlua::Error::RuntimeError(format!("fs.list: failed to list '{path_str}': {e}"))
                })?;
                if entry.file_type().map(|ft| ft.is_file()).unwrap_or(false) {
                    names.push(entry.file_name().to_string_lossy().into_owned());
                }
            }
            names.sort();
            for (i, n) in names.into_iter().enumerate() {
                t.set(i + 1, n)?;
            }
            Ok((t, true))
        })
        .map_err(|e| LuaError::VmError(format!("fs.list: {e}")))?;

    let root_exists = rooted("fs.exists");
    let exists = lua
        .create_function(move |_, path_str: String| {
            let root = root_exists()?;
            let p = resolve_write_path(&root, &path_str, "fs.exists")
                .map_err(mlua::Error::RuntimeError)?;
            Ok(p.exists())
        })
        .map_err(|e| LuaError::VmError(format!("fs.exists: {e}")))?;

    // ORDER 1576-luas: fs.listen_unix(path) -> handle. The smallest socket
    // primitive a fixture needs: bind + listen ONE AF_UNIX stream socket at a
    // path rooted exactly like fs.write (repo or TILLANDSIAS_REPO_ROOT, the
    // fixture-regime guard included). No connect, no accept, no network
    // sockets. The socket file is unlinked when the handle is closed or
    // collected, and at the latest when the script's Lua state is dropped.
    let root_listen = rooted("fs.listen_unix");
    let listen_unix = lua
        .create_function(move |_, path_str: String| {
            let root = root_listen()?;
            let p = resolve_write_path(&root, &path_str, "fs.listen_unix")
                .map_err(mlua::Error::RuntimeError)?;
            fixture_write_guard(&root, &p, "fs.listen_unix")?;
            UnixSocketHandle::bind(&p)
                .map_err(|e| mlua::Error::RuntimeError(format!("fs.listen_unix: {e}")))
        })
        .map_err(|e| LuaError::VmError(format!("fs.listen_unix: {e}")))?;

    for (name, f) in [
        ("mkdir", mkdir),
        ("write", write),
        ("list", list),
        ("exists", exists),
        ("listen_unix", listen_unix),
    ] {
        fs_table
            .set(name, f)
            .map_err(|e| LuaError::VmError(format!("fs.{name}: {e}")))?;
    }
    Ok(())
}

/// The Lua globals a CACHEABLE predicate may reach, besides the `expert` table
/// (1367-upz6, 1367-q9yc). Deterministic, side-effect-free library only: no `os`, no `io`,
/// no `print`, no `load`, no `collectgarbage`, and `math` without `random`.
/// Pinned from inside Lua by tests/lua_predicate_classes.rs.
pub const CACHEABLE_STDLIB_GLOBALS: &[&str] = &[
    "_G",
    "_VERSION",
    "assert",
    "error",
    "expect",
    "fs",
    "getmetatable",
    "hash",
    "ipairs",
    "json",
    "math",
    // "next" survives THIS cut only so lua_std::determinism can capture it as
    // the private walk behind its defined-order `pairs`; it then sets the
    // global to nil (1384-bp6t: the raw walk is hash order, which varies per
    // process). The final global set, without next, is pinned by
    // tests/lua_predicate_classes.rs.
    "next",
    "pairs",
    "path",
    "pcall",
    "rawequal",
    "rawget",
    "rawlen",
    "rawset",
    "select",
    "setmetatable",
    "string",
    "table",
    "tonumber",
    "tostring",
    "type",
    "utf8",
    "xpcall",
    "yaml",
];

/// Locate the repository root by checking environment variables, parent directories
/// for plan/index.yaml or .git, and current executable directory.
///
/// FAILS CLOSED (review of 1367-q9yc): there is no "." fallback. A cwd of `/`
/// would make every absolute path "inside the repository", so an unlocatable
/// root is a named refusal at `fs.read` time, never a guess. `/` itself is
/// never accepted as a root, whichever route proposed it.
pub(crate) fn find_repo_root() -> Result<PathBuf, String> {
    let root = locate_repo_root().ok_or_else(|| {
        "fs.read: refused — no repository root found (set TILLANDSIAS_REPO_ROOT, or run \
         inside a checkout containing plan/index.yaml or .git)"
            .to_string()
    })?;
    validate_repo_root(root)
}

/// The fail-closed half of [`find_repo_root`], separate so it can be tested
/// with `/` without changing the process cwd or environment.
fn validate_repo_root(root: PathBuf) -> Result<PathBuf, String> {
    let root = root.canonicalize().map(strip_verbatim).map_err(|e| {
        format!(
            "fs.read: refused — repository root {} unresolvable: {e}",
            root.display()
        )
    })?;
    if root.parent().is_none() {
        return Err(format!(
            "fs.read: refused — repository root resolved to the filesystem root {}",
            root.display()
        ));
    }
    Ok(root)
}

/// ORDER 2213-ag5u. Set once by `script run` to the script's own path. In
/// script mode the root is the repository containing the cwd, else the one
/// containing the SCRIPT, else none: never the runner binary's own checkout.
/// The current_exe walk below made a scratch-dir fixture (no `git init`) run
/// against the real tree — fs.*, proc.run's default cwd and the port's own
/// probe all resolved there (27/27 where a dead ELF should have skipped).
static SCRIPT_PATH: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

/// The running script's path relative to `root`, both canonicalised; `None`
/// outside script mode or when the script is not under `root`. It comes from
/// the runner's argv, so a script cannot name itself as another (2469-qigv).
fn script_rel(root: &Path) -> Option<String> {
    let script = SCRIPT_PATH.get()?.canonicalize().ok()?;
    let root = root.canonicalize().ok()?;
    let rel = script.strip_prefix(&root).ok()?;
    Some(rel.to_string_lossy().replace('\\', "/"))
}

/// Enter script mode for this process (see [`SCRIPT_PATH`]). Idempotent.
pub(crate) fn enter_script_mode(script: &Path) {
    let abs = if script.is_absolute() {
        script.to_path_buf()
    } else {
        std::env::current_dir()
            .map(|d| d.join(script))
            .unwrap_or_else(|_| script.to_path_buf())
    };
    let _ = SCRIPT_PATH.set(abs);
}

/// Whether `root` is the cwd's NEAREST repository: the first ancestor of the
/// cwd, itself included, holding plan/index.yaml or .git, both canonicalised.
/// Containment alone is not enough: fixtures build scratch trees under the
/// checkout's own target/, so the cwd is inside PROJECT_ROOT while its tree is
/// the scratch one (2120-a44w). No marker above the cwd keeps the old answer
/// (PROJECT_ROOT counts when it contains the cwd); no cwd, or an unreadable cwd
/// or root, answers false.
fn project_root_is_the_cwds_repo(root: &Path, cwd: Option<&Path>) -> bool {
    let (Some(Ok(cwd)), Ok(root)) = (cwd.map(|c| c.canonicalize()), root.canonicalize()) else {
        return false;
    };
    match walk_up_to_repo(cwd.clone()) {
        Some(nearest) => nearest == root,
        None => cwd.starts_with(&root),
    }
}

/// The first ancestor of `start` (inclusive) that holds plan/index.yaml or .git.
/// ORDER 2417-jzhh. The repository containing the running script, for
/// `require` only: a library module travels with the script that requires it.
/// A fixture that roots a checker in a scratch tree (cwd or
/// TILLANDSIAS_REPO_ROOT) keeps fs.* and proc.run there, but the checker's
/// `require "common.x"` still finds the module beside the checker.
pub(crate) fn script_repo_root() -> Option<PathBuf> {
    let script = SCRIPT_PATH.get()?;
    walk_up_to_repo(script.parent()?.to_path_buf())
}

fn walk_up_to_repo(mut dir: PathBuf) -> Option<PathBuf> {
    loop {
        if dir.join("plan/index.yaml").is_file() || dir.join(".git").exists() {
            return Some(dir);
        }
        if !dir.pop() {
            return None;
        }
    }
}

fn locate_repo_root() -> Option<PathBuf> {
    locate_repo_root_from(
        std::env::var("TILLANDSIAS_REPO_ROOT").ok(),
        std::env::var("PROJECT_ROOT").ok(),
        std::env::current_dir().ok(),
        SCRIPT_PATH.get().cloned(),
        std::env::current_exe().ok(),
    )
}

/// The resolution order, with every input passed in so it is testable without
/// touching the process environment or cwd.
fn locate_repo_root_from(
    repo_root_env: Option<String>,
    project_root_env: Option<String>,
    cwd: Option<PathBuf>,
    script: Option<PathBuf>,
    exe: Option<PathBuf>,
) -> Option<PathBuf> {
    if let Some(pb) = repo_root_env.map(PathBuf::from).filter(|p| p.is_dir()) {
        return Some(pb);
    }
    // ORDER 2120-a44w: PROJECT_ROOT counts only when it is the cwd's own repo.
    // The litmus runner exports it for its children (1268-m2ir), so a fixture
    // that runs a guard from a scratch repo used to have the guard read the REAL
    // checkout instead: a negative control "passed a dead glob", and the
    // status-loss fixture read real rows. Otherwise the cwd's own repo wins (the
    // walk below). TILLANDSIAS_REPO_ROOT stays an explicit override.
    if let Some(pb) = project_root_env
        .map(PathBuf::from)
        .filter(|p| p.is_dir() && project_root_is_the_cwds_repo(p, cwd.as_deref()))
    {
        return Some(pb);
    }
    if let Some(found) = cwd.and_then(walk_up_to_repo) {
        return Some(found);
    }
    if let Some(script) = script {
        // Script mode: the script's repository, and nothing after it.
        let dir = script.canonicalize().unwrap_or(script);
        return dir
            .parent()
            .map(Path::to_path_buf)
            .and_then(walk_up_to_repo);
    }
    let mut exe = exe?;
    exe.pop();
    walk_up_to_repo(exe)
}

/// ORDER 2213-ag5u: whether a repository root resolves for this process, for
/// `script run`'s up-front refusal.
pub(crate) fn repo_root_resolves() -> bool {
    find_repo_root().is_ok()
}

/// Lexicographically normalize a path, eliminating `.` and `..` segments.
fn normalize_path(path: &Path) -> PathBuf {
    use std::path::Component;
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::Prefix(p) => out.push(Component::Prefix(p)),
            Component::RootDir => out.push(Component::RootDir),
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            Component::Normal(c) => out.push(c),
        }
    }
    out
}

fn format_lua_value(val: &LuaValue) -> String {
    match val {
        LuaValue::Nil => "nil".to_string(),
        LuaValue::Boolean(b) => b.to_string(),
        LuaValue::Integer(i) => i.to_string(),
        LuaValue::Number(n) => n.to_string(),
        LuaValue::String(s) => format!("{:?}", s.to_string_lossy()),
        LuaValue::Table(t) => {
            let mut parts = Vec::new();
            for (k, v) in t.clone().pairs::<LuaValue, LuaValue>().flatten() {
                parts.push(format!(
                    "{}: {}",
                    format_lua_value(&k),
                    format_lua_value(&v)
                ));
            }
            format!("{{{}}}", parts.join(", "))
        }
        other => format!("{other:?}"),
    }
}

fn values_equal(a: &LuaValue, b: &LuaValue) -> bool {
    if a == b {
        return true;
    }
    match (a, b) {
        (LuaValue::Table(ta), LuaValue::Table(tb)) => {
            let mut count_a = 0;
            for (k, va) in ta.clone().pairs::<LuaValue, LuaValue>().flatten() {
                count_a += 1;
                match tb.get::<LuaValue>(k) {
                    Ok(vb) => {
                        if !values_equal(&va, &vb) {
                            return false;
                        }
                    }
                    Err(_) => return false,
                }
            }
            let count_b = tb.clone().pairs::<LuaValue, LuaValue>().flatten().count();
            count_a == count_b
        }
        _ => false,
    }
}

/// The digest belongs to the bytes returned by this particular read, not to a
/// later reread of the path. Duplicate paths are retained when their contents
/// differ during one evaluation, making that evaluation uncacheable.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct ReadObservation {
    path: PathBuf,
    digest: Option<[u8; 32]>,
}

pub type ReadLog = std::sync::Arc<std::sync::Mutex<Vec<ReadObservation>>>;

/// Build a Lua runtime whose `expert` table contains EXACTLY the verbs its class
/// is entitled to.
pub fn build_environment(class: PredicateClass) -> Result<Lua, LuaError> {
    build_environment_logged(class, ReadLog::default())
}

/// As [`build_environment`], recording every `fs.read` path into `reads`.
pub fn build_environment_logged(class: PredicateClass, reads: ReadLog) -> Result<Lua, LuaError> {
    let lua = Lua::new();

    // @trace order:1532-u9en
    // Both sandboxed classes use a capability allow-list. Being uncached does
    // not authorize Observing to bypass rooted fs verbs with io.lines,
    // os.remove, or package.loadlib. In particular, do not retain package:
    // package.loaded aliases the original stdlib tables and its searchers can
    // load files/native code even if the corresponding globals are removed.
    // There is no debug/registry access or loader alias in the reachable set.
    // This is not a filesystem sandbox for children spawned by proc/sh.
    {
        let globals = lua.globals();
        let observing = matches!(class, PredicateClass::Observing);
        if observing {
            // Fresh tables expose only clock helpers and fixed-stream logging,
            // never file handles, filename readers, or filesystem verbs.
            for (name, members) in [
                ("os", &["clock", "date", "difftime", "time"][..]),
                ("io", &["write", "flush"][..]),
            ] {
                let original: LuaTable = globals
                    .get(name)
                    .map_err(|e| LuaError::VmError(format!("{name}: {e}")))?;
                let restricted = lua
                    .create_table()
                    .map_err(|e| LuaError::VmError(format!("{name}: {e}")))?;
                for member in members {
                    let value: LuaValue = original
                        .get(*member)
                        .map_err(|e| LuaError::VmError(format!("{name}.{member}: {e}")))?;
                    restricted
                        .set(*member, value)
                        .map_err(|e| LuaError::VmError(format!("{name}.{member}: {e}")))?;
                }
                if name == "io" {
                    // The push hook consumes Git's supplied stdin with
                    // io.lines(). Its filename form is a different capability
                    // and must not reach the native reader. No input/output
                    // setter exists, so the streams cannot be redirected.
                    let lines: LuaFunction = original
                        .get("lines")
                        .map_err(|e| LuaError::VmError(format!("io.lines: {e}")))?;
                    let stdin_lines = lua
                        .create_function(move |_, args: LuaMultiValue| {
                            if !args.is_empty() {
                                return Err(mlua::Error::RuntimeError(
                                    "io.lines: refused — filenames are unmanaged; use fs.read (io.lines() is stdin-only)".into(),
                                ));
                            }
                            lines.call::<LuaMultiValue>(())
                        })
                        .map_err(|e| LuaError::VmError(format!("io.lines: {e}")))?;
                    restricted
                        .set("lines", stdin_lines)
                        .map_err(|e| LuaError::VmError(format!("io.lines: {e}")))?;
                    // Do not return native file userdata from write, or expose
                    // its metatable. A private closure owns each fixed stream.
                    let proxy: LuaFunction = lua
                        .load("return function(stream) return {write = function(_, ...) stream:write(...) end, flush = function(_) return stream:flush() end} end")
                        .eval()
                        .map_err(|e| LuaError::VmError(format!("io streams: {e}")))?;
                    for stream in ["stdout", "stderr"] {
                        let handle: LuaValue = original
                            .get(stream)
                            .map_err(|e| LuaError::VmError(format!("io.{stream}: {e}")))?;
                        let table: LuaTable = proxy
                            .call(handle)
                            .map_err(|e| LuaError::VmError(format!("io.{stream}: {e}")))?;
                        restricted
                            .set(stream, table)
                            .map_err(|e| LuaError::VmError(format!("io.{stream}: {e}")))?;
                    }
                    let write: LuaFunction = original
                        .get("write")
                        .map_err(|e| LuaError::VmError(format!("io.write: {e}")))?;
                    restricted
                        .set(
                            "write",
                            lua.create_function(move |_, args: LuaMultiValue| {
                                write.call::<LuaMultiValue>(args)?;
                                Ok(())
                            })
                            .map_err(|e| LuaError::VmError(format!("io.write: {e}")))?,
                        )
                        .map_err(|e| LuaError::VmError(format!("io.write: {e}")))?;
                }
                globals
                    .set(name, restricted)
                    .map_err(|e| LuaError::VmError(format!("{name}: {e}")))?;
            }
        }
        let mut drop: Vec<String> = Vec::new();
        for pair in globals.clone().pairs::<LuaValue, LuaValue>() {
            let (k, _) = pair.map_err(|e| LuaError::VmError(format!("globals: {e}")))?;
            if let LuaValue::String(name) = k {
                let name = name.to_string_lossy().to_string();
                if !(CACHEABLE_STDLIB_GLOBALS.contains(&name.as_str())
                    || (observing
                        && [
                            "os",
                            "io",
                            "print",
                            "warn",
                            "load",
                            "collectgarbage",
                            // Narrowed to `yield` alone just below (1551-pemw).
                            "coroutine",
                        ]
                        .contains(&name.as_str())))
                {
                    drop.push(name);
                }
            }
        }
        for name in drop {
            globals
                .set(name.as_str(), LuaValue::Nil)
                .map_err(|e| LuaError::VmError(format!("remove {name}: {e}")))?;
        }
        // ORDER 1551-pemw. A script may not CREATE a coroutine. The runner's
        // instruction hook is what stops a script after its verdict or its
        // deadline, and mlua 0.10 keeps ONE hook thread: a hook that fires on
        // a script-created coroutine removes itself. Measured before this:
        // after a caught verdict, code inside coroutine.wrap ran 20 million
        // more iterations and wrote a file; and an async door called inside
        // one returned a truthy userdata instead of waiting, so a script could
        // go green without having waited. No shipped .lua used the library.
        //
        // The table cannot simply be dropped: mlua builds every async function
        // from `coroutine.yield`, read from the GLOBALS at creation time
        // (state/raw.rs, create_async_callback), and process handles create
        // theirs while the script runs. So the global stays and holds `yield`
        // and nothing else. A bare yield from script code is resumed at once
        // by the async driver, on the thread the hook covers.
        if observing && let Ok(original) = globals.get::<LuaTable>("coroutine") {
            let narrowed = lua
                .create_table()
                .map_err(|e| LuaError::VmError(format!("coroutine: {e}")))?;
            let yield_fn: LuaFunction = original
                .get("yield")
                .map_err(|e| LuaError::VmError(format!("coroutine.yield: {e}")))?;
            narrowed
                .set("yield", yield_fn)
                .map_err(|e| LuaError::VmError(format!("coroutine.yield: {e}")))?;
            globals
                .set("coroutine", narrowed)
                .map_err(|e| LuaError::VmError(format!("coroutine: {e}")))?;
        }
        // ORDER 1551-8gkg. Lua 5.4 does not verify bytecode, so a binary chunk
        // is a way around every restriction this function builds. `string.dump`
        // (which produces one) goes in BOTH classes, and Observing `load` — the
        // Cacheable class has none — is narrowed to text chunks whatever mode
        // the caller asks for. An explicit env argument is passed through, and
        // an ABSENT one stays absent (a nil env would strip the chunk's _ENV).
        if let Ok(string) = globals.get::<LuaTable>("string") {
            string
                .set("dump", LuaValue::Nil)
                .map_err(|e| LuaError::VmError(format!("string.dump: {e}")))?;
        }
        if observing && let Ok(raw) = globals.get::<LuaFunction>("load") {
            let text_only: LuaFunction = lua
                .load(
                    "local raw = ...\n\
                     return function(chunk, chunkname, _mode, ...)\n\
                       if select('#', ...) > 0 then return raw(chunk, chunkname, 't', (...)) end\n\
                       return raw(chunk, chunkname, 't')\n\
                     end",
                )
                .set_name("=text-only-load")
                .call(raw)
                .map_err(|e| LuaError::VmError(format!("load: {e}")))?;
            globals
                .set("load", text_only)
                .map_err(|e| LuaError::VmError(format!("load: {e}")))?;
        }
        if !observing && let Ok(math) = globals.get::<LuaTable>("math") {
            math.set("random", LuaValue::Nil)
                .map_err(|e| LuaError::VmError(format!("math.random: {e}")))?;
            math.set("randomseed", LuaValue::Nil)
                .map_err(|e| LuaError::VmError(format!("math.randomseed: {e}")))?;
        }
    }

    // ORDER 1367-q9yc. Pure shims exposed to both Cacheable and Observing classes:
    // (1) repo-rooted fs.read rejecting path traversals and absolute paths outside repo root;
    // (2) expect.contains, expect.matches, expect.eq returning boolean true or raising
    // an error with expected and actual values on mismatch.
    {
        let repo_root = find_repo_root();

        let fs_table = lua
            .create_table()
            .map_err(|e| LuaError::VmError(format!("failed to create fs table: {e}")))?;

        let f_read = {
            let root = repo_root.clone();
            let reads = reads.clone();
            lua.create_function(move |lua, path_str: String| {
                let root = root.clone().map_err(mlua::Error::RuntimeError)?;
                if path_str.is_empty() {
                    return Err(mlua::Error::RuntimeError(
                        "fs.read: refused — empty path".to_string(),
                    ));
                }
                let host = host_path_str(&path_str);
                let path = Path::new(host.as_ref());
                let normalized = if path.is_absolute() {
                    normalize_path(path)
                } else {
                    normalize_path(&root.join(path))
                };
                // 1411-b5fk: compare after resolving a symlinked prefix of the
                // root (macOS /var -> /private/var), exactly as the write verbs do.
                // 1412-n5cp: an unresolvable path is refused, never compared
                // lexically.
                if !containment_path(&normalized).is_some_and(|c| c.starts_with(&root)) {
                    return Err(mlua::Error::RuntimeError(format!(
                        "fs.read: refused — path '{path_str}' is outside repository root"
                    )));
                }
                if let Ok(canon) = normalized.canonicalize().map(strip_verbatim)
                    && !canon.starts_with(&root)
                {
                    return Err(mlua::Error::RuntimeError(format!(
                        "fs.read: refused — symlink '{path_str}' resolves outside repository root"
                    )));
                }
                // Record the bytes THIS call observed. A post-evaluation
                // reread can see different bytes and falsely authenticate the
                // verdict against a state it never evaluated (1470-dbuw).
                let bytes = std::fs::read(&normalized);
                let digest = bytes.as_ref().ok().map(|b| Sha256::digest(b).into());
                if let Ok(mut log) = reads.lock() {
                    log.push(ReadObservation {
                        path: normalized,
                        digest,
                    });
                }
                let bytes = bytes.map_err(|e| {
                    mlua::Error::RuntimeError(format!("fs.read: failed to read '{path_str}': {e}"))
                })?;
                lua.create_string(&bytes)
            })
            .map_err(|e| LuaError::VmError(format!("fs.read: {e}")))?
        };
        fs_table
            .set("read", f_read)
            .map_err(|e| LuaError::VmError(format!("fs.read: {e}")))?;

        lua.globals()
            .set("fs", fs_table)
            .map_err(|e| LuaError::VmError(format!("failed to set fs global: {e}")))?;

        let expect_table = lua
            .create_table()
            .map_err(|e| LuaError::VmError(format!("failed to create expect table: {e}")))?;

        let f_contains = lua
            .create_function(|_, (haystack, needle): (String, String)| {
                if haystack.contains(&needle) {
                    Ok(true)
                } else {
                    Err(mlua::Error::RuntimeError(format!(
                        "expectation failed: expected string to contain {:?}, got {:?}",
                        needle, haystack
                    )))
                }
            })
            .map_err(|e| LuaError::VmError(format!("expect.contains: {e}")))?;
        expect_table
            .set("contains", f_contains)
            .map_err(|e| LuaError::VmError(format!("expect.contains: {e}")))?;

        let f_matches = lua
            .create_function(|_, (haystack, pattern): (String, String)| {
                let re = regex::Regex::new(&pattern).map_err(|e| {
                    mlua::Error::RuntimeError(format!(
                        "expect.matches: invalid regex pattern {:?}: {e}",
                        pattern
                    ))
                })?;
                if re.is_match(&haystack) {
                    Ok(true)
                } else {
                    Err(mlua::Error::RuntimeError(format!(
                        "expectation failed: expected string to match pattern {:?}, got {:?}",
                        pattern, haystack
                    )))
                }
            })
            .map_err(|e| LuaError::VmError(format!("expect.matches: {e}")))?;
        expect_table
            .set("matches", f_matches)
            .map_err(|e| LuaError::VmError(format!("expect.matches: {e}")))?;

        let f_eq = lua
            .create_function(|_, (actual, expected): (LuaValue, LuaValue)| {
                if values_equal(&actual, &expected) {
                    Ok(true)
                } else {
                    let act_str = format_lua_value(&actual);
                    let exp_str = format_lua_value(&expected);
                    Err(mlua::Error::RuntimeError(format!(
                        "expectation failed: expected {exp_str}, got {act_str}"
                    )))
                }
            })
            .map_err(|e| LuaError::VmError(format!("expect.eq: {e}")))?;
        expect_table
            .set("eq", f_eq)
            .map_err(|e| LuaError::VmError(format!("expect.eq: {e}")))?;

        lua.globals()
            .set("expect", expect_table)
            .map_err(|e| LuaError::VmError(format!("failed to set expect global: {e}")))?;
    }

    // 1375-btuf: the shared std tables, by class. Registered AFTER the
    // Cacheable allow-list cut, and every name it adds for Cacheable is on
    // that allow-list (lua_std::tables), so this adds, never widens by deny.
    crate::lua_std::register(&lua, class)
        .map_err(|e| LuaError::VmError(format!("lua_std: {e}")))?;

    let expert = lua
        .create_table()
        .map_err(|e| LuaError::VmError(format!("failed to create expert table: {e}")))?;

    // log_info — both classes.
    {
        let f = lua
            .create_function(|_, msg: String| {
                eprintln!("[lua-predicate] {msg}");
                Ok(())
            })
            .map_err(|e| LuaError::VmError(format!("log_info: {e}")))?;
        expert
            .set("log_info", f)
            .map_err(|e| LuaError::VmError(format!("log_info: {e}")))?;
    }

    // verbs() — both classes. Enumerable capability set.
    {
        let list: Vec<String> = class.verbs().iter().map(|s| s.to_string()).collect();
        let f = lua
            .create_function(move |lua, ()| {
                let t = lua.create_table()?;
                for (i, v) in list.iter().enumerate() {
                    t.set(i + 1, v.clone())?;
                }
                Ok(t)
            })
            .map_err(|e| LuaError::VmError(format!("verbs: {e}")))?;
        expert
            .set("verbs", f)
            .map_err(|e| LuaError::VmError(format!("verbs: {e}")))?;
    }

    if matches!(class, PredicateClass::Observing) {
        // now_ms — OBSERVING ONLY. See the header: a clock read is an
        // observation, and caching a predicate that branches on it returns an
        // answer computed at a time that has passed.
        {
            let f = lua
                .create_function(|_, ()| {
                    Ok(std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_millis() as u64)
                })
                .map_err(|e| LuaError::VmError(format!("now_ms: {e}")))?;
            expert
                .set("now_ms", f)
                .map_err(|e| LuaError::VmError(format!("now_ms: {e}")))?;
        }

        // shell{argv} — OBSERVING ONLY, and ARGV ONLY.
        //
        // The argument is a Lua SEQUENCE of strings, never a command line to be
        // parsed. There is deliberately no string form: that deletes quoting,
        // word-splitting, globbing and injection as a class, which is the single
        // constraint doing the most work in 1252-fg9e and the reason this verb
        // can be exposed to agent-authored code at all.
        //
        // Rust spawns, owns the fds, drains them concurrently, enforces the
        // timeout and reaps. Lua receives a VALUE.
        {
            let f = lua
                .create_function(|lua, spec: LuaTable| {
                    let mut argv: Vec<String> = Vec::new();
                    for pair in spec.clone().sequence_values::<String>() {
                        argv.push(pair?);
                    }
                    if argv.is_empty() {
                        return Err(mlua::Error::RuntimeError(
                            "expert.shell: refused — empty argv; pass a sequence like \
                             {\"git\",\"status\"}, never a command string"
                                .to_string(),
                        ));
                    }
                    let timeout_ms: Option<u64> = spec.get("timeout_ms").ok().flatten();
                    // 1443-isrk: the policy decides before anything spawns.
                    // 1551-nyzb: against the cwd the child will run in, from
                    // the base environment, with the default deadline.
                    let cmd = prepare_shell(argv, timeout_ms)?;

                    // A dedicated current-thread runtime: this is called from
                    // synchronous Lua, and block_on inside an existing runtime
                    // would panic. Cheap relative to a process spawn.
                    let rt = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .map_err(|e| mlua::Error::RuntimeError(format!("runtime: {e}")))?;
                    let result = rt.block_on(cmd.run());
                    // 1392-bcby, proc.run's 1384-aixy defect in this verb: DROPPING
                    // the runtime waits for its blocking pipe threads, which on
                    // Windows outlive a deadline while a grandchild holds the pipes
                    // (proc.run: reported wall_ms=544, returned 30.2 s later). On
                    // EVERY path, error included, hand them off instead. Unix reads
                    // pipes through async fds and never waited (yoga: 506/507 ms).
                    rt.shutdown_background();
                    let out = result.map_err(|e| mlua::Error::RuntimeError(format!("{e}")))?;
                    shell_result_to_lua(lua, out)
                })
                .map_err(|e| LuaError::VmError(format!("shell: {e}")))?;
            expert
                .set("shell", f.clone())
                .map_err(|e| LuaError::VmError(format!("shell: {e}")))?;
            // 1375-btuf: `sh.run{argv}` is the std name for the same verb;
            // `expert.shell` stays for the scripts that already call it.
            let sh = lua
                .create_table()
                .map_err(|e| LuaError::VmError(format!("sh: {e}")))?;
            sh.set("run", f)
                .map_err(|e| LuaError::VmError(format!("sh.run: {e}")))?;
            lua.globals()
                .set("sh", sh)
                .map_err(|e| LuaError::VmError(format!("sh: {e}")))?;
        }

        // proc.run{argv=...}: OBSERVING ONLY (order 1384-aixy, design 4.1). The
        // Cacheable class filters its globals to CACHEABLE_STDLIB_GLOBALS, so it
        // can never see `proc` (a process is an observation).
        {
            let run = lua
                .create_function(proc_run)
                .map_err(|e| LuaError::VmError(format!("proc.run: {e}")))?;
            let proc_t = lua
                .create_table()
                .map_err(|e| LuaError::VmError(format!("proc: {e}")))?;
            proc_t
                .set("run", run)
                .map_err(|e| LuaError::VmError(format!("proc.run: {e}")))?;
            lua.globals()
                .set("proc", proc_t)
                .map_err(|e| LuaError::VmError(format!("proc: {e}")))?;
        }

        // fs write verbs: OBSERVING ONLY (order 1380-u7sq).
        register_fs_write_verbs(&lua)?;
    }

    lua.globals()
        .set("expert", expert)
        .map_err(|e| LuaError::VmError(format!("failed to set expert global: {e}")))?;

    Ok(lua)
}

/// A registered predicate and the class it was registered in.
pub struct Predicate {
    pub name: String,
    pub class: PredicateClass,
    source: String,
}

/// Registry that owns each predicate's environment and the cache for the
/// cacheable class.
///
/// THE CACHE IS CONTENT-ADDRESSED, and it is populated ONLY for `Cacheable`.
/// An entry is found by (name, source, argument) and SERVED only while every file the
/// predicate read through `fs.read` still has the digest it had when the
/// verdict was computed (review of 1367-q9yc: keying on (name, arg) alone
/// replayed a stale verdict after a file edit). A Cacheable predicate is thus a
/// pure function of its argument AND the bytes it read, which is what the memo
/// may assume. There is no flag to cache an observing predicate.
#[derive(Default)]
pub struct PredicateRegistry {
    predicates: BTreeMap<String, Predicate>,
    cache: BTreeMap<(String, String, String), CacheEntry>,
    /// How many times a cached value was served, for tests that need to prove a
    /// second call did NOT re-execute.
    pub cache_hits: usize,
}

struct CacheEntry {
    verdict: bool,
    inputs: Vec<ReadObservation>,
}

fn file_digest(path: &Path) -> Option<[u8; 32]> {
    std::fs::read(path).ok().map(|b| Sha256::digest(&b).into())
}

impl CacheEntry {
    fn still_valid(&self) -> bool {
        self.inputs
            .iter()
            .all(|read| file_digest(&read.path) == read.digest)
    }
}

impl PredicateRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    /// Register a predicate from Lua source. The source must define a global
    /// function named `name`.
    pub fn register(
        &mut self,
        name: &str,
        class: PredicateClass,
        source: &str,
    ) -> Result<(), LuaError> {
        // Compile it once here so a syntax error is a registration failure
        // rather than a surprise at the first call.
        let lua = build_environment(class)?;
        lua.load(crate::script_run::shebang_as_comment(source).as_ref())
            .exec()
            .map_err(|e| LuaError::LoadError(format!("predicate {name}: {e}")))?;
        let _: LuaFunction = lua
            .globals()
            .get(name)
            .map_err(|e| LuaError::LoadError(format!("predicate {name} not defined: {e}")))?;
        // A successfully compiled replacement invalidates every old argument;
        // a failed replacement leaves the registered source and memo intact.
        self.cache
            .retain(|(registered, _, _), _| registered != name);
        self.predicates.insert(
            name.to_string(),
            Predicate {
                name: name.to_string(),
                class,
                source: source.to_string(),
            },
        );
        Ok(())
    }

    /// Load a predicate from a FILE, which is the forge-agent path: an agent
    /// writes a .lua file for an uncommitted spec and it executes with no
    /// recompilation of the host binary.
    pub fn register_file(
        &mut self,
        name: &str,
        class: PredicateClass,
        path: &Path,
    ) -> Result<(), LuaError> {
        let source = std::fs::read_to_string(path)
            .map_err(|e| LuaError::LoadError(format!("read {}: {e}", path.display())))?;
        self.register(name, class, &source)
    }

    pub fn names(&self) -> Vec<&str> {
        self.predicates.keys().map(|s| s.as_str()).collect()
    }

    pub fn class_of(&self, name: &str) -> Option<PredicateClass> {
        self.predicates.get(name).map(|p| p.class)
    }

    /// Evaluate a predicate against a string argument.
    ///
    /// A `Cacheable` result is memoised; an `Observing` result never is. The
    /// branch is on the CLASS, which is the thing the environment was built
    /// from, so the classification cannot drift away from what the predicate can
    /// actually reach.
    pub fn eval(&mut self, name: &str, arg: &str) -> Result<bool, LuaError> {
        let p = self
            .predicates
            .get(name)
            .ok_or_else(|| LuaError::LoadError(format!("no such predicate: {name}")))?;
        let class = p.class;
        let source = p.source.clone();
        let key = (name.to_string(), source.clone(), arg.to_string());

        if class.is_cacheable()
            && let Some(hit) = self.cache.get(&key)
            && hit.still_valid()
        {
            self.cache_hits += 1;
            return Ok(hit.verdict);
        }

        let reads = ReadLog::default();
        let lua = build_environment_logged(class, reads.clone())?;
        lua.load(crate::script_run::shebang_as_comment(&source).as_ref())
            .exec()
            .map_err(|e| LuaError::VmError(format!("predicate {name}: {e}")))?;
        let f: LuaFunction = lua
            .globals()
            .get(name)
            .map_err(|e| LuaError::VmError(format!("predicate {name}: {e}")))?;
        let verdict: bool = f
            .call(arg.to_string())
            .map_err(|e| LuaError::VmError(format!("predicate {name}: {e}")))?;

        if class.is_cacheable() {
            let mut inputs = reads
                .lock()
                .map_err(|_| LuaError::VmError("predicate read log poisoned".into()))?
                .clone();
            inputs.sort();
            inputs.dedup();
            self.cache.insert(key, CacheEntry { verdict, inputs });
        }
        Ok(verdict)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_colon_joined_path_becomes_a_windows_list() {
        let g = Some("C:/Git");
        let cases = [
            // a stub dir glued to the inherited list, the shape fixtures write
            (
                r"C:/w/bin:C:\Windows\system32;D:\tools",
                r"C:/w/bin;C:\Windows\system32;D:\tools",
            ),
            (
                "C:/w/bin:/usr/bin:/bin",
                "C:/w/bin;C:/Git/usr/bin;C:/Git/bin",
            ),
            // already a Windows list: unchanged, but for empty entries
            (r"C:\a;C:\b c\d;", r"C:\a;C:\b c\d"),
            ("", ""),
        ];
        for (list, want) in cases {
            assert_eq!(windows_path_list(list, g), want, "{list}");
        }
        assert_eq!(windows_path_list("/usr/bin", None), "/usr/bin");
        if cfg!(windows) {
            assert_eq!(windows_path_list("/c/w:/d/x", g), "C:/w;D:/x");
        }
    }

    #[test]
    fn a_unix_program_path_becomes_gits_own() {
        let g = Some("Z:/no-such-git");
        for (program, want) in [
            ("/usr/bin/env", "Z:/no-such-git/usr/bin/env"),
            ("/bin/sleep", "Z:/no-such-git/usr/bin/sleep"),
            ("git", "git"),
            ("C:/x/y.exe", "C:/x/y.exe"),
            ("/usr/local/bin/x", "/usr/local/bin/x"),
        ] {
            assert_eq!(windows_program(program, g), want, "{program}");
        }
        assert_eq!(windows_program("/usr/bin/env", None), "/usr/bin/env");
        if cfg!(windows) {
            assert_eq!(windows_program("/c/x/y.sh", g), "C:/x/y.sh");
            for program in ["/usr/bin/env", "/bin/bash", "/bin/sh"] {
                let p = windows_program(program, git_root());
                assert!(Path::new(&format!("{p}.exe")).is_file(), "{program} -> {p}");
            }
        }
    }

    /// ORDER 2979-zyid.
    #[test]
    fn a_path_given_to_env_takes_the_form_gits_env_searches() {
        let run = |args: &[&str]| {
            let mut v: Vec<String> = args.iter().map(|a| a.to_string()).collect();
            posix_path_for_env(&mut v, Some("C:/Git"));
            v
        };
        let mixed = "PATH=C:/w/bin:D:\\tools;C:\\Windows:/usr/bin";
        assert_eq!(
            run(&[
                "C:/Git/usr/bin/env",
                "-i",
                "A=b",
                mixed,
                "bash",
                "PATH=C:/kept"
            ]),
            [
                "C:/Git/usr/bin/env",
                "-i",
                "A=b",
                "PATH=/c/w/bin:/d/tools:/c/Windows:/c/Git/usr/bin",
                "bash",
                "PATH=C:/kept",
            ]
        );
        assert_eq!(run(&["env", "PATH="]), ["env", "PATH="]);
        assert_eq!(run(&["printf", mixed]), ["printf", mixed]);
        assert!(run(&[]).is_empty());
    }

    /// The door applies both: a child runs in an msys cwd and finds a program
    /// that only a `:`-joined PATH names.
    #[test]
    #[cfg(windows)]
    fn proc_run_takes_an_msys_cwd_and_a_colon_joined_path() {
        let t = tempfile::tempdir().unwrap();
        let dir = t.path().to_str().unwrap().replace('\\', "/");
        let msys = format!("/{}{}", dir[..1].to_ascii_lowercase(), &dir[2..]);
        let lua = Lua::new();
        let spec: LuaTable = lua
            .load(format!(
                "return {{ argv = {{ 'git' }}, cwd = '{msys}', env = {{ PATH = '{dir}/bin:/usr/bin' }} }}"
            ))
            .eval()
            .unwrap();
        let snap = validate_proc(spec, "proc.run", false).unwrap();
        assert_eq!(snap.cwd.to_str().unwrap(), dir);
        let path = &snap.env[0].1;
        assert!(path.starts_with(&format!("{dir}/bin;")), "{path}");
        assert!(
            path.ends_with("/usr/bin") && Path::new(&path[dir.len() + 5..]).is_dir(),
            "{path}"
        );
    }

    /// ORDER 2453-ap8y (census item cens-a). On Windows an msys path gains its drive; elsewhere
    /// `/c/x` is an ordinary absolute path and is left exactly as written.
    /// Strings that only look similar (`/cx`, `//c/x`, a relative `c/x`) never
    /// translate.
    #[test]
    fn an_msys_path_gains_its_drive_on_windows_only() {
        let cases = [("/c/Users/x", "C:/Users/x"), ("/d", "D:/"), ("/c/", "C:/")];
        for (input, windows) in cases {
            let want = if cfg!(windows) { windows } else { input };
            assert_eq!(host_path_str(input), want, "{input}");
        }
        for unchanged in ["/cx/y", "//c/x", "c/x", "C:/Users/x", "", "/", "/1/x"] {
            assert_eq!(
                host_path_str(unchanged),
                unchanged,
                "{unchanged:?} must not translate"
            );
        }
    }

    /// Order 1470-dbuw: replacing source must never replay the old verdict.
    #[test]
    fn re_registering_a_predicate_invalidates_its_memo() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        // target/ may be a warm-cache symlink outside this checkout. The real
        // repository-bound read must remain inside it; never relax containment.
        let fixture = tempfile::Builder::new()
            .prefix("lua-source-replace-")
            .tempfile_in(&root)
            .expect("create repository-local input");
        let rel = fixture.path().file_name().unwrap().to_str().unwrap();
        std::fs::write(fixture.path(), "same").expect("write unchanged input");

        let mut reg = PredicateRegistry::new();
        reg.register(
            "changed",
            PredicateClass::Cacheable,
            "function changed(p) return fs.read(p) == 'same' end",
        )
        .expect("register first source");
        assert!(reg.eval("changed", rel).expect("first evaluation"));
        assert!(reg.eval("changed", rel).expect("cached evaluation"));
        assert_eq!(reg.cache_hits, 1);

        reg.register(
            "changed",
            PredicateClass::Cacheable,
            "function changed(p) return fs.read(p) == 'different' end",
        )
        .expect("register replacement source");
        assert!(!reg.eval("changed", rel).expect("replacement evaluation"));
        assert_eq!(reg.cache_hits, 1, "replacement may not be a cache hit");
    }

    /// A predicate file that carries the runner shebang still registers and
    /// evaluates: Lua's load() rejects a `#!` first line (2865-vqbj).
    #[test]
    fn a_predicate_with_a_runner_shebang_loads() {
        let mut reg = PredicateRegistry::new();
        reg.register(
            "sb",
            PredicateClass::Cacheable,
            "#!/usr/bin/env -S tillandsias-plan script run\nfunction sb(x) return x == 'y' end",
        )
        .expect("a shebang first line must not be a syntax error");
        assert!(reg.eval("sb", "y").expect("evaluates"));
    }

    /// The read log captures observed bytes before a later file replacement.
    /// This is the deterministic read-then-write schedule behind 1470-dbuw.
    #[test]
    fn read_log_authenticates_bytes_returned_to_lua() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let fixture = tempfile::Builder::new()
            .prefix("lua-read-log-")
            .tempfile_in(&root)
            .expect("create repository-local input");
        let rel = fixture.path().file_name().unwrap().to_str().unwrap();
        std::fs::write(fixture.path(), "before").expect("write first version");

        let reads = ReadLog::default();
        let lua = build_environment_logged(PredicateClass::Cacheable, reads.clone())
            .expect("pure environment");
        let observed: String = lua
            .load(format!("return fs.read('{rel}')"))
            .eval()
            .expect("read from Lua");
        assert_eq!(observed, "before");
        std::fs::write(fixture.path(), "after").expect("replace after read");

        let inputs = reads.lock().expect("read log").clone();
        assert_eq!(inputs.len(), 1, "one read must be recorded");
        let expected: [u8; 32] = Sha256::digest(b"before").into();
        assert_eq!(inputs[0].digest, Some(expected));
        assert!(
            !CacheEntry {
                verdict: true,
                inputs,
            }
            .still_valid(),
            "a verdict over old bytes cannot validate against new bytes"
        );
    }

    /// Review of 1367-q9yc (b): the filesystem root is never a repository root,
    /// so a cwd of `/` cannot turn every absolute path into an "inside" one.
    #[test]
    fn the_filesystem_root_is_refused_as_a_repository_root() {
        let err = validate_repo_root(PathBuf::from("/")).unwrap_err();
        assert!(
            err.contains("refused") && err.contains("filesystem root"),
            "{err}"
        );
        let missing = validate_repo_root(PathBuf::from("/definitely/not/a/dir/1367")).unwrap_err();
        assert!(missing.contains("unresolvable"), "{missing}");
        assert!(validate_repo_root(std::env::temp_dir()).is_ok());
    }

    /// ORDER 2120-a44w. PROJECT_ROOT names the real checkout (the litmus runner
    /// exports it); a fixture's scratch repository lives under that checkout's
    /// target/. From inside the scratch repo the scratch repo is the root, not
    /// the checkout; from the checkout itself PROJECT_ROOT is honoured; and
    /// TILLANDSIAS_REPO_ROOT is still the explicit override.
    #[test]
    fn project_root_is_honoured_only_from_its_own_repository() {
        let base = std::env::temp_dir().join(format!("a44w-{}", std::process::id()));
        let project = base.join("project");
        let scratch = project.join("target/plan-scratch/fixture");
        std::fs::create_dir_all(project.join(".git")).unwrap();
        std::fs::create_dir_all(scratch.join(".git")).unwrap();
        let pr = Some(project.to_string_lossy().into_owned());
        let canon = |p: Option<PathBuf>| p.map(|p| p.canonicalize().unwrap());

        // The defect: PROJECT_ROOT beat the scratch repo the cwd is in.
        assert_eq!(
            canon(locate_repo_root_from(
                None,
                pr.clone(),
                Some(scratch.clone()),
                None,
                None
            )),
            Some(scratch.canonicalize().unwrap())
        );
        // From the project itself (or a subdir with no marker of its own) it counts.
        assert_eq!(
            canon(locate_repo_root_from(
                None,
                pr.clone(),
                Some(project.join("target")),
                None,
                None
            )),
            Some(project.canonicalize().unwrap())
        );
        // The explicit override is not narrowed.
        assert_eq!(
            canon(locate_repo_root_from(
                Some(project.to_string_lossy().into_owned()),
                None,
                Some(scratch.clone()),
                None,
                None
            )),
            Some(project.canonicalize().unwrap())
        );
        let _ = std::fs::remove_dir_all(&base);
    }

    /// ORDER 2213-ag5u. In script mode the runner binary's own checkout is
    /// never the root: a scratch dir that is not a repository (the fixture
    /// that measured the real tree 27/27) resolves to NOTHING, and a script
    /// inside a repository roots at that repository even from a foreign cwd.
    #[test]
    fn script_mode_never_falls_back_to_the_runners_checkout() {
        let base = crate::test_scratch::path(format!("ag5u-{}", std::process::id()));
        let scratch = base.join("scratch");
        let repo = base.join("repo");
        let runner_checkout = base.join("runner");
        for d in [
            &scratch,
            &repo.join("scripts/lua"),
            &runner_checkout.join("target/release"),
        ] {
            std::fs::create_dir_all(d).unwrap();
        }
        std::fs::create_dir_all(repo.join(".git")).unwrap();
        std::fs::create_dir_all(runner_checkout.join(".git")).unwrap();
        let exe = runner_checkout.join("target/release/tillandsias-plan");
        let in_scratch = scratch.join("fixture.lua");
        let in_repo = repo.join("scripts/lua/fixture.lua");

        // The defect's shape: cwd and script in a non-repo scratch dir, the
        // runner in a checkout. Script mode: no root. Pre-fix: the runner's.
        assert_eq!(
            locate_repo_root_from(
                None,
                None,
                Some(scratch.clone()),
                Some(in_scratch.clone()),
                Some(exe.clone())
            ),
            None
        );
        // MUTATION CONTROL: outside script mode the exe walk still answers, so
        // the None above is script mode's doing, not a fixture that cannot find
        // the runner's checkout at all.
        assert_eq!(
            locate_repo_root_from(None, None, Some(scratch.clone()), None, Some(exe.clone())),
            Some(runner_checkout.clone())
        );
        // A script inside a repository, run from a foreign cwd: its repository.
        assert_eq!(
            locate_repo_root_from(
                None,
                None,
                Some(scratch.clone()),
                Some(in_repo.clone()),
                Some(exe.clone())
            )
            .map(|p| p.canonicalize().unwrap()),
            Some(repo.canonicalize().unwrap())
        );
        // The cwd's repository still comes first, and the explicit override first of all.
        assert_eq!(
            locate_repo_root_from(
                None,
                None,
                Some(repo.join("scripts")),
                Some(in_scratch.clone()),
                Some(exe.clone())
            ),
            Some(repo.clone())
        );
        assert_eq!(
            locate_repo_root_from(
                Some(scratch.display().to_string()),
                None,
                Some(repo.clone()),
                Some(in_repo),
                Some(exe)
            ),
            Some(scratch.clone())
        );
        let _ = std::fs::remove_dir_all(&base);
    }

    /// ORDER 1411-b5fk. The macOS shape on any Unix: the root is canonical, the
    /// request arrives through a SYMLINKED ALIAS of it (as `/var/folders/…`
    /// reaches `/private/var/folders/…`). Pre-fix this was refused as "outside
    /// the repository root" and the archiver test failed on every Mac.
    #[cfg(unix)]
    #[test]
    fn a_write_through_a_symlinked_alias_of_the_root_is_inside() {
        let dir = tempfile::tempdir().expect("tempdir");
        let real = dir.path().join("real");
        std::fs::create_dir(&real).expect("mkdir real");
        let alias = dir.path().join("alias");
        std::os::unix::fs::symlink(&real, &alias).expect("symlink alias");
        let root = real.canonicalize().expect("canonical root");
        // A path that does not exist yet, spelled through the alias.
        let req = alias.join("plan").join("archive");
        let got = resolve_write_path(&root, req.to_str().unwrap(), "fs.mkdir");
        assert!(
            got.is_ok(),
            "a symlinked alias of the root is inside it: {got:?}"
        );
    }

    /// The escape check keeps its teeth: a symlink INSIDE the root that points
    /// OUTSIDE it is still refused, both for a new path under it and for reads.
    #[cfg(unix)]
    #[test]
    fn a_symlink_escaping_the_root_is_still_refused() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root_dir = dir.path().join("root");
        let outside = dir.path().join("outside");
        std::fs::create_dir(&root_dir).expect("mkdir root");
        std::fs::create_dir(&outside).expect("mkdir outside");
        std::os::unix::fs::symlink(&outside, root_dir.join("escape")).expect("symlink escape");
        let root = root_dir.canonicalize().expect("canonical root");
        let req = root.join("escape").join("new-file");
        let got = resolve_write_path(&root, req.to_str().unwrap(), "fs.write");
        assert!(
            got.is_err(),
            "a symlink resolving outside the root must be refused: {got:?}"
        );
        assert!(
            !containment_path(&req).is_some_and(|c| c.starts_with(&root)),
            "containment must see through the escaping symlink"
        );
    }

    /// ORDER 1412-n5cp. A DANGLING in-root link to an outside path is refused
    /// by the SANDBOX for every write verb, and named as unresolvable. Pre-fix,
    /// every one of these was admitted (safe only by how the verbs wrote).
    #[cfg(unix)]
    #[test]
    fn a_dangling_in_root_symlink_is_refused_by_every_write_verb() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root_dir = dir.path().join("root");
        let outside = dir.path().join("outside");
        std::fs::create_dir(&root_dir).expect("mkdir root");
        std::fs::create_dir(&outside).expect("mkdir outside");
        std::os::unix::fs::symlink(outside.join("newfile"), root_dir.join("x"))
            .expect("dangling symlink");
        let root = root_dir.canonicalize().expect("canonical root");
        for verb in ["fs.write", "fs.mkdir", "fs.list", "fs.exists"] {
            for req in [root.join("x"), root.join("x").join("sub")] {
                let got = resolve_write_path(&root, req.to_str().unwrap(), verb);
                let err = got.expect_err(&format!("{verb} admitted {}", req.display()));
                assert!(err.contains("cannot be resolved"), "{verb}: {err}");
            }
        }
        assert!(containment_path(&root.join("x")).is_none());
        // A plain absent path (no link) is still resolvable and inside.
        assert!(resolve_write_path(&root, root.join("new").to_str().unwrap(), "fs.write").is_ok());
    }
}
