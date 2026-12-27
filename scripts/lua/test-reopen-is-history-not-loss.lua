#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1085-g52w, order:1570-mxcg, order:2608-auuk
--
-- test-reopen-is-history-not-loss.lua — ORDER 1085-g52w. A sanctioned reopen
-- must land; an unapplied closure must not. Ported from
-- scripts/test-reopen-is-history-not-loss.sh (2608-auuk); gate step 245 runs it.
--
-- `set-field --reopen-evidence` (650-dq6u) is the prescribed way to reopen a
-- terminally-closed packet, and it necessarily leaves a terminal EVENT beside a
-- non-terminal fold. check-fragment-status-loss refused exactly that shape, so
-- NO HOST COULD LAND A REOPEN (measured on yoga 2026-09-05 reopening 1033-iycs).
--
-- THE DISCRIMINATOR IS TIME. A terminal event OLDER than the winning status
-- transition is HISTORY. One NEWER than it, or with no transition at all, is the
-- loss the guard exists to catch.
--
-- ARM 2 IS WHY THIS FIXTURE EXISTS. Arms 1 and 3 alone would both pass against a
-- guard that had been DELETED. Arm 2 is the negative control: it fails if a fix
-- widened the accepted-status set instead of comparing timestamps (accepting
-- in_progress against a completed event deletes the guard's real subject: 11 of
-- 21 such packets on 2026-08-09).
--
-- REGIME. Each arm builds a COMPLETE scratch ledger (base + fragments) under
-- fixture scratch and runs the REAL guard with the scratch tree as its cwd.
-- Nothing reads the live ledger. Timestamps are fixed literals, the one place an
-- absolute moment is correct: the arms are about ORDERING between two stamps.
--
-- EVERY ARM CHECKS ITS PRECONDITION FIRST (the folded status of the scratch
-- ledger). The .sh's first cut wrote a walk-back the fold refused, and the guard
-- passed for a reason unrelated to the fix. A green arm over a ledger that does
-- not hold the shape under test is worth less than no arm.
--
-- Usage: tillandsias-plan script run scripts/lua/test-reopen-is-history-not-loss.lua

local fixture = require "common.fixture"
local T = fixture.new("reopen-is-history-not-loss")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then
    T:refuse("no-plan-binary", "no runnable tillandsias-plan: the guard cannot be driven, and a skip would certify nothing")
end
local GUARD = ROOT .. "/scripts/lua/check-fragment-status-loss.lua"
local E = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or "" }
local UNSET = { "TILLANDSIAS_REPO_ROOT", "TILLANDSIAS_PLAN_BIN", "GIT_DIR", "GIT_WORK_TREE" }
local W = T:scratch()

local function build_tree(name, base_status)
    local t = { rel = W.rel .. "/" .. name, abs = W.abs .. "/" .. name }
    fs.mkdir(t.rel .. "/scripts/lib")
    fs.mkdir(t.rel .. "/plan/index.d")
    for _, f in ipairs({ "scripts/plan-binary-probe.sh", "scripts/lib/tool-dispatch.sh" }) do
        local src = fs.read(f)
        if src then fs.write(t.rel .. "/" .. f, src) end
    end
    fs.write(t.rel .. "/plan/index.yaml", table.concat({
        "plan_index:", "  steps:", "    - packet_id: probe-reopen-subject", "      order: 9990-aaaa",
        "      status: " .. base_status, "      title: the packet under test", "" }, "\n"))
    return t
end
local function add_frag(t, name, body) fs.write(t.rel .. "/plan/index.d/" .. name, body) end
local function run_guard_in(t)
    local r = T:run{ PLAN, "script", "run", GUARD, "--", "--plan", PLAN, cwd = t.abs, env = E, env_unset = UNSET,
        timeout_ms = 120000 }
    return (r.stdout or "") .. (r.stderr or "")
