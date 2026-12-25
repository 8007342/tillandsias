#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1779-udga, spec:project-bootstrap-readme
-- inputs: images/default/config-overlay/ images/default/lua/ images/default/Containerfile cheatsheets/runtime/agent-startup-skills.md cheatsheets/welcome/readme-discipline.md scripts/lua/
--
-- test-forge-prompt-lua-shipped.lua — every Lua script the forge's agent
-- prompts tell an agent to run is in the image.
--
-- 1779-udga's forge check (lenovinha 2026-12-09, v56.12.6.1): startup.md and
-- bootstrap-readme.md said `tillandsias-plan script run
-- scripts/lua/check-readme-discipline.lua`. That path is relative to a
-- Tillandsias checkout; in a user's project it does not exist, and nothing
-- shipped the file, so the agent got could-not-run (rc 3) on every project.
--
-- The forge path for a shipped Lua script is /usr/local/lib/tillandsias/lua/<n>,
-- which the Containerfile fills by `COPY lua/ /usr/local/lib/tillandsias/lua/`.
--
--   1 SHIPPED   every `script run <path>.lua` in images/default/config-overlay/**
--               and the two forge-facing cheatsheets names the forge path, and
--               images/default/lua/<n> exists (a repo-relative scripts/lua/ path
--               fails: it never resolves in a user's project)
--   2 COPY      the Containerfile still copies lua/ to that directory
--   3 PARITY    each shipped copy that also lives in scripts/lua/ is byte-equal
--               to it, so the forge runs the validator the repo tests
--   4 CONTROL   the same scan over a planted prompt naming
--               scripts/lua/check-readme-discipline.lua is refused
--
-- Verdict: ok:forge-prompt-lua-shipped:<n> arms | violation:forge-prompt-lua-shipped:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-prompt-lua-shipped")

local FORGE_DIR = "/usr/local/lib/tillandsias/lua/"
local SOURCES = { "cheatsheets/runtime/agent-startup-skills.md", "cheatsheets/welcome/readme-discipline.md" }

local function prompt_files()
    local r = proc.run({ argv = { "git", "ls-files", "--", "images/default/config-overlay" } })
    local files = {}
    for _, f in ipairs(text.lines(r.stdout or "")) do
        if f:match("%.md$") or f:match("%.json$") or f:match("%.toml$") or f:match("%.txt$") then files[#files + 1] = f end
    end
    for _, f in ipairs(SOURCES) do files[#files + 1] = f end
    return files
end

-- returns the list of problems for one body of text
local function scan(name, body, problems, seen)
    for path in body:gmatch("script run ([^%s`'\"%]%)]+%.lua)") do
        seen[#seen + 1] = name .. ":" .. path
        local base = path:match("^" .. FORGE_DIR:gsub("%p", "%%%0") .. "([^/]+%.lua)$")
        if not base then
            problems[#problems + 1] = name .. " names " .. path .. " (not under " .. FORGE_DIR .. ", so it never resolves in a user's project)"
        elseif not fs.exists("images/default/lua/" .. base) then
            problems[#problems + 1] = name .. " names " .. path .. " but images/default/lua/" .. base .. " is absent"
        end
    end
end

local problems, seen = {}, {}
for _, f in ipairs(prompt_files()) do
    if fs.exists(f) then scan(f, fs.read(f), problems, seen) end
end
T:arm("1 SHIPPED every Lua script a forge prompt runs is at " .. FORGE_DIR .. " and shipped",
    #seen > 0 and #problems == 0, "seen=" .. #seen .. " " .. table.concat(problems, "; "))

local cf = fs.read("images/default/Containerfile")
T:arm("2 COPY the Containerfile copies lua/ to " .. FORGE_DIR,
    cf:find("COPY lua/ " .. FORGE_DIR, 1, true) ~= nil, "no `COPY lua/ " .. FORGE_DIR .. "` line")

local drift = {}
local checked = 0
local ls = proc.run({ argv = { "git", "ls-files", "--", "images/default/lua" } })
for _, f in ipairs(text.lines(ls.stdout or "")) do
    local base = f:match("^images/default/lua/([^/]+%.lua)$")
    if base and fs.exists("scripts/lua/" .. base) then
        checked = checked + 1
        if fs.read(f) ~= fs.read("scripts/lua/" .. base) then drift[#drift + 1] = base end
    end
end
T:arm("3 PARITY each shipped copy equals its scripts/lua/ source",
    checked > 0 and #drift == 0, "checked=" .. checked .. " drifted=" .. table.concat(drift, ","))

local cp, cs = {}, {}
scan("planted", "Run `tillandsias-plan script run scripts/lua/check-readme-discipline.lua` (from the project root)", cp, cs)
T:arm("4 CONTROL a prompt naming the repo-relative path is refused", #cp == 1, table.concat(cp, "; "))

T:finish()
