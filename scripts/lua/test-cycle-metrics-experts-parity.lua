#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR
-- @trace order:2795-8mav, order:2791-iwvg, order:2135-z6gh
-- inputs: scripts/lua/cycle-metrics.lua lib/lua/common/metrics_experts.lua scripts/cycle-metrics.sh scripts/metrics-log-path.sh scripts/plan-binary-probe.sh lib/lua/common/ crates/tillandsias-plan/
--
-- test-cycle-metrics-experts-parity.lua — slice 1 of the cycle-metrics port (R7):
-- the Lua prints the experts:, experts_substitution:, mcp:, mcp_outage: and
-- expert_accuracy: lines byte-identical to scripts/cycle-metrics.sh over recorded
-- logs, and differs only where named.
--
--   1 BASIC       tagged + legacy rows, one server down -> identical
--   2 ABSENT      no usage log, empty health log -> identical (source=absent, unprobed)
--   3 LEGACY      untagged rows only, every server absent -> identical (uninstrumented line)
--   4 EDGES       blank lines, no trailing newline, a multi-server line, a cli row -> identical
--   5 UNEXPOSED   healthy probe + a fresh `claim=unexposed` surface stamp -> identical (ok-unexposed, outage)
--   6 NO-EXPERTS  --no-experts with the grade seam unset -> identical skipped accuracy line
--   7 D1          two servers down: the Lua lists them in byte order (named difference)
--   8 D2          a malformed row mid-log: the Lua keeps the tools after it, jq drops them, so the
--                 legacy mcp: servers= (a count of those tools) differs too (named difference)
--   9 WINDOW      past a 200-byte cap the Lua reads the tail from its first whole line and says window=tail:200
--  10 UNDER-CAP   the same log under the cap -> identical to the .sh, no window note
--  11 MUTANT      the Lua without the window ignores the cap (arm 9 would catch it)
--
-- GRAMMAR ok:cycle-metrics-experts-parity:<n> arms | violation:cycle-metrics-experts-parity:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("cycle-metrics-experts-parity")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local SH = fixture.posix_shell()
local LUA = "scripts/lua/cycle-metrics.lua"
local S = T:scratch("w")

