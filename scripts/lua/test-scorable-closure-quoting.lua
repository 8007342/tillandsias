#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1139-ipqt, order:2603-4pve
--
-- test-scorable-closure-quoting.lua — ORDER 1139-ipqt. A closure is judged on
-- WHAT IT NAMES, not on how YAML quoted it. Ported from
-- scripts/test-scorable-closure-quoting.sh (2603-4pve); gate step 225 runs it.
--
-- check-scorable-obligation-added (Lua since 2790-nnae) anchors its patterns to the first
-- character of the closure (scripts/*.sh*, litmus:*, cargo test*). Written as a
-- double-quoted scalar the value began with a quote character, matched nothing,
-- and the row was refused as carrying no scorable obligation, while the same
-- words as a block scalar passed. Measured on lenovinha while filing 1137-dzzu.
--
-- WHY A GUARD rather than a convention: the refusal tells the filer to add a
-- closure naming a litmus or a script. The filer HAS done that. The only moves
-- left are discovering an undocumented quoting rule by trial, or writing
-- `unscoreable:` about a plainly scorable row: recording a falsehood to satisfy
-- a gate (the 994-8r3w failure mode).
--
-- REGIME. Every arm EXECUTES the real guard against a fragment staged in a
-- throwaway detached worktree and reads the verdict it prints; no arm inspects
-- the guard's source. The guard reads the git index, so the worktree isolates
-- it: the caller's index is never staged into. The guard under test is copied
-- in from the WORKING TREE, because `worktree add HEAD` checks out the last
-- commit, and the code under test must be the code being edited.
-- 1592-idmu: TILLANDSIAS_GATE_DIFF_BASE is the gated checkout's frozen base,
-- not this worktree's, so it is unset for every guard run.
--
-- Prints one verdict line: ok:scorable-closure-quoting:5 arms | violation:...
-- Usage: tillandsias-plan script run scripts/lua/test-scorable-closure-quoting.lua

local fixture = require "common.fixture"
local T = fixture.new("scorable-closure-quoting")
local ROOT = fixture.repo_root()
local GUARD = "scripts/lua/check-scorable-obligation-added.lua"  -- Lua since 2790-nnae
local PLAN = fixture.plan_binary()
if PLAN == nil or PLAN == "" then T:refuse("no-plan-binary", "build tillandsias-plan or set TILLANDSIAS_PLAN_BIN") end
local E = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or "" }
local UNSET = { "TILLANDSIAS_GATE_DIFF_BASE", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE" }

local W = T:scratch()
local wt = { rel = W.rel .. "/wt", abs = W.abs .. "/wt" }

-- A run KILLED mid-arm (the preflight door's deadline sends SIGKILL) cannot
-- clean up, and leaves its worktree registered and its scratch dir behind. The
-- next run repairs it (the 677-33be pattern): unregister every worktree of an
-- earlier run of THIS fixture and drop its scratch dir. Safe because gate step
-- 225 is STEP_SERIAL, so no second run of this fixture is ever alive beside us.
local MINE = "scorable-closure-quoting-"
local porc = proc.run{ argv = { "git", "-C", ROOT, "worktree", "list", "--porcelain" }, env = E, env_unset = UNSET }
for _, l in ipairs(text.lines(porc.stdout or "")) do
    local path, leaf = l:match("^worktree (.*/target/plan%-scratch/(" .. MINE:gsub("%-", "%%-") .. "[^/]+)/wt)$")
    if path and leaf ~= W.leaf then
        proc.run{ argv = { "git", "-C", ROOT, "worktree", "remove", "--force", path }, env = E, env_unset = UNSET }
    end
end
-- scratch.list, not fs.list: fs honours .gitignore, and target/ is ignored.
local _, leaves = scratch.list(".")
for _, leaf in ipairs(leaves or {}) do
    if leaf:sub(1, #MINE) == MINE and leaf ~= W.leaf then scratch.rm(leaf) end
end

-- The worktree is registered in the checkout's .git, so every exit (pass, fail
-- or refusal) must unregister it, not only delete its directory.
local base_cleanup = T.cleanup
local wt_added = false
function T:cleanup()
    if wt_added then
        proc.run{ argv = { "git", "-C", ROOT, "worktree", "remove", "--force", wt.abs }, env = E, env_unset = UNSET }
        wt_added = false
    end
    base_cleanup(self)
