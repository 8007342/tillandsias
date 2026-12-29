#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:662-s9z5, order:943-unii, order:2027-e2cf, spec:ci-release
-- inputs: images/default/lib-common.sh plan/index.yaml scripts/check-plan-binary-current.sh scripts/lua/check-resumable-claim-dirt.lua scripts/lua/check-stranded-in-progress.lua scripts/cycle-preflight.sh scripts/lib/tool-dispatch.sh scripts/lua/check-fragment-status-loss.lua scripts/lua/test-plan-binary-probe-release-over-debug.lua scripts/plan-binary-probe.sh scripts/lua/reclaim-stranded-claims.lua scripts/lua/regenerate-cheatsheet-index.lua scripts/lua/select-work-batch.lua scripts/with-wsl2-builder.sh scripts/wsl-plan-expert-ensure.sh VERSION lib/lua/common/ crates/tillandsias-plan/
--
-- test-reclaim-stranded-claims.lua — the stranded-claim reaper after its 662-s9z5
-- rewrite (delegate to expire-claims; typed refusals; an apply that reclaims nothing exits
-- non-zero). Ported from the .sh of the same name (paid by 2027-e2cf); same six cases, each
-- in its own scratch tree. Since the reaper's own Lua port it drives
-- scripts/lua/reclaim-stranded-claims.lua through the plan binary.
--
-- WHY. The original defect was a sweep that printed `candidates=7 reclaimed=0 mode=apply` as
-- a SUCCESS line for a whole session, so the cases pin both directions: a stale claim IS
-- reclaimed, and a fresh one is refused BY NAME with a typed reason and a non-zero apply.
--
--   1 STALE    a 48 h claim is listed, reclaimed by --apply, and the packet is ready again
--   2 FRESH    NEGATIVE CONTROL: a 1 h claim is refused `within-ttl`, the no-op apply exits 1
--   3 EMPTY    nothing stranded is a clean zero
--   4 BARE     (943-unii) `--ttl-hours` / `--now` with no value exit 2 naming themselves, and
--              do not hang (a 20 s timeout is the assertion: the pre-fix loop never returned)
--   5 BAD-TTL  abc, 0 and -5 exit 2 with `mode=refused-bad-ttl:<v>`, not expire-claims' cause
--   6 GOOD     POSITIVE CONTROL for 4 and 5: `--ttl-hours 24` and `--ttl-hours=24` dry-run
--   7 MUTANT   a reaper without the apply-reclaimed-nothing refusal fails case 2
--
-- Fixed instants and a pinned NOW (761-g36m).
--
-- Usage: tillandsias-plan script run scripts/lua/test-reclaim-stranded-claims.lua
-- Verdict: ok:reclaim-stranded-claims:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("reclaim-stranded-claims")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
SUBJECT = nil -- a mutant's path, copied instead of the real reaper when set
local NOW = "1787443200" -- 2026-08-23T00:00:00Z

local function scaffold(claim_ts)
    local d = T:scratch()
    fs.mkdir(d.rel .. "/scripts/lua"); fs.mkdir(d.rel .. "/plan/index.d")
    -- plan-binary-probe.sh: the stranded sweep sources it from the tree root to find its binary
    for _, f in ipairs({ "lua/reclaim-stranded-claims.lua", "lua/check-stranded-in-progress.lua", "plan-binary-probe.sh" }) do
        fs.write(d.rel .. "/scripts/" .. f, fs.read((f == "lua/reclaim-stranded-claims.lua" and SUBJECT) or ("scripts/" .. f)))
    end
    fs.write(d.rel .. "/plan/index.yaml", "packets:\n  - packet_id: fix-claimed\n    order: 901-aaaa\n    title: \"f\"\n"
        .. "    status: in_progress\n    desired_release: v0.5\n    pickup_role: linux\n    events:\n"
        .. "      - type: note\n        ts: \"" .. claim_ts .. "\"\n        host: fixturehost\n"
        .. "        summary: claimed for cycle " .. claim_ts .. "\n")
    return d
