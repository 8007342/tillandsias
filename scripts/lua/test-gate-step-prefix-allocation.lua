#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1162-qbrx, order:2375-ch7i
--
-- test-gate-step-prefix-allocation.lua — a gate-step prefix the integrate took is
-- reallocated at land time, so two lands that chose one prefix both land. Scratch
-- repositories; the land is the integrate (merge) then allocate-gate-step-prefix.lua
-- --base <tip> --commit. Arm 9 EXECUTES the land tool's own block against a stub allocator: a
-- grep for the call passed for a commented-out one. Ported from the .sh (2375-ch7i).
--
-- Verdict: PASS: gate-step-prefix-allocation <n>/<n> (1162-qbrx) (the litmus reads it), then
--          ok:gate-step-prefix-allocation:<n> | violation:gate-step-prefix-allocation:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("gate-step-prefix-allocation")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local ALLOC, LAND, STEPS = "scripts/lua/allocate-gate-step-prefix.lua", "scripts/land-on-platform-branch.sh", "scripts/gate-steps.d/"
if not fs.exists(ALLOC) then T:refuse("absent", ALLOC) end
local PLAN = fixture.plan_binary()
if not PLAN then T:refuse("no-plan-binary", "the allocator is Lua; no plan binary runs here") end
local UNSET = { "TILLANDSIAS_*", "GIT_*" }
local R -- the current scratch repository
local function G(...)
    local a = { "git", "-C", R.abs, ... }
    a.env_unset = UNSET
    return T:must(a)
end
local function git(...)
    local a = { "git", "-C", R.abs, ... }
    a.env_unset = UNSET
    return text.trim(T:run(a).stdout or "")
end
local function write(name, body) fs.write(R.rel .. "/" .. STEPS .. name, body) end
local function step(name) write(name, ('STEP_DESC="%s"\nSTEP_SCRIPT="scripts/test-%s.sh"\n'):format(name, name)) end
local function commit(m) G("add", "-A"); G("commit", "-qm", m) end
local function branch(name, files, at)
    if at then G("checkout", "-q", "-b", name, at) else G("checkout", "-q", "-b", name) end
    for _, f in ipairs(files) do step(f) end
    commit(name .. " adds steps")
end
local function repo(tag, ...)
    R = T:git_repo(tag)
    G("config", "core.autocrlf", "false")
    fs.mkdir(R.rel .. "/" .. STEPS)
    for _, p in ipairs{ ... } do write(p .. "-base-" .. p .. ".step", 'STEP_SCRIPT="scripts/test-base-' .. p .. '.sh"\n') end
    commit("baseline")
