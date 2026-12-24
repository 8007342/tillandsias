#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:1055-6yp8, order:1238-u84w, order:2676-dawr
--
-- test-skill-canonicalization-remedy.lua — check-skill-canonicalization.lua must
-- judge what is COMMITTED, and its printed REMEDY must not damage a correct tree.
-- PORTED from scripts/test-skill-canonicalization-remedy.sh, same 13 assertions;
-- the full measured history (yolanda 2026-09-04: 75 false offenders on a
-- core.symlinks=false checkout, and a remedy whose `git mv` silently moves the
-- entry INTO the canonical directory) is in
-- `git log -p -- scripts/test-skill-canonicalization-remedy.sh`.
--
-- Each repo holds a symlink in the INDEX (mode 120000, built with update-index)
-- that the WORKTREE holds as a regular file, so it reproduces on every host.
--   1  a committed symlink the worktree cannot represent is not a violation
--   2  the diagnosis does not call a regular file a "real directory"
--   3a the unguarded `git mv` IS destructive and silent (the hazard, as a fact)
--   3b the printed remedy states its precondition and names the hazard
--   4  NEGATIVE CONTROL: a genuinely harness-exclusive skill still reds, by name
--   5  a whole-tree directory symlink (.claude/skills -> ../skills) passes
--   5m MUTANT: one link beside a real hand-written copy still reds (the path
--      discriminates, not the entry count)
--
-- Verdict: ok:skill-canonicalization-remedy:<n> arms | violation:skill-canonicalization-remedy:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("skill-canonicalization-remedy")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "the check is a .lua on the plan runner (2676-dawr)") end
local CHECK = fs.read("scripts/lua/check-skill-canonicalization.lua")
local ENV = { PATH = env.get("PATH") or "/usr/bin:/bin" }

