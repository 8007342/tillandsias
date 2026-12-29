#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2699-7r59, order:821-73es
-- @env PATH HOME
-- inputs: scripts/lua/analyze-refusal-bands.lua scripts/refusal-calibration/results-wide-579-nomic.tsv lib/lua/common/
--
-- test-analyze-refusal-bands.lua — hermetic fixture for
-- scripts/lua/analyze-refusal-bands.lua (the port of
-- scripts/refusal-calibration/analyze-bands.sh). Each arm feeds a scratch TSV
-- through the real tool.
--
--   1 SEPARABLE an in-floor above the near-ceiling says YES with the gap
--   2 OVERLAP   NEGATIVE: an in-floor below the near-ceiling says NO
--   3 MARGIN    the margin bands are judged on column 5, not column 3
--   4 CORPUS    per-corpus rows come out sorted, each with its own verdict
--   5 SKIP      the header row and a blank-band row are not counted
--   6 REFUSE    no argument refuses (3); an unreadable path could-not-run (2)
--   7 SHIPPED   a recorded 579-row result still reads as a global overlap
--   8 MUTANT    a tool whose gap compare always passes fails arm 2
--
-- Verdict: ok:analyze-refusal-bands-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("analyze-refusal-bands-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local SUBJECT = "scripts/lua/analyze-refusal-bands.lua"
local HDR = "band\tcorpus\ttop1\ttop2\tmargin\n"

local function tsv(rows)
    local d = T:scratch()
    fs.write(d.rel .. "/b.tsv", HDR .. table.concat(rows, "\n") .. "\n")
    return d.abs .. "/b.tsv"
end
local function run(path, subject)
    local argv = { PLAN, "script", "run", subject or SUBJECT }
    if path then argv[#argv + 1] = "--"; argv[#argv + 1] = path end
    argv.env_unset = { "TILLANDSIAS_*" }; argv.timeout_ms = 30000
    local r = T:run(argv)
    local out = text.trim(r.stdout or "")
    local lines = text.lines(out)
    return lines[#lines] or "", r.code, out
end

-- 1
local SEP = tsv{ "in\ta\t0.80\t0.70\t0.10", "in\ta\t0.75\t0.70\t0.05", "near\ta\t0.60\t0.59\t0.01" }
local v, c, o = run(SEP)
T:arm("1 SEPARABLE says YES with the gap",
    c == 0 and v == "ok:refusal-bands:3-rows:global=separable:margin=separable"
        and text.contains(o, "SEPARABLE BY ONE GLOBAL THRESHOLD? YES — gap 0.1500 (any cutoff in (0.6000, 0.7500))"), v)

-- 2
local OVL = tsv{ "in\ta\t0.65\t0.60\t0.05", "near\ta\t0.70\t0.69\t0.01" }
v, c, o = run(OVL)
T:arm("2 OVERLAP says NO with the overlap",
    c == 0 and v == "ok:refusal-bands:2-rows:global=overlap:margin=separable"
        and text.contains(o, "NO — bands OVERLAP by 0.0500 (in-floor 0.6500 < near-ceiling 0.7000)"), v)

-- 3
v, c, o = run(tsv{ "in\ta\t0.90\t0.89\t0.01", "near\ta\t0.50\t0.40\t0.10" })
T:arm("3 MARGIN is judged on column 5",
    c == 0 and v:find(":global=separable:margin=overlap$") ~= nil
        and text.contains(o, "SEPARABLE BY MARGIN? NO — overlap 0.0900"), v)

-- 4
v, c, o = run(tsv{ "in\tzeta\t0.9\t0\t0", "near\tzeta\t0.5\t0\t0", "in\talpha\t0.5\t0\t0", "near\talpha\t0.6\t0\t0" })
local ia, iz = o:find("  alpha", 1, true), o:find("  zeta", 1, true)
T:arm("4 CORPUS rows are sorted with their own verdicts",
    c == 0 and ia and iz and ia < iz and text.contains(o, "OVERLAPS by 0.1000") and text.contains(o, "SEPARATES by 0.4000"), o)

-- 5
v, c = run(tsv{ "in\ta\t0.8\t0\t0", "\tskipped\t0.1\t0\t0", "near\ta\t0.6\t0\t0" })
T:arm("5 SKIP header and blank-band rows are not counted", c == 0 and v:find("^ok:refusal%-bands:2%-rows:") ~= nil, v)

-- 6
local v1, c1 = run(nil)
local v2, c2 = run("/nonexistent/fx-bands.tsv")
T:arm("6 REFUSE no argument is refused and an unreadable path could-not-run",
    c1 == 3 and v1 == "refused:refusal-bands:usage" and c2 == 2 and v2:find("^could%-not%-run:refusal%-bands:unreadable:") ~= nil,
    v1 .. " | " .. v2)

-- 7
v, c = run(fixture.repo_root() .. "/scripts/refusal-calibration/results-wide-579-nomic.tsv")
T:arm("7 SHIPPED the recorded 579-row result reads as a global overlap",
    c == 0 and v == "ok:refusal-bands:579-rows:global=overlap:margin=overlap", v)

-- 8
local src = fs.read(SUBJECT) or ""
local mut = src:gsub("if gap > 0 then", "if true then", 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/bands.lua", mut)
v, c = run(OVL, M.rel .. "/bands.lua")
T:arm("8 MUTANT a tool whose gap compare always passes fails arm 2",
    mut ~= src and c == 0 and v:find(":global=separable:") ~= nil, v)

T:finish()
