#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2745-5pec
--
-- test-fixture-store-wide-podman.lua — pins check-fixture-store-wide-podman.lua,
-- which refuses a test or gate step that empties the host's whole podman store.
-- Each arm puts one file in a scratch repo and runs the check there. No podman
-- is started by any arm.
--
--   1 REFUSED   each store-wide form, as a Lua argv and as shell, is refused
--   2 STEP      a script only a gate step names is read too
--   3 LITMUS    a litmus `command:` (one line or a block) is judged
--   4 NAMED     NEGATIVE: removing a named image, or pruning without -a, is admitted
--   5 SCRATCH   NEGATIVE: a file that sets CONTAINERS_STORAGE_CONF, or a call with --root, is admitted
--   6 NOT SET   only NAMING that variable (unset, or in a comment) admits nothing
--   7 MARKER    NEGATIVE: a marked line is admitted; a marker with no reason is not
--   8 PROSE     NEGATIVE: comments and litmus prose are admitted
--   9 TREE      this repository passes
--
-- Verdict: ok:fixture-store-wide-podman-fixture:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("fixture-store-wide-podman-fixture")
local ROOT = fixture.repo_root()
local GUARD = ROOT .. "/scripts/lua/check-fixture-store-wide-podman.lua"
local PB = fixture.plan_binary()
if not PB or PB == "" then T:refuse("no-plan-binary", "plan-binary-probe resolved nothing") end

local function run(cwd)
    local r = T:run{ PB, "script", "run", GUARD, cwd = cwd, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
-- files: { path = body }. One scratch repo per call.
local function judge(files)
    local R = T:git_repo()
    for path, body in pairs(files) do
        fs.mkdir(R.rel .. "/" .. path:match("^(.*)/"))
        fs.write(R.rel .. "/" .. path, body)
    end
    return run(R.abs)
end
local LUA, SH = "scripts/lua/test-x.lua", "scripts/test-x.sh"
local function refused(rc, o, n) return rc == 1 and text.contains(o, "violation:fixture-store-wide-podman:" .. n) end
local function admitted(rc, o) return rc == 0 and text.contains(o, "ok:fixture-store-wide-podman:") end
local function why(rc, o) return "rc=" .. tostring(rc) .. " " .. o:sub(1, 900) end

local rc, o = judge{
    [LUA] = table.concat({
        'proc.run{ argv = { "podman", "rmi", "-a" } }', 'podman({ "rmi", "-a", "-f" }, {})', 'pod("rmi", "--all")',
        'proc.run{ argv = { "podman", "image", "rm", "-af" } }', 'proc.run{ argv = { "podman", "image", "prune", "-f", "-a" } }',
        'proc.run{ argv = { "podman", "system", "prune" } }', 'proc.run{ argv = { "/usr/bin/podman", "system", "reset", "--force" } }',
        'proc.run{ argv = { "podman",', '    "rmi", "-a" } }', 'proc.run{ argv = { "podman",', '    "system", "reset" } }', 'fs.write(p, "#!/bin/sh\\npodman rmi -a\\n")' }, "\n") .. "\n",
    [SH] = 'podman rmi -fa\n"$PODMAN" system reset -f\npodman --log-level error rmi \\\n  --all\ntrue; podman image prune --all\n' }
-- 10 in Lua (an argv over two lines counts once) and 4 in shell; --log-level's value hides nothing.
T:arm("1 REFUSED every store-wide form is refused, in Lua and in shell", refused(rc, o, 14), why(rc, o))

rc, o = judge{ ["scripts/gate-steps.d/010-x.step"] = 'STEP_DESC="x"\nSTEP_LUA="scripts/lua/odd-name.lua"\n',
    ["scripts/lua/odd-name.lua"] = 'podman({ "rmi", "-a" })\n' }
T:arm("2 STEP a script only a gate step names is read", refused(rc, o, 1) and text.contains(o, "scripts/lua/odd-name.lua:1"), why(rc, o))

rc, o = judge{ ["openspec/litmus-tests/litmus-x.yaml"] = 'critical_path:\n  - step: "a"\n    command: "podman rmi -a"\n  - step: "b"\n    command: |\n      true\n      podman system reset --force\n    timeout_ms: 1\n' }
T:arm("3 LITMUS a command value and a command block are judged", refused(rc, o, 2), why(rc, o))

rc, o = judge{ [LUA] = 'podman({ "rmi", "-f", TAG })\npod("image", "rm", "fixture-a")\npodman({ "image", "prune", "-f" })\nrun({ "rm", "-a" })\n',
    [SH] = 'podman rmi "$TAG"; ls -a\npodman images -a\ngit worktree prune\n' }
T:arm("4 NAMED named images and an -a that belongs to another command are admitted", admitted(rc, o), why(rc, o))

rc, o = judge{ [LUA] = 'local E = { CONTAINERS_STORAGE_CONF = W .. "/storage.conf" }\npodman({ "rmi", "-a" })\n',
    [SH] = 'podman --root "$S/graph" --runroot "$S/run" rmi -a -f\npodman --root "$S/graph" system reset\n' }
T:arm("5 SCRATCH a scratch store is admitted", admitted(rc, o), why(rc, o))

rc, o = judge{ [LUA] = '-- CONTAINERS_STORAGE_CONF = "x"\npodman({ "rmi", "-a" })\n', [SH] = 'unset CONTAINERS_STORAGE_CONF\npodman rmi -a\n' }
T:arm("6 NOT SET naming the variable without setting it admits nothing", refused(rc, o, 2), why(rc, o))

rc, o = judge{ [LUA] = '-- store-wide-podman: the podman here is a stub\npodman({ "rmi", "-a" })\n',
    ["openspec/litmus-tests/litmus-x.yaml"] = 'critical_path:\n  # store-wide-podman: a stub\n  - command: "podman rmi -a"\n' }
local rc2, o2 = judge{ [LUA] = '-- store-wide-podman:\npodman({ "rmi", "-a" })\n' }
T:arm("7 MARKER a reason admits the line, an empty marker does not", admitted(rc, o) and refused(rc2, o2, 1), why(rc, o) .. why(rc2, o2))

rc, o = judge{ [LUA] = '-- podman system reset --force wipes it\n', [SH] = '  # podman rmi -a\n',
    ["openspec/litmus-tests/litmus-x.yaml"] = 'description: >\n  podman system reset --force empties the store\ncritical_path:\n  - step: "a"\n    command: "true"\n    expected_behavior: "no podman rmi -a"\n' }
T:arm("8 PROSE comments and litmus prose are admitted", admitted(rc, o), why(rc, o))

rc, o = run(ROOT)
T:arm("9 TREE this repository passes", admitted(rc, o), why(rc, o))
T:finish()
