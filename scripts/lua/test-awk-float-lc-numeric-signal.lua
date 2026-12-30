#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1587-qqzs, order:2278-x4tw
-- @env PATH
-- preflight: serial — times a 1 s TERM grace, which a guard running beside it can stretch
--
-- test-awk-float-lc-numeric-signal.lua — the preflight door's TERM ends the
-- lc-numeric fixture within its grace, and neither TERM nor KILL ever leaves a
-- mutant where git can see it (1587-qqzs, 2278-x4tw).
--
-- The door (build.sh _pf_run_guard) signals only the guard's pid, since darwin
-- has no setsid: TERM, a 1 s grace polled in tenths, then KILL. The subject is
-- scripts/lua/test-awk-float-lc-numeric.lua (the .sh it ported, 2710-nyjs,
-- needed bash traps for this; the runner's own signal handler, 2020-ffzn, now
-- ends the script and its children on TERM). It writes its mutant into the
-- fixture kit's scratch under the gitignored target/plan-scratch. A TERM or KILL
-- can leave that scratch behind; it is never a tracked or untracked path to git.
--   1 CONTROL  a constructed script with the pre-fix shape (an EXIT trap only,
--              in a shell that ignores TERM, so the KILL always lands) still holds its marker file when
--              TERM arrives, needs the KILL, and leaks. This shows the harness
--              can see a leak.
--   2 REAL     the real fixture, TERMed while its first producer runs (an awk
--              shim holds it for 5 s once the mutants exist), ends within the
--              grace without the KILL, and its mutants were in its scratch.
--   3 CHECKOUT while the mutants exist, and after a KILL that no handler can
--              see, the checkout's status is exactly what it was before the run
--
-- Usage: tillandsias-plan script run scripts/lua/test-awk-float-lc-numeric-signal.lua

local SUBJECT = "scripts/lua/test-awk-float-lc-numeric.lua"
local F = require("common.fixture")
local PLAN = F.plan_binary()

local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
local K = F.new("awklc-signal")
local REL = K:scratch().rel
local function status()
    return proc.run({ argv = { "git", "-C", ROOT, "status", "--porcelain", "--untracked-files=all" }, timeout_ms = 60000 }).stdout or "?"
end
local BEFORE = status()
-- The subject writes its scratch dir's absolute path into <pidfile>.ready.
local function held_in(ready)
    local okr, d = pcall(fs.read, ready)
    d = okr and text.trim(d) or ""
    if d == "" then return "", "" end
    return d, text.trim(proc.run({ argv = { "ls", "-A", d .. "/tree/scripts" }, timeout_ms = 10000 }).stdout or "")
end

local function pause(sec) proc.run({ argv = { "sleep", sec }, timeout_ms = 30000 }) end
local function alive(pid)
    local r = proc.run({ argv = { "kill", "-0", pid }, timeout_ms = 5000 })
    return r.status == "exited" and r.code == 0
end
local function read_pid(path)
    local ok, s = pcall(fs.read, path)
    if ok then return s:match("(%d+)") end
    return nil
end

-- The door's sequence on one pid: TERM, up to 10 x 0.1 s for it to go, then KILL.
-- Returns how it ended ("term" or "kill") and the handle's completion.
local function door_kill(handle, pid)
    proc.run({ argv = { "kill", "-TERM", pid }, timeout_ms = 5000 })
    for _ = 1, 10 do
        if not alive(pid) then return "term", handle:wait() end
        pause("0.1")
    end
    return "kill", handle:kill()
end

local function spawn_until_pidfile(argv, pidfile, extra_env)
    local e = { TILLANDSIAS_AWKLC_PIDFILE = ROOT .. "/" .. pidfile }
    for k, v in pairs(extra_env or {}) do e[k] = v end
    local h = proc.spawn({ argv = argv, cwd = ROOT, env = e, timeout_ms = 120000 })
    for _ = 1, 100 do
        local pid = read_pid(pidfile)
        if pid then return h, pid end
        pause("0.1")
    end
    return h, nil
end

