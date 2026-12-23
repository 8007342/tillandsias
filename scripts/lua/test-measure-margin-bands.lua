#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2699-7r59, order:1820-m2kq
-- @env PATH HOME
-- inputs: scripts/lua/measure-margin-bands.lua scripts/refusal-calibration/results-margin-561-nomic-20261023-macuahuitl.tsv lib/lua/common/
--
-- test-measure-margin-bands.lua — hermetic fixture for
-- scripts/lua/measure-margin-bands.lua (port of
-- scripts/refusal-calibration/measure-margin-bands.sh). Reduction arms use
-- --from-raw on scratch TSVs; the live-path arms stop at their preconditions
-- (no embed endpoint is ever contacted).
--
--   1 CONFUSION floor-only and current counts per band
--   2 WHY       refusing signals are counted per band, sorted
--   3 GRID      margin and lexical floors refuse on top of the floor verdict;
--               an absent signal abstains
--   4 SHIPPED   the recorded 561-row raw reduces to its known confusion
--   5 BLOCK     unknown flag, missing raw, no index dir, missing index
--   6 PLAN      a binary that does not run, and one without the arm, are
--               blocked by name before anything is embedded
--   7 MUTANT    a reducer whose grid ignores the margin fails arm 3
--
-- Verdict: ok:measure-margin-bands-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("measure-margin-bands-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local SUBJECT = "scripts/lua/measure-margin-bands.lua"
local H = "band\tcorpus\tbest\tmedian\tmargin\tlexical\tterms\tkind\tpath\tfloor_rule\tnew_rule\tquestion"
local function r(b, m, l, fr, nr) return table.concat({ b, "c", "0.7", "0.6", m, l, "3", "spec", "p.md", fr, nr, "q" }, "\t") end

local function raw(rows)
    local d = T:scratch()
    fs.write(d.rel .. "/raw.tsv", H .. "\n" .. table.concat(rows, "\n") .. "\n")
    return d.rel .. "/raw.tsv"
end
local function run(args, env, subject)
    local argv = { PLAN, "script", "run", subject or SUBJECT, "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    argv.env_unset = { "TILLANDSIAS_*" }; argv.env = env; argv.timeout_ms = 30000
    local res = T:run(argv)
    local out = text.trim(res.stdout or "")
    local lines = text.lines(out)
    return lines[#lines] or "", res.code, out
end

local ROWS = {
    r("in", "0.0300", "0.5000", "answer", "answer"),
    r("in", "0.0010", "0.5000", "answer", "refuse:low-margin"),
    r("near", "0.0200", "0.0000", "answer", "refuse:no-lexical-overlap"),
    r("near", "", "", "refuse", "refuse:below-floor"),
    r("far", "0.0100", "0.2000", "refuse", "refuse:below-floor"),
}
local RAW = raw(ROWS)

-- 1
local v, c, o = run({ "--from-raw", RAW })
T:arm("1 CONFUSION counts per band",
    c == 0 and v == "ok:margin-bands:5"
        and text.contains(o, "floor-only in answered   2/2    near refused  1/2   far refused  1/1   out-of-corpus answered 1")
        and text.contains(o, "current    in answered   1/2    near refused  2/2   far refused  1/1   out-of-corpus answered 0"), o)

-- 2
local p1 = o:find("  far   refuse:below-floor", 1, true)
local p2 = o:find("  in    refuse:low-margin", 1, true)
local p3 = o:find("  near  refuse:below-floor", 1, true)
local p4 = o:find("  near  refuse:no-lexical-overlap", 1, true)
T:arm("2 WHY refusing signals per band, sorted", p1 and p2 and p3 and p4 and p1 < p2 and p2 < p3 and p3 < p4, o)

-- 3
v, c, o = run({ "--from-raw", RAW, "--grid" })
T:arm("3 GRID margin and lexical refuse on top of the floor; absent signals abstain",
    c == 0 and text.contains(o, "  M=0.000 L=0.00  in_ans=2 near_ref=1 far_ref=1 out_answered=1")
        and text.contains(o, "  M=0.005 L=0.00  in_ans=1 near_ref=1 far_ref=1 out_answered=1")
        and text.contains(o, "  M=0.000 L=0.05  in_ans=2 near_ref=2 far_ref=1 out_answered=0"), o)

-- 4
v, c, o = run({ "--from-raw", fixture.repo_root() .. "/scripts/refusal-calibration/results-margin-561-nomic-20261023-macuahuitl.tsv" })
T:arm("4 SHIPPED the recorded 561-row raw reduces to its known confusion",
    c == 0 and v == "ok:margin-bands:561"
        and text.contains(o, "current    in answered 450/458  near refused  5/33  far refused 59/70  out-of-corpus answered 39"), v)

-- 5
local d = T:scratch()
fs.write(d.rel .. "/q.jsonl", '{"band":"in","corpus":"c","q":"x"}\n')
local va, ca = run({ "--bogus" })
local vb, cb = run({ "--from-raw", d.rel .. "/absent.tsv" })
local vc, cc = run({ "--questions", d.rel .. "/q.jsonl" })
local vd, cd = run({ "--index-dir", d.rel .. "/no-index", "--questions", d.rel .. "/q.jsonl" })
T:arm("5 BLOCK unknown flag, missing raw, no index dir, missing index",
    ca == 2 and va == "blocked:margin-bands:unknown-argument:--bogus"
        and cb == 2 and vb:find("^blocked:margin%-bands:no%-such%-raw:") ~= nil
        and cc == 2 and vc == "blocked:margin-bands:index-dir-required"
        and cd == 2 and vd:find("^blocked:margin%-bands:no%-such%-index:") ~= nil,
    table.concat({ va, vb, vc, vd }, " | "))

-- 6
fs.mkdir(d.rel .. "/index")
local live = { "--index-dir", d.rel .. "/index", "--questions", d.rel .. "/q.jsonl" }
local ve, ce = run(live, { TILLANDSIAS_PLAN_BIN = d.abs .. "/no-such-plan" })
local vf, cf = run(live, { TILLANDSIAS_PLAN_BIN = "/usr/bin/true" })
T:arm("6 PLAN a missing binary and one without the arm are blocked by name",
    ce == 2 and ve == "blocked:margin-bands:no-runnable-plan-binary"
        and cf == 2 and vf == "blocked:margin-bands:stale-plan-binary:/usr/bin/true", ve .. " | " .. vf)

-- 7
local src = fs.read(SUBJECT) or ""
local mut = src:gsub("floor_ref%[j%] or mar%[j%] < M or", "floor_ref[j] or", 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/mm.lua", mut)
v, c, o = run({ "--from-raw", RAW, "--grid" }, nil, M.rel .. "/mm.lua")
T:arm("7 MUTANT a grid that ignores the margin fails arm 3",
    mut ~= src and c == 0 and not text.contains(o, "  M=0.005 L=0.00  in_ans=1 near_ref=1 far_ref=1 out_answered=1"), v)

T:finish()
