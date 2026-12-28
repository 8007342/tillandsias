#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:meta-orchestration, plan 790-u8x6, order:2386-lrg1
-- @env PATH HOME
--
-- test-ledger-node-claim-resolution.lua — hermetic fixtures for the claim probe's ID RESOLUTION
-- half (order 790-u8x6): does the id name a real packet at all? And of the lease itself:
-- one winner, whether the node is free or its lease has expired (2921-zza8). Ported from
-- test-ledger-node-claim-resolution.sh (2386-lrg1).
--
-- `claim` once answered `claimed:<id>` for any string: a cycle held two phantom leases while
-- the real packets stayed claimable (2026-08-17). Every case runs the REAL
-- scripts/lua/claim-ledger-node.lua against a FIXTURE ledger (TILLANDSIAS_LEDGER_CLAIM_INDEX).
--
--    1  NEGATIVE CONTROL a real packet_id still claims
--    2  a real order token claims
--    3  a slashed real packet_id claims
--    4  MUTATION a near-miss id is refused as unknown (rc=2)
--    4b a refused claim leaves no lease behind
--    5  release stays permissive for an unresolvable id
--    6  status stays permissive for an unresolvable id
--    7  an unverifiable ledger degrades LOUDLY and still leases
--    8  every verdict line matches the grammar (5/5)
--    9  an orphaned lease dir past its TTL is reclaimed (1553-kvmf, BSD stat)
--   10  CONTROL a fresh holderless lease dir is still live
--   11  eight claimers of a free node: one claims, seven are told in-flight
--   12  eight claimers of an expired lease: one reclaims (the .sh let up to four)
--   12b a claimer that saw the lease expired looks again once it holds the takeover
--   13  a held node is live, and release frees it
--   14  the holder has the fields crates/tillandsias-plan inspect_lease reads
--   15  a takeover under way blocks; one killed a minute ago does not
--   16  usage
--   17  run as the skill says, with no variable naming a plan binary, it still resolves the id
--
-- ENV. The probe reads TILLANDSIAS_LEDGER_LEASE_{ROOT,TTL_SECS,ID} and _CLAIM_INDEX; all
-- TILLANDSIAS_* are dropped and only the fixture's own are passed, plus TILLANDSIAS_PLAN_BIN
-- (this checkout's plan binary, absolute), so an ambient TTL or lease id cannot leak in.
--
-- GRAMMAR ok:ledger-node-claim-resolution:<n> arms | violation:ledger-node-claim-resolution:<n>-failed
--       | refused:ledger-node-claim-resolution:<reason>

local fixture = require "common.fixture"
local T = fixture.new("ledger-node-claim-resolution")
local ROOT = fixture.repo_root()
local CLAIM = ROOT .. "/scripts/lua/claim-ledger-node.lua"
if not fs.exists("scripts/lua/claim-ledger-node.lua") then T:refuse("subject-missing", CLAIM) end
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if PLAN ~= "" and not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end

local W = T:scratch()
fs.mkdir(W.rel .. "/fixture/plan")
fs.write(W.rel .. "/fixture/plan/index.yaml", [[
plan_index:
  packets:
    - packet_id: fixture-real-node
      order: 900-aaaa
      status: ready
      title: A real fixture packet
    - packet_id: fixture-parent/fixture-child
      order: 900-bbbb
      status: ready
      title: A real fixture packet with a slashed id
]])
local INDEX = W.abs .. "/fixture/plan/index.yaml"

local function claim(root, index, extra, ...)
    local e = { TILLANDSIAS_LEDGER_LEASE_ROOT = root, TILLANDSIAS_LEDGER_CLAIM_INDEX = index }
    e.TILLANDSIAS_PLAN_BIN = PLAN
    e.PATH, e.HOME = env.get("PATH"), env.get("HOME")
    for k, v in pairs(extra or {}) do e[k] = v end
    local spec = { PLAN, "script", "run", CLAIM, "--", ... }
    spec.cwd, spec.env, spec.env_unset, spec.timeout_ms = ROOT, e, { "TILLANDSIAS_*" }, 30000
    local r = T:run(spec)
    return text.trim(r.stdout or ""), r.code, r.stderr or ""
end
local function run_claim(root, ...) return claim(root, INDEX, nil, ...) end
local function L(n) return W.abs .. "/l" .. n end
local function got(o, rc) return "out=" .. o .. " rc=" .. tostring(rc) end

local o, rc = run_claim(L(1), "claim", "fixture-real-node")
T:arm("1 NEGATIVE CONTROL a real packet_id still claims (rc=0)", o == "ok:ledger-claim:claimed:fixture-real-node" and rc == 0, got(o, rc))

o, rc = run_claim(L(2), "claim", "900-aaaa")
T:arm("2 a real order token claims (rc=0)", o == "ok:ledger-claim:claimed:900-aaaa" and rc == 0, got(o, rc))

o, rc = run_claim(L(3), "claim", "fixture-parent/fixture-child")
T:arm("3 a slashed real packet_id claims (rc=0)", o == "ok:ledger-claim:claimed:fixture-parent/fixture-child" and rc == 0, got(o, rc))

o, rc = run_claim(L(4), "claim", "fixture-reel-node")
T:arm("4 MUTATION a near-miss id is refused as unknown (rc=2)", o == "refused:ledger-claim:unknown:fixture-reel-node" and rc == 2, got(o, rc))
local ls = text.trim(T:run{ "ls", "-A", L(4) }.stdout or "")
T:arm("4b a refused claim leaves no lease behind", ls == "", ls)

T:must{ "mkdir", "-p", L(5) }
o, rc = run_claim(L(5), "release", "fixture-obsoleted-node")
T:arm("5 release stays permissive for an unresolvable id (rc=0)", o == "ok:ledger-claim:released:fixture-obsoleted-node" and rc == 0, got(o, rc))

o, rc = run_claim(L(6), "status", "fixture-obsoleted-node")
T:arm("6 status stays permissive for an unresolvable id", o == "ok:ledger-claim:free:fixture-obsoleted-node" and rc == 0, got(o, rc))

local err
o, rc, err = claim(L(7), W.abs .. "/nonexistent/plan/index.yaml", nil, "claim", "some-node")
T:arm("7 an unverifiable ledger degrades LOUDLY and still leases (rc=0)",
    o == "ok:ledger-claim:claimed:some-node" and rc == 0 and text.contains(err, "could not verify"), got(o, rc) .. " err=" .. err)

local all = {}
for _, a in ipairs{ { "claim", "fixture-real-node" }, { "claim", "fixture-real-node" }, { "claim", "fixture-nope" },
    { "status", "fixture-real-node" }, { "release", "fixture-real-node" } } do
    local x = run_claim(L(8), a[1], a[2])
    for _, l in ipairs(text.lines(x)) do if l ~= "" then all[#all + 1] = l end end
end
local good = 0
for _, l in ipairs(all) do
    if text.is_match(l, "^(ok:ledger-claim:(claimed|reclaimed|released|live|free)|blocked:ledger-claim:in-flight|refused:ledger-claim:unknown):[a-z0-9._/-]+$") then good = good + 1 end
end
T:arm("8 every verdict line matches the grammar (5/5)", #all == 5 and good == 5, good .. "/" .. #all .. " well-formed")

-- 9: aged with touch -t, the aging CHECKED with find -mmin before the verdict counts.
local lease9 = L(9) .. "/fixture-real-node.lease"
T:must{ "mkdir", "-p", lease9 }
T:must{ "touch", "-t", "202001010000", lease9 }
local aged = text.trim(T:run{ "find", lease9, "-maxdepth", "0", "-mmin", "+60" }.stdout or "")
if aged == "" then
    T:arm("9 an orphaned lease dir past its TTL is reclaimed (rc=0)", false, "orphan setup: the lease dir was not aged")
else
    o, rc = claim(L(9), INDEX, { TILLANDSIAS_LEDGER_LEASE_TTL_SECS = "60" }, "claim", "fixture-real-node")
    T:arm("9 an orphaned lease dir past its TTL is reclaimed (rc=0)", o == "ok:ledger-claim:reclaimed:fixture-real-node" and rc == 0,
        got(o, rc) .. " (pre-1553-kvmf darwin: in-flight forever)")
end

T:must{ "mkdir", "-p", L(10) .. "/fixture-real-node.lease" }
o, rc = claim(L(10), INDEX, { TILLANDSIAS_LEDGER_LEASE_TTL_SECS = "3600" }, "claim", "fixture-real-node")
T:arm("10 CONTROL a fresh holderless lease dir is still live (the write window holds)",
    o == "blocked:ledger-claim:in-flight:fixture-real-node" and rc == 1, got(o, rc))

-- 11/12: rounds of eight at once.
local shell = require "common.shell"
local function race(name, expired_first)
    local worst, rounds = "", 6
    for r = 1, rounds do
        local root = L(name .. r)
        if expired_first then claim(root, INDEX, { TILLANDSIAS_LEDGER_LEASE_TTL_SECS = "0" }, "claim", "900-aaaa") end
        local x = shell.run("ledger-claim-race", 'for i in 1 2 3 4 5 6 7 8; do "$1" script run "$2" -- claim 900-aaaa 2>/dev/null & done; wait\n',
            { args = { PLAN, CLAIM }, cwd = ROOT, strict = false, timeout_ms = 60000, env = { PATH = env.get("PATH"), HOME = env.get("HOME"),
              TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_LEDGER_LEASE_ROOT = root, TILLANDSIAS_LEDGER_CLAIM_INDEX = INDEX } })
        local won, held = 0, 0
        for _, l in ipairs(text.lines(x.stdout or "")) do
            if l == "ok:ledger-claim:" .. (expired_first and "reclaimed" or "claimed") .. ":900-aaaa" then won = won + 1 end
            if l == "blocked:ledger-claim:in-flight:900-aaaa" then held = held + 1 end
        end
        if won ~= 1 or held ~= 7 then worst = "round " .. r .. ": " .. won .. " won, " .. held .. " told in-flight" end
    end
    return worst
end
local w = race("11r", false)
T:arm("11 eight claimers of a free node have one winner", w == "", w)
w = race("12r", true)
T:arm("12 eight claimers of an expired lease have one winner", w == "", w)

-- 12b: another claimer finishes its takeover between this one's first look and its mkdir.
claim(L(12), INDEX, { TILLANDSIAS_LEDGER_LEASE_TTL_SECS = "0" }, "claim", "900-aaaa")
fs.mkdir(W.rel .. "/bin")
fs.write(W.rel .. "/bin/mkdir", '#!/bin/sh\ncase "$1" in */taking-over) printf "lease_id=other\\nexpires_epoch=99999999999\\n" > "${1%/taking-over}/holder" ;; esac\n'
    .. 'PATH="${PATH#*:}"\nexec mkdir "$@"\n')  -- the stub's own dir is the first entry
T:must{ "chmod", "+x", W.abs .. "/bin/mkdir" }
o, rc = claim(L(12), INDEX, { PATH = W.abs .. "/bin:" .. env.get("PATH") }, "claim", "900-aaaa")
local kept = T:run{ "cat", L(12) .. "/900-aaaa.lease/holder" }.stdout or ""
T:arm("12b a late claimer leaves the winner's new lease alone", o == "blocked:ledger-claim:in-flight:900-aaaa" and rc == 1
    and text.contains(kept, "lease_id=other\n"), got(o, rc) .. " " .. kept)

run_claim(L(13), "claim", "900-aaaa")
o = run_claim(L(13), "status", "900-aaaa")
run_claim(L(13), "release", "900-aaaa")
local o2 = run_claim(L(13), "status", "900-aaaa")
T:arm("13 a held node is live, and release frees it", o == "ok:ledger-claim:live:900-aaaa" and o2 == "ok:ledger-claim:free:900-aaaa", o .. " " .. o2)

claim(L(14), INDEX, { TILLANDSIAS_LEDGER_LEASE_TTL_SECS = "60", TILLANDSIAS_LEDGER_LEASE_ID = "me-1" }, "claim", "fixture-parent/fixture-child")
local h = T:run{ "cat", L(14) .. "/fixture-parent__fixture-child.lease/holder" }.stdout or ""
local from, to = h:match("\nacquired_epoch=(%d+)\nexpires_epoch=(%d+)\n")
T:arm("14 the holder names who, where and until when", text.contains(h, "\nlease_id=me-1\n") and h:find("\nhost=%S+\n") ~= nil
    and from and tonumber(to) - tonumber(from) == 60 and h:find("\nacquired_at=%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ\n") ~= nil, h)

claim(L(15), INDEX, { TILLANDSIAS_LEDGER_LEASE_TTL_SECS = "0" }, "claim", "900-aaaa")
local taking = L(15) .. "/900-aaaa.lease/taking-over"
T:must{ "mkdir", taking }
o = run_claim(L(15), "claim", "900-aaaa")
T:must{ "touch", "-t", "202001010000", taking }
o2 = run_claim(L(15), "claim", "900-aaaa")
T:arm("15 a takeover under way blocks, a dead one does not", o == "blocked:ledger-claim:in-flight:900-aaaa" and o2 == "ok:ledger-claim:reclaimed:900-aaaa", o .. " " .. o2)

for _, a in ipairs{ {}, { "claim" }, { "claim", "a b" }, { "claim", "a;b" }, { "a", "b" } } do
    o, rc = run_claim(L(16), table.unpack(a))
    T:arm("16 usage: [" .. table.concat(a, " ") .. "]", o == "refused:ledger-claim:usage" and rc == 2, got(o, rc))
end

o, rc = claim(L(17), INDEX, { TILLANDSIAS_PLAN_BIN = "", TILLANDSIAS_SCRIPT_RUNNER_BIN = "" }, "claim", "fixture-reel-node")
T:arm("17 an unknown id is refused with no plan binary named", o == "refused:ledger-claim:unknown:fixture-reel-node" and rc == 2, got(o, rc))

T:finish()
