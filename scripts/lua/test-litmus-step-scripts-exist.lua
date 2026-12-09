-- @env PATH HOME
-- @trace order:2731-rt75, spec:ci-release
--
-- test-litmus-step-scripts-exist.lua — check-litmus-step-scripts-exist.lua
-- refuses a litmus step whose command names a script the tree does not have,
-- and accepts the committed file it was written for. 2731-rt75: step 3 of
-- litmus:unreferenced-slow-and-regime-fixtures-run ran a .sh that 727e468b0
-- had deleted, rc 127 on every platform.
--
--   1 the committed unreferenced-slow litmus is accepted (rc 0)
--   2 NEGATIVE CONTROL: a temp yaml naming scripts/no-such-2731-rt75.sh is
--     refused rc 1 and the line is named
--   3 a temp yaml naming a script that exists is accepted (rc 0)
--
-- Usage: tillandsias-plan script run scripts/lua/test-litmus-step-scripts-exist.lua
-- Verdict: ok:litmus-step-scripts-exist-fixture:3 arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("litmus-step-scripts-exist-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end

local function check(yaml)
    local argv = { PLAN, "script", "run", "scripts/lua/check-litmus-step-scripts-exist.lua" }
    if yaml then
        local d = T:scratch()
        fs.write(d.rel .. "/x.yaml", yaml)
        argv[5], argv[6] = "--", d.rel .. "/x.yaml"
    end
    local r = proc.run{ argv = argv, cwd = ROOT, env_unset = { "TILLANDSIAS_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") }, timeout_ms = 120000 }
    local o = (r.stdout or "") .. (r.stderr or "")
    return r.code, o, "rc=" .. tostring(r.code) .. " " .. o:sub(1, 500)
end
local function step(command) return 'critical_path:\n  - step: "s"\n    command: "' .. command .. '"\n' end

local rc, o, why = check(nil)
T:arm("1 the committed unreferenced-slow litmus is accepted", rc == 0 and text.contains(o, "ok:litmus-step-scripts-exist:"), why)
rc, o, why = check(step("bash scripts/no-such-2731-rt75.sh 2>&1"))
T:arm("2 a step naming a missing script is refused", rc == 1
    and text.contains(o, "violation:litmus-step-scripts-exist:1")
    and text.contains(o, "x.yaml:3: scripts/no-such-2731-rt75.sh does not exist"), why)
rc, o, why = check(step("bash scripts/plan-binary-probe.sh 2>&1"))
T:arm("3 a step naming an existing script is accepted", rc == 0 and text.contains(o, "ok:litmus-step-scripts-exist:1 paths"), why)
T:finish()
