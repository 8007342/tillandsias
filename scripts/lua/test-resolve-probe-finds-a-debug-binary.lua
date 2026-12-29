#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1154-6big, order:850-bif2, spec:accel-capability-probe
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-resolve-probe-finds-a-debug-binary.lua — order 1154-6big: a host whose
-- only runnable tillandsias is ./target/debug/tillandsias must be resolved by
-- scripts/lua/host-capability-probe.lua, not told "no CURRENT tillandsias binary".
--
-- A scratch checkout under target/ holds the stub; PATH carries no tillandsias.
-- The probe resolves ./target/* from the root of the checkout it is run in, so
-- the scratch tree IS the host; arm 4 runs it from a directory below that root.
--   0 PREMISE  nothing named tillandsias resolves on the stripped PATH
--   1 a current debug stub with no release sibling is used (its host_id printed)
--   2 a NON-runnable stub at the same path is still refused (never by existence)
--   3 a release build is still preferred over a debug one
--
-- Verdict: ok:resolve-probe-debug:<n> arms | violation:resolve-probe-debug:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("resolve-probe-debug")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local PROBE = ROOT .. "/scripts/lua/host-capability-probe.lua"
local DIR = ROOT .. "/target/plan-scratch/resolve-probe-debug"
local PATHS = "/usr/bin:/bin"
local E = { PATH = PATHS, HOME = env.get("HOME") or "/tmp" }

-- A stub that answers the current envelope; `id` names which one ran. Built
-- with fs + argv tools: the door refuses shell strings (1252-fg9e). chmod and
-- rm by NAME on PATH=/usr/bin:/bin: macOS keeps them in /bin only, so the old
-- /usr/bin/chmod built no world there and arms 1-3 failed on every darwin gate.
local function stub(rel, id, runnable)
    local body = runnable
        and ("#!/bin/sh\ncase \"$1\" in --inference-tier) echo cpu;; --capabilities) echo 'accel_class=cpu accel_side=host'; "
            .. "echo '{\"schema_version\":3,\"host\":{\"host_id\":\"" .. id .. "\"}}';; esac\n")
        or "#!/bin/sh\nexit 126\n"
    local p = DIR .. "/" .. rel
    fs.mkdir(p:match("^(.*)/"))
    fs.write(p, body)
    return T:run{ "chmod", "+x", p, cwd = ROOT, env = E }.code == 0
end
local function world(parts)
    T:run{ "rm", "-rf", DIR, cwd = ROOT, env = E }
    local ok = T:run{ "git", "init", "-q", DIR, cwd = ROOT, env = E }.code == 0
    for _, s in ipairs(parts) do ok = ok and s() end
    return ok
end
local function probe(dir) return T:run{ PLAN, "script", "run", "--helper", PROBE, cwd = dir or DIR, env = E,
    env_unset = { "TILLANDSIAS_*", "LOCALAPPDATA" }, timeout_ms = 60000 } end

local onpath = T:run{ "/usr/bin/test", "-e", "/usr/bin/tillandsias", cwd = ROOT, env = E }.code == 0
    or T:run{ "/usr/bin/test", "-e", "/bin/tillandsias", cwd = ROOT, env = E }.code == 0
T:arm("0 PREMISE no tillandsias on PATH=" .. PATHS, not onpath, "a tillandsias exists on the stripped PATH")

T:arm("1 world: debug stub only", world{ function() return stub("target/debug/tillandsias", "debug-only", true) end })
local r = probe()
T:arm("1 a debug-only host resolves its debug binary", r.code == 0 and (r.stdout or ""):find("debug-only", 1, true) ~= nil,
    "rc=" .. tostring(r.code) .. " " .. (r.stderr or ""):sub(1, 200))

T:arm("2 world: non-runnable debug stub", world{ function() return stub("target/debug/tillandsias", "x", false) end })
r = probe()
T:arm("2 a non-runnable debug stub is refused, not accepted by path", r.code == 1 and (r.stdout or "") == ""
    and text.contains(r.stderr or "", "no CURRENT tillandsias binary"), "rc=" .. tostring(r.code))

T:arm("3 world: release and debug", world{ function() return stub("target/debug/tillandsias", "debug", true) end,
    function() return stub("target/release/tillandsias", "release", true) end })
r = probe()
T:arm("3 release outranks debug", r.code == 0 and (r.stdout or ""):find("\"release\"", 1, true) ~= nil, "rc=" .. tostring(r.code) .. " " .. (r.stdout or ""):sub(1, 120))

r = probe(DIR .. "/target/debug")
T:arm("4 a directory below the root finds the same binary", r.code == 0 and (r.stdout or ""):find("\"release\"", 1, true) ~= nil, "rc=" .. tostring(r.code) .. " " .. (r.stderr or ""):sub(1, 120))

T:run{ "rm", "-rf", DIR, cwd = ROOT, env = E }
T:finish()
