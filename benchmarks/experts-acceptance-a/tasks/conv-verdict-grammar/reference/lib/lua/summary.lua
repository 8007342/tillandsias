local M = {}

function M.verdict(name, checked, failures)
    if checked == nil then
        return "could-not-run:" .. name .. ":" .. tostring(failures[1]), 3
    end
    if #failures == 0 then
        return "ok:" .. name .. ":" .. tostring(checked) .. " checked", 0
    end
    return "violation:" .. name .. ":" .. table.concat(failures, ","), 1
end

return M
