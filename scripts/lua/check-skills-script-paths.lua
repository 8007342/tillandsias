#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:methodology-accountability, order:2531-skmg
-- @env SKILLS_CHECK_ROOT
--
-- check-skills-script-paths.lua — every scripts/ path a file under skills/ names
-- is tracked. A port deletes the .sh it replaces, and a skill that still names it
-- sends an agent to a file that is gone.
--
-- A path after `cd <dir> &&` is read from that directory. A dot-name (scripts/.x.sh) is a scratch file a skill tells you to create, and
-- scripts/ inside another directory (cloud/x/scripts/y) is not this repo's scripts/.
--
-- Grammar: ok:skills-script-paths:<paths> | violation:skills-script-paths:<n>
--        | could-not-run:skills-script-paths:<reason>
-- Each dead path is a stderr line: <skill file>:<line>: <path>
--
-- Usage: tillandsias-plan script run scripts/lua/check-skills-script-paths.lua

local fixture = require "common.fixture"
local git = require "common.git"
local ROOT = env.get("SKILLS_CHECK_ROOT")
if ROOT == nil or ROOT == "" then ROOT = fixture.repo_root() end
local function no_answer(what, r)
    log.raw("  why: git " .. what .. " gave no answer: " .. tostring(r.why))
    log.raw("  remedy: run it by hand in " .. ROOT .. " and fix what it reports")
    verdict.emit("could-not-run:skills-script-paths:git-" .. what, 2)
end

local listed = git.run({ "ls-files", "-z" }, { cwd = ROOT })
if listed.outcome ~= "ran" then no_answer("ls-files", listed) end
local tracked = {}
for p in (listed.stdout or ""):gmatch("[^%z]+") do tracked[p] = true end

local EXT = { sh = true, lua = true, py = true, rb = true, ps1 = true, mjs = true, js = true, step = true }
-- git grep: 0 = matches, 1 = none.
local hits = git.run({ "grep", "-n", "-I", "-F", "scripts/", "--", "skills" }, { cwd = ROOT })
if hits.outcome ~= "ran" and not (hits.outcome == "failed" and hits.code == 1) then no_answer("grep", hits) end

local named, n, dead = {}, 0, 0
for l in (hits.stdout or ""):gmatch("[^\n]+") do
    local at, body = l:match("^([^:]+:%d+):(.*)$")
    local cd = (body or ""):match("cd%s+([%w_][%w_%.%-/]*)%s+&&")
    for word in (body or ""):gmatch("[%w_%.%-/$]+") do
        local p = word:gsub("%.+$", ""):gsub("^%$[%w_]+", ""):gsub("^%.?/", "")
        local ext = p:match("^scripts/.*%.(%w+)$")
        if ext and EXT[ext] and not p:find("/.", 1, true) then
            if cd then p = cd .. "/" .. p end
            if not named[p] then named[p] = true; n = n + 1 end
            if not tracked[p] then dead = dead + 1; log.raw("  " .. at .. ": " .. p) end
        end
    end
end
if dead > 0 then
    log.raw("  why: a skill names a script that is not in the tree, so an agent following it runs nothing")
    log.raw("  remedy: name the script that replaced it (git log --diff-filter=D -- <path> shows the port)")
    verdict.emit("violation:skills-script-paths:" .. dead, 1)
end
verdict.emit("ok:skills-script-paths:" .. n, 0)
