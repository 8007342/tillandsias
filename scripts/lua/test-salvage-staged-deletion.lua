#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1303-vt3y
-- @env PATH HOME
--
-- test-salvage-staged-deletion.lua — order 1303-vt3y. scripts/salvage-dirty-worktree.sh printed
-- skip:salvage:unstageable:<path> for deletions it HAD captured (tlatoanis-macbook-air,
-- 2026-09-20: both "skipped" paths were the two deletions the ref carried). Mechanism, measured on
-- lenovinha 2026-12-10: the salvage copies .git/index into its temporary index, so a deletion
-- already staged with `git rm` is in neither the worktree nor that index, and
-- `git add -A -- <path>` fails "pathspec did not match any files" (rc 128). An unstaged deletion
-- stages fine.
--
-- HERMETIC: each arm is a throwaway repo. The staging loop is CUT FROM THE TOOL (`skipped=0` up to
-- its first `done`) and run under a GIT_INDEX_FILE copied from .git/index, as the tool does.
--
--   1 a deletion staged with git rm is not named unstageable
--   2 ... and the snapshot index does not carry the path (the deletion is captured)
--   3 an unstaged deletion is not named either, and is captured
--   4 CONTROL a path forced unstageable through the test seam is still named and counted
--   5 MUTANT the loop without the 1303-vt3y clause names the staged deletion (arm 1 can fail)
--
-- GRAMMAR ok:salvage-staged-deletion:<n> arms | violation:salvage-staged-deletion:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("salvage-staged-deletion")
local SH = fixture.posix_shell()
local SALVAGE = "scripts/salvage-dirty-worktree.sh"
if not fs.exists(SALVAGE) then T:refuse("missing", SALVAGE) end
local src = fs.read(SALVAGE)

local function cut(s)
    local blk, on = {}, false
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do
        if l == "skipped=0" then on = true end
        if on then blk[#blk + 1] = l end
        if on and l == "done" then break end
    end
    return #blk > 1 and (table.concat(blk, "\n") .. "\n") or ""
end
local LOOP = cut(src)

-- run(name, loop, glob): a repo with a.sh deleted by git rm (staged) and b.sh deleted on disk
-- (unstaged), the tool's path collection, then LOOP under a copied index. Output plus what the
-- snapshot index still lists.
local function run(name, loop, glob)
    local W = T:scratch(name)
    local r = T:run{ SH, "-s", "--", loop, glob or "", cwd = W.abs, timeout_ms = 60000, stdin = [[
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE
git init -q . && git config user.email s@t && git config user.name s && git config commit.gpgsign false || exit 9
printf 'a\n' > a.sh && printf 'b\n' > b.sh && printf 'c\n' > c.txt && git add -A && git commit -qm seed || exit 9
git rm -q a.sh && rm b.sh && printf 'c2\n' > c.txt || exit 9
tmp=$(mktemp -d) || exit 9
cp .git/index "$tmp/index" && export GIT_INDEX_FILE="$tmp/index"
[ -n "$2" ] && export TILLANDSIAS_SALVAGE_UNSTAGEABLE_GLOB="$2"
paths_to_stage=()
while IFS= read -r -d '' _e; do paths_to_stage+=("${_e:3}"); done < <(git status --porcelain=v1 --untracked-files=all -z)
eval "$1"
echo "skipped=$skipped"
echo "indexed=$(git ls-files | tr '\n' ' ')"
rm -rf "$tmp"
]] }
    return (r.stdout or "") .. (r.stderr or "")
end

local o = run("fixed", LOOP)
T:arm("1 a deletion staged with git rm is not named unstageable",
    LOOP ~= "" and not text.contains(o, "skip:salvage:unstageable:a.sh"), o)
T:arm("2 the snapshot index does not carry the staged deletion",
    o:match("indexed=([^\n]*)") ~= nil and not text.contains(o:match("indexed=([^\n]*)"), "a.sh"), o)
T:arm("3 an unstaged deletion is not named either, and is captured",
    not text.contains(o, "skip:salvage:unstageable:b.sh") and not text.contains(o:match("indexed=([^\n]*)") or "b.sh", "b.sh")
        and text.contains(o, "skipped=0"), o)

local oc = run("control", LOOP, "c.txt")
T:arm("4 CONTROL a path forced unstageable through the seam is still named and counted",
    text.contains(oc, "skip:salvage:unstageable:c.txt") and text.contains(oc, "skipped=1"), oc)

-- The mutant drops the 1303-vt3y clause (from its comment to its `fi`).
local mut = src:gsub("\n        # ORDER 1303%-vt3y%..-\n        fi\n", "\n")
local om = run("mutant", cut(mut))
T:arm("5 MUTANT without the 1303-vt3y clause the staged deletion is named unstageable",
    mut ~= src and text.contains(om, "skip:salvage:unstageable:a.sh"), om)

T:finish()
