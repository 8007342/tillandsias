#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:829-dkuc, order:2664-fm7u, spec:methodology-accountability
--
-- test-check-deslop-due.lua — the 14 arms of check-deslop-due.sh's `fixture`
-- subcommand, ported with the clock to scripts/lua/check-deslop-due.lua. Each
-- arm writes a scratch ledger and runs the clock through its seams
-- (TILLANDSIAS_DESLOP_LEDGER_DIR / _CURRENT_ORDER / _NOW / _HOST).
--
--   1  an empty ledger is due, reason=no-record, exit 1
--   2  delta 199 is not due (the negative control for the event counter)
--   3  delta 200 exactly is due (>=, not >)
--   4  delta 200 inside 48h is held by the floor
--   5  exactly 48h clears the floor
--   6  another host's sweep anchors this host's clock (fleet-wide, not host-local)
--   7  README.md is not a record
--   8  a malformed record is a refusal, exit 2
--   9  a record with no heading above it is a refusal too
--   10 record without --examined / --confirmed is refused and writes nothing
--   11 round trip: what record writes, check reads; optional fields kept
--   12 grammar: exactly one well-formed line per invocation
--   13 polarity: due exits 1, not due exits 0
--   14 the fixture never touches the real ledger
--
-- Usage: tillandsias-plan script run scripts/lua/test-check-deslop-due.lua
-- Verdict: ok:deslop-due-fixture:<n> | violation:deslop-due-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("deslop-due-fixture")
local RUNNER = fixture.plan_binary()
if RUNNER == "" then T:refuse("no-plan-binary", "the clock is Lua; build tillandsias-plan to run it") end
local ROOT = fixture.repo_root()
local CLOCK = "scripts/lua/check-deslop-due.lua"

local cur                       -- the current scratch ledger dir {rel, abs}
local function fresh() cur = T:scratch("ledger") end

local function run(args, o)
    o = o or {}
    local argv = { RUNNER, "script", "run", CLOCK }
    if #args > 0 then argv[#argv + 1] = "--"; for _, a in ipairs(args) do argv[#argv + 1] = a end end
    local r = proc.run{ argv = argv, cwd = ROOT, timeout_ms = 120000, env_unset = { "TILLANDSIAS_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"),
            TILLANDSIAS_DESLOP_LEDGER_DIR = cur.abs .. "/ledger",
            TILLANDSIAS_DESLOP_CURRENT_ORDER = o.order or "1000",
            TILLANDSIAS_DESLOP_NOW = o.now or "2026-08-21T12:00:00Z",
            TILLANDSIAS_DESLOP_HOST = "fixturehost" } }
    local out = text.trim(((r.stdout or ""):gsub("\r", "")))
    return out, r.code, "rc=" .. tostring(r.code) .. " " .. out .. " " .. (r.stderr or ""):sub(1, 200)
end
local function expect(name, want, want_rc, args, o)
    local got, rc, why = run(args, o)
    T:arm(name, got == want and rc == want_rc, why)
end
local function put(file, body)
    fs.mkdir(cur.rel .. "/ledger")
    local p = cur.rel .. "/ledger/" .. file
    fs.write(p, (fs.exists(p) and fs.read(p) or "") .. body)
end
local function marker(host, ts, order)
    put(host .. ".md", "\n## " .. ts .. " " .. host .. "\nDESLOP-SWEEP: order=" .. order .. " examined=410 confirmed=51\n")
