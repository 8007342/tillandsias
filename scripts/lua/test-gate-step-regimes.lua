-- @trace order:1302-7j8p, order:2221-vjqb, order:2370-euvb, spec:ci-release
--
-- test-gate-step-regimes.lua — scripts/check-gate-step-regimes.sh over throwaway step
-- directories, never the live one: it must not go red mid-backfill, nor green because the
-- fleet happens to be finished. Ported from the .sh (2370-euvb).
--
--   1 a step with no record is NAMED, not merely counted
--   2 a step with a darwin record passes
--   3 THE ARM THAT MATTERS: a linux-only record is still single-regime, and it says why
--   4 CONTROL: a NAMED SKIP from the other regime counts, or a step that cannot run there
--     could never finish honestly
--   5 a bad SECOND record refuses the step by name (the checker once read only the first)
--   6 a darwin AND an msys record pass, and both regimes are reported
--
-- Verdict: ok:gate-step-regimes-fixture:<n>/<n> | violation:gate-step-regimes-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("gate-step-regimes-fixture")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local CHECK = "scripts/check-gate-step-regimes.sh"
if not fs.exists(CHECK) then T:skip("checker-absent") end
local W = T:scratch()
local n = 0
local function check(...)
    n = n + 1
    local dir = "/a" .. n
    fs.mkdir(W.rel .. dir)
    local s = 'STEP_DESC="probe"\nSTEP_SCRIPT="scripts/true.sh"\nSTEP_ERROR="probe failed"\nSTEP_OK="probe ok"\n'
    for _, v in ipairs({ ... }) do s = s .. 'STEP_SECOND_REGIME="' .. v .. '"\n' end
    fs.write(W.rel .. dir .. "/100-probe.step", s)
    local r = T:run{ SH, ROOT .. "/" .. CHECK, W.abs .. dir, cwd = ROOT, env_unset = { "TILLANDSIAS_*" } }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local function has(o, s) return o:find(s, 1, true) ~= nil end
local function line(o, l) return has("\n" .. o .. "\n", "\n" .. l .. "\n") end
local function got(rc, o) return "rc=" .. tostring(rc) .. " " .. o end
local DARWIN = "macneo 2026-09-22 darwin ok:probe-passed"
local NAMED = "violation:gate-step-single-regime:100-probe.step"
local rc, o = check()
T:arm("1 an unrecorded step is refused by name", rc ~= 0 and has(o, NAMED), got(rc, o))
rc, o = check(DARWIN)
T:arm("2 a recorded step passes", rc == 0 and line(o, "ok:gate-step-regimes:1"), got(rc, o))
rc, o = check("lenovinha 2026-09-22 linux ok:probe-passed")
T:arm("3 a linux-only record is single-regime, and it says why", rc ~= 0 and has(o, "is-not-a-second-regime"), got(rc, o))
rc, o = check("macneo 2026-09-22 darwin skip:no-podman-on-darwin")
T:arm("4 CONTROL a named skip counts", rc == 0, got(rc, o))
for _, bad in ipairs{ "lenovinha 2026-11-22 linux ok:probe", "yolanda 22-11-2026 msys ok:probe", "yolanda" } do
    rc, o = check(DARWIN, bad)
    T:arm("5 a bad second record is refused by name: " .. bad, rc ~= 0 and has(o, NAMED .. ":"), got(rc, o))
end
rc, o = check(DARWIN, "yolanda 2026-11-21 msys ok:probe-passed")
T:arm("6 a darwin and an msys record pass and are both reported", rc == 0 and line(o, "ok:gate-step-regimes:1") and has(o, "regimes: darwin=1 msys=1"), got(rc, o))
T:finish({ ok = function(k) return "ok:gate-step-regimes-fixture:" .. k .. "/" .. k end })
