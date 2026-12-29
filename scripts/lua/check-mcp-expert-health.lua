#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_MCP_EXPECTED TILLANDSIAS_EXPERT_HEALTH_LOG TILLANDSIAS_MCP_PROBE_TIMEOUT TILLANDSIAS_MCP_PROBE_MAXLINES TILLANDSIAS_MCP_PROBE_OS TILLANDSIAS_MCP_REGISTRATION TILLANDSIAS_MCP_HARNESS_BASH TILLANDSIAS_HOST_KIND TILLANDSIAS_PLAN_BIN LOCALAPPDATA SYSTEMROOT
-- @trace order:737-zcj5, order:741-t66e, order:741-2izr, order:741-na2c, order:770-f6u4, order:2826-xpwu
-- @trace invariant:plan_is_queried_via_mcp_server_avoiding_heuristic_parsing
--
-- check-mcp-expert-health.lua — the executable MCP-expert liveness probe
-- (737-zcj5), hardened against adversarial false verdicts (741-t66e/2izr/na2c),
-- probing to TOOL-CALL depth with harness launcher fidelity (770-f6u4). Ported
-- from scripts/check-mcp-expert-health.sh (2826-xpwu), which is retired.
--
-- WHY IT EXISTS. `mcp_first_read_path` says an unavailable expert is a reason to
-- fall back AND RECORD IT. On 2026-08-14 two hosts fell back, kept going, and
-- recorded nothing. This probe is the record: it speaks to each expected expert
-- (TILLANDSIAS_MCP_EXPECTED, default forge-plan,project-info) exactly as the
-- harness would, and appends one line per expert to the health log.
--
-- WHAT COUNTS AS UP: a valid InitializeResult for id 1 (jsonrpc 2.0, no error,
-- result an OBJECT carrying a string protocolVersion and serverInfo.name), AND a
-- valid answer to one real tool call for id 2: forge-plan's expert_capability
-- must report a live `now=` (not none, not stale-binary); project-info's
-- project_type must return non-empty text; any other expert must answer
-- tools/list. A frame that merely CONTAINS the word "result", a null or empty
-- result, an error frame, or silence after the handshake are all DOWN.
-- Output is read for at most TILLANDSIAS_MCP_PROBE_MAXLINES (500) lines, never
-- by bytes, so a chatty banner before the frame cannot hide it.
--
-- NAMED DIFFERENCE from the .sh: the .sh started each server with
-- `sh -c "<the registration's argv, @sh-quoted>"`; the runner refuses a shell
-- string, so this starts the same argv directly. Same program, same args, same
-- registration env added; no shell between. And the runner never hands a child a
-- credential-shaped env name (2029-39bt), so a registration whose env sets one
-- (say GITHUB_TOKEN) reads DOWN at the registration stage with a note naming it;
-- the .sh passed it through.
--
-- LAUNCHER FIDELITY (770-f6u4): on Windows (TILLANDSIAS_MCP_PROBE_OS or uname
-- MINGW*/MSYS*/CYGWIN*/Windows*), a registration whose command is `bash` is
-- launched by the bash the harness would resolve (TILLANDSIAS_MCP_HARNESS_BASH,
-- else WindowsApps\bash.exe, else System32\bash.exe), and the choice is recorded.
--
-- HEALTH LOG: TILLANDSIAS_EXPERT_HEALTH_LOG, else the plan binary's
-- `metrics-log-path forge-expert-health.jsonl <root>` (the reader,
-- check-mcp-surface.lua, resolves the same path). Unresolvable refuses rather
-- than guessing /tmp (1125-92xa). Records:
--   {"ts":..,"server":..,"state":"up|down|absent","host":..[,"probe_ms":n][,"stage":"full|handshake|tool-call|registration"][,"launcher":..]}
--
-- STDOUT, exactly one line:
--   ok:experts-healthy                 (0)
--   down:<name>[,<name>...]            (1)
--   absent:not-registered              (2)  no expected expert is registered here

local function env_or(k, d) local v = env.get(k); if v == nil or v == "" then return d end; return v end
local function run(argv, extra) local s = { argv = argv, timeout_ms = 30000 }; for k, v in pairs(extra or {}) do s[k] = v end; return proc.run(s) end
local function trim(s) return text.trim(s or "") end

local EXPECTED = env_or("TILLANDSIAS_MCP_EXPECTED", "forge-plan,project-info")
local PROBE_TIMEOUT = tonumber(env_or("TILLANDSIAS_MCP_PROBE_TIMEOUT", "10")) or 10
local PROBE_MAXLINES = tonumber(env_or("TILLANDSIAS_MCP_PROBE_MAXLINES", "500")) or 500
local PROBE_OS = env.get("TILLANDSIAS_MCP_PROBE_OS") or ""
if PROBE_OS == "" then PROBE_OS = trim(run({ "uname", "-s" }).stdout); if PROBE_OS == "" then PROBE_OS = "unknown" end end
local HOME = env.get("HOME") or ""
local CWD = trim(run({ "pwd" }).stdout)
local INIT_FRAME = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"tillandsias-health-probe","version":"1"}}}'
local INITIALIZED_NOTIF = '{"jsonrpc":"2.0","method":"notifications/initialized"}'
local ARRAY_MT = getmetatable(json.array())

