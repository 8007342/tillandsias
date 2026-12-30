#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, order:1190-swen, order:2596-5ntx
--
-- test-smoke-forge-lane-cold-host-outcome.lua — order 1190-swen.
--
-- Section 2 of the smoke runbook resets the substrate, so Vault is COLD and
-- holds no GitHub token. The in-forge lane therefore reaches the Credential
-- Channel Guard and hard-stops there, before any committable work. That is the
-- CORRECT outcome on a post-reset host, but the lane still exits 0, and a
-- reader who takes opencode_exit=0 as the pass condition concludes the forge
-- did a cycle's worth of work. It did not; it could not have.
--
-- Coordinator ruling 2026-09-14, option (a): the guard-stop IS section 4's
-- expected cold-host outcome. Option (b), a scoped token after section 3, was
-- declined: a clean room that holds a credential is not a clean room.
-- MEASURED on pirria 2026-09-14 (04-opencode.log:848-862).
--
-- HERMETIC: the lane logs are synthesised in memory. It spawns nothing, never
-- touches podman, and needs no toolchain: floor-host work by design.
-- Ported from scripts/test-smoke-forge-lane-cold-host-outcome.sh (2596-5ntx);
-- keeps the verdict line the litmus greps:
--   ok:smoke-forge-lane-cold-host-outcome:7 step(s) | fail:smoke-forge-lane-cold-host-outcome:<n> step(s) failed
--
-- Usage: tillandsias-plan script run scripts/lua/test-smoke-forge-lane-cold-host-outcome.lua

local fixture = require "common.fixture"
local T = fixture.new("smoke-forge-lane-cold-host-outcome")
local RUNBOOK = "skills/smoke-curl-install-and-test-e2e/SKILL.md"

-- The predicate the runbook tells the operator to assert, kept in ONE place so
-- the fixture and the runbook cannot drift into two different rules.
local GUARD_RE = [[blocked:upstream-(no-credential|auth-unpublished)]]

-- <lane-log text>, <lane exit code> -> "cold-host-pass" | "finding-no-guard-stop".
-- The exit code is accepted and deliberately never consulted (step 4).
local function cold_host_verdict(log, _exit)
    if text.is_match(log, GUARD_RE) then return "cold-host-pass" end
    return "finding-no-guard-stop"
end

local function has_mo_full(log)
    for _, l in ipairs(text.lines(log)) do
        if l:find("^MO%-FULL: ") then return true end
    end
    return false
end

local runbook = fs.read(RUNBOOK)
if not runbook then T:refuse("no-runbook", RUNBOOK .. " is missing") end

-- STEP 1: the runbook carries the assertion and the ruling.
T:arm("runbook carries 4a-cold and forge_lane_outcome",
    text.contains(runbook, "4a-cold") and text.is_match(runbook, GUARD_RE)
        and text.contains(runbook, "forge_lane_outcome"))

-- The old wording is the sentence 1190-swen exists to remove. If it comes back,
-- say so rather than pass quietly.
T:arm("the 'forge run clean' PASS wording is gone",
    not text.contains(runbook, "init clean, forge run clean"),
    "the runbook still tells the operator to write 'forge run clean'")

-- STEP 2: a real cold-host lane log passes.
local cold = table.concat({
    "tillandsias forge lane starting",
    "enclave: vault proxy router git inference forge up",
    "scripts/check-credential-channel.sh",
    "blocked:upstream-no-credential",
    "agent: claimed nothing, drained nothing, filed nothing, committed nothing",
}, "\n") .. "\n"
T:arm("cold-host lane log reads as PASS", cold_host_verdict(cold, 0) == "cold-host-pass")

-- STEP 3: NEGATIVE CONTROL. Exit 0 WITHOUT the guard line fails. This is the
-- whole packet: the two signals are independent and only the second is
-- evidence. A fixture that omitted it would pass a lane that skipped the guard.
local no_guard = "tillandsias forge lane starting\nenclave: vault proxy router git inference forge up\nagent: ran a cycle\n"
T:arm("NEGATIVE CONTROL: exit 0 without the guard line FAILS",
    cold_host_verdict(no_guard, 0) == "finding-no-guard-stop",
    "a lane that never reached the guard was accepted as a pass")

-- STEP 4: the verdict does not depend on the exit code at all. Its own step,
-- because a rule that quietly consulted the exit code would contradict the
-- runbook while still passing step 3.
local v0, v1 = cold_host_verdict(cold, 0), cold_host_verdict(cold, 1)
T:arm("verdict is independent of the lane exit code", v0 == v1, "exit 0 -> " .. v0 .. " but exit 1 -> " .. v1)

-- STEP 5: the ABSENT MO-FULL marker is the correct cold-host residue. A lane
-- that stopped at the guard has not completed its exit contract and must not
-- claim it did.
T:arm("cold-host lane emits NO MO-FULL marker", not has_mo_full(cold))

local warm = "tillandsias forge lane starting\nok:gh-keyring-push-verified\nMO-FULL: COMPLETE deadbeef linux-next deadbeef\n"
T:arm("a warm-room lane is reported as a FINDING, not a pass",
    cold_host_verdict(warm, 0) == "finding-no-guard-stop" and has_mo_full(warm))

T:finish{
    ok = function(p) return "ok:smoke-forge-lane-cold-host-outcome:" .. p .. " step(s)" end,
    fail = function(n) return "fail:smoke-forge-lane-cold-host-outcome:" .. n .. " step(s) failed" end,
}
