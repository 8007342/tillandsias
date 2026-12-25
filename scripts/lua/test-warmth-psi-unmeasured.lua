#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:inference-policy-router
-- @trace order:2690-7wh8, order:2689-b2tf
--
-- test-warmth-psi-unmeasured.lua — the PSI_THRESHOLD doc comment carries the
-- `unmeasured:` marker, so the number cannot read as calibrated (2690-7wh8).
-- source-pin-ok: the doc marker on the const is itself the contract (2690-7wh8);
-- warmth_tests.rs carries the same pin as a cargo test.
--
-- Replaces a `grep -B6 | grep -q` litmus command, which discarded the first
-- grep's exit status. Here an unreadable file, a missing const and a missing
-- marker each exit 1 with a violation: line, and NEGATIVE CONTROLS feed the
-- same judge broken text so a judge that accepts everything cannot pass.
--
-- Verdict: ok:warmth-psi-unmeasured:<n> arms | violation:warmth-psi-unmeasured:<arm>  (rc 1)

local F = "crates/tillandsias-headless/src/warmth.rs"
local CONST = "pub(crate) const PSI_THRESHOLD"

-- The doc span: from the previous `pub(crate) const` (or file start) up to the const.
local function judge(src)
    if not src then return "unreadable" end
    local at = src:find(CONST, 1, true)
    if not at then return "no-const" end
    local from, i = 1, 1
    while true do
        local p = src:find("pub(crate) const", i, true)
        if not p or p >= at then break end
        from, i = p, p + 1
    end
    if not src:sub(from, at - 1):find("unmeasured:", 1, true) then return "no-marker" end
    return "ok"
end

local arms = 0
local function arm(cond, name, detail)
    if not cond then
        out.line("FAIL: " .. name .. " — " .. tostring(detail))
        verdict.emit("violation:warmth-psi-unmeasured:" .. name, 1)
    end
    out.line("ok:   " .. name)
    arms = arms + 1
end

local real = judge(fs.read(F))
arm(real == "ok", "real-source-marked-unmeasured", F .. " judged " .. real)

-- NEGATIVE CONTROLS
local neg = {
    { "refuses-unreadable", nil, "unreadable" },
    { "refuses-missing-const", "/// unmeasured: x\npub(crate) const OTHER: f32 = 1.0;\n", "no-const" },
    { "refuses-unmarked-const", "/// calibrated on lenovinha\n" .. CONST .. ": f32 = 10.0;\n", "no-marker" },
    { "refuses-marker-on-previous-const",
      "/// unmeasured: x\npub(crate) const A: f32 = 1.0;\n/// plain\n" .. CONST .. ": f32 = 10.0;\n", "no-marker" },
}
for _, n in ipairs(neg) do
    local got = judge(n[2])
    arm(got == n[3], n[1], "judged " .. got .. ", want " .. n[3])
end
arm(judge("/// unmeasured: x\n" .. CONST .. ": f32 = 1.0;\n") == "ok", "accepts-marked-const", "positive control")

verdict.emit("ok:warmth-psi-unmeasured:" .. arms .. " arms", 0)
