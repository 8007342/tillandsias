#!/usr/bin/env -S tillandsias-plan script run
-- preflight: gate-only-decider — its live regime synthesises one answer per run (plan-current-direction-bootstrap-question, ~4 s on lenovinha 2026-09-30, 0.1 s with inference down); a host property, not a decider cost, so the push door names it instead of deadline-skipping it (1518-8p5k)
-- @trace order:928-qm8k, order:920-pxg6, order:764-p9w7, order:1500-gu5r, order:2801-j55b
-- @env TILLANDSIAS_GROUNDTRUTH_DIR TILLANDSIAS_SPEC_INDEX_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_INFERENCE_ENDPOINT TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_SPEC_EXPERT_ENDPOINT FORGE_SPEC_INDEX_DIR FORGE_SPEC_INDEX_ROOT PROJECT_ROOT XDG_CACHE_HOME
--
-- check-groundtruth-regime-invariance.lua — would this case grade differently on
-- a host whose inference is up? Ported from the .sh of the same name
-- (2801-j55b): same grammar, exit codes, stderr lines and concurrency.
--
-- THE DEFECT (928-qm8k, measured on yoga 2026-08-29): a groundtruth case that
-- asserts on ANSWER PROSE grades by the host's synthesis regime. Inference LIVE
-- said "The current Direction is: **forge agents local EXPERTS.**"; DEAD pasted
-- the raw "## Direction" section, so `answer_contains: "## Direction"` passed on
-- retrieval-only hosts and failed on synthesising ones (three hosts, 24 hours).
-- The tell is an assertion that would break if the answer got BETTER.
--
-- NOT A PROSE BAN: 17 of 18 prose-asserting cases grade byte-identically in both
-- regimes (deterministic renderer output). The property is INVARIANCE: grade the
-- corpus under both regimes and refuse when a VERDICT moves.
--
-- 1500-gu5r: every set's two grades run CONCURRENTLY (proc.spawn) and are
-- compared in set order. FAIL CLOSED: a grade without its `groundtruth-result:`
-- summary line was killed, crashed or refused its input, so nothing is compared.
--
--   ok:groundtruth-regime-invariant:<n>-cases                exit 0
--   violation:groundtruth-regime-dependent:<csv-of-case-ids>  exit 0 (1 with --strict)
--   unavailable:<reason>                                      exit 2
--
-- Seams: TILLANDSIAS_GROUNDTRUTH_DIR, TILLANDSIAS_PLAN_BIN.

