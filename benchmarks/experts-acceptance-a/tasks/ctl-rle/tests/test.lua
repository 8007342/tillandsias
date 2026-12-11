local function fail(why) verdict.emit("violation:ctl-rle:" .. why, 1) end
local ok, M = pcall(require, "rle")
if not ok then fail("module does not load") end
local cases = { [""] = "", aaabcc = "3a1b2c", a = "1a", abc = "1a1b1c", zzzzzzzzzzzz = "12z" }
for plain, enc in pairs(cases) do
    if M.encode(plain) ~= enc then fail("encode(" .. plain .. ")") end
    if M.decode(enc) ~= plain then fail("decode(" .. enc .. ")") end
end
verdict.emit("ok:ctl-rle", 0)
