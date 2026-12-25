#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2997-fh7r, spec:methodology-accountability
--
-- test-evidence-credit-sum.lua — check-evidence-credit-sum.lua passes on the
-- methodology as it is and can fail.
--   1 the real file passes
--   2 the credits as they were (1.10) are refused, with the sum
--   3 a sum below 1.00 is refused too
--   4 a file without the block is refused, not passed over
--   5 a credit that is not a number is refused by name
--
-- Verdict: ok:evidence-credit-sum-test:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("evidence-credit-sum-test")
local W = T:scratch("w")
local function check(body)
    local argv = { fixture.running_plan_binary(), "script", "run", "scripts/lua/check-evidence-credit-sum.lua" }
    if body then
        fs.write(W.rel .. "/p.yaml", body)
        argv[#argv + 1] = "--"
        argv[#argv + 1] = W.rel .. "/p.yaml"
    end
    local r = T:run{ timeout_ms = 60000, table.unpack(argv) }
    return (r.stdout or "") .. (r.stderr or ""), r.code
end
local function block(...)
    local l = { "x:", "  earning_rules:", "    evidence_credit:" }
    for i, v in ipairs({ ... }) do l[#l + 1] = "      c" .. i .. ": " .. v end
    return table.concat(l, "\n") .. "\n"
end
local function arm(name, body, want, code)
    local got, rc = check(body)
    T:arm(name, got:find(want, 1, true) ~= nil and rc == code, "rc=" .. tostring(rc) .. " " .. got)
end
arm("1 the real file passes", nil, "ok:evidence-credit-sum:8 credits", 0)
arm("2 the old credits are refused", block("0.10", "0.10", "0.15", "0.20", "0.20", "0.15", "0.10", "0.10"), "violation:evidence-credit-sum:1.1000", 1)
arm("3 a sum below 1.00 is refused", block("0.50", "0.45"), "violation:evidence-credit-sum:0.9500", 1)
arm("4 a file without the block is refused", "x:\n  earning_rules: none\n", "violation:evidence-credit-sum:no-credits", 1)
arm("5 a credit that is not a number is refused", block("0.50", "half"), "violation:evidence-credit-sum:not-a-number:c2", 1)
T:finish{}
