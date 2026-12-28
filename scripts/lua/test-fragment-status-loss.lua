#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, order:783-xyk5, order:785-sqe6, order:787-f7dh, order:696-6byc, order:797-qm4t, order:812-d45t, order:864-hv2n, order:2717-7v6d, order:2912-zcgp
-- @env PATH HOME
--
-- test-fragment-status-loss.lua — hermetic scenarios for the status-loss gate
-- (scripts/lua/check-fragment-status-loss.lua). Port of
-- scripts/test-fragment-status-loss.sh (2717-7v6d): every scenario and check
-- the .sh made, plus a mutant of the guard.
--
-- The bar is MUTATION CONTROL, not coverage: every class the gate exists to
-- catch is seeded as a real defect in a throwaway ledger, and the gate must
-- still REFUSE it; every refusal has a negative control that must pass. Each
-- scenario builds its own sandbox (synthetic base ledger, its own fragments,
-- its own binary: the real one, or a stub for the degraded lanes), so nothing
-- depends on the live ledger. The RUNNER is always the real binary (a stub
-- cannot run Lua); the binary the guard ASKS is named with --plan.
--
--   MUTANT  a guard whose declared-class test never fires passes scenario 2's
--           discarded terminal declaration, so scenario 2 is what catches it.
--
-- Usage:   tillandsias-plan script run scripts/lua/test-fragment-status-loss.lua
-- Verdict: ok:fragment-status-loss-fixture:<n> arms | violation:fragment-status-loss-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("fragment-status-loss-fixture")
local ROOT = fixture.repo_root()
local GUARD = ROOT .. "/scripts/lua/check-fragment-status-loss.lua"
local REAL = fixture.plan_binary()
if REAL == "" then T:skip("tillandsias-plan not built; cannot exercise the fold") end

local LEDGER = [=[
plan_index:
  version: v1
  root: plan/
  steps:
    - packet_id: alpha-packet
      order: 900
      title: "alpha"
      status: ready
      kind: fix
      depends_on: []
    - packet_id: beta-packet
      order: 901
      title: "beta"
      status: in_progress
      kind: fix
      depends_on: []
]=]

-- sandbox(name, bin) -> { rel, abs }: two packets, both non-terminal in the fold.
local function sandbox(name, bin)
    local d = T:scratch(name)
    T:must{ "mkdir", "-p", d.abs .. "/scripts", d.abs .. "/plan/index.d", d.abs .. "/target/release" }
    T:must{ "cp", ROOT .. "/scripts/plan-binary-probe.sh", d.abs .. "/scripts/" }
    T:must{ "cp", bin or REAL, d.abs .. "/target/release/tillandsias-plan" }
    T:must{ "chmod", "+x", d.abs .. "/target/release/tillandsias-plan" }
    fs.write(d.rel .. "/plan/index.yaml", LEDGER)
    return d
end
local function frag(d, name, body) fs.write(d.rel .. "/plan/index.d/" .. name, body) end
-- The guard over a sandbox, from inside it. TILLANDSIAS_REPO_ROOT and PROJECT_ROOT
-- are dropped (1637-arwp): the runner's root lookup honours them before the cwd.
local function run_guard(d, guard)
    local r = proc.run{ argv = { REAL, "script", "run", guard or GUARD, "--", "--plan", d.abs .. "/target/release/tillandsias-plan" },
        cwd = d.abs, env_unset = { "TILLANDSIAS_REPO_ROOT", "TILLANDSIAS_PLAN_BIN", "PROJECT_ROOT" }, timeout_ms = 120000 }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local function has(s, p) return s:find(p, 1, true) ~= nil end
local function check(name, want_rc, want, rc, out)
    return T:arm(name, rc == want_rc and (want == "" or has(out, want)), "want rc=" .. want_rc .. " got rc=" .. tostring(rc) .. "; out=" .. out:sub(1, 600))
