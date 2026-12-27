#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH TMPDIR
-- @trace order:2840-98m2, spec:forge-environment-discoverability
--
-- test-usage-log-refusal-class.lua — every unsupported or not-ready line in forge-expert-usage.jsonl
-- carries a `refusal` token from a CLOSED set, derived by mcp_refusal_class (mcp-usage-log.sh, the one
-- classifier). Drives one envelope per class through forge-plan.sh's REAL record_expert_call ->
-- mcp_log_usage, reads the token back, maps a planted unknown prefix to `other`, and asserts no question
-- or answer text reaches the line. The Rust CLI writer (log_cli_usage) logs no confidence, so it has no
-- refusal to classify.
--
-- Usage: tillandsias-plan script run scripts/lua/test-usage-log-refusal-class.lua
-- Verdict: ok:usage-log-refusal-class:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("usage-log-refusal-class")
local ROOT = fixture.repo_root()
local MCP = "images/default/config-overlay/mcp"
for _, f in ipairs{ "mcp-usage-log.sh", "forge-plan.sh" } do
    if not fs.exists(MCP .. "/" .. f) then T:refuse("subject-missing", f) end
end

-- class, confidence, answer text. Each answer carries the marker QSECRET so arm 9 can prove no answer
-- text reached the log; the source strings are the Rust/shell producers' own.
local CASES = {
    { "no-index", "unsupported", "unsupported: no rung of the spec-index resolution ladder names a usable index QSECRET" },
    { "not-ready", "not-ready", "not-ready:spec-index:building:128/4096 QSECRET" },
    { "out-of-coverage", "unsupported", "unsupported: nothing in the spec corpus is similar enough to this question (best score 0.10) QSECRET" },
    { "empty-domain", "unsupported", "unsupported: the index at /x holds no chunks in domain code QSECRET" },
    { "embed-unreachable", "unsupported", "unsupported: the embedding endpoint http://inference:8080/v1 did not answer for model m QSECRET" },
    { "embed-unreachable", "unsupported", "unsupported: no embedding pair — why: unreachable:embed-pair:none QSECRET" },
    { "timeout", "unsupported", "unsupported: the grounded pipeline produced no cited answer: synthesis timed out QSECRET" },
    { "stale-index", "unsupported", "unsupported: index is stale: 3 vectors for 4 chunks QSECRET" },
    { "other", "unsupported", "unsupported: zz-planted-unknown-prefix QSECRET" },
}

local d = T:scratch("w")
local LOG = d.abs .. "/usage.jsonl"
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local lines = { 'set -u', '. ' .. q(ROOT .. "/" .. MCP .. "/mcp-usage-log.sh"),
    -- the real record_expert_call, lifted verbatim from the server (sourcing the server would start its loop)
    'eval "$(sed -n \'/^record_expert_call() {$/,/^}$/p\' ' .. q(ROOT .. "/" .. MCP .. "/forge-plan.sh") .. ')"',
    'command -v record_expert_call >/dev/null || { echo no-writer; exit 3; }' }
for i, c in ipairs(CASES) do
    local env_json = '{"confidence":"' .. c[2] .. '","citations":[],"answer":"' .. c[3] .. '","question":"QUESTIONSECRET"}'
    lines[#lines + 1] = 'record_expert_call plan_answer ' .. q(env_json) .. ' 0'
end
lines[#lines + 1] = 'record_expert_call plan_answer ' .. q('{"confidence":"exact","citations":[{"p":"a"}],"answer":"QSECRET"}') .. ' 0'
lines[#lines + 1] = 'echo "agree=$MCP_REFUSAL_TOKENS"'
-- strict = false: record_expert_call's jq probes are written to fail soft (`|| echo`), not for pipefail.
local r = shell.run("refusal-writer", table.concat(lines, "\n") .. "\n", { cwd = ROOT, strict = false, timeout_ms = 30000,
    env = { PATH = env.get("PATH"), HOME = d.abs, TMPDIR = env.get("TMPDIR"), TILLANDSIAS_EXPERT_USAGE_LOG = LOG } })
local log = fs.exists(d.rel .. "/usage.jsonl") and fs.read(d.rel .. "/usage.jsonl") or ""
local got = {}
for l in log:gmatch("[^\n]+") do got[#got + 1] = l end
local why = "rc=" .. tostring(r.code) .. " " .. (r.stderr or ""):sub(1, 200) .. " log=" .. log:sub(1, 400)

T:arm("0 the real writer ran and appended one line per call", r.code == 0 and #got == #CASES + 1, why)
for i, c in ipairs(CASES) do
    T:arm(string.format("%d %s -> refusal:%s", i, c[3]:sub(1, 40), c[1]),
        text.contains(got[i] or "", '"refusal":"' .. c[1] .. '"') and text.contains(got[i] or "", '"confidence":"' .. c[2] .. '"'),
        got[i] or "<missing>")
end
T:arm("10 no question or answer text appears in any line", not text.contains(log, "SECRET") and not text.contains(log, "corpus")
    and not text.contains(log, "ladder"), log:sub(1, 400))
T:arm("11 an answered line carries no refusal field", got[#CASES + 1] ~= nil and not text.contains(got[#CASES + 1], "refusal"),
    got[#CASES + 1] or "<missing>")

-- The token set is CLOSED: the writer's list names exactly the classes this fixture covers, so a token
-- added on one side without the other turns red here.
local want = { ["no-index"] = 1, ["not-ready"] = 1, ["out-of-coverage"] = 1, ["empty-domain"] = 1,
    ["embed-unreachable"] = 1, ["timeout"] = 1, ["stale-index"] = 1, ["other"] = 1 }
local list = (r.stdout or ""):match("agree=([^\n]*)") or ""
local seen, n, extra = {}, 0, {}
for tok in list:gmatch("%S+") do
    n = n + 1; seen[tok] = true
    if not want[tok] then extra[#extra + 1] = tok end
end
local missing = {}
for k in pairs(want) do if not seen[k] then missing[#missing + 1] = k end end
T:arm("12 MCP_REFUSAL_TOKENS equals the closed set", n == 8 and #extra == 0 and #missing == 0,
    "list=" .. list .. " extra=" .. table.concat(extra, ",") .. " missing=" .. table.concat(missing, ","))

-- A free-text refusal argument can never reach the log: the writer coerces it to `other`.
local d2 = T:scratch("free")
local r2 = shell.run("refusal-free", '. ' .. q(ROOT .. "/" .. MCP .. "/mcp-usage-log.sh")
    .. '\nmcp_log_usage forge-plan plan_answer unsupported "" unsupported 0 "free text QSECRET"\n',
    { cwd = ROOT, strict = false, timeout_ms = 30000, env = { PATH = env.get("PATH"), HOME = d2.abs, TILLANDSIAS_EXPERT_USAGE_LOG = d2.abs .. "/u.jsonl" } })
local l2 = fs.exists(d2.rel .. "/u.jsonl") and fs.read(d2.rel .. "/u.jsonl") or ""
T:arm("13 a refusal value outside the set is written as other", text.contains(l2, '"refusal":"other"') and not text.contains(l2, "SECRET"),
    l2 .. " rc=" .. tostring(r2.code))

T:finish()
