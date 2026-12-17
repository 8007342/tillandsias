#!/usr/bin/env -S tillandsias-plan script run
-- preflight: gate-only — runs scripts/cycle-metrics.sh's reporting path ~10 times, each a full ledger fold (the .sh measured 25 s uncapped on yoga 2026-09-29)
-- @env PATH HOME
-- @trace order:1119-6wn6, order:2150-vf2v, order:1437-gbwi
--
-- test-token-instrument.lua — the loop can say what a cycle spent in tokens, and which
-- repeated work keeps costing them. Ported from scripts/test-token-instrument.sh; same
-- arms in the same order, same summary line, plus a verdict token.
--
-- ATTESTED, NOT MEASURED. The harness reports token totals to the agent; nothing in this
-- repo can observe them. So the arms pin the LEDGER and the VIEWS (scriptable), never
-- the honesty of the input (not).
--
-- REGIME. Every arm drives the real scripts/cycle-metrics.sh against a scratch log in kit
-- scratch via TILLANDSIAS_TOKENS_LOG, so no arm reads or writes this host's metrics.
-- TILLANDSIAS_TIMING_LOG is pinned (a host with two timing logs refuses until one is
-- named), and so are TILLANDSIAS_EXPERT_USAGE_LOG, TILLANDSIAS_CYCLE_FLOW_LOG and
-- TILLANDSIAS_EXPERT_HEALTH_LOG (2150-vf2v: a 95 MB usage log made this 118 s, not 3 s;
-- check-cycle-metrics-fixtures-pin-logs.lua refuses a fixture that leaves one defaulted).
-- TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE=1 skips the groundtruth grader no arm reads (1437-gbwi).
--
-- The assertions keep the .sh's corrections: an ABSENCE is only asserted after the
-- positive it depends on exists (arms 3 and 5), because "X is absent" is trivially true
-- of a missing log or a missing line, and both arms once passed against the pre-fix script.
--
-- Usage: tillandsias-plan script run scripts/lua/test-token-instrument.lua
-- Verdict: token-instrument: <p> passed, <f> failed
--          then ok:token-instrument:<p> | violation:token-instrument:<f>

local fixture = require "common.fixture"
local T = fixture.new("token-instrument")
local ROOT = fixture.repo_root()
local CM = "scripts/cycle-metrics.sh"
local BASH = fixture.which("bash")
local PLAN_ABS = fixture.plan_binary()
if PLAN_ABS == "" then T:refuse("no-plan-binary", "metrics-emit needs a tillandsias-plan (2804-rvnj)") end
if not fixture.is_abs(PLAN_ABS) then PLAN_ABS = fixture.repo_root() .. "/" .. PLAN_ABS:gsub("^%./", "") end

local pass, fail = 0, 0
local function ok(s) out.line("ok:   " .. s); pass = pass + 1 end
local function bad(s) out.line("FAIL: " .. s); fail = fail + 1 end
local function finish()
    T:cleanup()
    out.line("token-instrument: " .. pass .. " passed, " .. fail .. " failed")
    if fail == 0 then verdict.emit("ok:token-instrument:" .. pass, 0) end
    verdict.emit("violation:token-instrument:" .. fail, 1)
end
if not fs.exists(CM) then bad(CM .. " is missing"); finish() end

local W = T:scratch()
local PIN = {}
for _, k in ipairs{ "TILLANDSIAS_EXPERT_USAGE_LOG", "TILLANDSIAS_CYCLE_FLOW_LOG", "TILLANDSIAS_EXPERT_HEALTH_LOG" } do
    fs.write(W.rel .. "/pinned-" .. k .. ".jsonl", "")
    PIN[k] = W.abs .. "/pinned-" .. k .. ".jsonl"
end
local LOG_REL, LOG = W.rel .. "/tokens.jsonl", W.abs .. "/tokens.jsonl"
fs.write(W.rel .. "/timing.jsonl", "")

local function env(extra)
    local e = {}
    for k, v in pairs(PIN) do e[k] = v end
    for k, v in pairs(extra) do e[k] = v end
    return e
