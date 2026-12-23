#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2997-fh7r, spec:methodology-accountability
--
-- check-evidence-credit-sum.lua — the evidence credits of a requirement add up
-- to 1.00 (earning_rules.evidence_credit in methodology/proximity.yaml). They
-- added up to 1.10: the rollup bounds a requirement to its weight, so one could
-- reach full marks with a tenth of its evidence missing.
--
-- Usage: tillandsias-plan script run scripts/lua/check-evidence-credit-sum.lua [-- <file>]
-- Verdict: ok:evidence-credit-sum:<n> credits    rc 0
--          violation:evidence-credit-sum:<sum>   rc 1   (or :no-credits, :not-a-number:<name>)

local FILE = arg and arg[1] or "methodology/proximity.yaml"
local REMEDY = "the credits under earning_rules.evidence_credit in " .. FILE .. " add up to 1.00; change them together"

local function find(t, key)
    if type(t) ~= "table" then return nil end
    if t[key] ~= nil then return t[key] end
    for _, v in pairs(t) do
        local hit = find(v, key)
        if hit ~= nil then return hit end
    end
end

local credits = find(yaml.parse(fs.read(FILE)), "evidence_credit")
local n, sum = 0, 0
for name, v in pairs(type(credits) == "table" and credits or {}) do
    if type(v) ~= "number" then verdict.emit("violation:evidence-credit-sum:not-a-number:" .. tostring(name), 1, REMEDY) end
    n, sum = n + 1, sum + v
end
if n == 0 then verdict.emit("violation:evidence-credit-sum:no-credits", 1, REMEDY) end
if math.abs(sum - 1) > 1e-6 then verdict.emit(string.format("violation:evidence-credit-sum:%.4f", sum), 1, REMEDY) end
verdict.emit("ok:evidence-credit-sum:" .. n .. " credits", 0)
