#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2920-uhht, spec:opencode-web-session-otp
-- @env PATH HOME
--
-- test-loop-success-probe.lua — fixture for scripts/lua/loop-success-probe.lua, run on
-- event logs written the way the tray writes them.
--
--   1 a launch with every stage is ok        2 so is one that never logs inference
--   3 a failure event fails, with its detail 4 a missing stage times out and is named
--   5 no log at all times out                6 only the latest launch is judged
--   7 a launch that finishes while it waits  8 a half-written last line is not an event
--   9 usage
--
-- GRAMMAR ok:loop-success-probe-fixture:<n> arms | violation:loop-success-probe-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("loop-success-probe-fixture")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local PROBE = "scripts/lua/loop-success-probe.lua"
if not fs.exists(PROBE) then T:refuse("subject-missing", PROBE) end
local W = T:scratch()
local LOGS = "/tillandsias/logs/opencode-web"
fs.mkdir(W.rel .. LOGS)

local function ev(stage, state, detail)
    return '{"ts":"t","project":"p","stage":"' .. stage .. '","state":"' .. state .. '"'
        .. (detail and ',"detail":"' .. detail .. '"' or "") .. "}\n"
end
local START = ev("stack", "starting", "proxy git inference forge")
local UP = START .. ev("proxy", "started", "a b") .. ev("git", "started") .. ev("inference", "started") .. ev("forge", "started")
local OPEN = ev("browser", "wait_for_route") .. ev("browser", "route_ready") .. ev("browser", "launched", "gui")

local function probe(args)
    local argv = { PLAN, "script", "run", ROOT .. "/" .. PROBE, "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = T:run{ cwd = ROOT, env = { PATH = env.get("PATH"), HOME = env.get("HOME"), XDG_RUNTIME_DIR = W.abs }, timeout_ms = 60000, table.unpack(argv) }
    return r.stdout or "", r.code
end
local n = 0
local function on(log, limit)
    n = n + 1
    local p = "proj-" .. n .. ".x"
    if log then fs.write(W.rel .. LOGS .. "/" .. p .. ".jsonl", log) end
    return probe{ p, limit or "0" }
end
local function said(o, rc, want, code, ...)
    local ok = rc == code and text.contains(o, want)
    for _, s in ipairs{ ... } do ok = ok and text.contains(o, s) end
    return ok
end

local o, rc = on(UP .. OPEN)
T:arm("1 every stage reached: ok", said(o, rc, "ok:loop-success-probe:launched", 0, '{"status":"ok","stage":"browser"'), o)
o, rc = on(((UP .. OPEN):gsub('[^\n]*"inference","state"[^\n]*\n', "")))
T:arm("2 a stack launched without inference is ok", said(o, rc, "ok:loop-success-probe:launched", 0), o)

o, rc = on(UP .. ev("browser", "route_unhealthy", [[HTTP 502 \"bad\"\tgateway]]))
T:arm("3a route_unhealthy fails at once, detail intact", said(o, rc, "violation:loop-success-probe:failed:browser", 1,
    [["details":"route_unhealthy: HTTP 502 \"bad\"\tgateway"]]), o)
o, rc = on(UP .. OPEN .. ev("browser", "launch_failed", "no display"), "30")
T:arm("3b launch_failed fails, whatever came before it", said(o, rc, "violation:loop-success-probe:failed:browser", 1, "launch_failed: no display"), o)

for _, gone in ipairs{ '"proxy"', '"git"', '"forge"', '"route_ready"', '"launched"' } do
    local log = (UP .. OPEN):gsub("(%b{})\n", function(l) return l:find(gone, 1, true) and "" or l .. "\n" end)
    o, rc = on(log)
    local name = gone:gsub('"', "")
    T:arm("4 without " .. name .. " it times out and names it", said(o, rc, "violation:loop-success-probe:timeout:browser", 1)
        and (o:match("missing: ([^;]*)") or ""):find(name, 1, true) ~= nil and not (o:match("missing: ([^;]*)") or ""):find(" ", 1, true), o)
end
o, rc = on(nil)
T:arm("5a no log times out and says where it looked", said(o, rc, "violation:loop-success-probe:timeout:init", 1, "no event log at " .. W.abs .. LOGS .. "/proj-"), o)
o, rc = on("")
T:arm("5b an empty log is missing every stage", said(o, rc, "violation:loop-success-probe:timeout:init", 1, "missing: proxy:started"), o)

o, rc = on(UP .. OPEN .. START .. ev("proxy", "started"))
T:arm("6a a rerun is not ok because the launch before it was", said(o, rc, "violation:loop-success-probe:timeout:proxy", 1, "missing: git:started"), o)
o, rc = on(UP .. ev("browser", "launch_failed", "old") .. UP .. OPEN)
T:arm("6b nor failed because the launch before it was", said(o, rc, "ok:loop-success-probe:launched", 0), o)

fs.write(W.rel .. LOGS .. "/later.jsonl", UP)
fs.write(W.rel .. "/rest", OPEN)
local shell = require "common.shell"
local r = shell.run("loop-success-probe-later", '( sleep 2; cat "$1/rest" >> "$2" ) >/dev/null 2>&1 &\n"$3" script run "$4" -- later 40\n',
    { args = { W.abs, W.abs .. LOGS .. "/later.jsonl", PLAN, ROOT .. "/" .. PROBE }, cwd = ROOT, strict = false, timeout_ms = 60000,
      env = { PATH = env.get("PATH"), HOME = env.get("HOME"), XDG_RUNTIME_DIR = W.abs } })
T:arm("7 a launch that finishes while the probe waits is ok", said(r.stdout or "", r.code, "ok:loop-success-probe:launched", 0), (r.stdout or "") .. (r.stderr or ""))

o, rc = on(UP .. OPEN:sub(1, -10))
T:arm("8 a half-written last line is not an event yet", said(o, rc, "violation:loop-success-probe:timeout:browser", 1, "missing: browser:launched"), o)

for _, a in ipairs{ {}, { "" }, { "../p" }, { ".." }, { "p", "soon" }, { "p", "-1" }, { "p", "0", "x" } } do
    o, rc = probe(a)
    T:arm("9 usage: [" .. table.concat(a, " ") .. "]", rc == 2 and text.contains(o, "refused:loop-success-probe:usage"), o)
end

T:finish()
