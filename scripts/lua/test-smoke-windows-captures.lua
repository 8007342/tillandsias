#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2781-9dke
--
-- test-smoke-windows-captures.lua — the smoke runbook's PowerShell reads what it downloads and runs.
-- doris 2026-12-11, v56.12.10.1, pwsh 7 and Windows PowerShell 5.1:
--   * Invoke-WebRequest's .Content is a Byte[] for a release asset, so using it as text made the
--     checksum check refuse a good installer.
--   * `$j = & $tray ...` does not wait for the tray (a GUI program): no output, no exit code. The
--     block then said "not Ready" on a Ready host. A piped call waits.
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

if failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
