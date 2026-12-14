#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace spec:spec-traceability
-- @trace order:2639-ztq3, order:2643-7t5a
--
-- test-check-openspec-stale-changes.lua — the stale-change notice ages a change
-- from its last touch, reads quoted dates, and never skips a date in silence.
-- A scratch git repo holds one change per arm, committed at fixed times, and
-- the checker runs against it with a fixed clock.
--
--   1  premise: an untouched change created long ago is reported
--   2  2639-ztq3: the same change, after a recent commit to its tasks.md, is not;
--      run against the same repo BEFORE that commit it was (arm 2a), so the
--      commit is what cleared it
--   3  2643-7t5a: a single-quoted created: date is read and reported
--   4  2643-7t5a: a double-quoted one likewise
--   5  2643-7t5a: a created: that does not parse is reported by name
--   6  a change with a STAGED edit counts as touched now
--   7  the archive is not a change
--   8  a fresh change is not reported
--
-- Usage: tillandsias-plan script run scripts/lua/test-check-openspec-stale-changes.lua
-- Verdict: ok:check-openspec-stale-changes:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("check-openspec-stale-changes")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
local CHECKER = ROOT .. "/scripts/lua/check-openspec-stale-changes.lua"

local NOW = 2000000000                 -- 2033-05-18T03:33:20Z
local DAY = 86400
local OLD = NOW - 40 * DAY             -- well past the 7-day threshold
local RECENT = NOW - 1 * DAY

local repo = T:git_repo("stale")
local function put(rel, content)
    local dir = rel:match("^(.*)/[^/]+$")
    if dir then fs.mkdir(repo.rel .. "/" .. dir) end
    fs.write(repo.rel .. "/" .. rel, content)
end
local function commit_at(when, msg)
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin",
        GIT_AUTHOR_DATE = "@" .. when .. " +0000", GIT_COMMITTER_DATE = "@" .. when .. " +0000" }
    T:must{ "git", "-C", repo.abs, "add", "-A", env = e }
    T:must{ "git", "-C", repo.abs, "commit", "-q", "-m", msg, env = e }
end
local function change(name, created)
    put("openspec/changes/" .. name .. "/.openspec.yaml", "schema: spec-driven\ncreated: " .. created .. "\n")
    put("openspec/changes/" .. name .. "/tasks.md", "- [ ] 1.1 something\n")
end

change("plain-old", "2033-04-01")
change("kept-live", "2033-04-01")
change("single-quoted", "'2033-04-01'")
change("double-quoted", "\"2033-04-01\"")
change("bad-date", "soon")
change("staged-edit", "2033-04-01")
put("openspec/changes/archive/2033-01-01-done/.openspec.yaml", "schema: spec-driven\ncreated: 2033-01-01\n")
commit_at(OLD, "old changes")

local function check()
    local r = T:run{ PLAN, "script", "run", CHECKER, "--", "--root", repo.abs, "--now", tostring(NOW) }
    local s = (r.stdout or "") .. (r.stderr or "")
    return r.code, s
end
local function flagged(s, name) return s:find("change '" .. name .. "' untouched", 1, true) ~= nil end

-- 2a: before the refresh, the kept-live change is reported like any other.
local rc, s = check()
T:arm("2a premise: before its refresh, kept-live is reported", rc == 0 and flagged(s, "kept-live"), s)

-- Refresh kept-live's tasks.md a day ago; stage (do not commit) an edit to staged-edit; add a fresh change.
put("openspec/changes/kept-live/tasks.md", "- [x] 1.1 something — landed\n")
commit_at(RECENT, "refresh kept-live")
change("fresh", "2033-05-17")
commit_at(RECENT, "fresh change")
put("openspec/changes/staged-edit/tasks.md", "- [x] 1.1 something\n")
T:must{ "git", "-C", repo.abs, "add", "openspec/changes/staged-edit/tasks.md" }

rc, s = check()
T:arm("0 the checker answers ok", rc == 0 and s:find("ok:openspec-stale-changes:", 1, true) ~= nil, s)
T:arm("1 an untouched old change is reported", flagged(s, "plain-old"), s)
T:arm("2 2639-ztq3: a recent commit to its tasks.md clears it", not flagged(s, "kept-live"), s)
local function read_ok(s, name) return s:find("change '" .. name .. "' .openspec.yaml", 1, true) == nil end
T:arm("3 2643-7t5a: a single-quoted date is read", flagged(s, "single-quoted") and read_ok(s, "single-quoted"), s)
T:arm("4 2643-7t5a: a double-quoted date is read", flagged(s, "double-quoted") and read_ok(s, "double-quoted"), s)
T:arm("5 2643-7t5a: an unparseable date is reported by name",
    s:find("change 'bad-date' .openspec.yaml: unparseable created: soon", 1, true) ~= nil, s)
T:arm("6 a staged edit counts as touched now", not flagged(s, "staged-edit"), s)
T:arm("7 the archive is not a change", not s:find("2033-01-01-done", 1, true), s)
T:arm("8 a fresh change is not reported", not flagged(s, "fresh"), s)
T:arm("9 the count names the six live changes plus fresh", s:find(" 7 change(s)", 1, true) ~= nil, s)

T:finish()
