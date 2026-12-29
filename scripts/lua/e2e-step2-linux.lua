#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2783-xzrz, order:2115-jkdv, order:2679-v7nr, order:900-z3kv, order:386, order:1181-bkem
-- @env TILLANDSIAS_E2E_STEP2_PLAN TILLANDSIAS_E2E_STEP2_CLEAR XDG_CACHE_HOME HOME PATH
--
-- e2e-step2-linux.lua <log-dir>: the Linux smoke's step-2 destroy path (port
-- of scripts/e2e-step2-linux.sh, 2783-xzrz). Called by
-- skills/build-install-and-smoke-test-e2e; <log-dir> lies under the repo
-- (target/build-install-smoke-e2e/<run>). In order:
--   1 reset --apply, under the build-install-smoke-e2e lock   02-reset.log, 02-reset-exit.txt   (must pass)
--   2 reset --verify: no Tillandsias-owned object remains     02-empty-store.txt                (must pass)
--   3 clear-vault-host-credentials.sh (900-z3kv)              02-clear-credentials.log          (best effort)
--   4 probe-credential-cold-state.lua, metadata only          02-credential-state.txt           (best effort)
--   5 container-teardown-straggler-probe.lua (386)            02-straggler-probe.log            (must pass)
--   6 a models-kept line (1181-bkem): the reset never touches the model cache
-- Each step's exit status is read from its own proc.run, never through a pipe
-- (the .sh read six of them through PIPESTATUS, the 727-kmks shape).
-- Seams: TILLANDSIAS_E2E_STEP2_PLAN (the plan binary), TILLANDSIAS_E2E_STEP2_CLEAR
-- (the credential clearer); the fixture points both at stubs.
-- Verdict: ok:e2e-step2-linux:<n>-steps (0) | violation:e2e-step2-linux:<step> (1)
--        | could-not-run:e2e-step2-linux:<why> (2)
local LOG = arg and arg[1] or nil
if LOG == nil or LOG == "" then verdict.emit("could-not-run:e2e-step2-linux:usage:e2e-step2-linux.lua <log-dir>", 2) end
LOG = LOG:gsub("/+$", "")

local function answers(c)
    local r = proc.run{ argv = { c, "--version" }, timeout_ms = 15000 }
    return r.ok
end
local PLAN = env.get("TILLANDSIAS_E2E_STEP2_PLAN")
if PLAN == nil or PLAN == "" then
    PLAN = nil
    for _, c in ipairs({ "target/release/tillandsias-plan", "target/debug/tillandsias-plan", (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.plan_binary() or "" end)() }) do
        if c ~= "" and answers(c) then PLAN = c; break end
    end
end
if not PLAN then verdict.emit("could-not-run:e2e-step2-linux:no-plan-binary", 2) end
local CLEAR = env.get("TILLANDSIAS_E2E_STEP2_CLEAR")
if CLEAR == nil or CLEAR == "" then CLEAR = "scripts/clear-vault-host-credentials.sh" end

fs.mkdir(LOG)
local MIN = 60000
-- Run one step, write its combined output to <log-dir>/<file>, echo it, and
-- return whether it exited 0. A step that could not start is not a pass.
local function step(argv, file, ms, extra_env)
    local r = proc.run{ argv = argv, timeout_ms = ms, env = extra_env }
    local o = (r.stdout or "") .. (r.stderr or "")
    fs.write(LOG .. "/" .. file, o)
    if o ~= "" then log.raw(text.trim(o)) end
    return r.ok == true, r.code
end

-- 1 reset --apply under the smoke lock (2115-jkdv)
local ok1, rc1 = step({ PLAN, "lock", "run", "--name", "build-install-smoke-e2e", "--",
                        PLAN, "script", "run", "scripts/lua/tillandsias-substrate-reset.lua", "--", "--apply" },
                      "02-reset.log", 60 * MIN, { TILLANDSIAS_SMOKE_LOCK_LOG = LOG .. "/00-smoke-lock.log" })
local exit_line = "reset_exit=" .. tostring(rc1 == nil and "none" or rc1) .. "\n"
fs.write(LOG .. "/02-reset-exit.txt", exit_line)
log.raw(text.trim(exit_line))
if not ok1 then verdict.emit("violation:e2e-step2-linux:reset-apply:rc=" .. tostring(rc1), 1) end

-- 2 nothing Tillandsias owns remains; toolboxes survive by design (2679-v7nr)
local ok2, rc2 = step({ PLAN, "script", "run", "scripts/lua/tillandsias-substrate-reset.lua", "--", "--verify" },
                      "02-empty-store.txt", 10 * MIN)
if not ok2 then verdict.emit("violation:e2e-step2-linux:reset-verify:rc=" .. tostring(rc2), 1) end

-- 3 the store is not the whole room (900-z3kv): best effort, reported
-- native-argv: the Linux smoke's destroy path; it never runs on native Windows, and the clearer is a bash script
local ok3, rc3 = step({ "bash", CLEAR }, "02-clear-credentials.log", 5 * MIN)
if not ok3 then log.raw("e2e-step2-linux: credential clearer exited " .. tostring(rc3) .. " (best effort, not fatal)") end

-- 4 which state this run starts in, metadata only: best effort, reported
local ok4, rc4 = step({ PLAN, "script", "run", "scripts/lua/probe-credential-cold-state.lua" },
                      "02-credential-state.txt", 5 * MIN)
if not ok4 then log.raw("e2e-step2-linux: cold-state probe exited " .. tostring(rc4) .. " (best effort, not fatal)") end

-- 5 teardown leaves no straggling host process (386)
local ok5, rc5 = step({ PLAN, "script", "run", "scripts/lua/container-teardown-straggler-probe.lua" },
                      "02-straggler-probe.log", 5 * MIN)
if not ok5 then verdict.emit("violation:e2e-step2-linux:straggler-probe:rc=" .. tostring(rc5), 1) end

-- 6 the reset never touches the model cache: say so, not by omission (1181-bkem)
local cache = env.get("XDG_CACHE_HOME")
if cache == nil or cache == "" then cache = (env.get("HOME") or "") .. "/.cache" end
local models = cache .. "/tillandsias/models"
if fs.exists(models) then
    local du = proc.run{ argv = { "du", "-sh", models }, timeout_ms = 60000 }
    log.raw("models: " .. models .. " kept (" .. ((du.stdout or ""):match("^(%S+)") or "?") .. ")")
else
    log.raw("models: " .. models .. " absent")
end

verdict.emit("ok:e2e-step2-linux:6-steps", 0)
