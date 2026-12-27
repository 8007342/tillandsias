#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:meta-orchestration, order:1000-rqmx, order:2328-r8qf, order:2659-93p6, order:2533-sbrv
--
-- test-no-stale-base-revert.lua — a forced push from a stale base is refused before it reverts
-- other hosts' files, and the same commit rebased is accepted. Ported from the .sh of the same
-- name (2328-r8qf). EVERY ARM drives a REAL push through the real hook, alone, against a real
-- bare remote in scratch. A plain non-fast-forward push is rejected by git itself and the hook
-- gets an empty ref list, so the case this guard can reach is a FORCED push.
--
--   1 a stale-base force push is refused      2 the refusal names the files it would revert
--   3 --force-with-lease after a FRESH FETCH is refused too: the lease proves only that the
--     remote has not moved since your fetch, so a careful loop refreshes it and reverts
--   4 the SAME commit rebased is accepted     5 a deletion the commit made is accepted
--   6 a new remote ref (the salvage path, 872-c9nd) is never blocked
--   7 a work ref that MERGED trunk, where trunk renamed-and-edited a file away (an openspec
--     archive, R050), is accepted: 2659-93p6, measured on #1179
--   8 CONTROL a stale base that would undo that archive is still refused
--   9 CONTROL a stale base that would undo a PURE rename is refused (the diff side needs
--     --no-renames as much as the log side)
--  10 a fast-forward whose MERGE commit deleted a file is accepted: 2533-sbrv, measured at the
--     v56.11.30.1 promotion
--  11 CONTROL a merge of trunk that drops trunk's new file (-s ours) is still refused
--  12 CONTROL landing that merge on trunk (first parent trunk, as the land queue does) is
--     refused too: the landing merge must not explain the revert it carries in
--
-- Usage: tillandsias-plan script run scripts/lua/test-no-stale-base-revert.lua
-- Verdict: ok:no-stale-base-revert:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("no-stale-base-revert")
local SH, ROOT = fixture.posix_shell(), fixture.repo_root()
local d = T:scratch()
local SCRIPT = [==[
set -u
G=$1; W=$PWD
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$W/gitconfig"
printf '[user]\n\tname = f\n\temail = f@example.invalid\n' >"$W/gitconfig"
git init -q --bare "$W/origin.git" || exit 90
git init -q -b main "$W/work" || exit 90
cd "$W/work" || exit 90
git config core.hooksPath "$W/work/.githooks"
mkdir -p .githooks
printf '#!/usr/bin/env bash\necho ran >>"%s/hook-ran"\nexec bash "%s" "$@"\n' "$W" "$G" >.githooks/pre-push
chmod +x .githooks/pre-push
git remote add origin "$W/origin.git"
for f in trunk_a trunk_b trunk_c; do echo "$f" >"$f"; done
echo mine >mine.txt
git add -A && git commit -qm base && git push -q origin main 2>/dev/null || exit 91
base="$(git rev-parse HEAD)"
git checkout -q -b stale "$base"; echo work >>mine.txt; git commit -qam "innocent: only touches mine.txt"
git checkout -q main; for f in trunk_d trunk_e; do echo "$f" >"$f"; done
git add -A && git commit -qm "another host's work" && git push -q origin main 2>/dev/null || exit 92
try() { n=$1; shift; "$@" >"$W/$n.out" 2>&1; echo $? >"$W/$n.rc"; }
git checkout -q stale
try force git push --force origin stale:main
git fetch -q origin
try lease git push --force-with-lease origin stale:main
git rev-parse origin/main >"$W/remote-after"; git rev-parse main >>"$W/remote-after"
git rebase -q origin/main 2>/dev/null || true
try rebased git push origin stale:main
git checkout -q main && git pull -q --ff-only origin main 2>/dev/null || true
git rm -q trunk_a && git commit -qm "delete a file on purpose"
try deletion git push origin main
git checkout -q -b salvage/test; echo salvaged >salvaged.txt; git add -A; git commit -qm "salvage copy"
try salvage git push origin salvage/test
# 2659-93p6, measured on #1179: trunk ARCHIVED a change (git mv + edits, recorded as R050), then
# edited the archived copy again. git log with rename detection names only the NEW path for that
# commit, while the end-to-end diff pairs nothing and shows the old path as D. A work ref that
# merged trunk was then refused as if IT had deleted the old path.
git checkout -q main && git pull -q --ff-only origin main 2>/dev/null || true
mkdir -p changes/w17 && seq 1 10 | sed "s/^/task line /" >changes/w17/tasks.md
git add -A && git commit -qm "add a change" && git push -q origin main 2>/dev/null || exit 93
pre="$(git rev-parse HEAD)"
git checkout -q -b work/1-aaaa && echo w >w.txt && git add -A && git commit -qm "work" && git push -q origin work/1-aaaa 2>/dev/null || exit 94
git checkout -q main && mkdir -p changes/archive && git mv changes/w17 changes/archive/w17
sed -i "1,4s/task/done/" changes/archive/w17/tasks.md && git commit -qam "archive the change (rename + edits)"
seq 1 10 | sed "s/^/rewritten /" >changes/archive/w17/tasks.md && git commit -qam "sync the archived copy"
git -c core.hooksPath=/dev/null push -q origin main 2>/dev/null || exit 95   # setup: trunk lands through the queue, not this hook
git checkout -q work/1-aaaa && git merge -q --no-edit main >/dev/null 2>&1 || exit 96
git diff --name-status origin/work/1-aaaa..work/1-aaaa -- changes/w17/tasks.md >"$W/repro-diff"
try mergedrename git push origin work/1-aaaa
# CONTROL: a stale ref (still holding the old path, no archive) forced over a remote that has the
# archive would revert the archive; that must stay refused.
git checkout -q -b work/2-bbbb "$pre" && echo s >s.txt && git add -A && git commit -qm "stale work"
git -c core.hooksPath=/dev/null push -q origin main:refs/heads/work/2-bbbb 2>/dev/null || exit 97
try stalerename git push --force origin work/2-bbbb
# CONTROL 2: a PURE rename (git mv, no edit) that a stale base would undo. With rename detection the
# diff pairs it as R, not D, and the revert would pass unseen.
git checkout -q main && pre2="$(git rev-parse HEAD)" && mkdir -p moved && git mv trunk_b moved/trunk_b && git commit -qm "move trunk_b"
git -c core.hooksPath=/dev/null push -q origin main main:refs/heads/work/3-cccc 2>/dev/null || exit 98
git checkout -q -b work/3-cccc "$pre2" && echo t >t.txt && git add -A && git commit -qm "stale work 3"
try stalemove git push --force origin work/3-cccc
# 2533-sbrv: the deletion is made by the MERGE commit itself; git log lists no paths for a merge.
git checkout -q main && git checkout -q -b topic && echo t >topic.txt && git add -A && git commit -qm "topic"
git checkout -q main && echo m >m.txt && git add -A && git commit -qm "main moves"
git merge -q --no-ff --no-commit topic >/dev/null 2>&1 && git rm -q trunk_c && git commit -qm "merge topic, drop trunk_c" || exit 99
try mergedeletes git push origin main
# CONTROL 3: the ref merged trunk but kept only its own tree, so trunk_f would be reverted.
git checkout -q -b work/4-dddd && echo d >d.txt && git add -A && git commit -qm "work 4"
git checkout -q main && echo f >trunk_f && git add -A && git commit -qm "trunk_f"
git -c core.hooksPath=/dev/null push -q origin main main:refs/heads/work/4-dddd 2>/dev/null || exit 100
git checkout -q work/4-dddd && git merge -q -s ours --no-edit main >/dev/null 2>&1 || exit 101
try oursmerge git push origin work/4-dddd
git checkout -q main && git -c core.hooksPath=/dev/null push -q origin main 2>/dev/null || exit 102
git merge -q --no-ff --no-edit work/4-dddd >/dev/null 2>&1 || exit 103
try landmerge git push origin main
exit 0
]==]
local r = T:run{ SH, "-s", "--", ROOT .. "/scripts/hooks/pre-push-no-stale-base-revert.sh", cwd = d.abs, stdin = SCRIPT, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 120000 }
if r.code ~= 0 then T:refuse("setup-failed", "rc=" .. tostring(r.code) .. " " .. (r.stderr or "")) end
local function read(f) return fs.exists(d.rel .. "/" .. f) and fs.read(d.rel .. "/" .. f) or "" end
local function got(n) local rc, o = text.trim(read(n .. ".rc")), read(n .. ".out"); return rc, o, "rc=" .. rc .. " " .. o end
local function refused(n) local rc, o = got(n); return rc ~= "" and rc ~= "0" and text.contains("\n" .. o, "\nblocked:stale-base-revert:") end

