#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2604-yg5s, order:1618-baia, order:2106-scrt
-- @env PATH
--
-- test-door-kit-scratch-sweep.lua: when the preflight door KILLs a guard, it
-- removes that guard's Lua fixture-kit scratch under target/plan-scratch, and
-- unregisters any git worktree inside it. It removes nothing else.
--
-- Why: the kit's root, target/plan-scratch (2106-scrt), is reached by none of
-- the door's other sweeps (TMPDIR 1600-nn5b, fixture-scratch 1618-baia,
-- declared artifacts 1630-dwab). Measured 2026-12-05: a deadline KILL left a
-- fixture's worktree registered in the checkout's .git, and the root held 876
-- leftover leaves.
--
-- Attribution is by NAME. The launcher exports TILLANDSIAS_GUARD_TAG=<stem>.<pid>,
-- the scratch door records it beside each top-level leaf as
-- <root>/.guard-tags/<leaf>, and _pf_sweep_kit_scratch removes exactly the
-- leaves whose record names the killed guard.
--
-- DOOR half. build.sh's _pf_run_guard and its sweep helpers are EXTRACTED at run
-- time, not copied, and run with SCRIPT_DIR pointed at a scratch git repo (never
-- this checkout). The planted guard records its leaf as the scratch door would,
-- adds a worktree, IGNORES TERM and execs a 30 s sleep, so the KILL always
-- lands and no cleanup runs (the 1618-baia control). The deadline is 2 s.
--   1 PRE-FIX   the same door with the new sweep call removed: the leaf stays
--               and its worktree stays registered (the defect)
--   2 POST-FIX  the leaf is gone, the worktree is unregistered, its record is
--               dropped, and swept:kit-worktree and swept:kit-scratch are recorded
--   3 PRECISE   a sibling guard's leaf and record (another tag) are untouched
--   4 TAGGED    the record the guard wrote carries <stem>.<pid> for the run
-- RUNTIME half. A real Lua script runs under the scratch door.
--   5 RECORD    with TILLANDSIAS_GUARD_TAG set, scratch.mkdir of a leaf writes
--               <root>/.guard-tags/<leaf> holding the tag
--   6 FORGET    scratch.rm of that leaf removes the record with it
--   7 UNTAGGED  without the variable, no record is written
--
-- Usage: tillandsias-plan script run scripts/lua/test-door-kit-scratch-sweep.lua

