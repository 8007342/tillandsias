//! ORDER 1446-xqi6 — hook templates, installed on demand per project.
//!
//! Operator ruling 7 (2026-09-27): a fresh project in a forge pushes to main by
//! default; as a project grows it installs hooks on demand, and those hooks
//! return not only the error but the AFFORDANCE ("this project at this state
//! needs work in X format, use /<skill> for instructions").
//!
//! THE SHAPE:
//! - One Lua template per client event is embedded here (`include_str!`), so a
//!   forge with the plan binary can install hooks for a project that has no
//!   Tillandsias checkout. A project's `.tillandsias/hooks/<event>.lua` wins.
//! - `install` writes a bash stub per event that execs `tillandsias-plan
//!   discipline hook <event>`; the stub carries no logic and a missing plan
//!   binary refuses (`blocked:hook:<event>:no-plan-binary`), never falls back.
//! - The seed's LEVEL chooses the set: level 0 gets the advisory post-commit and
//!   post-merge plus a pre-push that never refuses (the floor's `check-ref`
//!   refuses nothing); level 1 and up add the pre-commit and post-checkout
//!   advisories, and pre-push refuses at the seed's enforcement.
//! - `raise` moves the seed's level forward only, publishes the level as
//!   `refs/tillandsias/discipline/<n>/raised`, and the caller reinstalls.
//!
//! Mirror events (pre-receive, post-receive) are 1446-87cy's half.

use crate::branch_discipline as bd;
use std::path::{Path, PathBuf};
use std::process::Command;

/// The marker that makes a hook file ours: `install` rewrites a file carrying
/// it and never touches one that does not.
pub const STUB_MARKER: &str = "# tillandsias-discipline-hook v1";

pub const CLIENT_EVENTS: [&str; 5] = [
    "pre-commit",
    "post-commit",
    "post-merge",
    "post-checkout",
    "pre-push",
];

/// The integration branch `raise` names when the project has none and the
/// caller named none.
pub const DEFAULT_INTEGRATION: &str = "develop";

/// The embedded template for a client event.
pub fn template(event: &str) -> Option<&'static str> {
    Some(match event {
        "pre-commit" => include_str!("../hooks/pre-commit.lua"),
        "post-commit" => include_str!("../hooks/post-commit.lua"),
        "post-merge" => include_str!("../hooks/post-merge.lua"),
        "post-checkout" => include_str!("../hooks/post-checkout.lua"),
        "pre-push" => include_str!("../hooks/pre-push.lua"),
        _ => return None,
    })
}

/// Which events a level installs. Forward-only levels mean the set only grows.
pub fn events_for_level(level: u8) -> &'static [&'static str] {
    if level == 0 {
        &["post-commit", "post-merge", "pre-push"]
    } else {
        &CLIENT_EVENTS
    }
}

/// The project override path for an event.
pub fn override_path(root: &Path, event: &str) -> PathBuf {
    root.join(".tillandsias")
        .join("hooks")
        .join(format!("{event}.lua"))
}

/// The installed stub: bash-3.2 clean, no logic, fails closed.
pub fn stub(event: &str) -> String {
    format!(
        "#!/usr/bin/env bash\n\
         {STUB_MARKER} {event}\n\
         # Installed by `tillandsias-plan discipline install-hooks` (order 1446-xqi6).\n\
         # The logic is the {event} template embedded in the plan binary, or this\n\
         # project's .tillandsias/hooks/{event}.lua when present. Nothing is decided\n\
         # here: without a runnable plan binary this hook refuses, it never falls back.\n\
         PLAN=\"${{TILLANDSIAS_PLAN_BIN:-$(command -v tillandsias-plan 2>/dev/null)}}\"\n\
         if [ -z \"$PLAN\" ] || ! \"$PLAN\" capabilities >/dev/null 2>&1; then\n\
         \x20   echo \"blocked:hook:{event}:no-plan-binary\"\n\
         \x20   echo \"  no runnable tillandsias-plan (${{PLAN:-none}}); remedy: install it, or set TILLANDSIAS_PLAN_BIN\" >&2\n\
         \x20   exit 1\n\
         fi\n\
         exec \"$PLAN\" discipline hook {event} \"$@\"\n"
    )
}

fn git(root: &Path, args: &[&str]) -> Option<String> {
    git_env(root, args, &[])
}

