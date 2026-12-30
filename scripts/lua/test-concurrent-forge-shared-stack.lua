#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR RUSTUP_HOME CARGO_HOME DBUS_SESSION_BUS_ADDRESS
-- @trace spec:podman-orchestration, spec:litmus-framework, order:443, order:666-qbjd
--
-- test-concurrent-forge-shared-stack.lua — concurrent forges must be safe
-- against the shared stack. PORTED from the .sh of the same name; same five
-- fixtures, same fake STATEFUL podman (scripts/test-support/podman-mock.sh),
-- no real containers:
--
--   1   second-forge ensure reuses the running shared containers (env-gated
--       Rust test shared_stack_second_forge_ensure_reuses_running_containers)
--   2a  an exiting lane keeps the stack for a CREATED (not running) sibling
--   2b  an exiting lane keeps the stack for a PRE-CREATE in-flight launch
--       (only its advisory flock marker exists). The .sh held the flock from
--       a background `flock -c 'sleep 240'`; the door cannot background, so
--       here flock(1) holds the marker and RUNS the lane as its child — the
--       lock is held across the whole lane, and the lane opens the file anew
--       (its own open file description), so it sees a foreign holder.
--   2c  control: the LAST exit tears down lane-scoped inference and keeps the
--       core proxy (order 477)
--   3b  an upgrade-skewed mirror under a live sibling refuses (env-gated Rust
--       test shared_stack_ensure_refuses_upgrade_skewed_mirror_under_live_sibling)
--
-- Usage: tillandsias-plan script run scripts/lua/test-concurrent-forge-shared-stack.lua
-- Env:   none read from the caller beyond the toolchain homes; the binary is
--        the checkout's target/debug/tillandsias, rebuilt incrementally on each run.
-- Verdict: ok:concurrent-forge-shared-stack:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("concurrent-forge-shared-stack")
local ROOT = fixture.repo_root()
local function envs(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local REAL_HOME = envs("HOME") or ""
local PATH0 = envs("PATH") or "/usr/bin:/bin"
local TOOLCHAIN = {
    PATH = PATH0, HOME = REAL_HOME,
    RUSTUP_HOME = envs("RUSTUP_HOME") or (REAL_HOME .. "/.rustup"),
    CARGO_HOME = envs("CARGO_HOME") or (REAL_HOME .. "/.cargo"),
}
-- ORDER 2305-zm8j: a gate exports TILLANDSIAS_* (TILLANDSIAS_BIN included) and an
-- absolute CARGO_TARGET_DIR, and proc.run hands both to every child. The subject
-- is THIS checkout's code, so the fixture builds and runs it from the checkout's
-- own target/ and drops both from every child it starts. `cargo build` always
-- runs: it is incremental, and it keeps the lane binary in step with the tree.
local UNSET = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" }
local BIN = ROOT .. "/target/debug/tillandsias"
do
    local r = proc.run{ argv = { "cargo", "build", "-q", "-p", "tillandsias-headless", "--bin", "tillandsias" },
        cwd = ROOT, env = TOOLCHAIN, env_unset = UNSET, timeout_ms = 1800000 }
    if r.code ~= 0 or proc.run{ argv = { "test", "-x", BIN }, timeout_ms = 5000 }.code ~= 0 then
        T:refuse("no-binary", "tillandsias not built at " .. BIN .. " " .. (r.stderr or ""):sub(1, 300))
    end
end
if proc.run{ argv = { "flock", "--version" }, timeout_ms = 5000 }.code ~= 0 then
    T:skip("could-not-run:no-flock")  -- flock(1) (util-linux) is a precondition of fixture 2b, not a failed property (2731-sgiu)
end

-- Scratch OUTSIDE the operator's home (order 2000-camv): the binary refuses a
-- fake-podman run whose CA dir sits under the passwd home, and the repo's own
-- target/plan-scratch is under it. The .sh used mktemp -d for the same reason.
local tmp = (env.get("TMPDIR") or "/tmp"):gsub("/+$", "")
scratch.declare(tmp .. "/concurrent-forge-shared-stack-" .. tostring(time.now_ms()))
local function mkdir(name)
    T.dirs[#T.dirs + 1] = { leaf = name }
    return fixture.plain_path(scratch.mkdir(name))
end
local function put(path, content) T:must{ "tee", path, stdin = content } end
local function cat(path) return T:run{ "cat", path }.stdout or "" end
local function exists(path) return T:run{ "test", "-e", path }.code == 0 end

-- Fake podman on PATH: log the call shape, then delegate to the stateful mock.
local SHIM = mkdir("bin")
put(SHIM .. "/podman", "#!/usr/bin/env bash\nset -euo pipefail\n"
    .. "printf 'podman %s\\n' \"$*\" >>\"${LITMUS_PODMAN_CALLS_FILE:?}\"\n"
    .. "exec \"" .. ROOT .. "/scripts/test-support/podman-mock.sh\" \"$@\"\n")
T:must{ "chmod", "755", SHIM .. "/podman" }

local function case_env(label)
    local d = { abs = mkdir(label) }
    T:must{ "mkdir", "-p", d.abs .. "/home", d.abs .. "/runtime", d.abs .. "/state" }
    T:must{ "chmod", "700", d.abs .. "/runtime" }
    put(d.abs .. "/podman-calls.log", "")
    d.env = {
        PATH = SHIM .. ":" .. PATH0, HOME = d.abs .. "/home", XDG_RUNTIME_DIR = d.abs .. "/runtime",
        RUSTUP_HOME = TOOLCHAIN.RUSTUP_HOME, CARGO_HOME = TOOLCHAIN.CARGO_HOME,
        LITMUS_PODMAN_MODE = "fake", LITMUS_PODMAN_STATEFUL_CONTAINERS = "1",
        LITMUS_PODMAN_STATE_DIR = d.abs .. "/state", LITMUS_PODMAN_CALLS_FILE = d.abs .. "/podman-calls.log",
        TILLANDSIAS_ROOT = ROOT, TILLANDSIAS_NO_SINGLETON = "1", TILLANDSIAS_DESTRUCTIVE_RESET_OK = "0",
    }
    d.calls = function() return cat(d.abs .. "/podman-calls.log") end
    d.tracked = function(name) return exists(d.abs .. "/state/containers/" .. name) end
    return d
end
local function run(d, argv, timeout)
    local r = proc.run{ argv = argv, cwd = ROOT, env = d.env, env_unset = UNSET,
        timeout_ms = timeout or 300000 }
    local log = (r.stdout or "") .. (r.stderr or "")
    return r.code, log, "rc=" .. tostring(r.code) .. " " .. log:sub(-600)
end
local LANE = { BIN, "--headless", "--init", "--debug", "--status-check" }
local function has(s, needle) return s:find(needle, 1, true) ~= nil end
local function cargo_test(d, name)
    return run(d, { "cargo", "test", "-q", "-p", "tillandsias-headless", "--bin", "tillandsias", name,
        "--", "--exact", "--nocapture" }, 1800000)
end

-- fixture 1
local d = case_env("fixture1")
local rc, log, why = cargo_test(d, "shared_stack_second_forge_ensure_reuses_running_containers")
T:arm("1 second-forge ensure reuses the running shared containers", rc == 0, why .. " calls=" .. d.calls():sub(-300))

-- fixture 2a
d = case_env("case2a")
T:must{ SHIM .. "/podman", "create", "--name", "tillandsias-projB-forge", "mock-forge-image", env = d.env, env_unset = UNSET }
rc, log, why = run(d, LANE)
-- 2968-fpqb: without a session bus the CA passphrase cannot be read, so every lane fails.
-- Both signs are needed: a host that has a bus must still fail here.
if rc ~= 0 and (env.get("DBUS_SESSION_BUS_ADDRESS") or "") == "" and has(log, "ca-key-pass-unavailable:read-failed") then
    T:skip("could-not-run:no-session-bus")
end
T:arm("2a lane exits 0 with a created sibling", rc == 0, why)
T:arm("2a cleanup names the created sibling lane",
    log:find("keeping shared stack alive; active lane container%(s%): .*tillandsias%-projB%-forge") ~= nil, why)
T:arm("2a teardown did not fire", not has(log, "no active lane containers"), why)
T:arm("2a proxy and inference survive", d.tracked("tillandsias-proxy") and d.tracked("tillandsias-inference"), d.calls():sub(-400))

-- fixture 2b
d = case_env("case2b")
T:must{ "mkdir", "-p", d.abs .. "/runtime/tillandsias-locks" }
local marker = d.abs .. "/runtime/tillandsias-locks/resource-launch-projB-424242.lock"
put(marker, "")
-- premise: the marker is free before, so the held state below is ours
T:arm("2b premise: marker starts unlocked", proc.run{ argv = { "flock", "-n", "-x", marker, "true" }, timeout_ms = 5000 }.code == 0, marker)
local held = { "flock", "-x", marker }
for _, a in ipairs(LANE) do held[#held + 1] = a end
rc, log, why = run(d, held)
T:arm("2b lane exits 0 under an in-flight launch", rc == 0, why)
T:arm("2b cleanup honours the foreign launch-in-flight marker",
    has(log, "keeping shared stack alive; launch in flight (pre-create window): launch-projB-424242"), why)
T:arm("2b teardown did not fire", not has(log, "no active lane containers"), why)
T:arm("2b proxy and inference survive", d.tracked("tillandsias-proxy") and d.tracked("tillandsias-inference"), d.calls():sub(-400))

-- fixture 2c (control)
d = case_env("case2c")
rc, log, why = run(d, LANE)
local calls = d.calls()
T:arm("2c lane exits 0", rc == 0, why)
T:arm("2c last-exit teardown fires", has(log, "no active lane containers; cleaning project + shared stack"), why)
T:arm("2c core proxy survives (order 477)", d.tracked("tillandsias-proxy"), calls:sub(-400))
T:arm("2c lane-scoped inference is removed", not d.tracked("tillandsias-inference")
    and has(calls, "podman rm -f tillandsias-inference"), calls:sub(-400))
T:arm("2c no rm issued for the core proxy", not has(calls, "podman rm -f tillandsias-proxy"), calls:sub(-400))

-- fixture 3b
d = case_env("fixture3b")
rc, log, why = cargo_test(d, "shared_stack_ensure_refuses_upgrade_skewed_mirror_under_live_sibling")
T:arm("3b skewed mirror under a live sibling refuses (666-qbjd)", rc == 0, why)

T:finish()
