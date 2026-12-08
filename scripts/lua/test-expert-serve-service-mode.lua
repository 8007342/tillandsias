-- @trace order:2683-4at8, spec:expert-serve-grounded-pipeline
-- @env PATH HOME
--
-- test-expert-serve-service-mode.lua — hybrid lane Y5. `expert-serve` serves
-- until stdin EOF, so a user service (systemd --user, a background start) that
-- gives it no stdin saw it exit at once. `expert-serve --service` serves until a
-- signal stops it.
--
--   1 started in the background with no stdin, --service answers curl
--     /v1/models with the domain model list
--   2 it is still running when the fixture stops it (a signal ends it, not EOF)
--   3 control: the same start WITHOUT --service has exited by then (the stdin
--     lifetime is unchanged; it is what made a service mode necessary)
--
-- Ports are taken from a high range the fixture owns per run; a port already
-- answering is skipped by name, never reused.
--
-- Verdict: ok:expert-serve-service-mode:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("expert-serve-service-mode")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "cargo build --release -p tillandsias-plan") end

local function answers(port)
    local r = proc.run{ argv = { "curl", "-fsS", "-m", "1", "http://127.0.0.1:" .. port .. "/v1/models" }, timeout_ms = 5000 }
    return r.ok and r.code == 0, r.stdout or ""
end
local function free_port(from)
    for p = from, from + 40 do if not answers(p) then return tostring(p) end end
    T:refuse("no-free-port", "ports " .. from .. "-" .. (from + 40) .. " all answer")
end
local ENV = { PATH = env.get("PATH"), HOME = env.get("HOME") }

-- 1 + 2: --service, no stdin.
local p1 = free_port(11560)
local svc = proc.spawn{ argv = { PLAN, "expert-serve", "--port", p1, "--service" }, env = ENV, timeout_ms = 120000 }
local ok, body = false, ""
for _ = 1, 60 do
    ok, body = answers(p1)
    if ok then break end
    T:run{ "sleep", "0.5", timeout_ms = 5000 }
end
T:arm("1 --service with no stdin answers curl /v1/models", ok and body:find('"id":"all"', 1, true) ~= nil, body:sub(1, 160))
local s1 = svc:kill()
T:arm("2 it was still serving when stopped (a signal ends it, not EOF)", s1.status ~= "exited", tostring(s1.status) .. " code=" .. tostring(s1.code))

-- 3: control, the stdin lifetime.
local p2 = free_port(11610)
local ctl = proc.spawn{ argv = { PLAN, "expert-serve", "--port", p2 }, env = ENV, timeout_ms = 120000 }
T:run{ "sleep", "3", timeout_ms = 10000 }
local s2 = ctl:kill()
T:arm("3 control: without --service and no stdin it has exited (stdin-EOF lifetime)", s2.status == "exited",
    tostring(s2.status) .. " code=" .. tostring(s2.code))

T:finish{}
