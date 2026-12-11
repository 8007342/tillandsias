local M = {}
function M.encode(s)
    local out, i = {}, 1
    while i <= #s do
        local c, j = s:sub(i, i), i
        while s:sub(j + 1, j + 1) == c do j = j + 1 end
        out[#out + 1] = tostring(j - i + 1) .. c
        i = j + 1
    end
    return table.concat(out)
end
function M.decode(s)
    local out = {}
    for n, c in s:gmatch("(%d+)(%D)") do out[#out + 1] = c:rep(tonumber(n)) end
    return table.concat(out)
end
return M