end
local function stub(name, body)
    local d = T:scratch(name)
    fs.write(d.rel .. "/stub", body)
    T:must{ "chmod", "+x", d.abs .. "/stub" }
    return d.abs .. "/stub"
end

-- 1. NEGATIVE CONTROL: declarations that MATCH the fold pass.
local S = sandbox("clean")
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "declares what the fold already says"
]=])
local rc, out = run_guard(S)
check("matching declaration passes", 0, "ok:no-fragment-status-loss:1 checked", rc, out)

-- 2. MUTATION: a terminal declaration the fold discarded (635-i6vm).
local LOST = [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: completed
    title: "declares completed; the fold still says ready"
]=]
local S2 = sandbox("lost")
frag(S2, "a.yaml", LOST)
rc, out = run_guard(S2)
check("MUTATION discarded terminal declaration refuses", 1, "alpha-packet: declared 'completed' in a fragment, folds as 'ready'", rc, out)

-- 3. NEGATIVE CONTROL: a NON-terminal mismatch is not a loss (649-b2e4).
S = sandbox("ahead")
frag(S, "a.yaml", [=[
packets:
  - packet_id: beta-packet
    order: 901
    status: ready
    title: "stale ready; the fold moved on to in_progress"
]=])
rc, out = run_guard(S)
check("fold ahead of a non-terminal declaration passes", 0, "ok:no-fragment-status-loss:1 checked", rc, out)

-- 4. MUTATION: a closure EVENT with no status transition (752-pst5 / 624-q4jj).
S = sandbox("event")
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "a completed event, no status entry"
    events:
      - type: completed
        ts: "2026-08-17T02:30:00Z"
        host: fixture
        summary: closed without writing the status LWW entry
]=])
rc, out = run_guard(S)
check("MUTATION closure event without transition refuses", 1, "alpha-packet: has a 'completed' EVENT but folds as 'ready'", rc, out)

-- 5. NEGATIVE CONTROL: prose quoting the marker is not a declaration.
S = sandbox("prose")
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "quotes the marker in prose"
    context: |
      A host once wrote `type: completed` events with no status block.
      Quoting the marker is not an event declaration.
    events:
      - type: filed
        ts: "2026-08-17T02:30:00Z"
        host: fixture
        summary: filed
]=])
rc, out = run_guard(S)
check("prose quoting the marker is not a declaration", 0, "ok:no-fragment-status-loss:1 checked", rc, out)

-- 6. 598-kibt: the per-file boundary stays isolated.
S = sandbox("boundary")
frag(S, "a.yaml", [=[
packets:
  - packet_id: beta-packet
    order: 901
    status: in_progress
    title: "last packet of this file, progress only"
    events:
      - type: progress
        ts: "2026-08-17T02:30:00Z"
        host: fixture
        summary: partial
]=])
frag(S, "b.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "first packet of the next file, closure event"
    events:
      - type: completed
        ts: "2026-08-17T02:31:00Z"
        host: fixture
        summary: done
]=])
rc, out = run_guard(S)
check("file boundary isolated: only the real closure is flagged", 1, "alpha-packet: has a 'completed' EVENT but folds as 'ready'", rc, out)
T:arm("beta-packet did not inherit across the file boundary", not has(out, "beta-packet"), out:sub(1, 600))

-- 7. 702-68zj: a binary predating the rule SKIPS the event pass loudly.
S = sandbox("stale", stub("stub-no-events", [=[
#!/bin/sh
[ "$1" = capabilities ] && { printf 'status\ncheck\nquery\n'; exit 0; }
[ "$1" = status ] && { printf '900\tready\talpha-packet\n'; exit 0; }
exit 1
]=]))
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "stale binary lane"
]=])
rc, out = run_guard(S)
check("stale binary skips the event pass loudly, not as a violation", 0, "predates fragment-terminal-events", rc, out)

