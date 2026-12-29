#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:litmus-framework, spec:versioning, order:2386-lrg1, order:2766-sk43
-- @env PATH HOME TMPDIR
--
-- test-litmus-tracked-file-kill-safety.lua — fixture for order 677-33be: a test that mutates
-- TRACKED files must not leave them poisoned under ANY exit, including the SIGKILL it cannot
-- catch, and must repair a previous run's damage.
--
-- On 2026-08-11 a killed litmus sweep left `0.0.0-test-retag` in VERSION; release-preflight then
-- refused every push on that host with `blocked:version-not-monotonic`.
--
-- 2766-sk43: THE SUBJECT IS NOW scripts/lua/test-image-build-convergence.lua. The deleted .sh
-- met this with two layers, a signal trap and a sentinel repair, and cases 1-2 used to drive a
-- victim built from the .sh's own guard text. Lua cannot trap a signal, and it does not need
-- to: since 2733-qi9z every write lands in a throwaway worktree, so the live VERSION is never
-- poisoned in the first place. The cases now test THAT, by killing a real run of the Lua:
--
--   0  the Lua writes VERSION only inside its throwaway worktree, and keeps the sentinel repair
--   1  SIGKILL mid-run (uncatchable; the harder case than the old SIGTERM) leaves the live
--      VERSION byte-identical and the checkout clean
--   2  a live VERSION poisoned by an OLD .sh run is repaired by the next Lua run
--   3  the sweep: no other script redirects into a tracked path unguarded
--
-- Cases 1-2 run against a scratch worktree of HEAD standing in for the live checkout
-- (TILLANDSIAS_REPO_ROOT), so this fixture never touches the real VERSION either.
--
-- GRAMMAR ok:litmus-tracked-file-kill-safety:<n> arms | violation:litmus-tracked-file-kill-safety:<n>-failed
local fixture = require "common.fixture"
local T = fixture.new("litmus-tracked-file-kill-safety")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN end
local SENTINEL = "0.0.0-test-retag"
local CONV = "scripts/lua/test-image-build-convergence.lua"
if not fs.exists(CONV) then T:refuse("subject-missing", CONV) end
local conv = fs.read(CONV)
local function sleep(s) proc.run{ argv = { "/bin/sleep", s }, timeout_ms = 10000 } end

-- case 0: every VERSION write in the subject targets the throwaway worktree (WT)
local writes, outside = 0, {}
for _, l in ipairs(text.lines(conv)) do
    -- spelled in two halves: check-checkout-writers scans fixture source for the
    -- literal call, and would read this SEARCH STRING as a write to the checkout
    if l:find("fs" .. ".write(", 1, true) and l:find("VERSION", 1, true) then
        writes = writes + 1
        if not l:find("WT", 1, true) then outside[#outside + 1] = text.trim(l) end
    end
end
T:arm("case 0 the Lua writes VERSION only in its throwaway worktree, and keeps the sentinel repair",
    writes >= 1 and #outside == 0 and text.contains(conv, 'git("checkout", "--", "VERSION")'),
    "VERSION writes=" .. writes .. " outside WT: " .. table.concat(outside, " | "))

-- a scratch worktree of HEAD standing in for the live checkout
local W = T:scratch("live")
local LIVE = W.abs .. "/wt"
T:must{ "git", "-C", ROOT, "worktree", "add", "-q", "--detach", LIVE, "HEAD" }
-- the subject from THIS checkout (it may be uncommitted here), rooted in LIVE
local function run_args() return { PLAN, "script", "run", ROOT .. "/" .. CONV, "--", "proxy" } end
local function lenv() return { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or W.abs,
    TMPDIR = env.get("TMPDIR"), LITMUS_PODMAN_MODE = "fake", TILLANDSIAS_REPO_ROOT = LIVE, TILLANDSIAS_PLAN_BIN = PLAN } end
local ORIG = fs.read(W.rel .. "/wt/VERSION") or ""
local function live_version() return fs.read(W.rel .. "/wt/VERSION") or "" end
local function live_clean() return text.trim(T:run{ "git", "-C", LIVE, "status", "--porcelain" }.stdout or "") == "" end
local function inner_worktrees()
    local n = 0
    for _, l in ipairs(text.lines(T:run{ "git", "-C", ROOT, "worktree", "list" }.stdout or "")) do
        if l:find("image-build-convergence-", 1, true) then n = n + 1 end
    end
    return n
end

-- case 1
do
    local before = inner_worktrees()
    local h = proc.spawn{ argv = run_args(), cwd = LIVE, env = lenv(), timeout_ms = 120000 }
    local reached = false
    for _ = 1, 150 do
        if inner_worktrees() > before then reached = true; break end
        sleep("0.1")
    end
    if reached then sleep("0.5") end
    h:kill()
    h:wait()
    T:run{ "git", "-C", ROOT, "worktree", "prune" }
    T:arm("case 1 PREMISE the run was killed mid-sequence (its throwaway worktree existed)", reached,
        "the subject never created its worktree within 15 s")
    T:arm("case 1 SIGKILL mid-run leaves the live VERSION byte-identical and the checkout clean",
        live_version() == ORIG and live_clean(), "VERSION=" .. live_version() .. " clean=" .. tostring(live_clean()))
end

-- case 2
do
    fs.write(W.rel .. "/wt/VERSION", SENTINEL .. "\n")
    local spec = run_args()
    spec.cwd, spec.env, spec.timeout_ms = LIVE, lenv(), 300000
    local r = T:run(spec)
    T:arm("case 2 a live VERSION poisoned by an old run is repaired by the next run",
        live_version() == ORIG, "VERSION after the repairing run: " .. live_version() .. " rc=" .. tostring(r.code))
end
T:run{ "git", "-C", ROOT, "worktree", "remove", "--force", LIVE }
T:run{ "git", "-C", ROOT, "worktree", "prune" }

-- case 3
do
    local r = T:run{ "grep", "-rnE", [==[>[[:space:]]*"\$(ROOT|REPO_ROOT)"/(VERSION|Cargo\.toml|Cargo\.lock)]==],
        ROOT .. "/scripts" }
    local off = {}
    for _, l in ipairs(text.lines(r.stdout or "")) do
        if l ~= ""
            and not text.contains(l, "test-litmus-tracked-file-kill-safety.sh") then off[#off + 1] = l end
    end
    T:arm("case 3 no unguarded tracked-file mutators in scripts/", #off == 0, table.concat(off, "\n"))
end

T:finish()
