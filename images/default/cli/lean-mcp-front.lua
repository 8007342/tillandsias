-- lean-mcp-front.lua — the agent's Lean MCP server while its image is prepared
-- (order 2998-pend). `cli/lean` runs it for `lean-mcp` in a Lean project.
--
-- The host builds the tillandsias-lean image (~3 GB) on first use. A harness
-- gives an MCP server about 30 s to answer `initialize`, so the first session
-- of every Lean project lost the server. This front answers at once, starts the
-- lane client behind itself, and steps aside when the real server is up:
--
--   initialize           answered here from the snapshot; the same request is
--                        sent on to the real server, whose answer is dropped
--   tools/list and the   answered from the snapshot until the real server is
--   other list requests  ready, so the agent sees the real tools from the start
--   tools/call           waits CALL_WAIT_S for the real server, then answers with
--                        the lane client's own progress or refusal line
--   once ready           every line goes through unread
--
-- The snapshot (lean-mcp-snapshot.jsonl) is the pinned lean-lsp-mcp's own
-- replies: one line per method, `<method><TAB><result JSON>`.
--
-- Three processes share a directory of marker files:
--   front  (this mode)  reads the harness's stdin, writes to the lane client
--   out    reads the lane client's stdout: drops the answer to the front's own
--          initialize, marks `ready`, then copies. Until `ready` only the front
--          writes to the harness, afterwards only `out` does.
--   err    copies the lane client's stderr and keeps its last line in `said`
--
-- Stock Lua 5.4, no modules.
--
-- @trace spec:lean-forge-toolchain, order:2998-pend

local OWN_ID = '"tillandsias-lean-init"'
local CALL_WAIT_S = tonumber(os.getenv("TILLANDSIAS_LEAN_MCP_CALL_WAIT_S") or "") or 10
local BUSY = 75 -- the lane client's EX_TEMPFAIL: not ready yet, not an error

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function read(p)
    local f = io.open(p, "r"); if not f then return nil end
    local s = f:read("a"); f:close(); return s
end
local function write(p, s)
    local f = io.open(p, "w"); if not f then return false end
    f:write(s or ""); f:close(); return true
end

-- The raw values of a JSON object's own members, and where each one is. Nested
-- objects are stepped over: a tool argument named "id" is not the request's id.
local function members(line)
    local at, depth, key, from, found = 1, 0, nil, nil, {}
    local function close(stop)
        if key and from then
            local raw = line:sub(from, stop)
            local lead = #raw:match("^%s*")
            raw = raw:match("^%s*(.-)%s*$")
            found[key] = { raw = raw, from = from + lead, to = from + lead + #raw - 1 }
        end
        key, from = nil, nil
    end
    while at <= #line do
        local c = line:sub(at, at)
        if c == '"' then
            local stop = at + 1
            while stop <= #line do
                local d = line:sub(stop, stop)
                if d == "\\" then stop = stop + 2 elseif d == '"' then break else stop = stop + 1 end
            end
            if depth == 1 and not from then key = key or line:sub(at + 1, stop - 1) end
            at = stop + 1
        else
            if c == "{" or c == "[" then
                depth = depth + 1
            elseif c == "}" or c == "]" then
                if depth == 1 then close(at - 1) end
                depth = depth - 1
            elseif depth == 1 and c == ":" and key and not from then
                from = at + 1
            elseif depth == 1 and c == "," then
                close(at - 1)
            end
            at = at + 1
        end
    end
    return found
end

local function json_string(s)
    return '"' .. s:gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" end
        return string.format("\\u%04x", c:byte())
    end) .. '"'
end

