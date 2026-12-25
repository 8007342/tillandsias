#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2886-b77f, spec:forge-environment-discoverability
-- @env EQPT_USAGE_LOG EQPT_DECISION_LOG EQPT_TURNS
-- @read-env EQPT_USAGE_LOG EQPT_DECISION_LOG
--
-- expert-queries-per-turn.lua — how often a forge lane asks the Local Experts,
-- from the lane's own logs (operator direction 2026-12-16: the Experts are the
-- fastest way to build context, so agents and sub-agents should ask them first).
--
--   queries  records in the MCP usage log (mcp-usage-log.sh; default
--            /tmp/forge-expert-usage.jsonl) whose server is forge-plan and
--            whose tool is experts_retrieve, spec_answer, methodology_ask or
--            expert_capability. Other servers and other forge-plan tools are
--            not expert queries.
--   turns    router.decision records in the router's decision file
--            (OPENCODE_ROUTER_DECISION_FILE), one per model turn, excluding
--            the experts lane (those are the Experts answering, not an agent
--            turn); or EQPT_TURNS=<n> for a lane with no router (Claude Code).
--
-- Verdict (one line, last):
--   ok:expert-queries-per-turn:<q/t, 2 places> queries=<q> turns=<t> by_tool=<tool>=<n>,...
--   could-not-run:expert-queries-per-turn:<why>   no usage log, or no turns
--
-- A missing usage log is could-not-run, never zero: telemetry that did not run
-- says nothing about whether the agent asked.

local EXPERT = { experts_retrieve = true, spec_answer = true, methodology_ask = true, expert_capability = true }

local function read_lines(path)
    if not path or path == "" then return nil end
    local ok, s = pcall(fs.read, path)
    if not ok then return nil end
    return text.lines(s)
end

local usage_path = env.get("EQPT_USAGE_LOG")
if not usage_path or usage_path == "" then usage_path = "/tmp/forge-expert-usage.jsonl" end
local usage = read_lines(usage_path)
if not usage then verdict.emit("could-not-run:expert-queries-per-turn:no-usage-log(" .. usage_path .. ")", 3) end

local q, by = 0, {}
for _, l in ipairs(usage) do
    local ok, r = pcall(json.parse, l)
    if ok and type(r) == "table" and r.server == "forge-plan" and EXPERT[r.tool] then
        q = q + 1
        by[r.tool] = (by[r.tool] or 0) + 1
    end
end

local t
local fixed = env.get("EQPT_TURNS")
if fixed and fixed ~= "" then
    t = tonumber(fixed)
    if not t or t ~= math.floor(t) or t < 0 then verdict.emit("could-not-run:expert-queries-per-turn:bad-EQPT_TURNS(" .. fixed .. ")", 2) end
else
    local dl = read_lines(env.get("EQPT_DECISION_LOG"))
    if not dl then verdict.emit("could-not-run:expert-queries-per-turn:no-turn-source (set EQPT_DECISION_LOG to the router decision file, or EQPT_TURNS)", 3) end
    t = 0
    for _, l in ipairs(dl) do
        local ok, r = pcall(json.parse, l)
        if ok and type(r) == "table" and r.kind == "router.decision" and r.lane ~= "experts" then t = t + 1 end
    end
end
if t == 0 then verdict.emit("could-not-run:expert-queries-per-turn:no-turns", 3) end

local tools = {}
for k in pairs(by) do tools[#tools + 1] = k end
table.sort(tools)
local parts = {}
for _, k in ipairs(tools) do parts[#parts + 1] = k .. "=" .. by[k] end
verdict.ok(string.format("expert-queries-per-turn:%.2f queries=%d turns=%d by_tool=%s", q / t, q, t,
    #parts > 0 and table.concat(parts, ",") or "-"))
