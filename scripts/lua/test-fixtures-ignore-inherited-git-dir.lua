#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2224-gdir, order:2794-3bsv
--
-- test-fixtures-ignore-inherited-git-dir.lua — a fixture run from a hook must
-- never write the repository named by an inherited GIT_DIR.
--
-- Git exports GIT_DIR to every hook. The pre-push hook runs the preflight door,
-- the door runs fixtures, and the credential-channel fixture's
-- `git -C <scratch> remote set-url ...` followed GIT_DIR to the real checkout:
-- on calmecacpilli 2026-11-22 the real origin became $W/does-not-exist.git and
-- credential.helper became manager.
--
-- SUBJECT SINCE 2794-3bsv: scripts/lua/test-check-credential-channel.lua (the
-- .sh it replaced is retired). The Lua has TWO protections, and they are not the
-- .sh's two: the runner passes a child only its declared environment (GIT_DIR is
-- not declared, so no git child sees it), and g() refuses a git -C that is empty
-- or outside the fixture scratch. The .sh's arms 3/4 mutated ITS protections (the
-- unset, scratch_git); these mutate the Lua's.
--
--   1 FIXTURE  with GIT_DIR naming a victim repo, the fixture leaves the victim's
--              origin and local config unchanged.
--   2 DOOR     build.sh unsets GIT_DIR (and its siblings) before the toolbox
--              re-exec, so no hook-launched guard or fixture inherits it.
--   3 MUTANT   with BOTH protections gone (GIT_DIR declared and handed to every
--              git child, and g()'s refusal removed) the victim IS rewritten
--              (proves arm 1 can fail).
--   4 ALLOWLIST with only g()'s refusal gone, the runner's allowlist alone keeps
--              the victim untouched.
--   5 REAL     the checkout itself is unchanged after both mutants (they stop before
--              the fixture's 2244-crgd block, which targets the real checkout).
-- There is no arm with only the allowlist gone: g() refuses paths OUTSIDE the
-- scratch, and every git -C here names a scratch repo, so with GIT_DIR handed in
-- the victim is written whatever g() checks. That is a real property of the Lua
-- fixture: its GIT_DIR protection is the allowlist, and g() guards the
-- empty-path / real-checkout class (2244-crgd), which the fixture's own
-- 2244-crgd arm drives.
--
-- Usage: tillandsias-plan script run scripts/lua/test-fixtures-ignore-inherited-git-dir.lua
-- Verdict: ok:fixtures-ignore-inherited-git-dir:<n> | violation:fixtures-ignore-inherited-git-dir:<n>-failed

local fixture = require "common.fixture"
local PLAN = fixture.plan_binary()
local FX = "scripts/lua/test-check-credential-channel.lua"
local UNSET = "unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE"
local pass, fail = 0, 0
local function ok(m) out.line("ok:   " .. m); pass = pass + 1 end
local function bad(m) out.line("FAIL: " .. m); fail = fail + 1 end

local root = text.trim(proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }).stdout or "")
local BASE = { PATH = env.get("PATH"), HOME = env.get("HOME") }
local function run(argv, extra, ms)
    local e = {}
    for k, v in pairs(BASE) do e[k] = v end
    for k, v in pairs(extra or {}) do e[k] = v end
    return proc.run({ argv = argv, env = e, timeout_ms = ms or 30000 })
end

local REL = "target/plan-scratch/inherited-git-dir-" .. tostring(time.now_ms())
local W = root .. "/" .. REL
fs.mkdir(REL)

local function victim(name)
    local p = W .. "/" .. name
    run({ "git", "init", "-q", p })
    run({ "git", "-C", p, "remote", "add", "origin", "https://example.invalid/victim.git" })
    return p
end
local function state(p)
    local url = run({ "git", "-C", p, "remote", "get-url", "origin" })
    local cfg = run({ "git", "-C", p, "config", "--local", "--list" })
    local n = 0
    for _, l in ipairs(text.lines(cfg.stdout or "")) do
        if l:find("credential", 1, true) or l:find("hooksPath", 1, true) then n = n + 1 end
    end
    return text.trim((url.stdout or "") .. (url.stderr or "")) .. "|" .. n
end

-- 1
local V = victim("one")
local before = state(V)
run({ PLAN, "script", "run", FX }, { GIT_DIR = V .. "/.git" }, 300000)
local after = state(V)
if before == after then ok("1 FIXTURE an inherited GIT_DIR's repo is untouched (" .. after .. ")")
else bad("1 FIXTURE the victim changed: before=[" .. before .. "] after=[" .. after .. "]") end

