#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2951-ywu5, order:2959-nuek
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
--   4 TRAIN   a member held during the train's gate is pushed neither by the train nor after it
--   5 MOVED   #1's branch gets a new commit during its gate: skipped:head-moved-mid-run:#1, nothing pushed
--   6 STALE   the trunk's land-queue.sh differs from the one running: refused:land-queue:stale-script, nothing gated
--            (run 375, 2026-12-19: a checkout not pulled since evening ran a land-queue.sh older than #2553)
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
-- 4 TRAIN: two members gate as one train; #2 is held during the train's gate.
do
    local S = L:scaffold("train")
    L:candidate(S, "1001-aaaa", "a.txt", "a")
    L:candidate(S, "1002-bbbb", "b.txt", "b")
    local both = '[{"number":1,"headRefName":"work/1001-aaaa","isDraft":false,"labels":[]},{"number":2,"headRefName":"work/1002-bbbb","isDraft":false,"labels":[]}]\n'
    local held2 = '[{"number":1,"headRefName":"work/1001-aaaa","isDraft":false,"labels":[]},{"number":2,"headRefName":"work/1002-bbbb","isDraft":false,"labels":[{"name":"land:hold"}]}]\n'
    changing_gate(S, held2)
    L:prs(S, both)
    local o4, rc4 = L:run_queue(S, { BATCH_K = "4", TRAIN_LOG = S.dir .. "/trains.log" })
    local has_b = L:sh("git -C " .. q(S.REMOTE) .. " cat-file -e linux-next:b.txt 2>/dev/null && echo yes || echo no")
    T:arm("4 TRAIN a member held during the train's gate is not pushed by the train or after it",
        LQ.has(o4, "train:skipped:hold-set-mid-run:#2") and text.trim(has_b or "") == "no",
        "rc=" .. tostring(rc4) .. " b.txt on trunk: " .. tostring(has_b) .. "\n" .. LQ.tail(o4, 40))
end
-- 5 MOVED: the author pushes a new commit to #1's branch while it gates.
do
    local S = L:scaffold("moved")
    L:candidate(S, "1001-aaaa", "a.txt", "a")
    -- From the author's own clone, never the lander's checkout (which the gate is running in).
    L:gate(S, "A=" .. q(S.dir .. "/author") .. "; rm -rf \"$A\"; git clone -q " .. q(S.REMOTE) .. " \"$A\""
        .. " && cd \"$A\" && git checkout -q work/1001-aaaa && echo more >> a.txt"
        .. " && git -c user.name=t -c user.email=t@l -c commit.gpgsign=false commit -qam moved && git push -q origin work/1001-aaaa\n"
        .. "echo gate >> @GATE_LOG@\nexit 0\n")
    L:prs(S, READY)
    local before = L:rev(S.REMOTE, "refs/heads/linux-next")
    local o5, rc5 = L:run_queue(S)
    local after = L:rev(S.REMOTE, "refs/heads/linux-next")
    T:arm("5 MOVED a branch that moved during its gate is not pushed",
        LQ.has(o5, "skipped:head-moved-mid-run:#1") and before == after,
        "rc=" .. tostring(rc5) .. " trunk " .. tostring(before) .. "->" .. tostring(after) .. "\n" .. LQ.tail(o5, 30))
end

-- 6 STALE: the remote trunk carries a land-queue.sh other than the one running.
do
    local S = L:scaffold("stale")
    L:candidate(S, "1001-aaaa", "a.txt", "a")
    L:must("cd " .. q(S.WORK) .. " && git checkout -q linux-next && mkdir -p scripts"
        .. " && echo '# a newer queue' > scripts/land-queue.sh"
        .. " && git -c user.name=t -c user.email=t@l add scripts/land-queue.sh"
        .. " && git -c user.name=t -c user.email=t@l commit -qm newer && git push -q origin linux-next")
    L:gate(S, "echo gate >> @GATE_LOG@\nexit 0\n")
    L:prs(S, READY)
    local o6, rc6 = L:run_queue(S)
    T:arm("6 STALE a queue whose own script differs from the trunk's refuses before it gates",
        rc6 ~= 0 and LQ.has(o6, "refused:land-queue:stale-script:") and LQ.nlines(L:read(S.GATE_LOG)) == 0,
        "rc=" .. tostring(rc6) .. " gates=" .. tostring(LQ.nlines(L:read(S.GATE_LOG))) .. "\n" .. LQ.tail(o6, 20))
end
T:finish()
