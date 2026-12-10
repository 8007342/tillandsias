-- @trace order:2694-wkz5, order:2693-zfgk
-- @env TILLANDSIAS_CONTROL_SOCKET
-- @read-env TILLANDSIAS_CONTROL_SOCKET
--
-- forge-plan-resources.lua — the in-forge forge-plan MCP's resources/* relay.
--
-- forge-plan://capability (the capability record, CAP) is served by the tray on
-- this forge's lane socket, mounted at $TILLANDSIAS_CONTROL_SOCKET
-- (/run/host/tillandsias-mcp/mcp.sock). forge-plan.sh hands every resources/*
-- request line here unchanged; this relays it over the socket and prints the
-- lane's reply line verbatim on stdout, which is forge-plan's stdout.
--
-- resources/subscribe for the URI keeps the connection open after the reply
-- and prints every notifications/resources/updated for it (cap_changed) until
-- the lane closes. forge-plan.sh runs that one in the background.
--
-- Sockets only: fs.connect_unix connects AF_UNIX inside the declared read root
-- and nothing else.
--
-- Usage: tillandsias-plan script run --helper forge-plan-resources.lua -- '<json-rpc line>'

local URI = "forge-plan://capability"
local REPLY_TIMEOUT_MS = 15000

local function out(line)
    io.write(line, "\n")
    io.stdout:flush()
end

local line = arg and arg[1] or ""
local okp, req = pcall(json.parse, line)
if not okp or type(req) ~= "table" or type(req.method) ~= "string" then
    return
end
local method = req.method
local id_json = req.id ~= nil and json.encode(req.id) or "null"

local function reply(body)
    out('{"jsonrpc":"2.0","id":' .. id_json .. "," .. body .. "}")
end

local function refuse(code, msg)
    io.stderr:write(msg, "\n")
    if req.id ~= nil then
        reply('"error":' .. json.encode({ code = code, message = msg }))
    end
end

local sock = env.get("TILLANDSIAS_CONTROL_SOCKET")
local okc, conn = false, nil
if sock and sock ~= "" then
    okc, conn = pcall(fs.connect_unix, sock)
end
if not okc then
    -- No lane: nothing to serve. An empty list is the truth; a read is not.
    if method == "resources/list" then
        reply('"result":{"resources":[]}')
    elseif method == "resources/templates/list" then
        reply('"result":{"resourceTemplates":[]}')
    else
        refuse(-32002, "refused:no-lane-socket:forge-plan-resources")
    end
    return
end

conn:send(line)
if req.id == nil then
    conn:close()
    return
end

-- The reply is the line carrying our id and no method.
while true do
    local got, why = conn:recv_line(REPLY_TIMEOUT_MS)
    if not got then
        refuse(-32000, "refused:lane-" .. tostring(why) .. ":forge-plan-resources")
        conn:close()
        return
    end
    local okr, msg = pcall(json.parse, got)
    if okr and type(msg) == "table" and msg.method == nil and msg.id ~= nil
        and json.encode(msg.id) == id_json then
        out(got)
        break
    end
end

local subscribed = method == "resources/subscribe" and type(req.params) == "table"
    and req.params.uri == URI
if not subscribed then
    conn:close()
    return
end

-- cap_changed relay: block until the lane closes.
while true do
    local got = conn:recv_line()
    if not got then
        break
    end
    local okr, msg = pcall(json.parse, got)
    if okr and type(msg) == "table" and msg.method == "notifications/resources/updated"
        and type(msg.params) == "table" and msg.params.uri == URI then
        out(got)
    end
end
conn:close()
