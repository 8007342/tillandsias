#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2793-69kq
-- inputs: scripts/lua/check-litmus-bindings-sorted.lua openspec/litmus-bindings.yaml lib/lua/common/ crates/tillandsias-plan/
--
-- test-check-litmus-bindings-sorted.lua — the guard that keeps every litmus_tests
-- list in openspec/litmus-bindings.yaml in byte order (2793-69kq), and the property
-- it exists for: two PRs binding different litmus merge without a conflict.
--
--   1 REAL       the real registry -> ok
--   2 UNSORTED   a list out of order -> violation naming its spec
--   3 DUPLICATE  an id twice -> violation duplicate=<id>; --fix refuses and leaves the file alone
--   4 MALFORMED  an entry that is not `  - litmus:<id>` -> violation malformed=...
--   5 FIX        --fix sorts, a comment travels with the entry after it, every other line is unchanged, and the result passes
--   6 MERGE      on a sorted list two branches adding different ids merge cleanly; the old habit
--                (both appending at the end) conflicts, which is the control
--   7 MUTANT     the guard without its order comparison passes arm 2's list
--
-- GRAMMAR ok:check-litmus-bindings-sorted:<n> arms | violation:check-litmus-bindings-sorted:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("check-litmus-bindings-sorted")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local D = "scripts/lua/check-litmus-bindings-sorted.lua"
local S = T:scratch("w")

local function run(file, extra, decider)
    local argv = { PLAN, "script", "run", decider or D, refusal_ok = true, timeout_ms = 60000,
        env_unset = { "TILLANDSIAS_*" }, env = {} }
    if extra then argv[#argv + 1] = "--"; argv[#argv + 1] = extra end
    if file then argv.env.TILLANDSIAS_LITMUS_BINDINGS = file end
    local r = T:run(argv)
    local last = ""
    for l in ((r.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then last = l end end
    return r.code, last
end

local function registry(lists)
    local t = { "version: '1.0'", "specs:" }
    for _, s in ipairs(lists) do
        t[#t + 1] = "- spec_id: " .. s[1]
        t[#t + 1] = "  status: active"
        t[#t + 1] = "  litmus_tests:"
        for _, l in ipairs(s[2]) do t[#t + 1] = l end
        t[#t + 1] = "  coverage_ratio: 50"
    end
    return table.concat(t, "\n") .. "\n"
end

-- 1
local c1, o1 = run()
T:arm("1 REAL the real registry is sorted", c1 == 0 and o1:find("^ok:litmus%-bindings%-sorted:%d+ lists,%d+ bindings$") ~= nil, o1)

-- 2
local UNS = registry{ { "alpha", { "  - litmus:a-one", "  - litmus:c-three" } },
    { "beta", { "  - litmus:z-last", "  - litmus:b-two" } } }
fs.write(S.rel .. "/uns.yaml", UNS)
local c2, o2 = run(S.rel .. "/uns.yaml")
T:arm("2 UNSORTED names its spec and only its spec", c2 == 1 and o2 == "violation:litmus-bindings-sorted:beta:unsorted", o2)

-- 3
local DUP = registry{ { "alpha", { "  - litmus:a-one", "  - litmus:a-one", "  - litmus:b-two" } } }
fs.write(S.rel .. "/dup.yaml", DUP)
local c3, o3 = run(S.rel .. "/dup.yaml")
local c3f, o3f = run(S.rel .. "/dup.yaml", "--fix")
T:arm("3 DUPLICATE refused, and --fix does not dedupe or touch the file",
    c3 == 1 and o3 == "violation:litmus-bindings-sorted:alpha:duplicate=litmus:a-one" and c3f == 1
    and fs.read(S.rel .. "/dup.yaml") == DUP, o3 .. " | " .. o3f)

-- 4
local MAL = registry{ { "alpha", { "  - litmus:a-one", "  - lit:b two" } } }
fs.write(S.rel .. "/mal.yaml", MAL)
local c4, o4 = run(S.rel .. "/mal.yaml")
T:arm("4 MALFORMED an entry that is not a litmus id is refused", c4 == 1 and o4:find("^violation:litmus%-bindings%-sorted:alpha:malformed=") ~= nil, o4)

-- 5
local FIXME = registry{ { "beta", { "  - litmus:z-last", "  # why b-two is bound", "  - litmus:b-two", "  # trailing note" } } }
fs.write(S.rel .. "/fix.yaml", FIXME)
local c5, o5 = run(S.rel .. "/fix.yaml", "--fix")
local after = fs.read(S.rel .. "/fix.yaml") or ""
local want = registry{ { "beta", { "  # why b-two is bound", "  - litmus:b-two", "  - litmus:z-last", "  # trailing note" } } }
local c5b, o5b = run(S.rel .. "/fix.yaml")
T:arm("5 FIX sorts, the comment travels with its entry, nothing else moves, and the result passes",
    c5 == 0 and o5 == "ok:litmus-bindings-sorted:fixed:1 lists" and after == want and c5b == 0, o5 .. " | " .. o5b)

-- 6
local function merge_world(tag, base, left, right)
    local R = T:git_repo(tag)
    local function git(...)
        local a = { "git", "-C", R.abs, "-c", "user.name=t", "-c", "user.email=t@t" }
        for _, x in ipairs{ ... } do a[#a + 1] = x end
        return T:run(a)
    end
    fs.write(R.rel .. "/b.yaml", registry{ { "ci-release", base } }); git("add", "b.yaml"); git("commit", "-qm", "base")
    git("checkout", "-qb", "left"); fs.write(R.rel .. "/b.yaml", registry{ { "ci-release", left } }); git("commit", "-qam", "left")
    git("checkout", "-q", "main"); git("checkout", "-qb", "right"); fs.write(R.rel .. "/b.yaml", registry{ { "ci-release", right } }); git("commit", "-qam", "right")
    return git("merge", "-q", "--no-edit", "left").code
end
local base = { "  - litmus:alpha", "  - litmus:kappa", "  - litmus:omega" }
local sorted_rc = merge_world("sorted", base,
    { "  - litmus:alpha", "  - litmus:delta", "  - litmus:kappa", "  - litmus:omega" },
    { "  - litmus:alpha", "  - litmus:kappa", "  - litmus:omega", "  - litmus:zeta" })
local append_rc = merge_world("append", base,
    { "  - litmus:alpha", "  - litmus:kappa", "  - litmus:omega", "  - litmus:delta" },
    { "  - litmus:alpha", "  - litmus:kappa", "  - litmus:omega", "  - litmus:zeta" })
T:arm("6 MERGE sorted inserts of different ids merge cleanly; two appends at the end conflict (control)",
    sorted_rc == 0 and append_rc ~= 0, "sorted=" .. tostring(sorted_rc) .. " append=" .. tostring(append_rc))

-- 7
local src = fs.read(D) or ""
local mutant, n = src:gsub("if ids%[k %- 1%] >= ids%[k%] then sorted = false; break end", "", 1)
fs.write(S.rel .. "/mutant.lua", mutant)
local c7, o7 = run(S.rel .. "/uns.yaml", nil, S.rel .. "/mutant.lua")
T:arm("7 MUTANT without the order comparison arm 2's list passes (arm 2 catches it)", n == 1 and c7 == 0, "replaced=" .. n .. " " .. o7)

T:finish()
