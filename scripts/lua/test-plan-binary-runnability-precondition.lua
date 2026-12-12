-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TOOLBOX_PATH container TILLANDSIAS_SKIP_TOOLBOX
-- @trace order:1058-fenk, order:1060-6fx7, order:2212-2m8s, order:2253-j2at
--
-- test-plan-binary-runnability-precondition.lua — a plan binary that EXISTS but
-- cannot RUN makes the issue-capture fixture skip with a named reason, never
-- fail its precondition. Lua port of the .sh fixture.
--
-- MEASURED by pirria 2026-09-05: cycle-preflight built the binary on a CachyOS
-- host (glibc 2.44); inside the fedora-toolbox:42 gate it could not link
-- (`version GLIBC_2.44 not found`), yet `[ -x ]` was true, so the fixture took
-- the present-binary branch and every gate on that host went red.
--
-- It drives a SCRATCH CHECKOUT (a git repository, or the runner falls back to
-- its own checkout) holding an unlinkable stub at target/release, with no
-- TILLANDSIAS_PLAN_BIN, no CARGO_TARGET_DIR and PATH=/usr/bin:/bin, so the
-- probe cannot step over the stub to an installed copy (pirria's toolbox had
-- none). Setting the override instead reproduces a different condition.
--   0 NON-VACUITY  the stripped PATH really resolves no tillandsias-plan
--   1 NAMED SKIP   the fixture skips with a named reason
--   2 LINKER       the skip carries the linker's own words (GLIBC_2.44)
--   3 NO PRECOND   the precondition does not FAIL
--   4 NOT RED      the fixture does not exit non-zero for host tooling
--   5 CONTROL      a runnable binary still folds the base and runs the ledger arms
--
-- Usage: tillandsias-plan script run scripts/lua/test-plan-binary-runnability-precondition.lua
-- Verdict: ok:plan-binary-runnability:<n> arms | violation:plan-binary-runnability:<n>-failed

local NAME = "plan-binary-runnability"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local FIXTURE = "scripts/lua/test-pre-push-issue-capture-lane.lua"
if not pcall(fs.read, FIXTURE) then verdict.could_not_run(NAME, "cannot read " .. FIXTURE) end

