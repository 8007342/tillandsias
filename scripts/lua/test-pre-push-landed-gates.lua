-- @trace order:2529-lgat
--
-- test-pre-push-landed-gates.lua pins scripts/lua/pre-push-landed-gates.lua
-- through its --classify door, in a scratch repo holding a declarations file
-- and a saved preflight log:
--
--   1 CLEAN      a log ending ok:preflight with no refusals is ok:...:expected=0
--   2 RED        an undeclared refusal is red:, and the verdict is violation (rc 1)
--   3 EXPECTED   the same refusal declared for this platform is expected:, rc 0
--   4 OTHER      declared for a different platform only, it is still red
--   5 HOST       declared for this host name, it is expected
--   6 UNFIRED    a declaration that did not refuse is unfired: and stays rc 0
--   7 CNR        a could-not-run:preflight:<file>: line counts like a refusal
--   8 SUMMARY    the refused:preflight:ran=... summary line is not itself a decider
--   9 NO-SUMMARY a log with no preflight summary is could-not-run (rc 2)
--  10 REAL       the real declarations file parses: every line has scope, file, reason
--  M1           a mutant that ignores scope (every declaration applies) turns arm 4 green: caught
--
-- PRE-FIX RESULT: FAILS, the entry did not exist.
--
-- Verdict: ok:pre-push-landed-gates-fixture:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("pre-push-landed-gates-fixture")
local ROOT = fixture.repo_root()
local ENTRY = "scripts/lua/pre-push-landed-gates.lua"
local DECL = "scripts/landed-gates-expected-refusals.txt"
local SRC = fs.read(ROOT .. "/" .. ENTRY)
if not SRC then T:refuse("no-entry", ENTRY .. " is missing") end
local PB = fixture.plan_binary()
if PB == "" then T:refuse("no-plan-binary", "plan-binary-probe resolved nothing") end

local SUMMARY_RED = "refused:preflight:ran=3 refused=1 sum=3"
local function judge(tag, decl, log, src)
    local repo = T:git_repo(tag)
    proc.run{ argv = { "mkdir", "-p", repo.abs .. "/scripts/lua", repo.abs .. "/lib/lua/common" } }
    -- The entry requires common.fixture, which loads from the repo's lib/lua.
    for _, m in ipairs({ "fixture", "verdict" }) do
        local rel = "lib/lua/common/" .. m .. ".lua"
        fs.write(repo.rel .. "/" .. rel, fs.read(ROOT .. "/" .. rel) or "")
    end
    fs.write(repo.rel .. "/" .. ENTRY, src or SRC)
    fs.write(repo.rel .. "/" .. DECL, decl)
    fs.write(repo.rel .. "/pf.log", log)
    local r = T:run{ PB, "script", "run", ENTRY, "--", "--classify", "pf.log",
        "--platform", "linux", "--host", "testhost", cwd = repo.abs, timeout_ms = 60000 }
    return (r.status == "exited" and r.code or -1), text.trim(r.stdout or ""), (r.stderr or "")
end
local function has(o, l) return text.contains("\n" .. o .. "\n", "\n" .. l .. "\n") end

local RED_LOG = "noise\nviolation:x:1-failed\nrefused:preflight:test-x.lua\n" .. SUMMARY_RED .. "\n"

local c1, o1 = judge("one", "", "ran fine\nok:preflight:ran=3\n")
T:arm("1 CLEAN ok with expected=0", c1 == 0 and has(o1, "ok:landed-gates:expected=0"), "rc=" .. c1 .. " " .. o1)

local c2, o2 = judge("two", "", RED_LOG)
T:arm("2 RED an undeclared refusal is red and rc 1",
    c2 == 1 and has(o2, "red:landed-gates:test-x.lua") and has(o2, "violation:landed-gates:red=1"), "rc=" .. c2 .. " " .. o2)

local c3, o3 = judge("three", "linux test-x.lua needs a GPU (1234-abcd)\n", RED_LOG)
T:arm("3 EXPECTED a declared refusal is expected and rc 0",
    c3 == 0 and has(o3, "expected:landed-gates:test-x.lua:needs a GPU (1234-abcd)")
        and has(o3, "ok:landed-gates:expected=1"), "rc=" .. c3 .. " " .. o3)

local c4, o4 = judge("four", "windows test-x.lua msys only\n", RED_LOG)
T:arm("4 OTHER a declaration for another platform does not apply",
    c4 == 1 and has(o4, "red:landed-gates:test-x.lua"), "rc=" .. c4 .. " " .. o4)

local c5, o5 = judge("five", "testhost test-x.lua this host has no podman # trailing comment\n", RED_LOG)
T:arm("5 HOST a declaration for this host name applies, comment stripped",
    c5 == 0 and has(o5, "expected:landed-gates:test-x.lua:this host has no podman"), "rc=" .. c5 .. " " .. o5)

local c6, o6 = judge("six", "* test-gone.lua fixed long ago\n", "ok:preflight:ran=3\n")
T:arm("6 UNFIRED a declaration that did not fire is reported, rc 0",
    c6 == 0 and has(o6, "unfired:landed-gates:test-gone.lua"), "rc=" .. c6 .. " " .. o6)

local c7, o7 = judge("seven", "",
    "could-not-run:preflight:test-y.lua:rc=1 — the runner could not start it\n" .. SUMMARY_RED .. "\n")
T:arm("7 CNR a could-not-run decider counts as red",
    c7 == 1 and has(o7, "red:landed-gates:test-y.lua"), "rc=" .. c7 .. " " .. o7)

T:arm("8 SUMMARY the summary line is not a decider",
    not text.contains(o2, "red:landed-gates:ran"), o2)

local c9, o9 = judge("nine", "", "refused:preflight:test-x.lua\n")
T:arm("9 NO-SUMMARY an unfinished preflight is could-not-run, rc 2",
    c9 == 2 and has(o9, "could-not-run:landed-gates:preflight-gave-no-summary"), "rc=" .. c9 .. " " .. o9)

local real = fs.read(ROOT .. "/" .. DECL)
local bad = {}
for _, l in ipairs(text.lines(real or "")) do
    local body = l:gsub("#.*$", "")
    if body:match("%S") and not body:match("^%s*%S+%s+%S+%s+%S") then bad[#bad + 1] = l end
end
T:arm("10 REAL every declaration names scope, file and reason", real ~= nil and #bad == 0, table.concat(bad, " | "))

-- M1: scope ignored.
local from = 'if scope and (scope == "*" or scope == PLATFORM or scope:lower() == HOST) then'
local s, n = SRC:gsub(from:gsub("%p", "%%%0"), "if scope then")
if n ~= 1 then
    T:arm("M1 mutant (scope ignored) lands exactly once", false, "edit matched " .. n .. " time(s)")
else
    local cm = judge("m1", "windows test-x.lua msys only\n", RED_LOG, s)
    T:arm("M1 mutant (scope ignored) is caught by arm 4's shape", cm == 0, "rc=" .. cm)
end

T:finish()
