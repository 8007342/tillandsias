#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2777-8kch
--
-- test-common-git.lua — common.git keeps git's answer (false) apart from no
-- answer (nil), ignores a decoy GIT_DIR, and calls a push landed only when
-- ls-remote holds the pushed sha. Arm G drives the pilot,
-- check-committable-branch.lua, with no git on PATH.
local fixture = require "common.fixture"
local G = require "common.git"
local T = fixture.new("common-git")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN end
local ID = { "-c", "user.name=t", "-c", "user.email=t@t" }
local function must(args, dir)
    local a = {}
    for _, x in ipairs(ID) do a[#a + 1] = x end
    for _, x in ipairs(args) do a[#a + 1] = x end
    local r = G.run(a, { cwd = dir })
    if r.outcome ~= "ran" then T:refuse("setup:git-" .. args[1]) end
    return text.trim(r.stdout or "")
end

local A, B = T:git_repo(), T:git_repo()
local ahead = must({ "rev-parse", "HEAD" }, A.abs)
must({ "commit", "-q", "--allow-empty", "-m", "decoy" }, B.abs)
local bhead = must({ "rev-parse", "HEAD" }, B.abs)

-- A PREMISE: a raw proc.run with GIT_DIR in its env answers about the decoy.
local raw = proc.run{ argv = { "git", "rev-parse", "HEAD" }, cwd = A.abs, env = { GIT_DIR = B.abs .. "/.git" }, timeout_ms = 20000 }
T:arm("A PREMISE a raw call carrying GIT_DIR answers about the decoy", text.trim(raw.stdout or "") == bhead and ahead ~= bhead,
    "raw=" .. tostring(raw.stdout) .. " a=" .. ahead .. " b=" .. bhead)
local d = G.run({ "rev-parse", "HEAD" }, { cwd = A.abs, env = { GIT_DIR = B.abs .. "/.git" } })
T:arm("B common.git drops the decoy and answers about cwd", text.trim(d.stdout or "") == ahead, "got=" .. tostring(d.stdout))

local r1 = G.rev("HEAD", A.abs)
local r2 = G.rev("refs/heads/no-such-branch", A.abs)
T:arm("C rev answers a sha, and false (git's answer) for a missing ref", r1 == ahead and r2 == false,
    tostring(r1) .. " / " .. tostring(r2))

-- "/" : the scratch kit lives inside the checkout, so any scratch dir is in a repo
local g1 = G.git_dir((A.abs:match("^%a:") or "") .. "/")
T:arm("D git_dir is false outside a repository", g1 == false, tostring(g1))

-- D2: a .git FILE is a repository marker git can reject in its own words. Inside
-- the checkout, so without the file each dir WOULD resolve (to the checkout):
-- false here means git read the file and said "not a repository".
local GF1, GF2 = T:scratch("gitfile-dangling"), T:scratch("gitfile-malformed")
fs.write(GF1.rel .. "/.git", "gitdir: /nonexistent-common-git-fixture")
fs.write(GF2.rel .. "/.git", "this is not a gitfile\n")
local d1, d2 = G.git_dir(GF1.abs), G.git_dir(GF2.abs)
T:arm("D2 git_dir is false for a dangling or malformed .git file (not no-answer)",
    d1 == false and d2 == false, tostring(d1) .. " / " .. tostring(d2))

must({ "checkout", "-q", "--detach" }, A.abs)
local br = G.branch(A.abs)
must({ "checkout", "-q", "-" }, A.abs)
T:arm("E branch is false on a detached HEAD, a name otherwise", br == false and type(G.branch(A.abs)) == "string", tostring(br))

-- F: a bare remote whose pre-receive hook rejects everything.
local R = T:scratch("remote")
must({ "init", "-q", "--bare", R.abs }, ROOT)
fs.write(R.rel .. "/hooks/pre-receive", "#!/bin/sh\necho 'rejected by fixture' >&2\nexit 1\n")
proc.run{ argv = { "chmod", "+x", R.abs .. "/hooks/pre-receive" }, timeout_ms = 10000 }
local p, pwhy = G.push(R.abs, "HEAD", "refs/heads/main", A.abs)
T:arm("F a hook-rejected push is not landed", p ~= nil and p.landed == false and p.rejected ~= nil,
    tostring(pwhy) .. " " .. (p and tostring(p.rejected) or ""))
fs.write(R.rel .. "/hooks/pre-receive", "#!/bin/sh\nexit 0\n")
local q = G.push(R.abs, "HEAD", "refs/heads/main", A.abs)
T:arm("F2 control: the same push with an accepting hook lands", q ~= nil and q.landed == true and q.remote_sha == ahead,
    q and tostring(q.remote_sha) or "nil")

-- G: the pilot, git absent from PATH.
local EMPTY = T:scratch("nogit")
local pg = proc.run{ argv = { PLAN, "script", "run", ROOT .. "/scripts/lua/check-committable-branch.lua" },
    cwd = A.abs, env = { PATH = EMPTY.abs, PWD = A.abs, HOME = A.abs }, timeout_ms = 60000 }
local last = text.trim(((pg.stdout or "") .. "\n"):match("([^\n]*)\n%s*$") or "")
T:arm("G the pilot without git answers could-not-run, never not-a-git-repo",
    pg.code == 3 and last == "could-not-run:committable-branch:git", "rc=" .. tostring(pg.code) .. " out=" .. tostring(pg.stdout))
local pc = proc.run{ argv = { PLAN, "script", "run", ROOT .. "/scripts/lua/check-committable-branch.lua" },
    cwd = A.abs, env = { PWD = A.abs, HOME = A.abs }, timeout_ms = 60000 }
T:arm("G2 control: with git the pilot judges the repository", pc.code ~= 3 and ((pc.stdout or ""):find("ok:branch-", 1, true) ~= nil or (pc.stdout or ""):find("blocked:", 1, true) ~= nil),
    "rc=" .. tostring(pc.code) .. " out=" .. tostring(pc.stdout))

T:finish()