end
local ENV = {} -- what the caller's environment adds to one run
local function alloc(...)
    local a = { PLAN, "script", "run", ROOT .. "/" .. ALLOC, "--", ... }
    a.cwd, a.env_unset, a.env = R.abs, UNSET, { PWD = R.abs }
    for k, v in pairs(ENV) do a.env[k] = v end
    local r = T:run(a)
    local l = text.lines(text.trim(r.stdout or ""))
    return l[#l] or "", r.code, r.stdout or "", r.stderr or ""
end
local function has(n) return fs.exists(R.rel .. "/" .. STEPS .. n) end
local function names()
    local t = fs.list(R.rel .. "/" .. STEPS); local o = {}
    for _, e in ipairs(t) do o[#o + 1] = type(e) == "table" and e.name or e:match("[^/]+$") end
    table.sort(o); return o
end
local function dups()
    local seen, d = {}, {}
    for _, n in ipairs(names()) do local p = n:match("^(%d+)%-"); if p then if seen[p] then d[#d + 1] = p end; seen[p] = true end end
    return table.concat(d, " ")
end
local function head() return git("rev-parse", "HEAD") end
local function clean() return git("status", "--porcelain") == "" end
local function afforded(e) return e:find("  why: %S") and e:find("  remedy: %S") end
local function ls() return table.concat(names(), " ") end

repo("r1", "010", "270", "290")
local base0 = head()
branch("hostA", { "280-1111-aaaa.step" })
G("checkout", "-q", "main"); G("merge", "-q", "--no-edit", "hostA")
branch("hostB", { "280-2222-bbbb.step" }, base0)
G("merge", "-q", "--no-edit", "main")
T:arm("1 PRE-FIX CONTROL the integrated tree carries a shared prefix", dups() == "280", dups())
local h = head()
local o, rc, _, err = alloc("--base", "main", "--commit")
T:arm("1 the second land's step moves 280 to 285, the midpoint", o == "ok:gate-step-prefix:reallocated:1" and has("285-2222-bbbb.step") and not has("280-2222-bbbb.step"), o .. " " .. ls() .. err)
T:arm("1 the first land's 280 is untouched", has("280-1111-aaaa.step"), ls())
T:arm("1 the rename is committed, naming 1162-qbrx, and the tree is clean", head() ~= h and git("log", "-1", "--format=%s"):find("1162-qbrx", 1, true) and clean(), git("status", "--porcelain"))
T:arm("1 no two steps share a prefix afterwards", dups() == "", dups())

repo("r2", "280", "285", "290")
branch("hostC", { "285-3333-cccc.step" })
o = alloc("--base", "main", "--commit")
T:arm("2 NEGATIVE an explicit ordering is kept: 285 lands at 287", o == "ok:gate-step-prefix:reallocated:1"
    and ls():find("280%-%S+ 285%-%S+ 287%-3333%-cccc%.step 290%-"), o .. " " .. ls())

repo("r3", "010", "020")
branch("hostD", { "030-4444-dddd.step" })
h = head(); local tree = git("write-tree")
o = alloc("--base", "main", "--commit")
T:arm("3 no collision: no rename, no commit, tree unchanged", o == "ok:gate-step-prefix:no-collision" and head() == h and git("write-tree") == tree, o)

repo("r4", "300", "301", "302", "303", "304", "305", "306", "307", "308", "309", "310")
branch("hostE", { "300-5555-eeee.step" })
h = head()
o, rc, _, err = alloc("--base", "main", "--commit")
T:arm("4 no gap: refused with why and remedy, nothing renamed or staged", rc == 1 and afforded(err) and o == "refused:gate-step-prefix:no-gap:scripts/gate-steps.d/300-5555-eeee.step"
    and head() == h and has("300-5555-eeee.step") and clean(), tostring(rc) .. " " .. o)

repo("r5", "100", "120")
branch("hostF", { "110-6666-ffff.step", "110-7777-gggg.step" })
o = alloc("--base", "main", "--commit")
T:arm("5 of two added files at 110 the first stays and the second moves to 115", o == "ok:gate-step-prefix:reallocated:1" and has("110-6666-ffff.step") and has("115-7777-gggg.step"), o .. " " .. ls())
local function two_at_110(tag)
    repo(tag, "110", "120")
    branch("hostH", { "110-8888-aaaa.step", "110-9999-bbbb.step" })
end
two_at_110("r5b")
o = alloc("--base", "main", "--commit")
T:arm("5 two colliding with a remote 110 move to 115 and 116", o == "ok:gate-step-prefix:reallocated:2" and has("115-8888-aaaa.step") and has("116-9999-bbbb.step") and dups() == "", o .. " " .. ls())

repo("r5c", "110", "114")
branch("hostN", { "110-a.step", "110-b.step", "110-c.step" })
ENV = { TILLANDSIAS_REPO_ROOT = ROOT }
o = alloc("--base", "main", "--commit"); ENV = {}
T:arm("5 three colliding at 110 below 114 take 112, 113, then 111, in the caller's checkout whatever TILLANDSIAS_REPO_ROOT says",
    o == "ok:gate-step-prefix:reallocated:3" and has("112-a.step") and has("113-b.step") and has("111-c.step"), o .. " " .. ls())
two_at_110("r6")
h = head()
local dry, real
local function plan(s) local t = {}; for _, l in ipairs(text.lines(s)) do if l:find("^gate%-step%-prefix:") then t[#t + 1] = l end end; return table.concat(t, "\n") end
o, _, dry = alloc("--base", "main", "--dry-run")
T:arm("6 --dry-run names 115 and 116 and moves nothing", o == "ok:gate-step-prefix:dry-run:2" and dry:find("110-8888-aaaa.step -> 115-8888-aaaa.step", 1, true)
    and dry:find("110-9999-bbbb.step -> 116-9999-bbbb.step", 1, true) and head() == h and clean(), dry)
_, _, real = alloc("--base", "main", "--commit")
T:arm("6 --commit performs exactly that plan", plan(dry) ~= "" and plan(real) == plan(dry), plan(dry) .. " / " .. plan(real))

for _, f in ipairs{ "--base", "--exclude" } do
    o, rc = alloc(f)
    T:arm("7 " .. f .. " with no ref is refused with exit 2", rc == 2 and o == "refused:gate-step-prefix:usage:" .. f .. " <ref> is required", tostring(rc) .. " " .. o)
end
o, rc = alloc("--bogus")
T:arm("7 an unknown flag is refused with exit 2", rc == 2 and o == "refused:gate-step-prefix:usage:--bogus", tostring(rc) .. " " .. o)
repo("r7", "010", "020")
branch("hostI", { "020-1212-iiii.step" })
G("checkout", "-q", "main"); step("030-base-030.step"); commit("remote moves on"); G("checkout", "-q", "hostI")
o, rc = alloc("--base", "main", "--commit")
T:arm("7 a --base that is not an ancestor is refused", rc == 2 and o:find("refused:gate-step-prefix:usage:main is not an ancestor", 1, true) == 1 and has("020-1212-iiii.step"), tostring(rc) .. " " .. o)
repo("r7c", "990", "999")
branch("hostJ", { "999-1313-jjjj.step" })
o, rc, _, err = alloc("--base", "main", "--commit")
T:arm("7 a 999 that would widen to 1000 is refused with why and remedy, tree untouched", rc == 1 and afforded(err) and o == "refused:gate-step-prefix:overflow:scripts/gate-steps.d/999-1313-jjjj.step"
    and has("999-1313-jjjj.step") and clean(), tostring(rc) .. " " .. o)
repo("r7d", "010", "020")
write("zzz-common.step", 'STEP_SCRIPT="scripts/test-common.sh"\n'); commit("a non-numeric step, last in the tree")
branch("hostK", { "030-1414-kkkk.step" })
o, rc = alloc("--base", "main", "--commit")
T:arm("7 a non-numeric step last in the tree still yields a verdict", rc == 0 and o == "ok:gate-step-prefix:no-collision", tostring(rc) .. " " .. o)

repo("r8", "100", "200")
G("branch", "-q", "-m", "main", "linux-next")
branch("windows-next", { "150-windows-local.step" })
G("checkout", "-q", "linux-next"); step("150-1177-linux.step"); commit("trunk lands a step at 150")
G("update-ref", "refs/remotes/origin/linux-next", "linux-next"); G("update-ref", "refs/remotes/origin/windows-next", "windows-next")
G("checkout", "-q", "windows-next"); fs.write(R.rel .. "/note.txt", "unrelated\n"); commit("an unrelated change")
G("merge", "-q", "--no-edit", "origin/linux-next")
h = head()
local ctrl = alloc("--base", "origin/windows-next", "--dry-run")
o = alloc("--base", "origin/windows-next", "--exclude", "origin/linux-next", "--commit")
T:arm("8 a platform branch never renames trunk's step (without --exclude it would)", ctrl == "ok:gate-step-prefix:dry-run:1" and o == "ok:gate-step-prefix:no-collision"
    and head() == h and has("150-1177-linux.step") and has("150-windows-local.step"), ctrl .. " " .. o .. " " .. ls())

-- 2923-jmxm: git pairs an added step with a similar one the push deletes and
-- reports a rename, so a list built from its "added" files missed this one.
repo("r10", "100")
local SAME = 'STEP_DESC="the same long description"\nSTEP_SCRIPT="scripts/test-same.sh"\nSTEP_OK="ok"\nSTEP_ERROR="it broke"\n'
write("280-taken.step", "unlike the others\n"); write("300-old.step", SAME); commit("two published steps")
G("checkout", "-q", "-b", "hostL"); G("mv", STEPS .. "300-old.step", STEPS .. "280-mine.step"); commit("retire 300, add 280")
T:arm("10 CONTROL git calls the added step a rename", git("diff", "--name-only", "--diff-filter=A", "main", "HEAD") == "" and dups() == "280", dups())
o = alloc("--base", "main", "--commit")
T:arm("10 an added step that git pairs with a deleted one still moves", o == "ok:gate-step-prefix:reallocated:1" and has("280-taken.step") and dups() == "" and clean(), o .. " " .. ls())

two_at_110("r11"); h = head()
G("config", "commit.gpgsign", "true"); G("config", "gpg.program", "false")
o, rc, _, err = alloc("--base", "main", "--commit")
T:arm("11 a commit git refuses: refused with why and remedy, the renames undone", rc == 1 and o == "refused:gate-step-prefix:commit-failed" and afforded(err)
    and head() == h and clean() and has("110-8888-aaaa.step") and has("110-9999-bbbb.step"), tostring(rc) .. " " .. o .. " " .. ls())
G("config", "commit.gpgsign", "false")
o = alloc("--base", "main")
T:arm("11 without --commit the renames are left staged", o == "ok:gate-step-prefix:reallocated:2" and head() == h and has("115-8888-aaaa.step")
    and git("status", "--porcelain"):find("R  scripts/gate%-steps%.d/110%-8888"), o .. " " .. git("status", "--porcelain"))
G("reset", "-q", "--hard", "HEAD")
ENV = { GIT_AUTHOR_NAME = "From Env", GIT_AUTHOR_EMAIL = "env@example.invalid" }
o = alloc("--base", "main", "--commit"); ENV = {}
T:arm("11 the commit carries an author given only in the environment", git("log", "-1", "--format=%an") == "From Env", o .. " " .. git("log", "-1", "--format=%an"))

local call, integ, gate, block, open = nil, nil, nil, {}, false
for i, l in ipairs(text.lines(fs.read(LAND))) do
    if l == "    if [ -f scripts/lua/allocate-gate-step-prefix.lua ]; then" and not call then call = i; open = true end
    if open then block[#block + 1] = l; if l == "    fi" then open = false end end
    if l:find("_integrated=1", 1, true) then integ = i end
    if not gate and l:find("^ *%./build%.sh %-%-check") then gate = i end
end
T:arm("9 the block sits after the integrate and before ./build.sh --check", call and integ and gate and integ < call and call < gate,
    tostring(integ) .. " " .. tostring(call) .. " " .. tostring(gate))
local L = T:scratch("land")
fs.mkdir(L.rel .. "/scripts/lua")
fs.write(L.rel .. "/block.sh", table.concat(block, "\n") .. "\n")
fs.write(L.rel .. "/" .. ALLOC, "-- present, never run: the stub plan binary answers\n")
fs.write(L.rel .. "/scripts/plan-binary-probe.sh", 'resolve_plan_binary() { [ -z "${STUB_NO_PLAN:-}" ] && echo ./plan-stub; }\n')
fs.write(L.rel .. "/plan-stub", '#!/usr/bin/env bash\nprintf \'%s\\n\' "$*" > "$STUB_ARGS"\nprintf \'%s\\n\' "$STUB_OUT"\nexit "${STUB_RC:-0}"\n')
T:must{ "chmod", "+x", L.abs .. "/plan-stub" }
local CALL = "script run " .. ALLOC .. " -- "
local function drive(br, verdict, code, no_plan)
    local r = T:run{ SH, "-s", cwd = L.abs, env_unset = UNSET, stdin = '. ./block.sh\necho block-completed\n',
        env = { STUB_ARGS = L.abs .. "/args", STUB_OUT = verdict, STUB_RC = tostring(code), STUB_NO_PLAN = no_plan or "", ROOT = L.abs, BRANCH = br, TRUNK = "linux-next", attempt = "1" } }
    return text.trim(fs.exists(L.rel .. "/args") and fs.read(L.rel .. "/args") or ""), "\n" .. (r.stdout or "") .. (r.stderr or ""), r.code
end
local a
a, o = drive("osx-next", "ok:gate-step-prefix:no-collision", 0)
T:arm("9 executed: a platform branch passes --exclude, and no-collision prints nothing", #block >= 5 and a == CALL .. "--base origin/osx-next --exclude origin/linux-next --commit"
    and o:find("\nblock-completed\n", 1, true) and not o:find("gate-step-prefix", 1, true), a .. o)
a, o = drive("linux-next", "gate-step-prefix: 280-x.step -> 285-x.step (280 taken by 280-y.step)\nok:gate-step-prefix:reallocated:1", 0)
T:arm("9 executed: trunk has no --exclude, and a rename is echoed with the attempt", a == CALL .. "--base origin/linux-next --commit"
    and o:find("\nland: attempt 1 — gate-step-prefix: 280-x.step -> 285-x.step", 1, true) and o:find("\nblock-completed\n", 1, true), a .. o)
a, o, rc = drive("osx-next", "refused:gate-step-prefix:no-gap:scripts/gate-steps.d/280-x.step", 1)
T:arm("9 executed: a refusing allocator stops the land with exit 8", rc == 8 and o:find("\nrefused:land:gate-step-prefix — refused:gate-step-prefix:no-gap", 1, true)
    and not o:find("\nblock-completed\n", 1, true), tostring(rc) .. o)
a, o, rc = drive("osx-next", "", 0, "1")
T:arm("9 executed: no plan binary stops the land too, named", rc == 8 and o:find("\nrefused:land:gate-step-prefix — could-not-run:gate-step-prefix:no-plan-binary", 1, true)
    and not o:find("\nblock-completed\n", 1, true), tostring(rc) .. o)
if #T.failed == 0 then out.line(("PASS: gate-step-prefix-allocation %d/%d (1162-qbrx)"):format(T.passed, T.passed)) end
T:finish({ ok = function(n) return "ok:gate-step-prefix-allocation:" .. n end })