local _, force, why = got("force")
T:arm("1 a stale-base force push is refused", refused("force"), why)
T:arm("2 the refusal names the files that would be reverted", text.contains(force, "trunk_d") and text.contains(force, "trunk_e"), why)
local _, _, lease = got("lease")
local a, z = read("remote-after"):match("^(%x+)%s+(%x+)")
T:arm("3 --force-with-lease after a fresh fetch is refused too, and the remote did not move", refused("lease") and a ~= nil and a == z, lease .. read("remote-after"))
for _, x in ipairs{ { "4 the SAME commit rebased is accepted", "rebased" }, { "5 a deletion the commit made is accepted", "deletion" },
    { "6 a new remote ref is never blocked", "salvage" } } do
    local rc, _, w = got(x[2])
    T:arm(x[1], rc == "0" and text.contains(read("hook-ran"), "ran"), w)
end
local mrc, _, mwhy = got("mergedrename")
T:arm("7 a work ref that merged trunk, where trunk renamed-and-edited a file away, is accepted (2659-93p6)",
    mrc == "0" and text.contains(read("repro-diff"), "D\tchanges/w17/tasks.md"), "diff:" .. read("repro-diff") .. " " .. mwhy)
local _, sout, swhy = got("stalerename")
T:arm("8 CONTROL a stale base reverting that archive is still refused, naming the archived path",
    refused("stalerename") and text.contains(sout, "changes/archive/w17/tasks.md"), swhy)
local _, vout, vwhy = got("stalemove")
T:arm("9 CONTROL a stale base undoing a PURE rename is refused too (the diff must not pair it as R)",
    refused("stalemove") and text.contains(vout, "moved/trunk_b"), vwhy)
local drc, _, dwhy = got("mergedeletes")
T:arm("10 a fast-forward whose merge commit deleted a file is accepted (2533-sbrv)", drc == "0", dwhy)
local _, oout, owhy = got("oursmerge")
T:arm("11 CONTROL a merge that drops trunk's new file is still refused, naming it",
    refused("oursmerge") and text.contains(oout, "trunk_f"), owhy)
local _, lout, lwhy = got("landmerge")
T:arm("12 CONTROL landing that merge on trunk is refused too, naming it",
    refused("landmerge") and text.contains(lout, "trunk_f"), lwhy)
T:finish()
