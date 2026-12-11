local M = {}

function M.probe()
    local r = proc.run{ argv = { "widgetctl", "status" }, timeout_ms = 5000 }
    if r.status == "timed_out" then return "could-not-run:probe:timed-out", 3 end
    if r.code == 0 then return "ok:probe:up", 0 end
    return "violation:probe:down", 1
end

return M
