#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:895-j8ag, order:2375-ch7i, order:801-qasc, order:2674-49rr
--
-- test-daily-maintenance-day-boundary.lua — the daily-maintenance gate's day boundary is
-- UTC, and its verdicts are falsifiable. The gate compared the LOCAL date with a marker
-- recording both, so hosts off UTC read current after the UTC day had rolled (measured on
-- three UTC-7 hosts); both signs of offset are exercised. Since 2674-49rr the gate is
-- scripts/lua/check-daily-maintenance.lua, and this fixture also carries the arms of the
-- retired .sh's `fixture` subcommand (801-qasc).
--
--   1  current on the marker's own UTC day, stale the next, and exactly one day in five
--   2  TZ moves no verdict, at either sign of offset
--   3  grammar; absent marker is due:no-marker; corrupt marker is due:unreadable-marker
--   4  stamp records date= and utc= on the same UTC day, plus the named steps and host
--   5  a stamp without --steps is refused (exit 2, naming its usage) and writes nothing
--   6  an ephemeral forge is exempt
--   7  MUTATION: a guard that reads any parseable marker as current is caught by arm 1
--
-- Verdict: ok:daily-maintenance-day-boundary:<n> arms | fail:daily-maintenance-day-boundary: <arms>

local fixture = require "common.fixture"
local T = fixture.new("daily-maintenance-day-boundary")
local ROOT = fixture.repo_root()
local RUNNER = fixture.plan_binary()
if RUNNER == "" then T:refuse("no-plan-binary", "the gate is Lua; build tillandsias-plan to run it") end
local W = T:scratch()
local GUARD = "scripts/lua/check-daily-maintenance.lua"
local function marker(name, date, utc)
    fs.write(W.rel .. "/" .. name, "date=" .. date .. " utc=" .. utc .. " host=fixture steps=probe:ok\n")
    return W.abs .. "/" .. name
end
local function gate(args, e, script)
    local argv = { RUNNER, "script", "run", script or GUARD }
    if #args > 0 then argv[#argv + 1] = "--"; for _, a in ipairs(args) do argv[#argv + 1] = a end end
    argv.cwd, argv.env_unset, argv.env = ROOT, { "TILLANDSIAS_*" }, e
    local r = T:run(argv)
    return text.trim(((r.stdout or ""):gsub("\r", ""))), r.code
end
local function check(m, tz, today, script)
    return (gate({ "check" }, { TZ = tz, TILLANDSIAS_DAILY_MAINTENANCE_MARKER = m, TILLANDSIAS_DAILY_MAINTENANCE_TODAY = today }, script))
end