/// `git` with extra environment, so a test can point git at a scratch global
/// config without mutating this process's environment.
fn git_env(root: &Path, args: &[&str], env: &[(&str, &str)]) -> Option<String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(root)
        .args(args)
        .envs(env.iter().copied())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// What `install` did.
#[derive(Debug)]
pub struct Installed {
    pub level: u8,
    pub dir: PathBuf,
    /// Events whose hook is ours after this run.
    pub ours: Vec<String>,
    /// Hooks written or rewritten by this run (0 on an idempotent re-run).
    pub changed: usize,
    /// (event, path) of a hook file that exists and is not ours: left alone.
    pub not_ours: Vec<(String, PathBuf)>,
    /// When this run set the repo-local core.hooksPath beside a global or
    /// system one, the line that says so (1788-qlwq slice 1).
    pub hooks_path_set: Option<String>,
}

/// Install the level's stubs. `Err` carries a one-line refusal verdict.
///
/// The hooks dir: a repo-LOCAL (or worktree) core.hooksPath is honoured; with
/// none set, the common git dir's `hooks/` is used and set LOCALLY. A
/// core.hooksPath from global or system config is never written into (1442-wyf9:
/// that would arm these hooks in every repository on the box); the local one is
/// set beside it and `hooks_path_set` says so (1788-qlwq). Any other scope is
/// refused.
pub fn install(root: &Path, level: u8) -> Result<Installed, String> {
    install_env(root, level, &[])
}

fn install_env(root: &Path, level: u8, env: &[(&str, &str)]) -> Result<Installed, String> {
    let git = |root: &Path, args: &[&str]| git_env(root, args, env);
    // Set the common git dir's `hooks/` as this repo's LOCAL core.hooksPath.
    let set_local = || -> Result<PathBuf, String> {
        let common = git(
            root,
            &["rev-parse", "--path-format=absolute", "--git-common-dir"],
        )
        .ok_or_else(|| "refused:discipline:install-hooks:not-a-git-repo".to_string())?;
        let dir = PathBuf::from(common).join("hooks");
        let dir_s = dir.to_string_lossy().to_string();
        git(root, &["config", "core.hooksPath", &dir_s])
            .ok_or_else(|| "refused:discipline:install-hooks:cannot-set-hooks-path".to_string())?;
        Ok(dir)
    };
    let mut hooks_path_set = None;
    let dir = match git(root, &["config", "--show-scope", "--get", "core.hooksPath"]) {
        Some(line) => {
            let (scope, value) = line.split_once('\t').unwrap_or(("", line.as_str()));
            match scope {
                "local" | "worktree" => {
                    let p = PathBuf::from(value);
                    if p.is_absolute() { p } else { root.join(p) }
                }
                // 1788-qlwq: the forge image sets a GLOBAL hooksPath, so every
                // new project met this as a refusal. Writing into the global
                // dir stays forbidden (1442-wyf9); a local hooksPath beside it
                // overrides it for this repo only, and the run says so.
                "global" | "system" => {
                    let dir = set_local()?;
                    hooks_path_set = Some(format!(
                        "set:discipline:install-hooks:local-hooks-path:{} \
                         (this repo's core.hooksPath now overrides the {scope} one, {value}, which is left untouched)",
                        dir.display()
                    ));
                    dir
                }
                other => {
                    let other = if other.is_empty() { "unknown" } else { other };
                    return Err(format!("refused:install-hooks:{other}-hooks-path:{value}"));
                }
            }
        }
        None => set_local()?,
    };
    std::fs::create_dir_all(&dir)
        .map_err(|e| format!("refused:discipline:install-hooks:hooks-dir-unwritable:{e}"))?;

    let mut ours = Vec::new();
    let mut changed = 0;
    let mut not_ours = Vec::new();
    for event in events_for_level(level) {
        let path = dir.join(event);
        let want = stub(event);
        match std::fs::read_to_string(&path) {
            Ok(have) if have == want => ours.push(event.to_string()),
            Ok(have) if !have.contains(STUB_MARKER) => {
                not_ours.push((event.to_string(), path));
            }
            _ => {
                if path.exists() && !is_ours(&path) {
                    not_ours.push((event.to_string(), path));
                    continue;
                }
                std::fs::write(&path, &want).map_err(|e| {
                    format!("refused:discipline:install-hooks:write-failed:{event}:{e}")
                })?;
                make_executable(&path);
                changed += 1;
                ours.push(event.to_string());
            }
        }
    }
    Ok(Installed {
        level,
        dir,
        ours,
        changed,
        not_ours,
        hooks_path_set,
    })
}

