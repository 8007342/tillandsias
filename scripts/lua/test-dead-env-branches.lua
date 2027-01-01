#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:829-dkuc, order:1167-ga24, order:2712-rx5c
--
-- test-dead-env-branches.lua — the dead-env-branch detector's planted-fixture
-- controls, and a mutant that must be caught by them.
--
--   1 SELF-TEST  scripts/lua/check-dead-env-branches.lua --self-test passes
--                (14 controls: dead named; assigned, documented and tunable
--                spared; env-prefix, Rust-default, Rust-doc, wrapper-set and
--                self-quote shapes; evidence anchored to its own variable)
--   2 MUTANT     a copy whose Rust statements ignore a nonempty .unwrap_or
--                default reports the planted tunable as dead, and its
--                self-test FAILS naming that control
--
-- Usage: tillandsias-plan script run scripts/lua/test-dead-env-branches.lua
-- Verdict: ok:dead-env-branches-fixture:2 arms | violation:dead-env-branches-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("dead-env-branches-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local ROOT = fixture.repo_root()
local CHECK = "scripts/lua/check-dead-env-branches.lua"

local function selftest(path)
    local r = proc.run{ argv = { PLAN, "script", "run", path, "--", "--self-test" }, cwd = ROOT, timeout_ms = 120000 }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end

local rc, o = selftest(ROOT .. "/" .. CHECK)
T:arm("1 SELF-TEST the detector's planted controls pass", rc == 0 and text.contains(o, "SELF-TEST PASS"), "rc=" .. tostring(rc) .. " " .. o:sub(1, 600))

local src = fs.read(CHECK)
local site = 'and not (buf:find("%.unwrap_or%([^)]") or buf:find("%.unwrap_or_else%([^)]"))'
local s1, e1 = src:find(site, 1, true)
if not s1 then
    T:arm("2 MUTANT the mutation site exists (else the mutant never applies)", false, "site not found in " .. CHECK)
else
    local m = T:scratch("mutant")
    fs.write(m.rel .. "/check-dead-env-branches.lua", src:sub(1, s1 - 1) .. "and true" .. src:sub(e1 + 1))
    rc, o = selftest(m.abs .. "/check-dead-env-branches.lua")
    T:arm("2 MUTANT ignoring a Rust nonempty default fails the self-test on the tunable control",
        rc == 1 and text.contains(o, "rust env::var with nonempty default wrongly reported dead"), "rc=" .. tostring(rc) .. " " .. o:sub(1, 600))
end
T:finish()
