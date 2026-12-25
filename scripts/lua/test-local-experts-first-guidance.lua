#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2886-b77f, spec:forge-environment-discoverability
--
-- test-local-experts-first-guidance.lua — operator direction 2026-12-16: the
-- Local Experts are the fastest way to build context, agents AND sub-agents ask
-- them first, and a parent tells a sub-agent "ask the Local Experts for <X>"
-- instead of passing its whole context down. Measured from the lane logs.
--
--   1 SURFACES  the line is in the forge guidance (every harness), both forge
--               quick intros, the in-forge-delegation methodology, and every
--               opencode agent prompt that has one
--   2 METRIC    expert-queries-per-turn.lua over synthetic logs: only
--               forge-plan expert tools count (not other forge-plan tools, not
--               another server's same-named tool); experts-lane decisions are
--               not turns
--   3 UNMEASURED no usage log, and no turns, are could-not-run, never 0.00
--
-- Verdict: ok:local-experts-first-guidance:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("local-experts-first-guidance")
local ROOT = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then T:skip("no-plan-binary") end
local LINE = "ask the Local Experts for <X>"

-- 1
local missing = {}
local function need(path, body)
    if not (body or fs.read(path)):find(LINE, 1, true) then missing[#missing + 1] = path end
end
need("images/default/config-overlay/mcp/forge-agent-guidance.md")
need("images/default/config-overlay/opencode/instructions/forge-quick-intro.md", fs.read("images/default/config-overlay/opencode/instructions/forge-quick-intro.md"):gsub("ask\nthe Local", "ask the Local"))
need("skills/forge-quick-intro/SKILL.md")
need("methodology/in-forge-delegation.yaml", fs.read("methodology/in-forge-delegation.yaml"):gsub("Local\n%s+Experts", "Local Experts"):gsub('"', ""))
local cfg = json.parse(fs.read("images/default/config-overlay/opencode/config.json"))
local agents = 0
for name, a in pairs(cfg.agent or {}) do
    if type(a.prompt) == "string" and a.prompt ~= "" then
        agents = agents + 1
        if not a.prompt:find(LINE, 1, true) then missing[#missing + 1] = "opencode agent " .. name end
    end
end
table.sort(missing)
T:arm("1 SURFACES guidance, intros, methodology and " .. agents .. " agent prompts carry the line",
    #missing == 0 and agents > 0, "missing=" .. table.concat(missing, "; "))

-- 2
local d = T:scratch("logs")
local function rec(server, tool) return json.encode({ ts = "2026-12-16T00:00:00Z", server = server, tool = tool, outcome = "answered" }) end
fs.write(d.rel .. "/usage.jsonl", table.concat({
    rec("forge-plan", "experts_retrieve"), rec("forge-plan", "experts_retrieve"), rec("forge-plan", "experts_retrieve"),
    rec("forge-plan", "spec_answer"), rec("forge-plan", "methodology_ask"), rec("forge-plan", "expert_capability"),
    rec("forge-plan", "plan_next"), rec("forge-plan", "plan_status"), rec("project-info", "experts_retrieve"),
    "not json",
}, "\n") .. "\n")
local function dec(lane) return json.encode({ v = 1, kind = "router.decision", lane = lane }) end
fs.write(d.rel .. "/decisions.jsonl", table.concat({ dec("chat"), dec("chat"), dec("delegate"), dec("chat"), dec("experts"), dec("experts") }, "\n") .. "\n")
local function run(e)
    local r = T:run{ PB, "script", "run", "scripts/lua/expert-queries-per-turn.lua", cwd = ROOT, env = e }
    local l = text.lines(text.trim(r.stdout or ""))
    return l[#l] or ""
end
local got = run({ EQPT_USAGE_LOG = d.abs .. "/usage.jsonl", EQPT_DECISION_LOG = d.abs .. "/decisions.jsonl" })
local fixed = run({ EQPT_USAGE_LOG = d.abs .. "/usage.jsonl", EQPT_TURNS = "3" })
T:arm("2 METRIC 6 expert queries over 4 turns = 1.50; Claude lane via EQPT_TURNS",
    got == "ok:expert-queries-per-turn:1.50 queries=6 turns=4 by_tool=expert_capability=1,experts_retrieve=3,methodology_ask=1,spec_answer=1"
        and fixed:find("^ok:expert%-queries%-per%-turn:2%.00 queries=6 turns=3 ") ~= nil,
    "got=" .. got .. " fixed=" .. fixed)

-- 3
fs.write(d.rel .. "/none.jsonl", dec("experts") .. "\n")
local nolog = run({ EQPT_USAGE_LOG = d.abs .. "/absent.jsonl", EQPT_TURNS = "3" })
local noturn = run({ EQPT_USAGE_LOG = d.abs .. "/usage.jsonl", EQPT_DECISION_LOG = d.abs .. "/none.jsonl" })
T:arm("3 UNMEASURED no usage log / no turns are unmeasured",
    nolog:find("^could%-not%-run:expert%-queries%-per%-turn:no%-usage%-log") ~= nil
        and noturn == "could-not-run:expert-queries-per-turn:no-turns",
    "nolog=" .. nolog .. " noturn=" .. noturn)

T:finish()
