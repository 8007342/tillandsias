#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR
-- @trace order:2797-6bei, order:2791-iwvg, order:1001-q3zf
-- inputs: scripts/lua/cycle-metrics.lua lib/lua/common/metrics_recurrence.lua lib/lua/common/metrics_experts.lua lib/lua/common/metrics_flow.lua scripts/cycle-metrics.sh scripts/metrics-log-path.sh scripts/plan-binary-probe.sh lib/lua/common/ crates/tillandsias-plan/
--
-- test-cycle-metrics-recurrence-parity.lua — slice 3 of the cycle-metrics port (R7):
-- the Lua prints the repeat:, recur:, skippable:, plan:, repo: and verdict: lines
-- byte-identical to scripts/cycle-metrics.sh over recorded logs.
--
-- Logs: each side starts from the recorded logs, because the plan binary appends
-- its own CLI calls to the usage log while the plan: line runs.
--
-- Clocks: repeat: is pinned by TILLANDSIAS_CYCLE_START_TS (a fixed moment); recur:
-- and skippable: window on the clock, so their rows sit hours inside the window and
-- the seconds between the two runs cannot move one across an edge.
--
--   1 BASIC      repeated steps, a failure mix, rows outside the cycle -> identical
--   2 ABSENT     no timing log -> identical zeros, source=absent
--   3 EDGES      malformed rows, fractional and bad ts, out-of-range durations, a step
--                with comma/space/`:runs=`, an empty and a null step, exit "0"/null/1 -> identical
--   4 SKIP       candidates with all-fail and mixed steps, env floor and min runs -> identical
--   5 UNPARSED   a cycle start that does not parse -> identical since=...:unparsed
--   6 KNOBS      --recur-window-days 07 is normalised to 7 -> identical
--   7 VERDICT    a degraded call -> identical attention:experts-degraded-1-...
--   8 VERDICT    calls answered nothing but graded -> identical answered-nothing arm
--   9 MUTANT     the Lua with floor in place of jq's round differs (arm 4 would catch it)
--
-- GRAMMAR ok:cycle-metrics-recurrence-parity:<n> arms | violation:cycle-metrics-recurrence-parity:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("cycle-metrics-recurrence-parity")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local SH = fixture.posix_shell()
local LUA = "scripts/lua/cycle-metrics.lua"
local S = T:scratch("w")