end
local function run(d, ...)
    local r = proc.run{ argv = { PLAN, "script", "run", "scripts/lua/reclaim-stranded-claims.lua", "--", ... }, cwd = d.abs, timeout_ms = 20000,
        env_unset = { "TILLANDSIAS_*", "GIT_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_PLAN_BIN = PLAN } }
    return "\n" .. (r.stdout or ""):gsub("\r", "") .. (r.stderr or ""), r.code, r.status
end
local function plan(d, ...)
    local r = proc.run{ argv = { PLAN, ... }, cwd = d.abs, timeout_ms = 30000, env_unset = { "TILLANDSIAS_*", "GIT_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") } }
    return r.stdout or "", r.code
end

-- 1 STALE
local d = scaffold("2026-08-21T00:00:00Z")
local o1, c1 = run(d, "--now", NOW)
local o2, c2 = run(d, "--apply", "--now", NOW)
local st = plan(d, "status", "901-aaaa"):match("^[^\t]*\t([^\t\n]*)") or ""
T:arm("1 STALE a 48 h claim is listed, reclaimed by --apply, and the packet is ready again",
    c1 == 0 and o1:find("\nreclaim\t901%-aaaa\tfix%-claimed\t") ~= nil
        and c2 == 0 and text.contains(o2, "summary: candidates=1 reclaimed=1 refused=0 mode=apply") and st == "ready",
    "dry rc=" .. tostring(c1) .. " apply rc=" .. tostring(c2) .. " status=" .. st .. o1:sub(1, 200) .. o2:sub(1, 200))

-- 2 FRESH (negative control)
d = scaffold("2026-08-22T23:00:00Z")
o1, c1 = run(d, "--now", NOW)
o2, c2 = run(d, "--apply", "--now", NOW)
T:arm("2 FRESH a 1 h claim is refused within-ttl by name and the no-op apply exits 1",
    c1 == 0 and o1:find("\nrefused\t901%-aaaa\tfix%-claimed\twithin%-ttl\n") ~= nil
        and c2 == 1 and text.contains(o2, "summary: candidates=1 reclaimed=0 refused=1 mode=apply"),
    "dry rc=" .. tostring(c1) .. " apply rc=" .. tostring(c2) .. o1:sub(1, 200) .. o2:sub(1, 200))

-- 3 EMPTY
d = scaffold("2026-08-21T00:00:00Z")
local _, sc = plan(d, "set-field", "901-aaaa", "status", "ready", "--host", "fixturehost", "--reason", "fixture reset")
o1, c1 = run(d, "--apply", "--now", NOW)
T:arm("3 EMPTY nothing stranded is a clean zero",
    sc == 0 and c1 == 0 and text.contains(o1, "summary: candidates=0 reclaimed=0 refused=0 mode=apply"),
    "set-field rc=" .. tostring(sc) .. " rc=" .. tostring(c1) .. o1:sub(1, 300))

-- 4 BARE (943-unii): refuse by name, never hang
d = scaffold("2026-08-21T00:00:00Z")
for _, flag in ipairs({ "--ttl-hours", "--now" }) do
    local o, c, s = run(d, flag)
    T:arm("4 BARE " .. flag .. " with no value exits 2 naming itself and does not hang",
        s == "exited" and c == 2 and text.contains(o, "mode=refused-missing-value:" .. flag),
        "status=" .. tostring(s) .. " rc=" .. tostring(c) .. o:sub(1, 200))
end

-- 5 BAD-TTL: its own cause
d = scaffold("2026-08-21T00:00:00Z")
for _, bad in ipairs({ "abc", "0", "-5" }) do
    local o, c = run(d, "--ttl-hours", bad)
    T:arm("5 BAD-TTL --ttl-hours " .. bad .. " exits 2 with its own named cause",
        c == 2 and text.contains(o, "mode=refused-bad-ttl:" .. bad), "rc=" .. tostring(c) .. o:sub(1, 200))
end

-- 6 GOOD (positive control for 4 and 5)
d = scaffold("2026-08-21T00:00:00Z")
o1, c1 = run(d, "--ttl-hours", "24", "--now", NOW)
o2, c2 = run(d, "--ttl-hours=24", "--now", NOW)
T:arm("6 GOOD valid --ttl-hours in both forms dry-runs",
    c1 == 0 and text.contains(o1, "mode=dry-run") and c2 == 0 and text.contains(o2, "mode=dry-run"),
    "rc=" .. tostring(c1) .. "/" .. tostring(c2) .. o1:sub(1, 160) .. o2:sub(1, 160))

-- 7 MUTANT: the no-op-apply refusal removed. Case 2's check must refuse it.
local src = fs.read("scripts/lua/reclaim-stranded-claims.lua") or ""
local needle = 'if APPLY and candidates > 0 and reclaimed == 0 then'
local mut = src:gsub(needle:gsub("%p", "%%%0"), "if false then", 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/reclaim.lua", mut)
SUBJECT = M.rel .. "/reclaim.lua"
d = scaffold("2026-08-22T23:00:00Z")
SUBJECT = nil
o2, c2 = run(d, "--apply", "--now", NOW)
T:arm("7 MUTANT a reaper without the no-op-apply refusal fails case 2's check",
    mut ~= src and not (c2 == 1 and text.contains(o2, "summary: candidates=1 reclaimed=0 refused=1 mode=apply")),
    "rc=" .. tostring(c2))
T:finish()
