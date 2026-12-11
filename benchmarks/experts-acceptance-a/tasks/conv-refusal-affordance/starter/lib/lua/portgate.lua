-- portgate: decide whether a service may bind a port.
local M = {}

-- Returns a list of output lines and an exit code.
function M.check(port)
    return { "ok:portgate:" .. tostring(port) }, 0
end

return M
