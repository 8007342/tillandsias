#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2736-8vbc, spec:ci-release
--
-- test-litmus-bound-or-tombstoned.lua — check-litmus-bound-or-tombstoned.lua
-- refuses a litmus that is neither bound in a bindings registry nor
-- tombstoned, keeps its CARRIED list shrink-only, and refuses a sweep or a
-- registry too small to judge anything.
--
--   1 the committed corpus is accepted (rc 0) with >= 650 files read
--   2 NEGATIVE CONTROL: an unbound, untombstoned litmus is refused (rc 1)
--   3 the same litmus bound in a registry is accepted (rc 0)
--   4 the same litmus tombstoned (@tombstone + status: retired) is accepted
--   5 NEGATIVE CONTROL: @tombstone without status: retired is refused
--   6 NEGATIVE CONTROL: tombstoned AND bound is refused
--   7 NEGATIVE CONTROL: a registry that parses to zero names is refused
--   8 NEGATIVE CONTROL: a directory missing a CARRIED file reports it stale
--   9 NEGATIVE CONTROL: a directory with every CARRIED file but < 650 files is
--     refused on population
--
-- Usage: tillandsias-plan script run scripts/lua/test-litmus-bound-or-tombstoned.lua
-- Verdict: ok:litmus-bound-or-tombstoned-fixture:9 arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("litmus-bound-or-tombstoned-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local CHECK = "scripts/lua/check-litmus-bound-or-tombstoned.lua"

local function run(target, bindings)
    local argv = { PLAN, "script", "run", CHECK }
    if target then argv[#argv + 1] = "--"; argv[#argv + 1] = target end
    if bindings then argv[#argv + 1] = bindings end
    local r = proc.run{ argv = argv, cwd = ROOT, env_unset = { "TILLANDSIAS_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") }, timeout_ms = 120000 }
    local o = (r.stdout or "") .. (r.stderr or "")
    return r.code, o, "rc=" .. tostring(r.code) .. " " .. o:sub(1, 400)
end

local REG_WITH = "version: '1.0'\nspecs:\n- spec_id: demo\n  litmus_tests:\n  - litmus:demo-2736\n"
local REG_OTHER = "version: '1.0'\nspecs:\n- spec_id: demo\n  litmus_tests:\n  - litmus:someone-else\n"
local LIVE = "name: litmus:demo-2736\nspec: demo\nphase: pre-build\nstatus: active\ncritical_path: []\n"
local TOMB = "# @tombstone retired:demo moved to scripts/lua/check-x.lua\nname: litmus:demo-2736\nspec: demo\nphase: retired\nstatus: retired\n"
local HALF = "# @tombstone retired:demo\nname: litmus:demo-2736\nspec: demo\nphase: pre-build\nstatus: active\n"

local function one(body, reg)
    local d = T:scratch()
    fs.write(d.rel .. "/litmus-demo-2736.yaml", body)
    fs.write(d.rel .. "/bindings.yaml", reg)
    return run(d.rel .. "/litmus-demo-2736.yaml", d.rel .. "/bindings.yaml")
end

local c, o, why = run()
local n = tonumber(o:match("ok:litmus%-bound%-or%-tombstoned:(%d+) files") or "")
T:arm("1 the committed corpus is accepted with >= 650 files read", c == 0 and n ~= nil and n >= 650, why)

c, o, why = one(LIVE, REG_OTHER)
T:arm("2 NEGATIVE CONTROL: an unbound, untombstoned litmus is refused",
    c == 1 and o:find("bound under no spec", 1, true) ~= nil, why)
c, o, why = one(LIVE, REG_WITH)
T:arm("3 the same litmus bound in a registry is accepted", c == 0, why)
c, o, why = one(TOMB, REG_OTHER)
T:arm("4 the same litmus tombstoned is accepted", c == 0 and o:find("1 tombstoned", 1, true) ~= nil, why)
c, o, why = one(HALF, REG_OTHER)
T:arm("5 NEGATIVE CONTROL: @tombstone without status: retired is refused",
    c == 1 and o:find("not `status: retired`", 1, true) ~= nil, why)
c, o, why = one(TOMB, REG_WITH)
T:arm("6 NEGATIVE CONTROL: tombstoned AND bound is refused", c == 1 and o:find("tombstoned AND bound", 1, true) ~= nil, why)
c, o, why = one(LIVE, "version: '1.0'\nspecs: []\n")
T:arm("7 NEGATIVE CONTROL: a registry that parses to zero names is refused",
    c == 1 and o:find("no-bindings-read", 1, true) ~= nil, why)

-- 8: a directory with one bound file: every CARRIED file is absent, so stale
local d8 = T:scratch("stale")
fs.write(d8.rel .. "/litmus-demo-2736.yaml", LIVE)
fs.write(d8.rel .. "/bindings.yaml", REG_WITH)
c, o, why = run(d8.rel, d8.rel .. "/bindings.yaml")
-- Any CARRIED name will do; read the first from the guard so this arm does not
-- break each time a carried file is fixed (it named mount-cleanup, tombstoned by 2752-8ci7).
local FIRST_CARRIED = fs.read(CHECK):match('%["(litmus%-[^"]+%.yaml)"%] = true')
T:arm("8 NEGATIVE CONTROL: a directory missing a CARRIED file reports it stale",
    c == 1 and FIRST_CARRIED ~= nil and o:find(tostring(FIRST_CARRIED) .. ": carried in CARRIED but no longer fails", 1, true) ~= nil, why)

-- 9: every CARRIED file present (still failing against the real registry) plus
-- one bound file: no hits left, so the population floor is what refuses
local d9 = T:scratch("pop")
local src = fs.read(CHECK)
local copied = 0
for base in src:gmatch('%["(litmus%-[^"]+%.yaml)"%] = true') do
    fs.write(d9.rel .. "/" .. base, fs.read("openspec/litmus-tests/" .. base))
    copied = copied + 1
end
c, o, why = run(d9.rel)
T:arm("9 NEGATIVE CONTROL: all " .. copied .. " CARRIED files but < 650 read is refused on population",
    copied >= 1 and c == 1 and o:find("refused:litmus-bound-or-tombstoned:population:" .. copied .. " files", 1, true) ~= nil, why)

T:finish()
