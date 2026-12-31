#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1316-bnzt, order:2868-26c2, order:2398-zvug, order:2835-yu7t, spec:ci-release
-- inputs: build.sh .gitignore methodology/convergence.yaml methodology/multi-host-development.yaml scripts/lua/allocate-gate-step-prefix.lua scripts/lua/attest-native-lint.lua scripts/build-sidecar.sh scripts/change-class.sh scripts/lua/check-native-lint-attested.lua scripts/check-plan-binary-current.sh scripts/gate-changed.sh scripts/gate-stamp.sh scripts/land-on-platform-branch.sh scripts/land-queue.sh scripts/lib-freeze-paths.sh scripts/lua/check-carried-obligations.lua scripts/lua/land-queue-host-door.lua scripts/lua/shadow-intake.lua scripts/lua/test-land-queue-eviction-comment.lua scripts/plan-binary-probe.sh scripts/release-freeze.sh lib/lua/common/ crates/tillandsias-plan/
-- @env PATH HOME TMPDIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-land-queue-landing.lua — scripts/land-queue.sh, arms 1-13 of the former
-- scripts/test-land-queue.sh (split by arm group, 2398-zvug): the landing
-- order, eviction on a red gate and on a conflict, landing by ancestry, the
-- tree-that-gated rule, no local state, an unreadable queue, drafts, restoring
-- the caller's checkout, a stdin-hungry loop body, plan-only adoption, the
-- freeze, and carried obligations. The scaffold (a real bare remote, a real
-- clone, a fake gh, a stub gate) is lib/lua/common/land_queue_fixture.lua.
--
-- Usage: tillandsias-plan script run scripts/lua/test-land-queue-landing.lua
-- Verdict: ok:land-queue-landing:<n> arms | violation:land-queue-landing:<n>-failed

local fixture = require "common.fixture"
local LQ = require "common.land_queue_fixture"
local T = fixture.new("land-queue-landing")
for _, t in ipairs({ "git", "jq" }) do
    if not fixture.which(t) then T:skip("no-" .. t .. " — every arm drives the queue with it") end
end
if not fs.exists("scripts/land-queue.sh") then T:skip("no-queue-script") end
local L = LQ.new(T)
local q, has, line, caps, joined = LQ.q, LQ.has, LQ.line, LQ.caps, LQ.joined
local function arm(name, cond, got) T:arm(name, cond, got) end
local GREEN = "exit 0\n"

-- ──────────────────────────────────────────────────────────── ARM 1
-- THREE CANDIDATES LAND ONE AT A TIME IN PR-NUMBER ORDER.
local S = L:scaffold("arm1")
L:candidate(S, "1001-aaaa", "a.txt", "A")
L:candidate(S, "1002-bbbb", "b.txt", "B")
L:candidate(S, "1003-cccc", "c.txt", "C")
L:prs(S, { { 3, "work/1003-cccc" }, { 1, "work/1001-aaaa" }, { 2, "work/1002-bbbb" } })
L:gate(S, 'echo "gated $(git rev-parse HEAD)" >> @GATE_LOG@\nexit 0\n')
local out = L:run_queue(S)
local seen = joined(out, "^land:(%d+) ")
arm("ARM 1: three candidates landed one at a time in PR-NUMBER order (1,2,3), not the order gh listed them (3,1,2)",
    seen == "1,2,3,", "order '" .. seen .. "' " .. out)
-- AND THE TRUNK GREW BY EXACTLY THREE MERGES, each one an ancestor of the next:
-- a queue that landed three things in parallel would not produce a chain.
local n = text.trim(L:git(S, "rev-list", "--count", "--merges", "origin/linux-next"))
arm("ARM 1b: the remote trunk carries exactly 3 merge commits — a serialized chain, not a race", n == "3", n)

-- ──────────────────────────────────────────────────────────── ARM 2
-- A CANDIDATE WHOSE GATE FAILS IS EVICTED, ITS REFUSAL IS RECORDED ON THE PR,
-- AND THE QUEUE CONTINUES rather than aborting.
S = L:scaffold("arm2")
L:candidate(S, "2001-aaaa", "a.txt", "A")
L:candidate(S, "2002-bbbb", "b.txt", "B")
L:prs(S, { { 1, "work/2001-aaaa" }, { 2, "work/2002-bbbb" } })
-- Red for the first candidate only, keyed on the FILE the merge brought in --
-- not on the PR number, which the gate cannot see.
L:gate(S, 'if [ -f a.txt ] && [ ! -f b.txt ]; then echo "boom: a.txt is not acceptable"; exit 1; fi\nexit 0\n')
out = L:run_queue(S)
local ev = caps(out, "^evict:land%-queue:(%d+):gate%-failed")[1]
local land = caps(out, "^land:(%d+) ")[1]
local cmt = L:read(S.GH_COMMENTS)
arm("ARM 2: the red candidate was EVICTED with its refusal on PR #1, and the queue continued and landed #2",
    ev == "1" and land == "2" and cmt:find("1 %-%-body.*gate failed") ~= nil,
    "evict=" .. tostring(ev) .. " land=" .. tostring(land) .. " comments: " .. cmt .. " " .. out)

-- ──────────────────────────────────────────────────────────── ARM 3
-- A CANDIDATE THAT CONFLICTS WITH THE MOVED TARGET IS EVICTED WITH THE
-- CONFLICTING PATHS NAMED, and the queue continues.
S = L:scaffold("arm3")
L:candidate(S, "3001-aaaa", "shared.txt", "from-one")
L:candidate(S, "3002-bbbb", "shared.txt", "from-two")
L:candidate(S, "3003-cccc", "other.txt", "unrelated")
L:prs(S, { { 1, "work/3001-aaaa" }, { 2, "work/3002-bbbb" }, { 3, "work/3003-cccc" } })
L:gate(S, GREEN)
out = L:run_queue(S)
local conf = caps(out, "^evict:land%-queue:2:conflict:(.*)")[1] or ""
arm("ARM 3: the conflicting candidate was evicted NAMING shared.txt, and the queue continued to #3",
    has(conf, "shared.txt") and joined(out, "^land:(%d+) ") == "1,3,", "conflict='" .. conf .. "' " .. out)

