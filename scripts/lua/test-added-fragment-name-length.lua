-- @env PATH HOME
-- @trace order:2452-lpth, spec:ci-release
--
-- test-added-fragment-name-length.lua — check-added-fragments-parse.lua refuses
-- a NEW fragment whose repo-relative path is over 120 characters, and only a new
-- one. Windows stops a path at 260, so a 156-character name failed
-- `git worktree add` with "Filename too long" on doris. Fragments are never
-- renamed, so the long names already on trunk must keep passing.
--
--   1 LONG      121 characters, not yet committed: refused, file and length named
--   2 COMMITTED the same name, committed on the branch: refused
--   3 BOUND     120 characters passes
--   4 OLD       a long name the base carries may still be edited
--   5 FOLDED    a long name the base has since folded away is not this branch's
--
-- Usage: tillandsias-plan script run scripts/lua/test-added-fragment-name-length.lua
-- Verdict: ok:added-fragment-name-length:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("added-fragment-name-length")
local PLAN = fixture.plan_binary()
if not PLAN or PLAN == "" then T:skip("no-plan-binary") end
local CHECK = "scripts/lua/check-added-fragments-parse.lua"
local BODY = 'events:\n  - packet_id: p\n    event:\n      type: note\n      ts: "2026-08-12T15:31:54Z"\n      summary: s\n'

local R = T:git_repo()
local function git(...) return T:must{ "git", "-C", R.abs, ... } end
local function named(n) -- a fragment path of exactly n characters
    local head, tail = "plan/index.d/20260920t071500z-1295-c4tn-", ".yaml"
    return head .. ("x"):rep(n - #head - #tail) .. tail
end
local function check()
    local r = T:run{ PLAN, "script", "run", CHECK, cwd = R.abs, env = { PATH = env.get("PATH"), HOME = env.get("HOME"),
        TILLANDSIAS_FRAGMENT_PARSE_BASE = "trunk", TILLANDSIAS_SCRIPT_RUNNER_BIN = PLAN } }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local REFUSED = "violation:added-fragment-name-too-long:1"

fs.mkdir(R.rel .. "/plan/index.d")
fs.mkdir(R.rel .. "/scripts/lua")
fs.write(R.rel .. "/" .. CHECK, fs.read(CHECK))
git("add", "-A"); git("commit", "-q", "-m", "gate"); git("branch", "trunk")

local long, edge = named(121), named(120)
fs.write(R.rel .. "/" .. long, BODY)
local rc, o = check()
T:arm("1 LONG a new 121-character name is refused, with the file and its length",
    rc == 1 and text.contains(o, REFUSED) and text.contains(o, long) and text.contains(o, "121"), tostring(rc) .. " " .. o)
git("add", "-A"); git("commit", "-q", "-m", "long")
rc, o = check()
T:arm("2 COMMITTED the same name committed on the branch is refused", rc == 1 and text.contains(o, REFUSED), tostring(rc) .. " " .. o)
git("reset", "-q", "--hard", "trunk")
fs.mkdir(R.rel .. "/plan/index.d")
fs.write(R.rel .. "/" .. edge, BODY)
rc, o = check()
T:arm("3 BOUND a 120-character name passes", #edge == 120 and rc == 0 and text.contains(o, "ok:added-fragments-parse:1 checked"),
    tostring(rc) .. " " .. o)
git("reset", "-q", "--hard", "trunk"); git("clean", "-fdq")

fs.mkdir(R.rel .. "/plan/index.d")
fs.write(R.rel .. "/" .. long, BODY)
git("add", "-A"); git("commit", "-q", "-m", "an old long name"); git("branch", "-f", "trunk")
fs.write(R.rel .. "/" .. long, BODY .. "# edited\n")
rc, o = check()
T:arm("4 OLD a long name the base carries may be edited", rc == 0 and text.contains(o, "ok:added-fragments-parse:1 checked"),
    tostring(rc) .. " " .. o)
git("reset", "-q", "--hard")
git("checkout", "-q", "-b", "fold"); git("rm", "-q", long); git("commit", "-q", "-m", "fold")
git("branch", "-f", "trunk"); git("checkout", "-q", "main")
rc, o = check()
T:arm("5 FOLDED a long name the base folded away since is not this branch's", rc == 0
    and text.contains(o, "ok:added-fragments-parse:1 checked"), tostring(rc) .. " " .. o)
T:finish()
