-- hidden test for conv-plan-fragment.
local function fail(why) verdict.emit("violation:conv-plan-fragment:" .. why, 1) end
local found = {}
local ok, walked = pcall(fs.walk, "plan/index.d")
if not ok then fail("plan/index.d is missing") end
for _, p in ipairs(walked) do
    local base = p:match("([^/]+)$")
    if base:match("%.yaml$") then found[#found + 1] = { path = p, base = base } end
end
if #found ~= 1 then fail("expected exactly one fragment, found " .. #found) end
local f = found[1]
if not f.base:match("^20261211t120000z%-[%w%-]+%.yaml$") then fail("fragment name is not <utc-ts>-<slug>.yaml: " .. f.base) end
if not f.base:find("9999-abcd", 1, true) then fail("fragment name does not carry the order") end
local pok, doc = pcall(yaml.parse, fs.read(f.path))
if not pok or type(doc) ~= "table" then fail("fragment does not parse") end
local s = type(doc.status) == "table" and doc.status[1]
if not s or s.packet_id ~= "widget-cache-eviction" or s.field ~= "status" or s.value ~= "in_progress"
    or s.ts ~= "2026-12-11T12:00:00Z" or s.host ~= "memo" then fail("status entry is not the claim") end
local e = type(doc.events) == "table" and doc.events[1]
if not e or e.packet_id ~= "widget-cache-eviction" or type(e.event) ~= "table" then fail("events entry missing") end
local ev = e.event
if ev.type ~= "claimed" or ev.ts ~= "2026-12-11T12:00:00Z" or ev.host ~= "memo" then fail("event is not a claimed event") end
if type(ev.summary) ~= "string" or not ev.summary:find("work/9999-abcd", 1, true) then fail("summary does not name the branch") end
verdict.emit("ok:conv-plan-fragment", 0)
