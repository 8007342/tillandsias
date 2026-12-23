#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1004-ynn8
-- @env SKILLS_CHECK_ROOT
--
-- check-skill-argument-substitution.lua: no skill or command body holds a dollar sign followed by a digit.
-- The skill runtime replaces that text with the skill's arguments before an agent reads it, so an awk
-- field or a shell parameter written that way becomes the release tag, or nothing.
--
-- SCOPE, decided here: every SKILL.md and every .claude/commands file, prose included. Any of them can be
-- invoked with an argument, and the runtime does not tell code from prose.
--
-- Grammar: ok:skill-argument-substitution | violation:skill-argument-substitution:<lines>
--        | could-not-run:skill-argument-substitution:git-grep
-- Each hit is a stderr line: <file>:<line>: <text>
--
-- Usage: tillandsias-plan script run scripts/lua/check-skill-argument-substitution.lua

local fixture = require "common.fixture"
local git = require "common.git"
local N = "skill-argument-substitution"
local ROOT = env.get("SKILLS_CHECK_ROOT")
if ROOT == nil or ROOT == "" then ROOT = fixture.repo_root() end

-- git grep: 0 = matches, 1 = none.
local hits = git.run({ "grep", "-n", "-I", "-E", "[$][0-9]", "--", ":(glob)skills/**/SKILL.md",
    ":(glob).agents/skills/**/SKILL.md", ":(glob).claude/skills/**/SKILL.md", ":(glob).claude/commands/**/*.md" }, { cwd = ROOT })
if hits.outcome ~= "ran" and not (hits.outcome == "failed" and hits.code == 1) then
    log.raw("  why: git grep gave no answer: " .. tostring(hits.why))
    log.raw("  remedy: run it by hand in " .. ROOT .. " and fix what it reports")
    verdict.emit("could-not-run:" .. N .. ":git-grep", 2)
end
local n = 0
for l in (hits.stdout or ""):gmatch("[^\n]+") do n = n + 1; log.raw("  " .. l:sub(1, 200)) end
if n > 0 then
    log.raw("  why: the skill runtime replaces a dollar sign and digit with the skill's arguments")
    log.raw("  remedy: write $(1) for an awk field and ${1} for a shell parameter, or move the code to scripts/lua")
    verdict.emit("violation:" .. N .. ":" .. n, 1)
end
verdict.emit("ok:" .. N, 0)
