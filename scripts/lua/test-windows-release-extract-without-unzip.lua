#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, order:2828-wdvt
-- The release workflow's "Stage version-stable portable aliases" step extracts
-- tillandsias-tray.exe with scripts/extract-zip-entry.ps1 (pwsh + .NET
-- ZipFile), never unzip: the windows runner image dropped unzip and
-- v56.12.12.1 shipped no Windows assets. Replaces the litmus's piped awk|grep
-- step (shell ratchet: no new piped command).
--
-- USAGE   tillandsias-plan script run scripts/lua/test-windows-release-extract-without-unzip.lua
-- GRAMMAR ok:windows-release-extract-without-unzip:<n> arms | violation:windows-release-extract-without-unzip:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("windows-release-extract-without-unzip")

local WF = ".github/workflows/release.yml"
local src = fs.read(WF) or T:refuse("no-workflow:" .. WF)

-- The step body: from its name to the next step's name, comment lines dropped.
local function step_body(text_in)
    local lines, inside = {}, false
    for line in (text_in .. "\n"):gmatch("([^\n]*)\n") do
        if line:find("Stage version-stable portable aliases", 1, true) then inside = true
        elseif inside and line:find("Install Cosign", 1, true) then break end
        if inside and not line:match("^%s*#") then lines[#lines + 1] = line end
    end
    return table.concat(lines, "\n")
end

-- unzip as a command word: preceded by start/space/;/&/| and followed by space or end.
local function calls_unzip(body)
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        local padded = " " .. line .. " "
        if padded:find("[%s;&|]unzip%s") then return true end
    end
    return false
end

local function verdict(body)
    return body ~= "" and body:find("scripts/extract-zip-entry.ps1", 1, true) ~= nil and not calls_unzip(body)
end

local live = step_body(src)
T:arm("1 the alias step exists in " .. WF, live ~= "", "step not found")
T:arm("2 the alias step calls the pwsh helper and no unzip", verdict(live), live:sub(1, 400))

-- Negative controls: the check must be able to fail.
local bad = "- name: Stage version-stable portable aliases\n  run: |\n    unzip -o \"${ZIP}\" tillandsias-tray.exe\n- name: Install Cosign\n"
T:arm("3 an unzip call in the step is refused", not verdict(step_body(bad)), "accepted a step that calls unzip")
local commented = "- name: Stage version-stable portable aliases\n  run: |\n    # unzip was dropped\n    pwsh -File ../scripts/extract-zip-entry.ps1\n- name: Install Cosign\n"
T:arm("4 unzip in a comment only is accepted", verdict(step_body(commented)), "refused a comment mention")
local nohelper = "- name: Stage version-stable portable aliases\n  run: |\n    cp a b\n- name: Install Cosign\n"
T:arm("5 a step without the helper is refused", not verdict(step_body(nohelper)), "accepted a step without the helper")

T:finish()
