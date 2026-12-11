-- portgate: decide whether a service may bind a port.
local M = {}

-- Returns a list of output lines and an exit code.
function M.check(port)
    if port < 1024 then
        return {
            "refused:privileged-port:" .. tostring(port),
            "  why: ports below 1024 need root, and services here run rootless",
            "  remedy: pick a port of 1024 or above and publish it by name",
        }, 1
    end
    return { "ok:portgate:" .. tostring(port) }, 0
end

return M
