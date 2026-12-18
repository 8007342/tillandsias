-- @env PATH HOME
-- @trace order:2951-ywu5
--
-- test-land-queue-hold-set-mid-run.lua — a land:hold label (or a return to draft) set WHILE a PR
-- gates stops its push. The queue read the hold once, at batch start: #2548 landed at 22:08Z with a
-- hold set at 21:57Z (2026-12-18), and #2543 the same way. The queue now re-reads the PR's labels
-- and draft state just before it pushes, and a PR held since the batch read is skipped with
-- skipped:hold-set-mid-run:#N, never evicted or commented on.
-- Real bare remote, real lander clone, fake gh, stub gate (common.land_queue_fixture). The stub
-- gate publishes the PR list with the label or draft flag set while it gates.
--
--   1 HOLD    land:hold appears during #1's gate: nothing pushed, skipped:hold-set-mid-run:#1, no comment
--   2 DRAFT   #1 returns to draft during its gate: nothing pushed, skipped:draft-set-mid-run:#1
--   3 CONTROL nothing changes during the gate: landed=1
--
-- Usage: tillandsias-plan script run scripts/lua/test-land-queue-hold-set-mid-run.lua
-- Verdict: ok:land-queue-hold-set-mid-run:<n> arms | violation:land-queue-hold-set-mid-run:<n>-failed

local fixture = require "common.fixture"
local u = text.trim((proc.run({ argv = { "uname", "-s" }, timeout_ms = 10000 }).stdout) or "")
if u ~= "Linux" and u ~= "Darwin" then
    verdict.emit("skip:land-queue-hold-set-mid-run:" .. u .. "-land-queue-fixtures-need-a-posix-host", 0)
end
local LQ = require "common.land_queue_fixture"
local T = fixture.new("land-queue-hold-set-mid-run")
local L = LQ.new(T)
local q = LQ.q

-- The gate swaps in the second list while it runs, as a person adding a label would.
local function changing_gate(S, after)
    L:write(S.dir .. "/after.json", after)
    L:gate(S, "cp " .. q(S.dir .. "/after.json") .. " " .. q(S.GH_PRS) .. "\necho gate >> @GATE_LOG@\nexit 0\n")
end
local READY = '[{"number":1,"headRefName":"work/1001-aaaa","isDraft":false,"labels":[]}]\n'
local HELD = '[{"number":1,"headRefName":"work/1001-aaaa","isDraft":false,"labels":[{"name":"land:hold"}]}]\n'
local DRAFT = '[{"number":1,"headRefName":"work/1001-aaaa","isDraft":true,"labels":[]}]\n'

local function arm(name, after)
    local S = L:scaffold(name)
    L:candidate(S, "1001-aaaa", "a.txt", "a")
    local before = L:rev(S.remote or S.REMOTE, "refs/heads/linux-next")
    changing_gate(S, after)
    L:prs(S, READY)
    local o, rc = L:run_queue(S)
    local after_rev = L:rev(S.remote or S.REMOTE, "refs/heads/linux-next")
    return S, o, rc, before, after_rev
end

local S, o, rc, b, a = arm("hold", HELD)
T:arm("1 HOLD a hold set during the gate stops the push, named, with no comment",
    LQ.has(o, "skipped:hold-set-mid-run:#1") and b == a and LQ.nlines(L:read(S.GH_COMMENTS)) == 0,
    "rc=" .. tostring(rc) .. " trunk " .. tostring(b) .. "->" .. tostring(a) .. "\n" .. LQ.tail(o, 30))
S, o, rc, b, a = arm("draft", DRAFT)
T:arm("2 DRAFT a return to draft during the gate stops the push",
    LQ.has(o, "skipped:draft-set-mid-run:#1") and b == a,
    "rc=" .. tostring(rc) .. " trunk " .. tostring(b) .. "->" .. tostring(a) .. "\n" .. LQ.tail(o, 30))
S, o, rc, b, a = arm("control", READY)
T:arm("3 CONTROL nothing changes during the gate: landed=1",
    rc == 0 and LQ.has(o, "ok:land-queue:1 landed=1") and b ~= a,
    "rc=" .. tostring(rc) .. "\n" .. LQ.tail(o, 30))
T:finish()
