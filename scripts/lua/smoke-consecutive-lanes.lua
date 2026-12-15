#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR USER XDG_RUNTIME_DIR TILLANDSIAS_CONSECUTIVE_LAUNCHER TILLANDSIAS_CONSECUTIVE_LANE_LOG TILLANDSIAS_CONSECUTIVE_OUT
-- @trace order:767-qrbv, spec:meta-orchestration
--
-- smoke-consecutive-lanes.lua — OPT-IN smoke variant: two consecutive forge
-- lanes against the SAME stack, asserting the SECOND lane's health. Ported from
-- scripts/smoke-consecutive-lanes.sh (deleted with this port).
--
-- WHY: both opencode segfaults on record hit a lane that was not the first of
-- its session (604-vmcg: incident 1, 2026-08-04, the second consecutive lane
-- ~20 min after a clean first; incident 2, 2026-08-10, a long-running lane).
-- Every smoke and litmus path runs ONE lane, so the crash-prone shape was
-- exercised only by accident. This runs it on purpose.
--
-- COST: a lane is a real opencode prompt. Both lanes are FORCED to the cheap
-- verify-only smoke prompt (TILLANDSIAS_E2E_FORCE_MODE=smoke, de-escalation
-- only, see lib-e2e-mode.sh), so this never spends the 4h full-meta budget.
-- It is opt-in: nothing in the gate calls it.
--
-- Usage (from the project checkout):
--   tillandsias-plan script run scripts/lua/smoke-consecutive-lanes.lua -- [--gap SECONDS]   # default 60
--
-- Verdict (last line; exit 0 only on ok:):
--   ok:consecutive-lanes:lane1=0:lane2=0:gap=<s>:stack=kept
--   fail:consecutive-lanes:<reason>:lane1=<rc>:lane2=<rc>:gap=<s>          (exit 1)
--   refused:consecutive-lanes:usage | gap-not-a-number:<v>                  (exit 2)
-- reasons: lane1-failed (lane 2 is not run: its health would mean nothing),
--          lane2-failed, lane2-harness-crashed (the harness supervisor's
--          fail:harness-crashed verdict in lane 2's log), stack-replaced
--          (a shared stack container changed identity between the lanes, so
--          lane 2 did not run against the same stack), no-stack (no shared
--          stack container found after lane 1, so "same stack" is unprovable).
-- Logs: target/smoke-consecutive-lanes/lane{1,2}.log.
--
-- Test seams (fixture only): TILLANDSIAS_CONSECUTIVE_LAUNCHER replaces the lane
-- launcher; TILLANDSIAS_CONSECUTIVE_LANE_LOG is the log that launcher writes;
-- TILLANDSIAS_CONSECUTIVE_OUT (repo-relative) moves the log directory.

local SH = require("common.fixture").posix_shell()
local GAP = "60"
local i = 1
while arg[i] do
    if arg[i] == "--gap" then GAP = arg[i + 1] or ""; i = i + 2
    else verdict.emit("refused:consecutive-lanes:usage — usage: smoke-consecutive-lanes.lua [--gap SECONDS]", 2) end
end
if not GAP:match("^%d+$") then verdict.emit("refused:consecutive-lanes:gap-not-a-number:" .. GAP, 2) end

local LAUNCHER = env.get("TILLANDSIAS_CONSECUTIVE_LAUNCHER") or "scripts/litmus-opencode-e2e-launch.sh"
local LANE_LOG = env.get("TILLANDSIAS_CONSECUTIVE_LANE_LOG") or "/tmp/opencode-e2e-forge.log"
local OUT = env.get("TILLANDSIAS_CONSECUTIVE_OUT") or "target/smoke-consecutive-lanes"
fs.mkdir(OUT)

-- The shared stack: every running tillandsias-* container except per-lane
-- forges and the builder, as name=id. The same set with the same ids before
-- and after lane 2 is what "the same stack" means.
local function stack_ids()
    local r = proc.run{ argv = { "podman", "ps", "--format", "{{.Names}}={{.ID}}" }, timeout_ms = 60000 }
    local rows = {}
    for _, l in ipairs(text.lines(r.stdout or "")) do
        if l:match("^tillandsias%-") and not l:find("-forge", 1, true) and not l:match("^tillandsias%-builder=") then
            rows[#rows + 1] = l
        end
    end
    table.sort(rows)
    return table.concat(rows, "\n")
end

local function run_lane(n) -- runs one smoke lane, keeps its output and log, returns rc as text
    -- posix_shell(): bare "bash" resolves to WSL's bash.exe on native Windows (2246-fkea)
    local r = proc.run{ argv = { SH, LAUNCHER }, env = { TILLANDSIAS_E2E_FORCE_MODE = "smoke" }, timeout_ms = 4 * 3600 * 1000 }
    fs.write(OUT .. "/lane" .. n .. ".launcher.out", (r.stdout or "") .. (r.stderr or ""))
    local log = proc.run{ argv = { "cat", LANE_LOG }, timeout_ms = 30000 }
    fs.write(OUT .. "/lane" .. n .. ".log", log.code == 0 and (log.stdout or "") or "")
    if r.status ~= "exited" then return tostring(r.status or "spawn-failed") end
    return tostring(r.code)
end

local function fail(reason, rc1, rc2)
    verdict.emit("fail:consecutive-lanes:" .. reason .. ":lane1=" .. rc1 .. ":lane2=" .. rc2 .. ":gap=" .. GAP, 1)
end

local rc1 = run_lane(1)
if rc1 ~= "0" then fail("lane1-failed", rc1, "not-run") end
local before = stack_ids()
if before == "" then fail("no-stack", rc1, "not-run") end
proc.run{ argv = { "sleep", GAP }, timeout_ms = (tonumber(GAP) + 30) * 1000 }
local rc2 = run_lane(2)
local after = stack_ids()

local function has_crash(p) return (fs.read(p) or ""):find("fail:harness-crashed", 1, true) ~= nil end
if has_crash(OUT .. "/lane2.log") or has_crash(OUT .. "/lane2.launcher.out") then fail("lane2-harness-crashed", rc1, rc2) end
if rc2 ~= "0" then fail("lane2-failed", rc1, rc2) end
if before ~= after then fail("stack-replaced", rc1, rc2) end
verdict.emit("ok:consecutive-lanes:lane1=0:lane2=0:gap=" .. GAP .. ":stack=kept", 0)
