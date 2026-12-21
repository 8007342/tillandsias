-- A stub lane for test-tillandsias-mcp-call.lua (order 3036-4fey): served
-- per connection by `socat UNIX-LISTEN:<sock>,fork EXEC:'lua <this>'`. It
-- answers like the real lane (tray/mod.rs serve_mcp_connection): one line
-- per request, nothing for a notification, and the connection stays open.
-- The tool name picks the answer: ok.*, iserror.*, rpcerror.*, slow.*.
io.stdout:setvbuf("line")
for line in io.lines() do
    local id = line:match('"id":(%d+)')
    local tool = line:match('"name":"([^"]+)"')
    if line:find('"method":"initialize"', 1, true) then
        io.write('{"jsonrpc":"2.0","id":', id, ',"result":{"serverInfo":{"name":"tillandsias-host-services"}}}\n')
    elseif line:find('"method":"tools/call"', 1, true) then
        local echoed = line:match('"arguments":(.-)}}$') or ""
        if tool:match("^slow%.") then os.execute("sleep 2") end
        if tool:match("^iserror%.") then
            io.write('{"jsonrpc":"2.0","id":', id, ',"result":{"isError":true,"content":[{"type":"text","text":"studio is not running"}]}}\n')
        elseif tool:match("^rpcerror%.") then
            io.write('{"jsonrpc":"2.0","id":', id, ',"error":{"code":-32601,"message":"unknown tool"}}\n')
        else
            io.write('{"jsonrpc":"2.0","id":', id, ',"result":{"content":[{"type":"text","text":"ran ', tool, ' with ',
                (echoed:gsub('\\', '\\\\'):gsub('"', '\\"')), ' \\u00e9"}]}}\n')
        end
    end
end