-- ──────────────────────────────────────────────────────────── ARM 4
-- A LANDING PUSHES EXACTLY ONE MERGE COMMIT WHOSE SECOND PARENT IS THE PR HEAD,
-- so GitHub closes the PR by ancestry with no `gh pr merge` call.
S = L:scaffold("arm4")
L:candidate(S, "4001-aaaa", "a.txt", "A")
local head = L:rev(S.WORK, "origin/work/4001-aaaa")
L:prs(S, { { 7, "work/4001-aaaa" } })
L:gate(S, GREEN)
out = L:run_queue(S)
local p2 = L:rev(S.WORK, "origin/linux-next^2")
n = text.trim(L:git(S, "rev-list", "--count", "--merges", "origin/linux-next"))
arm("ARM 4: exactly one merge landed and its SECOND PARENT is the PR head — the PR closes by ancestry",
    p2 == head and n == "1", n .. " merge(s), second parent '" .. p2 .. "' want " .. head)
arm("ARM 4b: no gh pr merge call was made", not has(L:read(S.GH_COMMENTS), "pr merge"), L:read(S.GH_COMMENTS))

-- ──────────────────────────────────────────────────────────── ARM 5
-- THE TREE THAT SHIPS MUST BE THE TREE THAT GATED. The target moves DURING the
-- gate, from inside the stub gate, the only window where the defect lives.
-- Disabling the queue's comparison does NOT land a stale tree (git rejects the
-- push as a non-fast-forward); this pins that the queue DISTINGUISHES the
-- ordinary race (`target-moved`, no push attempted) from `push-did-not-land`,
-- the line a blocked credential helper and a lost network also produce.
S = L:scaffold("arm5")
L:candidate(S, "5001-aaaa", "a.txt", "A")
L:prs(S, { { 1, "work/5001-aaaa" } })
local OTHER = L:other(S)
L:gate(S, "# Another host lands while this candidate is gating.\n"
    .. "echo moved > " .. q(OTHER .. "/moved.txt") .. "\n"
    .. "git -C " .. q(OTHER) .. " add -A\ngit -C " .. q(OTHER) .. " commit -q -m 'another host'\n"
    .. "git -C " .. q(OTHER) .. " push -q origin HEAD:linux-next\nexit 0\n")
local before = L:rev(S.WORK, "origin/linux-next")
out = L:run_queue(S)
L:git(S, "fetch", "-q", "origin", "linux-next")
local after = L:rev(S.WORK, "origin/linux-next")
local other = L:rev(OTHER, "HEAD")
local rq = line(out, "^requeue:land%-queue:1:target%-moved")
-- THE PREMISE, ASSERTED BEFORE ANY VERDICT IS READ: when the mover did not move
-- the target, the queue landing the candidate is CORRECT behaviour.
if other == "" or other == before then
    LQ.skip("ARM 5", "COULD NOT RUN — the mover never moved the target (before=" .. before .. " other=" .. other .. ")")
else
    arm("ARM 5: the target moved DURING the gate, so the candidate was RE-QUEUED and nothing was pushed — trunk carries only the other host's commit",
        rq and after == other, "requeue=" .. tostring(rq) .. " before=" .. before .. " after=" .. after .. " other=" .. other .. " " .. out)
end
-- ARM 5b, THE NEGATIVE CONTROL: with the target NOT moving, the same scaffold lands.
L:gate(S, GREEN)
out = L:run_queue(S)
arm("ARM 5b (control): with a target that does NOT move, the same candidate lands — arm 5 is detecting the move, not refusing everything",
    has(out, "land:1 "), out)

-- ──────────────────────────────────────────────────────────── ARM 6
-- THE QUEUE KEEPS NO LOCAL STATE: the next run re-derives the queue from
-- `gh pr list`; nothing but the lock is written under .git.
S = L:scaffold("arm6")
L:candidate(S, "6001-aaaa", "a.txt", "A")
L:candidate(S, "6002-bbbb", "b.txt", "B")
L:prs(S, { { 1, "work/6001-aaaa" }, { 2, "work/6002-bbbb" } })
L:gate(S, GREEN)
L:run_queue(S, nil, "--limit", "1")
-- The remote is now the only record; remove #1 the way GitHub would once its PR closed.
L:prs(S, { { 2, "work/6002-bbbb" } })
out = L:run_queue(S)
local stray = text.trim((L:sh("find " .. q(S.WORK .. "/.git") .. " -maxdepth 1 -name 'tillandsias-land-queue*' 2>/dev/null")))
land = caps(out, "^land:(%d+) ")[1]
arm("ARM 6: the second run re-derived the queue from gh and landed #2, leaving no queue state under .git",
    land == "2" and stray == "", "land=" .. tostring(land) .. " stray=" .. stray .. " " .. out)

-- ──────────────────────────────────────────────────────────── ARM 7
-- AN EMPTY CAPTURE FROM gh IS NOT AN EMPTY QUEUE.
S = L:scaffold("arm7")
L:write(S.GH_BIN, "#!/usr/bin/env bash\nexit 4\n", true)
local rc
out, rc = L:run_queue(S)
arm("ARM 7: a gh that fails REFUSES (rc != 0) instead of reporting an empty queue",
    has(out, "fail:land-queue:cannot-read-queue") and rc ~= 0, "rc=" .. tostring(rc) .. " " .. out)
-- ARM 7b: a well-formed EMPTY list really is an empty queue, and must not refuse.
S = L:scaffold("arm7b")
L:prs(S, "[]\n")
out, rc = L:run_queue(S)
arm("ARM 7b: a well-formed empty list is an empty queue and exits 0 — the refusal in 7 is about the FAILURE, not about emptiness",
    has(out, "ok:land-queue:0 "), "rc=" .. tostring(rc) .. " " .. out)
