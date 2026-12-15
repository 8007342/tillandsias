#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2700-ph25, order:824-6qxh
-- @env PATH HOME
-- inputs: scripts/lua/apply-relabelled-561.lua scripts/refusal-calibration/results-relabelled-561-nomic.tsv scripts/refusal-calibration/results-wide-579-nomic.tsv lib/lua/common/
--
-- test-apply-relabelled-561.lua — hermetic fixture for
-- scripts/lua/apply-relabelled-561.lua (port of
-- scripts/refusal-calibration/apply-relabelled-561.sh). Synthetic baselines
-- live in scratch dirs named by RELABEL_DIR.
--
--   1 PROJECT   bands come from the baseline, absent questions are dropped,
--               blank-question rows skipped, the header kept
--   2 VERIFY    a wide file that projects onto its baseline reproduces it
--   3 MISMATCH  NEGATIVE: a baseline the projection cannot reproduce is blocked
--   4 NO-BASE   no baseline is blocked by name
--   5 USAGE     an unknown flag and a bare --in refuse (3); no --in is blocked
--   6 SHIPPED   the recorded nomic pair still verifies
--   7 MUTANT    a tool that keeps the measured band fails arm 1
--
-- Verdict: ok:apply-relabelled-561-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("apply-relabelled-561-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local SUBJECT = "scripts/lua/apply-relabelled-561.lua"
local H = "band\tcorpus\ttop1\ttop2\tmargin\tkind\tpath\tquestion"
local function row(b, q) return b .. "\tc\t0.5\t0.4\t0.1\tspec\tp.md\t" .. q end

local function dir(baseline, wide)
    local d = T:scratch()
    if baseline then fs.write(d.rel .. "/results-relabelled-561-nomic.tsv", table.concat(baseline, "\n") .. "\n") end
    if wide then fs.write(d.rel .. "/results-wide-579-nomic.tsv", table.concat(wide, "\n") .. "\n") end
    return d
end
local function run(d, args, subject)
    local argv = { PLAN, "script", "run", subject or SUBJECT, "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    argv.env_unset = { "TILLANDSIAS_*", "RELABEL_DIR" }
    argv.env = d and { RELABEL_DIR = d.rel } or nil
    argv.timeout_ms = 30000
    local r = T:run(argv)
    local out = text.trim(r.stdout or "")
    local lines = text.lines(out)
    return lines[#lines] or "", r.code, out
end

local BASE = { H, row("in", "q1"), row("near", "q2"), "" }
local WIDE = { H, row("near", "q1"), row("near", "q2"), row("far", "q3-dropped"), row("in", "") }
local WANT = H .. "\n" .. row("in", "q1") .. "\n" .. row("near", "q2") .. "\n"

-- 1
local d = dir(BASE, WIDE)
local v, c = run(d, { "--in", d.rel .. "/results-wide-579-nomic.tsv", "--out", d.rel .. "/out.tsv" })
local got = fs.read(d.rel .. "/out.tsv") or ""
T:arm("1 PROJECT relabels from the baseline and drops absent questions",
    c == 0 and v == "ok:relabelled:4:2:1" and got == WANT, v .. " | " .. got)

-- 2
v, c = run(d, { "--verify" })
T:arm("2 VERIFY a consistent pair reproduces the baseline", c == 0 and v == "ok:relabel-verify:reproduces-baseline", v)

-- 3
local d3 = dir({ H, row("in", "q1"), row("far", "q2") }, { H, row("near", "q1"), row("near", "q2"), row("in", "q9") })
local d3b = dir({ H, row("in", "q1") }, { H, row("in", "q1") })
fs.write(d3b.rel .. "/results-relabelled-561-nomic.tsv", H .. "\n" .. row("in", "q1") .. "\n" .. row("in", "q1") .. "\n")
local v3, c3 = run(d3, { "--verify" })
local v3b, c3b = run(d3b, { "--verify" })
T:arm("3 MISMATCH a baseline the projection cannot reproduce is blocked",
    c3 == 0 and c3b == 1 and v3b == "blocked:relabel:verify-mismatch", v3 .. " | " .. v3b)

-- 4
v, c = run(dir(nil, WIDE), { "--verify" })
T:arm("4 NO-BASE is blocked by name", c == 1 and v == "blocked:relabel:no-baseline", v)

-- 5
local va, ca = run(d, { "--bogus" })
local vb, cb = run(d, { "--in" })
local vc, cc = run(d, { "--out", d.rel .. "/o.tsv" })
T:arm("5 USAGE unknown flag and bare --in refuse; no --in is blocked",
    ca == 3 and va == "refused:relabel:usage:--bogus" and cb == 3 and vb:find("^refused:relabel:usage:%-%-in") ~= nil
        and cc == 1 and vc == "blocked:relabel:no-input", va .. " | " .. vb .. " | " .. vc)

-- 6
v, c = run(nil, { "--verify" })
T:arm("6 SHIPPED the recorded nomic pair still verifies", c == 0 and v == "ok:relabel-verify:reproduces-baseline", v)

-- 7
local src = fs.read(SUBJECT) or ""
local mut = src:gsub("f%[1%] = band%[f%[8%]%]", "f[1] = f[1]", 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/relabel.lua", mut)
local dm = dir(BASE, WIDE)
v, c = run(dm, { "--in", dm.rel .. "/results-wide-579-nomic.tsv", "--out", dm.rel .. "/out.tsv" }, M.rel .. "/relabel.lua")
local mgot = fs.read(dm.rel .. "/out.tsv") or ""
T:arm("7 MUTANT a tool that keeps the measured band fails arm 1", mut ~= src and c == 0 and mgot ~= WANT, v)

T:finish()