-- 8. 783-xyk5 FAIL-SAFE: batch unavailable still catches the defect.
S = sandbox("fallback", stub("stub-no-query", [=[
#!/bin/sh
[ "$1" = capabilities ] && { printf 'status\ncheck\nquery\nfragment-terminal-events\n'; exit 0; }
[ "$1" = status ] && {
    case "$2" in
        alpha-packet) printf '900\tready\talpha-packet\n'; exit 0 ;;
    esac
    exit 0
}
[ "$1" = fragment-terminal-events ] && exit 0
# `query` is advertised but deliberately unimplemented.
exit 1
]=]))
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: completed
    title: "terminal declaration, batch path unavailable"
]=])
rc, out = run_guard(S)
check("FAIL-SAFE unusable batch falls back and still refuses", 1, "alpha-packet: declared 'completed' in a fragment, folds as 'ready'", rc, out)
T:arm("the fallback announces itself", has(out, "batched fold unavailable"), "fallback taken silently: " .. out:sub(1, 400))

-- 8b. 2912-zcgp: the three verbs run side by side, 200 fragments at a time. What
-- each one finds sits in the SECOND batch here, and each must land in its own pass.
S = sandbox("second-batch")
for i = 1, 200 do frag(S, string.format("a%03d.yaml", i), "events: []\n") end
frag(S, "b1.yaml", "events:\n  - packet_id: alpha-packet\n    event:\n      type: completed\n      ts: \"2026-01-01T00:00:00Z\"\n")
frag(S, "b2.yaml", "events:\n  - packet_id: nobody-filed-this\n    event:\n      type: note\n      ts: \"2026-01-01T00:00:00Z\"\n")
frag(S, "b3.yaml", "events:\n  - packet_id: misfiled-packet\n    order: 901\n    title: \"a definition\"\n")
rc, out = run_guard(S)
check("second batch: the closure event is refused", 1, "alpha-packet: has a 'completed' EVENT but folds as 'ready'", rc, out)
T:arm("second batch: the unknown addressee and the misfiled definition are each reported by their own pass",
    has(out, "nobody-filed-this: an events block addresses it") and has(out, "b3.yaml: misfiled-packet is a packet DEFINITION")
        and not has(out, "nobody-filed-this: has a 'completed' EVENT"), out:sub(1, 600))
frag(S, "b4.yaml", "a: [\n")
rc, out = run_guard(S)
check("second batch: an unparseable fragment is refused by name", 1, "unparseable: plan/index.d/b4.yaml", rc, out)

-- 9. the batch path is the DEFAULT with a real binary (control for 8).
S = sandbox("batchdefault")
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "real binary, batch path expected"
]=])
rc, out = run_guard(S)
T:arm("real binary uses the batched fold", not has(out, "batched fold unavailable"), "fell back to per-packet lookups: " .. out:sub(1, 400))

-- 10. 785-sqe6 MUTATION: an events-ONLY fragment is still examined.
S = sandbox("eventsonly")
frag(S, "a.yaml", [=[
events:
  - packet_id: alpha-packet
    event:
      type: completed
      ts: "2026-08-17T03:10:00Z"
      host: fixture
      summary: "closed via append-event; no packets block, no status entry"
]=])
rc, out = run_guard(S)
check("MUTATION events-only fragment still refuses", 1, "alpha-packet: has a 'completed' EVENT but folds as 'ready'", rc, out)

-- 11. 785-sqe6 NEGATIVE CONTROL: events-only against a fold that took it.
S = sandbox("eventsonly-ok")
frag(S, "a.yaml", [=[
status:
  - packet_id: alpha-packet
    field: status
    value: completed
    ts: "2026-08-17T03:11:00Z"
    host: fixture

events:
  - packet_id: alpha-packet
    event:
      type: completed
      ts: "2026-08-17T03:11:00Z"
      host: fixture
      summary: closed WITH the status LWW entry beside it
]=])
rc, out = run_guard(S)
check("events-only fragment whose transition landed passes", 0, "ok:no-fragment-status-loss:", rc, out)
local zero = false
for l in out:gmatch("[^\n]+") do if l == "ok:no-fragment-status-loss:0 checked" then zero = true end end
T:arm("the events-only examination is visible in the checked count", not zero, "reported 0 checked: the event pass did not run")

