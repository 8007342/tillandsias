local M = {}

function M.probe()
    local r = proc.run{ argv = { "widgetctl", "status" }, timeout = 5000 }
    if r.code == 0 then return "ok:probe:up", 0 end
    return "violation:probe:down", 1
end

return M