local LINE = { "^repeat:", "^recur:", "^skippable:", "^plan:", "^repo:", "^verdict:" }
local function keep(o)
    local t = {}
    for l in ((o or "") .. "\n"):gmatch("([^\n]*)\n") do
        for _, p in ipairs(LINE) do if l:match(p) then t[#t + 1] = l; break end end
    end
    return table.concat(t, "\n")
end

local NOW = time.now_ms() // 1000
-- ts for `h` hours before now (well inside any window of a day or more)
local function ago(h)
    local s = NOW - math.floor(h * 3600)
    local days, rem = s // 86400, s % 86400
    -- civil from days (Hinnant)
    local z = days + 719468
    local era = (z >= 0 and z or z - 146096) // 146097
    local doe = z - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local y = yoe + era * 400
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153
    local d = doy - (153 * mp + 2) // 5 + 1
    local m = mp < 10 and mp + 3 or mp - 9
    if m <= 2 then y = y + 1 end
    return string.format("%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, rem // 3600, rem % 3600 // 60, rem % 60)
end
local CYCLE = ago(2)

local function world(tag, timing, usage)
    local d = S.rel .. "/" .. tag
    local da = S.abs .. "/" .. tag
    fs.mkdir(d)
    if timing then fs.write(d .. "/t.jsonl", timing) end
    fs.write(d .. "/u.jsonl", usage or '{"tool":"t","outcome":"answered"}\n')
    fs.write(d .. "/h.jsonl", "")
    -- The plan binary logs its own CLI calls (the plan: line's check/ready) to
    -- the usage log, so a side that runs first would hand the other a log with
    -- two more "answered" rows. Each side starts from the recorded logs.
    local reset = function()
        if timing then fs.write(d .. "/t.jsonl", timing) end
        fs.write(d .. "/u.jsonl", usage or '{"tool":"t","outcome":"answered"}\n')
    end
    return {
        _reset = reset,
        TILLANDSIAS_TIMING_LOG = da .. "/t.jsonl",
        TILLANDSIAS_EXPERT_USAGE_LOG = da .. "/u.jsonl",
        TILLANDSIAS_EXPERT_HEALTH_LOG = da .. "/h.jsonl",
        TILLANDSIAS_CYCLE_FLOW_LOG = da .. "/f.jsonl",
        TILLANDSIAS_TOKENS_LOG = da .. "/k.jsonl",
        TILLANDSIAS_MCP_SURFACE_STAMP = da .. "/no-stamp",
        TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE = "1",
        TILLANDSIAS_CYCLE_METRICS_SKIP_TRACES = "1",
        TILLANDSIAS_CYCLE_START_TS = CYCLE,
    }
end

local function both(envt, extra, script)
    local e = {}
    for k, v in pairs(envt) do if v ~= false and k ~= "_reset" then e[k] = v end end
    local unset = { "TILLANDSIAS_*", "GIT_*" }
    local sargv = { SH, "scripts/cycle-metrics.sh" }
    for _, x in ipairs(extra or {}) do sargv[#sargv + 1] = x end
    sargv.env = e; sargv.env_unset = unset; sargv.timeout_ms = 180000
    if envt._reset then envt._reset() end
    local s = T:run(sargv)
    if envt._reset then envt._reset() end
    local argv = { PLAN, "script", "run", script or LUA }
    if extra and #extra > 0 then argv[#argv + 1] = "--"; for _, x in ipairs(extra) do argv[#argv + 1] = x end end
    argv.env = e; argv.env_unset = unset; argv.timeout_ms = 180000
    local r = T:run(argv)
    return keep(s.stdout), keep(r.stdout), r
end

-- the first line that differs, both sides, for an arm's detail
local function diff(a, b)
    local la, lb = {}, {}
    for l in (a .. "\n"):gmatch("([^\n]*)\n") do la[#la + 1] = l end
    for l in (b .. "\n"):gmatch("([^\n]*)\n") do lb[#lb + 1] = l end
    for i = 1, math.max(#la, #lb) do
        if la[i] ~= lb[i] then return "sh[" .. tostring(la[i]) .. "] lua[" .. tostring(lb[i]) .. "]" end
    end
    return "same"
end

local function row(step, ms, h, exit)
    local x = exit == nil and "" or (',"exit":' .. exit)
    return string.format('{"step":%s,"duration_ms":%s,"ts":"%s"%s}\n', step, ms, ago(h), x)
end

-- 1
local t1 = row('"step:a"', 3000, 1) .. row('"step:a"', 3100, 1.5) .. row('"step:b"', 500, 1, 1)
    .. row('"step:b"', 700, 1.2, 0) .. row('"step:c"', 9000, 30) .. row('"step:c"', 9000, 40)
local s1, l1 = both(world("basic", t1))
T:arm("1 BASIC repeated steps, a failure mix, rows outside the cycle -> identical", s1:find("repeat: window=since=", 1, true) ~= nil and s1 == l1, l1)

-- 2
local s2, l2 = both(world("absent", nil))
T:arm("2 ABSENT no timing log -> identical, source=absent", s2:find("recur: window=7d runs=0", 1, true) ~= nil and s2 == l2, l2)

-- 3
local t3 = "\n{not json\n" .. row('"step:x"', 100, 1) .. '{"step":"step:x","duration_ms":200,"ts":"' .. ago(1):gsub("Z$", ".123Z") .. '"}\n'
    .. '{"step":"step:x","duration_ms":200,"ts":"yesterday"}\n' .. row('"step:x"', -5, 1) .. row('"step:x"', 86400000, 1)
    .. row('"a b,c:runs=9"', 50, 1) .. row('"a b,c:runs=9"', 60, 1) .. row('""', 10, 1) .. row("null", 10, 1)
    .. row('"step:y"', 10, 1, '"0"') .. row('"step:y"', 10, 1, "null") .. row('"step:y"', 10, 1, "1") .. "[1,2]"
local s3, l3 = both(world("edges", t3))
T:arm("3 EDGES malformed rows, odd ts, bad durations, sanitised steps, exit forms -> identical", s3 ~= "" and s3 == l3, diff(s3, l3))

-- 4
local t4 = ""
for i = 1, 6 do t4 = t4 .. row('"step:slow"', 2500 + i, 3 + i) end
for i = 1, 6 do t4 = t4 .. row('"step:broken"', 4000, 3 + i, 2) end
-- two failures in three: 66.67%, which jq rounds to 67 and floor makes 66 (arm 9)
for i = 1, 3 do t4 = t4 .. row('"step:flaky"', 3000, 3 + i, i <= 2 and 1 or 0) end
local e4 = world("skip", t4)
e4.TILLANDSIAS_SKIP_MIN_RUNS = "3"
e4.TILLANDSIAS_SKIP_FLOOR_MS = "2000"
local s4, l4 = both(e4)
T:arm("4 SKIP all-fail and mixed steps under env knobs -> identical", s4:find("candidates=2 ", 1, true) ~= nil and s4 == l4, l4)

-- 5
local e5 = world("unparsed", t1)
e5.TILLANDSIAS_CYCLE_START_TS = "not a time, really"
local s5, l5 = both(e5)
T:arm("5 UNPARSED cycle start -> identical since=...:unparsed", s5:find("since=not_a_time__really:unparsed", 1, true) ~= nil and s5 == l5, l5)

-- 6
local s6, l6 = both(world("knobs", t1), { "--recur-window-days", "07" })
T:arm("6 KNOBS --recur-window-days 07 -> identical window=7d", s6:find("recur: window=7d ", 1, true) ~= nil and s6 == l6, l6)

-- 7
local s7, l7 = both(world("degraded", t1, '{"tool":"t","outcome":"answered"}\n{"tool":"u","outcome":"degraded"}\n'))
T:arm("7 VERDICT a degraded call -> identical", s7:find("experts-degraded-1-calls-could-not-run", 1, true) ~= nil and s7 == l7, diff(s7, l7))

-- 8
local s8, l8 = both(world("nothing", t1, '{"tool":"t","outcome":"unsupported"}\n'))
T:arm("8 VERDICT graded but answered nothing -> identical", s8:find("answered-nothing-check-base-branch", 1, true) ~= nil and s8 == l8, diff(s8, l8))

-- 9
local src = fs.read("lib/lua/common/metrics_recurrence.lua") or ""
local mutant, n = src:gsub("g%.fail_pct = jround%(", "g.fail_pct = math.floor(", 1)
fs.write(S.rel .. "/metrics_recurrence_mutant.lua", mutant)
local drv = (fs.read(LUA) or ""):gsub('require "common.metrics_recurrence"',
    'assert(load(fs.read("' .. S.rel .. '/metrics_recurrence_mutant.lua"), "mutant"))()', 1)
fs.write(S.rel .. "/driver-mutant.lua", drv)
local _, l9 = both(e4, nil, S.rel .. "/driver-mutant.lua")
T:arm("9 MUTANT floor in place of jq's round changes the skippable/recur line", n == 1 and l9 ~= "" and l9 ~= s4, "replaced=" .. n .. " " .. diff(s4, l9))

T:finish()