local function is_obj(v) return type(v) == "table" and getmetatable(v) ~= ARRAY_MT end
local function is_arr(v) return type(v) == "table" and getmetatable(v) == ARRAY_MT end
local function absent(v) return v == nil or v == json.null end
-- jq's `//`: null and false fall through
local function alt(a, b) if absent(a) or a == false then return b end; return a end
local function get(t, k) if is_obj(t) then return t[k] end end

-- ── health log ─────────────────────────────────────────────────────────────
local function health_log()
    local p = env.get("TILLANDSIAS_EXPERT_HEALTH_LOG") or ""
    if p ~= "" then return p end
    local bin = (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.named_plan_binary() or nil end)() or ""
    if bin == "" then bin = "target/release/tillandsias-plan" end
    local top = run({ "git", "rev-parse", "--show-toplevel" })
    local root = top.code == 0 and trim(top.stdout) or ""
    local r = run({ bin, "metrics-log-path", "forge-expert-health.jsonl", root })
    if r.code == 0 and trim(r.stdout) ~= "" then return trim(r.stdout) end
    log.raw("refused:metrics:unresolvable-log-path")
    log.raw("  the plan binary (" .. bin .. ") could not answer metrics-log-path, and this")
    log.raw("  invocation needs it to default a path for 'forge-expert-health.jsonl'.")
    log.raw("  The old behaviour — silently substituting /tmp/<name> — put this")
    log.raw("  log's writer and its reader on different paths (1125-92xa:")
    log.raw("  901 records written, 0 readable by their own reader).")
    log.raw("  FIX: build the plan binary, or name the log explicitly —")
    log.raw("    TILLANDSIAS_EXPERT_HEALTH_LOG=<path> tillandsias-plan script run scripts/lua/check-mcp-expert-health.lua")
    verdict.emit("refused:metrics:unresolvable-log-path", 2)
end
local HEALTH_LOG = health_log()

-- byte-identical to the .sh's printf record; a write failure never changes the verdict
local function health_record(server, state, ms, stage, launcher)
    local ts = os.date("!%Y-%m-%dT%H:%M:%SZ")
    local line = ('{"ts":"%s","server":"%s","state":"%s","host":"%s"'):format(ts, server, state, env_or("TILLANDSIAS_HOST_KIND", "unknown"))
    if ms and tostring(ms):match("^%d+$") then line = line .. (',"probe_ms":%s'):format(ms) end
    if stage and stage ~= "" then line = line .. (',"stage":"%s"'):format(stage) end
    if launcher and launcher ~= "" then line = line .. (',"launcher":"%s"'):format(launcher) end
    run({ "tee", "-a", HEALTH_LOG }, { stdin = line .. "}\n" })
end

-- ── registration ───────────────────────────────────────────────────────────
local function file_exists(p) return run({ "test", "-f", p }).ok end
local function registration_file()
    local r = env.get("TILLANDSIAS_MCP_REGISTRATION") or ""
    if r ~= "" then return file_exists(r) and r or nil end
    for _, c in ipairs{ (HOME ~= "" and HOME or "/nonexistent") .. "/.config-overlay/claude/mcp.json", "./.mcp.json",
        (HOME ~= "" and HOME or "/nonexistent") .. "/.claude.json" } do
        if file_exists(c) then return c end
    end
end

-- `(.projects[$PWD]?.mcpServers[$s]?) // (.mcpServers[$s]?)`
local function entry(reg, name)
    local proj = get(get(reg, "projects"), CWD)
    return alt(get(get(proj, "mcpServers"), name), get(get(reg, "mcpServers"), name))
end

-- jq tostring: strings as they are, everything else as JSON text
local function tostr(v) if type(v) == "string" then return v end; local ok, s = pcall(json.encode, v); return ok and s or tostring(v) end

