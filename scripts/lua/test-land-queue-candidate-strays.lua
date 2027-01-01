#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2698-dy4z, order:3118-ng52, spec:ci-release
-- inputs: scripts/land-queue.sh scripts/plan-binary-probe.sh scripts/lib-freeze-paths.sh scripts/release-freeze.sh scripts/change-class.sh scripts/agent-identity.sh scripts/allocate-gate-step-prefix.sh scripts/lua/land-queue-host-door.lua scripts/lua/shadow-intake.lua lib/lua/common/ crates/tillandsias-plan/
-- @env PATH HOME TMPDIR
--
-- test-land-queue-candidate-strays.lua — litmus:land-queue-removes-candidate-strays.
-- run268 (2026-12-08): #2078's gate left images/default/policy-bin/source-commit
-- untracked in the queue checkout (ignored on its branch, not on trunk); the next
-- candidate's gate went red on it and the queue held the run as trunk-red. Between
-- candidates the queue removes the files that became untracked during the last
-- one, names them, and touches neither target/ nor a file untracked before.
--
-- Usage: tillandsias-plan script run scripts/lua/test-land-queue-candidate-strays.lua
-- Verdict: ok:land-queue-candidate-strays:<n> arms | violation:land-queue-candidate-strays:<n>-failed

local fixture = require "common.fixture"
local LQ = require "common.land_queue_fixture"
local T = fixture.new("land-queue-candidate-strays")
for _, t in ipairs({ "git", "jq" }) do
    if not fixture.which(t) then T:skip("no-" .. t .. " — every arm drives the queue with it") end
end
if not fs.exists("scripts/land-queue.sh") then T:skip("no-queue-script") end
local L = LQ.new(T)
local q, line, has = LQ.q, LQ.line, LQ.has

local S = L:scaffold("strays")
-- An ignored local file the operator keeps in the queue checkout: untracked before
-- any candidate, so the sweep must leave it (the dirty-tree door only reads
-- unignored paths).
L:must("set -e\nW=" .. q(S.WORK) .. "\necho pre-existing.txt > \"$W/.gitignore\"\ngit -C \"$W\" add .gitignore\ngit -C \"$W\" commit -q -m ignore\ngit -C \"$W\" push -q origin linux-next\necho pre > \"$W/pre-existing.txt\"")
L:candidate(S, "2698-aaaa", "a.txt", "A")
L:candidate(S, "2698-bbbb", "b.txt", "B")
L:prs(S, { { 1, "work/2698-aaaa" }, { 2, "work/2698-bbbb" } })
-- The first candidate's gate leaves a stray and a cache file; any gate that finds
-- the stray is red, as run268's second candidate was.
L:gate(S, 'if [ -f images/stray-out ]; then echo "violation:stub-gate:stray-read"; exit 1; fi\n'
    .. 'if [ ! -f b.txt ]; then mkdir -p images target/cache; echo x > images/stray-out; echo c > target/cache/keep; fi\n'
    .. 'echo "gated $(git rev-parse HEAD)" >> @GATE_LOG@\nexit 0\n')
local out = L:run_queue(S)
local W = S.WORK
T:arm("the second candidate is not red on the first one's stray: both land",
    line(out, "^ok:land%-queue:.*landed=2") and not has(out, "stray-read"), out)
T:arm("the queue names the removed stray and the candidate it came from",
    line(out, "^cleanup:land%-queue:strays%-after:#1:images/stray%-out "), out)
-- 3118-ng52: ask test(1), not the text of ls's error. Only GNU ls quotes the name it
-- cannot find, so on macOS the "gone" arm was always red and the two "kept" arms
-- could never be.
local left = L:sh("cd " .. q(W) .. " && for f in pre-existing.txt target/cache/keep images/stray-out; do "
    .. "if [ -e \"$f\" ]; then echo \"present:$f\"; else echo \"absent:$f\"; fi; done")
T:arm("a file untracked before the candidate is kept", line(left, "^present:pre%-existing%.txt$"), left)
T:arm("nothing under target/ is touched", line(left, "^present:target/cache/keep$"), left)
T:arm("the stray is gone after the run", line(left, "^absent:images/stray%-out$"), left)
T:finish()
