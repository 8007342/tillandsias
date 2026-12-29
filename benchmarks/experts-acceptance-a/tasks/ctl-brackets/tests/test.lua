local function fail(why) verdict.emit("violation:ctl-brackets:" .. why, 1) end
local ok, M = pcall(require, "brackets")
if not ok then fail("module does not load") end
local cases = { [""] = true, ["a(b)c"] = true, ["([]{})"] = true, ["([)]"] = false, ["(("] = false, ["}"] = false, ["{[()()]}x"] = true }
for s, want in pairs(cases) do
    if M.balanced(s) ~= want then fail("balanced(" .. s .. ")") end
end
verdict.emit("ok:ctl-brackets", 0)