end

T:must{ "git", "-C", ROOT, "worktree", "add", "--detach", "-q", wt.abs, "HEAD", env = E, env_unset = UNSET }
wt_added = true
local guard_src = fs.read(GUARD)
if not guard_src then T:refuse("no-guard", GUARD .. " is missing") end
fs.write(wt.rel .. "/" .. GUARD, guard_src)

-- Stage a one-packet fragment carrying that exact closure line, run the guard,
-- unstage and remove the fragment, and return the guard's whole output.
local seq = 0
local function verdict(closure_line)
    seq = seq + 1
    local frag = "plan/index.d/" .. os.date("!%Y%m%dt%H%M%Sz") .. "-" .. seq .. "-9999-zzzz-quoting-probe.yaml"
    fs.mkdir(wt.rel .. "/plan/index.d")
    fs.write(wt.rel .. "/" .. frag, table.concat({
        "packets:",
        "  - packet_id: probe-closure-quoting-" .. seq,
        "    order: 9999-zzzz",
        "    status: ready",
        "    title: probe row for the 1139-ipqt fixture",
        closure_line,
    }, "\n") .. "\n")
    T:run{ "git", "-C", wt.abs, "add", frag, env = E, env_unset = UNSET }
    local r = T:run{ PLAN, "script", "run", GUARD, cwd = wt.abs, env = E, env_unset = UNSET, timeout_ms = 300000 }
    -- -f drops it from the index AND the worktree: the runner has no fs delete.
    T:run{ "git", "-C", wt.abs, "rm", "-q", "-f", frag, env = E, env_unset = UNSET }
    return (r.stdout or "") .. (r.stderr or "")
end
local function starts(out, prefix)
    for _, l in ipairs(text.lines(out)) do
        if l:sub(1, #prefix) == prefix then return true end
    end
    return false
end
local function first(out) return (text.lines(out)[1] or "") end

-- A script error must not strand the worktree registration: the arms run under
-- pcall, and any error is cleaned up first and then raised.
local arms_ok, arms_err = pcall(function()
-- ARM 1: THE MEASURED REFUSAL, now a pass: 1137-dzzu's closure verbatim, in the
-- double-quoted form the guard refused.
local v = verdict('    verifiable_closure: "scripts/test-gate-step-skip-exit.sh passes (10/10 on lenovinha)"')
T:arm("a double-quoted closure naming a script is accepted, the refusal that provoked this row",
    starts(v, "ok:scorable-obligations"), first(v))

-- ARM 2: the form that always worked still works. A blanket strip of leading
-- punctuation could break it, and nothing else would notice.
v = verdict("    verifiable_closure: scripts/test-gate-step-skip-exit.sh passes")
T:arm("an unquoted closure is still accepted, the fix did not trade one form for another",
    starts(v, "ok:scorable-obligations"), first(v))

-- ARM 3: single quotes, the other YAML scalar style.
v = verdict("    verifiable_closure: 'scripts/test-gate-step-skip-exit.sh passes'")
T:arm("a single-quoted closure is accepted, both YAML scalar styles judged alike",
    starts(v, "ok:scorable-obligations"), first(v))

-- ARM 4: NEGATIVE CONTROL. An empty quoted scalar is SILENCE, which this gate
-- exists to refuse. If unquoting turned "" into a pass, every row could satisfy
-- the gate by naming nothing at all, in quotes.
v = verdict('    verifiable_closure: ""')
T:arm("NEGATIVE CONTROL: an empty quoted closure still refuses, unquoting cannot launder silence into a pass",
    starts(v, "violation:scorable-obligation-missing"), first(v))

-- ARM 5: SECOND NEGATIVE CONTROL. Quoted prose names nothing mechanical and
-- must still refuse, or arm 1 is indistinguishable from "any quoted string passes".
v = verdict('    verifiable_closure: "we will know it works when the operator is happy"')
T:arm("NEGATIVE CONTROL: quoted PROSE still refuses, unquoting exposes the value to the patterns",
    starts(v, "violation:scorable-obligation-missing"), first(v))

end)
if not arms_ok then
    T:cleanup()
    error(arms_err, 0)
end

T:finish()
