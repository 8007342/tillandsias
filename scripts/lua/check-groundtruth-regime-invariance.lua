-- preflight: gate-only-decider — its live regime synthesises one answer per run (plan-current-direction-bootstrap-question, ~4 s on lenovinha 2026-09-30, 0.1 s with inference down); capping synthesis would blind it to rendering flips (1518-8p5k)
-- @trace order:928-qm8k, order:920-pxg6, order:764-p9w7, order:1500-gu5r, order:2673-9z7b
-- @env PATH HOME XDG_CACHE_HOME FORGE_SPEC_INDEX_DIR FORGE_SPEC_INDEX_ROOT PROJECT_ROOT TILLANDSIAS_PLAN_BIN TILLANDSIAS_GROUNDTRUTH_DIR TILLANDSIAS_SPEC_INDEX_DIR TILLANDSIAS_INFERENCE_ENDPOINT TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_SPEC_EXPERT_ENDPOINT
--
-- check-groundtruth-regime-invariance.lua — would this case grade differently
-- on a host whose inference is up? PORTED from the .sh of the same name, same
-- grammar, exits and wording; the measured history (928-qm8k: one Direction
-- case, three renderings, three hosts, 24 hours; 17 of 18 prose cases
-- byte-identical across regimes; 1500-gu5r: 6.4 s serial on yoga) is in
-- `git log -p -- scripts/check-groundtruth-regime-invariance.sh`.
--
-- A groundtruth case that asserts on ANSWER PROSE can have a verdict that
-- depends on the host's ambient synthesis regime; the tell is an assertion that
-- would break if the answer got BETTER. This is not a prose ban: it grades the
-- corpus under both regimes and refuses when a VERDICT moves (wording may).
--
-- GRAMMAR (exactly one line):
--   ok:groundtruth-regime-invariant:<n>-cases
--   violation:groundtruth-regime-dependent:<csv-of-case-ids>
--   unavailable:<reason>
-- Exit 0 invariant, 1 divergence (only with --strict; advisory otherwise),
-- 2 could not determine.
--
-- Seams: TILLANDSIAS_GROUNDTRUTH_DIR, TILLANDSIAS_PLAN_BIN.

local fixture = require "common.fixture"
local ROOT = fixture.repo_root()
local STRICT = arg and arg[1] == "--strict"
local G = env.get("TILLANDSIAS_GROUNDTRUTH_DIR")
if G == nil or G == "" then G = ROOT .. "/openspec/litmus-tests/groundtruth" end

local PLAN = env.get("TILLANDSIAS_PLAN_BIN") or ""
if PLAN == "" then PLAN = fixture.plan_binary() end
if PLAN == "" then verdict.emit("unavailable:no-runnable-plan-binary", 2) end