-- the argv the registration names, or nil when the entry cannot be launched
local function server_argv(e, override)
    if not is_obj(e) or type(e.command) ~= "string" then return nil end
    local args = alt(e.args, json.array())
    if not is_arr(args) then return nil end
    local argv = { (override and override ~= "") and override or e.command }
    for _, a in ipairs(args) do argv[#argv + 1] = tostr(a) end
    return argv
end
local function server_env(e)
    local out = {}
    local en = alt(get(e, "env"), {})
    if is_obj(en) then for k, v in pairs(en) do out[k] = tostr(v) end end
    return out
end

local function harness_bash_launcher()
    local hb = env.get("TILLANDSIAS_MCP_HARNESS_BASH") or ""
    if hb ~= "" then return file_exists(hb) and hb or nil end
    for _, spec in ipairs{ { "LOCALAPPDATA", "/Microsoft/WindowsApps/bash.exe" }, { "SYSTEMROOT", "/System32/bash.exe" } } do
        local v = env.get(spec[1]) or ""
        local u = trim(run({ "cygpath", "-u", v }).stdout)
        local p = u .. spec[2]
        if p:sub(1, 1) == "/" and file_exists(p) then return p end
    end
end

-- ── the probe ──────────────────────────────────────────────────────────────
local function tool_frame(name)
    if name == "forge-plan" then return '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"expert_capability","arguments":{}}}' end
    if name == "project-info" then return '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"project_type","arguments":{}}}' end
    return '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
end
local function tool_text_ok(name, t)
    if name == "forge-plan" then
        if t:sub(1, 23) == "expert_capability: now=" then
            return not (t:find("^expert_capability: now=none") or t:find("^expert_capability: now=stale%-binary"))
        end
        return false
    end
    return t ~= ""
end
local function frames(out)
    local res, n = {}, 0
    for _, l in ipairs(text.lines(out)) do
        n = n + 1
        if n > PROBE_MAXLINES then break end
        local ok, v = pcall(json.parse, l)
        if ok and is_obj(v) then res[#res + 1] = v end
    end
    return res
end
local function base_ok(f, id) return f.jsonrpc == "2.0" and absent(f.error) and f.id == id end
local function init_ok(fs_)
    for _, f in ipairs(fs_) do
        if base_ok(f, 1) and is_obj(f.result) and type(f.result.protocolVersion) == "string"
            and type(get(f.result.serverInfo, "name")) == "string" then return true end
    end
    return false
end
local function tool_ok(name, fs_)
    for _, f in ipairs(fs_) do
        if base_ok(f, 2) then
            if name == "forge-plan" or name == "project-info" then
                local r = f.result
                if is_obj(r) and alt(r.isError, false) ~= true and is_arr(r.content)
                    and is_obj(r.content[1]) and r.content[1].type == "text" and type(r.content[1].text) == "string"
                    and r.content[1].text ~= "" then
                    return tool_text_ok(name, r.content[1].text)
                end
            elseif is_arr(get(f.result, "tools")) then
                return true
            end
        end
    end
    return false
end
local function probe(name, argv, extra_env)
    local e = { PATH = env.get("PATH"), HOME = HOME }
    for k, v in pairs(extra_env) do e[k] = v end
    local called, r = pcall(proc.run, { argv = argv, env = e, stdin = INIT_FRAME .. "\n" .. INITIALIZED_NOTIF .. "\n" .. tool_frame(name) .. "\n",
        timeout_ms = PROBE_TIMEOUT * 1000 })
    if not called then
        -- the door refuses some registrations outright: a credential-shaped env name
        -- (2029-39bt) never reaches a child. That is this expert unlaunchable as
        -- registered — DOWN at the registration stage, named, never a script error.
        log.raw("  " .. name .. ": the runner refused to launch it as registered: " .. tostring(r):gsub("\n.*", ""))
        return "registration"
    end
    local fs_ = frames(r.stdout or "")
    if not init_ok(fs_) then return "handshake-dead" end
    if not tool_ok(name, fs_) then return "tool-call-dead" end
    return "ok"
end

-- ── main ───────────────────────────────────────────────────────────────────
local names = {}
for n in (EXPECTED .. ","):gmatch("([^,]*),") do if n ~= "" then names[#names + 1] = n end end

local regf = registration_file()
if not regf then
    for _, n in ipairs(names) do health_record(n, "absent") end
    verdict.emit("absent:not-registered", 2)
end
local ok_r, reg = pcall(json.parse, run({ "cat", regf }).stdout or "")
if not ok_r then reg = {} end

local windows = PROBE_OS:match("^MINGW") or PROBE_OS:match("^MSYS") or PROBE_OS:match("^CYGWIN") or PROBE_OS:match("^Windows") or PROBE_OS == "windows"
local registered, down = 0, {}
for _, name in ipairs(names) do
    local e = entry(reg, name)
    if absent(e) or e == false then
        health_record(name, "absent")
    else
        registered = registered + 1
        local argv0 = (is_obj(e) and type(e.command) == "string") and e.command or ""
        local launcher, override = argv0, nil
        if windows and argv0 == "bash" then
            local hb = harness_bash_launcher()
            if hb then override, launcher = hb, hb end
        end
        local argv = server_argv(e, override)
        local t0 = time.now_ms()
        if not argv then
            health_record(name, "down", 0, "registration", launcher ~= "" and launcher or "-")
            down[#down + 1] = name
        else
            local depth = probe(name, argv, server_env(e))
            local ms = math.floor((time.now_ms() - t0) / 1000) * 1000
            if depth == "ok" then
                health_record(name, "up", ms, "full", launcher)
            elseif depth == "registration" then
                health_record(name, "down", ms, "registration", launcher); down[#down + 1] = name
            elseif depth == "handshake-dead" then
                health_record(name, "down", ms, "handshake", launcher); down[#down + 1] = name
            else
                health_record(name, "down", ms, "tool-call", launcher); down[#down + 1] = name
            end
        end
    end
end

if registered == 0 then verdict.emit("absent:not-registered", 2) end
if #down > 0 then verdict.emit("down:" .. table.concat(down, ","), 1) end
verdict.emit("ok:experts-healthy", 0)
