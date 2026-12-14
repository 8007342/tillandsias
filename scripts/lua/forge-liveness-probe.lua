#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:265, order:2621-4ktd
-- @env PATH LIVENESS_GIT_BEFORE_HEAD
--
-- forge-liveness-probe.lua — host-side forge agent liveness probe (order 265).
-- Port of scripts/forge-liveness-probe.sh (shell-to-lua debt, 2621-4ktd).
--
-- Polls three signals (container state, heartbeat file mtime, git HEAD) and
-- classifies the forge agent into one of five liveness states.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/forge-liveness-probe.lua -- <mode> [options]
--     status    — print one of: alive_progressing, alive_quiet, dead_air, dead_crashed
--     wait      — poll until dead (dead_air, dead_crashed, dead_killed at budget)
--     deadline  — print the wall-clock deadline (start + budget, ISO-8601 UTC)
--   Options: --project-dir P  --heartbeat-file F (.forge-heartbeat)
--            --heartbeat-deadline S (120)  --poll-interval S (10)  --budget S (5400)
--            --start-time EPOCH (now)  --container NAME (tillandsias-forge)
--            --no-container  --before-head SHA
--
-- OUTPUT: line 1 is the bare state (or the deadline), exactly as the .sh
-- printed it, so `case "$st" in alive_*` callers keep working; then a verdict.
--   alive_quiet                    / ok:forge-liveness:alive_quiet                  exit 0
--   dead_air                       / violation:forge-liveness:dead_air              exit 1
--   2026-12-05T23:00:00Z           / ok:forge-liveness:deadline                     exit 0
--   refused:forge-liveness:usage:<why>                                               exit 2
--
-- The .sh's two `stat` spellings and two `date` spellings (GNU, BSD) are gone:
-- one stat probe per spelling is kept for mtime, and os.date formats the deadline.

local USAGE = "usage: forge-liveness-probe.lua <status|wait|deadline> [options]"
local function usage(why) verdict.emit("refused:forge-liveness:usage:" .. why .. " — " .. USAGE, 2) end

local o = {
    project_dir = ".", heartbeat_file = ".forge-heartbeat", hb_deadline = 120,
    poll = 10, budget = 5400, start = nil, container = "tillandsias-forge", no_container = false, before_head = "",
}
local mode = arg[1]
if not mode or mode == "" then usage("no-mode") end
local NUM = { ["--heartbeat-deadline"] = "hb_deadline", ["--poll-interval"] = "poll", ["--budget"] = "budget", ["--start-time"] = "start" }
local STR = { ["--project-dir"] = "project_dir", ["--heartbeat-file"] = "heartbeat_file", ["--container"] = "container", ["--before-head"] = "before_head" }
local i = 2
while arg[i] do
    local a = arg[i]
    if a == "--no-container" then o.no_container = true; i = i + 1
    elseif NUM[a] or STR[a] then
        local v = arg[i + 1]
        if v == nil then usage("missing-value:" .. a) end
        if NUM[a] then
            local n = tonumber(v)
            if not n then usage("not-a-number:" .. a) end
            o[NUM[a]] = n
        else o[STR[a]] = v end
        i = i + 2
    else usage("unknown-option:" .. a) end
end
o.start = o.start or os.time()
local hb_path = o.project_dir .. "/" .. o.heartbeat_file

local function container_running()
    if o.no_container then return true end
    local r = proc.run{ argv = { "podman", "inspect", "--format", "{{.State.Status}}", o.container }, timeout_ms = 30000 }
    return r.code == 0 and text.trim(r.stdout or "") == "running"
end

local function heartbeat_fresh()
    local r = proc.run{ argv = { "stat", "--format=%Y", hb_path }, timeout_ms = 10000 }
    if r.code ~= 0 then r = proc.run{ argv = { "stat", "-f", "%m", hb_path }, timeout_ms = 10000 } end
    local mtime = r.code == 0 and tonumber(text.trim(r.stdout or "")) or nil
    if not mtime then return false end
    return os.time() - mtime <= o.hb_deadline
end

local function git_head_changed()
    local h = proc.run{ argv = { "git", "-C", o.project_dir, "rev-parse", "HEAD" }, timeout_ms = 10000 }
    if h.code ~= 0 then return false end
    local current = text.trim(h.stdout or "")
    local before = o.before_head ~= "" and o.before_head or (env.get("LIVENESS_GIT_BEFORE_HEAD") or "")
    if before ~= "" then return current ~= before end
    local c = proc.run{ argv = { "git", "-C", o.project_dir, "rev-list", "--count", "--since=@" .. math.floor(o.start), "HEAD" }, timeout_ms = 10000 }
    return c.code == 0 and (tonumber(text.trim(c.stdout or "")) or 0) > 0
end

local function classify()
    local running, fresh, changed = container_running(), heartbeat_fresh(), git_head_changed()
    if not running then return "dead_crashed" end
    if fresh then return changed and "alive_progressing" or "alive_quiet" end
    return "dead_air"
end

local function report(state)
    out.line(state)
    if state:sub(1, 6) == "alive_" then verdict.emit("ok:forge-liveness:" .. state, 0) end
    verdict.emit("violation:forge-liveness:" .. state, 1)
end

if mode == "status" then
    report(classify())
elseif mode == "deadline" then
    out.line(os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(o.start + o.budget)))
    verdict.emit("ok:forge-liveness:deadline", 0)
elseif mode == "wait" then
    local deadline = o.start + o.budget
    while true do
        local s = classify()
        if s:sub(1, 6) ~= "alive_" then report(s) end
        if os.time() >= deadline then report("dead_killed") end
        proc.run{ argv = { "sleep", tostring(math.floor(o.poll)) }, timeout_ms = math.floor(o.poll) * 1000 + 10000 }
    end
else
    usage("unknown-mode:" .. mode)
end
