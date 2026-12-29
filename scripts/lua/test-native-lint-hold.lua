#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2112-nlrf, order:1235-rfub
--
-- test-native-lint-hold.lua — the land queue HOLDS, rather than evicts, a PR
-- whose own macOS-tray content was natively linted when its merge onto a newer
-- base (which also changed the crate) was not; and a darwin attestation REF for
-- exactly the merged subtree re-admits the same candidate with no new commit.
-- Drives the REAL scripts/lua/check-native-lint-attested.lua (the .sh's port,
-- 2710-7mu4) and
-- scripts/lua/attest-native-lint.lua in a scratch repo, with a stub cargo.
--
--   1 CASE 1 (base did not touch the crate): attested, rc 0 (the control)
--   2 CASE 2 without --hold: refused:native-lint:stale, rc 1 (unchanged behaviour)
--   3 CASE 2 with --hold: hold:native-lint:<pkg>:<merged-subtree>, rc 3, naming
--     exactly the merge's subtree (pre-2112: unknown arg, refused)
--   4 attest --ref --at <merge>: writes refs/attest/native-lint/<merged-subtree>
--     whose tree IS that subtree; no commit is added to the branch
--   4b the same when clippy FAILS: no ref, and the checkout is put back too (2929-hn6f)
--   4c on another platform there is nothing to attest, and no clippy runs
--   5 the SAME candidate with --hold now passes: ok:native-lint:attested, rc 0
--   6 a forged ref (its tree is not the subtree it is named for) does not count
--   7 an author's own unattested edit still REFUSES under --hold (not a hold)
--
-- USAGE   tillandsias-plan script run scripts/lua/test-native-lint-hold.lua
-- GRAMMAR ok:native-lint-hold:9 (exit 0) | violation:native-lint-hold:<n> (exit 1)

local fixture = require "common.fixture"
local T = fixture.new("native-lint-hold")
local ROOT = fixture.repo_root()
local PKG, CRATE = "tillandsias-macos-tray", "crates/tillandsias-macos-tray"
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "the checker is Lua and needs a plan binary to run") end
if fixture.posix_shell() ~= "bash" then T:skip("windows-cannot-run-a-script-as-cargo") end

local r = T:scratch("repo")
local R = r.abs
scratch.mkdir(r.leaf .. "/scripts")
scratch.mkdir(r.leaf .. "/scripts/lua")
for _, d in ipairs({ "/lib", "/lib/lua", "/lib/lua/common" }) do scratch.mkdir(r.leaf .. d) end
scratch.mkdir(r.leaf .. "/" .. CRATE .. "/src")
scratch.mkdir(r.leaf .. "/crates/other/src")
scratch.mkdir(r.leaf .. "/bin")
for _, s in ipairs({ "lua/check-native-lint-attested.lua", "lua/attest-native-lint.lua" }) do
    scratch.write(r.leaf .. "/scripts/" .. s, fs.read("scripts/" .. s))
end
for _, m in ipairs({ "git", "proc", "shell", "mofull_host" }) do
    scratch.write(r.leaf .. "/lib/lua/common/" .. m .. ".lua", fs.read("lib/lua/common/" .. m .. ".lua"))
end
scratch.write(r.leaf .. "/" .. CRATE .. "/src/a.rs", "a\n")
scratch.write(r.leaf .. "/" .. CRATE .. "/src/b.rs", "b\n")
scratch.write(r.leaf .. "/crates/other/src/lib.rs", "o\n")
-- The stub cargo records it ran and passes, unless bin/fail exists.
scratch.write(r.leaf .. "/bin/cargo", '#!/bin/sh\necho "$*" >> "' .. R .. '/cargo.argv"\n[ ! -e "' .. R .. '/bin/fail" ]\n')
scratch.chmod(r.leaf .. "/bin/cargo", tonumber("755", 8))
scratch.write(r.leaf .. "/.gitignore", "bin/\ncargo.argv\n")