local M = marker("marker", "2026-08-25", "2026-08-25T20:14:30Z")
local same, nxt = check(M, "UTC", "2026-08-25"), check(M, "UTC", "2026-08-26")
T:arm("1 current on the marker's own UTC day", same == "ok:daily-maintenance-current:2026-08-25", same)
T:arm("1 stale one UTC day later, naming the stale day", nxt == "due:stale:2026-08-25", nxt)
local current = {}
for _, d in ipairs{ "2026-08-23", "2026-08-24", "2026-08-25", "2026-08-26", "2026-08-27" } do
    if check(M, "UTC", d):find("^ok:daily%-maintenance%-current:") then current[#current + 1] = d end
end
T:arm("1 exactly one day in five reads current, the marker's", table.concat(current, " ") == "2026-08-25", table.concat(current, " "))
local utc, neg, pos = check(M, "UTC"), check(M, "America/Los_Angeles"), check(M, "Asia/Tokyo")
T:arm("2 TZ does not move the verdict", utc ~= "" and utc == neg and utc == pos, utc .. " / " .. neg .. " / " .. pos)
local late, off = marker("late", "2026-08-25", "2026-08-25T23:50:00Z"), {}
for _, tz in ipairs{ "UTC", "America/Los_Angeles", "Asia/Tokyo", "Pacific/Kiritimati" } do
    local v = check(late, tz, "2026-08-26")
    if v ~= "due:stale:2026-08-25" then off[#off + 1] = tz .. "=" .. v end
end
T:arm("2 the previous UTC day's marker is stale in every zone", #off == 0, table.concat(off, " "))
local D = "%d%d%d%d%-%d%d%-%d%d"
local esc = {}
for _, v in ipairs{ same, nxt, neg, pos } do
    if not (v:find("^ok:daily%-maintenance%-current:" .. D .. "$") or v:find("^ok:daily%-maintenance%-stamped:" .. D .. "$") or v == "skip:forge-exempt"
        or v == "due:no-marker" or v == "due:unreadable-marker" or v:find("^due:stale:" .. D .. "$")) then esc[#esc + 1] = v end
end
T:arm("3 every verdict matches the pinned grammar", #esc == 0, table.concat(esc, " "))
local miss, mrc = gate({ "check" }, { TILLANDSIAS_DAILY_MAINTENANCE_MARKER = W.abs .. "/absent-marker", TILLANDSIAS_DAILY_MAINTENANCE_TODAY = "2026-08-26" })
T:arm("3 an absent marker is due:no-marker, exit 1", miss == "due:no-marker" and mrc == 1, miss .. " rc=" .. tostring(mrc))
fs.write(W.rel .. "/corrupt", "garbage\n")
local bad, brc = gate({ "check" }, { TILLANDSIAS_DAILY_MAINTENANCE_MARKER = W.abs .. "/corrupt", TILLANDSIAS_DAILY_MAINTENANCE_TODAY = "2026-08-26" })
T:arm("3 a corrupt marker is due:unreadable-marker, exit 1", bad == "due:unreadable-marker" and brc == 1, bad .. " rc=" .. tostring(brc))

local sv, src = gate({ "stamp", "--host", "fixture", "--steps", "cargo-gc,podman-prune" },
    { TZ = "Pacific/Kiritimati", TILLANDSIAS_DAILY_MAINTENANCE_MARKER = W.abs .. "/stamped" })
local st = fs.exists(W.rel .. "/stamped") and fs.read(W.rel .. "/stamped") or ""
local sd, su = st:match("^date=(" .. D .. ") utc=(" .. D .. ")T[%d:]+Z ")
T:arm("4 the stamp answers ok:daily-maintenance-stamped, exit 0", sv:find("^ok:daily%-maintenance%-stamped:" .. D .. "$") ~= nil and src == 0, sv)
T:arm("4 the stamp records both date= and utc= on the same UTC day, even at UTC+14", sd ~= nil and sd == su, st)
T:arm("4 the stamp carries the named steps and host",
    st:find("steps=cargo-gc,podman-prune", 1, true) ~= nil and st:find("host=fixture", 1, true) ~= nil, st)

local rv, rrc = gate({ "stamp" }, { TILLANDSIAS_DAILY_MAINTENANCE_MARKER = W.abs .. "/refused" })
T:arm("5 a stamp without --steps is refused, exit 2, naming its usage, and writes nothing",
    rv:find("^refused:stamp%-needs%-steps:usage:") ~= nil and rrc == 2 and not fs.exists(W.rel .. "/refused"),
    rv .. " rc=" .. tostring(rrc))

local fv, frc = gate({ "check" }, { TILLANDSIAS_HOST_KIND = "forge", TILLANDSIAS_DAILY_MAINTENANCE_MARKER = W.abs .. "/absent-marker" })
T:arm("6 an ephemeral forge is exempt, exit 0", fv == "skip:forge-exempt" and frc == 0, fv)

-- MUTATION: a guard that reads any parseable marker as current. Arm 1's stale case must catch it.
local body = fs.read(GUARD)
local needle = "if last == TODAY then"
local at = body:find(needle, 1, true)
if not at then T:arm("7 the mutant can be built", false, "the comparison line moved")
else
    fs.write(W.rel .. "/mutant.lua", body:sub(1, at - 1) .. "if last then" .. body:sub(at + #needle))
    local v = check(M, "UTC", "2026-08-26", W.abs .. "/mutant.lua")
    T:arm("7 MUTATION an always-current guard is caught (it answers current a day late)",
        v ~= nxt and v:find("^ok:daily%-maintenance%-current:") ~= nil, v)
end
T:finish({ fail = function(_, f) return "fail:daily-maintenance-day-boundary: " .. table.concat(f, " | ") end })
