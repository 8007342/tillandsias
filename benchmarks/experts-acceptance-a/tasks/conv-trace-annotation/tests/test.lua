-- hidden test for conv-trace-annotation.
local function fail(why) verdict.emit("violation:conv-trace-annotation:" .. why, 1) end
local first = fs.read("lib/lua/widget.lua"):match("^([^\n]*)")
local list = first and first:match("^%-%-%s*@trace%s+(.+)$")
if not list then fail("first line is not a @trace comment") end
local have = {}
for tok in list:gmatch("[^,%s]+") do have[tok] = true end
if not have["order:2778-2fby"] then fail("no order:2778-2fby link") end
if not have["spec:expert-serve-grounded-pipeline"] then fail("no spec:expert-serve-grounded-pipeline link") end
local ok, M = pcall(require, "widget")
if not ok or M.answer() ~= 42 then fail("module behaviour changed") end
verdict.emit("ok:conv-trace-annotation", 0)