end
local function folded_status(t)
    local r = T:run{ PLAN, "status", "probe-reopen-subject", cwd = t.abs, env = E, env_unset = UNSET, timeout_ms = 60000 }
    return (text.trim(r.stdout or ""):match("^%S+%s+(%S+)")) or ""
end
local function refuses(out) return text.contains(out, "violation:fragment-status-loss") end
local function subject_line(out)
    for _, l in ipairs(text.lines(out)) do if text.contains(l, "probe-reopen-subject") then return l end end
    return (text.lines(out)[1] or "")
end

-- ARM 1: A SANCTIONED REOPEN IS ACCEPTED. The shape set-field --reopen-evidence
-- writes: an EARLIER fragment closed the packet, a LATER one walks the status
-- back and carries the falsified event that authorises the walk-back.
local t = build_tree("reopen", "completed")
add_frag(t, "20260101t000000z-aaaaaaaa-probe.yaml", [[
events:
  - packet_id: probe-reopen-subject
    event:
      type: completed
      ts: "2026-01-01T00:00:00Z"
      host: probe
      summary: the original closure
]])
add_frag(t, "20260201t000000z-bbbbbbbb-probe.yaml", [[
status:
  - packet_id: probe-reopen-subject
    field: status
    value: in_progress
    ts: "2026-02-01T00:00:00Z"
    host: probe

events:
  - packet_id: probe-reopen-subject
    event:
      type: falsified
      ts: "2026-02-01T00:00:00Z"
      host: probe
      summary: the falsifying observation that authorises the reopen
]])
local got = folded_status(t)
if got ~= "in_progress" then
    T:arm("ARM 1 PRECONDITION: the scratch ledger folds as in_progress (the reopen happened)", false, "folds as '" .. got .. "'")
else
    local out = run_guard_in(t)
    T:arm("ARM 1: a reopen (closure OLDER than the transition) is accepted as history", not refuses(out),
        "a sanctioned reopen is still refused: " .. subject_line(out))
end

-- ARM 2: THE NEGATIVE CONTROL. An unapplied closure is still refused.
t = build_tree("unapplied", "ready")
add_frag(t, "20260301t000000z-cccccccc-probe.yaml", [[
events:
  - packet_id: probe-reopen-subject
    event:
      type: completed
      ts: "2026-03-01T00:00:00Z"
      host: probe
      summary: a closure whose status transition never landed
]])
got = folded_status(t)
if got ~= "ready" then
    T:arm("ARM 2 PRECONDITION: the scratch ledger folds as ready (an unapplied closure)", false, "folds as '" .. got .. "'")
else
    local out = run_guard_in(t)
    T:arm("NEGATIVE CONTROL: an unapplied closure (no transition) is still refused", refuses(out),
        "a terminal event with no status transition PASSED: the guard lost its subject")
end

-- ARM 3: A CLOSURE RACING A REOPEN IS REFUSED.
t = build_tree("racing", "completed")
add_frag(t, "20260401t000000z-dddddddd-probe.yaml", [[
status:
  - packet_id: probe-reopen-subject
    field: status
    value: in_progress
    ts: "2026-04-01T00:00:00Z"
    host: probe

events:
  - packet_id: probe-reopen-subject
    event:
      type: falsified
      ts: "2026-04-01T00:00:00Z"
      host: probe
      summary: the reopen
]])
add_frag(t, "20260501t000000z-eeeeeeee-probe.yaml", [[
events:
  - packet_id: probe-reopen-subject
    event:
      type: completed
      ts: "2026-05-01T00:00:00Z"
      host: probe
      summary: a closure landing AFTER the reopen
]])
got = folded_status(t)
if got ~= "in_progress" then
    T:arm("ARM 3 PRECONDITION: the scratch ledger folds as in_progress (the reopen it races happened)", false,
        "folds as '" .. got .. "'")
else
    local out = run_guard_in(t)
    T:arm("ARM 3: a terminal event NEWER than the transition is refused (a race, not history)", refuses(out),
        "a closure that POSTDATES a reopen was accepted: the comparison is inverted or absent")
end

T:finish()
