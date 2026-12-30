#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2886-v3eh, spec:forge-environment-discoverability
--
-- test-experts-retrieve-exact-mode.lua — operator direction 2026-12-16:
-- "exactly this one, full detail". experts_retrieve takes mode=exact|survey,
-- max_results and expand=section|chunk; exact answers ONE section in full or
-- ambiguous: with at most 3 names, never a long list. The selection itself is
-- pinned by the Rust tests (pipeline.rs exact_*); this pins the surfaces an
-- agent meets.
--
--   1 SCHEMA   tools/list: experts_retrieve advertises mode (survey|exact),
--              max_results (1..8) and expand (section|chunk), and its
--              description tells the agent when to use mode=exact
--   2 REFUSE   a bad mode, max_results or expand over MCP is a typed
--              unsupported: naming the field, never part of the question
--   3 CLI      the binary reports the experts-retrieve-exact capability and
--              refuses a bad --mode with exit 2 and its usage line
--
-- Verdict: ok:experts-retrieve-exact-mode:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("experts-retrieve-exact-mode")
local ROOT = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then T:skip("no-plan-binary") end
local SERVER = ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh"

local function mcp(calls)
    local lines = { '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"fixture","version":"1"}}}' }
    for _, c in ipairs(calls) do lines[#lines + 1] = json.encode(c) end
    local r = T:run{ fixture.posix_shell(), SERVER, cwd = ROOT, timeout_ms = 120000, stdin = table.concat(lines, "\n") .. "\n",
        env = { TILLANDSIAS_PLAN_BIN = PB } }
    local by = {}
    for _, l in ipairs(text.lines(r.stdout or "")) do
        local ok, d = pcall(json.parse, l)
        if ok and type(d) == "table" and d.id then by[d.id] = d end
    end
    return by
end

-- 1
local by = mcp({ { jsonrpc = "2.0", id = 2, method = "tools/list" } })
local tool
for _, t in ipairs((by[2] and by[2].result and by[2].result.tools) or {}) do
    if t.name == "experts_retrieve" then tool = t end
end
local p = tool and tool.inputSchema and tool.inputSchema.properties or {}
local function enum_is(prop, want)
    local e = prop and prop.enum
    if type(e) ~= "table" then return false end
    table.sort(e); table.sort(want)
    return table.concat(e, ",") == table.concat(want, ",")
end
local schema_ok = enum_is(p.mode, { "survey", "exact" }) and enum_is(p.expand, { "section", "chunk" })
    and type(p.max_results) == "table" and p.max_results.minimum == 1 and p.max_results.maximum == 8
local desc_ok = tool and type(tool.description) == "string" and tool.description:find("mode=exact", 1, true) ~= nil
    and tool.description:find("ambiguous", 1, true) ~= nil
T:arm("1 SCHEMA mode/max_results/expand advertised and described", schema_ok and desc_ok,
    "schema=" .. tostring(schema_ok) .. " desc=" .. tostring(desc_ok))

-- 2
local function call(id, args)
    return { jsonrpc = "2.0", id = id, method = "tools/call", params = { name = "experts_retrieve", arguments = args } }
end
local q = "where does the land queue decide a PR is too small for a train"
by = mcp({ call(3, { question = q, mode = "fuzzy" }), call(4, { question = q, max_results = 99 }), call(5, { question = q, expand = "file" }) })
local function answer(id)
    local c = by[id] and by[id].result and by[id].result.content
    local ok, env = pcall(json.parse, c and c[1] and c[1].text or "")
    return ok and type(env) == "table" and env.answer or ""
end
local a3, a4, a5 = answer(3), answer(4), answer(5)
T:arm("2 REFUSE bad mode, max_results and expand are typed refusals",
    a3:find("^unsupported: mode must be exact or survey") ~= nil
        and a4:find("^unsupported: max_results must be 1..8") ~= nil
        and a5:find("^unsupported: expand must be section or chunk") ~= nil,
    "mode=" .. a3 .. " | max=" .. a4 .. " | expand=" .. a5)

-- 3
local cap = T:run{ PB, "capabilities", cwd = ROOT }
local bad = T:run{ PB, "experts-retrieve", "--mode", "fuzzy", "q", cwd = ROOT }
local has_cap = false
for _, l in ipairs(text.lines(cap.stdout or "")) do if text.trim(l) == "experts-retrieve-exact" then has_cap = true end end
T:arm("3 CLI capability reported; bad --mode exits 2 with usage",
    has_cap and bad.code == 2 and (bad.stderr or ""):find("--mode exact|survey", 1, true) ~= nil,
    "cap=" .. tostring(has_cap) .. " rc=" .. tostring(bad.code))

T:finish()
