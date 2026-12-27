#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2688-ysqu, order:1204-3s2s, order:1916-tsel, spec:ci-release
-- @env TILLANDSIAS_GATE_SIBLING_PATTERN
--
-- gate-step-metrics-attribution.lua <shared-log> <lines-before> <run-id> [<own-gate-pid>]
-- Port of scripts/gate-step-metrics-attribution.sh (2688-ysqu); same contract.
--
-- The 1204-3s2s leak check used to refuse a gate step when the shared fallback
-- timing log GREW while the step ran; on a host running two gates at once the
-- other gate's records grew it too, and the running step was evicted
-- (coordinator, 2026-10-29). Attribution is by the gate's run id: build.sh
-- exports TILLANDSIAS_TIMING_RUN_ID (1915-gtph), every child inherits it, and
-- steps inside one gate run one at a time, so a new record carrying THIS
-- gate's run id was written by THIS step.
--
-- Prints one line:  ours=<n> foreign=<n> unattributed=<n> concurrent=<0|1> verdict=<v>
--   ours          new records carrying <run-id>          -> the step leaked
--   foreign       new records carrying another run id    -> another gate; ignore
--   unattributed  new records with no run id at all
-- verdict:
--   refuse  ours>0, OR unattributed>0 with NO concurrent gate
--   warn    unattributed>0 while another gate is live: it may be theirs
--   ok      nothing of ours
-- A gate is CONCURRENT when a foreign run id landed in the window, or a
-- sibling gate process (build.sh --check / --ci-full / --gate-steps) is alive
-- outside this gate's own ancestry (own-gate-pid and its ancestors, and any
-- process descending from them, are excluded). TILLANDSIAS_GATE_SIBLING_PATTERN
-- overrides the pgrep pattern so a fixture can control the probe.
--
-- The .sh defaulted own-gate-pid to $PPID; a Lua script has no parent pid to
-- read, so build.sh passes its own $$ (it always did). Without one, only the
-- foreign-run-id half of the concurrency probe excludes nothing extra.
--
-- The log is read with `cat`: the snapshot lives under $TMPDIR, outside the
-- repository, where the runtime's fs verbs are refused.
-- Exit 0 whenever it could read; 2 on a usage error. The result is the FIRST
-- stdout line; the runtime then requires a house verdict, printed second
-- (ok:gate-step-metrics-attribution:<attributed|no-log>). Callers read line 1.

local A = arg or {}
local log, before, run, own = A[1] or "", A[2] or "", A[3] or "", A[4] or ""
if log == "" or run == "" then
    verdict.emit("could-not-run:gate-step-metrics-attribution:usage — without the log path and this gate's run id no record can be attributed; "
        .. "remedy: gate-step-metrics-attribution.lua <shared-log> <lines-before> <run-id> [<own-gate-pid>]", 2)
end
-- BSD wc -l pads its count; strip it (2056-29t4). Garbage reads as 0.
before = before:gsub("%s", "")
local skip = before:match("^%d+$") and tonumber(before) or 0

local function verdict_line(o, f, u, c, v)
    return string.format("ours=%d foreign=%d unattributed=%d concurrent=%d verdict=%s", o, f, u, c, v)
end

local r = proc.run{ argv = { "cat", "--", log }, timeout_ms = 60000 }
if not r.ok then
    -- the .sh answered ok for a missing log; a missing file is the only way cat fails here
    out.line(verdict_line(0, 0, 0, 0, "ok"))
    verdict.ok("gate-step-metrics-attribution", "no-log")
end

local id = '"run_id":"' .. run .. '"'
local o, f, u, n = 0, 0, 0, 0
local body = r.stdout or ""
if body ~= "" and body:sub(-1) ~= "\n" then body = body .. "\n" end  -- awk counts a final unterminated line
for line in body:gmatch("([^\n]*)\n") do
    n = n + 1
    if n > skip then
        if line:find(id, 1, true) then o = o + 1
        elseif line:find('"run_id":"', 1, true) then f = f + 1
        else u = u + 1 end
    end
end

local function ppid(p)
    local q = proc.run{ argv = { "ps", "-o", "ppid=", "-p", p }, timeout_ms = 5000 }
    return text.trim(q.stdout or "")
end
local ancestors = {}
local p = own
while p:match("^%d+$") and tonumber(p) > 1 and not ancestors[p] do
    ancestors[p] = true
    p = ppid(p)
end

local concurrent = f > 0 and 1 or 0
if concurrent == 0 then
    local pat = env.get("TILLANDSIAS_GATE_SIBLING_PATTERN")
    if pat == nil or pat == "" then pat = "build\\.sh --(check|ci-full|gate-steps)" end
    local pg = proc.run{ argv = { "pgrep", "-f", "--", pat }, timeout_ms = 5000 }
    for sp in (pg.stdout or ""):gmatch("%d+") do
        -- a sibling is any match outside this gate's chain and not its descendant
        local q, mine, seen = sp, false, {}
        while q:match("^%d+$") and tonumber(q) > 1 and not seen[q] do
            if ancestors[q] then mine = true; break end
            seen[q] = true
            q = ppid(q)
        end
        if not mine then concurrent = 1; break end
    end
end

local v = "ok"
if o > 0 then v = "refuse"
elseif u > 0 then v = concurrent == 1 and "warn" or "refuse" end
out.line(verdict_line(o, f, u, concurrent, v))
verdict.ok("gate-step-metrics-attribution", "attributed")