local function git(R, ...) return T:run{ "git", "-C", R.abs, ..., env = ENV } end
local function gitv(R, args, stdin)
    local spec = { "git", "-C", R.abs }
    for _, a in ipairs(args) do spec[#spec + 1] = a end
    spec.env = ENV; spec.stdin = stdin
    return T:run(spec)
end
local function stage_link(R, path, target)
    local blob = text.trim(gitv(R, { "hash-object", "-w", "--stdin" }, target).stdout or "")
    gitv(R, { "update-index", "--add", "--cacheinfo", "120000," .. blob .. "," .. path })
end
local function build(tag)
    local R = T:git_repo(tag)
    for _, d in ipairs({ "/scripts", "/scripts/lua", "/skills", "/skills/hello-world", "/.claude", "/.claude/skills" }) do fs.mkdir(R.rel .. d) end
    fs.write(R.rel .. "/scripts/lua/check-skill-canonicalization.lua", CHECK)
    fs.write(R.rel .. "/skills/hello-world/SKILL.md", "a canonical skill\n")
    gitv(R, { "config", "core.symlinks", "false" })
    stage_link(R, ".claude/skills/hello-world", "../../skills/hello-world")
    fs.write(R.rel .. "/.claude/skills/hello-world", "../../skills/hello-world")
    gitv(R, { "add", "scripts", "skills" })
    gitv(R, { "commit", "-qm", "fixture" })
    return R
end
local function check(R)
    local r = T:run{ PLAN, "script", "run", "scripts/lua/check-skill-canonicalization.lua", cwd = R.abs, env = ENV }
    return text.trim(r.stdout or ""), r.code
end
local function add_exclusive(R, body)
    fs.mkdir(R.rel .. "/.claude/skills/only-here")
    fs.write(R.rel .. "/.claude/skills/only-here/SKILL.md", body)
    gitv(R, { "add", ".claude/skills/only-here" })
    gitv(R, { "commit", "-qm", "exclusive" })
end
-- The Lua check prints its offenders and remedy ABOVE the verdict, so a
-- verdict is read as a LINE of the output, not as its first bytes (2676-dawr).
local function starts(s, p)
    for _, l in ipairs(text.lines(s)) do if l:sub(1, #p) == p then return true end end
    return false
end

-- 1 and 2.
local R1 = build("correct")
local o1, rc1 = check(R1)
local mode = (gitv(R1, { "ls-files", "-s", ".claude/skills/hello-world" }).stdout or ""):match("^(%d+)")
T:arm("1 premise: the index really says symlink (120000)", mode == "120000", tostring(mode))
T:arm("1 a committed symlink is not a violation", starts(o1, "ok:skills-canonical:"), o1)
T:arm("1 and the check exits 0", rc1 == 0, "rc=" .. tostring(rc1))
local isdir = T:run{ "test", "-d", R1.abs .. "/.claude/skills/hello-world" }.code == 0
local isfile = T:run{ "test", "-f", R1.abs .. "/.claude/skills/hello-world" }.code == 0
T:arm("2 premise: the path is a regular file", isfile and not isdir, "dir=" .. tostring(isdir))
T:arm("2 the diagnosis does not call a file a directory", not o1:find("real directory", 1, true), o1)

-- 3a: assert the damage, not its neighbour.
local R3 = build("remedy")
T:run{ "git", "mv", ".claude/skills/hello-world", "skills/hello-world", cwd = R3.abs, env = ENV }
T:arm("3a the unguarded git mv deletes the harness entry, silently", not fs.exists(R3.rel .. "/.claude/skills/hello-world"), "entry still present")
T:arm("3a and buries a stray in the canonical skill", fs.exists(R3.rel .. "/skills/hello-world/hello-world"), "no stray")

-- 3b: the shipped text.
local R3B = build("remedy-text")
add_exclusive(R3B, "hand-written\n")
local ob = check(R3B)
T:arm("3b the printed remedy states the precondition", ob:find("does NOT already exist", 1, true) ~= nil, ob)
T:arm("3b the printed remedy names the hazard", ob:find("Never 'git mv' onto an existing directory", 1, true) ~= nil, ob)

-- 4: NEGATIVE CONTROL.
local R4 = build("genuine")
add_exclusive(R4, "hand-written, exclusive to one harness\n")
local o4 = check(R4)
T:arm("4 NEGATIVE CONTROL: a genuine harness-exclusive skill still reds", starts(o4, "violation:harness-exclusive-skill:"), o4)
T:arm("4 and names the offending entry", o4:find("only-here", 1, true) ~= nil, o4)

-- 5: a whole-tree directory symlink.
local R5 = build("dirlink")
gitv(R5, { "rm", "-q", "--cached", ".claude/skills/hello-world" })
T:must{ "rm", "-rf", R5.abs .. "/.claude/skills" }
stage_link(R5, ".claude/skills", "../skills")
if T:run{ "ln", "-s", "../skills", R5.abs .. "/.claude/skills" }.code ~= 0 then
    T:must{ "cp", "-r", R5.abs .. "/skills", R5.abs .. "/.claude/skills" }
end
gitv(R5, { "commit", "-qm", "dirlink" })
local o5 = check(R5)
T:arm("5 a whole-tree directory symlink passes", starts(o5, "ok:skills-canonical:"), o5)

-- 5m: the discriminator is the PATH, not the entry count.
local R6 = build("dirlink-mutant")
fs.mkdir(R6.rel .. "/skills/second-skill")
fs.write(R6.rel .. "/skills/second-skill/SKILL.md", "another canonical skill\n")
fs.mkdir(R6.rel .. "/.claude/skills/second-skill")
fs.write(R6.rel .. "/.claude/skills/second-skill/SKILL.md", "hand-written copy, not a link\n")
gitv(R6, { "add", "skills/second-skill", ".claude/skills/second-skill" })
gitv(R6, { "commit", "-qm", "mutant" })
local o6 = check(R6)
T:arm("5m MUTANT: a real copy beside one link still reds", starts(o6, "violation:harness-exclusive-skill:"), o6)

T:finish()
