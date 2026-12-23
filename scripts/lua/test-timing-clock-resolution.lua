#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:methodology-accountability, order:1279-a7b6, order:2592-trbu
--
-- test-timing-clock-resolution.lua — order 1279-a7b6. Port of
-- scripts/test-timing-clock-resolution.sh (shell-to-lua debt); same four arms.
--
-- WHAT IT PROTECTS. `timing_now_ms` used to source its clock only from
-- `date +%s%3N`, which is GNU-only. BSD date emits the literal `%3N`, the
-- non-digit guard fired, and the fallback stapled three zeros onto whole
-- seconds: every sub-second step recorded `duration_ms: 0` — the same value
-- timing_emit uses for "the path-skew stub ran, no measurement" (693-tf79).
--
--   1 a sub-second step records > 0
--   2 NEGATIVE CONTROL: a multi-second step keeps its real value (1500..9999)
--   3 the `_t0 = 0` skip survives (deleting it is the obvious wrong fix)
--   4 timing_clock_resolution answers `ms` or `s`, never empty (a
--     subshell-scoped global cannot survive $( ))
--
-- One shell drives all three records so they share a clock, as the contrast
-- run that motivated this did.
--
-- GRAMMAR ok:timing-clock-resolution:<n> arms | violation:timing-clock-resolution:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("timing-clock-resolution")
local d = T:scratch()
local LOG = d.rel .. "/timing.jsonl"

local r = T:run{ fixture.posix_shell(), "-s", timeout_ms = 60000,
    env = { TILLANDSIAS_TIMING_LOG = d.abs .. "/timing.jsonl" },
    stdin = table.concat({
        ". scripts/timing-log.sh || exit 97",
        't0="$(timing_now_ms)"; sleep 0.25; timing_emit fx-sub fx "$t0" 0',
        't1="$(timing_now_ms)"; sleep 2; timing_emit fx-multi fx "$t1" 0',
        "timing_emit fx-stub fx 0 0",
        'printf "%s\\n" "$(timing_clock_resolution)"',
    }, "\n") .. "\n" }
if r.code ~= 0 then T:refuse("shell-failed", tostring(r.code) .. " " .. tostring(r.stderr)) end

local ok, log = pcall(fs.read, LOG)
log = ok and log or ""
if log == "" then T:refuse("no-records-emitted", "the shell wrote no timing records") end

local function dur(step)
    for l in log:gmatch("[^\n]+") do
        if l:find('"step":"' .. step .. '"', 1, true) then return tonumber(l:match('"duration_ms":(%d+)')) end
    end
end

local sub = dur("fx-sub")
T:arm("1 a sub-second step does not record 0", sub ~= nil and sub > 0,
    "recorded " .. tostring(sub) .. " — 0 is indistinguishable from 'no instrument'")
local multi = dur("fx-multi")
T:arm("2 NC a multi-second step keeps its real value", multi ~= nil and multi >= 1500 and multi < 10000,
    "recorded " .. tostring(multi) .. " — the clock itself regressed")
T:arm("3 a _t0=0 record is still skipped (693-tf79)", not log:find('"step":"fx-stub"', 1, true),
    "a _t0=0 record was emitted — the 693-tf79 skip was removed")
local res = text.trim(r.stdout or "")
T:arm("4 timing_clock_resolution reports ms or s", res == "ms" or res == "s",
    "returned '" .. res .. "' — a subshell-scoped global cannot survive $( )")
T:finish()
