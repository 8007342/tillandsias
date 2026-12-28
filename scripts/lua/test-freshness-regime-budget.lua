#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1038-d7vw, order:1083-gzqj, order:2373-f26m, order:2634-a4sn
--
-- test-freshness-regime-budget.lua — the freshness budget is selected by FILESYSTEM REGIME,
-- and the selection can fail. One global 15000 ms could not serve both: the same script and
-- tree took 725 ms on ext4 and 13,841 ms through MSYS over drvfs. It pins that the budgets
-- stay ORDERED and BRACKETED by those measurements, not their literals: raising the remote
-- one past the pre-fix cost would pass a full regression. Ported from the .sh (2373-f26m);
-- the subject became scripts/lua/freshness-regime-budget.lua in 2634-a4sn.
--
-- Verdict: ok:test-freshness-regime-budget:<n> | violation:freshness-regime-budget:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("freshness-regime-budget")
local BUDGET = "scripts/lua/freshness-regime-budget.lua"
if not fs.exists(BUDGET) then T:refuse("no-subject", BUDGET .. " is missing") end
local PB = fixture.plan_binary()
if PB == "" then verdict.emit("could-not-run:freshness-regime-budget:no-plan-binary", 3) end
local r = T:run{ PB, "script", "run", BUDGET, cwd = fixture.repo_root(), env_unset = { "TILLANDSIAS_*" } }
local o = text.trim(r.stdout or "")
local ms, regime, fstype, source = o:match("^ok:freshness%-budget: ms=(%d+) regime=(%a+) fs=([a-z0-9-]+) source=([a-z-]+)$")
local SOURCES = { findmnt = true, ["path-inference"] = true, default = true }
T:arm("the output matches the grammar the litmus step parses", ms and (regime == "native" or regime == "remote") and SOURCES[source] and r.code == 0, o .. " rc=" .. tostring(r.code))

local src = fs.read(BUDGET)
local native, remote = tonumber(src:match("\nlocal BUDGET_NATIVE_MS = (%d+)")), tonumber(src:match("\nlocal BUDGET_REMOTE_MS = (%d+)"))
if not (native and remote) then T:refuse("no-subject", "the BUDGET_*_MS constants moved") end
-- Measured on esme: MSYS over drvfs after the fix, the same before it, and native ext4.
local REMOTE_WORST, PREFIX_REMOTE, NATIVE_WORST = 13841, 25186, 725
T:arm("the remote budget clears its measured worst", remote > REMOTE_WORST, remote)
T:arm("the remote budget still catches the pre-fix quadratic", remote < PREFIX_REMOTE, remote)
T:arm("the native budget clears its measured worst", native > NATIVE_WORST, native)
T:arm("the native budget is tighter than the remote", native < remote, native .. " / " .. remote)

-- What each filesystem MAPS to, read from the NATIVE set (anything not in it takes the
-- remote budget): grepping for a name asks whether it is MENTIONED, not what it maps to,
-- and once let a collapsed classifier through.
local set = src:match("\nlocal NATIVE = (%b{})")
if not set then T:refuse("no-subject", "the NATIVE set moved") end
local native_fs = {}
for k in set:gmatch("([%w_]+)%s*=%s*true") do native_fs[k] = true end
local function maps(f) return native_fs[f] and "NATIVE" or "REMOTE" end
local bad = {}
for _, f in ipairs{ "ext4", "btrfs", "apfs" } do if maps(f) ~= "NATIVE" then bad[#bad + 1] = f .. "=" .. maps(f) end end
for _, f in ipairs{ "9p", "drvfs", "cifs", "unknown", "msys-inferred" } do if maps(f) ~= "REMOTE" then bad[#bad + 1] = f .. "=" .. maps(f) end end
T:arm("native filesystems map to the native budget; crossing and unreadable ones to the remote", #bad == 0, table.concat(bad, " "))
if ms then
    local want = maps(fstype)
    T:arm("the live selection on this host (" .. fstype .. ") is what the classifier maps", (want == "NATIVE" and regime == "native" and tonumber(ms) == native)
        or (want == "REMOTE" and regime == "remote" and tonumber(ms) == remote), o)
end

-- The step's own ceiling must sit above the largest budget, or the runner kills the step
-- before it can report. "Cannot read the ceiling" is not "the ceiling is too low".
local LIT = "openspec/litmus-tests/litmus-freshness-inventory-shape.yaml"
local inblk, ceiling, called = false, nil, false
for l in (fs.read(LIT) .. "\n"):gmatch("([^\n]*)\n") do
    if not l:find("^%s*#") then
        if l:find("^%s*%-%s*step:") then inblk = false end
        if l:find("lua/freshness-regime-budget.lua", 1, true) then inblk = true; called = true end
        ceiling = ceiling or (inblk and tonumber(l:match("timeout_ms:%s*(%d+)")))
    end
end
T:arm("the litmus step invokes the budget selector", called, LIT)
T:arm("the step's timeout_ms is readable", ceiling, "none found in the selector's step of " .. LIT)
T:arm("the step's ceiling is above the largest budget", ceiling and ceiling > remote, tostring(ceiling) .. " / " .. remote)
T:finish({ ok = function(n) return "ok:test-freshness-regime-budget:" .. n end })
