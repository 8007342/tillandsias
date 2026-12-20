#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2187-9cws, order:1392-6tbs, order:964-js34, order:2390-kivc, order:2861-4m38
--
-- test-archive-answerability-tree-copy.lua — the answerability tree copy
-- skips an IGNORED symlink whose target does not exist (a nix `result`), on
-- both copy paths, and still copies a tracked symlink.
--
-- The copy is lib/lua/common/archive_tree_copy.lua (2861-4m38: it was the
-- BEGIN-TREE-COPY..END-TREE-COPY block of the retired .sh, which this fixture
-- cut and ran). It is driven against a scratch git repo under
-- target/plan-scratch. GNU tar and cp recreate a dangling link happily, so the
-- red is observed as PRESENCE, host-independently: before 2187-9cws the copy
-- carried `result`; on MSYS that is where tar died.
--
-- Arms: premise (the module finds exactly the dangling ignored link), CP (fast
-- path), TAR (force_tar, as a cp without --reflink), and MUTANT (the prune
-- function replaced by one that finds nothing: the link is copied again, so the
-- arms are not vacuous). Then 2390-kivc: a loose-objects premise and its cp and
-- tar arms.

local C = require "common.archive_tree_copy"
local fixture = require "common.fixture"
local pass, fail = 0, 0
local function ok(m) log.raw("ok:   " .. m); pass = pass + 1 end
local function bad(m) log.raw("FAIL: " .. m); fail = fail + 1 end
local function sh(argv) return proc.run({ argv = argv, timeout_ms = 60000 }) end

local ROOT = fixture.repo_root()
local rel = "target/plan-scratch/aatc-" .. math.floor(time.now_ms())
local S = ROOT .. "/" .. rel
sh({ "mkdir", "-p", S .. "/repo/plan" })

-- Scratch repo: a tracked file, a tracked valid symlink, an ignored dangling one.
local R = S .. "/repo"
fs.write(rel .. "/repo/.gitignore", "/result\n")
fs.write(rel .. "/repo/plan/index.yaml", "packets: []\n")
sh({ "git", "-C", R, "init", "-q" })
sh({ "ln", "-s", "plan/index.yaml", R .. "/tracked-link" })
sh({ "ln", "-s", "/nonexistent/nix/store/aatc-tillandsias-0.0.0", R .. "/result" })
sh({ "git", "-C", R, "add", ".gitignore", "plan/index.yaml", "tracked-link" })
local LINKS = fixture.makes_links()
if not LINKS then log.raw("skip: premise cp tar mutant: this host makes no symlinks (Windows)") end
local found = LINKS and C.dangling_ignored(R) or {}
if not LINKS then -- named above
elseif #found == 1 and found[1] == "result" then
    ok("premise: the module finds exactly the ignored dangling result, and not the tracked link")
else
    bad("premise: dangling_ignored=[" .. table.concat(found, ",") .. "]")
end

-- drive <name> <opts> -> tree path, completed, detail
local function drive(name, o)
    local T, L = S .. "/" .. name .. "/tree", S .. "/" .. name .. "/log"
    sh({ "mkdir", "-p", T, L })
    local done, why = C.copy{ root = R, tree = T, log = L, force_tar = o.force_tar, budget_kb = o.budget_kb }
    return T, done, why
end
local function present(p) return sh({ "test", "-L", p }).ok end

for _, arm in ipairs(LINKS and { { "cp", false }, { "tar", true } } or {}) do
    local T, done, why = drive(arm[1], { force_tar = arm[2] })
    if done and not present(T .. "/result") and present(T .. "/tracked-link")
        and sh({ "test", "-f", T .. "/plan/index.yaml" }).ok then
        ok(arm[1] .. ": the ignored dangling result is skipped; the tracked link and the ledger are copied")
    else
        bad(arm[1] .. ": completed=" .. tostring(done) .. " result=" .. tostring(present(T .. "/result")) ..
            " tracked-link=" .. tostring(present(T .. "/tracked-link")) .. " why=" .. tostring(why))
    end
end

if LINKS then
local real = C.dangling_ignored
C.dangling_ignored = function() return {} end
local MT = drive("mutant", {})
C.dangling_ignored = real
if present(MT .. "/result") then
    ok("mutant: without the prune the dangling result is copied again (the arms are not vacuous)")
else
    bad("mutant: the link was skipped without the prune, so the arms prove nothing")
end
end

-- ORDER 2390-kivc. The budget counted .git's LOOSE objects: #1599 was evicted at
-- 1049356 KB against 1048576 KB on a host whose .git was 851 MB, 532 MB of it loose,
-- whatever the change. A scratch repo with ~3 MB of loose objects and a 2048 KB
-- budget (passed in, never changed in the module) is that host in miniature: the
-- copy must complete on both paths, read the live objects through an alternate, and
-- leave the live object store as it was.
local SHB = fixture.posix_shell()
local B = S .. "/loose"
sh({ "mkdir", "-p", B .. "/plan" })
fs.write(rel .. "/loose/plan/index.yaml", "packets: []\n")
sh({ "git", "-C", B, "init", "-q" })
local mk = proc.run({ argv = { SHB, "-s", "--", B }, timeout_ms = 60000, stdin =
    'cd "$1" || exit 9\nfor i in 1 2 3; do head -c 1048576 /dev/urandom > blob$i; git hash-object -w blob$i; rm -f blob$i; done\n' })
local oid = (mk.stdout or ""):match("(%x+)\n?$") or ""
local function objects_kb()
    local r = proc.run({ argv = { "du", "-sk", B .. "/.git/objects" }, timeout_ms = 30000 })
    return tonumber((r.stdout or ""):match("^(%d+)")) or 0
end
local live_kb = objects_kb()
if C.BUDGET_KB == 1024 * 1024 and live_kb > 2048 and #oid >= 40 then
    ok("premise: the module's budget is 1 GiB, and the scratch .git holds " .. live_kb .. " KB of loose objects over a 2048 KB budget")
else
    bad("premise: budget=" .. tostring(C.BUDGET_KB) .. " loose=" .. live_kb .. " KB oid=[" .. oid .. "]")
end
local R0 = R
R = B
for _, arm in ipairs({ { "loose-cp", false }, { "loose-tar", true } }) do
    local T, done, why = drive(arm[1], { force_tar = arm[2], budget_kb = 2048 })
    local read = proc.run({ argv = { "git", "-C", T, "cat-file", "-e", oid }, timeout_ms = 30000 })
    local copied = tonumber((proc.run({ argv = { "du", "-sk", T .. "/.git/objects" }, timeout_ms = 30000 }).stdout or ""):match("^(%d+)")) or -1
    if done and read.code == 0 and objects_kb() == live_kb and copied >= 0 and copied < 256 then
        ok(arm[1] .. ": loose objects over the budget do not refuse the copy; the copy reads them through the alternate (" .. copied .. " KB of its own) and the live store is unchanged")
    else
        bad(arm[1] .. ": completed=" .. tostring(done) .. " readable=" .. tostring(read.code == 0) ..
            " live=" .. live_kb .. "->" .. objects_kb() .. " KB copied=" .. copied .. " KB why=" .. tostring(why))
    end
end
R = R0

sh({ "find", S, "-delete" })
if fail > 0 then
    verdict.emit("violation:archive-answerability-tree-copy:" .. pass .. "/" .. (pass + fail), 1)
end
verdict.emit("ok:archive-answerability-tree-copy:" .. pass .. " arms", 0)