end
local function emit(...)
    local argv = { PLAN_ABS, "metrics-emit", "tokens", ... }
    argv.cwd, argv.env, argv.timeout_ms = ROOT, env{ TILLANDSIAS_TOKENS_LOG = LOG }, 120000
    return T:run(argv).code
end
-- report(prefix): the first stdout line of the reporting path that starts with prefix.
local function report(prefix)
    local r = T:run{ BASH, CM, "--no-repo-scan", cwd = ROOT, timeout_ms = 300000,
        env = env{ TILLANDSIAS_TOKENS_LOG = LOG, TILLANDSIAS_TIMING_LOG = W.abs .. "/timing.jsonl",
            TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE = "1" } }
    for _, l in ipairs(text.lines(r.stdout or "")) do
        if l:sub(1, #prefix) == prefix then return l end
    end
    return ""
end
local function log_text() return fs.read(LOG_REL) or "" end
local function rows()
    local n = 0
    for _, l in ipairs(text.lines(log_text())) do if l ~= "" then n = n + 1 end end
    return n
end
local function has(s, ...)   -- every needle appears, in order
    local at = 1
    for _, n in ipairs{ ... } do
        local s1, e1 = s:find(n, at, true)
        if not s1 then return false end
        at = e1 + 1
    end
    return true
end
local function reset() T:run{ "rm", "-f", LOG } end

-- 1. source=absent BEFORE any record.
local o = report("tokens:")
if has(o, "source=absent") then ok("with no log, tokens: reads source=absent")
elseif o == "" then bad("no tokens: line is rendered at all")
else bad("with no log, tokens: did not say absent: " .. o) end

-- 2. A RECORD IS APPENDED AND RENDERED.
emit("host=h", "cycle=c1", "main_ctx=250000", "subagent_tokens=4480590", "agents=42", "by_model=opus:42", "label=recon")
if log_text() ~= "" then ok("--emit-tokens appends a record") else bad("--emit-tokens wrote nothing") end
o = report("tokens:")
if has(o, "subagent_tokens=4480590", "agents=42") then ok("tokens: renders the attested spend")
else bad("tokens: did not render the record: " .. o) end

-- 3. POISONED NUMERICS COERCE — positive first: the coerced row must exist.
emit("host=h", "cycle=bad", "subagent_tokens=abc", "agents=-5", "label=x")
local bad_row = ""
for _, l in ipairs(text.lines(log_text())) do if has(l, '"cycle":"bad"') then bad_row = l end end
if bad_row == "" then bad("the coerced row was never written, so nothing here is being tested")
elseif has(bad_row, '"subagent_tokens":abc') then bad("a non-numeric token count reached the log; the rolling average is now poisoned")
elseif has(bad_row, '"subagent_tokens":0,"agents":0') then ok("non-numeric counts coerce to 0 in a row that WAS written")
else bad("the coerced row has an unexpected shape: " .. bad_row) end

-- 4. REPLACE-ON-RETRY keyed host+cycle.
local before = rows()
emit("host=h", "cycle=c1", "main_ctx=260000", "subagent_tokens=4500000", "agents=43", "by_model=opus:43", "label=recon")
local after = rows()
if before == after and has(log_text(), "4500000") then ok("a retried cycle REPLACES its row (no double-count)")
else bad("retry appended instead of replacing (" .. before .. " -> " .. after .. " rows)") end

-- 5. token_recur ranks repeated labels, and only repeated ones.
reset()
emit("host=h", "cycle=r1", "subagent_tokens=100000", "agents=5", "label=refuter-fanout")
emit("host=h", "cycle=r2", "subagent_tokens=100000", "agents=5", "label=refuter-fanout")
emit("host=h", "cycle=r3", "subagent_tokens=900000", "agents=20", "label=commit-review")
emit("host=h", "cycle=r4", "subagent_tokens=900000", "agents=20", "label=commit-review")
emit("host=h", "cycle=r5", "subagent_tokens=4480590", "agents=42", "label=one-off-sweep")
o = report("token_recur:")
if has(o, "commit-review", "refuter-fanout") then ok("token_recur ranks repeated labels by total spend")
else bad("token_recur did not rank the repeated labels: " .. o) end
if o == "" then bad("no token_recur line at all, so the one-off exclusion is untested")
elseif has(o, "top3=-") then bad("token_recur ranked nothing, so the one-off exclusion is untested")
elseif has(o, "one-off-sweep") then bad("a single-run label was ranked as a recurrence; the largest one-off will always bury the genuinely repeated work")
else ok("a single-run label is NOT ranked while others ARE (a one-off is a cost, not a recurrence)") end

-- 5b. token_max surfaces what token_recur deliberately hides — the same record in one
--     view and not the other.
local o_recur, o_max = report("token_recur:"), report("token_max:")
if o_max == "" then bad("no token_max line at all — the largest single spend is invisible again")
elseif has(o_max, "tokens=4480590", "one-off-sweep") then ok("token_max surfaces the one-off with its label")
else bad("token_max did not surface the largest record: " .. o_max) end
if has(o_recur, "one-off-sweep") then bad("the one-off appears in BOTH views; token_recur has stopped excluding single runs")
else ok("the same one-off is absent from token_recur (two views, two questions)") end

-- 5c. A zero-spend label is not token-expensive, and token_max still names it.
reset()
emit("host=h", "cycle=z1", "subagent_tokens=0", "agents=0", "label=free-work")
emit("host=h", "cycle=z2", "subagent_tokens=0", "agents=0", "label=free-work")
o = report("token_recur:")
if has(o, "free-work") then bad("a label that spent ZERO tokens is ranked as token-expensive recurrence: " .. o)
elseif has(o, "top3=-") then ok("a zero-spend repeated label is not ranked as token-expensive")
else bad("unexpected token_recur for a zero-spend corpus: " .. o) end
o = report("token_max:")
if has(o, "label=free-work") then ok("token_max names the cycle even when every record spent 0")
elseif has(o, "label=-") then bad("token_max renders label=- on a NON-EMPTY log — indistinguishable from having no data at all: " .. o)
else bad("unexpected token_max on a zero-spend corpus: " .. o) end

-- 6. NEGATIVE CONTROL: a cycle that spawned nothing reports zeros and is not flagged.
reset()
emit("host=h", "cycle=solo", "main_ctx=120000", "subagent_tokens=0", "agents=0", "label=solo")
o = report("tokens:")
if has(o, "subagent_tokens=0", "agents=0") then ok("NEGATIVE CONTROL: a no-sub-agent cycle reports subagent_tokens=0 agents=0")
else bad("NEGATIVE CONTROL: a solo cycle did not report zeros: " .. o) end
o = report("token_recur:")
if has(o, "top3=-") then ok("NEGATIVE CONTROL: a solo cycle is not flagged by token_recur")
else bad("NEGATIVE CONTROL: a solo cycle was flagged as a token recurrence: " .. o) end

-- 6b. Per-cycle and cumulative are different fields.
reset()
emit("host=h", "cycle=cum", "main_ctx_cumulative=900000", "subagent_tokens=0", "agents=0", "label=solo")
o = report("tokens:")
if has(o, "main_ctx=0", "main_ctx_cumulative=900000") then ok("a cumulative attestation renders distinctly from a per-cycle one")
else bad("main_ctx and main_ctx_cumulative are not distinguishable in the line: " .. o) end

-- 7. The instrument cannot take down the cycle it measures: an unwritable log exits 0.
local r7 = T:run{ PLAN_ABS, "metrics-emit", "tokens", "host=h", "cycle=x", "subagent_tokens=1", cwd = ROOT, timeout_ms = 60000,
    env = env{ TILLANDSIAS_TOKENS_LOG = "/proc/cannot/exist/tokens.jsonl" } }
if r7.code == 0 then ok("an unwritable log still exits 0 (best-effort; an instrument must not break the cycle)")
else bad("--emit-tokens failed on an unwritable log — a metrics path can now take down a cycle") end

finish()
