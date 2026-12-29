#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2685-8mn5
-- @env PATH HOME
-- inputs: scripts/lua/check-context-budget.lua openspec/groundtruth/context/ lib/lua/common/
--
-- test-context-budget.lua — hermetic fixture for scripts/lua/check-context-budget.lua.
-- Each arm is a scratch dump dir run through the real checker.
--
--   1 the shipped groundtruth passes and names its distance to the target
--   2 AT FLOOR a synthetic dump at the floor is ok with to-target=65600
--   3 GROWTH one char over the floor is a violation (red), exit 1
--   4 NEGATIVE a dump missing a provenance field refuses, exit 3
--   5 NEGATIVE a real dump without a body refuses
--   6 RECOUNT a real dump whose schema_chars matches its tools passes; a drifted one refuses
--   7 MUTANT a checker without the floor compare fails arm 3
--
-- Verdict: ok:context-budget-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("context-budget-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local SUBJECT = "scripts/lua/check-context-budget.lua"

local BUDGET = '{"floor_schema_chars": 95600, "target_schema_chars": 30000}'
local function prov(extra)
    local p = { host = "fx", release = "v0", profile = "fx-profile", date = "2026-12-08T00:00:00Z",
        meter_version = "fx", synthetic = true }
    for k, v in pairs(extra or {}) do p[k] = v end
    return p
end
local function dir(dumps, budget)
    local d = T:scratch()
    fs.write(d.rel .. "/budget.json", budget or BUDGET)
    for name, body in pairs(dumps) do fs.write(d.rel .. "/" .. name .. ".dump.json", json.encode(body)) end
    return d
end
local function run(d, subject)
    local r = T:run{ PLAN, "script", "run", subject or SUBJECT, env_unset = { "TILLANDSIAS_*" },
        env = { CONTEXT_BUDGET_DIR = d and d.abs or nil }, timeout_ms = 30000 }
    local out = text.trim(r.stdout or "")
    local lines = text.lines(out)
    return lines[#lines] or "", r.code, out
end

-- 1
local v, c = run(nil)
T:arm("1 the shipped groundtruth passes and names its distance",
    c == 0 and v:find("^ok:context%-budget:%d+%-dumps:max=%d+:floor=95600:to%-target=%d+$") ~= nil, v)

-- 2
v, c = run(dir{ a = { provenance = prov(), schema_chars = 95600, chars = 1 } })
T:arm("2 AT FLOOR is ok and reports to-target=65600",
    c == 0 and v == "ok:context-budget:1-dumps:max=95600:floor=95600:to-target=65600", v)

-- 3
local GROW = dir{ a = { provenance = prov(), schema_chars = 95600, chars = 1 },
                  b = { provenance = prov(), schema_chars = 95601, chars = 1 } }
v, c = run(GROW)
T:arm("3 GROWTH one char over the floor is red",
    c == 1 and v == "violation:context-budget:grew:b.dump.json:95601>floor=95600", v)

-- 4
local p = prov(); p.meter_version = nil
v, c = run(dir{ a = { provenance = p, schema_chars = 10 } })
T:arm("4 NEGATIVE missing provenance refuses",
    c == 3 and v == "refused:context-budget:no-provenance-meter_version:a.dump.json", v)

-- 5
v, c = run(dir{ a = { provenance = prov{ synthetic = false }, schema_chars = 10 } })
T:arm("5 NEGATIVE a real dump without a body refuses",
    c == 3 and v == "refused:context-budget:real-dump-without-body:a.dump.json", v)

-- 6
local tools = { { type = "function", ["function"] = { name = "read", description = "Read ñ file" } } }
local n = #json.encode(tools) - 1 -- one two-byte char counts as one UTF-16 unit
v, c = run(dir{ a = { provenance = prov{ synthetic = false }, schema_chars = n, body = { messages = {}, tools = tools } } })
local v2, c2 = run(dir{ a = { provenance = prov{ synthetic = false }, schema_chars = n + 7, body = { messages = {}, tools = tools } } })
T:arm("6 RECOUNT a matching real dump passes and a drifted one refuses",
    c == 0 and c2 == 3 and v2:find("^refused:context%-budget:recount%-drift:a%.dump%.json:") ~= nil, v .. " | " .. v2)

-- 7
local src = fs.read(SUBJECT) or ""
local mut = src:gsub("if n > FLOOR then", "if false then", 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/check.lua", mut)
v, c = run(GROW, M.rel .. "/check.lua")
T:arm("7 MUTANT a checker without the floor compare fails arm 3",
    mut ~= src and c == 0 and v:find("^ok:context%-budget:2%-dumps:max=95601:") ~= nil, v)

T:finish()
