#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, order:1323-5taw, order:1565-qtuk, order:2367-d5gx
--
-- test-installer-probes-by-attempt-not-by-help.lua — install-windows.ps1 decides whether the tray
-- supports --reset-state by ATTEMPTING it, never by reading --help: v56.9.20.1's headless advertised
-- the flag and refused it with exit 2. Judged on the source with comments stripped, because both files
-- quote the forbidden idiom. That the real block REJECTS such a liar is executed in
-- test-installer-provisions-once.lua, arm 4. Ported from the .sh of the same name.
--
-- Usage: tillandsias-plan script run scripts/lua/test-installer-probes-by-attempt-not-by-help.lua
-- Verdict: ok:installer-probes-by-attempt-not-by-help:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("installer-probes-by-attempt-not-by-help")
local SRC = "scripts/install-windows.ps1"
if not fs.exists(SRC) then T:refuse("no-installer", SRC) end

local code = {}
for l in (fs.read(SRC):gsub("\r\n", "\n") .. "\n"):gmatch("(.-)\n") do code[#code + 1] = (l:gsub("#.*$", "")) end
-- One judge, so the MUTATION arms are judged the way the arms are.
local function judge(lines)
    local j = { help = 0, match = 0, attempts = 0, guarded = 0, exit = 0, rule = 0 }
    local function count(k, hit) if hit then j[k] = j[k] + 1 end end
    for _, l in ipairs(lines) do
        count("help", l:find("%$%a*Help[^=]*=.*%-%-help"))
        count("match", l:find("match.*%-%-reset%-state"))
        count("attempts", l:find("cmd%.exe /c .*%-%-reset%-state"))
        count("guarded", l:find("TILLANDSIAS_DESTRUCTIVE_RESET_OK=0.*%-%-reset%-state"))
        count("exit", l:find("^%s*%$ResetExit *= *%$LASTEXITCODE"))
        count("rule", l:find("%$HasResetState *= *%(%$ResetExit %-ne 2%)"))
    end
    return j
end
local j = judge(code)
T:arm("1 no --help capture feeds the decision", j.help == 0, j.help)
T:arm("1 the decision is not a pattern match on the flag's name", j.match == 0, j.match)
-- Cardinality, not presence: the lines that mention an attempt outlive the attempt.
T:arm("2 exactly one --reset-state attempt", j.attempts == 1, j.attempts)
T:arm("2 and no separate guarded one, which would provision twice", j.guarded == 0, j.guarded)
T:arm("3 the decision is the attempt's exit code, and only 2 means unsupported", j.exit == 1 and j.rule == 1, j.exit .. "/" .. j.rule)

local function with(extra)
    local t = {}
    for i, l in ipairs(code) do t[i] = l end
    for _, l in ipairs(extra) do t[#t + 1] = l end
    return judge(t)
end
j = with{ '$ResetHelp = & cmd.exe /c "`"$InstalledExe`" --help 2>&1"', [[$HasResetState = ($ResetHelp -join "`n") -match '--reset-state']] }
T:arm("4 MUTATION the pre-fix --help probe fails arm 1 twice", j.help == 1 and j.match == 1, j.help .. "/" .. j.match)
j = with{ [[& cmd.exe /c "set TILLANDSIAS_DESTRUCTIVE_RESET_OK=0&& `"$InstalledExe`" --reset-state"]] }
T:arm("4 MUTATION the guarded second probe fails arm 2 twice", j.attempts == 2 and j.guarded == 1, j.attempts .. "/" .. j.guarded)

-- 2982-kvdj: under Windows PowerShell 5.1 with ErrorActionPreference Stop, a program called directly
-- with its stderr redirected is aborted by any stderr line. Through cmd.exe it is not.
local function direct(lines)
    local t = {}
    for _, l in ipairs(lines) do
        local program = l:match("&%s+([%w%.%-]+)%s[^\"]*2>")
        if program and program ~= "cmd" and program ~= "cmd.exe" then t[#t + 1] = text.trim(l) end
    end
    return t
end
local d = direct(code)
T:arm("5 no program is called directly with its stderr redirected", #d == 0, #d .. ": " .. table.concat(d, " // "))
T:arm("5 CONTROL the judge sees such a call", #direct({ "  $x = (& tool --a 2>$null) | y", "& tool.exe --b 2>&1 | z", '& cmd.exe /c "tool --c 2>nul"' }) == 2, "control")

if fixture.posix_shell() == "bash" then out.line("note: 6 runs under Windows PowerShell, on Windows only")
else
    -- Only the call form comes from the installer; the program is always the stub.
    local w, forms, body = T:scratch(), {}, {}
    for _, l in ipairs(code) do
        local redirect = l:match('& cmd%.exe /c "[%w%.]+ %-%-[^"]- (2>[&%w]+)"')
        if redirect then forms[redirect] = true end
    end
    fs.write(w.rel .. "/stub.cmd", "@echo off\r\necho line\r\necho benign 1>&2\r\nexit /b 7\r\n")
    body[1] = "param($stub)\n$ErrorActionPreference = 'Stop'\ntry { & $stub 2>$null | Out-Null; 'direct=completed' } catch { 'direct=aborted' }"
    local want = { "direct=aborted" }
    for _, redirect in ipairs({ "2>nul", "2>&1" }) do
        T:arm("6 PREMISE the installer uses the form " .. redirect, forms[redirect] == true, "absent")
        body[#body + 1] = "try { $o = & cmd.exe /c \"`\"$stub`\" " .. redirect .. "\" | Out-String; \"" .. redirect:gsub("%W", "") .. "=$LASTEXITCODE benign=$($o -match 'benign')\" } catch { 'aborted' }"
        want[#want + 1] = redirect:gsub("%W", "") .. "=7 benign=" .. (redirect == "2>&1" and "True" or "False")
    end
    fs.write(w.rel .. "/forms.ps1", table.concat(body, "\n") .. "\n")
    local r = proc.run({ argv = { "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", w.abs .. "/forms.ps1", w.abs .. "/stub.cmd" }, timeout_ms = 60000 })
    T:arm("6 LIVE 5.1: the direct form aborts; the installer's forms finish and keep the exit code",
        text.trim(((r.stdout or ""):gsub("\r", ""))) == table.concat(want, "\n"), (r.stdout or "") .. (r.stderr or ""))
end

T:finish()
