#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2702-id3t, spec:ci-release
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-stack-ledger-scoped.lua — litmus:stack-ledger-scoped-ratchet.
-- A scratch repo; the ledger check is a stub that answers stale or fresh from
-- a file, so each arm varies only the diff and the ledger's state.
--
-- Usage: tillandsias-plan script run scripts/lua/test-stack-ledger-scoped.lua
-- Verdict: ok:stack-ledger-scoped-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("stack-ledger-scoped-fixture")
local ROOT = fixture.repo_root()
local PLAN = fixture.named_plan_binary() or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN")
if PLAN == nil or PLAN == "" then PLAN = fixture.plan_binary() end

local R = T:git_repo("repo")
local S = T:scratch("stub")
fs.write(S.rel .. "/checker.lua", table.concat({
    'local ok, s = pcall(fs.read, "ledger-state")',
    'if ok and s and s:find("fresh", 1, true) then verdict.emit("ok:stack-ledger:fresh:nodes=1:edges=0", 0) end',
    'if ok and s and s:find("broken", 1, true) then verdict.emit("could-not-run:stack-ledger:stub", 3) end',
    'verdict.emit("violation:stack-ledger:stale", 1)',
}, "\n") .. "\n")

local function git(...) T:must{ "git", "-C", R.abs, ... } end
local function put(path, body)
    local dir = path:match("^(.*)/[^/]+$")
    if dir then fs.mkdir(R.rel .. "/" .. dir) end
    fs.write(R.rel .. "/" .. path, body)
end
put("crates/old/Cargo.toml", "[package]\nname = \"old\"\n")
put("images/web/Containerfile", "FROM scratch\n")
put("README", "base\n")
put("ledger-state", "stale\n")
git("add", "-A"); git("commit", "-q", "-m", "base")
local BASE = text.trim(T:must{ "git", "-C", R.abs, "rev-parse", "HEAD" }.stdout or "")

local function decide(state)
    fs.write(R.rel .. "/ledger-state", state .. "\n")
    local r = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/check-stack-ledger-scoped.lua",
        "--", "--base", BASE,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_PLAN_BIN = PLAN,
            TILLANDSIAS_STACK_LEDGER_CHECKER = S.abs .. "/checker.lua" },
        cwd = R.abs }
    return text.trim(r.stdout or ""), r.code
end
local function reset() git("reset", "-q", "--hard", BASE) end
local function commit(msg) git("add", "-A"); git("commit", "-q", "-m", msg) end

-- 1: a new crate over a stale ledger is refused, and the verdict names the crate
put("crates/relay/Cargo.toml", "[package]\nname = \"relay\"\n"); commit("add crate")
local v, c = decide("stale")
T:arm("a diff adding a crate over a stale ledger is refused (exit 1) naming it",
    c == 1 and v == "refused:stack-ledger-scoped:stale:A:crates/relay/Cargo.toml", v .. " rc=" .. tostring(c))
-- 2: the same diff with a regenerated ledger passes
v, c = decide("fresh")
T:arm("the same diff with a regenerated ledger passes", c == 0 and v:find("^ok:stack%-ledger%-scoped:fresh:1 ") ~= nil, v)
-- 3: a checker that cannot run is could-not-run, never ok
v, c = decide("broken")
T:arm("a ledger check that cannot run is could-not-run (exit 3), never ok",
    c == 3 and v:find("^could%-not%-run:stack%-ledger%-scoped:checker") ~= nil, v .. " rc=" .. tostring(c))
reset()

-- 4: an unrelated diff over a stale ledger keeps the advisory (not refused)
put("README", "changed\n"); put("crates/old/src.rs", "fn main() {}\n"); commit("unrelated")
v, c = decide("stale")
T:arm("an unrelated diff over a stale ledger is not in scope (exit 0)", c == 0 and v == "ok:stack-ledger-scoped:not-in-scope", v)
reset()

-- 5: editing an existing crate's Cargo.toml (a dependency bump) is not in scope
put("crates/old/Cargo.toml", "[package]\nname = \"old\"\n[dependencies]\nx = \"1\"\n"); commit("bump")
v, c = decide("stale")
T:arm("editing an existing Cargo.toml is not in scope (the release refresh covers bumps)",
    c == 0 and v == "ok:stack-ledger-scoped:not-in-scope", v)
reset()

-- 6: removing an image over a stale ledger is refused
git("rm", "-q", "images/web/Containerfile"); git("commit", "-q", "-m", "drop image")
v, c = decide("stale")
T:arm("a diff removing an image over a stale ledger is refused",
    c == 1 and v == "refused:stack-ledger-scoped:stale:D:images/web/Containerfile", v .. " rc=" .. tostring(c))
reset()

T:finish()
