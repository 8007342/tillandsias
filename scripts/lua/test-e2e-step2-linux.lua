#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2783-xzrz
-- inputs: scripts/lua/e2e-step2-linux.lua scripts/plan-binary-probe.sh lib/lua/common/ crates/tillandsias-plan/
-- @env PATH HOME
--
-- test-e2e-step2-linux.lua — hermetic fixture for scripts/lua/e2e-step2-linux.lua,
-- the Linux smoke's step-2 destroy path. Nothing real is reset: the subject's
-- plan binary (TILLANDSIAS_E2E_STEP2_PLAN) and credential clearer
-- (TILLANDSIAS_E2E_STEP2_CLEAR) are stubs that log each call and fail the step
-- named by TILLANDSIAS_STUB_FAIL.
--
--   1 GREEN       every step passes -> ok:e2e-step2-linux:6-steps; the five step logs
--                 and reset_exit=0 written; calls in order; the reset ran under the
--                 build-install-smoke-e2e lock with the lock log in the log dir;
--                 a present models dir is reported kept
--   2 APPLY RED   reset --apply fails -> rc 1, violation:...:reset-apply, nothing after it ran
--   3 VERIFY RED  reset --verify fails -> rc 1, violation:...:reset-verify
--   4 STRAGGLER   the straggler probe fails -> rc 1, violation:...:straggler-probe
--   5 CLEAR RED   the clearer fails -> rc 0 (best effort), named in the output; the
--                 probe after it still ran; an absent models dir is reported absent
--   6 COLD RED    the cold-state probe fails -> rc 0 (best effort), named
--   7 MUTANTS     a copy of the subject with each fatal branch removed goes green
--                 where its arm wants red (reset-apply, reset-verify, straggler-probe)
--
-- GRAMMAR ok:e2e-step2-linux-fixture:<n> | violation:e2e-step2-linux-fixture:<n>
--       | skip:e2e-step2-linux-fixture:no-plan-binary

local fixture = require "common.fixture"
local T = fixture.new("e2e-step2-linux-fixture")
local ROOT = fixture.repo_root()
local SUBJECT = "scripts/lua/e2e-step2-linux.lua"
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end
local PATH = env.get("PATH") or "/usr/bin:/bin"

local W = T:scratch("stubs")
fs.write(W.rel .. "/plan", [==[#!/usr/bin/env bash
d="$TILLANDSIAS_STUB_DIR"
[ "$1" = "--version" ] && { echo "stub-plan 0"; exit 0; }
if [ "$1" = "lock" ]; then
    echo "lock:$4:${TILLANDSIAS_SMOKE_LOCK_LOG:-unset}" >> "$d/calls"
    shift 5; exec "$@"
fi
key=unknown
case "$3" in
    *tillandsias-substrate-reset.lua) [ "$5" = "--apply" ] && key=reset-apply || key=reset-verify ;;
    *probe-credential-cold-state.lua) key=cold-state ;;
    *container-teardown-straggler-probe.lua) key=straggler ;;
esac
echo "$key" >> "$d/calls"
echo "stub:$key"
[ "${TILLANDSIAS_STUB_FAIL:-}" = "$key" ] && exit 3
exit 0
]==])
fs.write(W.rel .. "/clear.sh", [==[d="$TILLANDSIAS_STUB_DIR"
echo clear >> "$d/calls"
echo "stub:clear"
[ "${TILLANDSIAS_STUB_FAIL:-}" = "clear" ] && exit 4
exit 0
]==])
T:must{ "chmod", "+x", W.abs .. "/plan" }

-- One run of <subject> with <fail> injected; returns rc, output, calls, the log dir.
local function go(fail, subject, with_models)
    local D = T:scratch("run")
    fs.mkdir(D.rel .. "/stub")
    fs.mkdir(D.rel .. "/cache")
    if with_models then fs.mkdir(D.rel .. "/cache/tillandsias/models") end
    local r = T:run{ PLAN, "script", "run", subject or SUBJECT, "--", D.rel .. "/logs", cwd = ROOT,
        env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" },
        env = { PATH = PATH, HOME = D.abs, XDG_CACHE_HOME = D.abs .. "/cache",
                TILLANDSIAS_E2E_STEP2_PLAN = W.abs .. "/plan",
                TILLANDSIAS_E2E_STEP2_CLEAR = W.abs .. "/clear.sh",
                TILLANDSIAS_STUB_DIR = D.abs .. "/stub",
                TILLANDSIAS_STUB_FAIL = fail or "" },
        timeout_ms = 120000 }
    local o = (r.stdout or "") .. (r.stderr or "")
    local calls = fs.exists(D.rel .. "/stub/calls") and fs.read(D.rel .. "/stub/calls") or ""
    return r.code, o, calls, D
