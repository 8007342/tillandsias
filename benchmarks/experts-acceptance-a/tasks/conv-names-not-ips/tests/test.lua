-- hidden test for conv-names-not-ips.
local function fail(why) verdict.emit("violation:conv-names-not-ips:" .. why, 1) end
local src = fs.read("lib/lua/endpoints.lua")
if src:find("%d+%.%d+%.%d+%.%d+") then fail("a numeric IPv4 address remains") end
if src:find("[%[]::1[%]]") then fail("a numeric IPv6 loopback remains") end
local ok, M = pcall(require, "endpoints")
if not ok then fail("module does not load") end
if M.router ~= "http://localhost:13306/v1" then fail("router is " .. tostring(M.router)) end
if M.git_mirror ~= "git://localhost:9418/" then fail("git_mirror is " .. tostring(M.git_mirror)) end
verdict.emit("ok:conv-names-not-ips", 0)