local failed = {}
local function arm(name, cond, got)
    if cond then out.line("ok:   " .. name) else
        out.line("FAIL: " .. name .. " — got: " .. got)
        failed[#failed + 1] = name
    end
end

-- 1 CONTROL: the pre-fix shape, constructed.
local marker = REL .. "/control-marker"
fs.write(REL .. "/control.sh", table.concat({
    "set -u",
    "trap 'rm -f \"$MARKER\"' EXIT",
    "trap '' TERM",
    ": >\"$MARKER\"",
    "echo \"$$\" >\"$TILLANDSIAS_AWKLC_PIDFILE\"",
    -- DETERMINISTIC, NOT TIMING (#322 was evicted on Linux). A `$(sleep 5)`
    -- deferred the EXIT trap on darwin's bash 3.2, but Linux bash ran it on
    -- TERM and the control did not leak. A plain foreground child does not
    -- leak on darwin either: bash runs the EXIT trap on a fatal TERM. So the
    -- control's shell IGNORES TERM. The door's grace then expires, the KILL
    -- lands, and no trap runs under SIGKILL on any platform. That is the leak
    -- the harness must be able to see.
    "v=\"$(sleep 5)\"",
    "",
}, "\n"))
local hc, pidc = spawn_until_pidfile({ "env", "MARKER=" .. ROOT .. "/" .. marker, "bash", ROOT .. "/" .. REL .. "/control.sh" }, REL .. "/control.pid")
if not pidc then
    hc:kill()
    arm("1 CONTROL the constructed script started", false, "no pid file within 10 s")
else
    local how = door_kill(hc, pidc)
    arm("1 CONTROL a deferred EXIT trap leaks under the door's kill (the harness can see a leak)",
        how == "kill" and fs.exists(marker), "ended by " .. how .. ", marker present=" .. tostring(fs.exists(marker)))
end

-- 2 REAL: the real fixture, TERMed while its first producer runs.
-- How long a producer takes depends on the host, so the window is made
-- deterministic: an `awk` first on PATH sleeps 5 s once <pidfile>.ready exists.
-- The fixture writes .ready only after its mutants exist, and its producers
-- call awk; its own locale probe runs awk BEFORE .ready, so it is not held.
-- The runner has no pid of its own to report, so a shell records its pid and
-- execs the runner in place: the pid the door signals is the runner's.
local REAL_PID = ROOT .. "/" .. REL .. "/real.pid"
local ORIG_PATH = env.get("PATH") or "/usr/bin:/bin"
fs.mkdir(REL .. "/bin")
fs.write(REL .. "/bin/awk", table.concat({
    "#!/bin/sh",
    "[ -f '" .. REAL_PID .. ".ready' ] && sleep 5",
    -- By its path: a native Windows PATH is no list this shell can search (2974-q53a).
    'exec "' .. (F.which("awk", ORIG_PATH) or "awk-is-absent") .. '" "$@"',
    "",
}, "\n"))
proc.run({ argv = { "chmod", "+x", ROOT .. "/" .. REL .. "/bin/awk" }, timeout_ms = 5000 })
local SH = F.direct_shell()
local function spawn_subject()
    local h = proc.spawn({ argv = { SH, "-s", "--", REAL_PID, PLAN, ROOT .. "/" .. SUBJECT }, cwd = ROOT,
        stdin = 'echo "$$" >"$1"\nexec "$2" script run "$3"\n',
        env = { TILLANDSIAS_AWKLC_PIDFILE = REAL_PID, PATH = ROOT .. "/" .. REL .. "/bin:" .. ORIG_PATH },
        timeout_ms = 300000 })
    for _ = 1, 100 do
        local pid = read_pid(REAL_PID)
        if pid then return h, pid end
        pause("0.1")
    end
    return h, nil
end
if PLAN == "" then
    verdict.emit("could-not-run:awk-float-lc-numeric-signal:no-plan-binary", 3)
end
local hr, pidr = spawn_subject()
-- Wait for an EVENT, not a fixed time (1612-jp94): ready, or the subject gone.
-- A subject that ends before its mutants is judged by what it SAID.
local ready, ended = false, false
if pidr then
    for _ = 1, 1200 do
        if fs.exists(REL .. "/real.pid.ready") then ready = true; break end
        if not alive(pidr) then ended = true; break end
        pause("0.1")
    end
end
local SKIPPED
local function leftover(dir)
    -- What a TERM or KILL left in the kit scratch: gitignored, removed here.
    if dir ~= "" and dir:find("/target/plan-scratch/", 1, true) then
        proc.run({ argv = { "rm", "-rf", dir }, timeout_ms = 60000 })
    end
end
if not pidr then
    hr:kill()
    arm("2 REAL the fixture started", false, "no pid file within 10 s of spawning it")
elseif not ready then
    local done
    if ended then done = hr:wait() else done = hr:kill() end
    local said = text.trim((type(done) == "table" and done.stdout) or "")
    if said:find("unscoreable:awk-float-lc-numeric:no-comma-locale-on-host", 1, true) then
        -- No comma-decimal locale: the subject makes no mutants. Named, not passed.
        SKIPPED = "no-comma-locale-on-host"
        out.line("skip: 2 REAL the subject reports no comma locale on this host, so it makes no mutants to leak")
    else
        arm("2 REAL the fixture reached its mutants", false,
            (ended and "it ended first, saying: " or "not ready within 120 s, last said: ") .. said:sub(-300))
    end
else
    pause("1")
    local during = status()
    local dir, held = held_in(REL .. "/real.pid.ready")
    local how, done = door_kill(hr, pidr)
    local code = (type(done) == "table" and done.code) or "?"
    arm("2 REAL a TERM ends the fixture within the grace (no KILL needed)", how == "term", "ended by " .. how .. ", code " .. tostring(code))
    arm("2 REAL its mutants were in the kit scratch while it ran",
        held:find("hook-ratio-unpinned.sh", 1, true) ~= nil and dir:find("/target/plan-scratch/", 1, true) ~= nil,
        "dir [" .. dir .. "] held [" .. held:sub(1, 200) .. "]")
    arm("3 CHECKOUT its status did not change while the mutants existed", during == BEFORE, "before [" .. BEFORE .. "] during [" .. during .. "]")
    leftover(dir)
    -- A KILL runs no handler: the scratch is left behind, and git still sees nothing.
    proc.run({ argv = { "rm", "-f", REAL_PID .. ".ready", REAL_PID }, timeout_ms = 5000 })
    local hk, pidk = spawn_subject()
    for _ = 1, 1200 do if not pidk or fs.exists(REL .. "/real.pid.ready") or not alive(pidk) then break end pause("0.1") end
    hk:kill()
    local kdir, kheld = held_in(REL .. "/real.pid.ready")
    local after = status()
    arm("3 CHECKOUT a KILL leaves the mutants in scratch and nothing git can see",
        kheld ~= "" and after == BEFORE, "scratch [" .. kdir .. "] status [" .. after .. "]")
    leftover(kdir)
end

K:cleanup()
if #failed > 0 then
    verdict.emit("violation:awk-float-lc-numeric-signal:" .. #failed .. "-failed", 1)
end
if SKIPPED then verdict.skip("awk-float-lc-numeric-signal", SKIPPED) end
verdict.ok("awk-float-lc-numeric-signal", "5 arms")
