#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:inference-policy-router
-- @trace order:2778-ui63, order:2773-wubi, order:2778-47r5
--
-- test-experts-rungs-no-host-names.lua — ZC-1: no machine name enters the
-- Experts rung decision. Reads the decision code (the pure plan and its
-- host-side adapter) and refuses any fleet machine name in it, case-folded,
-- as a whole word.
--
-- The names come from the fleet's own attestation files
-- (plan/mo-full-attestations.d/<machine>.md), so a machine that joins is
-- covered without editing this file, plus the aliases the ledger uses for
-- machines that file under another name.
--
-- NEGATIVE CONTROL: a planted decision line naming a fleet machine must be
-- refused, so a check that accepts everything cannot pass.
--
-- Verdict: ok:experts-rungs-no-host-names:<files> files,<names> names
--        | violation:experts-rungs-no-host-names:<file>:<name>

local FILES = {
    "crates/tillandsias-core/src/experts_rungs.rs",
    "crates/tillandsias-headless/src/experts_measure.rs",
    -- 2778-47r5: the probe record, its plan view and the host-side runner.
    "crates/tillandsias-core/src/experts_probe.rs",
    "crates/tillandsias-headless/src/experts_probe_host.rs",
}
local ALIASES = { "memo", "doris", "macneo", "macbookair", "yolanda", "lenovinha", "macuahuitl", "yoga" }
local NOT_MACHINES = { readme = true, forge = true }

local names, seen = {}, {}
local function add(n)
    n = n:lower()
    if n ~= "" and not seen[n] and not NOT_MACHINES[n] then seen[n] = true names[#names + 1] = n end
end
local listed = fs.list("plan/mo-full-attestations.d") or {}
for _, f in ipairs(listed) do
    local n = f:match("^(.-)%.md$")
    if n then add(n) end
end
for _, a in ipairs(ALIASES) do add(a) end

local function escape(s) return (s:gsub("[%-%.%+%*%?%^%$%%%[%]%(%)]", "%%%0")) end

-- The first fleet name found in body, or nil.
local function first_name(body)
    local low = body:lower()
    for _, n in ipairs(names) do
        if low:find("%f[%w]" .. escape(n) .. "%f[^%w%-]") then return n end
    end
    return nil
end

-- Negative control.
local planted = 'if host_id == "' .. names[1] .. '" { return Rung::ExplainLarge; }'
if not first_name(planted) then
    out.line("FAIL: the negative control was not refused: " .. planted)
    verdict.emit("violation:experts-rungs-no-host-names:negative-control", 1)
end
if first_name("let memory = measured_memory();") then
    out.line("FAIL: a word containing a machine name was refused (whole words only)")
    verdict.emit("violation:experts-rungs-no-host-names:word-boundary", 1)
end

for _, f in ipairs(FILES) do
    local body = fs.read(f)
    if not body then
        out.line("FAIL: cannot read " .. f)
        verdict.emit("violation:experts-rungs-no-host-names:read:" .. f, 1)
    end
    local hit = first_name(body)
    if hit then
        out.line("FAIL: " .. f .. " names the machine '" .. hit .. "'; the plan decides from measurement only (ZC-1)")
        verdict.emit("violation:experts-rungs-no-host-names:" .. f .. ":" .. hit, 1)
    end
end

out.line("experts rung decision code names no machine (" .. #names .. " names checked)")
verdict.emit("ok:experts-rungs-no-host-names:" .. #FILES .. " files," .. #names .. " names", 0)