-- 2
local head, found = 0, false
for _, l in ipairs(text.lines(fs.read("build.sh") or "")) do
    head = head + 1
    if head > 80 then break end
    if text.starts_with(l, UNSET) then found = true; break end
end
if found then ok("2 DOOR build.sh clears GIT_DIR and its siblings before the toolbox re-exec")
else bad("2 DOOR build.sh no longer clears GIT_DIR in its first 80 lines") end

-- THE MUTANTS LIVE IN A SCRATCH TREE (2288-s2na), never in the live scripts/: a guard
-- reading the checkout would see them. Each is run by the plan binary from the
-- checkout (cwd = root), so its requires and its relative reads resolve as the real one.
fs.mkdir(REL .. "/tree")
local MUT = REL .. "/tree/mutant-gitdir.lua"
local SRC = fs.read(FX) or ""
local ENVLINE = "-- @env PATH HOME TMPDIR\n"
local GENV = "    return proc.run{ argv = argv, env = bus.env(), timeout_ms = 60000 }\n"
local GUARD1 = '    if not dir or dir == "" then error("scratch git: empty repo path (2244-crgd)") end\n'
local GUARD2 = '    if dir:sub(1, #W + 1) ~= W .. "/" then error("scratch git: " .. dir .. " is outside the fixture scratch (2245-scgt)") end\n'
local function replace(s, old, new)
    local i, j = s:find(old, 1, true)
    if not i then return nil end
    return s:sub(1, i - 1) .. new .. s:sub(j + 1)
end
-- THE MUTANT STOPS BEFORE THE FIXTURE'S 2244-crgd BLOCK. That block calls g() on ""
-- and on the REAL checkout to prove g() refuses them; with g()'s refusal removed it
-- REWRITES THE REAL ORIGIN. It did, on yoga 2026-12-11: the first draft of this file
-- ran it, this checkout's origin became <scratch>/does-not-exist.git, and the next
-- preflight answered remote-unreachable. The .sh version cut at the same block for the
-- same reason; arm 5 below asserts the real checkout is untouched after both mutants.
local BITES = "-- ── 2244-crgd: THE GUARD BITES"
local function mutant(name, hand_gitdir)
    local p = victim(name)
    local cut = SRC:find(BITES, 1, true)
    if not cut then return nil, "the fixture no longer has its 2244-crgd block to cut before" end
    local m = replace(SRC:sub(1, cut - 1) .. "T:finish()\n", GUARD1, "")
    m = m and replace(m, GUARD2, "")
    if m and hand_gitdir then
        m = replace(m, ENVLINE, "-- @env PATH HOME TMPDIR GIT_DIR\n")
        m = m and replace(m, GENV, '    return proc.run{ argv = argv, env = bus.env{ GIT_DIR = env.get("GIT_DIR") }, timeout_ms = 60000 }\n')
    end
    if not m then return nil, "the fixture no longer has the lines this mutant edits" end
    fs.write(MUT, m)
    local b4 = state(p)
    run({ PLAN, "script", "run", MUT }, { GIT_DIR = p .. "/.git" }, 300000)
    return b4, state(p)
end

local REAL0 = state(root)

-- 3
before, after = mutant("three", true)
if before and before ~= after then ok("3 MUTANT with GIT_DIR handed to git and g()'s refusal gone, the victim IS rewritten (" .. after .. ") — arm 1 has teeth")
else bad("3 MUTANT without either protection the victim was still untouched — arm 1 proves nothing [" .. tostring(after) .. "]") end

-- 4
before, after = mutant("four", false)
if before and before == after then ok("4 ALLOWLIST with only g()'s refusal gone, the runner's allowlist alone leaves the victim untouched")
else bad("4 ALLOWLIST the victim changed: before=[" .. tostring(before) .. "] after=[" .. tostring(after) .. "]") end

-- 5
local REAL1 = state(root)
if REAL1 == REAL0 then ok("5 REAL the checkout's origin and local config are unchanged after both mutants (" .. REAL1 .. ")")
else bad("5 REAL A MUTANT WROTE THIS CHECKOUT: before=[" .. REAL0 .. "] after=[" .. REAL1 .. "] — restore origin by hand") end

proc.run({ argv = { "rm", "-rf", W }, timeout_ms = 60000 })
out.line("fixtures-ignore-inherited-git-dir: " .. pass .. " passed, " .. fail .. " failed")
if fail == 0 then verdict.emit("ok:fixtures-ignore-inherited-git-dir:" .. pass, 0) end
verdict.emit("violation:fixtures-ignore-inherited-git-dir:" .. fail .. "-failed", 1)
