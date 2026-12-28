#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2781-9dke
--
-- test-smoke-windows-captures.lua — the smoke runbook's PowerShell reads what it downloads and runs.
-- doris 2026-12-11, v56.12.10.1, pwsh 7 and Windows PowerShell 5.1:
--   * Invoke-WebRequest's .Content is a Byte[] for a release asset, so using it as text made the
--     checksum check refuse a good installer.
--   * `$j = & $tray ...` does not wait for the tray (a GUI program): no output, no exit code. The
--     block then said "not Ready" on a Ready host. A piped call waits.
--   * (1178-eg49, 1043-c73v) Under Windows PowerShell 5.1 with ErrorActionPreference Stop, one harmless
--     stderr line from the tray aborted the block. The tray is called through two helpers that relax it.
--   * An em-dash inside a string ends it in 5.1: a file without a BOM is read as ANSI.
--
-- Usage: tillandsias-plan script run scripts/lua/test-smoke-windows-captures.lua
-- Verdict: ok:smoke-windows-captures:<n> arms | violation:smoke-windows-captures:<n>-failed

local NAME = "smoke-windows-captures"
local SKILL = "skills/smoke-curl-install-and-test-e2e/SKILL.md"

-- Every offending line inside a ```powershell block, and how many blocks there were.
local function offenders(md)
    local inside, blocks, bytes, unwaited = false, 0, {}, {}
    for _, l in ipairs(text.lines(md)) do
        l = l:gsub("\r$", "")
        if l == "```powershell" then inside = true; blocks = blocks + 1
        elseif l == "```" then inside = false
        elseif inside and not l:find("^%s*#") then
            if l:find("Invoke-WebRequest", 1, true) and l:find(".Content", 1, true)
                and not l:find("GetString(", 1, true) then bytes[#bytes + 1] = l end
            if l:find("=%s*&%s*%$tray%s") and not l:find("|", 1, true) then unwaited[#unwaited + 1] = l end
        end
    end
    return blocks, bytes, unwaited
end

local passed, failed = 0, 0
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else failed = failed + 1; out.line("FAIL: " .. name .. " — got: " .. tostring(got)) end
end

local blocks, bytes, unwaited = offenders(fs.read(SKILL) or "")
arm("0 PREMISE the runbook has PowerShell blocks to read", blocks > 0, blocks)
arm("1 BYTES no download is used as text without decoding it", #bytes == 0, table.concat(bytes, " // "))
arm("2 WAIT every captured tray call is piped, so PowerShell waits for it", #unwaited == 0, table.concat(unwaited, " // "))
-- Negative controls: the two lines as they were, and the two as they should be.
local _, b, u = offenders("```powershell\n$S = (Invoke-WebRequest \"$u\").Content\n$j = & $tray --status-once 2>$null\n```\n")
arm("3 CONTROL the original lines are found", #b == 1 and #u == 1, #b .. "/" .. #u)
_, b, u = offenders("```powershell\n$S = [Text.Encoding]::UTF8.GetString((Invoke-WebRequest \"$u\").Content)\n$j = & $tray --status-once 2>$null | Out-String\n```\n")
arm("4 CONTROL the corrected lines are not", #b == 0 and #u == 0, #b .. "/" .. #u)

-- 1178-eg49: the tray calls outside the helpers, the em-dashes in code, and the helpers themselves.
local function windows_blocks(md)
    local inside, stop, bare, dashes, helpers, stops = false, false, {}, {}, {}, 0
    for _, l in ipairs(text.lines(md)) do
        l = l:gsub("\r$", "")
        if l:find("^%s*```powershell$") then inside, stop = true, false
        elseif l:find("^%s*```$") then inside = false
        elseif inside and not l:find("^%s*#") then
            if l:find("^$ErrorActionPreference = 'Stop'") then stop = true; stops = stops + 1 end
            if l:find("\226\128\148", 1, true) then dashes[#dashes + 1] = l end
            if l:find("^function Invoke%-Tray") or l:find("^function Read%-Tray") then helpers[#helpers + 1] = l
            elseif stop and l:find("& $tray", 1, true) then bare[#bare + 1] = l end
        end
    end
    return bare, dashes, helpers, stops
end
local bare, dashes, helpers, stops = windows_blocks(fs.read(SKILL) or "")
arm("5 STDERR no block that stops on errors calls the tray directly", stops > 0 and #bare == 0, stops .. " " .. table.concat(bare, " // "))
arm("6 DASH no em-dash in PowerShell code", #dashes == 0, table.concat(dashes, " // "))
local same = #helpers == 2 * stops
for i, l in ipairs(helpers) do same = same and l == helpers[(i - 1) % 2 + 1] end
arm("7 each such block defines the same two helpers", same and stops > 0, #helpers .. " in " .. stops)

local F = require("common.fixture")
if F.posix_shell() == "bash" then out.line("note: 8 runs under Windows PowerShell, on Windows only")
else
    local K = F.new(NAME)
    local w = K:scratch()
    fs.write(w.rel .. "/stub.cmd", "@echo off\r\necho {\"a\":1}\r\necho benign 1>&2\r\nexit /b %1\r\n")
    fs.write(w.rel .. "/live.ps1", "param($tray)\n$ErrorActionPreference = 'Stop'\n" .. (helpers[1] or "") .. "\n" .. (helpers[2] or "") .. "\n" .. [==[
try { & $tray 0 *>&1 | Out-Null; 'control=completed' } catch { 'control=aborted' }
try { $o = Invoke-Tray 7 | Out-String; "all=$LASTEXITCODE benign=$($o -match 'benign')" } catch { "all=aborted $_" }
try { $o = Read-Tray 7 | Out-String; "json=$LASTEXITCODE a=$(($o | ConvertFrom-Json).a)" } catch { "json=aborted $_" }
"pref=$ErrorActionPreference"
]==])
    local r = proc.run({ argv = { "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", w.abs .. "/live.ps1", w.abs .. "/stub.cmd" }, timeout_ms = 60000 })
    local o = (r.stdout or ""):gsub("\r", "")
    arm("8 LIVE 5.1: the old form aborts, the helpers finish and keep the exit code and the preference",
        o:find("control=aborted\nall=7 benign=True\njson=7 a=1\npref=Stop", 1, true) ~= nil, o .. (r.stderr or ""))
    K:cleanup()
end

if failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