-- The set list is the .sh's top-level "$G"/*.yaml. ls, not fs.list: the seam
-- may name a directory outside the repo, and fs.list recurses.
local ls = proc.run{ argv = { "ls", "-1", G }, timeout_ms = 30000 }
if ls.code ~= 0 then verdict.emit("unavailable:groundtruth-dir-unreadable", 2) end
local sets = {}
for _, f in ipairs(text.lines(ls.stdout or "")) do if f:match("%.yaml$") then sets[#sets + 1] = f end end
table.sort(sets)

-- The LIVE regime is the caller's own; the runner scrubs the env, so forward the
-- names grade reads (2168-634p). The DEAD regime points every inference and
-- embedding endpoint at a closed port. Not "unset": unset can fall back to a
-- reachable default, which would make the two runs one regime and this vacuous.
local LIVE = {}
for _, k in ipairs({ "PATH", "HOME", "XDG_CACHE_HOME", "FORGE_SPEC_INDEX_DIR", "FORGE_SPEC_INDEX_ROOT", "PROJECT_ROOT",
    "TILLANDSIAS_SPEC_INDEX_DIR", "TILLANDSIAS_INFERENCE_ENDPOINT", "TILLANDSIAS_EMBED_ENDPOINT",
    "TILLANDSIAS_SPEC_EXPERT_ENDPOINT" }) do
    local v = env.get(k)
    if v then LIVE[k] = v end
end
local DEAD = {}
for k, v in pairs(LIVE) do DEAD[k] = v end
DEAD.TILLANDSIAS_INFERENCE_ENDPOINT = "http://127.0.0.1:1"
DEAD.TILLANDSIAS_EMBED_ENDPOINT = "http://127.0.0.1:1/v1"
DEAD.TILLANDSIAS_SPEC_EXPERT_ENDPOINT = "http://127.0.0.1:1/v1"

-- ORDER 1500-gu5r: GRADE CONCURRENTLY, COMPARE IN ORDER. Every (set, regime)
-- grade is independent; all are in flight at once and read back in set order.
local runs = {}
for i, s in ipairs(sets) do
    runs[i] = {}
    for _, regime in ipairs({ "live", "dead" }) do
        runs[i][regime] = proc.spawn{ argv = { PLAN, "grade", G .. "/" .. s }, cwd = ROOT,
            env = regime == "live" and LIVE or DEAD, timeout_ms = 600000 }
    end
end
local out_of = {}
for i = 1, #sets do
    out_of[i] = {}
    for _, regime in ipairs({ "live", "dead" }) do out_of[i][regime] = runs[i][regime]:wait().stdout or "" end
end

-- FAIL CLOSED ON AN INCOMPLETE GRADE (coordinator, 2026-09-29). `groundtruth-result:`
-- is printed only by a grade that RAN TO COMPLETION; grade's exit status is its
-- FAIL count, so it cannot tell a killed run from two failed cases.
for i, s in ipairs(sets) do
    for _, regime in ipairs({ "live", "dead" }) do
        local done = false
        for _, l in ipairs(text.lines(out_of[i][regime])) do
            if l:sub(1, 20) == "groundtruth-result: " then done = true; break end
        end
        if not done then
            log.raw("[check-groundtruth-regime-invariance] the " .. regime .. " grade of " .. s .. " did not run to completion (no groundtruth-result line): it was killed, crashed or refused its input, so this check cannot vouch for that set in that regime. Nothing was compared.")
            verdict.emit("unavailable:grade-incomplete:" .. s .. ":" .. regime, 2)
        end
    end
end

-- verdicts: the PASS/FAIL lines reduced to "<VERDICT> <case>", as a set.
local function verdicts(raw)
    local t = {}
    for _, l in ipairs(text.lines(raw)) do
        local v, c = l:match("^(PASS)%s+(%S+)")
        if not v then v, c = l:match("^(FAIL)%s+(%S+)") end
        if v then t[v .. " " .. c] = c end
    end
    return t
end

-- A case whose VERDICT moves between regimes is the finding: the symmetric
-- difference of the two sets, by case id, sorted and de-duplicated per set.
local total, diverged = 0, {}
for i = 1, #sets do
    local live, dead = verdicts(out_of[i].live), verdicts(out_of[i].dead)
    local ids = {}
    for k, c in pairs(live) do total = total + 1; if not dead[k] then ids[c] = true end end
    for k, c in pairs(dead) do if not live[k] then ids[c] = true end end
    local sorted = {}
    for c in pairs(ids) do sorted[#sorted + 1] = c end
    table.sort(sorted)
    for _, c in ipairs(sorted) do diverged[#diverged + 1] = c end
end

if total == 0 then verdict.emit("unavailable:no-cases-graded", 2) end
if #diverged > 0 then
    log.raw("[check-groundtruth-regime-invariance] These cases grade DIFFERENTLY with inference up vs down, so their verdict is a property of the HOST rather than of the answer. The tell is an assertion that would break if the answer got BETTER — replace prose assertions with substance ones (confidence, citation kind/count, grading-time span_contains), which read the same on every host.")
    verdict.emit("violation:groundtruth-regime-dependent:" .. table.concat(diverged, ","), STRICT and 1 or 0)
end
verdict.emit("ok:groundtruth-regime-invariant:" .. total .. "-cases", 0)
