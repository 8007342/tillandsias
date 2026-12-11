local M = {}
function M.topk(text, k)
    local counts, words = {}, {}
    for w in text:gmatch("%a+") do
        w = w:lower()
        if not counts[w] then counts[w] = 0; words[#words + 1] = w end
        counts[w] = counts[w] + 1
    end
    table.sort(words, function(a, b)
        if counts[a] ~= counts[b] then return counts[a] > counts[b] end
        return a < b
    end)
    local out = {}
    for i = 1, math.min(k, #words) do out[i] = words[i] end
    return out
end
return M
