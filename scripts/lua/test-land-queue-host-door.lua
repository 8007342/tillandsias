#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2118-tpmy, spec:ci-release
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-land-queue-host-door.lua — litmus:land-queue-host-door-names-its-cause.
-- Operator 2026-11-20 (P11): the landing queue asks scripts/lua/land-queue-host-door.lua
-- before every candidate, and a host problem is could-not-run:host:<cause> —
-- never an eviction. Each cause is forced through the door's own seams
-- (floors, meminfo, the dirs df reads, the checkout root), and one arm per
-- cause asserts its token and exit code 3; the healthy host answers ok (0).
--
-- Usage: tillandsias-plan script run scripts/lua/test-land-queue-host-door.lua
-- Verdict: ok:land-queue-host-door:<n> arms | violation:land-queue-host-door:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("land-queue-host-door")
local ROOT = fixture.repo_root()
-- 1401-x76w: never lean on the caller's plan-binary regime; the runner executing
-- this fixture is a plan binary, so spawn the door with it when nothing else is set.
local PLAN = fixture.named_plan_binary() or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN")
if PLAN == nil or PLAN == "" then PLAN = fixture.plan_binary() end
if PLAN == "" then PLAN = nil end

-- A scratch checkout with a staged sidecar, so only the forced cause fails.
local R = T:git_repo("checkout")
fs.mkdir(R.rel .. "/images/router")
fs.write(R.rel .. "/images/router/tillandsias-router-sidecar", "sidecar\n")
local M = T:scratch("meminfo")
-- one file per (total, free): the default and an override must not share one
local function meminfo(total, free)
    local name = "meminfo-" .. total .. "-" .. free
    fs.write(M.rel .. "/" .. name, "MemTotal: 16000000 kB\nSwapTotal: " .. total .. " kB\nSwapFree: " .. free .. " kB\n")
    return M.abs .. "/" .. name
end

local function door(extra)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"),
        TILLANDSIAS_HOST_DOOR_ROOT = R.abs, TILLANDSIAS_HOST_DOOR_TMP_DIR = R.abs,
        TILLANDSIAS_HOST_DOOR_MEMINFO = meminfo(1000, 900),
        TILLANDSIAS_HOST_DOOR_DISK_GB = "0", TILLANDSIAS_HOST_DOOR_TMP_GB = "0" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local argv = { PLAN or T:refuse("no-plan-binary", "set TILLANDSIAS_PLAN_BIN or TILLANDSIAS_SCRIPT_RUNNER_BIN"), "script", "run", ROOT .. "/scripts/lua/land-queue-host-door.lua" }
    argv.env = e
    argv.cwd = ROOT
    local r = T:run(argv)
    return text.trim(r.stdout or ""), r.code
end

local v, c = door()
T:arm("a healthy host answers ok:host-door (exit 0)", text.starts_with(v, "ok:host-door:") and c == 0, v .. " rc=" .. tostring(c))

v, c = door{ TILLANDSIAS_HOST_DOOR_DISK_GB = "99999999" }
T:arm("disk under the floor is could-not-run:host:disk-low (exit 3)",
    text.starts_with(v, "could-not-run:host:disk-low:") and c == 3, v .. " rc=" .. tostring(c))

v, c = door{ TILLANDSIAS_HOST_DOOR_TMP_GB = "99999999" }
T:arm("/tmp under the floor is could-not-run:host:tmp-low (exit 3)",
    text.starts_with(v, "could-not-run:host:tmp-low:") and c == 3, v .. " rc=" .. tostring(c))

v, c = door{ TILLANDSIAS_HOST_DOOR_MEMINFO = meminfo(1000, 100) }
T:arm("swap 10% free under a 25% floor is could-not-run:host:swap-low (exit 3)",
    text.starts_with(v, "could-not-run:host:swap-low:") and c == 3, v .. " rc=" .. tostring(c))

v, c = door{ TILLANDSIAS_HOST_DOOR_MEMINFO = meminfo(0, 0) }
T:arm("a host with no swap configured is not refused for swap", text.starts_with(v, "ok:host-door:"), v)