-- 12. 785-sqe6 CONTROL: genuinely nothing to examine stays fast and quiet.
S = sandbox("nothing")
frag(S, "a.yaml", [=[
events:
  - packet_id: alpha-packet
    event:
      type: progress
      ts: "2026-08-17T03:12:00Z"
      host: fixture
      summary: progress is not a closure
]=])
rc, out = run_guard(S)
check("no declarations and no closure events passes as 0 checked", 0, "ok:no-fragment-status-loss:0 checked", rc, out)
S = sandbox("emptydir")
rc, out = run_guard(S)
check("empty fragment directory passes as 0 checked", 0, "ok:no-fragment-status-loss:0 checked", rc, out)

-- 13. 787-f7dh MUTATION: an UNPARSEABLE fragment hiding a closure.
S = sandbox("unparseable")
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "carries a closure the parser never reaches"
    events:
      - type: completed
        ts: "2026-08-17T03:12:00Z"
        host: fixture
        summary: broke the parse: an unquoted colon-space does it
]=])
rc, out = run_guard(S)
check("MUTATION unparseable fragment hiding a closure refuses", 1, "violation:fragment-status-loss:1", rc, out)
T:arm("the refusal names the unparseable fragment", has(out, "plan/index.d/a.yaml"), out:sub(1, 600))

-- 14. 787-f7dh NEGATIVE CONTROL: the parseable twin is judged on its merits.
S = sandbox("parseable-twin")
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "same fragment, summary quoted"
    events:
      - type: completed
        ts: "2026-08-17T03:12:00Z"
        host: fixture
        summary: "broke the parse: an unquoted colon-space does it"
]=])
rc, out = run_guard(S)
check("the parseable twin is read and judged on its merits", 1, "alpha-packet", rc, out)
T:arm("a valid fragment is never reported unparseable", not has(out, "UNPARSEABLE"), out:sub(1, 600))

-- 696-6byc: the remedy must match the class that actually fired.
S = sandbox("remedy-event")
frag(S, "a.yaml", [=[
events:
  - packet_id: alpha-packet
    event:
      type: completed
      ts: "2026-08-17T11:20:00Z"
      host: fixture
      summary: "terminal event, no status transition — the EVENT class"
]=])
rc, out = run_guard(S)
check("event-class violation prints the event remedy", 1, "REMEDY (event):", rc, out)
T:arm("event-class violation does not print the declared remedy", not has(out, "REMEDY (declared):"), out:sub(1, 600))
S = sandbox("remedy-declared")
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: completed
    title: "terminal status declared under packets: and discarded by the G-Set"
]=])
rc, out = run_guard(S)
check("declared-class violation prints the declared remedy", 1, "REMEDY (declared):", rc, out)
T:arm("declared-class violation does not print the event remedy", not has(out, "REMEDY (event):"), out:sub(1, 600))

-- 797-qm4t: a NON-TERMINAL event on an unknown packet_id is REPORTED (advisory).
S = sandbox("anyevent-unknown")
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "a real packet, so the fold knows something"
events:
  - packet_id: ghost-packet
    event:
      type: note
      ts: "2026-08-17T23:30:00Z"
      host: fixture
      summary: "a note addressed to a packet nobody ever filed"
]=])
rc, out = run_guard(S)
check("non-terminal event on an unknown packet_id is named", 0, "ghost-packet: an events block addresses it but NO SUCH PACKET is in the fold", rc, out)
T:arm("unknown-pid note reports without failing the gate", out:sub(1, 10) ~= "violation:", out:sub(1, 400))
S = sandbox("anyevent-known")
frag(S, "a.yaml", [=[
packets:
  - packet_id: alpha-packet
    order: 900
    status: ready
    title: "a real packet"
events:
  - packet_id: alpha-packet
    event:
      type: note
      ts: "2026-08-17T23:30:00Z"
      host: fixture
      summary: "an ordinary note on a real packet"
]=])
rc, out = run_guard(S)
T:arm("no advisory for a note on a packet the fold knows", not has(out, "an events block addresses it"), out:sub(1, 400))

