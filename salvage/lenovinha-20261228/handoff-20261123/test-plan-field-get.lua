-- @trace order:1261-bn7v, order:2292-62a5, spec:ci-release
-- @env TILLANDSIAS_PLAN_BIN
--
-- test-plan-field-get.lua — the folded-long-form-field primitive. Ported from
-- the .sh (2292-62a5), off the live ledger: the .sh asked it about one row, so
-- it would go red when that row was archived, and its arm 4 compared two trees
-- that usually agree.
--
-- THE TERNARY IS THE POINT (1260-2qgi). set / unset / no-such-packet are THREE
-- outcomes: a field that is unset is not a field that is empty, and neither is
-- a packet that does not exist. Collapsing them is how a lane compares ""
-- against "" and admits a push that drops a peer's lines (1261-bn7v).
--
--   1 SET    a set field prints its folded value (the fragment's, not the
--            base's) and exits 0
--   2 UNSET  exits 3 with empty stdout
--   3 ABSENT a packet that does not exist exits 1
--   4 CWD    two trees that DISAGREE each answer from their own ledger, which is
--            what lets the lane fold an extracted copy of origin
--
-- Verdict: ok:plan-field-get:<n> | violation:plan-field-get:<n> | skip:…

local fixture = require "common.fixture"
local T = fixture.new("plan-field-get")
local P = fixture.plan_binary()
if P == "" then T:skip("no-plan-binary") end

local function tree(tag, base, frag)
    local d = T:scratch(tag)
    fs.mkdir(d.rel .. "/plan/index.d")
    fs.write(d.rel .. "/plan/index.yaml", "packets:\n  - packet_id: fixture-packet\n    order: 950-fix\n    status: ready\n" ..
        "    next_action: |\n      " .. base .. "\n")
    if frag then
        fs.write(d.rel .. "/plan/index.d/20260101t000001z-x.yaml", "status:\n  - packet_id: fixture-packet\n    field: next_action\n" ..
            "    value: " .. frag .. "\n    ts: \"2026-01-01T00:00:01Z\"\n    host: host-a\n")
    end
    return d
end
local function get(d, ref, field)
    local r = T:run{ P, "field-get", ref, field, cwd = d.abs, timeout_ms = 60000 }
    return r.code, text.trim(r.stdout or ""), r.stderr or ""
end

local A, B = tree("a", "BASE A.", "FOLDED-A"), tree("b", "BASE B.")
local rc, o, e = get(A, "9999-nosuch", "next_action")
if e:find("unknown subcommand", 1, true) or o:find("unknown subcommand", 1, true) then
    T:skip("subcommand-absent-in-this-binary")
end
T:arm("3 ABSENT a packet that does not exist exits 1, distinct from unset's 3", rc == 1 and o == "", "rc=" .. tostring(rc) .. " out=" .. o)
rc, o = get(A, "fixture-packet", "next_action")
T:arm("1 SET a set field prints its folded value and exits 0", rc == 0 and o == "FOLDED-A", "rc=" .. tostring(rc) .. " out=" .. o)
local rcb, ob = get(B, "fixture-packet", "next_action")
T:arm("4 CWD two trees that disagree each answer from their own ledger", rcb == 0 and ob == "BASE B." and o ~= ob, "a=" .. o .. " b=" .. ob)
rc, o = get(A, "fixture-packet", "progress_summary")
T:arm("2 UNSET an unset field exits 3 with empty stdout", rc == 3 and o == "", "rc=" .. tostring(rc) .. " out=" .. o)
T:finish()
