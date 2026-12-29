local M = {}
local OPEN = { [")"] = "(", ["]"] = "[", ["}"] = "{" }
function M.balanced(s)
    local stack = {}
    for c in s:gmatch(".") do
        if c == "(" or c == "[" or c == "{" then
            stack[#stack + 1] = c
        elseif OPEN[c] then
            if stack[#stack] ~= OPEN[c] then return false end
            stack[#stack] = nil
        end
    end
    return #stack == 0
end
return M
