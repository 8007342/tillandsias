#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2731-rt75, order:2734-azki, spec:ci-release
--
-- test-litmus-step-scripts-exist.lua — check-litmus-step-scripts-exist.lua
-- refuses a litmus step whose command names a script the tree does not have,
-- honours the `# missing-path-ok: <path> <why>` marker, and refuses a sweep
-- that read too few litmus files. 2731-rt75: step 3 of
-- litmus:unreferenced-slow-and-regime-fixtures-run ran a .sh that 727e468b0
-- had deleted, rc 127 on every platform; 2734-azki widened it to the corpus.
--
--   1 the committed litmus corpus is accepted (rc 0) and its population printed
--   2 NEGATIVE CONTROL: a step naming scripts/no-such-2731-rt75.sh is refused rc 1
--   3 a step naming a script that exists is accepted (rc 0)
--   4 the same bogus path WITH the marker in its step is accepted, 1 marked
--   5 NEGATIVE CONTROL: a marker with no why admits nothing (rc 1)
--   6 NEGATIVE CONTROL: a marker whose path the step does not name missing is stale (rc 1)
--   7 NEGATIVE CONTROL: a directory holding one litmus file is below the floor (rc 1)
--
-- Usage: tillandsias-plan script run scripts/lua/test-litmus-step-scripts-exist.lua
-- Verdict: ok:litmus-step-scripts-exist-fixture:7 arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("litmus-step-scripts-exist-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end

local function run(target)
    local argv = { PLAN, "script", "run", "scripts/lua/check-litmus-step-scripts-exist.lua" }
    if target then argv[5], argv[6] = "--", target end
    local r = proc.run{ argv = argv, cwd = ROOT, env_unset = { "TILLANDSIAS_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") }, timeout_ms = 120000 }
    local o = (r.stdout or "") .. (r.stderr or "")
    return r.code, o, "rc=" .. tostring(r.code) .. " " .. o:sub(1, 500)
end
local function check(yaml)
    local d = T:scratch()
    fs.write(d.rel .. "/x.yaml", yaml)
    return run(d.rel .. "/x.yaml")
end
local function step(command, mark)
    return 'critical_path:\n  - step: "s"\n' .. (mark or "") .. '    command: "' .. command .. '"\n'
end
local BOGUS = "bash scripts/no-such-2731-rt75.sh 2>&1"

local rc, o, why = run(nil)
T:arm("1 the committed litmus corpus is accepted with its population", rc == 0
    and text.contains(o, "ok:litmus-step-scripts-exist:") and text.contains(o, "population: "), why)
rc, o, why = check(step(BOGUS))
T:arm("2 a step naming a missing script is refused", rc == 1
    and text.contains(o, "violation:litmus-step-scripts-exist:1")
    and text.contains(o, "x.yaml:3: scripts/no-such-2731-rt75.sh does not exist"), why)
rc, o, why = check(step("bash scripts/plan-binary-probe.sh 2>&1"))
T:arm("3 a step naming an existing script is accepted", rc == 0
    and text.contains(o, "ok:litmus-step-scripts-exist:1 files 1 commands 1 paths 0 marked"), why)
rc, o, why = check(step(BOGUS, "    # missing-path-ok: scripts/no-such-2731-rt75.sh negative control\n"))
T:arm("4 the marker admits its path in its step", rc == 0
    and text.contains(o, "ok:litmus-step-scripts-exist:1 files 1 commands 1 paths 1 marked"), why)
rc, o, why = check(step(BOGUS, "    # missing-path-ok: scripts/no-such-2731-rt75.sh\n"))
T:arm("5 a marker with no why admits nothing", rc == 1
    and text.contains(o, "scripts/no-such-2731-rt75.sh does not exist"), why)
rc, o, why = check(step("bash scripts/plan-binary-probe.sh 2>&1", "    # missing-path-ok: scripts/no-such-2731-rt75.sh left behind\n"))
T:arm("6 a marker its step does not need is refused as stale", rc == 1
    and text.contains(o, "stale marker: missing-path-ok names scripts/no-such-2731-rt75.sh"), why)
local d = T:scratch()
fs.write(d.rel .. "/litmus-one.yaml", step("bash scripts/plan-binary-probe.sh 2>&1"))
rc, o, why = run(d.rel)
T:arm("7 a directory below the population floor is refused", rc == 1
    and text.contains(o, "refused:litmus-step-scripts-exist:population:1 files 1 commands")
    and text.contains(o, "why:") and text.contains(o, "remedy:"), why)
T:finish()