fn is_ours(path: &Path) -> bool {
    std::fs::read(path)
        .map(|b| String::from_utf8_lossy(&b).contains(STUB_MARKER))
        .unwrap_or(false)
}

#[cfg(unix)]
fn make_executable(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755));
}
#[cfg(not(unix))]
fn make_executable(_path: &Path) {}

/// Raise the project's level to `to`, forward-only. Returns the verdict line.
///
/// An existing seed keeps everything but its `level:` line (comments and all);
/// a missing seed is created. Level 1+ needs integration branches: an existing
/// seed without them gets `integration` for every platform, a new seed gets
/// `integration` (default DEFAULT_INTEGRATION) and `default_branch: enforced`.
/// The new text is validated by the same parser every reader uses before it is
/// written, and the level is published as refs/tillandsias/discipline/<to>/raised
/// when HEAD resolves, so a later hand edit below it is refused.
pub fn raise(root: &Path, to: u8, integration: Option<&str>) -> Result<String, String> {
    if to > 2 {
        return Err(format!("refused:discipline:raise:level-out-of-range:{to}"));
    }
    let current = bd::load(root, None);
    if let Some(r) = &current.refusal {
        return Err(format!("refused:discipline:raise:seed-refused:{r}"));
    }
    let from = current.level;
    if to <= from {
        return Err(format!(
            "refused:discipline:raise:forward-only:{from}->{to}"
        ));
    }
    let seed_path = root.join(bd::SEED_RELATIVE_PATH);
    let default_branch = bd::default_branch_of(root);
    let integ = integration.unwrap_or(DEFAULT_INTEGRATION);
    let text = match std::fs::read_to_string(&seed_path) {
        Ok(old) => {
            let mut replaced = false;
            let mut out: Vec<String> = old
                .lines()
                .map(|l| {
                    if !replaced && l.trim_start() == l && l.starts_with("level:") {
                        replaced = true;
                        format!("level: {to}")
                    } else {
                        l.to_string()
                    }
                })
                .collect();
            if !replaced {
                return Err("refused:discipline:raise:seed-has-no-level-line".into());
            }
            if to >= 1 && current.integration.is_empty() {
                out.push("integration:".into());
                for p in bd::PLATFORMS {
                    out.push(format!("  {p}: {integ}"));
                }
            }
            if to >= 2 && current.work_ref.is_none() {
                out.push(format!("work_ref: \"{}\"", bd::DEFAULT_WORK_REF));
            }
            out.join("\n") + "\n"
        }
        Err(_) => {
            let ref_grammar = if to >= 2 { "warn" } else { "advised" };
            let mut s = format!(
                "# Branch discipline seed (order 1443-w79y), created by\n\
                 # `tillandsias-plan discipline raise --to {to}` (order 1446-xqi6).\n\
                 # Levels only move forward; read it with `tillandsias-plan discipline show`.\n\
                 version: 1\n\
                 level: {to}\n\
                 enforcement:\n  default_branch: enforced\n  ref_grammar: {ref_grammar}\n\
                 default_branch: {default_branch}\n"
            );
            if to >= 1 {
                s.push_str("integration:\n");
                for p in bd::PLATFORMS {
                    s.push_str(&format!("  {p}: {integ}\n"));
                }
            }
            // 1788-qlwq slice 3: level 2 names work refs, so the seed carries
            // the grammar as a regex (a template like work/<id> refuses all).
            if to >= 2 {
                s.push_str(&format!(
                    "# work_ref is a regex, not a template.\nwork_ref: \"{}\"\n",
                    bd::DEFAULT_WORK_REF
                ));
            }
            s
        }
    };
    if let Err(reason) = bd::parse_seed(&text, bd::published_level(root), &default_branch) {
        return Err(format!("refused:discipline:raise:invalid-seed:{reason}"));
    }
    if let Some(dir) = seed_path.parent() {
        std::fs::create_dir_all(dir)
            .map_err(|e| format!("refused:discipline:raise:seed-unwritable:{e}"))?;
    }
    std::fs::write(&seed_path, &text)
        .map_err(|e| format!("refused:discipline:raise:seed-unwritable:{e}"))?;
    let published = git(
        root,
        &[
            "update-ref",
            &format!("refs/tillandsias/discipline/{to}/raised"),
            "HEAD",
        ],
    )
    .is_some();
    Ok(format!(
        "ok:discipline:raised:{from}->{to}:published={}",
        if published { "yes" } else { "no-head" }
    ))
}

