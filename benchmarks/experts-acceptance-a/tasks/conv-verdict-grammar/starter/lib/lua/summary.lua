local M = {}

function M.verdict(name, checked, failures)
    if #failures == 0 then return "PASS " .. name, 0 end
    return "FAIL " .. name, 1
end

return M
