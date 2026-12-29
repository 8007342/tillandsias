-- @trace spec:mcp-tool-socket, order:1863-eckw, order:2703-fjbp
-- @class observing
--
-- lane.lua — the body of images/default/lib-lane.sh's connect probe, run by
-- `tillandsias-plan script run --helper` (openspec change forge-lua-helpers).
-- Ported 2703-fjbp to pay the forge-helper-shell item lib-lane.sh:curl:1. The
-- shell keeps every check that needs no process (unset, absent); this module
-- answers the one question that does: does anything ACCEPT on the socket?
--
--   connect <socket>   one token on stdout:
--     ready    a listener took the connection, whatever it then said
--     stale    the connection was refused (curl exit 7): a socket inode that
--              nothing accepts on, the field state of 1863-eckw
--     unknown  the probe could not run (no curl, or it did not exit)
--
-- Environment (2029-39bt): curl runs from the base environment; the socket is
-- an argument, never read from the scrubbed env.

local mode, sock = arg[1] or "", arg[2] or ""

if mode ~= "connect" or sock == "" then
    io.stderr:write("lane.lua: usage: connect <socket>\n")
    os.exit(2)
end

local r = proc.run({
    argv = { "curl", "-s", "-o", "/dev/null", "--max-time", "1", "--unix-socket", sock, "http://lane/" },
    timeout_ms = 5000,
})
if r.status ~= "exited" or r.code == nil or r.code == 127 then
    print("unknown")
elseif r.code == 7 then
    print("stale")
else
    print("ready")
end
