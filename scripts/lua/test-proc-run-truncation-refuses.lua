#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2800-b8st, order:1443-esm5, spec:meta-orchestration
--
-- test-proc-run-truncation-refuses.lua — a CLIPPED capture is an error unless the
-- caller asked for one (2800-b8st).
--
-- proc.run keeps at most capture_bytes (default 8 MiB) per fd. Before this order
-- a clipped run came back status "exited", code 0, and only `truncated` said
-- otherwise; a port reading a 9.6 MB git diff judged 8 MiB of it and printed a
-- well-formed, smaller count (908 against the .sh's 979, 2800-fxsm). Arms:
--   1 output EXACTLY at the default cap is whole: no raise, truncated=false
--   2 ONE byte over the default cap raises refused:proc-run:truncated
--   3 the same with a small explicit capture_bytes raises too (the cap, not 8 MiB, decides)
--   4 allow_truncated = true returns the clipped table, still truncated=true, ok=false
--   5 common.proc.run TYPES it instead of raising: outcome "could-not-run"
--   6 a non-boolean allow_truncated is a programmer error and raises
--   7 an OLDER binary, whose proc.run does not know the field, still runs common.proc.run:
--     one refused call, one retry without the field, truncation still typed
--   8 ... and any other error is raised once, never retried
--
-- Verdict: ok:proc-run-truncation-refuses:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local cproc = require "common.proc"
local T = fixture.new("proc-run-truncation-refuses")
local CAP = 8 * 1024 * 1024
local function bytes(n) return { "head", "-c", tostring(n), "/dev/zero" } end

local r1 = proc.run{ argv = bytes(CAP), timeout_ms = 60000 }
T:arm("1 output exactly at the default cap is whole", r1.status == "exited" and r1.code == 0 and not r1.truncated and #(r1.stdout or "") == CAP,
    ("status=%s code=%s truncated=%s len=%d"):format(tostring(r1.status), tostring(r1.code), tostring(r1.truncated), #(r1.stdout or "")))

local ok2, e2 = pcall(proc.run, { argv = bytes(CAP + 1), timeout_ms = 60000 })
T:arm("2 one byte over the default cap raises refused:proc-run:truncated", not ok2 and tostring(e2):find("refused:proc-run:truncated:head", 1, true) ~= nil,
    "ok=" .. tostring(ok2) .. " err=" .. tostring(e2):sub(1, 300))

local ok3, e3 = pcall(proc.run, { argv = bytes(5), capture_bytes = 4, timeout_ms = 30000 })
T:arm("3 a small explicit capture_bytes raises on its own cap", not ok3 and tostring(e3):find("refused:proc-run:truncated", 1, true) ~= nil,
    "ok=" .. tostring(ok3) .. " err=" .. tostring(e3):sub(1, 300))

local r4 = proc.run{ argv = bytes(5), capture_bytes = 4, allow_truncated = true, timeout_ms = 30000 }
T:arm("4 allow_truncated returns the clipped table, marked", r4.truncated == true and r4.ok == false and #(r4.stdout or "") == 4,
    ("truncated=%s ok=%s len=%d"):format(tostring(r4.truncated), tostring(r4.ok), #(r4.stdout or "")))

local ok5, r5 = pcall(cproc.run, { argv = bytes(5), capture_bytes = 4, timeout_ms = 30000 })
T:arm("5 common.proc.run types truncation as could-not-run instead of raising", ok5 and r5.outcome == "could-not-run",
    "ok=" .. tostring(ok5) .. " outcome=" .. tostring(ok5 and r5.outcome or r5))

local ok6, e6 = pcall(proc.run, { argv = bytes(1), allow_truncated = "yes", timeout_ms = 30000 })
T:arm("6 a non-boolean allow_truncated raises", not ok6 and tostring(e6):find("allow_truncated must be a boolean", 1, true) ~= nil,
    "ok=" .. tostring(ok6) .. " err=" .. tostring(e6):sub(1, 200))

-- 7/8 stand in for the binary by swapping the global proc common.proc calls through.
local real, calls = proc, {}
local function with_run(f, spec)
    calls = {}
    _G.proc = { run = function(s) calls[#calls + 1] = s; return f(s) end }
    local ok, r = pcall(cproc.run, spec)
    _G.proc = real
    return ok, r
end
local ok7, r7 = with_run(function(s)
    if s.allow_truncated ~= nil then error("proc.run: unknown field 'allow_truncated' (fields: argv, cwd)") end
    return { status = "exited", code = 0, truncated = true, stdout = "clip" }
end, { argv = { "x" } })
T:arm("7 an older binary without the field still answers, typed", ok7 and r7.outcome == "could-not-run" and #calls == 2
    and calls[2].allow_truncated == nil, "ok=" .. tostring(ok7) .. " calls=" .. #calls .. " r=" .. tostring(ok7 and r7.outcome or r7))
local ok8, e8 = with_run(function() error("proc.run: unknown field 'argvv'") end, { argv = { "x" } })
T:arm("8 another error raises once and is not retried", not ok8 and #calls == 1 and tostring(e8):find("argvv", 1, true) ~= nil,
    "ok=" .. tostring(ok8) .. " calls=" .. #calls .. " err=" .. tostring(e8))
T:finish()
