#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, order:632-retq, order:635-qpx8
-- @env PATH HOME
-- inputs: scripts/lua/check-pickup-role-grammar.lua plan/index.yaml plan/index.d/ lib/lua/common/
--
-- test-check-pickup-role-grammar.lua — fixture for
-- scripts/lua/check-pickup-role-grammar.lua (port of check-pickup-role-grammar.sh).
-- Every classifier arm runs against a scratch input with a known answer via
-- TILLANDSIAS_PICKUP_ROLE_INPUT; only arm 7 reads the live (folded) ledger, and
-- it checks the GRAMMAR, not the numbers.
--
--   1 CLEAN     an all-canonical input is clean and exits 0
--   2 FOLLOWER  NEGATIVE CONTROL: a lane named only as a follower fails (1)
--   3 CO-OWNED  two genuine owners do not fail
--   4 DETAIL    --detail classifies each multi-lane value and names the owner
--   5 MISSING   a missing input is refused (2), never read as empty
--   6 EMPTY     NEGATIVE CONTROL: an empty input is refused, not read as clean
--   7 LIVE      the live ledger yields the report grammar and a split stream
--               (total >= 10: an unsplit stream extracts at most one role)
--   8 FOLD      the live path reads `query --limit 0 --json`, not the raw ledger
--   9 READONLY  the checker writes nothing: run with its working directory in a
--               fresh scratch repo, that repo's status is unchanged, and its
--               source has no write call. (2706-pxc6: this arm compared the
--               CHECKOUT's status, which sibling preflight guards write to, so
--               it flaked under preflight; reproduced with a concurrent writer.)
--  10 MUTANT    a classifier without the follower words fails arm 2
--
-- Verdict: ok:check-pickup-role-grammar:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("check-pickup-role-grammar")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local SUBJECT = "scripts/lua/check-pickup-role-grammar.lua"

local function input(lines)
    local d = T:scratch()
    fs.write(d.rel .. "/roles.txt", table.concat(lines, "\n") .. "\n")
    return d.abs .. "/roles.txt"
end
local function run(inp, args, subject)
    local argv = { PLAN, "script", "run", subject or SUBJECT, "--" }
    for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
    argv.env_unset = { "TILLANDSIAS_*" }
    argv.env = { TILLANDSIAS_PICKUP_ROLE_INPUT = inp, TILLANDSIAS_PLAN_BIN = PLAN }
    argv.timeout_ms = 120000
    argv.cwd = RUN_CWD
    local r = T:run(argv)
    return r.stdout or "", r.code
end

-- 1
local o, c = run(input{ "linux", "macos", "windows", "any" })
T:arm("1 CLEAN an all-canonical input is clean and exits 0",
    c == 0 and text.contains(o, "pickup-role: total=4 canonical=4 prose=0 multi_host=0 sequenced=0 verdict=ok:canonical-roles")
        and text.contains(o, "ok:pickup-role:canonical-roles"), o)

-- 2
local FOLLOWER = input{ "linux", "linux (litmus harness); Windows/macOS replicate later" }
o, c = run(FOLLOWER)
T:arm("2 FOLLOWER a lane named only as a follower fails",
    c == 1 and text.contains(o, "sequenced=1 verdict=attention:sequenced-prose")
        and text.contains(o, "violation:pickup-role:sequenced-prose:1"), o)

-- 3
o, c = run(input{ "linux", "linux (XDNA2 lane) + macos (Metal lane)" })
T:arm("3 CO-OWNED two genuine owners do not fail", c == 0 and text.contains(o, "multi_host=1 sequenced=0"), o)

-- 4
o = run(input{ "windows/macos with linux control-wire support" }, { "--detail" })
T:arm("4 DETAIL names the owner and the lanes it is claimable as",
    o:find("\nsequenced\twindows/macos with linux control%-wire support\towner=windows\tclaimable%-as=linux,macos\n", 1) ~= nil
        or o:find("^sequenced\twindows/macos with linux control%-wire support\towner=windows\tclaimable%-as=linux,macos\n") ~= nil, o)

-- 5
o, c = run("/nonexistent/pickup-roles.txt")
T:arm("5 MISSING a missing input is refused, not read as empty",
    c == 2 and o:find("^pickup%-role: refused:no%-such%-input:/nonexistent/pickup%-roles%.txt\n") ~= nil, o)

-- 6
local d = T:scratch(); fs.write(d.rel .. "/empty.txt", "")
o, c = run(d.abs .. "/empty.txt")
T:arm("6 EMPTY an empty input is refused, not read as a clean ledger",
    c == 2 and not text.contains(o, "verdict=ok:canonical-roles") and text.contains(o, "refused:empty-projection"), o)

-- 7
o, c = run(nil)
local tot = tonumber(o:match("pickup%-role: total=(%d+) canonical=%d+ prose=%d+ multi_host=%d+ sequenced=%d+ verdict=[%w:%-]+\n") or "")
T:arm("7 LIVE the folded ledger yields the report grammar and a split stream",
    (c == 0 or c == 1) and tot ~= nil and tot >= 10, o:sub(1, 300))

-- 8
local src = fs.read(SUBJECT) or ""
T:arm("8 FOLD the live path reads query --limit 0 --json, never the raw ledger",
    text.contains(src, '"query", "--limit", "0", "--json"') and not src:find("plan/index%.yaml\"") and not src:find("plan/index%.d\""), "")

-- 9: isolated from every other writer — a fresh repo only this run touches.
local RO = T:scratch("readonly")
proc.run{ argv = { "git", "init", "-q", RO.abs }, timeout_ms = 30000 }
fs.write(RO.rel .. "/roles.txt", "linux\nlinux (litmus harness); Windows/macOS replicate later\n")
local function ro_status()
    return proc.run{ argv = { "git", "-C", RO.abs, "status", "--porcelain", "--untracked-files=all" }, timeout_ms = 60000 }.stdout or "?"
end
local before = ro_status()
RUN_CWD = RO.abs
local o9, c9 = run(RO.abs .. "/roles.txt", { "--detail" }, fixture.repo_root() .. "/" .. SUBJECT)
RUN_CWD = nil
local writes = src:find("fs%.write") or src:find('"tee"') or src:find('"rm"') or src:find('"mv"')
T:arm("9 READONLY the checker writes nothing to the tree it runs in, and has no write call",
    c9 == 1 and ro_status() == before and not writes, "rc=" .. tostring(c9) .. " write-call=" .. tostring(writes) .. " " .. o9:sub(1, 120))

-- 10
local mut = src:gsub('local SEQ_WORDS = %b{}', 'local SEQ_WORDS = {}', 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/prg.lua", mut)
o, c = run(FOLLOWER, nil, M.rel .. "/prg.lua")
T:arm("10 MUTANT a classifier without the follower words fails arm 2",
    mut ~= src and c == 0 and text.contains(o, "sequenced=0"), o)

T:finish()