-- 812-d45t: a packet DEFINITION under `events:` is REPORTED (advisory).
S = sandbox("misplaced-definition")
frag(S, "a.yaml", [=[
events:
  - packet_id: dropped-on-the-floor
    order: 999
    status: ready
    kind: bug
    title: "a packet definition written under the wrong key"
    deliverable: "should be reported, not silently discarded"
]=])
rc, out = run_guard(S)
check("misplaced packet definition is named", 0, "dropped-on-the-floor is a packet DEFINITION under", rc, out)
T:arm("misplaced definition reports without failing the gate", out:sub(1, 10) ~= "violation:", out:sub(1, 400))
S = sandbox("correct-definition")
frag(S, "a.yaml", [=[
packets:
  - packet_id: properly-filed
    order: 999
    status: ready
    kind: bug
    title: "a packet definition under the correct key"
    deliverable: "must draw no advisory"
]=])
rc, out = run_guard(S)
T:arm("no advisory for a definition under packets:", not has(out, "is a packet DEFINITION under"), out:sub(1, 400))

-- 864-hv2n: parse state must not leak BETWEEN fragment files.
S = sandbox("cross-file-leak")
frag(S, "a.yaml", [=[
events:
  - packet_id: beta-packet
    event:
      type: note
      ts: "2026-08-23T17:00:00Z"
      host: fixture
      summary: "a trailing event, deliberately the last packet_id in this file"
]=])
frag(S, "b.yaml", [=[
packets:
  - order: 902
    packet_id: gamma-fresh
    status: completed
    kind: fix
    title: "declared complete at birth in a LATER file"
    depends_on: []
]=])
rc, out = run_guard(S)
T:arm("parse state does not leak between fragment files", not has(out, "beta-packet"), out:sub(1, 600))
check("a later file's own declaration is judged on its own merits", 0, "", rc, out)

-- 864-hv2n: the house style (order first, packet_id beneath) must be SEEN.
S = sandbox("house-style-declaration")
frag(S, "a.yaml", [=[
packets:
  - order: 900
    packet_id: alpha-packet
    status: completed
    kind: fix
    title: "re-declared terminal in house key order — the G-Set drops this"
    depends_on: []
]=])
rc, out = run_guard(S)
check("order-first declaration is seen and its loss refused", 1, "alpha-packet", rc, out)

-- MUTANT: the guard with its declared-class test never firing.
local src = fs.read("scripts/lua/check-fragment-status-loss.lua")
local site = "if got ~= nil and got ~= want and is_terminal(want) then"
local s1, e1 = src:find(site, 1, true)
if not s1 then
    T:arm("MUTANT the mutation site exists in the guard (else the mutant never applies)", false, "no '" .. site .. "'")
else
    local m = T:scratch("mutant")
    fs.write(m.rel .. "/check-fragment-status-loss.lua", src:sub(1, s1 - 1) .. "if false then" .. src:sub(e1 + 1))
    local mrc, mout = run_guard(S2, m.abs .. "/check-fragment-status-loss.lua")
    T:arm("MUTANT a guard whose declared-class test never fires passes scenario 2's discarded completion",
        mrc == 0 and not has(mout, "declared 'completed' in a fragment"), "mutant rc=" .. tostring(mrc) .. " " .. mout:sub(1, 300))
end

T:finish()