end

-- 1 GREEN
do
    local rc, o, calls, D = go(nil, nil, true)
    local L = D.rel .. "/logs/"
    local files = true
    for _, f in ipairs({ "02-reset.log", "02-reset-exit.txt", "02-empty-store.txt", "02-clear-credentials.log",
                         "02-credential-state.txt", "02-straggler-probe.log" }) do
        if not fs.exists(L .. f) then files = false end
    end
    local want = "lock:build-install-smoke-e2e:" .. D.rel .. "/logs/00-smoke-lock.log\nreset-apply\nreset-verify\nclear\ncold-state\nstraggler\n"
    T:arm("1 green -> ok:6-steps, logs written, calls in order under the lock, models kept",
        rc == 0 and o:find("ok:e2e-step2-linux:6-steps", 1, true) and files
            and (fs.read(L .. "02-reset-exit.txt") or "") == "reset_exit=0\n"
            and (fs.read(L .. "02-reset.log") or ""):find("stub:reset-apply", 1, true)
            and calls == want and o:find("models: .*/cache/tillandsias/models kept") ~= nil,
        "rc=" .. tostring(rc) .. " calls=" .. calls .. " out=" .. o:sub(1, 600))
end

-- 2-4 fatal steps
for _, c in ipairs({ { "2", "reset-apply", "reset-apply", "reset-apply\n" },
                     { "3", "reset-verify", "reset-verify", nil },
                     { "4", "straggler", "straggler-probe", nil } }) do
    local rc, o, calls = go(c[2])
    local stopped = c[4] == nil or calls:gsub("^lock:[^\n]*\n", "") == c[4]
    T:arm(c[1] .. " " .. c[2] .. " red -> rc 1, violation:e2e-step2-linux:" .. c[3],
        rc == 1 and o:find("violation:e2e-step2-linux:" .. c[3], 1, true) ~= nil and stopped,
        "rc=" .. tostring(rc) .. " calls=" .. calls .. " out=" .. o:sub(1, 400))
end

-- 5-6 best-effort steps
do
    local rc, o, calls = go("clear")
    T:arm("5 clearer red -> rc 0, named best effort, later steps ran, models absent",
        rc == 0 and o:find("credential clearer exited 4", 1, true) ~= nil and calls:find("straggler", 1, true) ~= nil
            and o:find("models: .*/cache/tillandsias/models absent") ~= nil,
        "rc=" .. tostring(rc) .. " out=" .. o:sub(1, 400))
    rc, o = go("cold-state")
    T:arm("6 cold-state probe red -> rc 0, named best effort",
        rc == 0 and o:find("cold-state probe exited 3", 1, true) ~= nil,
        "rc=" .. tostring(rc) .. " out=" .. o:sub(1, 400))
end

-- 7 mutants: drop each fatal branch; its arm must then see a green
do
    local src = fs.read(SUBJECT) or ""
    local M = T:scratch("mutants")
    for _, m in ipairs({ { "ok1", "reset-apply" }, { "ok2", "reset-verify" }, { "ok5", "straggler" } }) do
        local line = "if not " .. m[1] .. " then verdict.emit"
        local mutant, n = src:gsub("\n" .. line:gsub("%p", "%%%0") .. "[^\n]*", "\n-- mutant")
        local path = M.rel .. "/mutant-" .. m[1] .. ".lua"
        fs.write(path, mutant)
        local rc = go(m[2], path)
        T:arm("7 mutant without the " .. m[2] .. " branch is caught (goes green where the arm wants red)",
            n == 1 and rc == 0 and mutant ~= src, "replaced=" .. n .. " rc=" .. tostring(rc))
    end
end

T:finish()
