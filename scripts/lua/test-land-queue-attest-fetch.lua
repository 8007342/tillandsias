#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2471-8ifv, spec:ci-release
-- inputs: scripts/land-queue.sh scripts/lua/check-native-lint-attested.lua lib/lua/common/land_queue_fixture.lua
-- @env PATH HOME TMPDIR
--
-- test-land-queue-attest-fetch.lua — scripts/land-queue.sh fetches the attestation namespaces
-- (refs/attest/native-lint/* and refs/attest/smoke/*) from its remote before it gates anything.
--
-- WHY (2471-8ifv). check-native-lint-attested.lua's ref_host reads refs/attest/native-lint/<tree>
-- from the LANDER's clone only, and the queue fetched only its trunk and the daily namespaces. So
-- an attestation another host had pushed was invisible to the lander: #1740 and #1741 were evicted
-- three times on attestations already on origin (coordinator, 2026-11-29).
--
--   1 REMOTE-ONLY  a candidate touching the cfg-gated macOS crate, whose native-lint attestation
--                  ref exists ONLY on the remote (pushed from another clone), LANDS. On the pre-fix
--                  queue it is evicted native-lint (the red).
--   2 SMOKE        a refs/attest/smoke/* ref that exists only on the remote is in the lander's
--                  clone after the run.
--   3 CONTROL      a candidate touching the same crate with NO attestation anywhere is still
--                  evicted: fetching hides nothing.
--
-- Usage: tillandsias-plan script run scripts/lua/test-land-queue-attest-fetch.lua
-- Verdict: ok:land-queue-attest-fetch:<n> arms | violation:land-queue-attest-fetch:<n>-failed

local fixture = require "common.fixture"
local LQ = require "common.land_queue_fixture"
local T = fixture.new("land-queue-attest-fetch")
for _, t in ipairs({ "git", "jq" }) do
    if not fixture.which(t) then T:skip("no-" .. t .. " — every arm drives the queue with it") end
end
if not fs.exists("scripts/land-queue.sh") then T:skip("no-queue-script") end
local L = LQ.new(T)
local q, has, caps = LQ.q, LQ.has, LQ.caps
local CRATE = "crates/tillandsias-macos-tray"

-- attest(S, other, tree): from another clone, push a parentless commit whose tree IS the linted
-- subtree, carrying the Native-Lint line, to the remote's refs/attest/native-lint/<tree> — the
-- shape scripts/lua/attest-native-lint.lua --ref writes.
local function attest_native(S, other, tree)
    L:must(table.concat({ "set -e", "O=" .. q(other),
        'git -C "$O" fetch -q origin',
        'c="$(printf \'%s\\n\\nNative-Lint: macneo darwin ' .. CRATE .. '=%s clippy-all-targets-D-warnings\\n\' attest ' .. q(tree) .. ' | git -C "$O" commit-tree ' .. q(tree) .. ')"',
        'git -C "$O" push -q origin "$c:refs/attest/native-lint/' .. tree .. '"' }, "\n"))
end
local function crate_tree(S, order)
    return text.trim(L:git(S, "rev-parse", "origin/work/" .. order .. ":" .. CRATE))
end

-- ──────────────────────────────────────────────────────────── ARM 1 + 2
local S = L:scaffold("arm1")
L:candidate(S, "1001-aaaa", CRATE .. "/x.txt", "macos change")
L:git(S, "fetch", "-q", "origin")
local tree = crate_tree(S, "1001-aaaa")
local O = L:other(S, "attester")
attest_native(S, O, tree)
-- A smoke attestation, also pushed only from the other clone.
L:must(table.concat({ "set -e", "O=" .. q(O),
    'c="$(printf \'smoke\\n\' | git -C "$O" commit-tree "$(git -C "$O" rev-parse HEAD^{tree})")"',
    'git -C "$O" push -q origin "$c:refs/attest/smoke/linux/' .. string.rep("ab", 20) .. '"' }, "\n"))
-- PREMISE: the lander's clone does NOT hold either ref before the run.
local pre_n = text.trim(L:git(S, "for-each-ref", "--format=%(refname)", "refs/attest/"))
T:arm("1 PREMISE the attestations are on the remote only, not in the lander's clone", tree ~= "" and pre_n == "",
    "tree=" .. tree .. " lander refs=[" .. pre_n .. "]")
L:prs(S, { { 1, "work/1001-aaaa" } })
L:gate(S, "exit 0\n")
local out = L:run_queue(S)
local landed = caps(out, "^land:(%d+) ")[1]
T:arm("1 REMOTE-ONLY a candidate whose native-lint attestation is only on the remote lands", landed == "1", out:sub(-1500))
local smoke = text.trim(L:git(S, "for-each-ref", "--format=%(refname)", "refs/attest/smoke/"))
T:arm("2 SMOKE a refs/attest/smoke/* ref on the remote only is in the lander's clone after the run",
    has(smoke, "refs/attest/smoke/linux/" .. string.rep("ab", 20)), "smoke refs=[" .. smoke .. "]")

-- ──────────────────────────────────────────────────────────── ARM 3
S = L:scaffold("arm3")
L:candidate(S, "3001-aaaa", CRATE .. "/x.txt", "unlinted macos change")
L:prs(S, { { 1, "work/3001-aaaa" } })
L:gate(S, "exit 0\n")
out = L:run_queue(S)
local ev = caps(out, "^evict:land%-queue:1:([%w%-]+)")[1] or ""
T:arm("3 CONTROL a candidate touching the gated crate with no attestation anywhere is still evicted native-lint",
    ev:match("^native%-lint") ~= nil and caps(out, "^land:(%d+) ")[1] == nil, "evict=[" .. ev .. "] " .. out:sub(-800))

-- ──────────────────────────────────────────────────────────── ARM 4
-- 2710-7mu4: the queue runs the checker only if the file is there. A queue
-- whose checker is missing (a wrong path after a rename) must SAY so. The
-- queue is copied with its scripts/ minus the checker; the real one is untouched.
S = L:scaffold("arm4")
L:candidate(S, "4001-aaaa", CRATE .. "/x.txt", "macos change, checker missing")
L:prs(S, { { 1, "work/4001-aaaa" } })
L:gate(S, "exit 0\n")
local qs = T:scratch("queue-no-checker")
proc.run{ argv = { "cp", "-R", L.ROOT .. "/scripts", qs.abs .. "/scripts" }, timeout_ms = 120000 }
proc.run{ argv = { "rm", "-f", qs.abs .. "/scripts/lua/check-native-lint-attested.lua" }, timeout_ms = 10000 }
local real_queue = L.QUEUE
local gone = not fs.exists(qs.rel .. "/scripts/lua/check-native-lint-attested.lua")
L.QUEUE = qs.abs .. "/scripts/land-queue.sh"
-- The copy has no target/, so it is handed the same plan binary the real queue resolves.
out = L:run_queue(S, { extra = { TILLANDSIAS_PLAN_BIN = fixture.plan_binary() } })
L.QUEUE = real_queue
T:arm("4 NO-CHECKER a queue whose native-lint checker is missing says skip:native-lint:no-checker",
    gone and has(out, "skip:native-lint:no-checker:"), "checker gone=" .. tostring(gone) .. " " .. out:sub(-800))

T:finish()