-- The sidecar: only on Linux (the door asks uname, as the gate's staging does).
local uname = T:run{ "uname", "-s" }
if text.trim(uname.stdout or "") == "Linux" then
    T:run{ "rm", "-f", R.abs .. "/images/router/tillandsias-router-sidecar" }
    v, c = door()
    T:arm("an unstaged router sidecar is could-not-run:host:sidecar-missing (exit 3)",
        text.starts_with(v, "could-not-run:host:sidecar-missing:") and c == 3, v .. " rc=" .. tostring(c))
    v = door{ TILLANDSIAS_HOST_DOOR_REQUIRE_SIDECAR = "0" }
    T:arm("TILLANDSIAS_HOST_DOOR_REQUIRE_SIDECAR=0 skips the sidecar check", text.starts_with(v, "ok:host-door:"), v)
    fs.write(R.rel .. "/images/router/tillandsias-router-sidecar", "sidecar\n")
end

-- A worktree git already knows is gone (its directory removed behind git's back).
local WT = R.abs .. "/../" .. R.leaf .. "-gone-wt"
T:must{ "git", "-C", R.abs, "worktree", "add", "-q", "--detach", WT }
T:run{ "rm", "-rf", WT }
v, c = door()
T:arm("a prunable worktree is could-not-run:host:stale-worktrees (exit 3)",
    text.starts_with(v, "could-not-run:host:stale-worktrees:") and c == 3, v .. " rc=" .. tostring(c))
T:run{ "git", "-C", R.abs, "worktree", "prune" }
v = door()
T:arm("after git worktree prune the door answers ok again", text.starts_with(v, "ok:host-door:"), v)

-- ORDER 2687-rpr2: under the floor the door prunes cargo's incremental cache and
-- measures again. A fake df on PATH answers 30G while <target>/debug/incremental
-- holds anything and 41G once it is empty (the 2026-12-07 macuahuitl shape: a
-- 40G floor and a multi-GB incremental dir that queue gates never read).
local B = T:scratch("fakedf")
local TG = T:scratch("target")
fs.write(B.rel .. "/df", "#!/usr/bin/env bash\n"
    .. "inc=" .. TG.abs .. "/debug/incremental\n"
    .. 'if [ -n "$(ls -A "$inc" 2>/dev/null)" ]; then a=$((30*1048576)); else a=$((41*1048576)); fi\n'
    .. 'echo "Filesystem 1024-blocks Used Available Capacity Mounted"; echo "fake 999999999 1 $a 1% /"\n')
T:must{ "chmod", "+x", B.abs .. "/df" }
local function fill()
    fs.mkdir(TG.rel .. "/debug/incremental/tillandsias-abc")
    fs.write(TG.rel .. "/debug/incremental/tillandsias-abc/dep-graph.bin", "x\n")
    fs.mkdir(TG.rel .. "/debug/deps")
    fs.write(TG.rel .. "/debug/deps/keep.rlib", "keep\n")
end
local DF = { PATH = B.abs .. ":" .. env.get("PATH"), TILLANDSIAS_HOST_DOOR_TARGET_DIR = TG.abs }
fill()
v, c = door{ PATH = DF.PATH, TILLANDSIAS_HOST_DOOR_TARGET_DIR = TG.abs, TILLANDSIAS_HOST_DOOR_DISK_GB = "40" }
T:arm("under the floor with a large incremental dir, the door prunes it, passes, and names the prune (2687-rpr2)",
    text.starts_with(v, "ok:host-door:disk=41G") and v:find("pruned=debug/incremental", 1, true) ~= nil and c == 0
    and not fs.exists(TG.rel .. "/debug/incremental/tillandsias-abc") and fs.exists(TG.rel .. "/debug/deps/keep.rlib"),
    v .. " rc=" .. tostring(c))
fill()
v, c = door{ PATH = DF.PATH, TILLANDSIAS_HOST_DOOR_TARGET_DIR = TG.abs, TILLANDSIAS_HOST_DOOR_DISK_GB = "20" }
T:arm("above the floor the incremental dir is left alone and nothing is named (control)",
    text.starts_with(v, "ok:host-door:disk=30G") and not v:find("pruned", 1, true) and c == 0
    and fs.exists(TG.rel .. "/debug/incremental/tillandsias-abc/dep-graph.bin"), v .. " rc=" .. tostring(c))
v, c = door{ PATH = DF.PATH, TILLANDSIAS_HOST_DOOR_TARGET_DIR = TG.abs, TILLANDSIAS_HOST_DOOR_DISK_GB = "50" }
T:arm("a prune that does not free enough still refuses disk-low and names the prune",
    text.starts_with(v, "could-not-run:host:disk-low:41.0G free") and v:find("after pruning debug/incremental", 1, true) ~= nil and c == 3,
    v .. " rc=" .. tostring(c))

T:finish()