-- ── the instructions the agent is given ────────────────────────────────────
-- ORDER 3073-mlsr. The pinned server's instructions advertise its remote search
-- tools, which the forge turns off (LEAN_MCP_DISABLED_TOOLS, toolchain_exec.rs
-- LEAN_DISABLED_TOOLS): tools/list never has them, so agents grepped Mathlib
-- instead. Every instruction line that names a disabled tool is dropped, and
-- the search section points at the project's own search (forge-plan MCP
-- mathlib_search). The snapshot stays the server's own reply; this runs on it.
local DISABLED_DEFAULT = "lean_leansearch,lean_loogle,lean_leanfinder,lean_hammer_premise"
-- DRAFT (3073-mlsr): agent-facing wording, awaiting the operator's OK.
local SEARCH_LINES = {
    "## Mathlib search",
    "- **mathlib_search** (forge-plan MCP): a lemma or definition in words, by a likely name, or for a goal. Local: the project's lean-search service with its lean-finder layer. Use it instead of grepping .lake/packages/mathlib.",
    "- The remote search tools of this server (leansearch, loogle, leanfinder, hammer_premise) are turned off in this forge.",
}
-- DRAFT (3073-mlsr): follows the decision tree's first (local) step.
local SEARCH_STEP = '2. "I need a lemma that says X" / "What closes this goal?" -> mathlib_search (query, or goal)'