/// Run one event's template (the project's override when present) in the
/// sandboxed Lua environment. Prints the verdict line; returns the exit code:
/// 0 for ok:/advised:/warn:, 1 for anything else, 2 for an unknown event.
pub fn run_hook(root: &Path, event: &str, git_args: &[String]) -> i32 {
    let Some(embedded) = template(event) else {
        eprintln!(
            "usage: tillandsias-plan discipline hook <{}> [git hook args...]",
            CLIENT_EVENTS.join("|")
        );
        return 2;
    };
    let ov = override_path(root, event);
    let (source, name) = match std::fs::read_to_string(&ov) {
        Ok(s) => (s, ov.display().to_string()),
        Err(_) => (embedded.to_string(), format!("embedded:{event}")),
    };
    let _ = std::env::set_current_dir(root);
    // A git hook's subject is the repository git runs it in. The Lua
    // environment finds its repo through locate_repo_root, which prefers
    // TILLANDSIAS_REPO_ROOT and then PROJECT_ROOT, so an inherited value naming
    // another checkout made a scratch project's push read THAT checkout's
    // discipline (measured on the land83 relay: the litmus runner exports
    // PROJECT_ROOT, and 4 of 18 install-hooks arms read level 2).
    // SAFETY: single-threaded at this point, as below.
    unsafe { std::env::set_var("TILLANDSIAS_REPO_ROOT", root) };
    if std::env::var_os("TILLANDSIAS_PLAN_BIN").is_none()
        && let Ok(exe) = std::env::current_exe()
    {
        // SAFETY: single-threaded at this point; the variable is read by the
        // Lua environment built below.
        unsafe { std::env::set_var("TILLANDSIAS_PLAN_BIN", exe) };
    }
    let plan = std::env::var("TILLANDSIAS_PLAN_BIN").unwrap_or_else(|_| "tillandsias-plan".into());
    let verdict = (|| -> Result<Option<String>, String> {
        let lua = crate::lua_predicate::build_environment(
            crate::lua_predicate::PredicateClass::Observing,
        )
        .map_err(|e| e.to_string())?;
        let arg = lua.create_table().map_err(|e| e.to_string())?;
        let set = |i: i64, v: &str| arg.set(i, v).map_err(|e| e.to_string());
        set(0, event)?;
        set(1, &plan)?;
        set(
            2,
            &std::env::var("TILLANDSIAS_HOST_KIND").unwrap_or_default(),
        )?;
        set(3, &std::env::var("OS").unwrap_or_default())?;
        for (i, a) in git_args.iter().enumerate() {
            set(4 + i as i64, a)?;
        }
        lua.globals().set("arg", arg).map_err(|e| e.to_string())?;
        let values: mlua::MultiValue = lua
            .load(crate::script_run::shebang_as_comment(&source).as_ref())
            .set_name(format!("={name}"))
            .eval()
            .map_err(|e| e.to_string())?;
        Ok(values.into_iter().next().and_then(|v| match v {
            mlua::Value::String(s) => s.to_str().ok().map(|s| s.to_string()),
            _ => None,
        }))
    })();
    let line = match verdict {
        Ok(Some(v)) => v,
        Ok(None) => format!("blocked:hook:{event}:no-verdict"),
        Err(e) => {
            eprintln!("  {name}: {e}");
            format!("blocked:hook:{event}:lua-error")
        }
    };
    // An ok: verdict is silent: these hooks run on every commit and push in
    // someone else's project, and a line each time is noise, not information.
    // TILLANDSIAS_HOOK_VERDICTS=1 prints it (fixtures, debugging). Advisories
    // and refusals always print; they carry the affordance.
    let is_ok = line.starts_with("ok:");
    if !is_ok || std::env::var("TILLANDSIAS_HOOK_VERDICTS").as_deref() == Ok("1") {
        println!("{line}");
    }
    if is_ok || line.starts_with("advised:") || line.starts_with("warn:") {
        0
    } else {
        1
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A repo whose only core.hooksPath comes from a scratch GLOBAL config,
    /// as in the forge image (~/.gitconfig). Returns (tempdir, repo, global
    /// hooks dir, env for git).
    fn repo_under_global_hooks_path() -> (tempfile::TempDir, PathBuf, PathBuf, PathBuf) {
        let t = tempfile::tempdir().unwrap();
        let repo = t.path().join("project");
        let global_hooks = t.path().join("global-hooks");
        std::fs::create_dir_all(&global_hooks).unwrap();
        let cfg = t.path().join("gitconfig");
        std::fs::write(
            &cfg,
            // 2433-4xa2: a backslash in a git config value starts an escape, so a
            // Windows path made the file unparseable and `git init` failed.
            // Forward slashes are valid on every platform git runs on.
            format!(
                "[core]\n\thooksPath = {}\n",
                global_hooks.display().to_string().replace('\\', "/")
            ),
        )
        .unwrap();
        let st = Command::new("git")
            .args(["init", "-q"])
            .arg(&repo)
            .env("GIT_CONFIG_GLOBAL", &cfg)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .status()
            .unwrap();
        assert!(st.success(), "git init under the scratch global config");
        // 2433-4xa2: the written value round-trips through git, so a path git
        // cannot parse (a raw Windows backslash path) fails HERE, by name.
        let got = Command::new("git")
            .args(["config", "--global", "--get", "core.hooksPath"])
            .env("GIT_CONFIG_GLOBAL", &cfg)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .output()
            .unwrap();
        assert_eq!(
            String::from_utf8_lossy(&got.stdout).trim(),
            global_hooks.display().to_string().replace('\\', "/"),
            "core.hooksPath round-trips through git config"
        );
        (t, repo, global_hooks, cfg)
    }

    #[test]
    fn a_global_hooks_path_gets_a_local_one_beside_it_and_the_global_dir_stays_empty() {
        let (_t, repo, global_hooks, cfg) = repo_under_global_hooks_path();
        let cfg_s = cfg.to_string_lossy().to_string();
        let env = [
            ("GIT_CONFIG_GLOBAL", cfg_s.as_str()),
            ("GIT_CONFIG_NOSYSTEM", "1"),
        ];
        let done = install_env(&repo, 0, &env).expect("install under a global hooksPath");
        let local = git_env(
            &repo,
            &["config", "--show-scope", "--get", "core.hooksPath"],
            &env,
        )
        .unwrap();
        let (scope, value) = local.split_once('\t').unwrap();
        assert_eq!(scope, "local", "the repo now carries its own hooksPath");
        assert_eq!(PathBuf::from(value), done.dir);
        // Canonicalize BOTH sides (2433-4xa2): on Windows canonicalize answers a
        // verbatim \\?\C:\... path, which never prefixes git's C:/... spelling.
        assert!(
            done.dir.ends_with("hooks")
                && done
                    .dir
                    .canonicalize()
                    .unwrap()
                    .starts_with(repo.canonicalize().unwrap())
        );
        assert!(done.dir.join("pre-push").is_file());
        let note = done
            .hooks_path_set
            .as_deref()
            .expect("it says that it set it");
        // The note names the global hooksPath as git reports it: the spelling
        // the fixture wrote, forward slashes (2433-4xa2).
        assert!(
            note.contains(value)
                && note.contains(&global_hooks.to_string_lossy().replace('\\', "/"))
        );
        // NEGATIVE CONTROL (1442-wyf9): nothing lands in the global dir.
        assert_eq!(std::fs::read_dir(&global_hooks).unwrap().count(), 0);
    }

    #[test]
    fn a_local_hooks_path_is_honoured_and_not_announced() {
        let (_t, repo, global_hooks, cfg) = repo_under_global_hooks_path();
        let cfg_s = cfg.to_string_lossy().to_string();
        let env = [
            ("GIT_CONFIG_GLOBAL", cfg_s.as_str()),
            ("GIT_CONFIG_NOSYSTEM", "1"),
        ];
        let mine = repo.join("my-hooks");
        let mine_s = mine.to_string_lossy().to_string();
        git_env(&repo, &["config", "core.hooksPath", &mine_s], &env).unwrap();
        let done = install_env(&repo, 0, &env).unwrap();
        assert_eq!(done.dir, mine);
        assert!(done.hooks_path_set.is_none());
        assert_eq!(std::fs::read_dir(&global_hooks).unwrap().count(), 0);
    }
}
