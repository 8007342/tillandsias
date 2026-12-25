#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:741-3y48, order:743-rhr4, order:743-yej2, order:2761-h4fg, spec:meta-orchestration
-- @env PATH
--
-- test-forge-findings-persisted.lua — the scenarios scripts/check-forge-
-- findings-persisted.sh ran in its own `fixture` mode, now run against
-- check-forge-findings-persisted.lua AND the pre-port .sh side by side (the .sh
-- read from git: the live file while it exists, else the parent of the commit
-- that deleted it). Each step builds real git state — a scratch repo with a
-- real bare remote — because the guard's whole point is seeing what
-- `git status` cannot. Every step requires the expected verdict and exit from
-- the Lua, and the same line and exit from the .sh.
--
-- Steps, in order on one repo (each mutates the last):
--   1 NEGATIVE CONTROL a clean cycle is silent: ok:no-findings
--   2 an uncommitted finding fails loud: unpersisted:uncommitted
--   3 committed but unpushed fails loud (what git status calls clean)
--   4 pushed passes; 5 with --since it says ok:findings-persisted
--   6 743-rhr4 a surface the first version did not enumerate is caught; 7 passes once pushed
--   8 743-yej2 an upstream pointing at a LOCAL branch is not trusted; 9 passes once restored
--  10 a poisoned upstream with no remote counterpart refuses: no-remote-tracking
--  11 a detached HEAD carrying a committed finding refuses
--  12 a project with no plan/ has no findings
--  13 a remote-less repo with a finding commit skips: skip:no-remote
--  14 a usage error exits 2 on both (the Lua's refused:usage is its named difference)
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-findings-persisted.lua
-- Verdict: ok:forge-findings-persisted-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("forge-findings-persisted-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local SH = fixture.which("bash")
if not SH then T:skip("no-bash (the pre-port .sh is bash)") end
local LUA = ROOT .. "/scripts/lua/check-forge-findings-persisted.lua"
local SH_REL = "scripts/check-forge-findings-persisted.sh"

local old_src, old_from = nil, "worktree"
if fs.exists(SH_REL) then old_src = fs.read(SH_REL) else
    local del = text.trim(T:run{ "git", "log", "-1", "--format=%H", "--diff-filter=D", "--", SH_REL, cwd = ROOT }.stdout or "")
    if del == "" then T:skip("no .sh and no commit deleting it (shallow clone?)") end
    local r = T:run{ "git", "show", del .. "^:" .. SH_REL, cwd = ROOT }
    if r.code ~= 0 then T:skip("cannot read " .. SH_REL .. " at " .. del:sub(1, 9) .. "^") end
    old_src, old_from = r.stdout, del:sub(1, 9) .. "^"
end

local W = T:scratch("findings")
fs.write(W.rel .. "/old.sh", old_src)
local REPO, REMOTE = W.abs .. "/repo", W.abs .. "/remote"
local ENV = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, GIT_CONFIG_NOSYSTEM = "1",
    GIT_AUTHOR_NAME = "fixture", GIT_AUTHOR_EMAIL = "fixture@localhost",
    GIT_COMMITTER_NAME = "fixture", GIT_COMMITTER_EMAIL = "fixture@localhost" }
local function g(...)
    local spec = { "git", ... }
    spec.cwd, spec.env, spec.timeout_ms = REPO, ENV, 60000
    local r = T:run(spec)
    if r.code ~= 0 then T:refuse("setup-failed", "git " .. table.concat({ ... }, " ") .. ": " .. tostring(r.stderr)) end
    return r
end

T:run{ "git", "init", "-q", "-b", "linux-next", REPO, env = ENV }
T:run{ "git", "init", "-q", "--bare", REMOTE, env = ENV }
fs.mkdir(W.rel .. "/repo/plan"); fs.mkdir(W.rel .. "/repo/plan/index.d")
fs.write(W.rel .. "/repo/plan/index.d/base.yaml", "packets: []\n")
g("add", "-A"); g("commit", "-qm", "base")
g("remote", "add", "origin", REMOTE); g("push", "-q", "origin", "linux-next")
g("branch", "--set-upstream-to=origin/linux-next", "-q")

local function both(extra)
    local s = { SH, W.abs .. "/old.sh" }
    local l = { PLAN, "script", "run", LUA }
    if extra then l[#l + 1] = "--"; for _, a in ipairs(extra) do s[#s + 1] = a; l[#l + 1] = a end end
    local e = {}
    for k, v in pairs(ENV) do e[k] = v end
    e.TILLANDSIAS_REPO_ROOT = REPO
    s.cwd, s.env, s.timeout_ms = REPO, e, 60000
    l.cwd, l.env, l.timeout_ms = REPO, e, 60000
    local a, b = T:run(s), T:run(l)
    return { code = a.code, out = text.trim(a.stdout or "") }, { code = b.code, out = text.trim(b.stdout or "") }
end
local n = 0
local function step(name, want, rc, extra)
    n = n + 1
    local a, b = both(extra)
    T:arm(n .. " " .. name .. ": " .. want, b.out == want and b.code == rc, "lua rc=" .. tostring(b.code) .. " out=" .. b.out)
    T:arm(n .. " " .. name .. " (parity with the .sh at " .. old_from .. ")", a.out == b.out and a.code == b.code,
        "sh rc=" .. tostring(a.code) .. " [" .. a.out .. "] | lua rc=" .. tostring(b.code) .. " [" .. b.out .. "]")
end
local function put(rel, body) fs.write(W.rel .. "/repo/" .. rel, body) end

step("NEGATIVE CONTROL a clean cycle is silent", "ok:no-findings", 0)
put("plan/index.d/finding.yaml", "packets: [{packet_id: fixture-finding}]\n")
step("an uncommitted finding fails loud", "unpersisted:uncommitted", 1)
g("add", "plan/index.d/finding.yaml"); g("commit", "-qm", "file a finding")
step("committed but unpushed fails loud", "unpersisted:unpushed", 1)
g("push", "-q", "origin", "linux-next")
step("a pushed finding passes", "ok:no-findings", 0)
step("a pushed finding with --since reports persisted", "ok:findings-persisted", 0, { "--since", "HEAD~1" })

fs.mkdir(W.rel .. "/repo/plan/forge-improvements"); fs.mkdir(W.rel .. "/repo/plan/forge-improvements/proposals")
put("plan/forge-improvements/proposals/x.md", "# proposal\n")
g("add", "-A"); g("commit", "-qm", "file a proposal")
step("743-rhr4 an unenumerated surface is caught", "unpersisted:unpushed", 1)
g("push", "-q", "origin", "linux-next")
step("743-rhr4 and passes once pushed", "ok:no-findings", 0)

put("plan/forge-improvements/proposals/y.md", "# proposal 2\n")
g("add", "-A"); g("commit", "-qm", "second proposal"); g("branch", "-f", "decoy", "HEAD")
g("branch", "--set-upstream-to=decoy", "-q")
step("743-yej2 a local-branch upstream is not trusted", "unpersisted:unpushed", 1)
g("branch", "--set-upstream-to=origin/linux-next", "-q"); g("push", "-q", "origin", "linux-next")
step("743-yej2 and passes once a remote-tracking upstream is restored", "ok:no-findings", 0)

put("plan/forge-improvements/proposals/w.md", "# proposal on an unpublished branch\n")
g("checkout", "-q", "-b", "never-pushed"); g("add", "-A"); g("commit", "-qm", "unpublished finding")
g("branch", "--set-upstream-to=decoy", "-q")
step("743-yej2 a poisoned upstream with no remote counterpart refuses", "unpersisted:no-remote-tracking", 1)
g("checkout", "-q", "linux-next")

put("plan/forge-improvements/proposals/z.md", "# proposal 3\n")
g("checkout", "-q", "--detach", "HEAD"); g("add", "-A"); g("commit", "-qm", "detached proposal")
step("743-yej2 a detached HEAD with a committed finding refuses", "unpersisted:no-remote-tracking", 1)
g("checkout", "-q", "linux-next")

g("remote", "remove", "origin")
step("a remote-less repo with nothing remote-tracking skips", "skip:no-remote", 3)

T:run{ "rm", "-rf", REPO .. "/plan" }
step("a project with no plan/ has no findings", "ok:no-findings", 0)

-- 14: usage. Same exit; the .sh's stdout was empty, the Lua's is refused:usage.
local a, b = both({ "--bogus" })
n = n + 1
T:arm(n .. " a usage error exits 2 on both (the Lua names it refused:usage)",
    a.code == 2 and b.code == 2 and a.out == "" and b.out == "refused:usage",
    "sh rc=" .. tostring(a.code) .. " [" .. a.out .. "] | lua rc=" .. tostring(b.code) .. " [" .. b.out .. "]")

T:finish()
