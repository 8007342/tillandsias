#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:3073-mlsr, spec:local-web-preview
--
-- test-mathlib-search-tool.lua — macuahuitl-fedora 2026-12-23, operator-approved:
-- a Lean forge ran the project's lean-search service (lemma-finder, 7701, with
-- its lean-finder layer on 7702) but no agent could ask it, so agents grepped
-- .lake/packages/mathlib. The forge-plan MCP now has mathlib_search over
-- `tillandsias-plan mathlib-search`. The hits path (ranked names, the
-- lean-finder layer, goal trials) is pinned by the Rust tests
-- (mathlib_tier_tests.rs, 3073-mlsr); this pins the surface an agent meets.
--
--   1 LISTED   tools/list has mathlib_search, its modes, k 1..100 and goal,
--              and the description starts with what it does, carrying no draft
--              marker or order id
--   2 NO-MATH  in a project that pins no Mathlib: status no-mathlib, nothing asked
--   3 DOWN     in a Mathlib project with no service: status not-running, and the
--              remedy names the lean-search service
--   4 REFUSE   a bad mode or k is a typed unsupported: naming the field
--   5 CLI      the binary reports the mathlib-search capability, and a bad
--              --mode is exit 2 with its usage line
-- Red before 3073-mlsr: there is no such tool (arm 1).
--
-- Verdict: ok:mathlib-search-tool:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("mathlib-search-tool")
local ROOT = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then T:skip("no-plan-binary") end
local SERVER = ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh"

local function mcp(calls, project)
    local lines = { '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"fixture","version":"1"}}}' }
    for _, c in ipairs(calls) do lines[#lines + 1] = json.encode(c) end
    local r = T:run{ fixture.posix_shell(), SERVER, cwd = ROOT, timeout_ms = 120000, stdin = table.concat(lines, "\n") .. "\n",
        env = { TILLANDSIAS_PLAN_BIN = PB, TILLANDSIAS_REPO_ROOT = project or ROOT,
            -- port 1: nothing listens, so a Mathlib project's service is "not running".
            TILLANDSIAS_MATHLIB_SEARCH_ADDR = "127.0.0.1:1" } }
    local by = {}
    for _, l in ipairs(text.lines(r.stdout or "")) do
        local ok, d = pcall(json.parse, l)
        if ok and type(d) == "table" and d.id then by[d.id] = d end
    end
    return by
end
local function call(id, args)
    return { jsonrpc = "2.0", id = id, method = "tools/call", params = { name = "mathlib_search", arguments = args } }
end
local function body(by, id)
    local c = by[id] and by[id].result and by[id].result.content
    local raw = c and c[1] and c[1].text or ""
    local ok, v = pcall(json.parse, raw)
    return (ok and type(v) == "table") and v or {}, raw
end

-- 1
local by = mcp({ { jsonrpc = "2.0", id = 2, method = "tools/list" } })
local tool
for _, t in ipairs((by[2] and by[2].result and by[2].result.tools) or {}) do
    if t.name == "mathlib_search" then tool = t end
end
local p = tool and tool.inputSchema and tool.inputSchema.properties or {}
local modes = p.mode and p.mode.enum or {}
table.sort(modes)
local schema_ok = table.concat(modes, ",") == "hybrid,name,text,vector" and type(p.query) == "table"
    and type(p.goal) == "table" and type(p.k) == "table" and p.k.minimum == 1 and p.k.maximum == 100
local desc = tool and tool.description or ""
T:arm("1 LISTED mathlib_search is listed with its modes, k and goal, its text clean of draft markers and order ids",
    schema_ok and desc:find("^SEARCH MATHLIB") ~= nil and desc:find("lean-finder", 1, true) ~= nil
        and not desc:find("DRAFT", 1, true) and not desc:find("%d%d%d%d%-%l%l%l%l"),
    "tool=" .. tostring(tool ~= nil) .. " schema=" .. tostring(schema_ok))

-- 2
by = mcp({ call(3, { query = "sum of two squares iff" }) })
local v3, raw3 = body(by, 3)
T:arm("2 NO-MATH a project without Mathlib is told so", v3.status == "no-mathlib", raw3)

-- 3
local proj = T:scratch("lean")
fs.write(proj.rel .. "/lake-manifest.json",
    '{"version":"1.1.0","packages":[{"name":"mathlib","rev":"58f6e1abecd1dd1ec62c854c5c1d0aa266502bcf"}]}')
by = mcp({ call(4, { query = "sum of two squares iff" }) }, proj.abs)
local v4, raw4 = body(by, 4)
T:arm("3 DOWN a Mathlib project with no service is not-running, with the lean-search remedy",
    v4.status == "not-running" and tostring(v4.remedy or ""):find("lean-search", 1, true) ~= nil, raw4)

-- 4
by = mcp({ call(5, { query = "x", mode = "fuzzy" }), call(6, { query = "x", k = 500 }) }, proj.abs)
local v5, v6 = body(by, 5), body(by, 6)
T:arm("4 REFUSE a bad mode or k is a typed refusal naming the field",
    tostring(v5.answer or ""):find("^unsupported: mode must be") ~= nil
        and tostring(v6.answer or ""):find("^unsupported: k must be") ~= nil,
    tostring(v5.answer) .. " | " .. tostring(v6.answer))

-- 5
local caps = T:run{ PB, "capabilities", timeout_ms = 30000 }
local bad = T:run{ PB, "mathlib-search", "--mode", "fuzzy", "x", timeout_ms = 30000 }
T:arm("5 CLI the capability is reported and a bad --mode is a usage error",
    (caps.stdout or ""):find("\nmathlib%-search\n") ~= nil and bad.code == 2
        and (bad.stderr or ""):find("usage: tillandsias-plan mathlib-search", 1, true) ~= nil,
    "code=" .. tostring(bad.code))

T:finish{}
