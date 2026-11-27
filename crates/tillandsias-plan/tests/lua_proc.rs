// @trace order:1384-aixy, order:1534-puyz, order:1538-pwdr, spec:ci-release
//
// proc.run{argv=...} — the synchronous first slice of 1384-aixy (design
// plan/issues/scripting-runtime-lua-no-pipes-design-2026-09-26.md section 4.1).
// One test per arm of the row's verifiable_closure that this slice covers:
// arms 1, 2, 3, 5, 6 and 7. Arm 4 (proc.spawn with line callbacks) belongs to
// the next slice. Each arm names what it FAILED on before this slice: there
// was no `proc` global at all, only the synchronous `sh.run`, whose deadline
// killed the child alone. The managed_script module adds the landed streaming
// lifetime controls and 1538-pwdr composition conformance.
//
// These tests run real processes. They need bash (Linux, macOS, and Git for
// Windows all ship it) and SKIP BY NAME where it is absent.

use std::path::PathBuf;
use std::time::{Duration, Instant};
use tillandsias_plan::lua_predicate::{PredicateClass, build_environment};

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .unwrap()
}

fn bash_available() -> bool {
    std::process::Command::new("bash")
        .arg("--version")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
}

/// Evaluate `chunk` in the OBSERVING class and return what it returns.
fn observing<T: mlua::FromLuaMulti>(chunk: &str) -> mlua::Result<T> {
    let lua = build_environment(PredicateClass::Observing).expect("observing environment");
    lua.load(chunk).eval::<T>()
}

fn lua_path(p: &std::path::Path) -> String {
    p.display().to_string().replace('\\', "/")
}

// @trace order:1534-puyz
// Linux-only slice evidence. Native Mac/Windows measurement remains open.
#[cfg(target_os = "linux")]
mod managed_script {
    use super::*;
    struct ScriptFixture {
        dir: tempfile::TempDir,
    }

    impl ScriptFixture {
        fn new() -> Self {
            let base = if std::path::Path::new("/tmp/opencode").is_dir() {
                PathBuf::from("/tmp/opencode")
            } else {
                std::env::temp_dir()
            };
            let dir = tempfile::Builder::new()
                .prefix("sol-1534-")
                .tempdir_in(base)
                .unwrap();
            std::fs::create_dir(dir.path().join(".git")).unwrap();
            std::fs::create_dir(dir.path().join(".tillandsias")).unwrap();
            Self { dir }
        }
        fn write(&self, name: &str, body: &str) -> String {
            let path = self.dir.path().join(name);
            std::fs::write(&path, body).unwrap();
            lua_path(&path)
        }
        // The runner with this fixture's policy environment and NO arguments
        // beyond `script run <file>`: callers add --timeout, a cwd, or spawn it.
        fn runner(&self, script: &str) -> std::process::Command {
            // Read-only red/green evidence can exercise the identical regression
            // against the pre-fix binary snapshot without rebuilding old source.
            let binary = std::env::var_os("TILLANDSIAS_LUA_PROC_TEST_BIN")
                .unwrap_or_else(|| env!("CARGO_BIN_EXE_tillandsias-plan").into());
            let mut command = std::process::Command::new(binary);
            command
                .args(["script", "run", script])
                .env("TILLANDSIAS_REPO_ROOT", self.dir.path())
                .env_remove("TILLANDSIAS_POLICY_SEED")
                .env_remove("TILLANDSIAS_CONSENT_TOKEN")
                .env_remove("CI")
                .env_remove("TILLANDSIAS_SKILL")
                .env_remove("TILLANDSIAS_DESTRUCTIVE_RESET_OK")
                .env("TILLANDSIAS_POLICY_REGIME", "interactive")
                .env("TILLANDSIAS_CONSENT_DIR", self.dir.path().join("consent"))
                .current_dir(self.dir.path());
            command
        }
        fn run(&self, body: &str, timeout: &str) -> std::process::Output {
            let script = self.write("probe.lua", body);
            self.runner(&script)
                .args(["--timeout", timeout])
                .output()
                .unwrap()
        }
    }

    // ORDER 1551-geib. Every child program these tests supervise is a mode of
    // ONE Rust helper, tests/support/fixture_child.rs. They used to be Python
    // sources written into the fixture directory and run with python3, which
    // the project bans; each call site names the mode that replaced its
    // program, and the helper's header says why the guard never saw them.
    fn fixture_child() -> String {
        lua_path(std::path::Path::new(env!(
            "CARGO_BIN_EXE_tillandsias-plan-fixture-child"
        )))
    }

    // ORDER 1551-nyzb. The runner is started OUTSIDE the repository root, which
    // is the only regime where "authorised against the root, executed in the
    // inherited cwd" is visible: with cwd == root the two are one directory
    // and every earlier door test passed.
    #[test]
    fn the_legacy_shell_door_runs_where_it_was_authorised_from_the_base_environment() {
        let f = ScriptFixture::new();
        let elsewhere = tempfile::Builder::new()
            .prefix("sol-1551-cwd-")
            .tempdir()
            .unwrap();
        // Only the INHERITED cwd holds a victim. The door now judges and runs in
        // the root, where there is none, so `rm` must fail there and touch
        // nothing here. Before the fix it was judged against the root (allowed)
        // and then ran here: exit 0, directory gone.
        std::fs::create_dir(elsewhere.path().join("victim")).unwrap();
        let script = f.write(
            "probe.lua",
            r#"
            local a = proc.run{argv={'pwd'}}
            local b = sh.run{'pwd'}
            assert(a.ok and b.ok and a.stdout == b.stdout, 'sh.run ran in '..b.stdout..' but proc.run in '..a.stdout)
            local r = sh.run{'rm','-r','victim'}
            assert(r.status == 'exited' and r.code ~= 0, 'rm acted outside the directory it was judged in')
            assert(sh.run{'printenv','AUDIT_PROBE_SECRET'}.stdout == '', 'the caller environment reached the child')
            local z = sh.run{'true', timeout_ms=0}
            assert(z.status == 'exited' and z.ok, 'timeout_ms=0 must mean no deadline, got '..tostring(z.status))
            assert(expert.shell == sh.run)
            verdict.ok('door')
        "#,
        );
        let out = f
            .runner(&script)
            .args(["--timeout", "20s"])
            .env("AUDIT_PROBE_SECRET", "hunter2")
            .current_dir(elsewhere.path())
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(
            elsewhere.path().join("victim").is_dir(),
            "the door acted in the inherited cwd"
        );
    }

    // ORDER 1593-1ny6. CARGO_TARGET_DIR is on the allowlist, so a nested runner
    // finds the caller's build artifacts (a linked worktree on a shared target
    // has no ./target of its own); a variable NOT on it still never reaches the
    // child. Both through the proc.run door, the one fixtures use.
    #[test]
    fn cargo_target_dir_reaches_the_child_and_an_unlisted_variable_does_not() {
        let f = ScriptFixture::new();
        let script = f.write(
            "probe.lua",
            r#"
            local a = proc.run{argv={'printenv','CARGO_TARGET_DIR'}}
            assert(a.status == 'exited' and a.code == 0, 'CARGO_TARGET_DIR did not reach the child: '..tostring(a.status)..' '..tostring(a.code))
            assert(a.stdout:gsub('[\r\n]+$', '') == 'target-dir-1593', 'CARGO_TARGET_DIR arrived as ['..a.stdout..']')
            local b = proc.run{argv={'printenv','UNLISTED_1593_PROBE'}}
            assert(b.stdout == '', 'an unlisted variable reached the child: ['..b.stdout..']')
            verdict.ok('allowlist')
        "#,
        );
        let out = f
            .runner(&script)
            .args(["--timeout", "20s"])
            .env("CARGO_TARGET_DIR", "target-dir-1593")
            .env("UNLISTED_1593_PROBE", "must-not-leak")
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
    }

    // ORDER 2031-h5ru (p1). The TILLANDSIAS_* passthrough carried two secrets
    // to every child: the coordinator's Access client secret and the CA key
    // passphrase. A name whose last segment is SECRET, PASS or PASSWORD no
    // longer passes, through proc.run or through the `run` verb. NEGATIVE
    // CONTROL: a non-secret TILLANDSIAS_* marker still does. Only exit codes
    // are read and no assertion message carries captured output, so a value
    // can never reach a log, red or green.
    const H5RU_PLANTED: &str = "planted-h5ru-6f1c9e";
    const H5RU_SECRETS: [&str; 2] = ["TILLANDSIAS_COORD_CLIENT_SECRET", "TILLANDSIAS_KEY_PASS"];
    const H5RU_MARKER: &str = "TILLANDSIAS_H5RU_MARKER";

    fn h5ru_planted(mut c: std::process::Command) -> std::process::Command {
        for name in H5RU_SECRETS {
            c.env(name, H5RU_PLANTED);
        }
        c.env(H5RU_MARKER, "1");
        c
    }

