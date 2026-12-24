#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:3073-254s, spec:inference-container
--
-- test-forge-spec-index-follows-head.lua — a forge's Local Experts index
-- follows the project's commits. The launch built the index once, so every
-- later commit was invisible to experts_retrieve (lean-forge 2026-12-23: 4 to
-- 10 commits behind HEAD all day). follow_forge_spec_index_head watches HEAD
-- and re-runs the build when it moves.
--
-- lib-common.sh cannot be sourced outside the image, so the follower and its
-- project-dir helper are cut out and driven against a scratch git repo, with
-- ensure_forge_spec_index stubbed to count its calls.
--
--   1 COMMIT   a commit after the start is refreshed, once
--   2 QUIET    no commit, no refresh
--   3 DURING   a commit made during the first build is refreshed on tick 1
--   4 OFF      FORGE_SPEC_INDEX_FOLLOW=0 refreshes nothing and says so
--   5 WIRED    the launch lane records HEAD, builds, then follows from it
--   6 MUTANT   without the HEAD comparison, arm 2's quiet repo refreshes
--   7 SAME     the follower's project dir is the one the build indexes
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-spec-index-follows-head.lua
-- Verdict: ok:forge-spec-index-follows-head:<n> arms | violation:forge-spec-index-follows-head:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-spec-index-follows-head")
local SH, ROOT = fixture.posix_shell(), fixture.repo_root()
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

-- The stub build counts its calls in a file, as a child of the lane would.
local STUB = [[
ensure_forge_spec_index() { echo x >> "$COUNT"; }
]]
local GIT_ID = "git -c user.name=t -c user.email=t@t.invalid"

-- One case: a fresh repo, an optional commit before the follower starts
-- (recorded as the pre-build HEAD), and an optional commit after tick 1.
local function case(name, opts)
    local repo, count = W.rel .. "/" .. name, W.rel .. "/" .. name .. ".count"
    local s = (opts.follow or FOLLOW) .. DIR .. STUB .. "set -u\n"
        .. "export COUNT=\"$PWD/" .. count .. "\" FORGE_SPEC_INDEX_FOLLOW_INTERVAL=1 FORGE_SPEC_INDEX_FOLLOW_MAX=3\n"
        .. (opts.off and "export FORGE_SPEC_INDEX_FOLLOW=0\n" or "")
        .. "unset TILLANDSIAS_PROJECT\n: > \"$COUNT\"\n"
        .. "git init -q '" .. repo .. "' && cd '" .. repo .. "' || exit 9\n"
        .. GIT_ID .. " commit -q --allow-empty -m one || exit 9\n"
        .. "start=$(git rev-parse HEAD)\n"
        .. (opts.during and (GIT_ID .. " commit -q --allow-empty -m during || exit 9\n") or "")
        .. (opts.after and ("( sleep 1.5; " .. GIT_ID .. " commit -q --allow-empty -m after ) &\n") or "")
        .. "follow_forge_spec_index_head \"$start\"\nwait\n"
        .. "printf 'refreshes=%s\\n' \"$(wc -l < \"$COUNT\" | tr -d ' ')\"\n"
    local r = T:run{ SH, "-s", cwd = ROOT, env_unset = { "TILLANDSIAS_*", "FORGE_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") }, stdin = s, timeout_ms = 60000 }
    local out = (r.stdout or "") .. (r.stderr or "")
    return tonumber(out:match("refreshes=(%d+)")), out
end

local n, out = case("commit", { after = true })
T:arm("1 COMMIT a commit after the start is refreshed, once (got " .. tostring(n) .. ")", n == 1, out:sub(1, 300))
n, out = case("quiet", {})
T:arm("2 QUIET no commit, no refresh (got " .. tostring(n) .. ")", n == 0, out:sub(1, 300))
n, out = case("during", { during = true })
T:arm("3 DURING a commit made during the first build is refreshed (got " .. tostring(n) .. ")", n == 1, out:sub(1, 300))
n, out = case("off", { off = true, after = true })
T:arm("4 OFF FORGE_SPEC_INDEX_FOLLOW=0 refreshes nothing and says so (got " .. tostring(n) .. ")",
    n == 0 and text.contains(out, "follow off"), out:sub(1, 300))

-- 5: the lane takes HEAD before the build and hands it to the follower after.
local lane = src:match("\n(%s+_si_head=[^\n]+\n%s+ensure_forge_spec_index >>[^\n]+\n%s+follow_forge_spec_index_head \"%$_si_head\" >>[^\n]+\n)")
T:arm("5 WIRED the lane records HEAD, builds, then follows from it", lane ~= nil, "lane lines not found in " .. LIB)

-- 6: the comparison removed, the quiet repo refreshes on every tick.
local MUT, k = FOLLOW:gsub('%[ "%$head" = "%$last" %] && continue # 3073%-254s:compare\n', "")
if k ~= 1 then T:refuse("mutant-did-not-land", "expected 1 comparison line, found " .. k) end
n, out = case("mutant", { follow = MUT })
T:arm("6 MUTANT without the HEAD comparison a quiet repo refreshes (got " .. tostring(n) .. ")", (n or 0) > 0, out:sub(1, 300))

-- 7: ensure_forge_spec_index resolves its checkout inline (fixtures cut it
-- alone); the helper must give the same answer with and without a project.
local ENSURE = cut(src, "ensure_forge_spec_index")
local inline = ENSURE:match('\n(    project_dir=""\n    if %[ %-n "%${TILLANDSIAS_PROJECT:%-}" %]; then\n        project_dir="/home/forge/src/%${TILLANDSIAS_PROJECT}"\n    fi\n    %[ %-n "%$project_dir" %] || project_dir="%$PWD"\n)')
local same = false
if inline then
    local function both(proj)
        local s = DIR .. "set -u\n" .. (proj and ("export TILLANDSIAS_PROJECT=" .. proj .. "\n") or "unset TILLANDSIAS_PROJECT\n")
            .. "a=$(_forge_spec_index_project_dir)\n" .. inline .. "[ \"$a\" = \"$project_dir\" ] && echo same\n"
        local r = T:run{ SH, "-s", cwd = ROOT, env_unset = { "TILLANDSIAS_*" }, env = { PATH = env.get("PATH") }, stdin = s }
        return text.contains(r.stdout or "", "same")
    end
    same = both("lean") and both(nil)
end
T:arm("7 SAME the follower's project dir is the one the build indexes", same,
    inline and "the helper and the inline lines disagree" or "inline resolution not found in ensure_forge_spec_index")
T:finish()
