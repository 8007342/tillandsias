#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:3089-mqpc, order:2118-tpmy, spec:ci-release
-- inputs: scripts/land-queue.sh scripts/hooks/pre-push-no-stale-base-revert.sh lib/lua/common/land_queue_fixture.lua lib/lua/common/ crates/tillandsias-plan/
-- @env PATH HOME TMPDIR
--
-- test-land-queue-trunk-red-fixer.lua — scripts/land-queue.sh: a run held on
-- hold:trunk-red:<test> next gates, solo, each open candidate that touches
-- <test> or names it in its title, before it holds. Measured on macuahuitl
-- 2026-12-24: runs 445 and 446 both held on a trunk red while its fix (#2806)
-- sat outside the train, and seven PRs had to be held by hand to land it.
--
--   1 SOLO   trunk red on scripts/test-other.sh; #43 and #44 do not touch it,
--            #45 fixes it: one run lands #45, evicts nobody, and does not gate #44
--   2 TRAIN  the same with a 4-PR train (#41..#44) below the fix: one run lands #45
--   3 TITLE  a fix that changes another file and names the test in its title lands
--   4 NONE   no candidate touches the test: the run holds and lands nothing (as before)
--   5 WRONG  one touches it without fixing it: the run holds again, nobody evicted
--
-- Usage: tillandsias-plan script run scripts/lua/test-land-queue-trunk-red-fixer.lua
-- Verdict: ok:land-queue-trunk-red-fixer:<n> arms | violation:land-queue-trunk-red-fixer:<n>-failed

local fixture = require "common.fixture"
local LQ = require "common.land_queue_fixture"
local T = fixture.new("land-queue-trunk-red-fixer")
for _, t in ipairs({ "git", "jq" }) do
    if not fixture.which(t) then T:skip("no-" .. t .. " — every arm drives the queue with it") end
end
if not fs.exists("scripts/land-queue.sh") then T:skip("no-queue-script") end
local L = LQ.new(T)
local has, line = LQ.has, LQ.line
local function gates(S) return LQ.nlines(L:read(S.GATE_LOG)) end
-- Red on scripts/test-other.sh unless the tree carries a fix: the test file
-- fixed, or fix.txt (the title-named fix of arm 3).
local GATE = 'echo "gated $(git log -1 --format=%s)" >> @GATE_LOG@\n'
    .. 'if grep -qx fixed scripts/test-other.sh 2>/dev/null || [ -e fix.txt ]; then exit 0; fi\n'
    .. 'echo "FAIL scripts/test-other.sh: broken on trunk"; exit 1\n'
local function landed(o, n) return line(o, "^land:" .. n .. " ") end

-- 1 SOLO
local S = L:scaffold("solo")
L:candidate(S, "1343-aaaa", "a.txt", "A")
L:candidate(S, "1344-aaaa", "b.txt", "B")
L:candidate(S, "1345-aaaa", "scripts/test-other.sh", "fixed")
L:prs(S, { { 43, "work/1343-aaaa" }, { 44, "work/1344-aaaa" }, { 45, "work/1345-aaaa" } })
L:gate(S, GATE)
local o = L:run_queue(S)
T:arm("1 SOLO held on a trunk red, the run gates #45 (it touches the red test) solo and lands it",
    landed(o, "45") and not line(o, "^evicted:") and not has(L:read(S.GATE_LOG), "work(1344-aaaa)"), o)

-- 2 TRAIN. A train runs the stale-base-revert door, which runs the hook of the
-- tree it merged, so the real hook is committed into the scaffold's trunk first.
S = L:scaffold("train")
L:must(table.concat({ "set -e", "W=" .. LQ.q(S.WORK), 'git -C "$W" checkout -q linux-next', 'mkdir -p "$W/scripts/hooks"',
    "cp " .. LQ.q(L.ROOT .. "/scripts/hooks/pre-push-no-stale-base-revert.sh") .. ' "$W/scripts/hooks/"',
    'git -C "$W" add -A && git -C "$W" commit -q -m hook && git -C "$W" push -q origin linux-next' }, "\n"))
for i = 1, 4 do L:candidate(S, "134" .. i .. "-bbbb", "m" .. i .. ".txt", "M" .. i) end
L:candidate(S, "1345-bbbb", "scripts/test-other.sh", "fixed")
L:prs(S, { { 41, "work/1341-bbbb" }, { 42, "work/1342-bbbb" }, { 43, "work/1343-bbbb" }, { 44, "work/1344-bbbb" }, { 45, "work/1345-bbbb" } })
L:gate(S, GATE)
o = L:run_queue(S, { BATCH_K = "4", HEAVY_MAX = "4" })
T:arm("2 TRAIN a 4-PR train held on the trunk red; the fix numbered above it lands in the same run",
    line(o, "^hold:trunk%-red:scripts/test%-other%.sh ") and landed(o, "45") and not line(o, "^evicted:"), o)

-- 3 TITLE
S = L:scaffold("title")
L:candidate(S, "1343-cccc", "a.txt", "A")
L:candidate(S, "1345-cccc", "fix.txt", "F")
L:prs(S, { { 43, "work/1343-cccc" }, { 45, "work/1345-cccc", false, "fix scripts/test-other.sh: the arm reads a snapshot" } })
L:gate(S, GATE)
o = L:run_queue(S)
T:arm("3 TITLE a fix that names the red test in its title lands", landed(o, "45"), o)

-- 4 NONE
S = L:scaffold("none")
L:candidate(S, "1343-dddd", "a.txt", "A")
L:candidate(S, "1344-dddd", "b.txt", "B")
L:prs(S, { { 43, "work/1343-dddd" }, { 44, "work/1344-dddd" } })
L:gate(S, GATE)
local rc
o, rc = L:run_queue(S)
T:arm("4 NONE no candidate touches the red test: the run holds, lands nothing, gates #44 never",
    line(o, "^hold:trunk%-red:scripts/test%-other%.sh ") and not line(o, "^land:") and not has(L:read(S.GATE_LOG), "work(1344-dddd)"),
    "rc=" .. tostring(rc) .. " " .. o)

-- 5 WRONG a candidate that touches the red test without fixing it: gated once
-- more, red on a trunk still red, so the run holds again and evicts nobody.
S = L:scaffold("wrong")
L:candidate(S, "1343-eeee", "a.txt", "A")
L:candidate(S, "1345-eeee", "scripts/test-other.sh", "still broken")
L:prs(S, { { 43, "work/1343-eeee" }, { 45, "work/1345-eeee" } })
L:gate(S, GATE)
o, rc = L:run_queue(S)
T:arm("5 WRONG a touching candidate that does not fix it: the run holds again, lands and evicts nobody",
    line(o, "^fixer:land%-queue:trunk%-red:scripts/test%-other%.sh ") and line(o, "^hold:land%-queue:") and not line(o, "^land:")
    and not line(o, "^evicted:") and rc == 4, "rc=" .. tostring(rc) .. " " .. o)

T:finish()
