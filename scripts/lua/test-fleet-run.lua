#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2250-44uy
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN CARGO_TARGET_DIR
--
-- test-fleet-run.lua — fleet-run.lua takes a step NUMBER and a REF and
-- nothing else, and refuses every other shape before extracting or running
-- anything. Arm 6 extracts HEAD and refuses a step number that does not
-- exist, which proves the extract + init + tree-equality path without
-- running a gate (a real one-step run is the record a host pastes).
--
--   1 no args              refused:fleet-run:usage, rc 2
--   2 a non-numeric step   refused:fleet-run:bad-step:12x
--   3 a ref that is a flag refused:fleet-run:bad-ref:-x
--   4 a range              refused:fleet-run:bad-ref:a..b
--   5 shell syntax         refused:fleet-run:bad-ref:$(id)
--   6 HEAD, no such step   refused:fleet-run:no-step:99999 (tree matched)
--
-- Over a scratch repo whose build.sh is a stub (native Windows runs the step
-- directly, so both roads are real), with this plan binary:
--   7 a green step         regime rc=0, ok:, rc 0 (control)
--   8 a red step           regime rc=1, violation:, rc 1
--   9 a step past its deadline: rc=-1 regime, could-not-run:, rc 2, never ok:
--     (RED before 2259-fk3m's fix: ok:fleet-run, rc 0)
--  10 its child is killed with it (the child's marker is never written)
--  11 no extract is left behind by 7-9
--  12 a diff-scoped (*-added) step judges the ref against its merge-base with
--     origin/linux-next: an added line is a violation, not skip:no-base-ref
--     (RED before 2250-44uy round 3: the depth=1 extract had no base)
--  13 a skip verdict is reported as one: result=skip in the regime line and
--     skip:fleet-run, never ok:fleet-run (a skip is not evidence)
--  14 the extract has a target/ dir, so the scratch door admits a step's scratch
--     (RED before 2266-acwj: scratch.declare refused target/plan-scratch)
--
--  15 the ref's build.sh has --gate-step: ONE step runs over the INTACT tree
--     (native Windows: mode=direct, which never deletes; elsewhere mode=select),
--     mode=select (RED before round 4: the other step files were deleted, so a
--     fixture reading scripts/gate-steps.d/ went red: 746, 764)
--  16 a red step's stdout verdict beats the door's stderr note: (RED before: the
--     scan ran into stderr and reported note:)
--  17 `PASS: ...` is a verdict (RED before: "(no verdict line)")
--
-- GRAMMAR ok:fleet-run-shape:17 | violation:fleet-run-shape:<n>-failed

local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run("fleet-run-shape", "no repo") end
local BIN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or require("common.fixture").named_plan_binary() or ""
if BIN == "" then
    local ctd = env.get("CARGO_TARGET_DIR") or ""
    BIN = (ctd ~= "" and ctd or ROOT .. "/target") .. "/release/tillandsias-plan"
end
if BIN:sub(1, 2) == "./" then BIN = ROOT .. "/" .. BIN:sub(3) end
if proc.run({ argv = { "test", "-x", BIN }, timeout_ms = 10000 }).code ~= 0 then
    verdict.could_not_run("fleet-run-shape", "no plan binary at " .. BIN)
end

local failed = {}
local function arm(name, args, want)
    local argv = { BIN, "script", "run", ROOT .. "/scripts/lua/fleet-run.lua", "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run({ argv = argv, cwd = ROOT, timeout_ms = 600000 })
    local o = text.trim(r.stdout or "")
    if r.code == 2 and o == want then out.line("ok:   " .. name)
    else
        out.line("FAIL: " .. name .. " — rc=" .. tostring(r.code) .. " got: " .. o:gsub("\n", " | "))
        failed[#failed + 1] = name
    end
end
arm("1 no args", {}, "refused:fleet-run:usage")
arm("2 non-numeric step", { "12x", "HEAD" }, "refused:fleet-run:bad-step:12x")
arm("3 a ref that is a flag", { "1", "-x" }, "refused:fleet-run:bad-ref:-x")
arm("4 a range", { "1", "a..b" }, "refused:fleet-run:bad-ref:a..b")
arm("5 shell syntax", { "1", "$(id)" }, "refused:fleet-run:bad-ref:$(id)")
arm("6 HEAD extracts, tree matches, no such step", { "99999", "HEAD" }, "refused:fleet-run:no-step:99999")
local head = text.trim(proc.run({ argv = { "git", "rev-parse", "HEAD" }, cwd = ROOT, timeout_ms = 30000 }).stdout or "")
if head ~= "" then proc.run({ argv = { "rm", "-rf", ROOT .. "/target/work/fleet-run/" .. head }, timeout_ms = 60000 }) end

local fixture = require "common.fixture"
local T = fixture.new("fleet-run-shape")
local R = T:git_repo("fr")
fs.mkdir(R.rel .. "/scripts/gate-steps.d"); fs.mkdir(R.rel .. "/target/release"); fs.mkdir(R.rel .. "/lib/lua/common")
fs.write(R.rel .. "/.gitignore", "/target/\n/marker\n")
-- Like the real door: --gate-step selects one step file; a red step's closing
-- door lines go to STDERR, and the door's own note: lines (its frozen diff
-- base) are on STDERR from the START, before the step's output.
fs.write(R.rel .. "/build.sh", 'set -u\nonly="*"\ncase "${3:-}" in --gate-step) only="$4" ;; esac\n'
    .. 'for f in "$2"/scripts/gate-steps.d/$only-*.step; do . "$f"; done\necho "note:door:base-frozen-at-start" >&2\necho "[build] $STEP_DESC..."\n'
    .. 'bash "$STEP_SCRIPT"; rc=$?\n'
    .. 'if [ $rc -eq 0 ]; then echo "[build] done"; else echo "[build] failed" >&2; fi\nexit $rc\n')
local function step(n, body)
    fs.write(R.rel .. "/scripts/gate-steps.d/" .. n .. "-x.step",
        'STEP_DESC="scratch step ' .. n .. '"\nSTEP_SCRIPT="scripts/s' .. n .. '.sh"\n')
    fs.write(R.rel .. "/scripts/s" .. n .. ".sh", body)
end
step(1, "echo ok:scratch:1\n")
step(2, "echo violation:scratch:1\nexit 1\n")
step(3, '(sleep 6; echo alive > "' .. R.abs .. '/marker") &\nsleep 60\n')
-- An *-added decider in miniature: what changed since TILLANDSIAS_GATE_DIFF_BASE.
step(4, 'b="${TILLANDSIAS_GATE_DIFF_BASE:-}"\n'
    .. 'git rev-parse -q --verify "$b^{commit}" >/dev/null 2>&1 || { echo skip:scratch-added:no-base-ref; exit 0; }\n'
    .. 'if git diff --name-only "$b" -- added.txt | grep -q .; then echo violation:scratch-added:added.txt; exit 1; fi\n'
    .. 'echo ok:scratch-added:0\n')
step(5, "echo skip:scratch:nothing-to-judge\n")
step(6, "if [ -d target ]; then echo ok:scratch:1; else echo violation:scratch:no-target-dir; exit 1; fi\n")
-- 15: every step file is still there when one step runs (select mode).
step(7, 'n=$(ls scripts/gate-steps.d/*.step | wc -l); if [ $n -gt 1 ]; then echo ok:scratch:steps-intact; else echo violation:scratch:steps-deleted; exit 1; fi\n')
-- 16: a red step's stdout verdict, with the door's note: after it on stderr.
step(8, "echo violation:scratch:8\nexit 1\n")
-- 17: a PASS: line is a verdict.
step(9, "echo 'PASS: scratch 3/3'\n")
for _, f in ipairs({ "fixture", "verdict" }) do
    fs.write(R.rel .. "/lib/lua/common/" .. f .. ".lua", fs.read("lib/lua/common/" .. f .. ".lua"))
end
-- Same crates on both sides, or fleet-run builds a plan binary (and cargo, with
-- no manifest here, would build the enclosing checkout's).
fs.mkdir(R.rel .. "/crates"); fs.write(R.rel .. "/crates/README", "scratch\n")
for _, f in ipairs({ "Cargo.toml", "Cargo.lock" }) do fs.write(R.rel .. "/" .. f, "# scratch: not a workspace\n") end
fs.write(R.rel .. "/scripts/fleet-run.lua", fs.read("scripts/lua/fleet-run.lua"))
T:must{ "git", "-C", R.abs, "add", "-A" }
T:must{ "git", "-C", R.abs, "commit", "-q", "-m", "steps" }
-- The base is trunk; the ref under test adds one line after it.
T:must{ "git", "-C", R.abs, "update-ref", "refs/remotes/origin/linux-next", "HEAD" }
fs.write(R.rel .. "/added.txt", "an added line\n")
T:must{ "git", "-C", R.abs, "add", "added.txt" }
T:must{ "git", "-C", R.abs, "commit", "-q", "-m", "adds a line" }
local exe = fixture.posix_shell() ~= "bash" and ".exe" or ""
T:must{ "cp", BIN .. ((exe ~= "" and not BIN:find("%.exe$")) and exe or ""), R.abs .. "/target/release/tillandsias-plan" .. exe }
-- `detach` (2294-dtch) for the run arm 10 judges: without it this proc.run
-- reaps fleet-run's whole group when fleet-run exits, which kills the step's
-- leaked child for it. Measured: arm 10 stayed green on a fleet-run mutant
-- whose step runs with group=false, and went red only once this call stopped
-- reaping. A leak under detach is a `sleep 60` that ends by itself.
local function fr(n, ms, detach)
    local r = proc.run({ argv = { BIN, "script", "run", "scripts/fleet-run.lua", "--", tostring(n), "HEAD" }, cwd = R.abs,
        env = { TILLANDSIAS_FLEET_RUN_TIMEOUT_MS = ms }, timeout_ms = 300000, detach = detach or nil })
    return r.code, (r.stdout or "") .. (r.code == 0 and "" or tostring(r.stderr))
end
local function arm2(name, cond, got)
    if cond then out.line("ok:   " .. name) else
        out.line("FAIL: " .. name .. " — got: " .. tostring(got):gsub("\n", " | ")); failed[#failed + 1] = name end
end
local c, o = fr(1)
arm2("7 a green step is ok", c == 0 and text.contains(o, ":rc=0:") and text.contains(o, "verdict=ok:scratch:1")
    and text.contains(o, "ok:fleet-run:step=1"), "rc=" .. tostring(c) .. " " .. o)
c, o = fr(2)
arm2("8 a red step is a violation, never ok", c == 1 and text.contains(o, ":step=2:rc=1:")
    and text.contains(o, "violation:fleet-run:step=2:rc=1") and not text.contains(o, "\nok:fleet-run"), "rc=" .. tostring(c) .. " " .. o)
c, o = fr(3, "2000", true)
arm2("9 a step that did not exit is could-not-run, never ok", c == 2 and text.contains(o, ":step=3:rc=-1:")
    and text.contains(o, "could-not-run:fleet-run:step-did-not-exit:") and not text.contains(o, "\nok:fleet-run"),
    "rc=" .. tostring(c) .. " " .. o)
c, o = fr(4)
arm2("12 an added line is judged against the merge-base, not skipped", c == 1
    and text.contains(o, "verdict=violation:scratch-added:added.txt") and not text.contains(o, "no-base-ref"),
    "rc=" .. tostring(c) .. " " .. o)
c, o = fr(5)
arm2("13 a skip is reported as a skip, never ok", c == 0 and text.contains(o, ":result=skip:")
    and text.contains(o, "\nskip:fleet-run:step=5") and not text.contains(o, "\nok:fleet-run"), "rc=" .. tostring(c) .. " " .. o)
c, o = fr(6)
arm2("14 the extract has a target dir for the scratch door", c == 0 and text.contains(o, "verdict=ok:scratch:1"),
    "rc=" .. tostring(c) .. " " .. o)
c, o = fr(7)
-- Native Windows runs the step directly (mode=direct), never through build.sh.
local WANT_MODE = (fixture.posix_shell() ~= "bash") and "direct" or "select"
arm2("15 one step runs over the intact tree (mode=" .. WANT_MODE .. ")", c == 0 and text.contains(o, ":mode=" .. WANT_MODE .. ":")
    and text.contains(o, "verdict=ok:scratch:steps-intact"), "rc=" .. tostring(c) .. " " .. o)
c, o = fr(8)
arm2("16 a red step's stdout verdict beats the door's stderr note:", c == 1
    and text.contains(o, "verdict=violation:scratch:8") and not text.contains(o, "verdict=note:"), "rc=" .. tostring(c) .. " " .. o)
c, o = fr(9)
arm2("17 a PASS: line is a verdict", c == 0 and text.contains(o, "verdict=PASS: scratch 3/3"), "rc=" .. tostring(c) .. " " .. o)
T:run{ fixture.posix_shell("/bin/bash"), "-s", stdin = "sleep 8\n" }
arm2("10 the step's child is killed with it", not fs.exists(R.rel .. "/marker"), "the child outlived the step")
local left = T:run{ "find", R.abs .. "/target/work/fleet-run", "-mindepth", "1", "-maxdepth", "1", "-type", "d", "-not", "-name", "cargo-target*" }
arm2("11 no extract is left behind", left.code == 0 and text.trim(left.stdout or "") == "", left.stdout)
T:cleanup()

if #failed > 0 then verdict.emit("violation:fleet-run-shape:" .. #failed .. "-failed", 1) end
verdict.ok("fleet-run-shape", "17")
