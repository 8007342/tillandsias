#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2815-heta, spec:ci-release
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-no-direct-plan-bin-env.lua — the ratchet that keeps every reader of
-- TILLANDSIAS_PLAN_BIN on common.fixture.plan_binary()
-- (scripts/lua/check-no-direct-plan-bin-env.lua).
--
--   1 the live tree is clean
--   2 NEGATIVE CONTROL: a planted env.get reader is refused, by file and line
--   3 a planted alias reader (local getenv = os.getenv) is refused
--   4 the same reader at an allowlisted path passes
--   5 a comment naming the call, and a child env that WRITES the variable, pass
--   6 the shared resolver passes
--   7 the ratchet is wired into build.sh
--   8 a reader line carrying `plan-bin-env-ok: <reason>` passes
--   9 the marker with no reason is still refused
--  10 NEGATIVE CONTROL: a planted `or "tillandsias-plan"` PATH fallback is refused
--  11 a policy fixture's argv evaluated as data, and a cargo -p crate name, pass
--  12 a bare-name list at an allowlisted path passes
--
-- Usage: tillandsias-plan script run scripts/lua/test-no-direct-plan-bin-env.lua
-- Verdict: ok:no-direct-plan-bin-env-fixture:<n> arms | violation:... | refused:...

local fixture = require "common.fixture"
local T = fixture.new("no-direct-plan-bin-env-fixture")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "set TILLANDSIAS_PLAN_BIN, or run through build.sh's _run_lua_decider") end
local CHECK = ROOT .. "/scripts/lua/check-no-direct-plan-bin-env.lua"
-- COMPOSED, so this file is not itself a reader the ratchet would refuse.
local VAR = "TILLANDSIAS_" .. "PLAN_BIN"
local READER = 'local p = env.get("' .. VAR .. '") or ""\n'

local function run(rel)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME") }
    if rel then e.TILLANDSIAS_PLAN_BIN_RATCHET_ROOT = rel end
    local r = T:run{ PLAN, "script", "run", CHECK, cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 120000 }
    local o, se = (r.stdout or ""):gsub("\r", ""), (r.stderr or ""):gsub("\r", "")
    return { ok = r.status == "exited", rc = r.code, out = o, err = se,
        why = "status=" .. tostring(r.status) .. " rc=" .. tostring(r.code) .. " out=" .. o:sub(1, 300) .. " err=" .. se:sub(1, 400) }
end

local function tree(files)
    local d = T:git_repo()
    fs.mkdir(d.rel .. "/scripts/lua")
    fs.mkdir(d.rel .. "/lib/lua/common")
    for p, body in pairs(files) do fs.write(d.rel .. "/" .. p, body) end
    return d.rel
end

local x = run(nil)
T:arm("1 the live tree is clean", x.ok and x.rc == 0 and x.out:match("^ok:no%-direct%-plan%-bin%-env:%d+ checked") ~= nil, x.why)

x = run(tree{ ["scripts/lua/planted.lua"] = "-- planted\n" .. READER })
T:arm("2 NEGATIVE CONTROL a planted env.get reader is refused by file and line",
    x.ok and x.rc == 1 and x.out:find("violation:no-direct-plan-bin-env:1", 1, true) ~= nil
        and x.err:find("scripts/lua/planted.lua:2:", 1, true) ~= nil and x.err:find("remedy", 1, true) ~= nil, x.why)

x = run(tree{ ["lib/lua/common/planted.lua"] = 'local getenv = os.getenv\nlocal p = getenv("' .. VAR .. '")\n' })
T:arm("3 a planted alias reader is refused", x.ok and x.rc == 1
    and x.err:find("lib/lua/common/planted.lua:2:", 1, true) ~= nil, x.why)

x = run(tree{ ["scripts/lua/select-work-batch.lua"] = READER })
T:arm("4 the same reader at an allowlisted path passes", x.ok and x.rc == 0
    and x.out:find("ok:no-direct-plan-bin-env:", 1, true) ~= nil, x.why)

x = run(tree{ ["scripts/lua/benign.lua"] = '-- was: env.get("' .. VAR .. '")\nlocal e = { ' .. VAR .. ' = "/x" }\nenv.set("' .. VAR .. '", "/x")\n' })
T:arm("5 a comment and a writer are not readers", x.ok and x.rc == 0, x.why)

x = run(tree{ ["scripts/lua/good.lua"] = 'local p = require("common.fixture").plan_binary()\n' })
T:arm("6 the shared resolver passes", x.ok and x.rc == 0, x.why)

local b = fs.read("build.sh") or ""
T:arm("7 the ratchet is wired into build.sh", b:find("scripts/lua/check-no-direct-plan-bin-env.lua", 1, true) ~= nil, "not in build.sh")

x = run(tree{ ["scripts/lua/marked.lua"] = 'local p = env.get("' .. VAR .. '") -- plan-bin-env-ok: foreign root\n' })
T:arm("8 a reader marked with a reason passes", x.ok and x.rc == 0, x.why)

x = run(tree{ ["scripts/lua/bare.lua"] = 'local p = env.get("' .. VAR .. '") -- plan-bin-env-ok:\n' })
T:arm("9 the marker with no reason is refused", x.ok and x.rc == 1 and x.err:find("scripts/lua/bare.lua:1:", 1, true) ~= nil, x.why)

-- COMPOSED, as VAR is: this file names the bare binary only as data.
local BIN = "tillandsias" .. "-plan"
x = run(tree{ ["scripts/lua/fallback.lua"] = '-- planted\nlocal PLAN = named or "' .. BIN .. '"\n' })
T:arm("10 NEGATIVE CONTROL a planted bare PATH fallback is refused by file and line",
    x.ok and x.rc == 1 and x.err:find("bare tillandsias-plan spawn or fallback: scripts/lua/fallback.lua:2:", 1, true) ~= nil, x.why)

x = run(tree{ ["scripts/lua/policy-data.lua"] = 'x = eval{ "' .. BIN .. '", "policy", "consent", "grant" }\n'
    .. 'local b = { "cargo", "build", "-p", "' .. BIN .. '" }\n' })
T:arm("11 a policy-data argv and a crate name pass", x.ok and x.rc == 0, x.why)

x = run(tree{ ["scripts/lua/test-forge-plan-bin-staging.lua"] = 'for _, c in ipairs({ "tillandsias-otp", "' .. BIN .. '" }) do end\n' })
T:arm("12 a bare-name list at an allowlisted path passes", x.ok and x.rc == 0, x.why)

T:finish()
