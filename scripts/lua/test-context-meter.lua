#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2685-8mn5
--
-- test-context-meter.lua — the context meter (scripts/lua/context-meter.lua)
-- must count chars EXACTLY as the router does (JSON.stringify(...).length,
-- UTF-16 code units), and must never pass an estimate off as a measurement.
--
-- The expected chars below were computed by node's JSON.stringify on the same
-- bodies (yoga 2026-12-07), not by the meter: a meter counting bytes reads the
-- chat body as 140, not 134 (é and ☕ are multi-byte, 𝔸 is two UTF-16 units).
-- The exact-token arm needs a llama-server and is not here; it is measured by
-- hand and recorded in the PR (2685-8mn5).
--
-- Verdict: ok:context-meter-fixture:<n> | violation:context-meter-fixture:<failed>/<n>

local fixture = require "common.fixture"
local root = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then verdict.emit("could-not-run:context-meter-fixture:no-plan-binary", 3) end

local DIR = "target/context-meter-fixture"
fs.mkdir("target")
fs.mkdir(DIR)
local CHAT = '{"messages":[{"role":"system","content":"You are a helpful assistant. Café ☕ 𝔸."},'
    .. '{"role":"user","content":"Summarise the plan in two lines."}]}'
local TOOL = '{"messages":[{"role":"user","content":"hello"}],"tools":[{"type":"function","function":'
    .. '{"name":"read","description":"Read a file","parameters":{"type":"object","properties":'
    .. '{"filePath":{"type":"string"}},"required":["filePath"]}}}]}'
fs.write(DIR .. "/chat.json", CHAT)
fs.write(DIR .. "/tool.json", TOOL)
fs.write(DIR .. "/dump.json", '{"chars":999,"schema_chars":2,"model":"x","body":' .. CHAT .. '}')

local function meter(env)
    env.TILLANDSIAS_PLAN_BIN = PB
    local r = proc.run{ argv = { PB, "script", "run", "scripts/lua/context-meter.lua" },
        cwd = root, env = env, timeout_ms = 60000 }
    return (r.stdout or "") .. (r.stderr or ""), r.code
end

local failed, n = {}, 0
local function arm(name, out, want, why)
    n = n + 1
    if out:find(want, 1, true) then
        log.raw("ok:   " .. name .. "\n")
    else
        failed[#failed + 1] = name
        log.raw("FAIL: " .. name .. " — " .. why .. "\n  wanted: " .. want .. "\n  got: " .. out:sub(1, 400) .. "\n")
    end
end

local out, rc = meter({ METER_INPUT = DIR .. "/chat.json" })
arm("1 UTF16", out, "chars=134 schema_chars=2 est=45 tokens=n/a",
    "chars must be JSON.stringify length in UTF-16 units (node says 134)")
arm("2 EST-ONLY", out, "partial:context-meter:1:est-only", "no server must read partial, never ok")
arm("2b EST-ONLY-RC", tostring(rc), "1", "the door exits partial: verdicts 1, so est-only is never read as a pass")

out = meter({ METER_INPUT = DIR .. "/tool.json" })
arm("3 SCHEMA", out, "chars=210 schema_chars=175 est=70", "tools count as JSON.stringify(tools) (node: 175, total 210)")

out = meter({ METER_INPUT = DIR .. "/dump.json" })
arm("4 DUMP-DRIFT", out, "drift: dump.json router chars=999 meter chars=134",
    "a router dump whose chars disagree with the recount must be named")

out = meter({ METER_INPUT = DIR .. "/chat.json", METER_BUDGET = "40" })
arm("5 OVER", out, "est=45 tokens=n/a schema_tokens=n/a err=n/a over=1", "est 45 > budget 40")

out, rc = meter({ METER_INPUT = DIR .. "/chat.json", METER_URL = "http://127.0.0.1:9" })
arm("6 NO-SERVER", out, "refused:context-meter:no-server", "an unreachable server must refuse, not fall back to est")
arm("6b NO-SERVER-RC", tostring(rc), "2", "refusal exits 2")

out = meter({})
arm("7 NO-INPUT", out, "refused:context-meter:no-input", "no METER_INPUT must refuse")

if #failed > 0 then
    verdict.emit("violation:context-meter-fixture:" .. #failed .. "/" .. n, 1,
        "  failed: " .. table.concat(failed, ", "))
end
verdict.emit("ok:context-meter-fixture:" .. n, 0)
