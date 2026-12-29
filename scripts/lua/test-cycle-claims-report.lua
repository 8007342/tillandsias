#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1115-srfr, order:2285-haa6, spec:ci-release
--
-- test-cycle-claims-report.lua — fixture for scripts/lua/report-held-claims.lua
-- (ported from report-held-claims.sh; this fixture from its .sh twin, 2285-haa6). The .sh asked the LIVE
-- ledger which host holds a claim, so its held arm ran only when someone did;
-- here a stub plan binary answers, and no arm reads or writes the real ledger.
--
--   The real plan binary runs the Lua in a scratch root; TILLANDSIAS_PLAN_BIN
--   points the probe at the stub, which answers the ledger question.
--
--   1 NONE     a host holding nothing gets an AFFIRMATIVE ok line, never silence
--   2 HELD     a holding host is warned, each packet named with its release
--              command, and another host's claim is not counted
--   3 NO-BIN   no plan binary is a NAMED skip, never a quiet pass (965-sxec)
--   4 ADVISORY exit 0 in every one of those states
--   5 CALL     the binary is asked exactly `expire-claims --list-live`
--   6 MUTANT   without the host filter arm 2's count is wrong
--
-- Usage: tillandsias-plan script run scripts/lua/test-cycle-claims-report.lua
-- Verdict: ok:cycle-claims-report:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("cycle-claims-report")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
local S = T:scratch()
fs.mkdir(S.rel .. "/scripts")
fs.mkdir(S.rel .. "/scripts/lua")
for _, f in ipairs{ "lua/report-held-claims.lua", "plan-binary-probe.sh", "agent-identity.sh" } do
    fs.write(S.rel .. "/scripts/" .. f, fs.read("scripts/" .. f))
end
fs.write(S.rel .. "/plan", table.concat({
    "#!/bin/sh",
    'case "$1" in capabilities) echo append-event; echo script; exit 0 ;; esac',
    'echo "$*" >> "' .. S.abs .. '/calls"',
    [[printf 'live-claim\t1115-aaaa\tfixture-held-packet\tfixturehost\t2026-01-01T00:00:00Z\n']],
    [[printf 'live-claim\t1115-cccc\tfixture-second-packet\tfixturehost\t2026-01-01T00:00:00Z\n']],
    [[printf 'live-claim\t1115-dddd\tother-packet\totherhost\t2026-01-01T00:00:00Z\n']],
    [[printf 'expire-candidate\t1115-eeee\tstale-packet\tfixturehost\t2026-01-01T00:00:00Z\n']], "" }, "\n"))
fs.write(S.rel .. "/calls", "")
T:must{ "chmod", "+x", S.abs .. "/plan", S.abs .. "/scripts/agent-identity.sh" }

-- The verdict is the LAST line now (the runner prints it after the detail).
local function report(script, host, bin, path)
    local r = proc.run{ argv = { "/usr/bin/env", "-u", "CARGO_TARGET_DIR", PLAN, "script", "run", "scripts/lua/" .. script, "--", host },
        cwd = S.abs, timeout_ms = 60000,
        env = { PATH = path or env.get("PATH"), HOME = S.abs, TILLANDSIAS_PLAN_BIN = bin } }
    local o = (r.stdout or "") .. (r.stderr or "")
    local ls = text.lines(text.trim(o))
    return r.code, o, ls[#ls] or ""
end
local function starts(o, p) return o:sub(1, #p) == p end
local has = text.contains
local BIN = S.abs .. "/plan"

local c1, o1, v1 = report("report-held-claims.lua", "nobody-1115", BIN)
T:arm("1 NONE a host holding nothing prints the affirmative ok line", starts(v1, "ok:cycle-claims-released:0 held by nobody-1115"), o1)
local c2, o2, v2 = report("report-held-claims.lua", "fixturehost", BIN)
T:arm("2 HELD the host's two claims are counted, named, and given their release command",
    starts(v2, "advisory:cycle-claims-held:2 by fixturehost") and has(o2, "1115-aaaa  fixture-held-packet") and has(o2, "1115-cccc  fixture-second-packet")
    and has(o2, "tillandsias-plan set-field 1115-aaaa status ready --reason") and not has(o2, "other-packet") and not has(o2, "stale-packet"), o2)
local c3, o3, v3 = report("report-held-claims.lua", "somehost", S.abs .. "/does-not-exist", "/usr/bin:/bin")
T:arm("3 NO-BIN an absent plan binary is a named skip, not a quiet zero", starts(v3, "skip:cycle-claims:no-plan-binary"), o3)
T:arm("4 ADVISORY exit 0 in every reachable state", c1 == 0 and c2 == 0 and c3 == 0, table.concat({ tostring(c1), tostring(c2), tostring(c3) }, ","))
local bad_call = nil
for _, l in ipairs(text.lines(fs.read(S.rel .. "/calls"))) do if l ~= "expire-claims --list-live" then bad_call = l end end
T:arm("5 CALL the binary is asked only for the live list", not bad_call and has(fs.read(S.rel .. "/calls"), "expire-claims --list-live"), tostring(bad_call))
local mut, n = fs.read("scripts/lua/report-held-claims.lua"):gsub(" and f%[4%] == HOST", "", 1)
fs.write(S.rel .. "/scripts/lua/mutant.lua", mut)
local _, o6, v6 = report("mutant.lua", "fixturehost", BIN)
T:arm("6 MUTANT without the host filter the count is wrong", n == 1 and starts(v6, "advisory:cycle-claims-held:3 by"), "n=" .. n .. " " .. o6)
T:finish()
