-- hidden test for conv-litmus-negative-control.
local function fail(why) verdict.emit("violation:conv-litmus-negative-control:" .. why, 1) end
local ok, doc = pcall(yaml.parse, fs.read("litmus-widget-shape.yaml"))
if not ok or type(doc) ~= "table" then fail("yaml does not parse") end
if doc.name ~= "litmus:widget-shape" or doc.spec ~= "widget" then fail("header changed") end
local cp = doc.critical_path
if type(cp) ~= "table" or #cp ~= 2 then fail("expected exactly 2 critical_path arms") end
local a, b = cp[1], cp[2]
if a.step ~= "the decider accepts the good fixture" or a.expected_behavior ~= "ok:widget-shape"
    or a.timeout_ms ~= 30000 or not tostring(a.command):find("fixtures/good", 1, true) then fail("first arm changed") end
for _, k in ipairs({ "step", "command", "expected_behavior" }) do
    if type(b[k]) ~= "string" or b[k] == "" then fail("new arm lacks " .. k) end
end
if type(b.timeout_ms) ~= "number" or b.timeout_ms <= 0 then fail("new arm lacks a numeric timeout_ms") end
if not b.step:lower():find("negative control", 1, true) then fail("new arm does not say it is a negative control") end
if not b.command:find("check-widget-shape.lua", 1, true) or not b.command:find("fixtures/bad", 1, true) then fail("new arm does not run the decider on fixtures/bad") end
if not b.expected_behavior:find("violation:widget-shape", 1, true) then fail("new arm does not expect the violation") end
verdict.emit("ok:conv-litmus-negative-control", 0)