-- ARM 7c (2100-vkpg): A QUEUE OF ONLY DRAFTS LANDS NOTHING AND SAYS WHICH DRAFTS IT PASSED OVER.
S = L:scaffold("arm7c")
L:prs(S, { { 196, "work/1375-amye", true }, { 42, "work/7001-aaaa", true } })
out, rc = L:run_queue(S)
arm("ARM 7c: every ignored draft is named, and a drafts-only queue still exits 0 as empty",
    has(out, "advisory:land-queue:ignored-draft:#42:work/7001-aaaa") and has(out, "advisory:land-queue:ignored-draft:#196:work/1375-amye")
    and has(out, "ok:land-queue:0 ") and rc == 0, "rc=" .. tostring(rc) .. " " .. out)

-- ──────────────────────────────────────────────────────────── ARM 8
-- THE INVOKING CHECKOUT IS PUT BACK WHERE IT WAS. Both starting states take
-- different code paths: from a branch the restore is by name; from a detached
-- HEAD `rev-parse --abbrev-ref HEAD` yields the literal "HEAD".
S = L:scaffold("arm8")
L:candidate(S, "8001-aaaa", "a.txt", "A")
L:prs(S, { { 1, "work/8001-aaaa" } })
L:gate(S, GREEN)
L:git(S, "checkout", "-q", "linux-next")
local b0 = text.trim(L:git(S, "rev-parse", "--abbrev-ref", "HEAD"))
L:run_queue(S)
local b1 = text.trim(L:git(S, "rev-parse", "--abbrev-ref", "HEAD"))
arm("ARM 8a: invoked from a branch, the queue left the caller on '" .. b0 .. "'", b1 == b0, b1)
-- 8b — from a DETACHED HEAD: the caller keeps their COMMIT. The detach point is
-- the trunk's PARENT, somewhere the queue would not leave HEAD anyway (the first
-- .sh version detached at the tip and passed against the broken restore).
S = L:scaffold("arm8b")
L:candidate(S, "8002-bbbb", "b.txt", "B")
L:prs(S, { { 1, "work/8002-bbbb" } })
L:gate(S, GREEN)
L:run_queue(S)
L:git(S, "fetch", "-q", "origin", "linux-next")
L:git(S, "checkout", "-q", "--detach", "origin/linux-next^1")
local d0 = L:rev(S.WORK, "HEAD")
local tip = L:rev(S.WORK, "origin/linux-next")
L:candidate(S, "8003-cccc", "c.txt", "C")
L:git(S, "checkout", "-q", "--detach", d0)
L:prs(S, { { 2, "work/8003-cccc" } })
L:run_queue(S)
local d1 = L:rev(S.WORK, "HEAD")
if d0 == tip then
    LQ.skip("ARM 8b", "COULD NOT RUN — the detach point equals the trunk tip")
else
    arm("ARM 8b: invoked from a DETACHED HEAD, the queue left the caller on the same commit", d1 == d0,
        "started " .. d0:sub(1, 9) .. " left at " .. d1:sub(1, 9))
end

-- ──────────────────────────────────────────────────────────── ARM 9
-- A GATE THAT READS STDIN MUST NOT EAT THE CANDIDATE LIST. The first candidate
-- FAILS its gate, so pr_comment (the only stdin-inheriting reader in the loop)
-- runs while three candidates are still unread, and the fake gh DRAINS STDIN
-- too. If the list is on stdin, gh eats the remainder; on fd 3, all process.
-- BOUNDED, because the defect's failure mode is a hang: a timeout is this
-- arm's own named failure. The run gets its own stdin (1809-iexe).
S = L:scaffold("arm9")
L:candidate(S, "9000-fail", "fail.txt", "F")
L:candidate(S, "9001-aaaa", "a.txt", "A")
L:candidate(S, "9002-bbbb", "b.txt", "B")
L:candidate(S, "9003-cccc", "c.txt", "C")
L:prs(S, { { 1, "work/9000-fail" }, { 2, "work/9001-aaaa" }, { 3, "work/9002-bbbb" }, { 4, "work/9003-cccc" } })
L:gate(S, "# A gate that drains stdin, exactly as ./build.sh --check does.\ncat >/dev/null 2>&1 || true\n[ -f fail.txt ] && exit 1\nexit 0\n")
L:fake_gh(S, "cat >/dev/null 2>&1 || true\n")
local ghs = L:read(S.GH_BIN)
local l2 = ghs:match("^[^\n]*\n([^\n]*)\n")
if l2 ~= "cat >/dev/null 2>&1 || true" or not ghs:find("^#!/usr/bin/env bash\n") then
    arm("ARM 9 SETUP: the stdin-hungry gh stub was built", false, ghs:sub(1, 120))
end
out, rc = L:sh("cd " .. q(S.WORK) .. " && timeout 120 env TILLANDSIAS_LAND_QUEUE_GH=" .. q(S.GH_BIN)
    .. " TILLANDSIAS_LAND_QUEUE_GATE=" .. q("bash " .. S.GATE_BIN)
    .. " TILLANDSIAS_LAND_QUEUE_PLAN_REFRESH= TILLANDSIAS_LAND_QUEUE_HOST_DOOR= TILLANDSIAS_LAND_QUEUE_SIDECAR_STAGE="
    .. " TILLANDSIAS_LAND_QUEUE_REMOTE=origin TILLANDSIAS_TRUNK_BRANCH=linux-next bash " .. q(L.QUEUE) .. " </dev/null 2>&1")
if rc == 124 then
    arm("ARM 9: the queue did not BLOCK with a stdin-consuming gate and gh", false,
        "timeout 120s — the candidate list is being read on stdin and a reader in the loop is waiting on it")
else
    local n9 = joined(out, "^land:(%d+) ")
    arm("ARM 9: an evicting first candidate runs pr_comment (stdin-hungry gh) with three candidates still unread, and all three are still processed — the list is read on fd 3, not stdin",
        has(out, "ok:land-queue:4 ") and n9 == "2,3,4,", "landed '" .. n9 .. "' " .. LQ.tail(out, 3))
