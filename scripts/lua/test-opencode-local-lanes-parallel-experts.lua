#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2865-tcvx, spec:inference-policy-router
-- Operator direction 2026-12-14: local lanes use small parallelism and ask the
-- Local Experts much more. Pins the forge's OpenCode overlay (DATA the agents
-- read as their system prompt), not prose:
--   1 forge-quick-intro.md comes right after the five stable onboarding
--     files (methodology.md stays instructions[0], spec forge-opencode-onboarding), about one page, and
--     names the flow (work/<order>, git push) and where to ask
--   2 every local working agent asks the experts before editing a file, before
--     choosing a rule and when unsure, with retrieve + capability tools enabled
--   3 the orchestrators fan out 2-4 task calls in the same message
--   4 the call graph is unchanged: lemon-experts never edits, local agents never
--     task a cloud agent
--
-- USAGE   tillandsias-plan script run scripts/lua/test-opencode-local-lanes-parallel-experts.lua
-- GRAMMAR ok:opencode-local-lanes-parallel-experts:<n> arms | violation:opencode-local-lanes-parallel-experts:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("opencode-local-lanes-parallel-experts")

local CFG = "images/default/config-overlay/opencode/config.json"
local INTRO = "images/default/config-overlay/opencode/instructions/forge-quick-intro.md"
local raw = fs.read(CFG) or T:refuse("no-config:" .. CFG)
local ok, cfg = pcall(json.parse, raw)
if not ok or type(cfg) ~= "table" then T:refuse("config-not-json:" .. CFG) end
local intro = fs.exists(INTRO) and (fs.read(INTRO) or "") or ""

local function has(s, needle) return type(s) == "string" and s:find(needle, 1, true) ~= nil end

-- 1 the onboarding page
local first = cfg.instructions and cfg.instructions[1] or ""
local sixth = cfg.instructions and cfg.instructions[6] or ""
T:arm("1a methodology.md stays first and forge-quick-intro.md is sixth, right after the five stable files", first:match("/methodology%.md$") ~= nil and sixth:match("/forge%-quick%-intro%.md$") ~= nil, first .. " | " .. sixth)
local lines = 0
for _ in (intro .. "\n"):gmatch("[^\n]*\n") do lines = lines + 1 end
T:arm("1b the intro exists and is about one page (<= 70 lines)", intro ~= "" and lines <= 70, "lines=" .. lines)
local missing = {}
for _, n in ipairs{ "work/<order>", "git push", "forge-plan_experts_retrieve", "forge-plan_expert_capability", "retry_after_s" } do
    if not has(intro, n) then missing[#missing + 1] = n end
end
T:arm("1c the intro names the flow and where to ask", #missing == 0, table.concat(missing, ","))

-- 2 the working agents ask the experts often
local agents = cfg.agent or {}
local WORKERS = { "Router LemonadeLocal", "lemon-delegate", "lemon-router", "lemon-coder" }
local ASK = { "BEFORE you edit each file", "BEFORE you choose a rule", "WHENEVER you are unsure", "forge-plan_expert_capability", "forge-plan_experts_retrieve" }
for _, name in ipairs(WORKERS) do
    local a = agents[name] or {}
    local gaps = {}
    for _, n in ipairs(ASK) do if not has(a.prompt, n) then gaps[#gaps + 1] = n end end
    local tools = a.tools or {}
    if tools["forge-plan_experts_retrieve"] ~= true then gaps[#gaps + 1] = "tool:experts_retrieve" end
    if tools["forge-plan_expert_capability"] ~= true then gaps[#gaps + 1] = "tool:expert_capability" end
    T:arm("2 " .. name .. " asks the experts before edits, rules and when unsure", #gaps == 0, table.concat(gaps, ","))
end

-- 3 the orchestrators fan out
for _, name in ipairs{ "Router LemonadeLocal", "lemon-delegate", "lemon-router" } do
    local p = (agents[name] or {}).prompt
    T:arm("3 " .. name .. " fans out 2-4 task calls in one message", has(p, "2-4") and has(p, "IN THE SAME MESSAGE"), tostring(p):sub(1, 200))
end

-- 4 the call graph and the read-only expert are unchanged
local ex = (agents["lemon-experts"] or {}).tools or {}
T:arm("4a lemon-experts still never writes, edits or runs bash", ex.write == false and ex.edit == false and ex.bash == false, json.encode(ex))
local leak = {}
for _, name in ipairs(WORKERS) do
    local task = (((agents[name] or {}).permission or {}).task) or {}
    if task["*"] ~= "deny" or task["cloud-*"] ~= nil then leak[#leak + 1] = name end
end
T:arm("4b no local agent may task a cloud agent", #leak == 0, table.concat(leak, ","))

T:finish()