    #[test]
    fn project_secrets_do_not_reach_a_lua_door_child_and_other_project_names_do() {
        let f = ScriptFixture::new();
        let script = f.write(
            "probe.lua",
            r#"
            for _, name in ipairs({'TILLANDSIAS_COORD_CLIENT_SECRET', 'TILLANDSIAS_KEY_PASS'}) do
                local r = proc.run{argv={'printenv', name}}
                assert(r.status == 'exited' and r.code ~= 0, name .. ' reached the child')
            end
            local m = proc.run{argv={'printenv', 'TILLANDSIAS_H5RU_MARKER'}}
            assert(m.status == 'exited' and m.code == 0, 'control: a non-secret TILLANDSIAS_ name did not reach the child')
            verdict.ok('h5ru')
        "#,
        );
        let mut c = f.runner(&script);
        c.args(["--timeout", "20s"]);
        let out = h5ru_planted(c).output().unwrap();
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            !stdout.contains(H5RU_PLANTED) && !stderr.contains(H5RU_PLANTED),
            "the planted secret value appeared in the runner's output"
        );
        // The Lua assertion messages name the variable, never the value.
        assert!(out.status.success(), "{stdout}{stderr}");
    }

    #[test]
    fn project_secrets_do_not_reach_a_run_verb_child_and_other_project_names_do() {
        let f = ScriptFixture::new();
        let probe = |name: &str| {
            // Same binary and policy environment as `runner`, other verb.
            let binary = std::env::var_os("TILLANDSIAS_LUA_PROC_TEST_BIN")
                .unwrap_or_else(|| env!("CARGO_BIN_EXE_tillandsias-plan").into());
            let mut c = std::process::Command::new(binary);
            c.args(["run", "--", "printenv", name])
                .env("TILLANDSIAS_REPO_ROOT", f.dir.path())
                .env_remove("TILLANDSIAS_POLICY_SEED")
                .env_remove("TILLANDSIAS_CONSENT_TOKEN")
                .env_remove("CI")
                .env("TILLANDSIAS_POLICY_REGIME", "interactive")
                .env("TILLANDSIAS_CONSENT_DIR", f.dir.path().join("consent"))
                .current_dir(f.dir.path());
            let out = h5ru_planted(c).output().unwrap();
            assert!(
                !String::from_utf8_lossy(&out.stderr).contains(H5RU_PLANTED),
                "the planted secret value appeared on stderr for {name}"
            );
            (
                out.status.code(),
                String::from_utf8_lossy(&out.stdout).contains(H5RU_PLANTED),
            )
        };
        for name in H5RU_SECRETS {
            let (code, leaked) = probe(name);
            assert!(
                !leaked && code != Some(0),
                "{name} reached the run verb's child (exit {code:?})"
            );
        }
        let (code, _) = probe(H5RU_MARKER);
        assert_eq!(
            code,
            Some(0),
            "control: a non-secret TILLANDSIAS_ name did not reach the run verb's child"
        );
    }

    // ORDER 1551-pemw, 1551-8gkg. What the instruction hook cannot follow, and
    // what no restriction survives, is not in the environment at all.
    #[test]
    fn script_code_has_no_coroutines_and_cannot_load_bytecode() {
        let f = ScriptFixture::new();
        let out = f.run(
            r#"
            -- `yield` has to stay (the async doors are built from it); nothing
            -- that CREATES a coroutine may.
            for name in pairs(coroutine) do
                assert(name == 'yield', 'coroutine.'..name..' is reachable')
            end
            coroutine.yield('a bare yield is resumed at once by the driver')
            assert(string.dump == nil, 'string.dump is reachable')
            local chunk, why = load('\27Lua')
            assert(chunk == nil and tostring(why):find('binary'), tostring(why))
            assert(load('return 41 + 1')() == 42)
            -- the mode argument cannot widen it, and an explicit env is honoured
            assert(load('return x', 'chunk', 'b', {x = 7})() == 7)
            -- an ABSENT env stays absent: the chunk still sees the globals
            assert(load('return type(verdict)')() == 'table')
            verdict.ok('stdlib')
        "#,
            "10s",
        );
        assert!(
            out.status.success(),
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        let out = f.run(
            "-- @class cacheable\nassert(coroutine == nil and load == nil and string.dump == nil); verdict.ok('pure')",
            "10s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    // ORDER 1551-n45s. The door shape: no --timeout, and a TERM from outside.
    #[test]
    fn a_terminated_runner_takes_its_script_owned_child_with_it() {
        let f = ScriptFixture::new();
        let pidfile = f.dir.path().join("child.pid");
        let child = fixture_child();
        let script = f.write(
            "probe.lua",
            &format!(
                r#"local p = proc.spawn{{argv={{"{child}","pid-sleep","child.pid"}}, timeout_ms=0}}; p:wait(); verdict.ok("unreachable")"#
            ),
        );
        let mut runner = f
            .runner(&script)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let end = Instant::now() + Duration::from_secs(10);
        let pid: libc::pid_t = loop {
            if let Some(pid) = std::fs::read_to_string(&pidfile)
                .ok()
                .and_then(|s| s.trim().parse().ok())
            {
                break pid;
            }
            assert!(Instant::now() < end, "the script-owned child never started");
            std::thread::sleep(Duration::from_millis(10));
        };
        // PREMISE, before any verdict is read: the child is alive, and it is
        // NOT in the runner's process group (so a group signal cannot reach it).
        assert_eq!(unsafe { libc::kill(pid, 0) }, 0, "premise: child alive");
        assert_ne!(
            unsafe { libc::getpgid(pid) },
            unsafe { libc::getpgid(runner.id() as libc::pid_t) },
            "premise: the child must be in its own group"
        );
        assert_eq!(
            unsafe { libc::kill(runner.id() as libc::pid_t, libc::SIGTERM) },
            0
        );
        let end = Instant::now() + Duration::from_secs(10);
        let status = loop {
            if let Some(status) = runner.try_wait().unwrap() {
                break status;
            }
            assert!(Instant::now() < end, "the runner ignored SIGTERM");
            std::thread::sleep(Duration::from_millis(10));
        };
        assert_eq!(status.code(), Some(128 + libc::SIGTERM), "{status:?}");
        let end = Instant::now() + Duration::from_secs(5);
        while unsafe { libc::kill(pid, 0) } == 0 {
            assert!(
                Instant::now() < end,
                "script-owned child {pid} survived its runner"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    // ORDER 2020-ffzn. Closing the scope on TERM kills the child, which wakes
    // the script's p:wait(); the script then finished and the runner exited
    // with the SCRIPT's code (Some(1), measured under load) before the signal
    // thread's exit(143). The seam holds the signal thread after cleanup, so
    // the main thread always wins the race the load only sometimes gave it.
    #[test]
    fn a_terminated_runner_exits_with_the_signal_even_when_its_script_finishes_first() {
        let f = ScriptFixture::new();
        let pidfile = f.dir.path().join("child.pid");
        let child = fixture_child();
        let script = f.write(
            "probe.lua",
            &format!(
                r#"local p = proc.spawn{{argv={{"{child}","pid-sleep","child.pid"}}, timeout_ms=0}}; pcall(function() p:wait() end); verdict.ok("script-finished")"#
            ),
        );
        let mut runner = f
            .runner(&script)
            .env("TILLANDSIAS_SCRIPT_SIGNAL_EXIT_DELAY_MS", "1500")
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let end = Instant::now() + Duration::from_secs(10);
        let pid: libc::pid_t = loop {
            if let Some(pid) = std::fs::read_to_string(&pidfile)
                .ok()
                .and_then(|s| s.trim().parse().ok())
            {
                break pid;
            }
            assert!(Instant::now() < end, "the script-owned child never started");
            std::thread::sleep(Duration::from_millis(10));
        };
        assert_eq!(unsafe { libc::kill(pid, 0) }, 0, "premise: child alive");
        assert_eq!(
            unsafe { libc::kill(runner.id() as libc::pid_t, libc::SIGTERM) },
            0
        );
        let end = Instant::now() + Duration::from_secs(15);
        let status = loop {
            if let Some(status) = runner.try_wait().unwrap() {
                break status;
            }
            assert!(Instant::now() < end, "the runner ignored SIGTERM");
            std::thread::sleep(Duration::from_millis(10));
        };
        assert_eq!(status.code(), Some(128 + libc::SIGTERM), "{status:?}");
        let end = Instant::now() + Duration::from_secs(5);
        while unsafe { libc::kill(pid, 0) } == 0 {
            assert!(
                Instant::now() < end,
                "script-owned child {pid} survived its runner"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn live_spawn_delivers_10000_ordered_lines_per_fd_before_wait_and_preserves_cr() {
        let f = ScriptFixture::new();
        let child = fixture_child();
        let out = f.run(
            &format!(
                r#"
        local p = proc.spawn{{argv={{"{child}", "lines"}}, capture_bytes=17}}
        local n, e, last = 0, 0, false
        p:on_line("stdout", function(line)
            if n == 10000 then assert(line == "last"); last=true
            else assert(line == tostring(n).."\r"); n=n+1 end
        end)
        p:on_line("stderr", function(line) assert(line == "E"..tostring(e).."\r"); e=e+1 end)
        local c = p:wait()
        assert(n == 10000 and e == 10000 and last)
        assert(c.status == "exited" and c.code == 0 and c.truncated and not c.ok)
        assert(#c.stdout == 17 and #c.stderr == 17 and c.dropped > 0)
        verdict.ok("ordered", n, e)
    "#
            ),
            "10s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert_eq!(
            String::from_utf8_lossy(&out.stdout),
            "ok:ordered:10000:10000\n"
        );
    }

    #[test]
    fn live_callback_acknowledgement_and_two_producers_prove_scope_wide_dispatch() {
        let f = ScriptFixture::new();
        let child = fixture_child();
        let out = f.run(
            &format!(
                r#"
        local a = proc.spawn{{argv={{"{child}", "live", "1"}}}}
        local b = proc.spawn{{argv={{"{child}", "live", "2"}}}}
        local ready, done = 0, 0
        local function line(s)
            local n = s:match("^READY([12])$")
            if n then
                assert(fs.exists("started-1") and fs.exists("started-2"))
                fs.write("ack-"..n, "ack"); ready=ready+1
            else assert(s:match("^DONE[12]$")); done=done+1 end
        end
        a:on_line("stdout", line); b:on_line("stdout", line)
        assert(a:wait().ok); assert(b:wait().ok)
        assert(ready == 2 and done == 2)
        verdict.ok("live-overlap")
    "#
            ),
            "6s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert_eq!(String::from_utf8_lossy(&out.stdout), "ok:live-overlap\n");
    }

    // The `owned` mode of the fixture child acknowledges BOTH processes before
    // the outer timer fires; its long-deadline control proves the delayed
    // markers would appear without cleanup.

    // SIGKILL plus direct-child wait is not a waitpid of the grandchild. A
    // /proc read may catch its final R -> Z transition, or the Linux X (dead)
    // state. Preserve its start identity and a short bound, not a single-read
    // scheduling assertion (1538-pwdr's measured landing/stress refutation).
    fn task_observation_is_absent(error: &std::io::Error) -> bool {
        // Linux procfs may return ESRCH if the task exits after the file was
        // opened but before its contents are read. This is task absence, not
        // an observation-permission failure. Every other error stays fatal.
        error.kind() == std::io::ErrorKind::NotFound || error.raw_os_error() == Some(libc::ESRCH)
    }

    #[test]
    fn cleanup_observer_absence_distinguishes_procfs_exit_from_observation_errors() {
        assert!(task_observation_is_absent(
            &std::io::Error::from_raw_os_error(libc::ENOENT)
        ));
        assert!(task_observation_is_absent(
            &std::io::Error::from_raw_os_error(libc::ESRCH)
        ));
        assert!(!task_observation_is_absent(
            &std::io::Error::from_raw_os_error(libc::EACCES)
        ));
        assert!(!task_observation_is_absent(
            &std::io::Error::from_raw_os_error(libc::EIO)
        ));
    }

    fn acknowledged_task_stopped(ack: &serde_json::Value) -> bool {
        let pid = ack["pid"].as_u64().unwrap();
        match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            Ok(stat) => {
                let (_, details) = stat.rsplit_once(") ").expect("process stat format");
                let fields: Vec<_> = details.split_whitespace().collect();
                fields[19] != ack["start"].as_str().unwrap() || matches!(fields[0], "Z" | "X")
            }
            Err(e) if task_observation_is_absent(&e) => true,
            Err(e) => panic!("cannot observe acknowledged task {pid}: {e}"),
        }
    }

    fn acknowledged_task_stopped_by(ack: &serde_json::Value, deadline: Instant) -> bool {
        loop {
            if acknowledged_task_stopped(ack) {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    fn assert_acknowledged_tasks_stopped(f: &ScriptFixture) {
        let deadline = Instant::now() + Duration::from_millis(100);
        for name in ["child", "grandchild"] {
            let ack: serde_json::Value = serde_json::from_str(
                &std::fs::read_to_string(f.dir.path().join(format!("{name}-ack")))
                    .expect("producer must acknowledge before cancellation"),
            )
            .unwrap();
            assert!(
                acknowledged_task_stopped_by(&ack, deadline),
                "{name} still running after 100ms: {ack}"
            );
        }
        std::thread::sleep(Duration::from_millis(1200));
        for name in ["child-marker", "grandchild-marker"] {
            assert!(!f.dir.path().join(name).exists(), "delayed {name}");
        }
    }

    #[test]
    fn cleanup_observer_rejects_acknowledged_live_group_before_accepting_its_stop() {
        use std::os::unix::process::CommandExt;
        // The direct child remains unreaped until Drop, so this group identity
        // cannot be reused before this fixture's own kill-and-wait cleanup.
        struct OwnedGroup(std::process::Child);
        impl Drop for OwnedGroup {
            fn drop(&mut self) {
                unsafe { libc::killpg(self.0.id() as libc::pid_t, libc::SIGKILL) };
                self.0.wait().expect("reap observer control child");
            }
        }
        let f = ScriptFixture::new();
        let group = OwnedGroup(
            std::process::Command::new(env!("CARGO_BIN_EXE_tillandsias-plan-fixture-child"))
                .arg("observer")
                .current_dir(f.dir.path())
                .stdout(std::process::Stdio::null())
                .process_group(0)
                .spawn()
                .expect("start known-live observer control"),
        );
        let ready = Instant::now() + Duration::from_secs(3);
        let acks = loop {
            let acks: Option<Vec<(&str, serde_json::Value)>> = ["child", "grandchild"]
                .into_iter()
                .map(|name| {
                    std::fs::read_to_string(f.dir.path().join(format!("{name}-ack")))
                        .ok()
                        .and_then(|contents| serde_json::from_str(&contents).ok())
                        .map(|ack| (name, ack))
                })
                .collect();
            if let Some(acks) = acks {
                break acks;
            }
            assert!(
                Instant::now() < ready,
                "observer control did not acknowledge"
            );
            std::thread::sleep(Duration::from_millis(1));
        };
        for (name, ack) in &acks {
            assert!(!acknowledged_task_stopped(ack), "known-live {name} hidden");
            assert!(
                !acknowledged_task_stopped_by(ack, Instant::now() + Duration::from_millis(100)),
                "known-live {name} hidden by bounded observation"
            );
        }
        drop(group);
        let deadline = Instant::now() + Duration::from_millis(100);
        for (name, ack) in &acks {
            assert!(
                acknowledged_task_stopped_by(ack, deadline),
                "{name} survived control cleanup"
            );
        }
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn outer_deadline_cancels_acknowledged_legacy_and_streaming_groups_with_positive_control() {
        for door in ["proc.run", "sh.run", "expert.shell", "proc.spawn"] {
            let f = ScriptFixture::new();
            let child = fixture_child();
            let call = if door == "sh.run" || door == "expert.shell" {
                format!(r#"{door}{{"{child}", "owned", timeout_ms=4000}}"#)
            } else {
                format!(r#"{door}{{argv={{"{child}", "owned"}},timeout_ms=4000}}"#)
            };
            let script = if door == "proc.spawn" {
                format!("local p={call}; p:wait(); verdict.ok('survived')")
            } else {
                format!("{call}; verdict.ok('survived')")
            };
            let t0 = Instant::now();
            let out = f.run(&script, "700ms");
            assert_eq!(
                out.status.code(),
                Some(124),
                "door={door}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            assert!(t0.elapsed() < Duration::from_secs(2), "door={door}");
            assert_acknowledged_tasks_stopped(&f);
        }
        let f = ScriptFixture::new();
        let child = fixture_child();
        let out = f.run(&format!(r#"assert(proc.run{{argv={{"{child}","owned"}},timeout_ms=4000}}.ok); verdict.ok("control")"#), "3500ms");
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(f.dir.path().join("child-marker").exists());
        assert!(f.dir.path().join("grandchild-marker").exists());
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn script_lifetime_cancels_cpu_loop_error_verdict_and_dropped_handles() {
        for ending in [
            "while true do end",
            "error('script-broke')",
            "verdict.ok('early')",
            "p=nil; collectgarbage(); verdict.ok('dropped')",
            "pcall(verdict.ok,'caught'); while true do end",
        ] {
            let f = ScriptFixture::new();
            let child = fixture_child();
            let script = format!(
                r#"
            local p=proc.spawn{{argv={{"{child}","owned"}}}}
            p:on_line("stdout", function(s) assert(s=="READY"); error("ack-stop") end)
            -- An acknowledged start without consuming the callback: legacy run
            -- blocks only Lua, while independent supervisors keep moving.
            proc.run{{argv={{"{child}","wait-for","child-ack"}}}}
            {ending}
        "#
            );
            let out = f.run(&script, "700ms");
            if ending == "while true do end" {
                assert_eq!(out.status.code(), Some(124));
            } else if ending.contains("error(") {
                assert_eq!(out.status.code(), Some(1));
            } else {
                assert!(
                    out.status.success(),
                    "{}",
                    String::from_utf8_lossy(&out.stderr)
                );
            }
            assert_acknowledged_tasks_stopped(&f);
        }
    }

    #[test]
    fn caught_advisory_prevents_new_proc_run_and_spawn() {
        for door in ["proc.run", "proc.spawn"] {
            let f = ScriptFixture::new();
            let out = f.run(
                &format!(
                    r#"
                pcall(verdict.advisory, "scope-probe (advisory)")
                local p={door}{{argv={{"touch","escaped"}}}}
                if p.wait then p:wait() end
                verdict.ok("wrong")
            "#
                ),
                "2s",
            );
            assert_eq!(out.status.code(), Some(0));
            assert_eq!(out.stdout, b"scope-probe (advisory)\n");
            assert!(
                !f.dir.path().join("escaped").exists(),
                "{door} escaped advisory closure"
            );
        }
    }

    #[test]
    fn caught_advisory_cpu_loop_preserves_bytes_and_cleans_acknowledged_groups_promptly() {
        let f = ScriptFixture::new();
        let child = fixture_child();
        let t0 = Instant::now();
        let out = f.run(
            &format!(
                r#"
            local p=proc.spawn{{argv={{"{child}","owned"}}}}
            proc.run{{argv={{"{child}","wait-for","child-ack"}}}}
            pcall(verdict.advisory,"scope-probe (advisory)")
            while true do end
        "#
            ),
            "20s",
        );
        let elapsed = t0.elapsed();
        assert_acknowledged_tasks_stopped(&f);
        assert_eq!(out.status.code(), Some(0));
        assert_eq!(out.stdout, b"scope-probe (advisory)\n");
        // 1568-wclk: outer deadline 20 s, bound 10 s (was 2 s / 1 s, a 1 s margin
        // a loaded gate can eat); waiting for the deadline still fails it.
        assert!(
            elapsed < Duration::from_secs(10),
            "advisory waited for outer deadline: {elapsed:?}"
        );
    }

    #[test]
    fn caught_callback_advisory_cancels_acknowledged_groups_and_preserves_bytes() {
        let f = ScriptFixture::new();
        let child = fixture_child();
        let t0 = Instant::now();
        let out = f.run(
            &format!(
                r#"
            local p=proc.spawn{{argv={{"{child}","owned"}}}}
            p:on_line("stdout",function(s)
                assert(s=="READY")
                pcall(verdict.advisory,"callback scope-probe (advisory)")
                while true do end
            end)
            pcall(function() p:wait() end)
            proc.run{{argv={{"touch","escaped"}}}}
            verdict.ok("wrong")
        "#
            ),
            "20s",
        );
        let elapsed = t0.elapsed();
        assert_acknowledged_tasks_stopped(&f);
        assert_eq!(out.status.code(), Some(0));
        assert_eq!(out.stdout, b"callback scope-probe (advisory)\n");
        assert!(!f.dir.path().join("escaped").exists());
        // 1568-wclk: outer deadline 20 s, bound 10 s (was 2 s / 1 s, a 1 s margin
        // a loaded gate can eat); waiting for the deadline still fails it.
        assert!(
            elapsed < Duration::from_secs(10),
            "callback advisory waited for deadline: {elapsed:?}"
        );
    }

    #[test]
    fn invalid_advisory_does_not_close_scope_or_publish_terminal_verdict() {
        let f = ScriptFixture::new();
        let out = f.run(r#"
            for _,line in ipairs({'not advisory','injected\nline (advisory)','injected\rline (advisory)'}) do
                assert(not pcall(verdict.advisory,line))
            end
            assert(proc.run{argv={'touch','valid-run'}}.ok)
            assert(proc.spawn{argv={'touch','valid-spawn'}}:wait().ok)
            verdict.ok('validation-before-close')
        "#, "2s");
        assert_eq!(out.status.code(), Some(0));
        assert_eq!(out.stdout, b"ok:validation-before-close\n");
        assert!(f.dir.path().join("valid-run").exists());
        assert!(f.dir.path().join("valid-spawn").exists());
    }

    #[test]
    fn caught_callback_error_and_reentrant_wait_latch_scope_closure() {
        for action in [
            "error('callback-broke')",
            "p:wait()",
            "verdict.ok('callback-verdict')",
        ] {
            let f = ScriptFixture::new();
            let child = fixture_child();
            let out = f.run(
                &format!(
                    r#"
            local p=proc.spawn{{argv={{"{child}","ready-sleep"}}}}
            p:on_line("stdout", function(s) {action} end)
            pcall(function() p:wait() end)
            -- Closure must survive catching the callback's raised error.
            proc.spawn{{argv={{"{child}","write-file","escaped","bad"}}}}
            verdict.ok("wrong")
        "#
                ),
                "2s",
            );
            assert!(!f.dir.path().join("escaped").exists());
            if action.contains("verdict") {
                assert!(out.status.success());
                assert_eq!(
                    String::from_utf8_lossy(&out.stdout),
                    "ok:callback-verdict\n"
                );
            } else {
                assert_eq!(out.status.code(), Some(1));
            }
        }
    }

    #[test]
    fn spawn_validation_missing_program_kill_and_line_limit_are_explicit() {
        let f = ScriptFixture::new();
        let out = f.run(
            r#"
        assert(not pcall(function() proc.spawn{argv={"true"}, group=false} end))
        assert(not pcall(function() proc.spawn{argv={"true"}, timeout=1} end))
        assert(proc.spawn{argv={"/definitely-no-such-program-1534"}}.status=="spawn_failed")
        local p=proc.spawn{argv={"sleep","30"}}
        assert(not pcall(function() p:on_line("merged",function() end) end))
        assert(not pcall(function() p:on_line("stdout",42) end))
        local c=p:kill(); assert(not c.ok and c.status=="signaled")
        verdict.ok("validation")
    "#,
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        let child = fixture_child();
        let out = f.run(
            &format!(
                r#"
            local p=proc.spawn{{argv={{'{child}','busy'}}}}
            -- Fill the delivery queue while Lua is synchronously elsewhere.
            proc.run{{argv={{'sleep','0.1'}}}}
            local n=0; p:on_line('stdout',function(s) assert(s=='x'); n=n+1 end)
            local c=p:kill(); assert(not c.ok and n>0)
            verdict.ok('kill-backpressure')
        "#
            ),
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        let child = fixture_child();
        let out = f.run(
            &format!(
                r#"local p=proc.spawn{{argv={{"{child}","huge"}}}}; p:wait(); verdict.ok('wrong')"#
            ),
            "3s",
        );
        assert_eq!(out.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&out.stderr).contains("proc-line-too-long"));
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn callbacks_cancel_owned_groups_even_when_caught_or_cpu_bound() {
        for action in [
            "error('callback-broke')",
            "p:wait()",
            "p:kill()",
            "proc.run{argv={'true'}}",
            "proc.spawn{argv={'true'}}",
            "verdict.ok('callback-verdict')",
            "pcall(verdict.ok,'callback-verdict'); while true do end",
            "while true do end",
        ] {
            let f = ScriptFixture::new();
            let child = fixture_child();
            let out = f.run(
                &format!(
                    r#"
            local p=proc.spawn{{argv={{"{child}","owned"}}}}
            p:on_line("stdout",function(s) assert(s=='READY'); {action} end)
            pcall(function() p:wait() end)
            while true do end
        "#
                ),
                "700ms",
            );
            if action == "while true do end" {
                assert_eq!(out.status.code(), Some(124));
            } else if action.contains("verdict") {
                assert!(out.status.success());
            } else {
                assert_eq!(
                    out.status.code(),
                    Some(1),
                    "{action}: {}",
                    String::from_utf8_lossy(&out.stderr)
                );
            }
            assert_acknowledged_tasks_stopped(&f);
        }
    }

    #[test]
    fn streaming_keeps_default_8mib_prefix_and_byte_exact_empty_binary_lines() {
        let f = ScriptFixture::new();
        let child = fixture_child();
        let out = f.run(
            &format!(
                r#"
        local p=proc.spawn{{argv={{"{child}","bytes"}}}}
        local expected={{"", "\r", "A"..string.char(0,255).."\r", "last"}}
        local i=0
        p:on_line('stdout',function(s) i=i+1; assert(s==expected[i]) end)
        assert(p:wait().ok and i==4)
        verdict.ok('bytes')
    "#
            ),
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        let child = fixture_child();
        let out = f.run(
            &format!(
                r#"
        local p=proc.spawn{{argv={{"{child}","cap"}}}}
        local n=0
        p:on_line('stdout',function(s) assert(#s==1023); n=n+1 end)
        local c=p:wait()
        assert(n==9216 and #c.stdout==8*1024*1024 and c.dropped==1024*1024)
        assert(c.stdout:sub(1,1024)==string.rep('X',1023)..'\n')
        assert(c.truncated and not c.ok and c.code==0)
        verdict.ok('bounded-prefix')
    "#
            ),
            "10s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn scoped_spawn_preserves_fixed_environment_stdin_and_cacheable_process_absence() {
        let f = ScriptFixture::new();
        let child = fixture_child();
        let out = f.run(
            &format!(
                r#"
        local bytes='stdin'..string.char(0,255)..'\r\n'
        local p=proc.spawn{{argv={{'{child}','env-stdin'}},env={{EXPLICIT='yes'}},stdin=bytes}}
        local c=p:wait(); assert(c.ok and c.stdout==bytes)
        assert(p:wait().run_id==c.run_id)
        verdict.ok('env-stdin')
    "#
            ),
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        let root = lua_path(f.dir.path());
        let out=f.run(&format!(r#"
            for _,door in ipairs({{proc.run,proc.spawn}}) do
                local reads=0
                local spec=setmetatable({{argv={{'{child}','cwd'}}}},{{__index=function(_,key)
                    if key=='cwd' then reads=reads+1; if reads==1 then return '{root}' else return '{root}/.git' end end
                end}})
                local p=door(spec)
                local c=p.wait and p:wait() or p
                assert(reads==1 and c.ok and c.stdout=='{root}\n', 'cwd snapshot drift')
            end
            verdict.ok('cwd-snapshot')
        "#), "3s");
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        let out=f.run("-- @class cacheable\nassert(proc==nil and sh==nil and expert.shell==nil); verdict.ok('pure')", "3s");
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn finished_stream_releases_callback_captures_after_dropped_handle() {
        let f = ScriptFixture::new();
        let out = f.run(
            r#"
            local weak=setmetatable({}, {__mode='v'})
            do
                local marker={}; weak[1]=marker
                local p=proc.spawn{argv={'printf','line\n'}}
                p:on_line('stdout',function(s) assert(marker and s=='line') end)
                assert(p:wait().ok)
                assert(not pcall(function() p:on_line('stdout',function() end) end))
                p=nil
            end
            collectgarbage('collect'); collectgarbage('collect')
            assert(weak[1]==nil, 'host retained a finished callback')
            verdict.ok('callback-released')
        "#,
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    #[cfg(unix)]
    fn spawn_policy_seed_consent_and_programmer_validation_share_hardened_gate() {
        use std::os::unix::fs::PermissionsExt;
        use tillandsias_plan::command_policy as cp;
        let f = ScriptFixture::new();
        // Harmless marker executable named rm; NEVER the system rm.
        let program = f.write("rm", "#!/bin/sh\nprintf ran >> marker\n");
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
        let argv = vec![
            program,
            "-rf".into(),
            lua_path(&f.dir.path().with_extension("outside-unused")),
        ];
        let args = argv
            .iter()
            .map(|s| format!("{s:?}"))
            .collect::<Vec<_>>()
            .join(",");
        let chunk = format!(
            r#"assert(proc.spawn{{argv={{{args}}}}}.status=='policy_consent_required'); verdict.ok('consent-required')"#
        );
        assert!(f.run(&chunk, "3s").status.success());
        assert!(!f.dir.path().join("marker").exists());
        let ctx = cp::ConsentCtx {
            dir: f.dir.path().join("consent"),
            host: cp::this_host(),
            now: chrono::Utc::now(),
            evidence: cp::HostKind::BareMetal,
            skill: None,
            reset_ok: None,
        };
        let (token, _) = cp::consent_grant(&ctx, "workspace-destroy", &argv, 1800).unwrap();
        let original = std::fs::read(&token).unwrap();
        for invalid in [
            "group=false",
            "timeout_ms='typo'",
            "capture_bytes=0",
            "env={X=42}",
            "cwd='relative'",
            "unknown=true",
            "env={X='a'..string.char(0)}",
        ] {
            let chunk = format!(
                r#"assert(not pcall(function() proc.spawn{{argv={{{args}}},{invalid}}} end)); verdict.ok('invalid')"#
            );
            let out = f.run(&chunk, "3s");
            assert!(
                out.status.success(),
                "{invalid}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            assert_eq!(
                std::fs::read(&token).unwrap(),
                original,
                "{invalid} consumed consent"
            );
            assert!(!f.dir.path().join("marker").exists());
        }
        let seed_path = f.dir.path().join(cp::SEED_RELATIVE_PATH);
        for bad in [
            "version: [",
            "version: 1\ndefault: allow\nrules:\n  - id: deny-rm\n    program: rm\n    decision: deny\n",
        ] {
            std::fs::write(&seed_path, bad).unwrap();
            let out=f.run(&format!(r#"assert(proc.spawn{{argv={{{args}}}}}.status=='policy_denied'); verdict.ok('denied')"#), "3s");
            assert!(
                out.status.success(),
                "seed={bad}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            assert_eq!(std::fs::read(&token).unwrap(), original);
            assert!(!f.dir.path().join("marker").exists());
        }
        // A default applies to UNMATCHED commands, not a classified floor rule.
        // Preserve that existing distinction rather than flipping policy semantics.
        let harmless = f.write("harmless", "#!/bin/sh\nprintf bad >> denied-marker\n");
        std::fs::set_permissions(&harmless, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(&seed_path, "version: 1\ndefault: deny\nrules: []\n").unwrap();
        let out=f.run(&format!(r#"assert(proc.spawn{{argv={{{harmless:?}}}}}.status=='policy_denied'); verdict.ok('default-denied')"#), "3s");
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(!f.dir.path().join("denied-marker").exists());
        assert_eq!(std::fs::read(&token).unwrap(), original);
        std::fs::remove_file(seed_path).unwrap();
        let out=f.run(&format!(r#"local p=proc.spawn{{argv={{{args}}}}}; assert(p:wait().ok); verdict.ok('approved')"#), "3s");
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(!token.exists());
        assert_eq!(
            std::fs::read_to_string(f.dir.path().join("marker")).unwrap(),
            "ran"
        );
        assert!(f.run(&chunk, "3s").status.success());
        assert_eq!(
            std::fs::read_to_string(f.dir.path().join("marker")).unwrap(),
            "ran"
        );
        assert_eq!(
            std::fs::read_to_string(f.dir.path().join("consent/consumed.jsonl"))
                .unwrap()
                .lines()
                .count(),
            1
        );
    }

    // 1538-pwdr: these are CLI-level composition contracts.  They deliberately
    // use acknowledged producers instead of sleeps to make scheduler progress
    // (rather than a fortunate process race) observable.
    #[test]
    fn composition_select_is_completion_ordered_non_consuming_and_pumps_every_producer() {
        let f = ScriptFixture::new();
        let producer = f.write(
            "select-producer.sh",
            r#"#!/bin/sh
 id=$1
 printf 'READY%s\n' "$id"
 while [ ! -f "ack-$id" ]; do sleep .01; done
 if [ "$id" = a ]; then
   while [ ! -f release-a ]; do sleep .01; done
 fi
 if [ "$id" = b ]; then
   while [ ! -f ack-x ]; do sleep .01; done
 fi
 printf '%s' "$id"
"#,
        );
        let out = f.run(
            &format!(
                r#"
            local a=proc.spawn{{argv={{'sh','{producer}','a'}}}}
            local b=proc.spawn{{argv={{'sh','{producer}','b'}}}}
            local other=proc.spawn{{argv={{'sh','{producer}','x'}}}}
            local exits={{a=false,b=false}}
            a:on_exit(function() exits.a=true end)
            b:on_exit(function() exits.b=true end)
            for _,p in ipairs({{a,b,other}}) do p:on_line('stdout',function(s)
                local id=s:match('^READY(.)$'); if id then fs.write('ack-'..id,'yes') end
            end) end
            local first=proc.select{{a,b}}
            assert(exits.b and not exits.a, 'select returned before the selected exit callback')
            assert(first==b and first:wait().stdout=='READYb\nb')
            assert(fs.exists('ack-x'), 'select did not pump non-member producer')
            fs.write('release-a','yes')
            assert(proc.select{{a,b}}==b, 'select must be non-consuming')
            local both=proc.all{{a,b}}
            assert(both[1].stdout=='READYa\na' and both[2].stdout=='READYb\nb')
            assert(other:wait().stdout=='READYx\nx', 'non-member producer was not pumped')
            verdict.ok('select-order')
        "#
            ),
            "4s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert_eq!(out.stdout, b"ok:select-order\n");
    }

    #[test]
    fn composition_select_timeout_is_nil_timed_out_and_does_not_cancel_child() {
        let f = ScriptFixture::new();
        let producer = f.write("slow-select.sh", "#!/bin/sh\nprintf 'READY\\n'\nwhile [ ! -f release-after-expiry ]; do sleep .01; done\nprintf done\n");
        let gate = f.write(
            "ack-gate.sh",
            "#!/bin/sh\nwhile [ ! -f ack ]; do sleep .01; done\nprintf gate\n",
        );
        let out = f.run(
            &format!(
                r#"
            local p=proc.spawn{{argv={{'sh','{producer}'}}}}
            p:on_line('stdout',function(s) if s=='READY' then fs.write('ack','yes') end end)
            local gate=proc.spawn{{argv={{'sh','{gate}'}}}}
            assert(gate:wait().stdout=='gate', 'gate wait must pump p READY callback')
            assert(fs.exists('ack'))
            local chosen,why=proc.select{{p,timeout_ms=10}}
            assert(chosen==nil and why=='timed_out')
            fs.write('release-after-expiry','yes')
            local c=p:wait(); assert(c.ok and c.stdout=='READY\ndone')
            assert(proc.select{{p}}==p, 'an omitted timeout uses the default and observes completion')
            verdict.ok('select-expiry')
        "#
            ),
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn composition_all_is_argument_ordered_and_empty_is_vacuous() {
        let f = ScriptFixture::new();
        let slow = f.write("slow-all.sh", "#!/bin/sh\nsleep .08\nprintf slow\n");
        let out = f.run(
            &format!(
                r#"
            local slow=proc.spawn{{argv={{'sh','{slow}'}}}}
            local fast=proc.spawn{{argv={{'printf','fast'}}}}
            local r=proc.all{{slow,fast}}
            assert(#r==2 and r[1].stdout=='slow' and r[2].stdout=='fast')
            assert(#proc.all{{}}==0)
            verdict.ok('all-order')
        "#
            ),
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn composition_all_pumps_nonmember_and_observes_member_exit_callbacks_before_return() {
        let f = ScriptFixture::new();
        let producer = f.write(
            "all-producer.sh",
            r#"#!/bin/sh
id=$1
printf 'READY%s\n' "$id"
while [ ! -f "all-ack-$id" ]; do sleep .01; done
if [ "$id" = a ]; then while [ ! -f all-release-a ]; do sleep .01; done; fi
printf '%s' "$id"
"#,
        );
        let out = f.run(
            &format!(
                r#"
            local a=proc.spawn{{argv={{'sh','{producer}','a'}}}}
            local b=proc.spawn{{argv={{'sh','{producer}','b'}}}}
            local x=proc.spawn{{argv={{'sh','{producer}','x'}}}}
            local exits={{a=false,b=false}}
            for _,p in ipairs({{a,b,x}}) do p:on_line('stdout',function(s)
              local id=s:match('^READY(.)$'); if id then
                fs.write('all-ack-'..id,'yes')
                if id=='x' then fs.write('all-release-a','yes') end
              end
            end) end
            a:on_exit(function() exits.a=true end); b:on_exit(function() exits.b=true end)
            local r=proc.all{{a,b}}
            assert(r[1].stdout=='READYa\na' and r[2].stdout=='READYb\nb')
            assert(exits.a and exits.b, 'all returned before member exit callbacks')
            assert(x:wait().stdout=='READYx\nx')
            verdict.ok('all-scope-wide')
        "#
            ),
            "4s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn composition_select_zero_has_no_own_deadline_and_outer_deadline_stops_owned_child() {
        let f = ScriptFixture::new();
        let child = fixture_child();
        let out = f.run(
            &format!(
                r#"
            local p=proc.spawn{{argv={{'{child}','owned'}}}}
            p:on_line('stdout',function(s) assert(s=='READY'); fs.write('zero-ack','yes') end)
            proc.select{{p,timeout_ms=0}}
            verdict.ok('wrong')
        "#
            ),
            "700ms",
        );
        assert_eq!(
            out.status.code(),
            Some(124),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(f.dir.path().join("zero-ack").exists());
        assert_acknowledged_tasks_stopped(&f);
    }

    #[test]
    fn composition_rejects_empty_select_and_invalid_handle_lists_before_waiting() {
        let f = ScriptFixture::new();
        let out = f.run(
            r#"
            local p=proc.spawn{argv={'printf','p'}}
            local q=proc.spawn{argv={'printf','q'}}
            assert(type(proc.select)=='function' and type(proc.all)=='function')
            assert(not pcall(function() proc.select{} end))
            assert(not pcall(function() proc.select{p,p} end))
            assert(not pcall(function() proc.all{[1]=p,[3]=q} end))
            assert(not pcall(function() proc.all{p,{}} end))
            assert(not pcall(function() proc.all{p,unexpected=q} end))
            local wait=p.wait
            assert(not pcall(function() wait({}) end), 'copied method accepts forged receiver')
            assert(p:wait().ok)
            assert(#proc.all{q}==1, 'a valid one-handle list remains valid')
            verdict.ok('list-validation')
        "#,
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn composition_chain_passes_binary_stdin_in_memory_and_retains_first_failure() {
        let f = ScriptFixture::new();
        let emit = f.write("emit.sh", "#!/bin/sh\nprintf 'A\\000\\377\\r\\n'\n");
        let fail = f.write("fail-seven.sh", "#!/bin/sh\ncat\nexit 7\n");
        let out = f.run(
            &format!(
                r#"
            local c=proc.chain{{
              {{argv={{'sh','{emit}'}}}},
              {{argv={{'cat'}}}},
              {{argv={{'sh','{fail}'}}}},
              {{argv={{'cat'}}}},
            }}
            assert(#c.stages==4 and not c.ok and c.first_failure==3)
            assert(c.stages[1].ok and c.stages[2].stdout=='A'..string.char(0,255)..'\r\n')
            assert(c.stages[3].status=='exited' and c.stages[3].code==7)
            assert(c.stages[4].stdout=='A'..string.char(0,255)..'\r\n')
            verdict.ok('chain-bytes')
        "#
            ),
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn composition_chain_capture_does_not_inherit_the_unused_stream_line_limit() {
        let f = ScriptFixture::new();
        let out = f.run(
            r#"
            local bytes=string.rep(string.char(0,255),512*1024+1)
            local direct=proc.run{argv={'cat'},stdin=bytes}
            assert(direct.ok and direct.stdout==bytes)
            local long=proc.chain{{argv={'cat'},stdin=bytes},{argv={'cat'}}}
            assert(long.ok and long.stages[1].stdout==bytes and long.stages[2].stdout==bytes,
              'byte-only chain incorrectly applied a line-callback bound')
            local cap=8*1024*1024
            local clipped=proc.chain{{argv={'cat'},stdin=string.rep('x',cap+17)},{argv={'cat'}}}
            assert(not clipped.ok and clipped.first_failure==1 and #clipped.stages==2)
            assert(clipped.stages[1].status=='exited' and clipped.stages[1].code==0
              and clipped.stages[1].truncated and clipped.stages[1].dropped==17)
            assert(clipped.stages[1].stdout==string.rep('x',cap))
            assert(clipped.stages[2].ok and not clipped.stages[2].truncated
              and clipped.stages[2].stdout==clipped.stages[1].stdout)
            verdict.ok('chain-capture-bound')
        "#,
            "10s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert_eq!(out.stdout, b"ok:chain-capture-bound\n");
    }

    #[test]
    fn composition_chain_exit_callback_terminal_verdict_preserves_bytes_and_reaps_owned_groups() {
        for (ending, expected, code) in [
            (
                "pcall(verdict.advisory,'composition scope (advisory)')",
                "composition scope (advisory)\n",
                0,
            ),
            (
                "pcall(verdict.emit,'refused:composition:terminal',1)",
                "refused:composition:terminal\n",
                1,
            ),
        ] {
            let f = ScriptFixture::new();
            let child = fixture_child();
            let gate = f.write(
                "chain-terminal-gate.sh",
                "#!/bin/sh\nwhile [ ! -f child-ack ]; do sleep .01; done\n",
            );
            let started = Instant::now();
            let out = f.run(
                &format!(
                    r#"
                assert(type(proc.chain)=='function')
                local p=proc.spawn{{argv={{'{child}','owned'}}}}
                local gate=proc.spawn{{argv={{'sh','{gate}'}}}}
                gate:on_exit(function()
                  fs.write('terminal-callback-entered','yes')
                  {ending}
                  while true do end
                end)
                pcall(function() proc.chain{{
                  {{argv={{'sleep','30'}}}},
                  {{argv={{'touch','later-stage'}}}},
                }} end)
                proc.spawn{{argv={{'touch','escaped'}}}}
                verdict.ok('wrong')
            "#
                ),
                "3s",
            );
            assert_eq!(out.status.code(), Some(code));
            assert_eq!(out.stdout, expected.as_bytes());
            assert!(f.dir.path().join("terminal-callback-entered").exists());
            assert!(!f.dir.path().join("later-stage").exists());
            assert!(!f.dir.path().join("escaped").exists());
            assert!(
                started.elapsed() < Duration::from_secs(2),
                "terminal verdict waited for the outer deadline"
            );
            assert_acknowledged_tasks_stopped(&f);
        }
    }

    #[test]
    fn composition_chain_validates_all_stages_before_earlier_execution() {
        let f = ScriptFixture::new();
        let marker = f.write("marker.sh", "#!/bin/sh\nprintf ran > earlier-ran\n");
        let out = f.run(
            &format!(
                r#"
            assert(type(proc.chain)=='function')
            assert(not pcall(function() proc.chain{{
              {{argv={{'sh','{marker}'}}}},
              {{argv={{'cat'}},stdin='illegal-later-stdin'}},
            }} end))
            assert(not fs.exists('earlier-ran'), 'invalid later stage started an earlier stage')
            assert(not pcall(function() proc.chain{{}} end))
            verdict.ok('chain-prevalidate')
        "#
            ),
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn composition_chain_retains_spawn_timeout_and_clipped_failures_before_success() {
        let f = ScriptFixture::new();
        let out = f.run(
            r#"
            local c=proc.chain{
              {argv={'tillandsias-composition-missing-program'}},
              {argv={'sleep','1'},timeout_ms=20},
              {argv={'head','-c','100','/dev/zero'},capture_bytes=10},
              {argv={'printf','last'}},
            }
            assert(#c.stages==4 and not c.ok and c.first_failure==1)
            assert(c.stages[1].status=='spawn_failed')
            assert(c.stages[2].status=='timed_out')
            assert(c.stages[3].status=='exited' and c.stages[3].code==0
              and c.stages[3].truncated and not c.stages[3].ok
              and #c.stages[3].stdout==10 and c.stages[3].dropped==90)
            assert(c.stages[4].ok and c.stages[4].stdout=='last')
            verdict.ok('chain-retained-failures')
        "#,
            "4s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn composition_chain_retains_policy_and_signal_failures_before_later_success() {
        let f = ScriptFixture::new();
        let signal = f.write("signal.sh", "#!/bin/sh\nkill -TERM $$\n");
        let out = f.run(
            &format!(
                r#"
            local policy=proc.chain{{
              {{argv={{'bash','-c','printf forbidden > shell-policy-marker'}}}},
              {{argv={{'printf','after-policy'}}}},
            }}
            assert(not policy.ok and policy.first_failure==1 and policy.stages[1].status=='policy_denied')
            assert(policy.stages[2].ok and policy.stages[2].stdout=='after-policy')
            local signal=proc.chain{{
              {{argv={{'sh','{signal}'}}}},
              {{argv={{'printf','after-signal'}}}},
            }}
            assert(not signal.ok and signal.first_failure==1 and signal.stages[1].status=='signaled')
            assert(signal.stages[2].ok and signal.stages[2].stdout=='after-signal')
            verdict.ok('chain-policy-signal')
        "#
            ),
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(!f.dir.path().join("shell-policy-marker").exists());
    }

    #[test]
    #[cfg(unix)]
    fn composition_chain_validates_before_consent_and_consumes_one_token_per_execution() {
        use std::os::unix::fs::PermissionsExt;
        use tillandsias_plan::command_policy as cp;

        let f = ScriptFixture::new();
        // This is an inert workspace-local executable merely named rm; it is
        // never the host rm and only records a successful authorized launch.
        let program = f.write("rm", "#!/bin/sh\nprintf ran >> marker\n");
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o700)).unwrap();
        let argv = vec![
            program,
            "-rf".into(),
            lua_path(&f.dir.path().with_extension("outside-unused")),
        ];
        let args = argv
            .iter()
            .map(|s| format!("{s:?}"))
            .collect::<Vec<_>>()
            .join(",");
        let ctx = cp::ConsentCtx {
            dir: f.dir.path().join("consent"),
            host: cp::this_host(),
            now: chrono::Utc::now(),
            evidence: cp::HostKind::BareMetal,
            skill: None,
            reset_ok: None,
        };
        let (token, _) = cp::consent_grant(&ctx, "workspace-destroy", &argv, 1800).unwrap();
        let original = std::fs::read(&token).unwrap();
        let invalid = f.run(
            &format!(
                r#"
            assert(type(proc.chain)=='function')
            assert(not pcall(function() proc.chain{{
              {{argv={{{args}}}}},
              {{argv={{'printf','later'}},timeout='invalid'}},
            }} end))
            verdict.ok('chain-invalid-before-consent')
        "#
            ),
            "3s",
        );
        assert!(
            invalid.status.success(),
            "{}",
            String::from_utf8_lossy(&invalid.stderr)
        );
        assert_eq!(std::fs::read(&token).unwrap(), original);
        assert!(!f.dir.path().join("marker").exists());

        let valid = f.run(
            &format!(
                r#"
            local c=proc.chain{{
              {{argv={{{args}}}}},
              {{argv={{{args}}}}},
            }}
            assert(#c.stages==2 and not c.ok and c.first_failure==2)
            assert(c.stages[1].status=='exited' and c.stages[1].code==0 and c.stages[1].ok)
            assert(c.stages[2].status=='policy_consent_required'
              and c.stages[2].code==nil and c.stages[2].run_id==nil)
            verdict.ok('chain-consent-once')
        "#
            ),
            "3s",
        );
        assert!(
            valid.status.success(),
            "{}",
            String::from_utf8_lossy(&valid.stderr)
        );
        assert!(!token.exists());
        assert_eq!(
            std::fs::read_to_string(f.dir.path().join("marker")).unwrap(),
            "ran"
        );
        assert_eq!(
            std::fs::read_to_string(f.dir.path().join("consent/consumed.jsonl"))
                .unwrap()
                .lines()
                .count(),
            1
        );
    }

    #[test]
    fn composition_chain_snapshots_all_stage_fields_before_callback_mutation() {
        let f = ScriptFixture::new();
        let old_dir = f.dir.path().join("old-cwd");
        let new_dir = f.dir.path().join("new-cwd");
        std::fs::create_dir(&old_dir).unwrap();
        std::fs::create_dir(&new_dir).unwrap();
        let first = f.write(
            "chain-first.sh",
            "#!/bin/sh\nprintf started > first-started\nprintf 'first-started\\n'\nwhile [ ! -f release-first ]; do sleep .01; done\ncat\n",
        );
        let mutator = f.write(
            "chain-mutator.sh",
            "#!/bin/sh\nwhile [ ! -f first-started ]; do sleep .01; done\nprintf 'MUTATE\\n'\n",
        );
        let second = f.write(
            "chain-second.sh",
            "#!/bin/sh\nprintf '%s|%s|%s\\n' \"$1\" \"$EXTRA\" \"$PWD\"\ncat\n",
        );
        let old_dir = lua_path(&old_dir);
        let new_dir = lua_path(&new_dir);
        let out = f.run(
            &format!(
                r#"
            local x=proc.spawn{{argv={{'sh','{mutator}'}}}}
            local first={{argv={{'sh','{first}'}},stdin='old-stdin'}}
            local second={{argv={{'sh','{second}','old-argv'}},env={{EXTRA='old-env'}},cwd='{old_dir}'}}
            x:on_line('stdout',function(s)
              assert(s=='MUTATE')
              first.stdin='new-stdin'
              second.argv={{'sh','{second}','new-argv'}}
              second.env={{EXTRA='new-env'}}
              second.cwd='{new_dir}'
              second.stdin='new-illegal-after-validation'
              fs.write('release-first','yes')
            end)
            local c=proc.chain{{first,second}}
            assert(x:wait().ok and #c.stages==2 and c.ok)
            assert(c.stages[1].stdout=='first-started\nold-stdin')
            assert(c.stages[2].stdout=='old-argv|old-env|{old_dir}\nfirst-started\nold-stdin')
            verdict.ok('chain-snapshot')
        "#
            ),
            "4s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn composition_chain_validation_getter_reentrant_door_closes_scope_before_launch() {
        let f = ScriptFixture::new();
        let first = f.write(
            "getter-first.sh",
            "#!/bin/sh\nprintf first > first-launch\n",
        );
        let nested = f.write(
            "getter-nested.sh",
            "#!/bin/sh\nprintf nested > nested-launch\n",
        );
        let escape = f.write(
            "getter-escape.sh",
            "#!/bin/sh\nprintf escape > escape-launch\n",
        );
        let out = f.run(
            &format!(
                r#"
            assert(type(proc.chain)=='function')
            local second=setmetatable({{argv={{'printf','second'}}}},{{__index=function(_,key)
              if key=='cwd' then
                fs.write('getter-entered','yes')
                local ok,err=pcall(function() proc.run{{argv={{'sh','{nested}'}}}} end)
                assert(not ok and tostring(err):match('proc.*reentrancy') and not tostring(err):match('yield'))
                fs.write('getter-refused','yes')
              end
              return nil
            end}})
            local ok,err=pcall(function() proc.chain{{
              {{argv={{'sh','{first}'}}}}, second
            }} end)
            assert(not ok and fs.exists('getter-entered') and fs.exists('getter-refused'))
            local escaped=pcall(function() proc.spawn{{argv={{'sh','{escape}'}}}} end)
            assert(not escaped, 'caught getter reentrancy reopened the scope')
            error(tostring(err))
        "#
            ),
            "3s",
        );
        assert!(f.dir.path().join("getter-entered").exists());
        assert!(f.dir.path().join("getter-refused").exists());
        for marker in ["first-launch", "nested-launch", "escape-launch"] {
            assert!(!f.dir.path().join(marker).exists(), "{marker} launched");
        }
        assert_eq!(out.status.code(), Some(1));
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            stderr.contains("reentrancy") || stderr.contains("scope"),
            "{stderr}"
        );
        assert!(!stderr.contains("yield"), "{stderr}");
    }

    #[test]
    fn composition_exit_callback_reentrant_select_all_and_chain_close_scope() {
        for (name, attempt) in [
            ("select", "proc.select{p,timeout_ms=1}"),
            ("all", "proc.all{p}"),
            ("chain", "proc.chain{{argv={'sh','NESTED'}}}"),
        ] {
            let f = ScriptFixture::new();
            let producer = f.write(
                "callback-reentrant.sh",
                "#!/bin/sh\nprintf 'READY\\n'\nwhile [ ! -f callback-go ]; do sleep .01; done\n",
            );
            let nested = f.write("nested.sh", "#!/bin/sh\nprintf nested > nested-launch\n");
            let escape = f.write("escape.sh", "#!/bin/sh\nprintf escape > escape-launch\n");
            let attempt = attempt.replace("NESTED", &nested);
            let out = f.run(
                &format!(
                    r#"
                local p=proc.spawn{{argv={{'sh','{producer}'}}}}
                p:on_line('stdout',function(s) assert(s=='READY'); fs.write('callback-go','yes') end)
                p:on_exit(function()
                  fs.write('callback-entry','{name}')
                  local ok,err=pcall(function() {attempt} end)
                  assert(not ok and tostring(err):match('proc%-callback%-reentrancy')
                    and not tostring(err):match('yield'))
                  fs.write('callback-refused','{name}')
                end)
                pcall(function() p:wait() end)
                local escaped=pcall(function() proc.spawn{{argv={{'sh','{escape}'}}}} end)
                assert(not escaped, 'caught callback reentrancy reopened the scope')
                error('callback scope closed after {name}')
            "#
                ),
                "3s",
            );
            assert_eq!(
                std::fs::read_to_string(f.dir.path().join("callback-entry")).unwrap(),
                name
            );
            assert_eq!(
                std::fs::read_to_string(f.dir.path().join("callback-refused")).unwrap(),
                name
            );
            assert!(
                !f.dir.path().join("nested-launch").exists(),
                "{name} nested launch"
            );
            assert!(
                !f.dir.path().join("escape-launch").exists(),
                "{name} escaped launch"
            );
            assert_eq!(
                out.status.code(),
                Some(1),
                "{name}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            let stderr = String::from_utf8_lossy(&out.stderr);
            assert!(
                stderr.contains("scope") || stderr.contains("reentrancy"),
                "{name}: {stderr}"
            );
            assert!(!stderr.contains("yield"), "{name}: {stderr}");
        }
    }

    #[test]
    fn composition_on_exit_follows_lines_precedes_wait_and_result_tables_are_fresh() {
        let f = ScriptFixture::new();
        let producer = f.write(
            "exit-barrier.sh",
            "#!/bin/sh\nprintf 'line\\n'\nprintf 'err\\n' >&2\nwhile [ ! -f exit-ack ]; do sleep .01; done\n",
        );
        let out = f.run(
            &format!(
                r#"
            local p=proc.spawn{{argv={{'sh','{producer}'}}}}
            local order={{}}
            local lines=0
            local exit_count=0
            local exit_wall_ms
            p:on_line('stdout',function(s)
              assert(s=='line'); lines=lines+1; table.insert(order,'stdout'); fs.write('exit-ack','yes')
            end)
            p:on_line('stderr',function(s) assert(s=='err'); lines=lines+1; table.insert(order,'stderr') end)
            p:on_exit(function() error('replaced exit slot ran') end)
            p:on_exit(function(r)
              exit_count=exit_count+1; exit_wall_ms=r.wall_ms
              assert(lines==2, 'exit preceded final line delivery')
              table.insert(order,'exit'); assert(r.stdout=='line\n' and r.stderr=='err\n')
              local keep_status,keep_code,keep_id=r.status,r.code,r.run_id
              r.stdout='corrupt'; r.status='corrupt'; r.code=99; r.run_id='corrupt'
              fs.write('exit-observed',keep_status..':'..tostring(keep_code)..':'..keep_id)
            end)
            local r=p:wait(); table.insert(order,'wait')
            assert(lines==2 and order[#order-1]=='exit' and order[#order]=='wait')
            assert(r.status=='exited' and r.code==0 and r.stdout=='line\n' and r.stderr=='err\n')
            local repeated=p:wait(); local all=proc.all{{p}}
            assert(repeated.run_id==r.run_id and proc.select{{p}}==p and all[1].run_id==r.run_id)
            assert(exit_count==1, 'repeated observations dispatched exit more than once')
            assert(exit_wall_ms==r.wall_ms and repeated.wall_ms==r.wall_ms and all[1].wall_ms==r.wall_ms,
              'terminal duration changed on later observation')
            assert(fs.exists('exit-observed'))
            assert(not pcall(function() p:on_exit(function() end) end))
            verdict.ok('exit-barrier')
        "#
            ),
            "3s",
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn composition_exit_callback_error_closes_scope_even_when_caught() {
        let f = ScriptFixture::new();
        let escape = f.write("escape.sh", "#!/bin/sh\nprintf bad > escaped\n");
        let producer = f.write(
            "exit-error.sh",
            "#!/bin/sh\nprintf 'READY\\n'\nwhile [ ! -f callback-go ]; do sleep .01; done\n",
        );
        let out = f.run(
            &format!(
                r#"
            local p=proc.spawn{{argv={{'sh','{producer}'}}}}
            assert(type(p.on_exit)=='function')
            p:on_line('stdout',function(s) assert(s=='READY'); fs.write('callback-go','yes') end)
            p:on_exit(function() fs.write('exit-callback-ran','yes'); error('exit-callback-broke') end)
            assert(not pcall(function() p:wait() end))
            proc.spawn{{argv={{'sh','{escape}'}}}}
            verdict.ok('wrong')
        "#
            ),
            "3s",
        );
        assert!(f.dir.path().join("exit-callback-ran").exists());
        assert!(!f.dir.path().join("escaped").exists());
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            stderr.contains("exit-callback-broke") || stderr.contains("scope"),
            "{stderr}"
        );
        assert_eq!(
            out.status.code(),
            Some(1),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    // ORDER 1551-af3e. A child whose session-detached descendant keeps its
    // stdout after the leader exits is ONE child's anomaly. It is reported on
    // that child's result — real exit status, the bytes read, truncated=true,
    // ok=false — and it closes nothing else.
    // PRE-FIX (measured by the audit, 2026-10-04): proc.run RAISED
    // `group-pipe-eof-timeout` through `script run`, waiting on an unrelated
    // handle raised the same error, and every later call answered
    // `script-scope-closed`; the legacy `lua` door returned `exited` with an
    // EMPTY capture and truncated=false.
    #[test]
    fn one_childs_pipe_anomaly_does_not_close_the_scope() {
        let f = ScriptFixture::new();
        // `setsid` leaves the leader's process group, so the group reap cannot
        // reach it; it holds the inherited stdout for three seconds. The
        // leader waits 0.3 s first: exiting at once raced the group TERM
        // against setsid() and the descendant often died still in the group.
        let detached = f.write(
            "detached.sh",
            "#!/bin/sh\nprintf 'before\\n'\nsetsid sleep 3 &\nsleep 0.3\nexit 0\n",
        );
        let out = f.run(
            &format!(
                r#"
            local function anomaly(r, door)
                assert(r.status == 'exited' and r.code == 0, door..': status '..tostring(r.status))
                assert(r.stdout == 'before\n', door..': stdout '..string.format('%q', tostring(r.stdout)))
                assert(r.truncated == true and r.ok == false, door..': truncated '..tostring(r.truncated))
            end
            anomaly(proc.run{{argv={{'sh','{detached}'}}}}, 'proc.run')
            local live = proc.spawn{{argv={{'sleep','1'}}}}
            local q = proc.spawn{{argv={{'sh','{detached}'}}}}
            anomaly(q:wait(), 'p:wait')
            local l = live:wait()
            assert(l.ok and l.status == 'exited', 'unrelated handle: '..tostring(l.status))
            assert(proc.run{{argv={{'true'}}}}.ok, 'a later proc.run failed')
            verdict.ok('anomaly-is-per-child')
        "#
            ),
            "20s",
        );
        assert!(
            out.status.success(),
            "script run: {}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        // The legacy `lua` door: the same child through the executor's run.
        let (status, code, stdout, truncated, ok): (String, i64, String, bool, bool) =
            observing(&format!(
                r#"local r = proc.run{{argv = {{'sh', '{detached}'}}}}
                   return r.status, r.code, r.stdout, r.truncated, r.ok"#
            ))
            .unwrap();
        assert_eq!(
            (status.as_str(), code, stdout.as_str(), truncated, ok),
            ("exited", 0, "before\n", true, false),
            "legacy door"
        );
    }

    // ORDER 1551-7hyq. A script worker that ends without a verdict (a panic,
    // forced through the debug-only TILLANDSIAS_TEST_SCRIPT_WORKER_PANIC
    // seam, after the script spawned a child and called verdict.ok) is a
    // crash. It is not a timeout, it is not the verdict the script recorded,
    // and it still takes the script-owned child with it.
    // PRE-FIX: with --timeout the disconnected channel shared the deadline's
    // arm (status=timed_out, rc 124); without --timeout the panic unwound
    // past the scope cleanup and the child outlived the runner.
    #[test]
    fn a_dead_script_worker_is_not_a_timeout() {
        let child = |dir: &std::path::Path| -> Option<u32> {
            std::fs::read_to_string(dir.join("child.pid"))
                .ok()
                .and_then(|s| s.trim().parse().ok())
        };
        let alive = |pid: u32| {
            std::fs::read_to_string(format!("/proc/{pid}/stat"))
                .map(|s| {
                    s.rsplit(')')
                        .next()
                        .is_some_and(|r| !r.trim_start().starts_with('Z'))
                })
                .unwrap_or(false)
        };
        for timeout in [Some("20s"), None] {
            let f = ScriptFixture::new();
            let holder = f.write("holder.sh", "#!/bin/sh\nprintf '%s\\n' $$\nexec sleep 30\n");
            let script = f.write(
                "probe.lua",
                &format!(
                    r#"
                local p = proc.spawn{{argv={{'sh','{holder}'}}}}
                local pid
                p:on_line('stdout', function(s) pid = s end)
                while not pid do proc.select{{p, timeout_ms=50}} end
                fs.write('child.pid', pid)
                verdict.ok('spawned')
            "#
                ),
            );
            let mut runner = f.runner(&script);
            if let Some(t) = timeout {
                runner.args(["--timeout", t]);
            }
            let out = runner
                .env("TILLANDSIAS_TEST_SCRIPT_WORKER_PANIC", "1")
                .output()
                .unwrap();
            let stdout = String::from_utf8_lossy(&out.stdout);
            let stderr = String::from_utf8_lossy(&out.stderr);
            let pid = child(f.dir.path()).expect("premise: the script spawned its child");
            // Reap the child ourselves on failure, so a red run leaves nothing.
            let reaped = !alive(pid);
            if !reaped {
                unsafe {
                    libc::kill(pid as i32, libc::SIGKILL);
                }
            }
            assert!(
                !stdout.contains("timed_out") && out.status.code() != Some(124),
                "{timeout:?}: a dead worker read as a timeout: rc {:?} {stdout}{stderr}",
                out.status.code()
            );
            assert!(
                stdout.contains("refused:script-worker-died:probe") && out.status.code() == Some(1),
                "{timeout:?}: rc {:?} {stdout}{stderr}",
                out.status.code()
            );
            assert!(!stdout.contains("ok:spawned"), "{timeout:?}: {stdout}");
            assert!(reaped, "{timeout:?}: child {pid} outlived the runner");
        }
    }

    // ORDER 1551-af3e. `MAX_ACTIVE_PROCESSES` (64) is a per-call refusal, not
    // a scope failure. PRE-FIX: the 65th proc.spawn raised
    // `script-process-limit` and closed the scope.
    #[test]
    fn the_65th_live_spawn_is_refused_as_a_value_and_the_scope_stays_open() {
        let f = ScriptFixture::new();
        let out = f.run(
            r#"
            local held = {}
            for i = 1, 64 do
                held[i] = proc.spawn{argv={'sleep','30'}}
                assert(held[i].wait, 'spawn '..i..' was refused: '..tostring(held[i].status))
            end
            local r = proc.spawn{argv={'sleep','30'}}
            assert(r.wait == nil, 'the 65th live spawn was accepted')
            assert(r.status == 'spawn_failed' and r.ok == false, 'status '..tostring(r.status))
            assert(r.stderr:find('script-process-limit', 1, true), r.stderr)
            local s = proc.run{argv={'true'}}
            assert(s.status == 'spawn_failed' and s.stderr:find('script-process-limit', 1, true))
            assert(not held[1]:kill().ok)
            assert(proc.run{argv={'true'}}.ok, 'a slot freed by kill was not reusable')
            for i = 2, 64 do held[i]:kill() end
            verdict.ok('limit-is-a-value')
        "#,
            "20s",
        );
        assert!(
            out.status.success(),
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
    }

    // ---------------------------------------------------------------------
    // ORDER 2031-dwwy (R1 of design 2029-39bt, openspec change
    // lua-door-environment-inheritance §4): ONE child-environment builder,
    // the hard block, and per-script declared inherit. Every planted value is
    // a dummy; a credential-shaped one is asserted ABSENT from the runner's
    // output and never placed in an assertion message. RED evidence: run with
    // TILLANDSIAS_LUA_PROC_TEST_BIN pointing at a binary built before the
    // change.
    // ---------------------------------------------------------------------

    const DWWY_PLANTED: &str = "planted-dwwy-4b7e21";
    /// A planted credential-shaped PROJECT name, spelled in two halves (here
    /// and in the Lua bodies) so the namespace-hygiene guard, which reads
    /// source text, does not take the probe for a real variable of the tree.
    const DWWY_PROBE_TOKEN: &str = concat!("TILLANDSIAS_", "PROBE_TOKEN");

    fn dwwy_text(out: &std::process::Output) -> (String, String) {
        (
            String::from_utf8_lossy(&out.stdout).into_owned(),
            String::from_utf8_lossy(&out.stderr).into_owned(),
        )
    }

    /// The script runner on `header` + `body`, with `envs` planted on it and
    /// `unset` removed from it.
    fn dwwy_script(
        f: &ScriptFixture,
        header: &str,
        body: &str,
        envs: &[(&str, &str)],
        unset: &[&str],
    ) -> std::process::Output {
        let script = f.write("probe.lua", &format!("{header}\n{body}\n"));
        let mut c = f.runner(&script);
        c.args(["--timeout", "20s"]);
        for (k, v) in envs {
            c.env(k, v);
        }
        for k in unset {
            c.env_remove(k);
        }
        c.output().unwrap()
    }

    /// The `run` verb with the same binary and policy environment as `runner`.
    fn dwwy_run_verb(
        f: &ScriptFixture,
        args: &[&str],
        envs: &[(&str, &str)],
        unset: &[&str],
    ) -> std::process::Output {
        let binary = std::env::var_os("TILLANDSIAS_LUA_PROC_TEST_BIN")
            .unwrap_or_else(|| env!("CARGO_BIN_EXE_tillandsias-plan").into());
        let mut c = std::process::Command::new(binary);
        c.arg("run")
            .args(args)
            .env("TILLANDSIAS_REPO_ROOT", f.dir.path())
            .env_remove("TILLANDSIAS_POLICY_SEED")
            .env_remove("TILLANDSIAS_CONSENT_TOKEN")
            .env_remove("CI")
            .env("TILLANDSIAS_POLICY_REGIME", "interactive")
            .env("TILLANDSIAS_CONSENT_DIR", f.dir.path().join("consent"))
            .current_dir(f.dir.path());
        for (k, v) in envs {
            c.env(k, v);
        }
        for k in unset {
            c.env_remove(k);
        }
        c.output().unwrap()
    }

    fn assert_ok(out: &std::process::Output, what: &str) {
        let (so, se) = dwwy_text(out);
        assert!(out.status.success(), "{what}: {so}{se}");
    }

    fn assert_refused(out: &std::process::Output, token: &str, what: &str) {
        let (so, se) = dwwy_text(out);
        assert!(
            !out.status.success() && so.lines().any(|l| l == token),
            "{what}: expected the line {token} and a non-zero exit, got {:?}: {so}{se}",
            out.status.code()
        );
        assert!(
            !so.contains("body-ran"),
            "{what}: script code ran before the header was refused"
        );
    }

    // tasks 1.3. RED before: the runner ignored the directive (child: unset).
    #[test]
    fn a_declared_caller_variable_reaches_the_child() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-profile podman\n-- @env-inherit TOOLBOX_PATH",
            r#"
            local a = proc.run{argv={'printenv','CONTAINER_HOST'}}
            assert(a.code == 0 and a.stdout == 'unix:///tmp/p-2031.sock\n', 'CONTAINER_HOST (profile podman) did not reach the child')
            local b = proc.run{argv={'printenv','TOOLBOX_PATH'}}
            assert(b.code == 0 and b.stdout == '/tmp/toolbox-2031\n', 'TOOLBOX_PATH (@env-inherit) did not reach the child')
            local c = sh.run{'printenv','CONTAINER_HOST'}
            assert(c.code == 0, 'CONTAINER_HOST did not reach the sh.run child')
            local p = proc.spawn{argv={'printenv','CONTAINER_HOST'}}
            assert(p:wait().code == 0, 'CONTAINER_HOST did not reach the proc.spawn child')
            verdict.ok('declared')
            "#,
            &[
                ("CONTAINER_HOST", "unix:///tmp/p-2031.sock"),
                ("TOOLBOX_PATH", "/tmp/toolbox-2031"),
            ],
            &[],
        );
        assert_ok(&out, "a declared caller variable");
    }

    // tasks 1.3, the CONTROL: green before and after, through every arm.
    #[test]
    fn an_undeclared_caller_variable_stays_absent() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-profile podman",
            r#"
            for _, n in ipairs({'FAKE_PODMAN_STORE', 'UNRELATED_2029', 'LD_LIBRARY_PATH'}) do
                assert(proc.run{argv={'printenv', n}}.code ~= 0, n .. ' reached the child undeclared')
                assert(sh.run{'printenv', n}.code ~= 0, n .. ' reached the sh.run child undeclared')
            end
            verdict.ok('undeclared')
            "#,
            &[
                ("CONTAINER_HOST", "unix:///tmp/p-2031.sock"),
                ("FAKE_PODMAN_STORE", "/tmp/s-2031"),
                ("UNRELATED_2029", "y"),
                ("LD_LIBRARY_PATH", "/tmp/ld-2031"),
            ],
            &[],
        );
        assert_ok(&out, "an undeclared caller variable");
    }

    // tasks 1.2/1.3. RED before: the header was ignored and the body ran.
    #[test]
    fn a_hard_blocked_name_is_refused_when_declared() {
        let f = ScriptFixture::new();
        let body = "out.line('body-ran'); verdict.ok('x')";
        let out = dwwy_script(&f, "-- @env-inherit LD_PRELOAD", body, &[], &[]);
        assert_refused(
            &out,
            "refused:env-inherit:never:LD_PRELOAD:loader",
            "LD_PRELOAD",
        );
        let out = dwwy_script(
            &f,
            "-- @env-inherit MY_SERVICE_TOKEN",
            body,
            &[("MY_SERVICE_TOKEN", DWWY_PLANTED)],
            &[],
        );
        assert_refused(
            &out,
            "refused:env-inherit:never:MY_SERVICE_TOKEN:credential-shape",
            "MY_SERVICE_TOKEN",
        );
        let (so, se) = dwwy_text(&out);
        assert!(
            !so.contains(DWWY_PLANTED) && !se.contains(DWWY_PLANTED),
            "the declared credential's value appeared in the runner's output"
        );
        // In a profile line as well as an inherit line, and among other names.
        let out = dwwy_script(&f, "-- @env-inherit TOOLBOX_PATH GH_TOKEN", body, &[], &[]);
        assert_refused(
            &out,
            "refused:env-inherit:never:GH_TOKEN:credential-shape",
            "GH_TOKEN",
        );
    }

    // tasks 1.3: class B and fixed names are refused when declared, with the
    // remedy pointing at the per-call literal.
    #[test]
    fn an_inherit_blocked_or_fixed_name_is_refused_when_declared() {
        let f = ScriptFixture::new();
        let body = "out.line('body-ran'); verdict.ok('x')";
        let out = dwwy_script(&f, "-- @env-inherit GIT_CONFIG_GLOBAL", body, &[], &[]);
        assert_refused(
            &out,
            "refused:env-inherit:inherit-blocked:GIT_CONFIG_GLOBAL:redirection",
            "GIT_CONFIG_GLOBAL",
        );
        assert!(
            dwwy_text(&out).1.contains("per call"),
            "the inherit-blocked remedy does not name the per-call literal"
        );
        let out = dwwy_script(&f, "-- @env-inherit TZ", body, &[], &[]);
        assert_refused(&out, "refused:env-inherit:fixed:TZ", "TZ");
    }

    // tasks 1.3. RED before: an unknown directive was ignored.
    #[test]
    fn a_misspelt_env_directive_is_refused_not_ignored() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-inherits CONTAINER_HOST",
            "out.line('body-ran'); verdict.ok('x')",
            &[("CONTAINER_HOST", "unix:///tmp/p-2031.sock")],
            &[],
        );
        assert_refused(
            &out,
            "refused:script-header:unknown-directive:env-inherits",
            "@env-inherits",
        );
    }

    #[test]
    fn a_glob_is_refused() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-inherit CONTAINERS_*",
            "out.line('body-ran'); verdict.ok('x')",
            &[],
            &[],
        );
        assert_refused(
            &out,
            "refused:env-inherit:glob-not-supported:CONTAINERS_*",
            "a glob",
        );
    }

    #[test]
    fn an_unknown_profile_is_refused_by_name() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-profile podmann",
            "out.line('body-ran'); verdict.ok('x')",
            &[],
            &[],
        );
        assert_refused(
            &out,
            "refused:env-inherit:unknown-profile:podmann",
            "podmann",
        );
        let se = dwwy_text(&out).1;
        for known in ["podman", "net-egress", "macos-toolchain"] {
            assert!(
                se.contains(known),
                "the refusal does not list {known}: {se}"
            );
        }
    }

    // A declared base name is accepted as a no-op with one note: line.
    #[test]
    fn a_declared_base_name_is_a_note() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-inherit PATH",
            "assert(proc.run{argv={'printenv','PATH'}}.code == 0); verdict.ok('base')",
            &[],
            &[],
        );
        assert_ok(&out, "a declared base name");
        let se = dwwy_text(&out).1;
        assert_eq!(
            se.lines()
                .filter(|l| *l == "note:env-inherit:base:PATH")
                .count(),
            1,
            "{se}"
        );
    }

    // spec c3d80b67 "A locator suffix is not a credential".
    #[test]
    fn a_locator_suffix_is_not_a_credential() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-inherit VAULT_TOKEN_FILE",
            r#"
            local r = proc.run{argv={'printenv','VAULT_TOKEN_FILE'}}
            assert(r.code == 0 and r.stdout == '/run/secrets/vault-2031\n', 'VAULT_TOKEN_FILE did not reach the child')
            verdict.ok('locator')
            "#,
            &[("VAULT_TOKEN_FILE", "/run/secrets/vault-2031")],
            &[],
        );
        assert_ok(&out, "a locator");
    }

    // spec ae550c5d "Per-call env beats inherit". RED before (no profile).
    #[test]
    fn per_call_env_beats_inherit() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-profile podman",
            r#"
            local r = proc.run{argv={'printenv','CONTAINER_HOST'}, env={CONTAINER_HOST='unix:///b-2031.sock'}}
            assert(r.code == 0 and r.stdout == 'unix:///b-2031.sock\n', 'the per-call literal did not win')
            local s = proc.run{argv={'printenv','CONTAINERS_CONF'}}
            assert(s.code == 0 and s.stdout == '/tmp/c-2031.conf\n', 'the inherited name next to it was lost')
            verdict.ok('per-call')
            "#,
            &[
                ("CONTAINER_HOST", "unix:///a-2031.sock"),
                ("CONTAINERS_CONF", "/tmp/c-2031.conf"),
            ],
            &[],
        );
        assert_ok(&out, "per-call beats inherit");
    }

    // spec ae550c5d "A fixed override beats the caller" — green before and
    // after, now also under a declared profile. The child is a shell FILE.
    #[test]
    fn a_fixed_override_beats_the_caller() {
        if !bash_available() {
            eprintln!("skip:lua_proc:fixed-override:no-bash");
            return;
        }
        let f = ScriptFixture::new();
        let show = f.write("show.sh", "printf '%s|%s' \"$LC_ALL\" \"$TZ\"\n");
        let out = dwwy_script(
            &f,
            "-- @env-profile session",
            &format!(
                r#"
            local r = proc.run{{argv={{'bash','{show}'}}}}
            assert(r.code == 0 and r.stdout == 'C|UTC', 'the caller locale or zone won: ' .. r.stdout)
            verdict.ok('fixed')
            "#
            ),
            &[("LC_ALL", "fr_FR.UTF-8"), ("TZ", "Europe/Berlin")],
            &[],
        );
        assert_ok(&out, "a fixed override");
    }

    // tasks 1.2 / spec c3d80b67 "A per-call literal cannot set a class-A
    // name". RED before: the child spawned with LD_PRELOAD set.
    #[test]
    fn a_per_call_literal_cannot_set_a_loader_variable() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "",
            r#"
            for _, door in ipairs({'run', 'spawn'}) do
                for _, case in ipairs({{'LD_PRELOAD', 'loader'}, {'GH_TOKEN', 'credential-shape'}}) do
                    local ok, e = pcall(proc[door], {argv={'touch','spawned-' .. door}, env={[case[1]]='/tmp/x-2031.so'}})
                    assert(not ok, 'proc.' .. door .. ' accepted a per-call ' .. case[1])
                    e = tostring(e)
                    assert(e:find('refused:env-inherit:never:' .. case[1] .. ':' .. case[2], 1, true), 'proc.' .. door .. ' raised without naming ' .. case[1] .. ' and its class: ' .. e)
                end
            end
            assert(not fs.exists('spawned-run') and not fs.exists('spawned-spawn'), 'a child was spawned')
            verdict.ok('per-call-never')
            "#,
            &[],
            &[],
        );
        assert_ok(&out, "a per-call class-A literal");
        assert!(!f.dir.path().join("spawned-run").exists());
        assert!(!f.dir.path().join("spawned-spawn").exists());
    }

    // spec c3d80b67 "A per-call literal may set a class-B name" (green before).
    #[test]
    fn a_per_call_literal_may_set_an_inherit_blocked_name() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "",
            r#"
            local r = proc.run{argv={'printenv','GIT_CONFIG_GLOBAL'}, env={GIT_CONFIG_GLOBAL='/dev/null'}}
            assert(r.code == 0 and r.stdout == '/dev/null\n', 'a per-call class-B literal did not reach the child')
            verdict.ok('per-call-b')
            "#,
            &[],
            &[],
        );
        assert_ok(&out, "a per-call class-B literal");
    }

    // tasks 1.5. RED before: the declared-inherit name never reached the child.
    #[test]
    fn a_declared_inherit_name_is_passed_not_readable() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-inherit TOOLBOX_PATH",
            r#"
            local ok, e = pcall(env.get, 'TOOLBOX_PATH')
            assert(not ok and tostring(e):find("'TOOLBOX_PATH' is not declared; add it to the header: -- @env TOOLBOX_PATH", 1, true), 'env.get read a passed-only name')
            assert(proc.run{argv={'printenv','TOOLBOX_PATH'}}.code == 0, 'the child did not see TOOLBOX_PATH')
            verdict.ok('passed-not-readable')
            "#,
            &[("TOOLBOX_PATH", "/tmp/toolbox-2031")],
            &[],
        );
        assert_ok(&out, "passed, not readable");
    }

    // tasks 1.5 / operator ruling Q2. RED before: env.get returned the value.
    #[test]
    fn env_get_refuses_a_credential_shaped_name() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env GH_TOKEN LD_PRELOAD",
            r#"
            for _, case in ipairs({{'GH_TOKEN', 'credential-shape'}, {'LD_PRELOAD', 'loader'}}) do
                local ok, e = pcall(env.get, case[1])
                assert(not ok, 'env.get returned a class-A name: ' .. case[1])
                assert(tostring(e):find(case[1], 1, true) and tostring(e):find(case[2], 1, true), 'the refusal does not name ' .. case[1] .. ' and ' .. case[2])
            end
            verdict.ok('env-get-never')
            "#,
            // LD_PRELOAD is NOT planted on the runner: the runner's own loader would
            // read it. env.get refuses the name whether or not it is set.
            &[("GH_TOKEN", DWWY_PLANTED)],
            &[],
        );
        let (so, se) = dwwy_text(&out);
        assert!(
            !so.contains(DWWY_PLANTED) && !se.contains(DWWY_PLANTED),
            "a planted class-A value appeared in the runner's output"
        );
        assert!(out.status.success(), "env.get class A: {so}{se}");
    }

    fn dwwy_records(log: &std::path::Path) -> Vec<serde_json::Value> {
        std::fs::read_to_string(log)
            .unwrap_or_default()
            .lines()
            .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
            .filter(|v| v["kind"] == "script-run")
            .collect()
    }

    fn dwwy_names(v: &serde_json::Value) -> Vec<String> {
        v.as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default()
    }

    // tasks 1.6 / spec 42690226. RED before: the record had no such fields.
    #[test]
    fn the_timing_record_names_inherited_variables_and_holds_no_value() {
        let f = ScriptFixture::new();
        let log = f.dir.path().join("timing.jsonl");
        let log_s = lua_path(&log);
        let out = dwwy_script(
            &f,
            "-- @env-profile podman",
            "verdict.ok('record')",
            &[
                ("CONTAINER_HOST", "unix:///tmp/p-2031.sock"),
                ("TILLANDSIAS_TIMING_LOG", &log_s),
            ],
            &["CONTAINERS_CONF"],
        );
        assert_ok(&out, "the timing record");
        let recs = dwwy_records(&log);
        assert_eq!(recs.len(), 1, "one script-run record");
        let r = &recs[0];
        assert_eq!(dwwy_names(&r["env_profiles"]), vec!["podman".to_string()]);
        assert!(dwwy_names(&r["env_inherited"]).contains(&"CONTAINER_HOST".to_string()));
        assert!(dwwy_names(&r["env_absent"]).contains(&"CONTAINERS_CONF".to_string()));
        // Names only: no base or namespace name, and never the value.
        assert!(!dwwy_names(&r["env_inherited"]).contains(&"PATH".to_string()));
        let body = std::fs::read_to_string(&log).unwrap();
        assert_eq!(
            body.matches("p-2031.sock").count(),
            0,
            "a value reached the record"
        );
    }

    // tasks 1.8, FIRST HALF (the census). The wider class-A filter on the
    // TILLANDSIAS_* layer is WARN-ONLY until the census lands the flip: a
    // credential-shaped project name still reaches the child, and under
    // TILLANDSIAS_ENV_BLOCK_WARN=1 the would-be drop is NAMED in the record.
    // 2031-h5ru's narrow SECRET/PASS/PASSWORD filter stays enforced. RED
    // before: no env_block_would_drop field. (The spec's post-flip name,
    // a_credential_shaped_project_variable_does_not_reach_a_child, belongs to
    // the landing that deletes the warn mode.)
    #[test]
    fn the_warn_census_names_a_credential_shaped_project_variable_without_dropping_it() {
        let f = ScriptFixture::new();
        let log = f.dir.path().join("timing.jsonl");
        let log_s = lua_path(&log);
        let body = r#"
            assert(proc.run{argv={'printenv','TILLANDSIAS_' .. 'PROBE_TOKEN'}}.code == 0, 'census period: the shaped project name was dropped')
            assert(proc.run{argv={'printenv','TILLANDSIAS_PROBE_TOKEN_FILE'}}.code == 0, 'a locator project name was dropped')
            assert(proc.run{argv={'printenv','TILLANDSIAS_COORD_CLIENT_SECRET'}}.code ~= 0, '2031-h5ru: the narrow filter is no longer enforced')
            verdict.ok('census')
        "#;
        let planted = [
            (DWWY_PROBE_TOKEN, DWWY_PLANTED),
            ("TILLANDSIAS_PROBE_TOKEN_FILE", "/tmp/t-2031"),
            ("TILLANDSIAS_COORD_CLIENT_SECRET", DWWY_PLANTED),
            ("TILLANDSIAS_TIMING_LOG", log_s.as_str()),
        ];
        // Warn off (the default): the same pass-through, nothing named.
        let out = dwwy_script(&f, "", body, &planted, &["TILLANDSIAS_ENV_BLOCK_WARN"]);
        assert_ok(&out, "warn off");
        let mut with_warn = planted.to_vec();
        with_warn.push(("TILLANDSIAS_ENV_BLOCK_WARN", "1"));
        let out = dwwy_script(&f, "", body, &with_warn, &[]);
        assert_ok(&out, "warn on");
        let (so, se) = dwwy_text(&out);
        assert!(!so.contains(DWWY_PLANTED) && !se.contains(DWWY_PLANTED));
        let recs = dwwy_records(&log);
        assert_eq!(recs.len(), 2, "two script-run records");
        assert!(
            dwwy_names(&recs[0]["env_block_would_drop"]).is_empty(),
            "warn off named would-be drops"
        );
        let named = dwwy_names(&recs[1]["env_block_would_drop"]);
        assert!(
            named.contains(&format!("{DWWY_PROBE_TOKEN}:credential-shape")),
            "the census did not name the shaped project variable: {named:?}"
        );
        assert!(
            !named
                .iter()
                .any(|n| n.starts_with("TILLANDSIAS_PROBE_TOKEN_FILE")
                    || n.starts_with("TILLANDSIAS_COORD_CLIENT_SECRET")),
            "the census named a locator or an enforced drop: {named:?}"
        );
        let body = std::fs::read_to_string(&log).unwrap();
        assert_eq!(
            body.matches(DWWY_PLANTED).count(),
            0,
            "a value reached the record"
        );
    }

    fn sorted_lines(s: &str) -> Vec<String> {
        let mut v: Vec<String> = s.lines().map(str::to_string).collect();
        v.sort();
        v
    }

    // tasks 1.1 / spec ae550c5d "Two doors, one answer". The profile half is
    // RED before (the run verb had no --env-profile).
    #[test]
    fn two_doors_one_answer() {
        let f = ScriptFixture::new();
        let envs = [
            ("TILLANDSIAS_TWO_DOORS_2031", "1"),
            ("UNRELATED_2029", "y"),
            ("CONTAINER_HOST", "unix:///tmp/p-2031.sock"),
        ];
        let script_body = r#"
            local r = proc.run{argv={'env'}, env={ADDED_2031='yes'}}
            assert(r.code == 0)
            fs.write('doors-env.txt', r.stdout)
            verdict.ok('doors')
        "#;
        // build-telemetry-otel: a trace parent is PER PROCESS (each door's child is
        // parented to that door's own span), so under a traced gate the two
        // doors differ in that one value by construction. This test is about
        // the policy, so both doors run untraced.
        let untraced = ["TILLANDSIAS_TRACE_DIR", "TILLANDSIAS_TRACE_PARENT"];
        for (header, flags) in [
            ("", vec![]),
            ("-- @env-profile podman", vec!["--env-profile", "podman"]),
        ] {
            let out = dwwy_script(&f, header, script_body, &envs, &untraced);
            assert_ok(&out, "the proc.run door");
            let lua_env = std::fs::read_to_string(f.dir.path().join("doors-env.txt")).unwrap();
            let mut args = flags.clone();
            args.extend(["--env", "ADDED_2031=yes", "--", "env"]);
            let out = dwwy_run_verb(&f, &args, &envs, &untraced);
            assert_ok(&out, "the run verb");
            let verb_env = String::from_utf8_lossy(&out.stdout).into_owned();
            assert_eq!(
                sorted_lines(&lua_env),
                sorted_lines(&verb_env),
                "the two doors built different environments (header {header:?})"
            );
            assert!(!verb_env.contains("UNRELATED_2029"));
            assert_eq!(
                verb_env.contains("CONTAINER_HOST="),
                !header.is_empty(),
                "the profile decided CONTAINER_HOST"
            );
        }
    }

    // spec 48b22c5d: the run verb's declared-inherit layer. RED before: the
    // verb had no --env-inherit flag (usage, exit 2) and no refusal grammar.
    #[test]
    fn the_run_verb_refuses_a_credential_even_when_named() {
        let f = ScriptFixture::new();
        for args in [
            vec!["--env-inherit", "GH_TOKEN", "--", "env"],
            vec!["--env", "GH_TOKEN=x-2031", "--", "env"],
        ] {
            let out = dwwy_run_verb(&f, &args, &[("GH_TOKEN", DWWY_PLANTED)], &[]);
            let (so, se) = dwwy_text(&out);
            assert!(
                !out.status.success()
                    && se
                        .lines()
                        .any(|l| l == "refused:env-inherit:never:GH_TOKEN:credential-shape"),
                "{args:?}: expected the refusal, got {:?}: {se}",
                out.status.code()
            );
            assert!(!so.contains(DWWY_PLANTED) && !se.contains(DWWY_PLANTED));
            assert!(!so.contains("GH_TOKEN="), "{args:?}: a child ran");
        }
        // The plain door still scrubs it.
        let out = dwwy_run_verb(&f, &["--", "env"], &[("GH_TOKEN", DWWY_PLANTED)], &[]);
        assert_ok(&out, "run -- env");
        assert!(!dwwy_text(&out).0.contains("GH_TOKEN="));
    }

    // spec 48b22c5d "A profile on the run verb passes the same names as in a
    // script", and the --json arrays (spec 42690226).
    #[test]
    fn the_run_verb_profile_passes_the_same_names_and_reports_them() {
        let f = ScriptFixture::new();
        let envs = [
            ("CONTAINER_HOST", "unix:///tmp/p-2031.sock"),
            ("UNRELATED_2029", "y"),
        ];
        let out = dwwy_run_verb(&f, &["--env-profile", "podman", "--", "env"], &envs, &[]);
        assert_ok(&out, "run --env-profile podman");
        let so = dwwy_text(&out).0;
        assert!(
            so.lines()
                .any(|l| l == "CONTAINER_HOST=unix:///tmp/p-2031.sock")
        );
        assert!(!so.contains("UNRELATED_2029"));
        let out = dwwy_run_verb(
            &f,
            &["--json", "--env-profile", "podman", "--", "true"],
            &envs,
            &["CONTAINERS_CONF"],
        );
        assert_ok(&out, "run --json --env-profile podman");
        let v: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
        assert_eq!(dwwy_names(&v["env_profiles"]), vec!["podman".to_string()]);
        assert!(dwwy_names(&v["env_inherited"]).contains(&"CONTAINER_HOST".to_string()));
        assert!(dwwy_names(&v["env_absent"]).contains(&"CONTAINERS_CONF".to_string()));
        assert!(!out.stdout.windows(11).any(|w| w == b"p-2031.sock"));
    }

    // tasks 1.7, the case-sensitive side: on Linux `ld_preload` is not the
    // loader's variable, so it is an ordinary name; the credential SHAPE is
    // upper-cased on every platform (design §4.2 A2), so `gh_token` is refused
    // here too. The Windows side is windows_folds_case_for_the_hard_block.
    #[test]
    fn linux_keeps_case_for_the_loader_block_and_folds_the_credential_shape() {
        let f = ScriptFixture::new();
        let out = dwwy_script(
            &f,
            "-- @env-inherit ld_preload",
            "assert(proc.run{argv={'printenv','ld_preload'}}.code == 0, 'ld_preload did not reach the child'); verdict.ok('case')",
            &[("ld_preload", "/tmp/lower-2031")],
            &[],
        );
        assert_ok(&out, "ld_preload on linux");
        let out = dwwy_script(
            &f,
            "-- @env-inherit gh_token",
            "out.line('body-ran'); verdict.ok('x')",
            &[],
            &[],
        );
        assert_refused(
            &out,
            "refused:env-inherit:never:gh_token:credential-shape",
            "gh_token",
        );
    }
}

// ORDER 2031-dwwy, tasks 1.7: on Windows environment names are
// case-insensitive, so the hard block and the fixed set fold case. This runs
// ONLY on a Windows host (yolanda-windows is the second regime); on Linux the
// case-sensitive side is
// managed_script::linux_keeps_case_for_the_loader_block_and_folds_the_credential_shape.
#[cfg(windows)]
mod windows_env_case {
    #[test]
    fn windows_folds_case_for_the_hard_block() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir(dir.path().join(".git")).unwrap();
        let run = |header: &str, envs: &[(&str, &str)]| {
            let script = dir.path().join("probe.lua");
            std::fs::write(
                &script,
                format!("{header}\nout.line('body-ran'); verdict.ok('x')\n"),
            )
            .unwrap();
            let binary = std::env::var_os("TILLANDSIAS_LUA_PROC_TEST_BIN")
                .unwrap_or_else(|| env!("CARGO_BIN_EXE_tillandsias-plan").into());
            let mut c = std::process::Command::new(binary);
            c.args(["script", "run"])
                .arg(&script)
                .env("TILLANDSIAS_REPO_ROOT", dir.path())
                .env("TILLANDSIAS_POLICY_REGIME", "interactive")
                .current_dir(dir.path());
            for (k, v) in envs {
                c.env(k, v);
            }
            c.output().unwrap()
        };
        for (header, token) in [
            (
                "-- @env-inherit GH_TOKEN",
                "refused:env-inherit:never:GH_TOKEN:credential-shape",
            ),
            (
                "-- @env-inherit ld_preload",
                "refused:env-inherit:never:ld_preload:loader",
            ),
            ("-- @env-inherit tz", "refused:env-inherit:fixed:tz"),
        ] {
            let out = run(header, &[("gh_token", "planted-dwwy-win")]);
            let so = String::from_utf8_lossy(&out.stdout);
            let se = String::from_utf8_lossy(&out.stderr);
            assert!(
                !out.status.success() && so.lines().any(|l| l.trim_end() == token),
                "{header}: expected {token}, got {so}{se}"
            );
            assert!(!so.contains("body-ran") && !so.contains("planted-dwwy-win"));
        }
    }
}

/// ARM 1: a non-zero exit is DATA, not a Lua error; and argv is argv.
#[test]
fn arm1_a_failing_program_is_a_value_and_argv_is_not_reparsed() {
    if !bash_available() {
        eprintln!("skip:lua_proc:arm1:no-bash");
        return;
    }
    let (status, code, ok): (String, i64, bool) = observing(
        r#"local f = proc.run{argv = {"false"}}
           return f.status, f.code, f.ok"#,
    )
    .expect("a non-zero exit must not raise");
    assert_eq!((status.as_str(), code, ok), ("exited", 1, false));

    let out: String =
        observing(r#"return proc.run{argv = {"printf", "%s", "a b*c"}}.stdout"#).unwrap();
    assert_eq!(
        out, "a b*c",
        "one argv element stays one token, `*` unexpanded"
    );
}

/// ARM 2: 1 MiB on stdout AND 1 MiB on stderr both come back in full.
#[test]
fn arm2_both_fds_drain_concurrently_in_full() {
    if !bash_available() {
        eprintln!("skip:lua_proc:arm2:no-bash");
        return;
    }
    let (o, e, ok): (i64, i64, bool) = observing(
        r#"local r = proc.run{argv = {"bash", "scripts/fixtures/write-both-fds.sh"}, timeout_ms = 60000}
           return #r.stdout, #r.stderr, r.ok"#,
    )
    .unwrap();
    assert_eq!((o, e, ok), (1_048_576, 1_048_576, true));
}

/// ARM 3: a deadline kills the GROUP: timed_out, no code, well under the
/// fixture's 30 s sleep, and the
/// grandchild never writes its marker. The control runs the same fixture with
/// group = false, and the grandchild survives, which proves the grouped arm
/// is not passing because the grandchild never started.
#[test]
fn arm3_a_deadline_kills_the_whole_group() {
    if !bash_available() {
        eprintln!("skip:lua_proc:arm3:no-bash");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    for (group, expect_marker) in [(true, false), (false, true)] {
        let marker = dir.path().join(format!("survived-{group}"));
        let t0 = Instant::now();
        let (status, has_code): (String, bool) = observing(&format!(
            r#"local r = proc.run{{argv = {{"bash", "scripts/fixtures/spawn-grandchild.sh", "{m}"}},
                                   timeout_ms = 500, group = {group}}}
               return r.status, r.code ~= nil"#,
            m = lua_path(&marker)
        ))
        .unwrap();
        let elapsed = t0.elapsed();
        assert_eq!(status, "timed_out", "group={group}");
        assert!(
            !has_code,
            "a timed-out child produced no exit code (group={group})"
        );
        // A CEILING, NOT A LATENCY TARGET (1568-wclk). This was `< 2 s`, a
        // wall-clock bound on a 500 ms deadline: under the landing queue's
        // CPUWeight=20 scope with gate steps beside it, it took 2.27 s and
        // evicted a shell-only PR (#272) twice. The PROPERTY is that the
        // deadline fires at all (status timed_out above) and takes the group
        // (the marker asserts below). A deadline that never fired would wait
        // out the fixture's `sleep 30`, so 15 s still separates the two.
        assert!(
            elapsed < Duration::from_secs(15),
            "deadline took {elapsed:?}: the fixture sleeps 30 s, so this means the deadline never fired"
        );
        std::thread::sleep(Duration::from_secs(6));
        assert_eq!(
            marker.exists(),
            expect_marker,
            "group={group}: grandchild {} its marker",
            if marker.exists() {
                "wrote"
            } else {
                "did not write"
            }
        );
    }
}

/// ARM 5: a shell handed a command STRING is refused. Since 1443-isrk the
/// refusal is the command policy's, returned as a VALUE naming its rule (it
/// used to be a Lua error with no rule id), and nothing is spawned.
#[test]
fn arm5_a_shell_string_is_refused() {
    let (status, rule, remedy): (String, String, String) = observing(
        r#"local r = proc.run{argv = {"bash", "-c", "true | false"}}
           return r.status, r.rule_id, r.remedy"#,
    )
    .expect("a policy refusal is a value, not an error");
    assert_eq!(status, "policy_denied");
    assert_eq!(rule, "no-shell-strings");
    assert!(remedy.contains("argv"), "{remedy}");
    // A script FILE given to bash is argv, not a string, and is allowed.
    if bash_available() {
        let ok: bool = observing(
            r#"return proc.run{argv = {"bash", "scripts/fixtures/write-both-fds.sh"}}.ok"#,
        )
        .unwrap();
        assert!(ok);
    }
}

/// ARM 6: bytes flow through a variable. A consumer that exits after one line
/// cannot SIGPIPE the producer, because the producer already finished.
#[test]
fn arm6_stdin_from_a_variable_has_no_pipe_to_invert() {
    if !bash_available() {
        eprintln!("skip:lua_proc:arm6:no-bash");
        return;
    }
    let (a_status, a_code, b_out): (String, i64, String) = observing(
        // The newlines come from printf's FORMAT (`%s\n`, a backslash and an
        // n), not from an argv element: a native Windows caller's embedded
        // newline is truncated by the MSYS runtime (measured: "one").
        r#"local a = proc.run{argv = {"printf", "%s\\n", "one", "two", "three"}}
           local b = proc.run{argv = {"head", "-n", "1"}, stdin = a.stdout}
           return a.status, a.code, b.stdout"#,
    )
    .unwrap();
    assert_eq!(
        (a_status.as_str(), a_code, b_out.as_str()),
        ("exited", 0, "one\n")
    );
}

/// ARM 7: the Cacheable class never gains a process.
#[test]
fn arm7_cacheable_has_no_proc() {
    let lua = build_environment(PredicateClass::Cacheable).unwrap();
    let t: String = lua.load("return type(proc)").eval().unwrap();
    assert_eq!(t, "nil");
    let t: String = observing("return type(proc) .. ':' .. type(proc.run)").unwrap();
    assert_eq!(t, "table:function");
}

/// Programmer errors RAISE: an unknown field (a misspelt `timeout` must not
/// mean "no deadline"), a relative cwd, a string argv, an empty argv.
#[test]
fn programmer_errors_raise_and_operational_failures_do_not() {
    for (chunk, needle) in [
        (
            r#"proc.run{argv = {"true"}, timeout = 5}"#,
            "unknown field 'timeout'",
        ),
        (
            r#"proc.run{argv = {"true"}, cwd = "relative/dir"}"#,
            "relative",
        ),
        (r#"proc.run{argv = "git status"}"#, "argv must be a table"),
        (r#"proc.run{argv = {}}"#, "argv is empty"),
        (r#"proc.run{"git", "status"}"#, "positional"),
    ] {
        let err = observing::<mlua::Value>(chunk).unwrap_err().to_string();
        assert!(err.contains(needle), "{chunk} -> {err}");
    }
    // A program that does not exist is DATA.
    let (status, ok): (String, bool) = observing(
        r#"local r = proc.run{argv = {"tillandsias-no-such-program-1384"}}
           return r.status, r.ok"#,
    )
    .unwrap();
    assert_eq!((status.as_str(), ok), ("spawn_failed", false));
}

/// The environment is the fixed base set: the caller's locale does not leak.
#[test]
fn the_child_environment_is_the_base_set() {
    if !bash_available() {
        eprintln!("skip:lua_proc:env:no-bash");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("env.sh");
    std::fs::write(
        &script,
        "printf '%s|%s|%s' \"$LC_ALL\" \"$TZ\" \"${UNRELATED_1384:-unset}\"\n",
    )
    .unwrap();
    // SAFETY: this test owns this variable name; nothing else reads it.
    unsafe { std::env::set_var("UNRELATED_1384", "leaked") };
    let out: String = observing(&format!(
        r#"return proc.run{{argv = {{"bash", "{s}"}}, env = {{EXTRA = "x"}}}}.stdout"#,
        s = lua_path(&script)
    ))
    .unwrap();
    unsafe { std::env::remove_var("UNRELATED_1384") };
    assert_eq!(out, "C|UTC|unset");
    let _ = repo_root();
}

/// Order 1394-mdqj: a caller that PIPES the plan binary must not wait for a
/// grandchild the script's child leaked. The CLI runs with its stdout piped to
/// this test; its script runs an UNGROUPED child that leaves a background
/// grandchild, under a 500 ms deadline. Reading the CLI's stdout reaches EOF
/// promptly only if the child did not inherit the CLI's own stdout handle.
/// PRE-FIX RESULT (native Windows, yolanda 2026-09-26): about 30.4 s, the
/// grandchild's sleep (30558 / 30421 ms), against 745 / 723 ms redirected to a
/// file. Linux does not inherit that way; the test passes there too, and says
/// nothing about Windows unless it runs there.
#[test]
fn a_piped_caller_is_not_held_by_a_leaked_grandchild() {
    if !bash_available() {
        eprintln!("skip:lua_proc:piped-caller:no-bash");
        return;
    }
    use std::io::Read as _;
    let dir = tempfile::tempdir().unwrap();
    let marker = lua_path(&dir.path().join("m"));
    let script = format!(
        r#"local r = proc.run{{argv = {{"bash", "scripts/fixtures/spawn-grandchild.sh", "{marker}"}},
                               timeout_ms = 500, group = false}}
           print(r.status)"#
    );
    let t0 = Instant::now();
    let mut child = std::process::Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .args(["lua", "-e", &script])
        .current_dir(repo_root())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("spawn the plan CLI");
    let mut out = String::new();
    child
        .stdout
        .take()
        .unwrap()
        .read_to_string(&mut out)
        .unwrap();
    let eof_after = t0.elapsed();
    let _ = child.wait();
    assert!(
        out.contains("timed_out"),
        "the deadline must have fired: {out:?}"
    );
    // A CEILING, NOT A LATENCY TARGET (1568-wclk): `< 3 s` failed at 4.04 s
    // under the landing queue's CPUWeight=20 scope and evicted #275 (no
    // lua_proc change). The defect this pins holds the pipe for the
    // grandchild's whole `sleep 30` (30.4 s measured), so 15 s still splits them.
    assert!(
        eof_after < Duration::from_secs(15),
        "the caller's pipe stayed open {eof_after:?}: a leaked grandchild holds it"
    );
}

/// ORDER 1443-esm5, the proc.run arm: a capture clipped by `capture_bytes` is
/// NOT ok, even on a clean exit. The child writes 3 MiB under a 1 MiB cap, so
/// the result must say exited/0 AND ok=false, truncated=true, dropped=2 MiB,
/// and a Lua caller cannot read the clipped capture as a whole one.
/// PRE-FIX: FAILS — proc.run raised "unknown field 'capture_bytes'".
#[test]
fn capture_bytes_a_clipped_capture_is_not_ok() {
    if !bash_available() {
        eprintln!("skip:lua_proc:capture_bytes:no-bash");
        return;
    }
    let (status, code, ok, truncated, dropped, len): (String, i64, bool, bool, i64, i64) =
        observing(
            r#"local r = proc.run{argv = {"head", "-c", "3145728", "/dev/zero"},
                                  capture_bytes = 1048576, timeout_ms = 60000}
               return r.status, r.code, r.ok, r.truncated, r.dropped, #r.stdout"#,
        )
        .unwrap();
    assert_eq!(
        (status.as_str(), code, ok, truncated, dropped, len),
        ("exited", 0, false, true, 2 * 1_048_576, 1_048_576)
    );

    // NEGATIVE CONTROL: 100 bytes under the same cap is whole and ok.
    let (ok, truncated, dropped): (bool, bool, i64) = observing(
        r#"local r = proc.run{argv = {"head", "-c", "100", "/dev/zero"}, capture_bytes = 1048576}
           return r.ok, r.truncated, r.dropped"#,
    )
    .unwrap();
    assert_eq!((ok, truncated, dropped), (true, false, 0));

    // A cap that is not a positive integer is a programmer error and RAISES.
    let err = observing::<mlua::Value>(r#"return proc.run{argv = {"true"}, capture_bytes = 0}"#)
        .unwrap_err()
        .to_string();
    assert!(
        err.contains("capture_bytes must be a positive integer"),
        "{err}"
    );
}

/// ORDER 1443-8pur slice 1b, the proc.run half: proc.run shares the executor's
/// group run, so a grandchild that keeps stdout neither turns the leader's
/// exit 0 into a timeout nor survives the call.
/// PRE-FIX: FAILS — the call waited for the deadline and reported timed_out.
#[test]
fn a_grandchild_neither_times_out_nor_outlives_proc_run() {
    if !bash_available() {
        eprintln!("skip:lua_proc:group-exit:no-bash");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("keep.sh");
    std::fs::write(&script, "sleep 30 &\necho $!\nexit 0\n").unwrap();
    let t0 = Instant::now();
    let (status, code, pid): (String, i64, String) = observing(&format!(
        r#"local r = proc.run{{argv = {{"bash", "{p}"}}, timeout_ms = 10000}}
           return r.status, r.code, r.stdout"#,
        p = lua_path(&script)
    ))
    .unwrap();
    assert_eq!((status.as_str(), code), ("exited", 0));
    assert!(
        t0.elapsed() < Duration::from_secs(4),
        "took {:?}",
        t0.elapsed()
    );
    let pid = pid.trim();
    std::thread::sleep(Duration::from_millis(50));
    let alive = std::fs::read_to_string(format!("/proc/{pid}/stat"))
        .map(|s| {
            s.rsplit(')')
                .next()
                .map(|r| !r.trim_start().starts_with('Z'))
                .unwrap_or(false)
        })
        .unwrap_or(false);
    assert!(!alive, "grandchild {pid} outlived proc.run");
}