end

-- ─────────────────────────────────────────────────────────── ARM 10
-- A PLAN-ONLY TRUNK MOVE IS ADOPTED; ANY OTHER MOVE STILL RE-QUEUES. THE PAIR
-- IS THE ARM: only both together distinguish a CLASSIFIER from a policy.
S = L:scaffold("adopt")
L:candidate(S, "1001-plan", "a.txt", "A")
L:prs(S, { { 1, "work/1001-plan" } })
OTHER = L:other(S)
L:gate(S, "mkdir -p " .. q(OTHER .. "/plan/index.d") .. "\nprintf 'packets: []\\n' > "
    .. q(OTHER .. "/plan/index.d/20260922t000000z-probe-yoga.yaml") .. "\ngit -C " .. q(OTHER) .. " add -A\ngit -C " .. q(OTHER)
    .. " commit -q -m 'plan(probe): a fragment lands mid-gate'\ngit -C " .. q(OTHER) .. " push -q origin HEAD:linux-next\nexit 0\n")
out = L:run_queue(S)
arm("ARM 10a: a PLAN-ONLY trunk move mid-gate is ADOPTED and the candidate lands",
    has(out, "adopt:land-queue:1:plan-only-move") and has(out, "land:1 "), LQ.tail(out, 3))
S = L:scaffold("noadopt")
L:candidate(S, "1002-code", "b.txt", "B")
L:prs(S, { { 2, "work/1002-code" } })
local OTHER2 = L:other(S)
L:gate(S, "mkdir -p " .. q(OTHER2 .. "/crates/x/src") .. "\nprintf 'fn main() {}\\n' > " .. q(OTHER2 .. "/crates/x/src/main.rs")
    .. "\ngit -C " .. q(OTHER2) .. " add -A\ngit -C " .. q(OTHER2) .. " commit -q -m 'fix(probe): a CRATE lands mid-gate'\ngit -C "
    .. q(OTHER2) .. " push -q origin HEAD:linux-next\nexit 0\n")
out = L:run_queue(S)
arm("ARM 10b: a move touching crates/ still RE-QUEUES — the change is a CLASSIFIER, not a decision to stop checking",
    has(out, "requeue:land-queue:2:target-moved") and not has(out, "adopt:land-queue:2"), LQ.tail(out, 3))

-- ──────────────────────────────────────────────────────────── ARM 11
-- A FROZEN TARGET HOLDS CODE, and the queue asks ORIGIN itself (1255-s4im).
-- Held BEFORE the gate: no gate is spent. 11b, the NEGATIVE CONTROL: a
-- plan-only candidate under the same live freeze lands.
S = L:scaffold("arm11")
L:candidate(S, "1101-aaaa", "a.txt", "A")
L:prs(S, { { 1, "work/1101-aaaa" } })
L:gate(S, "echo gated >> @GATE_LOG@\nexit 0\n")
local frozen = L:rev(S.WORK, "origin/linux-next")
L:git(S, "push", "-q", "origin", frozen .. ":refs/tillandsias/freeze/linux-next/fixture/1700000000")
out = L:run_queue(S)
L:git(S, "fetch", "-q", "origin", "linux-next")
after = L:rev(S.WORK, "origin/linux-next")
arm("ARM 11: a code candidate into a frozen trunk is HELD before the gate (gate not run, trunk unchanged), naming the marker",
    line(out, "^hold:land%-queue:1:frozen:refs/tillandsias/freeze/linux%-next/fixture/1700000000") and after == frozen
    and L:read(S.GATE_LOG) == "", "gate=" .. L:read(S.GATE_LOG) .. " after=" .. after .. " frozen=" .. frozen .. " " .. out)
L:must("set -e\nW=" .. q(S.WORK) .. "\ngit -C \"$W\" checkout -q -B work/1102-bbbb origin/linux-next\nmkdir -p \"$W/plan/index.d\"; echo 'x: 1' > \"$W/plan/index.d/frag.yaml\"\n"
    .. "git -C \"$W\" add -A && git -C \"$W\" commit -q -m 'work(1102-bbbb): plan only'\ngit -C \"$W\" push -q origin work/1102-bbbb\ngit -C \"$W\" checkout -q linux-next")
L:prs(S, { { 2, "work/1102-bbbb" } })
out = L:run_queue(S)
arm("ARM 11b (control): a plan-only candidate lands under the same live freeze — the hold is about held paths, not about the freeze existing",
    has(out, "land:2 "), out)

-- ──────────────────────────────────────────────────────────── ARM 12
-- A FREEZE SET WHILE THE CANDIDATE GATES IS NOT PUSHED THROUGH: the queue
-- re-asks at push. The stub gate sets the freeze, exactly where the window is.
S = L:scaffold("arm12")
L:candidate(S, "1201-aaaa", "a.txt", "A")
L:prs(S, { { 1, "work/1201-aaaa" } })
before = L:rev(S.WORK, "origin/linux-next")
L:gate(S, "git --git-dir=@REMOTE@ update-ref refs/tillandsias/freeze/linux-next/cut/1700000001 " .. q(before) .. "\nexit 0\n")
out = L:run_queue(S)
L:git(S, "fetch", "-q", "origin", "linux-next")
after = L:rev(S.WORK, "origin/linux-next")
arm("ARM 12: a freeze set DURING the gate is honoured at push — re-queued, nothing pushed, the marker named",
    line(out, "^requeue:land%-queue:1:frozen%-mid%-gate:refs/tillandsias/freeze/linux%-next/cut/1700000001") and after == before,
    "before=" .. before .. " after=" .. after .. " " .. out)