local LINE = { "^experts:", "^experts_substitution:", "^mcp:", "^mcp_outage:", "^expert_accuracy:" }
local function keep(o)
    local t = {}
    for l in ((o or "") .. "\n"):gmatch("([^\n]*)\n") do
        for _, p in ipairs(LINE) do if l:match(p) then t[#t + 1] = l; break end end
    end
    return table.concat(t, "\n")
end

local function world(tag, usage, health)
    local d = S.rel .. "/" .. tag
    local da = S.abs .. "/" .. tag
    fs.mkdir(d)
    if usage then fs.write(d .. "/u.jsonl", usage) end
    if health then fs.write(d .. "/h.jsonl", health) end
    fs.write(d .. "/t.jsonl", "")
    return {
        TILLANDSIAS_EXPERT_USAGE_LOG = da .. "/u.jsonl",
        TILLANDSIAS_EXPERT_HEALTH_LOG = da .. "/h.jsonl",
        TILLANDSIAS_TIMING_LOG = da .. "/t.jsonl",
        TILLANDSIAS_CYCLE_FLOW_LOG = da .. "/f.jsonl",
        TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE = "1",
        TILLANDSIAS_MCP_SURFACE_STAMP = da .. "/no-stamp",
    }, d, da
end

local function both(envt, extra, script)
    local e = {}
    for k, v in pairs(envt) do if v ~= false then e[k] = v end end
    local unset = { "TILLANDSIAS_*", "GIT_*" }
    local s = T:run{ SH, "scripts/cycle-metrics.sh", "--experts-only", extra, env = e, env_unset = unset, timeout_ms = 120000 }
    local argv = { PLAN, "script", "run", script or LUA }
    if extra then argv[#argv + 1] = "--"; argv[#argv + 1] = extra end
    argv.env = e; argv.env_unset = unset; argv.timeout_ms = 120000
    local r = T:run(argv)
    return keep(s.stdout), keep(r.stdout), r
end

-- 1
local e1 = world("basic",
    '{"tool":"plan_next","outcome":"answered"}\n{"tool":"plan_status","outcome":"unsupported","server":"forge-plan"}\n'
    .. '{"tool":"read_file","outcome":"answered","server":"project-info"}\n{"tool":"x","outcome":"degraded"}\n',
    '{"server":"forge-plan","state":"up"}\n{"server":"project-info","state":"down"}\n')
local s1, l1 = both(e1)
T:arm("1 BASIC tagged + legacy rows, one server down -> identical", s1 ~= "" and s1 == l1, l1)

-- 2
local e2 = world("absent", nil, "")
local s2, l2 = both(e2)
T:arm("2 ABSENT no usage log, empty health log -> identical", s2:find("source=absent", 1, true) ~= nil and s2 == l2, l2)

-- 3
local e3 = world("legacy",
    '{"tool":"plan_next","outcome":"answered"}\n{"tool":"spec_answer","outcome":"error"}\n',
    '{"server":"forge-plan","state":"absent"}\n')
local s3, l3 = both(e3)
T:arm("3 LEGACY untagged rows, every server absent -> identical", s3:find("uninstrumented", 1, true) ~= nil and s3 == l3, l3)

-- 4
local e4 = world("edges",
    '\n{"tool":"a","outcome":"answered","server":"cli"}\n\n{"server":"git-tools","server":"git-tools","tool":"b"}\n{"tool":"c","outcome":"unsupported"}',
    '{"server":"forge-plan","state":"up"}')
local s4, l4 = both(e4)
T:arm("4 EDGES blank lines, no trailing newline, multi-server line, cli row -> identical", s4 ~= "" and s4 == l4, l4)

-- 5
local e5, d5, da5 = world("unexposed", '{"tool":"t","outcome":"answered","server":"forge-plan"}\n', '{"server":"forge-plan","state":"up"}\n')
fs.write(d5 .. "/stamp", "claim=unexposed epoch=" .. (time.now_ms() // 1000) .. "\n")
e5.TILLANDSIAS_MCP_SURFACE_STAMP = da5 .. "/stamp"
local s5, l5 = both(e5)
T:arm("5 UNEXPOSED a fresh unexposed attestation -> identical ok-unexposed + outage", s5:find("health=ok-unexposed", 1, true) ~= nil and s5 == l5, l5)

-- 6
local e6 = world("noexperts", '{"tool":"t","outcome":"answered"}\n', "")
e6.TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE = false
local s6, l6 = both(e6, "--no-experts")
T:arm("6 NO-EXPERTS --no-experts -> identical skipped accuracy line", s6:find("source=--no-experts", 1, true) ~= nil and s6 == l6, l6)

-- 7
local e7 = world("twodown", '{"tool":"t","outcome":"answered"}\n',
    '{"server":"zeta","state":"down"}\n{"server":"alpha","state":"down"}\n{"server":"mid","state":"up"}\n')
local s7, l7 = both(e7)
local function sans_health(s) return (s:gsub("health=down:[%w,%-]+", "health=down:*")) end
T:arm("7 D1 two servers down: byte order in the Lua, otherwise identical",
    l7:find("health=down:alpha,zeta", 1, true) ~= nil and sans_health(s7) == sans_health(l7), l7)

-- 8
local e8 = world("malformed", '{"tool":"a","outcome":"answered"}\n{not json\n{"tool":"z","outcome":"answered"}\n', "")
local s8, l8 = both(e8)
local function sans_tools(s) return (s:gsub("tools=%S+", "tools=*"):gsub("mcp: servers=%d+ plan", "mcp: servers=* plan")) end
T:arm("8 D2 a malformed row: the Lua keeps tools after it, otherwise identical",
    l8:find("tools=a,z ", 1, true) ~= nil and sans_tools(s8) == sans_tools(l8), l8)

-- 9, 10
local rows = {}
for i = 1, 12 do rows[#rows + 1] = string.format('{"tool":"t%02d","outcome":"answered","server":"forge-plan"}', i) end
local big = table.concat(rows, "\n") .. "\n"
local e9 = world("window", big, "")
e9.TILLANDSIAS_EXPERT_USAGE_WINDOW_BYTES = "200"
local _, l9 = both(e9)
-- 200 bytes of 12 rows of 54 bytes: the tail holds three whole rows after the partial one
local whole = 0
local tail = big:sub(-200):gsub("^[^\n]*\n", "", 1)
for _ in tail:gmatch("[^\n]+\n") do whole = whole + 1 end
T:arm("9 WINDOW past the cap: tail from the first whole line, named window=tail:200",
    l9:find("experts: calls=" .. whole .. " ", 1, true) ~= nil and l9:find("window=tail:200\n", 1, true) ~= nil
    and select(2, l9:gsub("window=tail:200", "")) == 2, l9)
e9.TILLANDSIAS_EXPERT_USAGE_WINDOW_BYTES = "1000000"
local s10, l10 = both(e9)
T:arm("10 UNDER-CAP the same log under the cap -> identical, no window note",
    s10 == l10 and not l10:find("window=", 1, true), l10)

-- 11
local src = fs.read("lib/lua/common/metrics_experts.lua") or ""
local mutant, n = src:gsub("if size > cap then", "if false then", 1)
fs.write(S.rel .. "/metrics_experts_mutant.lua", mutant)
local drv = (fs.read(LUA) or ""):gsub('require "common.metrics_experts"',
    'assert(load(fs.read("' .. S.rel .. '/metrics_experts_mutant.lua"), "mutant"))()', 1)
fs.write(S.rel .. "/driver-mutant.lua", drv)
e9.TILLANDSIAS_EXPERT_USAGE_WINDOW_BYTES = "200"
local _, l11 = both(e9, nil, S.rel .. "/driver-mutant.lua")
T:arm("11 MUTANT without the window the cap is ignored (arm 9 catches it)",
    n == 1 and l11 ~= "" and not l11:find("window=", 1, true) and l11:find("calls=12 ", 1, true) ~= nil, "replaced=" .. n .. " " .. l11)

T:finish()
