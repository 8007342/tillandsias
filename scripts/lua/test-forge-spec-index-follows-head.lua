#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:3073-254s, spec:inference-container
--
-- test-forge-spec-index-follows-head.lua — a forge's Local Experts index
-- follows the project's commits. The launch built the index once, so every
-- later commit was invisible to experts_retrieve (lean-forge 2026-12-23: 4 to
-- 10 commits behind HEAD all day). follow_forge_spec_index_head re-runs the
-- build when HEAD moves, on inotify events, with a 5-minute check only where
-- the image has no watcher (operator ruling 2026-10-28: events over polls).
--
-- lib-common.sh cannot be sourced outside the image, so the follower and its
-- project-dir helper are cut out and driven against a scratch git repo, with
-- ensure_forge_spec_index stubbed to count its calls and a stub watcher in
-- place of inotifywait (FORGE_SPEC_INDEX_FOLLOW_WATCHER) that prints a burst
-- of event lines whenever the case touches its trigger file.
--
--   1 EVENT    a commit and a burst of events is one refresh (debounced)
--   2 QUIET    events with no commit (git's lock churn) refresh nothing
--   3 DURING   a commit made during the first build is refreshed at once
--   4 OFF      FORGE_SPEC_INDEX_FOLLOW=0 refreshes nothing and says so
--   5 WIRED    the launch lane records HEAD, builds, then follows from it
--   6 MUTANT   without the HEAD comparison, arm 2's churn refreshes
--   7 SAME     the follower's project dir is the one the build indexes
--   8 FALLBACK with no watcher a commit is still refreshed, by the check
--   9 RULING   the defaults: a 300 s check, a 300 s beat, a 10 s debounce
--  10 DIRS     on a work/x branch the watcher gets the git dir, logs/, and
--              refs/heads/work, and no -r (a recursive watch takes all of .git)
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-spec-index-follows-head.lua
-- Verdict: ok:forge-spec-index-follows-head:<n> arms | violation:forge-spec-index-follows-head:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-spec-index-follows-head")
local shell = require "common.shell"
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"
local src = "\n" .. fs.read(LIB):gsub("\r\n", "\n")
local function cut(from, name)
    local a = from:find("\n" .. name .. "() {\n", 1, true)
    local b = a and from:find("\n}\n", a, true)
    if not b then T:refuse("function-not-found", name) end
    return from:sub(a + 1, b + 2)
end
local FOLLOW = cut(src, "follow_forge_spec_index_head")
local DIR = cut(src, "_forge_spec_index_project_dir")
local W = T:scratch()

-- The stub build counts its calls; the stub watcher answers the trigger file
-- with three event lines at once, and gives up after about 30 s.
local STUBS = [[
ensure_forge_spec_index() { echo x >> "$COUNT"; }
fakewatch() {
    local i=0
    printf '%s\n' "$@" > "$ARGS"
    while [ "$i" -lt 150 ]; do
        if [ -f "$TRIG" ]; then rm -f "$TRIG"; printf '%s\n' "x/HEAD.lock" "x/HEAD" "x/refs/heads/main"; fi
        sleep 0.2; i=$((i + 1))
    done
}
]]
-- The caller's own settings must not reach a case. strict = false: the bodies
-- are shipped functions written without -e in mind.
local CLEAN = "unset ${!TILLANDSIAS_@} ${!FORGE_@}\n"
local function run_shell(name, body)
    return shell.run(name, CLEAN .. body, { cwd = ROOT, strict = false, timeout_ms = 60000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") } })
end
local GIT_ID = "git -c user.name=t -c user.email=t@t.invalid"

-- One case: a fresh repo; `during` commits after the recorded pre-build HEAD;
-- `commit` commits after a second; `events` then touches the trigger.
local function case(name, opts)
    local repo, base = W.rel .. "/" .. name, W.rel .. "/" .. name
    local s = (opts.follow or FOLLOW) .. DIR .. STUBS .. "set -u\n"
        .. "export COUNT=\"$PWD/" .. base .. ".count\" TRIG=\"$PWD/" .. base .. ".trig\" ARGS=\"$PWD/" .. base .. ".args\"\n"
        .. "export FORGE_SPEC_INDEX_FOLLOW_WATCHER=" .. (opts.nowatcher and "no-such-watcher" or "fakewatch") .. "\n"
        .. "export FORGE_SPEC_INDEX_FOLLOW_DEBOUNCE=1 FORGE_SPEC_INDEX_FOLLOW_BEAT=2 FORGE_SPEC_INDEX_FOLLOW_INTERVAL=1 FORGE_SPEC_INDEX_FOLLOW_MAX=3\n"
        .. (opts.off and "export FORGE_SPEC_INDEX_FOLLOW=0\n" or "")
        .. "unset TILLANDSIAS_PROJECT\n: > \"$COUNT\"\n"
        .. "git init -q '" .. repo .. "' && cd '" .. repo .. "' || exit 9\n"
        .. GIT_ID .. " commit -q --allow-empty -m one || exit 9\n"
        .. (opts.branch and ("git checkout -q -b " .. opts.branch .. " || exit 9\n") or "")
        .. "start=$(git rev-parse HEAD)\n"
        .. (opts.during and (GIT_ID .. " commit -q --allow-empty -m during || exit 9\n") or "")
        .. "( sleep 1; " .. (opts.commit and (GIT_ID .. " commit -q --allow-empty -m after; ") or "")
        .. (opts.events and ": > \"$TRIG\"; " or "") .. ") &\nbg=$!\n"
        .. "follow_forge_spec_index_head \"$start\"\nwait \"$bg\"\n"
        .. "printf 'refreshes=%s\\n' \"$(wc -l < \"$COUNT\" | tr -d ' ')\"\n"
    local r = run_shell(name, s)
    local out = (r.stdout or "") .. (r.stderr or "")
    return tonumber(out:match("refreshes=(%d+)")), out
end
local function arm(label, ok, out) T:arm(label, ok, (out or ""):sub(1, 300)) end

local n, out = case("event", { commit = true, events = true })
arm("1 EVENT a commit and a burst of three events is one refresh (got " .. tostring(n) .. ")",
    n == 1 and text.contains(out, "on events"), out)
n, out = case("quiet", { events = true })
arm("2 QUIET events with no commit refresh nothing (got " .. tostring(n) .. ")", n == 0, out)
n, out = case("during", { during = true })
arm("3 DURING a commit made during the first build is refreshed at once (got " .. tostring(n) .. ")", n == 1, out)
n, out = case("off", { off = true, commit = true, events = true })
arm("4 OFF FORGE_SPEC_INDEX_FOLLOW=0 refreshes nothing and says so (got " .. tostring(n) .. ")",
    n == 0 and text.contains(out, "follow off"), out)

-- 5: the lane takes HEAD before the build and hands it to the follower after.
local lane = src:match("\n(%s+_si_head=[^\n]+\n%s+ensure_forge_spec_index >>[^\n]+\n%s+follow_forge_spec_index_head \"%$_si_head\" >>[^\n]+\n)")
arm("5 WIRED the lane records HEAD, builds, then follows from it", lane ~= nil, "lane lines not found in " .. LIB)

-- 6: the comparison removed, git's churn alone refreshes.
local MUT, k = FOLLOW:gsub('%[ "%$head" = "%$last" %] && return 0 # 3073%-254s:compare\n', "")
if k ~= 1 then T:refuse("mutant-did-not-land", "expected 1 comparison line, found " .. k) end
n, out = case("mutant", { follow = MUT, events = true })
arm("6 MUTANT without the HEAD comparison, churn refreshes (got " .. tostring(n) .. ")", (n or 0) > 0, out)

-- 7: ensure_forge_spec_index resolves its checkout inline (fixtures cut it
-- alone); the helper must give the same answer with and without a project.
local ENSURE = cut(src, "ensure_forge_spec_index")
local inline = ENSURE:match('\n(    project_dir=""\n    if %[ %-n "%${TILLANDSIAS_PROJECT:%-}" %]; then\n        project_dir="/home/forge/src/%${TILLANDSIAS_PROJECT}"\n    fi\n    %[ %-n "%$project_dir" %] || project_dir="%$PWD"\n)')
local same = false
if inline then
    local function both(proj)
        local s = DIR .. "set -u\n" .. (proj and ("export TILLANDSIAS_PROJECT=" .. proj .. "\n") or "unset TILLANDSIAS_PROJECT\n")
            .. "a=$(_forge_spec_index_project_dir)\n" .. inline .. "[ \"$a\" = \"$project_dir\" ] && echo same\n"
        local r = run_shell("same", s)
        return text.contains(r.stdout or "", "same")
    end
    same = both("lean") and both(nil)
end
arm("7 SAME the follower's project dir is the one the build indexes", same,
    inline and "the helper and the inline lines disagree" or "inline resolution not found in ensure_forge_spec_index")

n, out = case("fallback", { nowatcher = true, commit = true })
arm("8 FALLBACK with no watcher a commit is refreshed by the check (got " .. tostring(n) .. ")",
    n == 1 and text.contains(out, "(no no-such-watcher)"), out)

-- 9: every default stays at the ruling's scale (minutes), the debounce at 10 s.
local polls = {}
for v in FOLLOW:gmatch("FORGE_SPEC_INDEX_FOLLOW_INTERVAL:%-(%d+)") do polls[#polls + 1] = tonumber(v) end
local beat = tonumber(FOLLOW:match("FORGE_SPEC_INDEX_FOLLOW_BEAT:%-(%d+)"))
local deb = tonumber(FOLLOW:match("FORGE_SPEC_INDEX_FOLLOW_DEBOUNCE:%-(%d+)"))
local low = false
for _, v in ipairs(polls) do if v < 300 then low = true end end
arm("9 RULING the check and the beat default to 300 s, the debounce to 10 s",
    #polls >= 1 and not low and beat == 300 and deb == 10,
    "interval defaults " .. table.concat(polls, ",") .. " beat " .. tostring(beat) .. " debounce " .. tostring(deb))

n, out = case("dirs", { branch = "work/x" })
local args = fs.read(W.rel .. "/dirs.args") or ""
local function has(suffix) for l in args:gmatch("[^\n]+") do if l:sub(-#suffix) == suffix then return true end end return false end
arm("10 DIRS on work/x the watcher gets the git dir, logs/, refs/heads/work and no -r",
    has("/.git") and has("/.git/logs") and has("/.git/refs/heads/work") and not text.contains(args, "\n-r\n"), args)
T:finish()
