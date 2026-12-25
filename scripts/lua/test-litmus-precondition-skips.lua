#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2707-pvj3, order:2707-3mve, spec:ci-release
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-litmus-precondition-skips.lua — litmus:precondition-absent-is-a-skip-not-a-red.
-- Two litmus went red on an ENVIRONMENT fact rather than on their property:
--   litmus:approval-broker-signs-an-action-bound-record needs a tillandsias built
--     with --features tray (else `approval request` answers refused:approval:not-compiled)
--   litmus:audio-studio-separates-stems-from-safetensors-only needs the registered
--     Demucs weights for its reconstruction arms
-- Each now names its absent precondition as skip:<name>:could-not-run:<what>, and
-- is red only when its property fails with the precondition present. Each side
-- is an arm, run through the REAL litmus runner with the REAL litmus's own
-- success_pattern and failure_pattern, read from its yaml.
--
--   1 APPROVAL ABSENT   a headless binary that answers refused:approval:not-compiled
--                       -> the real fixture says skip:...:could-not-run:no-tray-build,
--                          and the runner reports [SKIP], never [FAIL]
--   2 APPROVAL PRESENT  a headless binary that runs but breaks the broker property
--                       -> the real fixture refuses, and the runner reports [FAIL]
--   3 AUDIO ABSENT      the fixture's output with its pipeline arms passing and no
--                       weights -> [SKIP] (the runner decides a final skip: line before
--                       any pattern, so its could-not-run text is not a failure)
--   4 AUDIO PRESENT     a pipeline arm failing beside the same skip line -> [FAIL]
--   5 AUDIO ORDER       in the fixture source the failures' violation is emitted
--                       before the missing-weights skip, so a failing arm can never
--                       hide behind the skip
-- No tray binary is built and no weights are fetched: both sides are constructed.
--
-- Usage: tillandsias-plan script run scripts/lua/test-litmus-precondition-skips.lua
-- Verdict: ok:litmus-precondition-skips:<n> arms | violation:litmus-precondition-skips:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("litmus-precondition-skips")
local ROOT = fixture.repo_root()
local PLAN = fixture.named_plan_binary() or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN")
if PLAN == nil or PLAN == "" then PLAN = fixture.plan_binary() end
if PLAN == "" then T:skip("no-plan-binary") end
local S = T:scratch("lp")
fs.mkdir(S.rel .. "/lt"); fs.mkdir(S.rel .. "/rt"); fs.mkdir(S.rel .. "/bin")

-- the real litmus's own patterns, so this cannot drift from what the gate reads
local function patterns(file)
    local body = fs.read("openspec/litmus-tests/" .. file)
    return body:match('\n    success_pattern: "([^\n]-)"\n'), body:match('\n    failure_pattern: "([^\n]-)"\n')
end
local AP_OK, AP_BAD = patterns("litmus-approval-broker-signs-an-action-bound-record.yaml")
local AU_OK, AU_BAD = patterns("litmus-audio-studio-separates-stems-from-safetensors-only.yaml")
if not (AP_OK and AP_BAD and AU_OK and AU_BAD) then T:refuse("patterns", "a litmus lost its success_pattern or failure_pattern") end

