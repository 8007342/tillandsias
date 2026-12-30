#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2920-uhht, order:914-ahsy, spec:opencode-web-session-otp
-- @env XDG_RUNTIME_DIR
--
-- loop-success-probe.lua — did `tillandsias --opencode-web <project>` come up?
-- Reads the event log the tray writes (emit_opencode_web_event in
-- crates/tillandsias-headless/src/main.rs), so it needs no TTY and no display.
-- Ported from loop-success-probe.sh.
--
-- Usage: tillandsias-plan script run scripts/lua/loop-success-probe.lua -- <project> [timeout-seconds, default 90]
--
-- Start it after the launch. The tray appends to the log and never truncates it,
-- and opens each launch with a stack/starting event, so only the events after the
-- LAST of those are judged. Until a new launch has written its own, that is the
-- launch before it.
--
-- ok:      proxy, git and forge started, then browser route_ready and launched.
-- failed:  a launch_failed or route_unhealthy event.
-- timeout: neither in time; the details name what is missing.
-- Inference is not waited for. A launch without it is valid (disabled, or served
-- by the host) and writes no event for it; one that needs it and fails to start
-- it never reaches forge started.
--
-- Prints {"status":..,"stage":..,"details":..} on one line, then the verdict:
--   ok:loop-success-probe:launched 0 | violation:loop-success-probe:<failed|timeout>:<stage> 1
--   | refused:loop-success-probe:usage 2

local project, limit = arg[1] or "", tonumber(arg[2] or "90")
if #arg > 2 or not project:match("^[%w._-]+$") or project:match("^%.+$") or not limit or limit < 0 then
    verdict.emit("refused:loop-success-probe:usage", 2, "usage: loop-success-probe.lua <project> [timeout-seconds]")
end

local runtime = env.get("XDG_RUNTIME_DIR") or ""
local LOG = (runtime ~= "" and runtime or "/tmp") .. "/tillandsias/logs/opencode-web/" .. project .. ".jsonl"
local NEEDED = { "proxy:started", "git:started", "forge:started", "browser:route_ready", "browser:launched" }

local function result(status, stage, details)
    out.line('{"status":' .. json.encode(status) .. ',"stage":' .. json.encode(stage)
        .. ',"details":' .. json.encode(details) .. "}")
    if status == "ok" then verdict.emit("ok:loop-success-probe:launched", 0) end
    verdict.emit("violation:loop-success-probe:" .. status .. ":" .. stage, 1)
end

-- The latest launch's events, oldest first; nil when there is no log yet. A line
-- that is not a whole event (one still being written) is left for the next read.
local function latest_launch()
    local r = proc.run{ argv = { "cat", "--", LOG }, timeout_ms = 60000, capture_bytes = 512 * 1024 * 1024 }
    if not r.ok then return nil end
    local events = {}
    for line in r.stdout:gmatch("[^\n]+") do
        local ok, e = pcall(json.parse, line)
        if ok and type(e) == "table" and type(e.stage) == "string" and type(e.state) == "string" then
            if e.stage == "stack" and e.state == "starting" then events = {} end
            events[#events + 1] = e
        end
    end
    return events
end

local deadline = time.now_ms() + limit * 1000
while true do
    local events = latest_launch()
    local seen, last = {}, nil
    for _, e in ipairs(events or {}) do
        local detail = type(e.detail) == "string" and e.detail or ""
        if e.state == "launch_failed" or e.state == "route_unhealthy" then
            result("failed", e.stage, e.state .. ": " .. detail)
        end
        seen[e.stage .. ":" .. e.state] = true
        last = { stage = e.stage, detail = detail }
    end
    local missing = {}
    for _, n in ipairs(NEEDED) do if not seen[n] then missing[#missing + 1] = n end end
    if #missing == 0 then result("ok", "browser", "all stages reached terminal state") end
    if time.now_ms() >= deadline then
        if not events then result("timeout", "init", "no event log at " .. LOG) end
        result("timeout", last and last.stage or "init", "missing: " .. table.concat(missing, " ")
            .. (last and "; last seen: " .. last.stage .. "/" .. last.detail or ""))
    end
    proc.run{ argv = { "sleep", "1" }, timeout_ms = 10000 }
end