local function envs(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local STRICT = false
for _, a in ipairs(arg or {}) do if a == "--strict" then STRICT = true end end

local cproc = require "common.proc"
local pr = cproc.run({ argv = { "pwd" }, timeout_ms = 5000 })
if pr.outcome ~= "ran" then verdict.emit("unavailable:no-working-directory", 2, "  why: " .. tostring(pr.why)) end
local ROOT = text.trim(pr.stdout or "")
local function abs(p) if p:sub(1, 1) == "/" or p:match("^%a:[/\\]") then return p end; return ROOT .. "/" .. p:gsub("^%./", "") end

-- The plan binary, in resolve_plan_binary's order: the caller's TILLANDSIAS_PLAN_BIN
-- first (a fixture plants a wrapper there), then the runner, then this checkout's build.
local PLAN = (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.named_plan_binary() or nil end)() or envs("TILLANDSIAS_SCRIPT_RUNNER_BIN")
if not PLAN and fs.exists("target/release/tillandsias-plan") then PLAN = "target/release/tillandsias-plan" end
if not PLAN then verdict.emit("unavailable:no-runnable-plan-binary", 2) end
PLAN = abs(PLAN)

local G = envs("TILLANDSIAS_GROUNDTRUTH_DIR") or "openspec/litmus-tests/groundtruth"
local sets = {}
local okl, listed = pcall(fs.list, G)
if not okl or type(listed) ~= "table" then verdict.emit("unavailable:groundtruth-dir-unreadable", 2) end
for _, f in ipairs(listed) do
    local b = f:match("([^/\\]+)$")
    if b and b:match("%.yaml$") then sets[#sets + 1] = b end
end
table.sort(sets)   -- the .sh's glob order: byte order

-- LIVE is the caller's regime; DEAD points every inference/embedding endpoint at a
-- CLOSED port. Not "unset": unset can fall back to a reachable default, which would
-- make the two runs one regime and the check vacuous. The names grade reads that the
-- runner scrubs (spec index, cache) are forwarded to BOTH, or live would grade from
-- a different index than the caller's (2168-634p).
local base = {}
for _, k in ipairs({ "TILLANDSIAS_INFERENCE_ENDPOINT", "TILLANDSIAS_EMBED_ENDPOINT", "TILLANDSIAS_SPEC_EXPERT_ENDPOINT",
    "FORGE_SPEC_INDEX_DIR", "FORGE_SPEC_INDEX_ROOT", "TILLANDSIAS_SPEC_INDEX_DIR", "PROJECT_ROOT", "XDG_CACHE_HOME" }) do
    base[k] = envs(k)
end
local function regime_env(dead)
    local e = {}
    for k, v in pairs(base) do e[k] = v end
    if dead then
        e.TILLANDSIAS_INFERENCE_ENDPOINT = "http://127.0.0.1:1"
        e.TILLANDSIAS_EMBED_ENDPOINT = "http://127.0.0.1:1/v1"
        e.TILLANDSIAS_SPEC_EXPERT_ENDPOINT = "http://127.0.0.1:1/v1"
    end
    return e
end

local handles = {}
for i, s in ipairs(sets) do
    local path = G .. "/" .. s
    handles[i] = {
        live = proc.spawn({ argv = { PLAN, "grade", path }, env = regime_env(false), timeout_ms = 600000 }),
        dead = proc.spawn({ argv = { PLAN, "grade", path }, env = regime_env(true), timeout_ms = 600000 }),
    }
end
local outs = {}
for i in ipairs(sets) do
    outs[i] = {}
    for _, rg in ipairs({ "live", "dead" }) do
        local h = handles[i][rg]
        local ok, r = pcall(function() return h:wait() end)
        outs[i][rg] = (ok and type(r) == "table" and r.stdout) or ""
    end
end

for i, s in ipairs(sets) do
    for _, rg in ipairs({ "live", "dead" }) do
        if not ("\n" .. outs[i][rg]):find("\ngroundtruth%-result: ") then
            verdict.emit("unavailable:grade-incomplete:" .. s .. ":" .. rg, 2,
                "[check-groundtruth-regime-invariance] the " .. rg .. " grade of " .. s .. " did not run to completion (no groundtruth-result line): it was killed, crashed or refused its input, so this check cannot vouch for that set in that regime. Nothing was compared.")
        end
    end
end

-- verdicts: the PASS/FAIL lines reduced to "<VERDICT> <case>", as a set
local function verdicts(s)
    local t = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do
        local v, c = l:match("^(PASS)%s+(%S+)")
        if not v then v, c = l:match("^(FAIL)%s+(%S+)") end
        if v then t[v .. " " .. c] = c end
    end
    return t
end

local total, diverged, seen = 0, {}, {}
for i in ipairs(sets) do
    local live, dead = verdicts(outs[i].live), verdicts(outs[i].dead)
    local moved = {}
    for k, c in pairs(live) do total = total + 1; if not dead[k] then moved[c] = true end end
    for k, c in pairs(dead) do if not live[k] then moved[c] = true end end
    local ids = {}
    for c in pairs(moved) do ids[#ids + 1] = c end
    table.sort(ids)
    for _, c in ipairs(ids) do diverged[#diverged + 1] = c end
end

if total == 0 then verdict.emit("unavailable:no-cases-graded", 2) end
if #diverged > 0 then
    verdict.emit("violation:groundtruth-regime-dependent:" .. table.concat(diverged, ","), STRICT and 1 or 0,
        "[check-groundtruth-regime-invariance] These cases grade DIFFERENTLY with inference up vs down, so their verdict is a property of the HOST rather than of the answer. The tell is an assertion that would break if the answer got BETTER — replace prose assertions with substance ones (confidence, citation kind/count, grading-time span_contains), which read the same on every host.")
end
verdict.emit("ok:groundtruth-regime-invariant:" .. total .. "-cases", 0)
