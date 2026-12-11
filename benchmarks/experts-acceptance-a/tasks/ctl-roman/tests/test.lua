local function fail(why) verdict.emit("violation:ctl-roman:" .. why, 1) end
local ok, M = pcall(require, "roman")
if not ok then fail("module does not load") end
local cases = { I = 1, IV = 4, IX = 9, XIV = 14, XL = 40, MCMXCIV = 1994, MMMCMXCIX = 3999, CDXLIV = 444 }
for r, n in pairs(cases) do
    if M.to_int(r) ~= n then fail("to_int(" .. r .. ")") end
    if M.from_int(n) ~= r then fail("from_int(" .. n .. ")") end
end
verdict.emit("ok:ctl-roman", 0)
