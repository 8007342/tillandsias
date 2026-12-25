#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2641-zbcu, order:1751-ipuw
--
-- test-wait-tray-ready.lua — wait-tray-ready.lua against scripted tray logs. Every arm runs
-- the real decider on a log in kit scratch with a short timeout and poll.
--
--   1 a Ready whose event is "Securing Vault" does NOT end the wait (1751-ipuw): timeout
--   2 event=Routing Proxy after --since ends it green, naming the log timestamp
--   3 a Routing Proxy line BEFORE --since is ignored: timeout (an earlier launch is not this one)
--   4 a provisioning failure ends it red and names the line
--   5 four "no longer live" polls end it red (2641-m7qf), three do not
--   6 a missing log is silence, so it ends in the named timeout, never a pass
--   7 a --since with a trailing Z is refused as usage (it would drop that second)
--
-- Verdict: ok:wait-tray-ready-fixture:<n> arms | violation:wait-tray-ready-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("wait-tray-ready-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "no plan binary to run the decider") end
if not fixture.is_abs(PLAN) then PLAN = fixture.repo_root() .. "/" .. PLAN:gsub("^%./", "") end
local W = T:scratch()
local SINCE = "2026-12-06T19:01:02"

local function run(name, body, since, extra)
    local rel, abs = W.rel .. "/" .. name .. ".log", W.abs .. "/" .. name .. ".log"
    if body then fs.write(rel, body) end
    local argv = { PLAN, "script", "run", "scripts/lua/wait-tray-ready.lua", "--",
        "--log", abs, "--since", since or SINCE, "--timeout-s", "1", "--poll-ms", "200" }
    for _, a in ipairs(extra or {}) do argv[#argv + 1] = a end
    local r = T:run(argv)
    local last = ""
    for _, l in ipairs(text.lines((r.stdout or "") .. (r.stderr or ""))) do if l ~= "" then last = l end end
    return r.code, last
end
local function L(ts, msg) return ts .. " [tillandsias-tray] " .. msg .. "\n" end
local BOOT = L("2026-12-06T19:01:04.171Z", "===== launch epoch=1 =====") .. L("2026-12-06T19:01:05.676Z", "Auto-boot: VM is running")

local rc, v = run("vault", BOOT .. L("2026-12-06T19:03:57.160Z", "vm-status: phase=Ready podman_ready=true event=Securing Vault"))
T:arm("1 Ready with Securing Vault does not end the wait", rc == 1 and v == "blocked:tray-ready:timeout:1s", rc .. " " .. v)

rc, v = run("proxy", BOOT .. L("2026-12-06T19:03:57.160Z", "vm-status: phase=Ready podman_ready=true event=Securing Vault")
    .. L("2026-12-06T19:03:57.161Z", "vm-status: event=Routing Proxy"))
T:arm("2 Routing Proxy after --since ends it green", rc == 0 and v == "ok:tray-ready:routing-proxy:2026-12-06T19:03:57.161Z", rc .. " " .. v)

rc, v = run("before", L("2026-12-06T18:59:00.000Z", "vm-status: event=Routing Proxy") .. BOOT)
T:arm("3 a Routing Proxy before --since is ignored", rc == 1 and v == "blocked:tray-ready:timeout:1s", rc .. " " .. v)

rc, v = run("failed", BOOT .. L("2026-12-06T19:02:00.000Z", "Provisioning failed: expand qcow2 -> raw: open rootfs.qcow2: No such file or directory"))
T:arm("4 a provisioning failure ends it red, naming the line",
    rc == 1 and v:find("^blocked:tray%-ready:failed:2026%-12%-06T19:02:00") ~= nil and v:find("rootfs.qcow2", 1, true) ~= nil, rc .. " " .. v)

local dead = "vm-status poll: vsock connect: VZ connect error: Invalid virtual machine state. The virtual machine is no longer live."
local three = BOOT
for s = 1, 3 do three = three .. L("2026-12-06T19:02:0" .. s .. ".000Z", dead) end
rc, v = run("three", three)
local rc4, v4 = run("four", three .. L("2026-12-06T19:02:04.000Z", dead))
T:arm("5 four 'no longer live' polls end it red; three do not",
    rc == 1 and v == "blocked:tray-ready:timeout:1s" and rc4 == 1 and v4 == "blocked:tray-ready:vm-not-live:4 polls", rc .. " " .. v .. " / " .. rc4 .. " " .. v4)

rc, v = run("absent", nil)
T:arm("6 a missing log ends in the named timeout, never a pass", rc == 1 and v == "blocked:tray-ready:timeout:1s", rc .. " " .. v)

rc, v = run("usage", BOOT, SINCE .. "Z")
T:arm("7 a --since with a trailing Z is refused as usage", rc == 2 and v:find("^refused:tray%-ready:usage:") ~= nil, rc .. " " .. v)

T:finish()
