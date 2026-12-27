#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2768-ys8s
-- @env PATH HOME TMPDIR
--
-- test-common-proc-outcome.lua — lib/lua/common/proc.lua types a process
-- outcome once (ran / failed / could-not-run), and its pilot,
-- check-added-test-is-referenced.lua, REFUSES when git cannot run instead of
-- printing ok.
--
--   A  outcome() on real proc.run results: a 0 exit is ran, a non-zero exit is
--      failed, a missing program is could-not-run, a timeout is could-not-run
--   B  outcome() on the statuses this host cannot cheaply produce (signaled,
--      clipped capture, policy refusal, an unknown status): could-not-run,
--      never ran or failed
--   C  the pilot with no git on PATH refuses by name
--      (refused:added-test-referenced:git-could-not-run), NOT ok
--   D  control for C: the same run with git on PATH answers ok/advisory, so
--      C's refusal is about git and not about the setup
--   E-G the shrink-only ratchet (check-proc-outcome-ratchet.lua) in a scratch
--      root: the floor as it stands is ok; a NEW unread decider is refused;
--      a FIXED one left in the floor is refused (stale)
--
-- Mutation it catches: reverting the pilot's git() to `r.code == 0` makes C
-- print ok:added-test-referenced:0 checked (the 2026-12-10 false green).
--
-- GRAMMAR ok:common-proc-outcome:<n> arms | violation:common-proc-outcome:<n>-failed
local fixture = require "common.fixture"
local cp = require "common.proc"
local T = fixture.new("common-proc-outcome")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN end

-- A
local function o(spec) return (cp.run(spec)).outcome end
T:arm("A a zero exit is ran", o{ argv = { "git", "--version" }, timeout_ms = 20000 } == "ran")
T:arm("A a non-zero exit is failed", o{ argv = { "git", "rev-parse", "--verify", "--quiet", "no-such-ref-2768^{commit}" }, cwd = ROOT, timeout_ms = 20000 } == "failed")
local miss = cp.run{ argv = { "definitely-not-a-program-2768" }, timeout_ms = 20000 }
T:arm("A a program that cannot start is could-not-run, with a why", miss.outcome == "could-not-run" and (miss.why or ""):find("could not start", 1, true) ~= nil,
    "outcome=" .. tostring(miss.outcome) .. " why=" .. tostring(miss.why))
T:arm("A a timeout is could-not-run", o{ argv = { "/bin/sleep", "5" }, timeout_ms = 200 } == "could-not-run")

-- B
local function c(r) return (cp.outcome(r)) end
T:arm("B a signal is could-not-run", c{ status = "signaled", signal = 9 } == "could-not-run")
T:arm("B a clipped capture is could-not-run even at exit 0", c{ status = "exited", code = 0, truncated = true } == "could-not-run")
T:arm("B a policy refusal is could-not-run", c{ status = "policy_denied", ok = false, rule_id = "x" } == "could-not-run"
    and c{ status = "policy_consent_required", ok = false } == "could-not-run")
T:arm("B an unknown status is could-not-run", c{ status = "something-new" } == "could-not-run")

-- C and D
local W = T:scratch("nogit")
local PILOT = "scripts/lua/check-added-test-is-referenced.lua"
local function pilot(path)
    local r = T:run{ PLAN, "script", "run", PILOT, cwd = ROOT, timeout_ms = 300000,
        env = { PATH = path, HOME = env.get("HOME") or W.abs, TILLANDSIAS_REPO_ROOT = ROOT } }
    return r, (r.stdout or "") .. (r.stderr or "")
end
local rc, oc = pilot(W.abs)
T:arm("C with no git on PATH the pilot refuses by name, not ok",
    rc.code ~= 0 and oc:find("refused:added-test-referenced:git-could-not-run", 1, true) ~= nil
        and not oc:find("ok:added-test-referenced", 1, true),
    "rc=" .. tostring(rc.code) .. " out=" .. oc:sub(-400))
local rd, od = pilot(env.get("PATH") or "/usr/bin:/bin")
T:arm("D control: with git on PATH it answers (ok or advisory)",
    rd.code == 0 and (od:find("ok:added-test-referenced", 1, true) or od:find("advisory:added-test-unreferenced", 1, true)) ~= nil,
    "rc=" .. tostring(rd.code) .. " out=" .. od:sub(-400))


-- E-G: the shrink-only ratchet, in a scratch root of its own
local R = T:scratch("ratchet")
fs.mkdir(R.rel .. "/scripts"); fs.mkdir(R.rel .. "/scripts/lua"); fs.mkdir(R.rel .. "/scripts/portability")
local RFLOOR = R.rel .. "/scripts/portability/proc-outcome-unread-floor.txt"
local CALL = "local r = proc" .. ".run{ argv = { 'git' } }\nprint(r.code)\n"
fs.write(R.rel .. "/scripts/lua/check-old.lua", CALL)
fs.write(R.rel .. "/scripts/lua/check-good.lua", "local cp = require 'common" .. ".proc'\n" .. CALL)
fs.write(R.rel .. "/scripts/lua/test-ignored.lua", CALL)
fs.write(RFLOOR, "# floor\nscripts/lua/check-old.lua\n")
local function ratchet()
    local r = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/check-proc-outcome-ratchet.lua", cwd = R.abs,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") or R.abs, TILLANDSIAS_REPO_ROOT = R.abs }, timeout_ms = 60000 }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local ec, eo = ratchet()
T:arm("E the floor as it stands: ok, the adopter and test files not listed", ec == 0 and eo:find("ok:proc-outcome-ratchet:1 listed", 1, true) ~= nil,
    "rc=" .. tostring(ec) .. " " .. eo:sub(-300))
fs.write(R.rel .. "/scripts/lua/check-new.lua", CALL)
local fc, fo = ratchet()
T:arm("F a NEW unread decider is refused by name", fc == 1 and fo:find("1-new:0-stale", 1, true) ~= nil and fo:find("check-new.lua", 1, true) ~= nil,
    "rc=" .. tostring(fc) .. " " .. fo:sub(-300))
T:run{ "rm", "-f", R.abs .. "/scripts/lua/check-new.lua" }
fs.write(R.rel .. "/scripts/lua/check-old.lua", "local cp = require 'common" .. ".proc'\n" .. CALL)
local gc, go = ratchet()
T:arm("G a FIXED decider still in the floor is refused: the floor must shrink", gc == 1 and go:find("0-new:1-stale", 1, true) ~= nil,
    "rc=" .. tostring(gc) .. " " .. go:sub(-300))

T:finish()