-- ARM 12b, NEGATIVE CONTROL: the same scaffold with the freeze cleared lands.
L:must("git --git-dir=" .. q(S.REMOTE) .. " update-ref -d refs/tillandsias/freeze/linux-next/cut/1700000001")
L:gate(S, GREEN)
out = L:run_queue(S)
arm("ARM 12b (control): with no freeze the same candidate lands — arm 12 detects the freeze, not refusing everything",
    has(out, "land:1 "), out)

-- ──────────────────────────────────────────────────────────── ARM 13
-- EVERY LANDING RECORDS WHAT IT OWED ITS CARRIED OBLIGATIONS (1577-568c): one
-- `Carried: <backlog> <state> [<item-or-reason>]` trailer per backlog on the
-- land commit, read from the guard on the merged tree.
S = L:scaffold("arm13")
L:must("set -e\nW=" .. q(S.WORK) .. "\nmkdir -p \"$W/methodology\" \"$W/scripts\"\ncp " .. q(L.ROOT .. "/methodology/convergence.yaml")
    .. " \"$W/methodology/\"\nprintf '#!/usr/bin/env bash\\necho ok:x\\n' > \"$W/scripts/check-x.sh\"\nprintf '.cache/\\n' > \"$W/.gitignore\"\n"
    .. "git -C \"$W\" add -A && git -C \"$W\" commit -q -m 'the rule and one decider'\ngit -C \"$W\" push -q origin linux-next")