local function disabled_tools()
    local list = os.getenv("LEAN_MCP_DISABLED_TOOLS")
    if list == nil or list == "" then list = DISABLED_DEFAULT end
    local t = {}
    for n in list:gmatch("[^,%s]+") do t[#t + 1] = n end
    return t
end


-- `init` is the raw initialize result; the instructions value is rewritten in
-- place, as JSON text (lines are the two characters `\n` there).
local function served_instructions(init)
    local m = members(init).instructions
    if not m then return init end
    local body = m.raw:match('^"(.*)"$')
    if not body then return init end
    local off = disabled_tools()
    local kept, tree = {}, false
    for seg in (body .. "\\n"):gmatch("(.-)\\n") do
        local named = false
        for _, n in ipairs(off) do
            if seg:find(n, 1, true) then named = true; break end
        end
        if seg == "## Search Tools (rate limited)" then
            for _, l in ipairs(SEARCH_LINES) do kept[#kept + 1] = json_string(l):match('^"(.*)"$') end
        elseif not named then
            kept[#kept + 1] = seg
            if seg == "## Search Decision Tree" then tree = true
            elseif tree and seg:match("^1%. ") then
                kept[#kept + 1] = json_string(SEARCH_STEP):match('^"(.*)"$'); tree = false
            end
        end
    end
    return init:sub(1, m.from - 1) .. '"' .. table.concat(kept, "\\n") .. '"' .. init:sub(m.to + 1)
end

-- ── out: the lane client's stdout ─────────────────────────────────────────

local function filter_out(dir, front)
    local ready = false
    for line in io.stdin:lines() do
        if ready then
            io.stdout:write(line, "\n"); io.stdout:flush()
        else
            local m = members(line)
            if m.id and m.id.raw == OWN_ID then
                if not m.result then break end
                ready = true
                write(dir .. "/ready")
            end
        end
    end
    if not ready then
        write(dir .. "/failed")
    elseif not read(dir .. "/closing") and (read("/proc/" .. front .. "/cmdline") or ""):find("lean", 1, true) then
        -- The server ended mid-session: end the front too, so the harness sees
        -- its server exit instead of a request that is never answered.
        os.execute("kill " .. front .. " 2>/dev/null")
    end
end

local function filter_err(dir)
    for line in io.stdin:lines() do
        if line:match("%S") then write(dir .. "/said", line) end
        io.stderr:write(line, "\n"); io.stderr:flush()
    end
end

-- ── front ─────────────────────────────────────────────────────────────────

-- Returns false when the snapshot is missing, so the caller can start the
-- server the plain way.
local function serve(opts)
    local snapshot = {}
    for line in (read(opts.snapshot) or ""):gmatch("[^\n]+") do
        local method, result = line:match("^([%w/]+)\t(.+)$")
        if method then snapshot[method] = result end
    end
    if not (snapshot.initialize and snapshot["tools/list"]) then return false end
    snapshot.initialize = served_instructions(snapshot.initialize)
    local h = io.popen("mktemp -d 2>/dev/null")
    local dir = h and h:read("l") or nil
    if h then h:close() end
    local pid = (read("/proc/self/stat") or ""):match("^(%d+)")
    if not dir or dir == "" or not pid then return false end

    local server, first, passing = nil, nil, false
    local function is(marker) return read(dir .. "/" .. marker) ~= nil end
    local function start()
        for _, m in ipairs({ "ready", "failed", "said", "code" }) do os.remove(dir .. "/" .. m) end
        local me = q(opts.lua) .. " " .. q(opts.self)
        -- The client runs beside the shell so its pid is known; `<&4` keeps the
        -- pipe as its stdin, which a background job would otherwise lose.
        server = io.popen("{ { exec 4<&0; " .. opts.command .. " <&4 4<&- 3>&- & echo $! >" .. q(dir .. "/pid")
            .. "; exec 4<&-; wait $!; echo $? >" .. q(dir .. "/code") .. "; } 2>&1 1>&3 | "
            .. me .. " err " .. q(dir) .. " 3>&-; } 3>&1 | " .. me .. " out " .. q(dir) .. " " .. pid, "w")
        server:write(first, "\n"); server:flush()
    end
    local function forward(line)
        if not passing then
            passing = true
            server:write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
        end
        server:write(line, "\n"); server:flush()
    end
    local function reply(id, result)
        io.stdout:write('{"jsonrpc":"2.0","id":', id, ',"result":', result, "}\n"); io.stdout:flush()
    end

    for line in io.stdin:lines() do
        if passing then
            forward(line)
        elseif line:match("%S") then
            local m = members(line)
            local id = m.id and m.id.raw
            local method = m.method and m.method.raw:match('^"(.*)"$') or ""
            if method == "initialize" and id then
                local wanted = m.params and members(m.params.raw).protocolVersion
                local result = snapshot.initialize
                if wanted then
                    local own = members(result).protocolVersion
                    result = result:sub(1, own.from - 1) .. wanted.raw .. result:sub(own.to + 1)
                end
                reply(id, result)
                if not first then
                    first = line:sub(1, m.id.from - 1) .. OWN_ID .. line:sub(m.id.to + 1)
                    start()
                end
            elseif not id then
                -- A notification: the real server gets its own `initialized`.
            elseif not first then
                io.stdout:write('{"jsonrpc":"2.0","id":', id,
                    ',"error":{"code":-32600,"message":"initialize first"}}\n')
                io.stdout:flush()
            elseif is("ready") then
                forward(line)
            elseif method == "ping" then
                reply(id, "{}")
            elseif snapshot[method] then
                reply(id, snapshot[method])
            else
                if is("failed") then start() end
                local waited = 0
                while waited < CALL_WAIT_S and not is("ready") and not is("failed") do
                    os.execute("sleep 0.5"); waited = waited + 0.5
                end
                if is("ready") then
                    forward(line)
                else
                    local said = (read(dir .. "/said") or ""):gsub("%s+$", "")
                    if said == "" then said = "Preparing Lean (one time, a few minutes)" end
                    local busy = not is("failed") or tonumber(read(dir .. "/code") or "") == BUSY
                    reply(id, '{"content":[{"type":"text","text":' .. json_string(said) .. '}],"isError":'
                        .. tostring(not busy) .. "}")
                end
            end
        end
    end

    write(dir .. "/closing")
    if server and is("ready") then
        server:close()
    elseif server then
        -- Still preparing: the client is not reading its stdin, so end it here.
        -- The host's image build goes on and serves the next session.
        local client = (read(dir .. "/pid") or ""):match("%d+")
        if client then os.execute("kill " .. client .. " 2>/dev/null") end
    end
    os.execute("rm -rf " .. q(dir))
    os.exit(0, false)
end

if arg and arg[1] == "out" and arg[3] then
    filter_out(arg[2], arg[3])
elseif arg and arg[1] == "err" and arg[2] then
    filter_err(arg[2])
else
    return { serve = serve, members = members, served_instructions = served_instructions }
end