end
local function starts(s, p) return s:sub(1, #p) == p end

-- 1. The bootstrap state is a verdict, not silence and not a failure.
fresh()
expect("1 empty-ledger-is-due-with-no-record",
    "ok:deslop-due:order=1000 last=none delta=none hours=none reason=no-record", 1, { "check" })

-- 2. Delta 199: the negative control for the event counter.
marker("fixturehost", "2026-08-01T12:00:00Z", 801)
expect("2 delta-199-is-not-due",
    "ok:deslop-not-due:order=1000 last=801 delta=199 hours=480 reason=under-threshold", 0, { "check" })

-- 3. Delta 200 exactly, well past the floor.
fresh(); marker("fixturehost", "2026-08-01T12:00:00Z", 800)
expect("3 delta-200-is-due",
    "ok:deslop-due:order=1000 last=800 delta=200 hours=480 reason=event-count", 1, { "check" })

-- 4. The filing-burst case the floor exists for.
fresh(); marker("fixturehost", "2026-08-21T09:00:00Z", 800)
expect("4 delta-200-inside-48h-is-blocked-by-the-floor",
    "ok:deslop-not-due:order=1000 last=800 delta=200 hours=3 reason=floor-48h", 0, { "check" })

-- 5. Exactly 48h is not inside the floor.
fresh(); marker("fixturehost", "2026-08-19T12:00:00Z", 800)
expect("5 exactly-48h-clears-the-floor",
    "ok:deslop-due:order=1000 last=800 delta=200 hours=48 reason=event-count", 1, { "check" })

-- 6. A sweep another host recorded moves this host's clock.
fresh()
marker("fixturehost", "2026-08-01T12:00:00Z", 700)
marker("otherhost", "2026-08-19T12:00:00Z", 900)
expect("6 another-hosts-sweep-anchors-this-hosts-clock",
    "ok:deslop-not-due:order=1000 last=900 delta=100 hours=48 reason=under-threshold", 0, { "check" })

-- 7. README.md is documentation, not a record.
put("README.md", "# readme\nDESLOP-SWEEP: order=999999 examined=0 confirmed=0\n")
expect("7 readme-is-not-a-record",
    "ok:deslop-not-due:order=1000 last=900 delta=100 hours=48 reason=under-threshold", 0, { "check" })

-- 8. A malformed record is fail:, never "no record" and never "current".
fresh(); put("fixturehost.md", "\n## 2026-08-19T12:00:00Z fixturehost\nDESLOP-SWEEP: examined=1 confirmed=0\n")
local got, rc, why = run({ "check" })
T:arm("8 malformed-record-is-a-refusal", starts(got, "fail:deslop-due:unparseable-record:") and rc == 2, why)

-- 9. Without its heading a record has no timestamp for the floor.
fresh(); put("fixturehost.md", "DESLOP-SWEEP: order=800 examined=1 confirmed=0\n")
got, rc, why = run({ "check" })
T:arm("9 headingless-record-is-a-refusal", starts(got, "fail:deslop-due:unparseable-record:") and rc == 2, why)

-- 10. An evidence-free record is refused and writes nothing.
fresh()
got, rc, why = run({ "record", "--confirmed", "3" })
local refused1 = starts(got, "fail:deslop-due:record-needs-evidence:usage:") and rc == 2
local wrote = fs.exists(cur.rel .. "/ledger")
got, rc, why = run({ "record", "--examined", "3" })
local refused2 = starts(got, "fail:deslop-due:record-needs-evidence:usage:") and rc == 2
T:arm("10 record-without-examined-or-confirmed-is-refused-and-writes-nothing",
    refused1 and refused2 and not wrote and not fs.exists(cur.rel .. "/ledger"), why)

-- 11. Round trip: a write-only marker is the 803-bqte failure.
expect("11a record-writes-a-record",
    "ok:deslop-recorded:order=1000 host=fixturehost examined=410 confirmed=51", 0,
    { "record", "--examined", "410", "--confirmed", "51", "--retracted", "51", "--net-lines", "-1200", "--order", "1000" },
    { now = "2026-08-10T12:00:00Z" })
expect("11b the-record-just-written-reads-back",
    "ok:deslop-not-due:order=1150 last=1000 delta=150 hours=264 reason=under-threshold", 0, { "check" }, { order = "1150" })
local body = fs.read(cur.rel .. "/ledger/fixturehost.md") or ""
T:arm("11c record-carries-its-optional-fields",
    body:find("retracted=51", 1, true) ~= nil and body:find("net_lines=-1200", 1, true) ~= nil, body)

-- 12. Exactly one well-formed line per invocation, in every state.
local function wellformed(s)
    if s:find("\n", 1, true) then return false end
    for _, p in ipairs{
        "^ok:deslop%-due:order=%d+ last=[%dnone]+ delta=[%-%dnone]+ hours=[%-%dnone]+ reason=[%l%-%d]+$",
        "^ok:deslop%-not%-due:order=%d+ last=%d+ delta=%-?%d+ hours=%-?%d+ reason=[%l%-%d]+$",
        "^ok:deslop%-recorded:order=%d+ host=[%w%._%-]+ examined=%d+ confirmed=%d+$",
        "^fail:deslop%-due:[%l%-]+:.*$" } do
        if s:match(p) then return true end
    end
    return false
end
local n, seen = 0, {}
for _, a in ipairs{ { "check" }, { "record", "--examined", "1", "--confirmed", "0", "--order", "1200" }, { "check" }, { "record", "--examined", "1" } } do
    local g = run(a)
    seen[#seen + 1] = g
    if wellformed(g) then n = n + 1 end
end
T:arm("12 grammar-exactly-one-line-per-invocation", n == 4, table.concat(seen, " | "))

-- 13. Polarity pin: the file is named ...-due and exits 0 when NOT due.
fresh(); marker("fixturehost", "2026-08-01T12:00:00Z", 800)
local _, rc_due = run({})
fresh(); marker("fixturehost", "2026-08-01T12:00:00Z", 801)
local _, rc_not = run({})
T:arm("13 polarity-due-is-1-not-due-is-0", rc_due == 1 and rc_not == 0,
    "due=" .. tostring(rc_due) .. " not-due=" .. tostring(rc_not))

-- 14. The real ledger is untouched.
T:arm("14 fixture-is-hermetic", not fs.exists("plan/deslop-sweeps.d/fixturehost.md"), "plan/deslop-sweeps.d/fixturehost.md exists")

T:finish()
