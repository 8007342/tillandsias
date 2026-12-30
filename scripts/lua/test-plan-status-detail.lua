#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1386-xht9, spec:forge-environment-discoverability
-- inputs: crates/tillandsias-plan/src/main.rs images/default/config-overlay/mcp/forge-plan.sh
--
-- test-plan-status-detail.lua — `tillandsias-plan status <ref> --detail` (and the MCP tool
-- plan_status with detail=true) print the fields a CLAIMER must read first, and the bare
-- status line stays the three fields scripts parse.
--
-- WHY (1386-xht9). `status` printed only order, status and slug, so the read every claim begins
-- with (a row's unscoreable, owned files, closure, the live next_action) went to the fragment
-- file and was logged "not exposed". The subject row is 1254-fdsu, the one this was filed from;
-- it is completed, so its fields are stable.
--
--   1 DETAIL   --detail prints the status line, then title / owned_files / unscoreable /
--              verifiable_closure / exit_criteria / next_action sections and the newest events,
--              with 1254-fdsu's real unscoreable text (the row's pre-fix falsifier: it was absent)
--   2 BARE     the bare `status` line is unchanged: exactly three tab-separated fields
--   3 MCP      plan_status with detail=true returns the same text as the CLI; without it, the bare
--              line; and tools/list advertises the detail argument
--   4 UNKNOWN  --detail on a reference that matches nothing exits 1 naming it, prints no detail
--
-- Usage: tillandsias-plan script run scripts/lua/test-plan-status-detail.lua
-- Verdict: ok:plan-status-detail:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("plan-status-detail")
local SH, PLAN, ROOT = fixture.posix_shell(), fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:skip("no-plan-binary") end
local REF = "1254-fdsu"

local function plan(...)
    local r = proc.run{ argv = { PLAN, ... }, cwd = ROOT, env = { PATH = env.get("PATH"), HOME = env.get("HOME") },
        env_unset = { "TILLANDSIAS_*", "GIT_*" }, timeout_ms = 60000 }
    return r.code, r.stdout or "", r.stderr or "", r.status
end

local c, d, e, st = plan("status", REF, "--detail")
local want = { "\ntitle:\n", "\nowned_files:\n", "\nunscoreable:\n", "\nverifiable_closure:", "\nexit_criteria:", "\nnext_action:", "\nevents (newest " }
local missing = {}
for _, w in ipairs(want) do if not text.contains(d, w) then missing[#missing + 1] = (w:gsub("\n", "")) end end
T:arm("1 DETAIL --detail prints every claim section and the row's real unscoreable",
    st == "exited" and c == 0 and #missing == 0 and text.contains(d, "needs-a-comma-locale-host-or-an-injected-one")
        and text.starts_with(d, REF .. "\t"),
    "rc=" .. tostring(c) .. " missing=[" .. table.concat(missing, ",") .. "] " .. d:sub(1, 300) .. e:sub(1, 200))

local bc, b = plan("status", REF)
local first = text.trim(b):match("^([^\n]*)") or ""
local _, tabs = first:gsub("\t", "")
T:arm("2 BARE the plain status line is unchanged: three tab-separated fields, no detail sections",
    bc == 0 and tabs == 2 and not text.contains(b, "unscoreable:") and text.trim(b) == first, "[" .. b:sub(1, 300) .. "]")

local function mcp(arguments)
    local m = proc.run{ argv = { SH, ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh" }, cwd = ROOT,
        env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_PLAN_INDEX = ROOT .. "/plan/index.yaml" },
        stdin = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}\n{"jsonrpc":"2.0","id":2,"method":"tools/list"}\n'
            .. '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"plan_status","arguments":' .. arguments .. '}}\n' }
    local said, advertised = nil, false
    for l in (m.stdout or ""):gmatch("[^\r\n]+") do
        local ok, j = pcall(json.parse, l)
        if ok and j.id == 2 and j.result then
            for _, t in ipairs(j.result.tools or {}) do
                if t.name == "plan_status" and t.inputSchema and t.inputSchema.properties and t.inputSchema.properties.detail then advertised = true end
            end
        elseif ok and j.id == 3 and j.result and j.result.content then said = j.result.content[1].text end
    end
    return said, advertised, (m.stderr or "")
end
local said, adv, merr = mcp('{"reference":"' .. REF .. '","detail":true}')
local said_bare = mcp('{"reference":"' .. REF .. '"}')
T:arm("3 MCP plan_status detail=true returns the CLI's detail text, bare without it, and advertises the argument",
    adv and said ~= nil and text.trim(said) == text.trim(d) and said_bare ~= nil and text.trim(said_bare) == first,
    "advertised=" .. tostring(adv) .. " detail=[" .. tostring(said):sub(1, 160) .. "] bare=[" .. tostring(said_bare):sub(1, 120) .. "] " .. merr:sub(1, 200))

local uc, uo, ue = plan("status", "0000-nope", "--detail")
T:arm("4 UNKNOWN --detail on a reference that matches nothing exits 1, naming it, with no detail printed",
    uc == 1 and uo == "" and text.contains(ue, "0000-nope"), "rc=" .. tostring(uc) .. " out=[" .. uo:sub(1, 120) .. "] err=[" .. ue:sub(1, 160) .. "]")
T:finish()
