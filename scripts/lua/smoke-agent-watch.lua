#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1275-ngrc, order:2883-iwap
-- @env-profile podman
--
-- smoke-agent-watch.lua — detect the smoke forge lane's central failure mode:
-- the in-forge agent hits a TERMINAL error, opencode idles instead of exiting,
-- and every other instrument reports health. Ported from smoke-agent-watch.sh.
--
-- MEASURED on pirria 2026-09-19 (v56.9.19.1): the agent died at 17:19:38Z
-- (`AI_RetryError: Failed after 3 attempts. Last error: Rate limit exceeded.`)
-- and the lane ran on for 2h19m with containers up and a CPU probe reading ALIVE.
--
-- THE SIGNAL IS THE AGENT'S STATE, NEVER THE CLOCK. A lane budget cannot tell a
-- long healthy run from a death at minute 2. The verdict needs BOTH: the last
-- non-housekeeping line of the agent's log is a terminal error, AND it stays
-- that line for --grace seconds. Any later agent line resets the watch.
--
-- Usage: tillandsias-plan script run scripts/lua/smoke-agent-watch.lua --
--   classify <opencode-log>
--       prints state:no-log | state:working | state:agent-error-idle<TAB><line>,
--       then ok:smoke-agent-watch:classified
--   watch [--container NAME] [--log PATH] [--grace S] [--poll S] [--out DIR]
--       Runs until its caller kills it or it issues the verdict (exit 3): writes
--       <out>/04-agent-watch.txt and copies the agent's log to
--       <out>/04-opencode-agent.log, then `podman stop`s the forge so the lane
--       returns. --log reads a host file instead of the container (fixtures).
--       <out> must be inside the repository.
--
-- Verdict: ok:smoke-agent-watch:classified 0 | refused:smoke-agent-watch:usage 2
--          | refused:smoke-forge-lane:agent-dead-process-idling 3
--
-- NAMED LIMIT: the patterns are the measured ones plus provider failures that
-- cannot retry into success. A new terminal shape, or a log format without the
-- ERROR word, reads as state:working: never a false kill. To add one, read the
-- copied log and extend TERMINAL.

-- Errors that waiting cannot resolve.
local TERMINAL = { "AI_RetryError", "Failed after %d+ attempts", "AI_LoadAPIKeyError", "AI_NoSuchModelError",
    "ProviderInitError", "ProviderModelNotFoundError" }
local stderr = log.raw
local AGENT_LOG_DIR = "/home/forge/.local/share/opencode/log"
-- The runner's default capture is 8 MiB, and a cut capture would read as no log.
local LOG_BYTES = 512 * 1024 * 1024

local function word(line, w) return (" " .. line .. " "):find("%s" .. w .. "%s") ~= nil end
-- Timer lines that are not agent activity (measured: `cleanup prune=7.days`).
local function housekeeping(l) return word(l, "cleanup") or l:find("prune=", 1, true) ~= nil end

-- The terminal error an agent log ends in, else nil.
local function terminal_error(log)
    local last = ""
    for l in log:gmatch("[^\n]+") do
        if l:find("%S") and not housekeeping(l) then last = l end
    end
    if word(last, "ERROR") or last:find("level=error", 1, true) then
        for _, p in ipairs(TERMINAL) do if last:find(p) then return last end end
    end
end

local function run(argv)
    local r = proc.run{ argv = argv, timeout_ms = 60000, capture_bytes = LOG_BYTES }
    return r.ok and r.stdout or ""
end

-- The forge container of the running lane: exactly one name ending in -forge.
local function find_forge()
    local found
    for n in run{ "podman", "ps", "--format", "{{.Names}}" }:gmatch("[^\n]+") do
        if n:match("%-forge$") then
            if found then return nil end
            found = n
        end
    end
    return found
end

local function fetch_log(o)
    if o.log then return run{ "cat", "--", o.log } end
    for n in run{ "podman", "exec", o.container, "ls", "-t", AGENT_LOG_DIR }:gmatch("[^\n]+") do
        if n:match("%.log$") then return run{ "podman", "exec", o.container, "cat", AGENT_LOG_DIR .. "/" .. n } end
    end
    return ""
end

local function give_up(o, log, err)
    local evidence = o.out .. "/04-opencode-agent.log"
    fs.write(evidence, log)
    local report = table.concat({
        "refused:smoke-forge-lane:agent-dead-process-idling",
        "  why: the agent's last non-housekeeping log line is a terminal error and no agent activity followed it for "
            .. o.grace .. "s; opencode idles instead of exiting, so the lane would run forever",
        "  error: " .. err,
        "  evidence: " .. evidence .. " (copied from " .. (o.log or o.container .. ":" .. AGENT_LOG_DIR) .. ")",
        "  action: podman stop " .. (o.container or "<none: --log mode>") .. " so the lane returns and §4 records its exit",
    }, "\n")
    fs.write(o.out .. "/04-agent-watch.txt", report .. "\n")
    stderr(report)
    if o.container then run{ "podman", "stop", o.container } end
    verdict.emit("refused:smoke-forge-lane:agent-dead-process-idling", 3)
end

local function watch(o)
    fs.mkdir(o.out)
    local err, since
    while true do
        if not o.log then o.container = o.container or find_forge() end
        if o.log or o.container then
            local log = fetch_log(o)
            local e = terminal_error(log)
            -- The SAME error must stay the last agent line for the whole grace.
            if e ~= err then
                err, since = e, time.now_ms()
            elseif e and time.now_ms() - since >= o.grace * 1000 then
                give_up(o, log, e)
            end
        end
        proc.run{ argv = { "sleep", tostring(o.poll) }, timeout_ms = 0 }
    end
end

local function usage()
    verdict.emit("refused:smoke-agent-watch:usage", 2, "usage: smoke-agent-watch.lua classify <opencode-log>"
        .. " | watch [--container NAME] [--log PATH] [--grace S] [--poll S] [--out DIR]")
end

local args = arg or {}
if args[1] == "classify" and #args == 2 then
    local log = run{ "cat", "--", args[2] }
    local e = terminal_error(log)
    out.line(log == "" and "state:no-log" or e and "state:agent-error-idle\t" .. e or "state:working")
    verdict.emit("ok:smoke-agent-watch:classified", 0)
elseif args[1] == "watch" then
    local o = { grace = "300", poll = "30", out = "target/smoke-e2e" }
    local known = { ["--container"] = "container", ["--log"] = "log", ["--grace"] = "grace", ["--poll"] = "poll", ["--out"] = "out" }
    for i = 2, #args, 2 do
        local k, v = known[args[i]], args[i + 1]
        if not k or not v or v == "" then usage() end
        o[k] = v
    end
    o.grace, o.poll = tonumber(o.grace), tonumber(o.poll)
    if not o.grace or not o.poll then usage() end
    watch(o)
else
    usage()
end