-- The runner is resolved HERE, from the checkout, and handed over by absolute
-- path: inside the scratch checkout the only plan binary is the dead stub.
local RUNNER = env.get("TILLANDSIAS_PLAN_BIN")
if not RUNNER or RUNNER == "" then RUNNER = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
if not RUNNER or RUNNER == "" then RUNNER = fixture.plan_binary() end
if not RUNNER or RUNNER == "" then verdict.could_not_run(NAME, "no runnable tillandsias-plan to run the Lua fixture with") end
if RUNNER:sub(1, 2) == "./" then RUNNER = ROOT .. "/" .. RUNNER:sub(3) end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. (got and (" — got: " .. tostring(got)) or "")); failed[#failed + 1] = name end
end
local function run(argv, opts)
    opts = opts or {}
    opts.argv = argv; opts.timeout_ms = opts.timeout_ms or 600000
    return proc.run(opts)
end

local REL = "target/plan-scratch/plan-runnability-" .. tostring(time.now_ms())
local W = ROOT .. "/" .. REL
for _, d in ipairs({ "/scripts/hooks", "/scripts/lua", "/target/release", "/lib/lua" }) do fs.mkdir(REL .. d) end
run({ "git", "init", "-q", W })
run({ "cp", ROOT .. "/" .. FIXTURE, W .. "/scripts/lua/" })
run({ "cp", ROOT .. "/scripts/hooks/pre-push-local-gate.sh", W .. "/scripts/hooks/" })
run({ "cp", ROOT .. "/scripts/plan-lane-paths.txt", W .. "/scripts/plan-lane-paths.txt" })  -- 2716-dqxz
-- The fixture requires common.fixture -> common.verdict, resolved under the
-- scratch checkout's lib/lua (2253-j2at).
run({ "cp", "-R", ROOT .. "/lib/lua/common", W .. "/lib/lua/" })
-- 2800-fxsm: the hook runs the citation check as Lua, from the fake tree's scripts/lua/.
run({ "mkdir", "-p", W .. "/scripts/lua" })
run({ "cp", ROOT .. "/scripts/lua/check-issue-citation-convention.lua", W .. "/scripts/lua/" })
for _, f in ipairs({ "plan-binary-probe.sh", "gate-stamp.sh", "common.sh" }) do
    run({ "cp", ROOT .. "/scripts/" .. f, W .. "/scripts/" })
end
-- The unlinkable ELF in pirria's shape: present, executable, dead on exec (127).
fs.write(REL .. "/target/release/tillandsias-plan",
    "#!/usr/bin/env bash\necho \"$0: /lib64/libm.so.6: version \\`GLIBC_2.44' not found\" >&2\nexit 127\n")
run({ "chmod", "+x", W .. "/target/release/tillandsias-plan" })

local MIN_PATH = "/usr/bin:/bin"
-- Carry the gate's toolbox markers: a Lua child does not inherit them.
local base = { PATH = MIN_PATH, HOME = env.get("HOME") }
for _, k in ipairs({ "TOOLBOX_PATH", "container", "TILLANDSIAS_SKIP_TOOLBOX" }) do
    local v = env.get(k); if v and v ~= "" then base[k] = v end
end

-- 0: the stripped PATH must not resolve an installed copy, or every arm below
-- certifies the probe stepping over the stub, a path pirria never took.
fs.write(REL .. "/which.sh", "command -v tillandsias-plan\n")
local wr = run({ "/usr/bin/env", "PATH=" .. MIN_PATH, "/bin/sh", W .. "/which.sh" }, { timeout_ms = 5000 })
arm("0 the stripped PATH resolves no tillandsias-plan", wr.code ~= 0, text.trim(wr.stdout or ""))

-- proc.run's env ADDS to the inherited environment, so the override and target
-- dir are removed by `env -u`, exactly as the .sh did.
local argv = { "/usr/bin/env", "-u", "TILLANDSIAS_PLAN_BIN", "-u", "TILLANDSIAS_SCRIPT_RUNNER_BIN", "-u", "CARGO_TARGET_DIR" }
for k, v in pairs(base) do argv[#argv + 1] = k .. "=" .. v end
for _, x in ipairs({ RUNNER, "script", "run", W .. "/" .. FIXTURE }) do argv[#argv + 1] = x end
local r = run(argv, { cwd = W })
local o = (r.stdout or "") .. (r.stderr or "")
-- Either named skip is the property: absent validator (1060-6fx7) or unusable binary.
arm("1 an unlinkable binary produces a NAMED skip",
    o:find("skip:plan-binary-not-runnable-here", 1, true) ~= nil or o:find("skip:issue-capture-lane:no-validator", 1, true) ~= nil,
    o:sub(-600))
arm("2 the skip carries the linker's own message", o:find("GLIBC_2.44", 1, true) ~= nil)
arm("3 the precondition does not fail on an unlinkable binary",
    not o:find("PRECONDITION — the scratch base ledger does not fold", 1, true))
arm("4 an unrunnable binary does not turn the fixture red", r.code == 0, "rc=" .. tostring(r.code))

-- 5: without this, "skip always" would pass every arm above.
-- The .sh gave this run its whole environment; carry the caller's override the same way.
local cenv = { PATH = env.get("PATH"), HOME = env.get("HOME") }
for _, k in ipairs({ "TILLANDSIAS_PLAN_BIN", "TOOLBOX_PATH", "container", "TILLANDSIAS_SKIP_TOOLBOX" }) do
    local v = env.get(k); if v and v ~= "" then cenv[k] = v end
end
-- 2800-fxsm: hand the runner resolved above down by absolute path; with no caller
-- override (the default-target regime) the control otherwise had no plan binary.
if not cenv.TILLANDSIAS_PLAN_BIN then cenv.TILLANDSIAS_PLAN_BIN = RUNNER end
local c = run({ RUNNER, "script", "run", ROOT .. "/" .. FIXTURE }, { cwd = ROOT, env = cenv })
local co = (c.stdout or "") .. (c.stderr or "")
arm("5 CONTROL: a runnable binary still folds the base and runs the ledger arms",
    c.code == 0 and co:find("PRECONDITION: the scratch base ledger folds", 1, true) ~= nil,
    "rc=" .. tostring(c.code) .. " " .. co:sub(-400))

run({ "rm", "-rf", W })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
