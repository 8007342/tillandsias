#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:721-77yu, order:2706-pxc6
-- @env PATH HOME
-- inputs: scripts/lua/check-litmus-pin-claims.lua lib/lua/common/
--
-- test-check-litmus-pin-claims.lua — fixture for scripts/lua/check-litmus-pin-claims.lua
-- (the .sh until 2706-pxc6). Each arm is a scratch tree named through the
-- guard's own seams (TILLANDSIAS_PIN_SCAN_DIR / _LITMUS_DIR / _LITMUS_BINDINGS).
-- Every synthetic test name is ASSEMBLED, so this file makes no claim itself.
--
--   1 a claim on a declared, bound test passes and is counted
--   2 NEGATIVE a claim on an undeclared name is refused by name (unresolvable)
--   3 NEGATIVE a declared but unbound test is refused (unbound)
--   4 a name wrapped across lines (a trailing `-` that ends the line) is not a claim
--   5 an absent scan dir answers ok with 0 checked, and says so
--   6 the real tree passes
--   7 MUTANT a guard that skips the declared-name test fails arm 2 (it no longer
--     names the claim unresolvable)
--
-- Verdict: ok:check-litmus-pin-claims:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("check-litmus-pin-claims")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local SUBJECT = "scripts/lua/check-litmus-pin-claims.lua"
local L = "lit" .. "mus:" -- assembled: this file claims nothing

local function tree(script, names, bound)
    local d = T:scratch()
    fs.mkdir(d.rel .. "/s"); fs.mkdir(d.rel .. "/lt")
    fs.write(d.rel .. "/s/a.sh", "#!/usr/bin/env bash\n" .. script)
    for _, n in ipairs(names) do fs.write(d.rel .. "/lt/" .. n .. ".yaml", "name: " .. L .. n .. "\n") end
    local b = { "specs:" }
    for _, n in ipairs(bound) do b[#b + 1] = "  - " .. L .. n end
    fs.write(d.rel .. "/b.yaml", table.concat(b, "\n") .. "\n")
    return d
end
local function run(d, subject, scan)
    local r = T:run{ PLAN, "script", "run", subject or SUBJECT, env_unset = { "TILLANDSIAS_*" },
        env = d and { TILLANDSIAS_PIN_SCAN_DIR = d.abs .. "/" .. (scan or "s"), TILLANDSIAS_LITMUS_DIR = d.abs .. "/lt",
            TILLANDSIAS_LITMUS_BINDINGS = d.abs .. "/b.yaml" } or nil, timeout_ms = 120000 }
    local lines = text.lines(text.trim(r.stdout or ""))
    return lines[#lines] or "", r.code, r.stderr or ""
end

-- 1
local v, c = run(tree("# pinned by " .. L .. "fx-alpha\n", { "fx-alpha" }, { "fx-alpha" }))
T:arm("1 a claim on a declared, bound test passes", c == 0 and v == "ok:litmus-pin-claims:1 checked", v)

-- 2
local UNRES = tree("# pinned by " .. L .. "fx-ghost\n", { "fx-alpha" }, { "fx-alpha" })
local e
v, c, e = run(UNRES)
T:arm("2 NEGATIVE an undeclared name is refused by name",
    c == 1 and v == "violation:litmus-pin-unresolvable:1" and text.contains(e, "claims " .. L .. "fx-ghost — no litmus test declares that name."), v)

-- 3
v, c, e = run(tree("# pinned by " .. L .. "fx-beta\n", { "fx-beta" }, { "fx-other" }))
T:arm("3 NEGATIVE a declared but unbound test is refused",
    c == 1 and v == "violation:litmus-pin-unbound:1" and text.contains(e, "the test exists but no spec binds it"), v)

-- 4
v, c, e = run(tree("# see " .. L .. "fx-wrapped-\n# name continues here\n", {}, {}))
T:arm("4 a line-wrapped name is not a claim", c == 0 and v == "ok:litmus-pin-claims:0 checked"
    and text.contains(e, "1 line-wrapped token(s) skipped"), v)

-- 5
v, c, e = run(tree("", {}, {}), nil, "no-such-dir")
T:arm("5 an absent scan dir is ok with 0 checked, and says so", c == 0 and v == "ok:litmus-pin-claims:0 checked"
    and text.contains(e, "nothing to check"), v)

-- 6
v, c = run(nil)
T:arm("6 the real tree passes", c == 0 and v:find("^ok:litmus%-pin%-claims:%d+ checked$") ~= nil, v)

-- 7
local src = fs.read(SUBJECT) or ""
local mut = src:gsub("if not existing%[tok%] then", "if false then", 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/pin.lua", mut)
v, c = run(UNRES, M.rel .. "/pin.lua")
T:arm("7 MUTANT a guard skipping the declared-name test no longer names arm 2's claim unresolvable",
    mut ~= src and v ~= "violation:litmus-pin-unresolvable:1", v)

T:finish()
