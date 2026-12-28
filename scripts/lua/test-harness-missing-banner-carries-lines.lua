#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2568-52k2, spec:default-image
--
-- test-harness-missing-banner-carries-lines.lua: harness_missing_fatal's banner
-- carries the 'harness' lifecycle lines it points at (2568-52k2).
--
-- MEASURED on yolanda 2026-12-04, v56.12.3.1 Windows smoke §4: the forge exited
-- with "see the 'harness' lifecycle lines above for the real npm error", and
-- there were none anywhere. trace_lifecycle writes them to a file inside the
-- forge container and to stderr only under TILLANDSIAS_DEBUG, and the container
-- is removed when the banner exits, so the evidence went with it.
--
-- The arms EXECUTE the real trace_lifecycle and harness_missing_fatal, cut out of
-- images/default/lib-common.sh by name, with a scratch TILLANDSIAS_LIFECYCLE_LOG
-- and TILLANDSIAS_DEBUG unset:
--   0 PREMISE  both functions were found and cut
--   1 CARRIES  a recorded failed install: the banner's stderr holds that line's
--              npm error tail, and the run exits 1 (pre-fix: FAILS, no line)
--   2 ONLY     a non-harness lifecycle line is not repeated in the banner
--   3 NONE     nothing recorded: the banner still prints, names that nothing was
--              recorded, and exits 1
--   4 QUIET    trace_lifecycle itself stays off stderr without TILLANDSIAS_DEBUG
--
-- PRE-FIX RESULT: arm 1 FAILS on the trunk lib-common.sh.
-- Verdict: ok:harness-missing-banner-fixture:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("harness-missing-banner-fixture")
local ROOT = fixture.repo_root()
local LIB = fs.read(ROOT .. "/images/default/lib-common.sh") or ""
local BASH = fixture.posix_shell("/bin/bash")

local function cut(name)
    local buf, inside = {}, false
    for _, l in ipairs(text.lines(LIB)) do
        if not inside and l:find("^" .. name .. "%(%)%s*{") then inside = true end
        if inside then
            buf[#buf + 1] = l
            if l == "}" then break end
        end
    end
    return inside and (table.concat(buf, "\n") .. "\n") or nil
end
local TL, HM = cut("trace_lifecycle"), cut("harness_missing_fatal")
T:arm("0 PREMISE trace_lifecycle and harness_missing_fatal were cut from lib-common.sh",
    TL ~= nil and HM ~= nil, "trace_lifecycle=" .. tostring(TL ~= nil) .. " harness_missing_fatal=" .. tostring(HM ~= nil))
if not (TL and HM) then T:finish() end

local DIR = T:scratch("banner")
fs.write(DIR.rel .. "/fn.sh", TL .. HM)

-- body: shell lines run after the functions are sourced, then harness_missing_fatal opencode.
local function banner(tag, body)
    local log = DIR.rel .. "/" .. tag .. ".log"
    local script = table.concat({
        "unset TILLANDSIAS_DEBUG",
        "export TILLANDSIAS_LIFECYCLE_LOG=" .. DIR.abs .. "/" .. tag .. ".log",
        ". " .. DIR.abs .. "/fn.sh",
        body,
        "harness_missing_fatal opencode",
    }, "\n") .. "\n"
    fs.write(DIR.rel .. "/" .. tag .. ".sh", script)
    local r = T:run{ BASH, DIR.abs .. "/" .. tag .. ".sh", timeout_ms = 30000 }
    return (r.status == "exited" and r.code or -1), (r.stderr or ""), log
end

local NPM_TAIL = "npm error code ECONNRESET npm error network aborted"
local c1, e1 = banner("one",
    'trace_lifecycle "harness" "opencode install FAILED (non-fatal): ' .. NPM_TAIL .. '"')
T:arm("1 CARRIES the banner prints the recorded install failure, rc 1",
    c1 == 1 and text.contains(e1, NPM_TAIL) and text.contains(e1, "agent harness is not installed"),
    "rc=" .. c1 .. " " .. e1:sub(1, 400))

local c2, e2 = banner("two",
    'trace_lifecycle "harness" "opencode download FAILED: curl 22"\ntrace_lifecycle "vault" "unrelated-vault-line"')
T:arm("2 ONLY a non-harness lifecycle line is not repeated",
    c2 == 1 and text.contains(e2, "curl 22") and not text.contains(e2, "unrelated-vault-line"),
    "rc=" .. c2 .. " " .. e2:sub(1, 400))

local c3, e3 = banner("three", ":")
T:arm("3 NONE nothing recorded: the banner says so and exits 1",
    c3 == 1 and text.contains(e3, "no 'harness' lifecycle line was recorded"),
    "rc=" .. c3 .. " " .. e3:sub(1, 400))

local c4, e4, l4 = banner("four", 'trace_lifecycle "harness" "probe-line-four"\necho MARK >&2')
-- Everything before MARK came from trace_lifecycle itself: it must be silent.
local before = e4:match("^(.-)MARK") or e4
T:arm("4 QUIET trace_lifecycle writes the file, not stderr, without TILLANDSIAS_DEBUG",
    not text.contains(before, "probe-line-four")
        and text.contains((fs.exists(l4) and fs.read(l4)) or "", "probe-line-four"),
    "stderr-before-mark=" .. before:sub(1, 200))

T:finish()