local fixture = require "common.fixture"
local T = fixture.new("door-kit-scratch-sweep")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local SH = fixture.posix_shell()
local E = { PATH = env.get("PATH") or "/usr/bin:/bin" }
local UNSET = { "TILLANDSIAS_*", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE" }
local W = T:scratch()

local function extract(src, name)
    local acc, on = {}, false
    for l in (src .. "\n"):gmatch("(.-)\n") do
        if l:match("^" .. name .. "%(%) {") then on = true end
        if on then
            acc[#acc + 1] = l
            if l == "}" then break end
        end
    end
    return table.concat(acc, "\n")
end
local build = fs.read("build.sh") or ""
local CALL = '_pf_sweep_kit_scratch "$_gstem.$_pid" "$_out"'
local parts = {}
for _, n in ipairs({ "_pf_sweep_under", "_pf_sweep_guard_tmp", "_pf_sweep_fixture_scratch", "_pf_sweep_kit_scratch",
    "_pf_sweep_declared_artifacts", "_pf_index_lock_held", "_pf_sweep_index_lock", "_pf_now", "_pf_run_guard" }) do
    local f = extract(build, n)
    if f ~= "" then parts[#parts + 1] = f end
end
local fns = table.concat(parts, "\n") .. "\n"
if not fns:find("_pf_sweep_kit_scratch() {", 1, true) or not fns:find(CALL, 1, true) then
    T:refuse("no-subject", "build.sh has no _pf_sweep_kit_scratch, or _pf_run_guard does not call it (2604-yg5s)")
end
fs.write(W.rel .. "/door-post.sh", fns)
local pre, n = fns:gsub("\n%s*" .. CALL:gsub("[%$%(%)%.%-]", "%%%0") .. "\n", "\n")
fs.write(W.rel .. "/door-pre.sh", pre)

-- The planted guard: records its leaf the way the scratch door does, adds a
-- worktree in it, ignores TERM, sleeps. Its cwd is SCRIPT_DIR (the scratch repo).
local PLANT = table.concat({
    'K="$PWD/target/plan-scratch"; L="$K/kitplant-leaf-$$"',
    'mkdir -p "$L" "$K/.guard-tags"',
    'printf "%s\\n" "${TILLANDSIAS_GUARD_TAG:-}" > "$K/.guard-tags/kitplant-leaf-$$"',
    'git worktree add --detach -q "$L/wt" HEAD >/dev/null 2>&1',
    "trap '' TERM",
    "exec sleep 30",
    "" }, "\n")
fs.write(W.rel .. "/harness.sh", table.concat({
    "set -u",
    'FN="$1"; R="$2"; SCRIPT_DIR="$R"',
    '. "$FN"',
    'rc=0; _pf_run_guard "$R/scripts/test-kitplant.sh" 2 "$R/out" "" || rc=$?',
    'echo "rc=$rc"',
    'K="$R/target/plan-scratch"',
    'n=0; for d in "$K"/kitplant-leaf-*; do [ -d "$d" ] && n=$((n + 1)); done; echo "left=$n"',
    'r=0; for f in "$K"/.guard-tags/kitplant-leaf-*; do [ -f "$f" ] && { r=$((r + 1)); echo "tag=$(cat "$f")"; }; done; echo "records=$r"',
    'w=0; git -C "$R" worktree list --porcelain > "$R/wt.list"; while read -r k p; do case "$k:$p" in worktree:*kitplant-leaf-*) w=$((w + 1)) ;; esac; done < "$R/wt.list"; echo "worktrees=$w"',
    '[ -d "$K/kitplant-sibling" ] && echo sibling=kept || echo sibling=gone',
    '[ -f "$K/.guard-tags/kitplant-sibling" ] && echo sibrec=kept || echo sibrec=gone',
    '[ ! -f "$R/out.swept" ] || cat "$R/out.swept"',
    "" }, "\n"))

-- One scratch git repo per door run, with a sibling guard's tagged leaf in it.
local repos = {}
local function door(which, name)
    local R = T:git_repo(name)
    repos[#repos + 1] = R
    fs.mkdir(R.rel .. "/scripts")
    fs.write(R.rel .. "/scripts/test-kitplant.sh", PLANT)
    fs.mkdir(R.rel .. "/target/plan-scratch/kitplant-sibling")
    fs.mkdir(R.rel .. "/target/plan-scratch/.guard-tags")
    fs.write(R.rel .. "/target/plan-scratch/.guard-tags/kitplant-sibling", "test-kitplant.999999\n")
    local r = T:run{ SH, W.abs .. "/harness.sh", W.abs .. "/door-" .. which .. ".sh", R.abs,
        cwd = ROOT, env = E, env_unset = UNSET, timeout_ms = 120000 }
    return text.trim(r.stdout or ""), R
end
local function has(o, s) return text.contains(o, s) end
local function oneline(o) return (o:gsub("\n", " | ")) end

if n ~= 1 then
    T:arm("1 PRE-FIX premise: the sweep call is removed exactly once", false, "removed " .. n)
else
    local o = door("pre", "pre")
    T:arm("1 PRE-FIX the door without the sweep KILLs the guard and leaves its leaf and worktree (the defect)",
        has(o, "rc=124") and has(o, "left=1") and has(o, "worktrees=1"), oneline(o))
end
local o, R = door("post", "post")
T:arm("2 POST-FIX the leaf is gone, its worktree unregistered, its record dropped, both recorded",
    has(o, "rc=124") and has(o, "left=0") and has(o, "worktrees=0") and has(o, "records=0")
        and has(o, "swept:kit-worktree:") and has(o, "swept:kit-scratch:"), oneline(o))
T:arm("3 PRECISE a sibling guard's leaf and record are untouched",
    has(o, "sibling=kept") and has(o, "sibrec=kept"), oneline(o))
-- 4: rerun the pre-fix door, whose record survives, to read the tag the guard got.
local o4 = door("pre", "tagged")
T:arm("4 TAGGED the guard was handed TILLANDSIAS_GUARD_TAG=test-kitplant.<pid>",
    text.is_match(o4, [[tag=test-kitplant\.[0-9]+]]), oneline(o4))

-- RUNTIME half: the real scratch door, in a child script with and without a tag.
local CHILD = table.concat({
    "scratch.declare(arg[1])",
    "scratch.mkdir(arg[2])",
    'out.line("made=" .. tostring(scratch.exists(arg[2])))',
    'out.line("rec=" .. tostring(scratch.exists(".guard-tags/" .. arg[2])))',
    'if scratch.exists(".guard-tags/" .. arg[2]) then out.line("tag=" .. text.trim(scratch.read(".guard-tags/" .. arg[2]))) end',
    "scratch.rm(arg[2])",
    'out.line("after=" .. tostring(scratch.exists(".guard-tags/" .. arg[2])))',
    'verdict.ok("kitchild", 0)',
    "" }, "\n")
fs.write(W.rel .. "/child.lua", CHILD)
local croot = W.rel .. "/rt-root"
local function child(leaf, tag)
    local e = { PATH = E.PATH }
    if tag then e.TILLANDSIAS_GUARD_TAG = tag end
    local r = T:run{ PLAN, "script", "run", W.abs .. "/child.lua", "--", croot, leaf, cwd = ROOT, env = e,
        env_unset = tag and { "GIT_DIR" } or UNSET, timeout_ms = 60000 }
    return (r.stdout or "") .. (r.stderr or "")
end
local c = child("tagged-leaf", "test-rt.4242")
T:arm("5 RECORD scratch.mkdir under a tag writes <root>/.guard-tags/<leaf> holding it",
    has(c, "made=true") and has(c, "rec=true") and has(c, "tag=test-rt.4242"), oneline(c))
T:arm("6 FORGET scratch.rm of the leaf removes its record", has(c, "after=false"), oneline(c))
c = child("untagged-leaf", nil)
T:arm("7 UNTAGGED without TILLANDSIAS_GUARD_TAG no record is written", has(c, "made=true") and has(c, "rec=false"), oneline(c))

-- Unregister anything a failing arm left in the scratch repos before the kit
-- removes their directories.
for _, r in ipairs(repos) do
    proc.run{ argv = { "git", "-C", r.abs, "worktree", "prune" }, env = E, env_unset = UNSET }
end
T:finish()