local ENV = {
    PATH = R .. "/bin:/usr/bin:/bin:/usr/sbin:/sbin",
    GIT_AUTHOR_NAME = "f", GIT_AUTHOR_EMAIL = "f@x", GIT_COMMITTER_NAME = "f", GIT_COMMITTER_EMAIL = "f@x",
    TILLANDSIAS_NATIVE_LINT_PLATFORM = "darwin", TILLANDSIAS_PLAN_BIN = PLAN,
    GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_NOSYSTEM = "1",
}
local function git(...)
    local argv = { "git", "-C", R, "-c", "commit.gpgsign=false" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    local x = proc.run{ argv = argv, env = ENV, timeout_ms = 30000 }
    if x.code ~= 0 then T:refuse("setup-failed", table.concat(argv, " ") .. ": " .. (x.stderr or "")) end
    return text.trim(x.stdout or "")
end
local function sh(script, ...) -- -> rc, stdout, stderr
    local argv = { "bash", R .. "/scripts/" .. script }
    if script:sub(-4) == ".lua" then argv = { PLAN, "script", "run", R .. "/scripts/" .. script, "--" } end
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    local x = proc.run{ argv = argv, cwd = R, env = ENV, timeout_ms = 60000 }
    return (x.status == "exited") and x.code or -1, x.stdout or "", x.stderr or ""
end
local function edit(p, s) scratch.write(r.leaf .. "/" .. p, s) end

git("init", "-q", "-b", "main")
git("add", "-A"); git("commit", "-qm", "base")
-- The candidate edits the crate and attests it the established way (trailer).
git("switch", "-q", "-c", "work")
edit(CRATE .. "/src/a.rs", "a2\n"); git("commit", "-qam", "candidate: edit a")
local arc = sh("lua/attest-native-lint.lua")
if arc ~= 0 then T:refuse("setup-failed", "attest-native-lint.lua rc=" .. arc) end
local cand = git("rev-parse", "HEAD")

-- CASE 1: base advances OUTSIDE the crate; the queue checks the merge.
git("switch", "-q", "main")
edit("crates/other/src/lib.rs", "o2\n"); git("commit", "-qam", "trunk: other")
local t1 = git("rev-parse", "HEAD")
git("switch", "-q", "--detach", t1); git("merge", "-q", "--no-edit", "work")
local rc, o = sh("lua/check-native-lint-attested.lua", "--base", t1, "--hold")
T:arm("1 CASE 1 (base did not touch the crate): attested", rc == 0 and text.contains(o, "ok:native-lint:attested:" .. PKG), "rc=" .. rc .. " " .. o)

-- CASE 2: base advances INSIDE the crate (b.rs).
git("switch", "-q", "main")
edit(CRATE .. "/src/b.rs", "b2\n"); git("commit", "-qam", "trunk: crate b")
local t2 = git("rev-parse", "HEAD")
git("switch", "-q", "--detach", t2); git("merge", "-q", "--no-edit", "work")
local merge = git("rev-parse", "HEAD")
local merged_tree = git("rev-parse", "HEAD:" .. CRATE)
rc, o = sh("lua/check-native-lint-attested.lua", "--base", t2)
T:arm("2 CASE 2 without --hold: still refused as stale", rc == 1 and text.contains(o, "refused:native-lint:stale:" .. PKG), "rc=" .. rc .. " " .. o)
rc, o = sh("lua/check-native-lint-attested.lua", "--base", t2, "--hold")
T:arm("3 CASE 2 with --hold: HOLD naming exactly the merged subtree, rc 3",
    -- The port closes with one verdict line the runner's grammar allows (2710-7mu4).
    rc == 3 and text.trim(o) == "hold:native-lint:" .. PKG .. ":" .. merged_tree .. "\nblocked:native-lint:held", "rc=" .. rc .. " " .. o)

-- The darwin host services the hold: lint that merge's content, write the ref.
local before = git("rev-parse", "work")
-- Start on the branch, not on the merge, or "put back" would hold by standing still.
git("switch", "-q", "work")
local function at_work() return git("symbolic-ref", "--short", "HEAD") == "work" end
scratch.write(r.leaf .. "/bin/fail", "")
local arcf, aof = sh("lua/attest-native-lint.lua", "--ref", "--at", merge)
local noref = git("for-each-ref", "refs/attest") == ""
T:arm("4b a failing clippy under --at writes no ref and puts the checkout back",
    arcf == 1 and text.contains(aof, "failed:attest-native-lint:" .. PKG .. ":rc=1") and noref and at_work(),
    "rc=" .. arcf .. " " .. aof)
ENV.TILLANDSIAS_NATIVE_LINT_PLATFORM = "linux" -- with bin/fail still there: a clippy run would fail
local arcl, aol = sh("lua/attest-native-lint.lua")
ENV.TILLANDSIAS_NATIVE_LINT_PLATFORM = "darwin"
T:arm("4c on another platform: nothing to attest, no clippy", arcl == 0 and text.trim(aol) == "ok:attest-native-lint:nothing-to-attest",
    "rc=" .. arcl .. " " .. aol)
T:must{ "rm", R .. "/bin/fail" }
local arc2, ao = sh("lua/attest-native-lint.lua", "--ref", "--at", merge)
local ref = "refs/attest/native-lint/" .. merged_tree
local reftree = git("rev-parse", "--verify", "--quiet", ref .. "^{tree}")
T:arm("4 attest --ref --at <merge>: the ref's tree IS the merged subtree; no branch commit; checkout restored",
    arc2 == 0 and text.contains(ao, "ok:attest-native-lint:ref:" .. PKG .. "=" .. merged_tree) and reftree == merged_tree
        and git("rev-parse", "work") == before and at_work(),
    "rc=" .. arc2 .. " " .. ao .. " reftree=" .. reftree)
git("switch", "-q", "--detach", merge)

rc, o = sh("lua/check-native-lint-attested.lua", "--base", t2, "--hold")
T:arm("5 the SAME candidate now passes on the ref, no new commit", rc == 0 and text.contains(o, "ok:native-lint:attested:" .. PKG),
    "rc=" .. rc .. " " .. o)

-- 6: a forged ref — named for the merged subtree, pointing at another tree.
git("update-ref", "-d", ref)
local forged = git("commit-tree", git("rev-parse", cand .. ":" .. CRATE), "-m",
    "forged\n\nNative-Lint: x darwin " .. CRATE .. "=" .. merged_tree .. " clippy-all-targets-D-warnings")
git("update-ref", ref, forged)
rc, o = sh("lua/check-native-lint-attested.lua", "--base", t2, "--hold")
T:arm("6 a forged ref whose tree is not its name does not count (still a hold)", rc == 3, "rc=" .. rc .. " " .. o)
git("update-ref", "-d", ref)

-- 7: the author edits the crate AFTER attesting — their own unlinted content.
git("switch", "-q", "work")
edit(CRATE .. "/src/a.rs", "a3\n"); git("commit", "-qam", "candidate: unattested edit")
git("switch", "-q", "--detach", t2); git("merge", "-q", "--no-edit", "work")
rc, o = sh("lua/check-native-lint-attested.lua", "--base", t2, "--hold")
T:arm("7 an author's own unattested edit still REFUSES under --hold", rc == 1 and text.contains(o, "refused:native-lint:stale:" .. PKG),
    "rc=" .. rc .. " " .. o)

T:finish()
