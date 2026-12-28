#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:831-ezea, order:2595-gnmd, order:2650-jz8m
-- @env PATH HOME
--
-- test-check-carry-forward.lua — fixture for the carry-forward decider,
-- scripts/lua/check-carry-forward.lua since 2650-jz8m (ported from the .sh).
-- Port of scripts/test-check-carry-forward.sh (shell-to-lua debt); the same
-- nine scenarios, plus a tenth (two gaps in one fragment) the port added, and an
-- eleventh (no checking binary) the Lua port of the decider added (2650-jz8m).
--
-- A guard never seen to FAIL is not a guard, and the claim easiest to get
-- wrong is the EXEMPTION: closures must not be named. So both directions run
-- over the same corpus shape — a fragment that touches-and-leaves-open with no
-- next_action MUST be named, one that only CLOSES MUST NOT be.
--
-- Hermetic: each scenario builds its own root (the guard, the probe, an empty
-- plan/index.d) under scratch and runs the guard there, with the binary pinned
-- by TILLANDSIAS_PLAN_BIN (783-jdeh). The live plan/index.d is never touched.
--
-- GRAMMAR ok:carry-forward-fixture:<n> arms | violation:carry-forward-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("carry-forward-fixture")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "scripts/plan-binary-probe.sh resolved nothing; build tillandsias-plan") end
local base = T:scratch()
local n = 0

local function new_root(files)
    n = n + 1
    local rel = base.rel .. "/r" .. n
    fs.mkdir(rel .. "/scripts/lua"); fs.mkdir(rel .. "/plan/index.d")
    for _, s in ipairs({ "lua/check-carry-forward.lua", "plan-binary-probe.sh" }) do
        fs.write(rel .. "/scripts/" .. s, fs.read("scripts/" .. s))
    end
    for name, body in pairs(files or {}) do fs.write(rel .. "/plan/index.d/" .. name, body) end
    return rel, ROOT .. "/" .. rel
end
local function expect(name, files, want, bin, extra)
    local rel, abs = new_root(files)
    if extra then extra(rel, abs) end
    -- 2650-jz8m: the decider is Lua, run by the real plan binary and rooted at the
    -- scratch tree; TILLANDSIAS_PLAN_BIN still pins the binary it CHECKS with.
    local r = T:run{ PLAN, "script", "run", "scripts/lua/check-carry-forward.lua", cwd = abs, timeout_ms = 60000,
        env = { TILLANDSIAS_PLAN_BIN = bin and bin(abs) or PLAN, TILLANDSIAS_REPO_ROOT = abs } }
    local got = text.trim(r.stdout or "")
    T:arm(name, got == want and r.code == 0, "got '" .. got .. "' rc=" .. tostring(r.code) .. ", want '" .. want .. "' rc=0")
end

local EV = 'events:\n  - packet_id: %s\n    event:\n      type: %s\n      ts: "2026-08-19T00:00:00Z"\n      host: fixture\n'

-- DIRECTION 1: touched and left OPEN with no next_action is NAMED
expect("1 open-touch-is-named", { ["a.yaml"] = EV:format("left-open", "progress") .. "      summary: did some of it\n" },
    "advisory:carry-forward:1 of 1 fragments")

-- DIRECTION 2 (NEGATIVE CONTROL): a fragment that only CLOSES is NOT named
expect("2 NC closure-is-exempt", { ["a.yaml"] = EV:format("closed-out", "completed") .. "      summary: finished it\n"
    .. 'status:\n  - packet_id: closed-out\n    field: status\n    value: completed\n    ts: "2026-08-19T00:00:00Z"\n    host: fixture\n' },
    "ok:carry-forward:0 of 1 fragments")

-- carry-forward on the LWW channel satisfies the check
expect("3 lww-next-action-satisfies", { ["a.yaml"] = EV:format("left-open", "progress") .. "      summary: did some of it\n"
    .. 'status:\n  - packet_id: left-open\n    field: next_action\n    value: "Run scripts/check-carry-forward.sh and quote the verdict."\n    ts: "2026-08-19T00:00:00Z"\n    host: fixture\n' },
    "ok:carry-forward:0 of 1 fragments")

-- carry-forward on an inline packet definition satisfies it too
expect("4 inline-next-action-satisfies", { ["a.yaml"] = 'packets:\n  - packet_id: fresh\n    order: 831-t\n    status: ready\n    title: "x"\n    next_action: "Write the fixture first."\n    events:\n      - type: filed\n        ts: "2026-08-19T00:00:00Z"\n        host: fixture\n' },
    "ok:carry-forward:0 of 1 fragments")

-- an EVENT-nested next_action does NOT satisfy it (answer.rs reads the PACKET field)
expect("5 event-nested-next-action-is-not-carry-forward", { ["a.yaml"] = 'packets:\n  - packet_id: buried\n    order: 831-t\n    status: ready\n    title: "x"\n    events:\n      - type: progress\n        ts: "2026-08-19T00:00:00Z"\n        host: fixture\n        next_action: "invisible to plan next"\n' },
    "advisory:carry-forward:1 of 1 fragments")

-- mixed corpus: the count is fragments-with-gaps of fragments-checked
expect("6 mixed-corpus-counts-fragments", { ["a.yaml"] = EV:format("open-one", "note"), ["b.yaml"] = EV:format("closed-one", "verified"),
    ["c.yaml"] = EV:format("open-two", "progress") }, "advisory:carry-forward:2 of 3 fragments")

-- an UNREADABLE fragment is neither checked nor clean (787-f7dh)
expect("7 unparseable-is-not-counted-as-clean", { ["a.yaml"] = "packets:\n  - packet_id: x\n    events:\n      - type: note\n        summary: broke the parse: an unquoted colon-space does it\n" },
    "ok:carry-forward:0 of 0 fragments")

-- a binary that predates the subcommand skips LOUDLY, never `ok`
expect("8 stale-binary-skips-loudly", { ["a.yaml"] = EV:format("left-open", "note") }, "skipped:carry-forward:stale-plan-binary",
    function(abs) return abs .. "/stale-plan" end,
    function(rel, abs)
        fs.write(rel .. "/stale-plan", '#!/bin/sh\n[ "$1" = capabilities ] && { printf "status\\ncheck\\nquery\\n"; exit 0; }\nexit 1\n')
        T:must{ "chmod", "+x", abs .. "/stale-plan" }
    end)

-- two open packets in ONE fragment count one fragment, not two (added by the
-- port: the shell fixture never had a fragment with two gaps, so a counter
-- that counted gaps as fragments survived it)
expect("10 two-gaps-in-one-fragment-count-once", { ["a.yaml"] = EV:format("open-a", "note") .. EV:format("open-b", "note"):gsub("^events:\n", "") },
    "advisory:carry-forward:1 of 1 fragments")

-- no checking binary at all skips by name, never `ok` (added by the Lua port,
-- 2650-jz8m: a decider that read a missing binary as a clean ledger survived
-- every arm above). The probe honours a pinned path on existence alone.
expect("11 no-binary-skips-by-name", { ["a.yaml"] = EV:format("left-open", "note") }, "skipped:carry-forward:no-plan-binary",
    function(abs) return abs .. "/absent-plan" end)

-- no fragments at all: the compacted checkout costs nothing and says so
expect("9 empty-corpus-is-ok", nil, "ok:carry-forward:0 of 0 fragments")
T:finish()
