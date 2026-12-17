#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2575-lmxd, order:920-pxg6, spec:inference-policy-router
--
-- test-local-models-experts-context.lua — Local Experts give the Local Models
-- coding agents targeted, grounded context (operator direction 2026-12-04).
-- Reads the OpenCode config overlay and the forge-plan MCP script:
--   1 SUBAGENT  lemon-experts is a subagent on the in-forge grounded experts
--               (tillandsias-experts/*), read-only (no write, edit, bash) and a
--               leaf (it may task nobody)
--   2 LOCAL     the experts provider is the in-forge loopback endpoint, so a
--               local agent calling it stays local (FORGE-ROUTER-3)
--   3 REACH     Router LemonadeLocal, lemon-router, lemon-delegate and
--               lemon-coder may task lemon-* (lemon-experts included); the
--               lemon-* prompts tell them to ask it before coding (the primary
--               keeps OpenCode's own system prompt)
--   4 TOOLS     lemon-coder and lemon-delegate have the forge-plan MCP's
--               grounded retrieval tools (spec_answer, methodology_ask) on
--   5 MCP       the forge-plan MCP is enabled and serves those two tools
-- Red before 2575-lmxd: arms 1, 3 and 4 fail.
--
-- Usage: tillandsias-plan script run scripts/lua/test-local-models-experts-context.lua
-- Verdict: ok:local-models-experts-context:5 arms | violation:local-models-experts-context:<n>-failed

local NAME = "local-models-experts-context"
local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or "" end
local ok, oc = pcall(json.parse, rd("images/default/config-overlay/opencode/config.json"))
if not ok or type(oc) ~= "table" then verdict.could_not_run(NAME, "config overlay is not JSON") end
local ag = oc.agent or {}

-- 1
local ex = ag["lemon-experts"] or {}
local t = ex.tools or {}
local task = ((ex.permission or {}).task) or {}
local leaf = task["*"] == "deny"
for k, v in pairs(task) do if k ~= "*" and v == "allow" then leaf = false end end
arm("1 SUBAGENT lemon-experts: subagent on tillandsias-experts, read-only, a leaf",
    ex.mode == "subagent" and tostring(ex.model or ""):match("^tillandsias%-experts/") ~= nil
        and t.write == false and t.edit == false and t.bash == false and leaf,
    json.encode(ex))

-- 2
local base = ((((oc.provider or {})["tillandsias-experts"] or {}).options) or {}).baseURL or ""
arm("2 LOCAL the experts endpoint is in-forge loopback", base:match("^http://127%.0%.0%.1:%d+/") ~= nil
    or base:match("^http://localhost:%d+/") ~= nil, base)

-- 3
local bad3 = {}
for _, n in ipairs({ "Router LemonadeLocal", "lemon-router", "lemon-delegate", "lemon-coder" }) do
    local a = ag[n] or {}
    local tk = ((a.permission or {}).task) or {}
    if tk["lemon-*"] ~= "allow" then bad3[#bad3 + 1] = n .. ":task" end
    if n ~= "Router LemonadeLocal" and not tostring(a.prompt or ""):find("lemon-experts", 1, true) then bad3[#bad3 + 1] = n .. ":prompt" end
end
arm("3 REACH the local agents may task lemon-experts and are told to ask it first", #bad3 == 0, table.concat(bad3, ","))

-- 4
local bad4 = {}
for _, n in ipairs({ "lemon-coder", "lemon-delegate" }) do
    local tl = (ag[n] or {}).tools or {}
    for _, tool in ipairs({ "forge-plan_spec_answer", "forge-plan_methodology_ask" }) do
        if tl[tool] ~= true then bad4[#bad4 + 1] = n .. ":" .. tool end
    end
end
arm("4 TOOLS lemon-coder and lemon-delegate have spec_answer and methodology_ask on", #bad4 == 0, table.concat(bad4, ","))

-- 5
local mcp = ((oc.mcp or {})["forge-plan"]) or {}
local sh = rd("images/default/config-overlay/mcp/forge-plan.sh")
arm("5 MCP forge-plan is enabled and serves spec_answer and methodology_ask",
    mcp.enabled == true and sh:find('"spec_answer")', 1, true) ~= nil and sh:find('"methodology_ask")', 1, true) ~= nil,
    json.encode(mcp))

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