L:candidate(S, "1301-aaaa", "notes.txt", "not in the area")
L:candidate(S, "1302-bbbb", "scripts/check-x.sh", "#!/usr/bin/env bash\necho ok:x2")
L:candidate(S, "1303-cccc", "scripts/check-x.sh", "#!/usr/bin/env bash\necho ok:x3", "Carried-Waiver: shell-to-lua no-item-in-reach")
L:prs(S, { { 1, "work/1301-aaaa" }, { 2, "work/1302-bbbb" }, { 3, "work/1303-cccc" } })
L:gate(S, 'echo "gated $(git rev-parse HEAD)" >> @GATE_LOG@\nexit 0\n')
out = L:run_queue(S)
L:git(S, "fetch", "-q", "origin", "linux-next")
local tr = L:git(S, "log", "--first-parent", "--format=%s|%(trailers:key=Carried,valueonly,separator=;)", "origin/linux-next")
-- carried_of(subject) -> that land commit's entries, one per backlog.
local function carried_of(subject)
    for l in tr:gmatch("[^\n]+") do
        if l:sub(1, #subject) == subject then
            local r = {}
            for e in l:sub(#subject + 2):gmatch("[^;]+") do r[#r + 1] = e end
            return r
        end
    end
    return {}
end
local function contains(list, v) for _, x in ipairs(list) do if x == v then return true end end return false end
local c1 = carried_of("land(1): work/1301-aaaa into linux-next")
arm("ARM 13a: a not-due candidate lands with 'Carried: shell-to-lua not-due'", contains(c1, "shell-to-lua not-due"), tr .. out)
arm("ARM 13b: a due candidate carrying a Carried-Waiver trailer lands with 'Carried: shell-to-lua waived no-item-in-reach'",
    contains(carried_of("land(3): work/1303-cccc into linux-next"), "shell-to-lua waived no-item-in-reach"), tr .. out)
-- ARM 13d: one Carried entry per backlog in the REAL convergence.yaml.
local nb, inb = 0, false
for l in (fs.read("methodology/convergence.yaml") or ""):gmatch("[^\n]*") do
    if l:match("^  backlogs:") then inb = true
    elseif inb and l:match("^[^ ]") then inb = false
    elseif inb and l:match("^    %- name: ") then nb = nb + 1 end
end
arm("ARM 13d: the land trailer carries one entry per backlog (" .. #c1 .. " of " .. nb .. " in convergence.yaml)",
    nb >= 1 and #c1 == nb, tr)
-- ARM 13c: the due, SILENT candidate is evicted before any gate runs, the
-- trailer line to add is on stdout and in the PR comment, and it never lands.
local cm = L:read(S.GH_COMMENTS)
arm("ARM 13c: a due, silent candidate is EVICTED as carried-silent before its gate, with the waiver line on stdout and on the PR",
    line(out, "^evict:land%-queue:2:carried%-silent:shell%-to%-lua$") and has(out, "Carried-Waiver: shell-to-lua <reason>")
    and line(cm, "^2 %-%-body Evicted") and line(cm, "^Carried%-Waiver: shell%-to%-lua") and not line(tr, "^land%(2%)")
    and LQ.nlines(L:read(S.GATE_LOG)) == 2, "gates=" .. LQ.nlines(L:read(S.GATE_LOG)) .. " " .. out .. " comments: " .. cm)

-- ──────────────────────────────────────────────────────────── ARM 14
-- THE PRE-BUILD LITMUS BOUND TO WHAT A CANDIDATE CHANGED RUNS BESIDE THE
-- GATE (before it since 2767-tn3v, ARM 14e/f), AND A RED EVICTS (2723-zfsa). Pre-fix the queue ran no litmus, so a
-- candidate breaking one landed green and the red surfaced at the release cut.
-- The decider is stubbed (its own arms are check-bound-prebuild-litmus.lua's);
-- this arm pins the queue's reaction to each verdict.
local function bl_stub(S, body)
    local p = S.dir .. "/bound-litmus.sh"
    L:must("printf '%s' " .. q(body) .. " > " .. q(p))
    return "bash " .. p
end
S = L:scaffold("arm14")
L:candidate(S, "1401-aaaa", "a.txt", "A")
L:prs(S, { { 1, "work/1401-aaaa" } })
L:gate(S, GREEN)
before = L:rev(S.WORK, "origin/linux-next")
out = L:run_queue(S, { BOUND_LITMUS_CMD = bl_stub(S, "echo 'RED:  litmus:x (spec s, rc 1)'\necho 'violation:bound-prebuild-litmus:1-red:litmus:x'\nexit 1\n") })
L:git(S, "fetch", "-q", "origin", "linux-next")
after = L:rev(S.WORK, "origin/linux-next")
cm = L:read(S.GH_COMMENTS)
arm("ARM 14a: a RED bound litmus EVICTS, naming the test on stdout and on the PR, and nothing lands",
    line(out, "^evict:land%-queue:1:bound%-litmus%-red:1%-red:litmus:x") and after == before
    and has(cm, "violation:bound-prebuild-litmus:1-red:litmus:x") and not has(out, "land:1 "), out .. " comments: " .. cm)
S = L:scaffold("arm14b")
L:candidate(S, "1402-bbbb", "b.txt", "B")
L:prs(S, { { 1, "work/1402-bbbb" } })
L:gate(S, GREEN)
out = L:run_queue(S, { BOUND_LITMUS_CMD = bl_stub(S, "echo 'ok:bound-prebuild-litmus:3 ran'\nexit 0\n") })
arm("ARM 14b (control): with the bound litmus green the same candidate LANDS and the queue says how many ran",
    has(out, "land:1 ") and has(out, "bound-litmus:#1 3 ran"), out)
S = L:scaffold("arm14c")
L:candidate(S, "1403-cccc", "c.txt", "C")
L:prs(S, { { 1, "work/1403-cccc" } })
L:gate(S, GREEN)
out = L:run_queue(S, { BOUND_LITMUS_CMD = bl_stub(S, "echo 'could-not-run:bound-prebuild-litmus:no base'\nexit 3\n") })
arm("ARM 14c: could-not-run is this host's state — the candidate is NOT evicted and lands, with the could-not-run named",
    has(out, "land:1 ") and has(out, "could-not-run:bound-litmus:#1") and not has(out, "evict:land-queue:1"), out)
S = L:scaffold("arm14d")
L:candidate(S, "1404-dddd", "d.txt", "D")
L:prs(S, { { 1, "work/1404-dddd" } })
L:gate(S, GREEN)
out = L:run_queue(S, { BOUND_LITMUS_CMD = bl_stub(S, "echo 'bound-litmus: selected=3 ran=3 red=0 trunk-red=1 could-not-run=1 unrun=0 42s'\n"
    .. "echo 'skip:bound-prebuild-litmus:could-not-run:litmus:needs-node'\necho 'skip:bound-prebuild-litmus:trunk-red:litmus:already-red'\n"
    .. "echo 'ok:bound-prebuild-litmus:1 ran'\nexit 0\n") })
arm("ARM 14d: a test red at trunk too and one that could not run are named skips in the queue log, with the count and seconds, and the candidate LANDS",
    has(out, "land:1 ") and has(out, "skip:bound-prebuild-litmus:trunk-red:litmus:already-red #1")
    and has(out, "skip:bound-prebuild-litmus:could-not-run:litmus:needs-node #1") and has(out, "bound-litmus: selected=3") and has(out, "42s #1")
    and not has(out, "evict:land-queue:1"), out)


-- ──────────────────────────────────────────────────────────── ARM 14e/14f
-- ORDER 2767-tn3v (R4): THE BOUND LITMUS RUNS BEFORE THE GATE, unless the
-- candidate changes a crate whose built binary a bound test reads. Pre-fix a red
-- bound litmus was found only after a full ~20 min gate.
local RED_BL = "echo 'RED:  litmus:x (spec s, rc 1)'\necho 'violation:bound-prebuild-litmus:1-red:litmus:x'\nexit 1\n"
S = L:scaffold("arm14e")
L:candidate(S, "1405-eeee", "e.txt", "E")
L:prs(S, { { 1, "work/1405-eeee" } })
L:gate(S, "echo gated >> @GATE_LOG@\nexit 0\n")
out = L:run_queue(S, { BOUND_LITMUS_CMD = bl_stub(S, RED_BL) })
local gates = LQ.nlines(L:read(S.GATE_LOG))
arm("ARM 14e: a candidate touching no plan/policy crate is judged by its bound litmus BEFORE the gate: a red evicts and the gate never runs",
    line(out, "^evict:land%-queue:1:bound%-litmus%-red:1%-red:litmus:x") and has(out, "before-gate") and gates == 0,
    "gates=" .. gates .. " " .. out)
S = L:scaffold("arm14f")
L:candidate(S, "1406-ffff", "crates/tillandsias-plan/src/x.rs", "F")
L:prs(S, { { 1, "work/1406-ffff" } })
L:gate(S, "echo gated >> @GATE_LOG@\nexit 0\n")
out = L:run_queue(S, { BOUND_LITMUS_CMD = bl_stub(S, RED_BL) })
gates = LQ.nlines(L:read(S.GATE_LOG))
arm("ARM 14f: a candidate changing crates/tillandsias-plan keeps its bound litmus AFTER the gate that builds the binary: the gate ran, then the red evicts",
    line(out, "^bound%-litmus%-deferred:#1:after%-gate") and line(out, "^evict:land%-queue:1:bound%-litmus%-red:")
    and has(out, "after-gate") and gates == 1, "gates=" .. gates .. " " .. out)
-- 14g: the budget running out before the gate (run 295: 97 unrun after 690 s on a
-- train, 9 after 600 s on #2245) is could-not-run: nobody is evicted, the gate still
-- runs once, the candidate lands, and the bound run is not repeated after the gate.
S = L:scaffold("arm14g")
L:candidate(S, "1407-gggg", "g.txt", "G")
L:prs(S, { { 1, "work/1407-gggg" } })
L:gate(S, "echo gated >> @GATE_LOG@\nexit 0\n")
local blc = S.dir .. "/bl-count"
out = L:run_queue(S, { BOUND_LITMUS_CMD = bl_stub(S, "echo run >> " .. blc .. "\necho 'could-not-run:bound-prebuild-litmus:litmus-budget:9-unrun-after-600s'\nexit 3\n") })
gates = LQ.nlines(L:read(S.GATE_LOG))
local bl_runs = LQ.nlines(L:read(blc))
arm("ARM 14g: a bound litmus out of budget before the gate is could-not-run: not evicted, gated once, lands, and not re-run after the gate",
    line(out, "^could%-not%-run:bound%-litmus:#1 rc=3 could%-not%-run:bound%-prebuild%-litmus:litmus%-budget:9%-unrun") and has(out, "(before-gate)")
    and has(out, "land:1 ") and not has(out, "evict:land-queue:1") and gates == 1 and bl_runs == 1,
    "gates=" .. gates .. " bl_runs=" .. bl_runs .. " " .. out)

-- ──────────────────────────────────────────────────────────── ARM 14h/14i
-- ORDER 2835-yu7t: THE PLAN BINARY IS REFRESHED, AND PROVEN TO BE THE
-- CANDIDATE'S, BEFORE ANY BOUND LITMUS. Run314 evicted #2353 twice with
-- could-not-run:stale-plan-binary: its fixtures ran under a binary labelled with
-- another tree's revision. The refresh, the label probe (build-id vs
-- source-revision) and the bound litmus each append to one order log.
local function label_stub(S0, want, have, olog)
    local p = S0.dir .. "/plan-label"
    L:write(p, "#!/usr/bin/env bash\ncase \"$1\" in\n  source-revision) echo '0.1.0+" .. want .. "' ;;\n"
        .. "  build-id) echo label >> " .. q(olog) .. "; echo '0.1.0+" .. have .. "' ;;\n  *) exit 2 ;;\nesac\n", true)
    return p
end
local function label_run(name, order, want, have)
    local S0 = L:scaffold(name)
    L:candidate(S0, order, name .. ".txt", "L")
    L:prs(S0, { { 1, "work/" .. order } })
    L:gate(S0, "echo gated >> @GATE_LOG@\nexit 0\n")
    local olog = S0.dir .. "/order.log"
    L:must(": > " .. q(olog))
    local o = L:run_queue(S0, {
        PLAN_REFRESH_CMD = "echo refresh >> " .. q(olog),
        BOUND_LITMUS_CMD = bl_stub(S0, "echo litmus >> " .. olog .. "\necho 'ok:bound-prebuild-litmus:1 ran'\nexit 0\n"),
        extra = { TILLANDSIAS_LAND_QUEUE_PLAN_LABEL_BIN = label_stub(S0, want, have, olog) } })
    return S0, o, text.trim(L:read(olog)), LQ.nlines(L:read(S0.GATE_LOG))
end
local S14h, o14h, ord14h, g14h = label_run("arm14h", "1408-hhhh", "1111222233334444", "1111222233334444")
arm("ARM 14h (control): with a binary labelled with the candidate's own revision the order is refresh, label, litmus, and the candidate LANDS",
    ord14h == "refresh\nlabel\nlitmus" and has(o14h, "land:1 ") and g14h == 1 and not has(o14h, "plan-binary-skew"),
    "order=[" .. ord14h .. "] gates=" .. g14h .. " " .. o14h)
local S14i, o14i, ord14i, g14i = label_run("arm14i", "1409-iiii", "1111222233334444", "9999888877776666")
arm("ARM 14i: a planted binary labelled with another tree is refused BY NAME before any bound litmus or gate runs, and nobody is evicted",
    line(o14i, "^refused:land%-queue:plan%-binary%-skew:1111222233334444:9999888877776666 ") and ord14i == "refresh\nlabel"
        and g14i == 0 and not has(o14i, "land:1 ") and not has(o14i, "evict:land-queue:1")
        and not has(L:read(S14i.GH_COMMENTS), "evicted"),
    "order=[" .. ord14i .. "] gates=" .. g14i .. " " .. o14i)

-- ──────────────────────────────────────────────────────────── ARM 14j/14k/14l
-- ORDER 2868-26c2: THE BOUND LITMUS RUNS ON THE QUEUE'S OWN PLAN BINARY, HANDED
-- TO IT AS AN ARGUMENT, AND NO LATER UNIT INHERITS IT. #2353 was evicted in
-- run321 because a fixture resolved a stale target/release binary instead of the
-- one the queue had refreshed and label-checked. An exported TILLANDSIAS_PLAN_BIN
-- once leaked from one queue unit into the next and evicted 2 PRs, so the fix is
-- an argument, never an export. The queue's binary is pinned through a scratch
-- CARGO_TARGET_DIR (the probe's first searched arm) with every named override
-- scrubbed, so the expected path is known and nothing named reaches the queue.
-- plan_binary(), not named_plan_binary(): with nothing named (the default-target
-- preflight's stripped regime) it probes the checkout's own binary, absolute, so
-- arm 14l's leakroot copy, which has no target/, still gets one (2868-26c2).
local okn, named = pcall(fixture.plan_binary)
if not okn then named = nil end
local PB_SCRUB = { "TILLANDSIAS_PLAN_BIN", "TILLANDSIAS_SCRIPT_RUNNER_BIN", "CARGO_TARGET_DIR" }
local function pb_run(name, order, queue)
    local S0 = L:scaffold(name)
    L:candidate(S0, order, name .. ".txt", "P")
    L:prs(S0, { { 1, "work/" .. order } })
    local glog = S0.dir .. "/gate-env.log"
    L:gate(S0, "echo \"gate:${TILLANDSIAS_PLAN_BIN-UNSET}\" >> " .. q(glog) .. "\necho gated >> @GATE_LOG@\nexit 0\n")
    local blog = S0.dir .. "/bl-argv.log"
    local extra, want = {}, nil
    if named and named ~= "" then
        local ct = S0.dir .. "/ct"
        want = ct .. "/release/tillandsias-plan"
        L:must("mkdir -p " .. q(ct .. "/release") .. " && ln -s " .. q(named) .. " " .. q(want))
        extra.CARGO_TARGET_DIR = ct
    end
    local saved = L.QUEUE
    if queue then L.QUEUE = queue end
    local o = L:run_queue(S0, { unset = PB_SCRUB, extra = extra,
        BOUND_LITMUS_CMD = bl_stub(S0, "printf 'argv:%s\\n' \"$*\" >> " .. q(blog)
            .. "\necho \"env:${TILLANDSIAS_PLAN_BIN-UNSET}\" >> " .. q(blog)
            .. "\necho 'ok:bound-prebuild-litmus:1 ran'\nexit 0\n") })
    L.QUEUE = saved
    return o, L:read(blog), L:read(glog), want
end
-- the predicate arm 14k asserts and arm 14l proves can fail
local function gate_env_clean(glog) return line(glog, "^gate:UNSET$") ~= nil and not has(glog, "gate:/") end
local o14j, bl14j, g14j, want14j = pb_run("arm14j", "1410-jjjj")
local pb14j = (bl14j or ""):match("argv:%-%- %-%-plan%-bin (%S+) ")
arm("ARM 14j: the bound-litmus step receives the queue's plan binary as an ARGUMENT (--plan-bin <path>, before the base), not in its env",
    pb14j ~= nil and fixture.is_abs(pb14j) and (want14j == nil or pb14j == want14j)
        and line(bl14j, "^env:UNSET$") ~= nil and has(o14j, "land:1 "),
    "want=" .. tostring(want14j) .. " bl=[" .. tostring(bl14j) .. "] " .. o14j)
arm("ARM 14k: the gate unit that runs AFTER the bound litmus in the same queue process has no TILLANDSIAS_PLAN_BIN",
    gate_env_clean(g14j) and LQ.nlines(g14j) == 1, "gate-env=[" .. tostring(g14j) .. "]")
-- 14l: the leak shape, planted. A copy of the queue whose root links every other
-- script back to the real ones, with `export TILLANDSIAS_PLAN_BIN="$PLAN"` after
-- the binary is resolved: arm 14k's predicate must go false on it.
local leak = L.TMP.abs .. "/leakroot"
L:must("mkdir -p " .. q(leak .. "/scripts") .. " && for f in " .. q(L.ROOT .. "/scripts") .. "/*; do ln -s \"$f\" "
    .. q(leak .. "/scripts") .. "/; done && rm -f " .. q(leak .. "/scripts/land-queue.sh"))
local qsrc = L:read(L.QUEUE) or ""
local planted, nplant = qsrc:gsub('(\ncase "%$PLAN" in /%*%) ;; [^\n]*\n)', '%1export TILLANDSIAS_PLAN_BIN="$PLAN"\n', 1)
L:write(leak .. "/scripts/land-queue.sh", planted, true)
local o14l, _, g14l = pb_run("arm14l", "1411-llll", leak .. "/scripts/land-queue.sh")
arm("ARM 14l (negative control): a queue with the leak shape planted (export TILLANDSIAS_PLAN_BIN) FAILS arm 14k's predicate — the arm can see a leak",
    nplant == 1 and has(o14l, "land:1 ") and not gate_env_clean(g14l), "planted=" .. nplant .. " gate-env=[" .. tostring(g14l) .. "] " .. o14l)

-- ──────────────────────────────────────────────────────────── ARM 15
-- ORDER 2767-kiah (R5): THE CITATIONS DOOR, AT THE MERGE, BEFORE THE GATE.
-- Pre-fix a citation filed by another open PR cost a full gate to learn it was
-- pending (2704-s7k5 judged it after the gate). The checker is stubbed.
local function cit(S0, body)
    local p = S0.dir .. "/citations.sh"
    L:must("printf '%s' " .. q(body) .. " > " .. q(p))
    return "bash " .. p
end
local LOGGATE = "echo gated >> @GATE_LOG@\nexit 0\n"
S = L:scaffold("arm15a")
L:candidate(S, "1501-aaaa", "a15.txt", "A")
L:prs(S, { { 1, "work/1501-aaaa" } })
L:gate(S, LOGGATE)
out = L:run_queue(S, { CITATIONS_CMD = cit(S, "echo 'blocked:citation-pending:2999-zzzz:work/2999-zzzz'\nexit 2\n") })
gates = LQ.nlines(L:read(S.GATE_LOG))
arm("ARM 15a: a citation pending on another open PR DEFERS before the gate: no gate spent, not evicted, nothing lands",
    line(out, "^deferred:citation%-pending:#1 2999%-zzzz") and gates == 0 and not has(out, "evict:land-queue:1") and not has(out, "land:1 "),
    "gates=" .. gates .. " " .. out)
S = L:scaffold("arm15b")
L:candidate(S, "1502-bbbb", "b15.txt", "B")
L:prs(S, { { 1, "work/1502-bbbb" } })
L:gate(S, LOGGATE)
out = L:run_queue(S, { CITATIONS_CMD = cit(S, "echo 'REFUSED: a.txt cites order:9999-nope'\necho 'violation:order-citations-unresolvable:1'\nexit 1\n") })
gates = LQ.nlines(L:read(S.GATE_LOG))
cm = L:read(S.GH_COMMENTS)
arm("ARM 15b: an unresolvable citation EVICTS before the gate, naming it on stdout and on the PR",
    line(out, "^evict:land%-queue:1:citations:order%-citations%-unresolvable:1") and gates == 0
        and has(cm, "violation:order-citations-unresolvable:1") and has(cm, "9999-nope"), "gates=" .. gates .. " " .. out .. " comments: " .. cm)
S = L:scaffold("arm15c")
L:candidate(S, "1503-cccc", "c15.txt", "C")
L:prs(S, { { 1, "work/1503-cccc" } })
L:gate(S, LOGGATE)
out = L:run_queue(S, { CITATIONS_CMD = cit(S, "echo 'runtime error: boom'\nexit 70\n") })
gates = LQ.nlines(L:read(S.GATE_LOG))
arm("ARM 15c (control): a checker that cannot answer is could-not-run: gated as before, lands, never evicted",
    line(out, "^could%-not%-run:land%-queue:1:citations%-door:runtime error: boom") and gates == 1 and has(out, "land:1 ")
        and not has(out, "evict:land-queue:1"), "gates=" .. gates .. " " .. out)
T:finish()