local LIT = "litmus"
local names = {}
local function case(name, command, ok_pat, bad_pat)
    names[#names + 1] = name
    fs.write(S.rel .. "/lt/litmus-" .. name .. ".yaml", "test: litmus-" .. name .. "\nsize: instant\nseverity: low\nphase: pre-build\n"
        .. "critical_path:\n  - step: \"the only step\"\n    command: \"" .. command .. "\"\n    timeout_ms: 120000\n"
        .. "    success_pattern: \"" .. ok_pat .. "\"\n    failure_pattern: \"" .. bad_pat .. "\"\n")
end
local function stub(name, body)
    fs.write(S.rel .. "/bin/" .. name, "#!/bin/sh\n" .. body .. "\n")
    T:must{ "chmod", "+x", S.abs .. "/bin/" .. name }
    return S.abs .. "/bin/" .. name
end

local AP = "TILLANDSIAS_HEADLESS_BIN=%s " .. PLAN .. " script run " .. ROOT .. "/scripts/lua/test-approval-broker.lua"
case("lp-approval-absent", AP:format(stub("not-compiled", "echo 'refused:approval:not-compiled'; exit 2")), AP_OK, AP_BAD)
case("lp-approval-present", AP:format(stub("broken-broker", "echo 'nope'; exit 1")), AP_OK, AP_BAD)
local SKIP = "skip:audio-studio-separate:could-not-run:no-registered-weights"
case("lp-audio-absent", "printf 'ok: pipeline arm\\\\naudio-studio separate fixture: 6 passed, 0 failed\\\\n" .. SKIP .. "\\\\n'", AU_OK, AU_BAD)
case("lp-audio-present", "printf 'FAIL: pipeline arm\\\\nviolation:audio-studio-separate:failed=1\\\\n" .. SKIP .. "\\\\n'; exit 1", AU_OK, AU_BAD)

local bind = "version: '1.0'\ndescription: throwaway bindings for 2707-pvj3/2707-3mve\nspecs:\n"
    .. "- spec_id: lp-probe\n  status: active\n  litmus_tests:\n"
for _, nm in ipairs(names) do bind = bind .. "  - " .. LIT .. ":" .. nm .. "\n" end
fs.write(S.rel .. "/bindings.yaml", bind .. "  coverage_ratio: 100\n")
local SEAMS = { TILLANDSIAS_LITMUS_BINDINGS = S.abs .. "/bindings.yaml", TILLANDSIAS_LITMUS_TESTS_DIR = S.abs .. "/lt",
    TILLANDSIAS_LITMUS_RUNTIME_DIR = S.abs .. "/rt", PATH = env.get("PATH"), HOME = env.get("HOME") }
local function litmus(name)
    local r = T:run{ fixture.posix_shell(), ROOT .. "/scripts/run-litmus-test.sh", "--test", LIT .. ":" .. name, cwd = ROOT, env = SEAMS, timeout_ms = 300000 }
    return (r.stdout or "") .. (r.stderr or "")
end
local function has(s, w) return s:find(w, 1, true) ~= nil end
local function short(s) return (s:gsub("%s+", " ")):sub(-400) end

local o = litmus("lp-approval-absent")
T:arm("1 APPROVAL ABSENT a binary without --features tray is [SKIP] could-not-run:no-tray-build, never [FAIL]",
    has(o, "[SKIP]") and has(o, "could-not-run:no-tray-build") and not has(o, "[FAIL]"), short(o))
o = litmus("lp-approval-present")
T:arm("2 APPROVAL PRESENT a binary that runs but breaks the broker is [FAIL]", has(o, "[FAIL]") and not has(o, "[SKIP]"), short(o))
o = litmus("lp-audio-absent")
T:arm("3 AUDIO ABSENT passing pipeline arms and no weights is [SKIP], the skip decided before any pattern",
    has(o, "[SKIP]") and not has(o, "[FAIL]"), short(o))
o = litmus("lp-audio-present")
T:arm("4 AUDIO PRESENT a failing pipeline arm beside the skip line is [FAIL]", has(o, "[FAIL]") and not has(o, "[SKIP]"), short(o))

local src = fs.read("scripts/lua/test-audio-studio-separate.lua")
local v = src:find('verdict.emit("violation:audio-studio-separate:failed=', 1, true)
local s = src:find('verdict.emit("' .. SKIP .. '"', 1, true)
T:arm("5 AUDIO ORDER the failures' violation is emitted before the missing-weights skip",
    v ~= nil and s ~= nil and v < s, "violation@" .. tostring(v) .. " skip@" .. tostring(s))

T:finish()
