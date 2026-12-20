local M = {}
local V = { I = 1, V = 5, X = 10, L = 50, C = 100, D = 500, M = 1000 }
local T = { { 1000, "M" }, { 900, "CM" }, { 500, "D" }, { 400, "CD" }, { 100, "C" }, { 90, "XC" },
    { 50, "L" }, { 40, "XL" }, { 10, "X" }, { 9, "IX" }, { 5, "V" }, { 4, "IV" }, { 1, "I" } }
function M.to_int(s)
    local total = 0
    for i = 1, #s do
        local v, nx = V[s:sub(i, i)], V[s:sub(i + 1, i + 1)]
        if nx and nx > v then total = total - v else total = total + v end
    end
    return total
end
function M.from_int(n)
    local out = {}
    for _, p in ipairs(T) do
        while n >= p[1] do out[#out + 1] = p[2]; n = n - p[1] end
    end
    return table.concat(out)
end
return M
