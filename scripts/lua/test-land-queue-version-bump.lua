#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:3064-f7mj, spec:ci-release
-- inputs: scripts/land-queue.sh scripts/plan-binary-probe.sh scripts/lib-freeze-paths.sh scripts/release-freeze.sh scripts/change-class.sh scripts/agent-identity.sh scripts/lua/allocate-gate-step-prefix.lua scripts/lua/land-queue-host-door.lua scripts/lua/shadow-intake.lua lib/lua/common/ crates/tillandsias-plan/
-- @env PATH HOME TMPDIR
--
-- test-land-queue-version-bump.lua — a local build's VERSION bump is not dirt.
-- 3064-f7mj (macuahuitl, run 431): `./build.sh --install` bumps VERSION's build
-- counter in the queue checkout (operator ruling: local builds keep the
-- autoincrement), and the next run refused fail:land-queue:dirty-tree. When that
-- bump is the ONLY dirt (same y.m.d, a strictly higher build), the queue
-- restores VERSION from HEAD, says so in one note line, and goes on. Any other
-- dirt, and any other VERSION change, still refuses.
--
-- Usage: tillandsias-plan script run scripts/lua/test-land-queue-version-bump.lua
-- Verdict: ok:land-queue-version-bump:<n> arms | violation:land-queue-version-bump:<n>-failed

local fixture = require "common.fixture"
local LQ = require "common.land_queue_fixture"
local T = fixture.new("land-queue-version-bump")
for _, t in ipairs({ "git", "jq" }) do
    if not fixture.which(t) then T:skip("no-" .. t .. " — every arm drives the queue with it") end
end
if not fs.exists("scripts/land-queue.sh") then T:skip("no-queue-script") end
local L = LQ.new(T)
local q, line, has = LQ.q, LQ.line, LQ.has

-- world(name, version_on_disk, extra) -> S, after committing VERSION 56.12.23.3
-- and leaving the working tree with `version_on_disk` (and `extra` dirt).
local function world(name, version_on_disk, extra)
    local S = L:scaffold(name)
    local W = q(S.WORK)
    L:must("set -e\nW=" .. W .. "\necho 56.12.23.3 > \"$W/VERSION\"\ngit -C \"$W\" add VERSION\n"
        .. "git -C \"$W\" commit -q -m version\ngit -C \"$W\" push -q origin linux-next\n"
        .. "echo " .. version_on_disk .. " > \"$W/VERSION\"\n" .. (extra or ""))
    L:prs(S, {})
    L:gate(S, "exit 0\n")
    return S
end
-- The premise of every arm: the tree really is dirty before the run.
local function dirt(S) return L:sh("cd " .. q(S.WORK) .. " && git status --porcelain") end

local S = world("bump", "56.12.23.4")
local pre = dirt(S)
T:arm("premise: a same-day higher build leaves VERSION modified", has(pre, " M VERSION"), pre)
local out = L:run_queue(S)
T:arm("a same-day higher build is not dirt: the run is not refused dirty-tree",
    not has(out, "dirty-tree"), out)
T:arm("the queue names the restore in one note line",
    line(out, "^note:land%-queue:restored%-local%-version%-bump:56%.12%.23%.4%->56%.12%.23%.3$"), out)
local v = L:read(S.WORK .. "/VERSION")
T:arm("VERSION is HEAD's again", has(v, "56.12.23.3"), v)

S = world("other-dirt", "56.12.23.4", "echo x > \"$W/base.txt\"")
out = L:run_queue(S)
T:arm("a bump beside any other dirty file still refuses dirty-tree",
    line(out, "^fail:land%-queue:dirty%-tree") and not has(out, "restored-local-version-bump"), out)

S = world("new-day", "56.12.24.1")
out = L:run_queue(S)
T:arm("a VERSION on another day is not a local bump: refused dirty-tree",
    line(out, "^fail:land%-queue:dirty%-tree"), out)

S = world("lower", "56.12.23.2")
out = L:run_queue(S)
T:arm("a lower build is not a local bump: refused dirty-tree",
    line(out, "^fail:land%-queue:dirty%-tree"), out)

S = world("untracked", "56.12.23.4", "echo y > \"$W/new.txt\"")
out = L:run_queue(S)
T:arm("a bump beside an untracked file still refuses dirty-tree",
    line(out, "^fail:land%-queue:dirty%-tree"), out)
T:finish()
