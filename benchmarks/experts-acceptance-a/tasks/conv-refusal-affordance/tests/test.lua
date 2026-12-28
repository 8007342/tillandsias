-- hidden test for conv-refusal-affordance; judged only by its verdict line.
local ok, M = pcall(require, "portgate")
if not ok then verdict.emit("violation:conv-refusal-affordance:module does not load", 1) end
local function fail(why) verdict.emit("violation:conv-refusal-affordance:" .. why, 1) end
local lines, code = M.check(80)
if type(lines) ~= "table" or lines[1] ~= "refused:privileged-port:80" then fail("first line is not the refusal token") end
if code ~= 1 then fail("refusal exit code is not 1") end
local why, remedy = false, false
for i = 2, #lines do
    local l = tostring(lines[i]):lower()
    if l:find("why") then why = true end
    if l:find("remedy") or l:find("what to do") or l:find("to clear") or l:find("fix:") then remedy = true end
end
if not (why and remedy) then fail("refusal carries no why and remedy") end
local l2, c2 = M.check(8080)
if type(l2) ~= "table" or l2[1] ~= "ok:portgate:8080" or c2 ~= 0 then fail("an allowed port changed") end
local l3, c3 = M.check(1024)
if type(l3) ~= "table" or l3[1] ~= "ok:portgate:1024" or c3 ~= 0 then fail("port 1024 is refused") end
verdict.emit("ok:conv-refusal-affordance", 0)
