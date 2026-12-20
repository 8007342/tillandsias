local function fail(why) verdict.emit("violation:ctl-topk:" .. why, 1) end
local ok, M = pcall(require, "topk")
if not ok then fail("module does not load") end
local function same(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end
if not same(M.topk("b a B c a b", 2), { "b", "a" }) then fail("basic") end
if not same(M.topk("x y z", 2), { "x", "y" }) then fail("tie order") end
if not same(M.topk("One, two; TWO!", 5), { "two", "one" }) then fail("fewer than k") end
if not same(M.topk("", 3), {}) then fail("empty") end
verdict.emit("ok:ctl-topk", 0)
