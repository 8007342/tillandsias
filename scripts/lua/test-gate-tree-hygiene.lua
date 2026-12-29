#!/usr/bin/env -S tillandsias-plan script run
-- @trace plan:2150-qd38
-- test-gate-tree-hygiene.lua — the gate's tree-hygiene probe,
-- scripts/lua/gate-tree-hygiene.lua (2150-qd38,
-- priority:build-speed) logs PSI and warns, or with opt-in refuses, on
-- untracked scratch above the threshold.
--
-- Usage: tillandsias-plan script run scripts/lua/test-gate-tree-hygiene.lua
-- Verdict: ok:gate-tree-hygiene:<n> arms | violation:gate-tree-hygiene:<n>-failed
local fixture = require "common.fixture"
local T = fixture.new("gate-tree-hygiene")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local SC = T:scratch("scaffold")
local PS = T:scratch("psi")

local LUA = ROOT .. "/scripts/lua/gate-tree-hygiene.lua"
-- The MUTANT: the opt-in refusal never fires. Arm 8 proves the refuse arm
-- below can tell a gate that stops on a dirty tree from one that does not.
local mut, nmut = fs.read("scripts/lua/gate-tree-hygiene.lua"):gsub('get%("TILLANDSIAS_GATE_SCRATCH_REFUSE"%) == "1"', 'get("TILLANDSIAS_GATE_SCRATCH_REFUSE") == "never"', 1)
fs.write(SC.rel .. "/mutant.lua", mut)
fs.write(SC.rel .. "/.gitignore", "ignored/\n")
T:must{ "git", "-C", SC.abs, "init", "-q", "." }

for _, k in ipairs{ "cpu", "memory", "io" } do
    fs.write(PS.rel .. "/" .. k, "some avg10=1.25 avg60=3.50 avg300=0.00 total=1\nfull avg10=0.75 avg60=2.00 avg300=0.00 total=1\n")
end

local function run(args, env, script)
    local argv = { PLAN, "script", "run", script or LUA, "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    argv.cwd = SC.abs; argv.env = env or {}
    local r = T:run(argv)
    local lines = text.lines(text.trim(r.stdout or ""))
    return lines[#lines] or "", r, r.stdout or ""
end

local out, r = run({ "psi", "gate-start" }, { TILLANDSIAS_PSI_ROOT = PS.abs })
T:arm("psi line carries the label and memory some/full avg10/avg60",
    r.code == 0 and text.starts_with(out, "ok:gate-tree-hygiene:psi:gate-start ") and out:find("mem=1.25/3.50", 1, true) ~= nil
    and out:find("mem_full=0.75/2.00", 1, true) ~= nil, out)
out, r = run({ "psi", "x" }, { TILLANDSIAS_PSI_ROOT = PS.abs .. "/absent" })
T:arm("no PSI on the host -> a named skip, exit 0", r.code == 0 and out == "skip:gate-tree-hygiene:psi:x:unavailable", out)

out, r = run({ "scratch" })
T:arm("clean tree -> ok:gate-tree-hygiene:tree-scratch:0MB", r.code == 0 and out == "ok:gate-tree-hygiene:tree-scratch:0MB", out)

-- 2 MB untracked against a 1 MB threshold; 2 MB IGNORED must not count.
fs.mkdir(SC.rel .. "/junk"); fs.mkdir(SC.rel .. "/ignored")
local blob = string.rep("x", 2 * 1024 * 1024)
fs.write(SC.rel .. "/junk/blob", blob)
fs.write(SC.rel .. "/ignored/blob", blob)
local env = { TILLANDSIAS_GATE_SCRATCH_WARN_MB = "1" }
out, r = run({ "scratch" }, env)
T:arm("untracked scratch over threshold -> degraded, exit 0, names the largest root",
    r.code == 0 and text.starts_with(out, "degraded:gate-tree-hygiene:tree-scratch:2MB>1MB") and out:find("junk/", 1, true) ~= nil, out)
T:arm("ignored paths are not scratch", out:find("ignored/", 1, true) == nil, out)
env.TILLANDSIAS_GATE_SCRATCH_REFUSE = "1"
out, r = run({ "scratch" }, env)
T:arm("opt-in refuse -> exit 1, refused:gate-tree-hygiene:tree-scratch (a dirty tree fails the gate)", r.code == 1 and text.starts_with(out, "refused:gate-tree-hygiene:tree-scratch:2MB>1MB"), out)
local mo, mr = run({ "scratch" }, env, SC.abs .. "/mutant.lua")
T:arm("MUTANT without the refuse check the same dirty tree passes, so the arm above discriminates",
    nmut == 1 and mr.code == 0 and text.starts_with(mo, "degraded:"), "n=" .. nmut .. " rc=" .. tostring(mr.code) .. " " .. mo)
-- Workspace-RELATIVE on purpose: on msys SC.abs is a \\?\ verbatim path the
-- runner policy cannot place inside the workspace, so it refuses the rm (yolanda).
T:must{ "rm", "-rf", SC.rel .. "/junk" }
out, r = run({ "scratch" }, env)
T:arm("scratch removed -> ok again even with refuse on", r.code == 0 and text.starts_with(out, "ok:gate-tree-hygiene:tree-scratch:"), out)

T:finish()
