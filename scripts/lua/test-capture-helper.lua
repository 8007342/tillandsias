#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:899-6pwv, order:2593-6hga
--
-- test-capture-helper.lua — fixture for scripts/capture.sh. Port of
-- scripts/test-capture-helper.sh (shell-to-lua debt); same ten checks.
--
-- Arms 1 and 2 REPRODUCE the two incidents the helper exists to prevent, with
-- the original idioms, and assert they still fail: a fixture that only tests the
-- fix cannot tell you the problem was real.
--   1 `tee X | head -N` truncates the evidence file. The producer emits 40
--     lines, SLEEPS 1s, then the rest, so `head` has exited and the writer is
--     still alive (calmecacpilli 2026-08-26: without the gap the arm raced the
--     scheduler, 3/8 red under load). If it does NOT truncate, that is a
--     SIGPIPE/buffering property, not a platform-coreutils one.
--   2 `cmd | tail` loses the status ONLY without pipefail (the default for an
--     interactive shell and `bash -c`); with pipefail it propagates 7.
--   3 capture.sh stores the whole output, RESULT line included
--   4 the status survives an excerpt (--tail 5 exits 7); .exit sidecar says 7
--   5 --verify rejects a truncated file and accepts a complete one
--   6 NC: a file that kept its terminator but lost its body is rejected
--   7 NC: a failing command still exits 3 and its complete log verifies
--     (completeness is not success); stderr reaches the log
--
-- Seam: TILLANDSIAS_CAPTURE_SH names the helper under test.
-- GRAMMAR ok:capture-helper:<n> arms | violation:capture-helper:<n>-failed
-- @env PATH HOME TILLANDSIAS_CAPTURE_SH

local fixture = require "common.fixture"
local T = fixture.new("capture-helper")
local ROOT, SH = fixture.repo_root(), fixture.posix_shell()
local CAP = env.get("TILLANDSIAS_CAPTURE_SH")
if CAP == nil or CAP == "" then CAP = ROOT .. "/scripts/capture.sh" end
local d = T:scratch()
local W = d.abs

-- One shell script per step; W and CAP arrive as $1 and $2.
local function sh(body)
    local r = T:run{ SH, "-s", "--", W, CAP, stdin = 'W="$1"; CAP="$2"\n' .. body .. "\n", timeout_ms = 60000 }
    return r.code, text.trim(r.stdout or "")
end
local function exists(rel) return (pcall(fs.read, d.rel .. "/" .. rel)) end
local function read(rel) local ok, s = pcall(fs.read, d.rel .. "/" .. rel); return ok and s or "" end

if sh('[ -x "$CAP" ]') ~= 0 then T:refuse("capture-not-executable", CAP) end

-- arm 1
sh([[
{ for i in $(seq 1 40); do echo "line $i"; done; sleep 1
  for i in $(seq 41 200); do echo "line $i"; done; echo "RESULT: PASS"; } 2>&1 | tee "$W/piped.log" 2>/dev/null | head -30 >/dev/null]])
T:arm("1 REPRODUCED tee|head truncates the evidence file", exists("piped.log") and not read("piped.log"):find("RESULT: PASS", 1, true),
    "tee|head did NOT truncate with the producer outliving the consumer by 1s — a SIGPIPE/buffering property, NOT platform coreutils; capture.sh's premise needs rechecking (899-6pwv)")

-- arm 2
local NOISY = 'noisy() { for i in $(seq 1 200); do echo "line $i"; done; echo "RESULT: PASS"; return 7; }\n'
local _, rcs = sh(NOISY .. [[
( set +o pipefail; noisy 2>&1 | tail -40 >/dev/null; exit $? ); a=$?
( set -o pipefail; noisy 2>&1 | tail -40 >/dev/null; exit $? ); b=$?
echo "$a $b"]])
T:arm("2 REPRODUCED cmd|tail returns 0 without pipefail and 7 with it", rcs == "0 7",
    "without pipefail / with pipefail = " .. rcs .. " (want 0 7)")

-- arm 3
local rc = sh([["$CAP" --quiet "$W/ok.log" -- bash -c 'for i in $(seq 1 200); do echo "line $i"; done; echo "RESULT: PASS"']])
T:arm("3 capture.sh stores the whole output including the RESULT line", rc == 0 and read("ok.log"):find("RESULT: PASS", 1, true) ~= nil, "rc=" .. tostring(rc))

-- arm 4
rc = sh([["$CAP" --tail 5 "$W/rc.log" -- bash -c 'echo hi; exit 7' >/dev/null 2>&1]])
T:arm("4a capture.sh exits 7 while still showing an excerpt", rc == 7, "rc=" .. tostring(rc))
T:arm("4b the exit code is recorded beside the log", text.trim(read("rc.log.exit")) == "7", "sidecar='" .. text.trim(read("rc.log.exit")) .. "'")

-- arm 5
T:arm("5a --verify rejects a truncated file", sh('head -c 40 "$W/ok.log" > "$W/cut.log"; "$CAP" --verify "$W/cut.log" >/dev/null 2>&1') ~= 0, "accepted")
T:arm("5b --verify accepts a complete file", sh('"$CAP" --verify "$W/ok.log" >/dev/null 2>&1') == 0, "rejected")

-- arm 6
T:arm("6 NC a valid terminator over a missing body is rejected",
    sh('{ head -n 3 "$W/ok.log"; tail -n 1 "$W/ok.log"; } > "$W/hollow.log"; "$CAP" --verify "$W/hollow.log" >/dev/null 2>&1') ~= 0,
    "--verify accepted a file that kept its terminator but lost its body")

-- arm 7
rc = sh([["$CAP" --quiet "$W/failing.log" -- bash -c 'echo nope >&2; exit 3']])
local vrc = sh('"$CAP" --verify "$W/failing.log" >/dev/null 2>&1')
T:arm("7a NC a failing command exits 3 and its complete log verifies", rc == 3 and vrc == 0, "rc=" .. tostring(rc) .. " verify=" .. tostring(vrc))
T:arm("7b stderr is captured into the log", read("failing.log"):find("nope", 1, true) ~= nil, "stderr did not reach the log")
T:finish()
