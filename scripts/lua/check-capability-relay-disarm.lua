-- @trace spec:inference-policy-router
-- @trace order:2713-injn, order:2694-wkz5
--
-- check-capability-relay-disarm.lua — the Lemonade host relay disarms when
-- host mode turns off, and that disarm asks for a CAP rewrite (2713-injn).
-- source-pin-ok: the call sites ARE the contract; the runtime that reaches
-- them needs podman and a live Lemonade, which no gate may touch. Behaviour
-- (disarm bumps the epoch exactly once) is pinned by the cargo test
-- capability::tests::relay_disarm_bumps_the_epoch_exactly_once, whose
-- presence this guard also requires.
--
-- Arms on the real tree, then NEGATIVE CONTROLS feed the same judge broken
-- text, so a judge that accepts everything cannot pass.
--
-- Verdict: ok:capability-relay-disarm:<n> arms                exit 0
--          violation:capability-relay-disarm:<arm>            exit 1

local RELAY = "crates/tillandsias-headless/src/linux_relay.rs"
local CAP = "crates/tillandsias-headless/src/capability.rs"

local DECL = "pub(crate) fn disarm_on_host_mode_off("
local CALL = "disarm_on_host_mode_off(&mut armed, &mode, crate::capability::request_refresh)"
local TEARDOWN = "host.disarm_all().await"
local TEST = "fn relay_disarm_bumps_the_epoch_exactly_once()"

local function judge(relay, cap)
    if not relay or not cap then return "unreadable" end
    if not relay:find(DECL, 1, true) then return "no-disarm-decision" end
    if not relay:find(CALL, 1, true) then return "disarm-does-not-request-refresh" end
    if not relay:find(TEARDOWN, 1, true) then return "lanes-not-torn-down" end
    if not cap:find(TEST, 1, true) then return "no-epoch-fixture" end
    return "ok"
end

local function read(p)
    local ok, s = pcall(fs.read, p)
    if ok then return s end
    return nil
end

local arms = 0
local function arm(cond, name, detail)
    if not cond then
        log.raw("FAIL: " .. name .. " — " .. tostring(detail))
        log.raw("  why: the relay must disarm when host mode goes off and request a CAP rewrite (2713-injn)")
        log.raw("  remedy: restore disarm_on_host_mode_off and its call with crate::capability::request_refresh in "
            .. RELAY .. ", host.disarm_all(), and the epoch fixture in " .. CAP)
        verdict.emit("violation:capability-relay-disarm:" .. name, 1)
    end
    arms = arms + 1
end

local real = judge(read(RELAY), read(CAP))
arm(real == "ok", "real-tree", RELAY .. " + " .. CAP .. " judged " .. real)

local GOOD_RELAY = DECL .. "\n" .. CALL .. "\n" .. TEARDOWN .. "\n"
local GOOD_CAP = TEST .. "\n"
local neg = {
    { "refuses-unreadable", nil, GOOD_CAP, "unreadable" },
    { "refuses-no-decision", CALL .. "\n" .. TEARDOWN, GOOD_CAP, "no-disarm-decision" },
    { "refuses-disarm-without-refresh",
      DECL .. "\ndisarm_on_host_mode_off(&mut armed, &mode, || {})\n" .. TEARDOWN, GOOD_CAP,
      "disarm-does-not-request-refresh" },
    { "refuses-no-teardown", DECL .. "\n" .. CALL .. "\n", GOOD_CAP, "lanes-not-torn-down" },
    { "refuses-no-fixture", GOOD_RELAY, "fn other()\n", "no-epoch-fixture" },
}
for _, n in ipairs(neg) do
    local got = judge(n[2], n[3])
    arm(got == n[4], n[1], "judged " .. got .. ", want " .. n[4])
end
arm(judge(GOOD_RELAY, GOOD_CAP) == "ok", "accepts-complete-wiring", "positive control")

verdict.emit("ok:capability-relay-disarm:" .. arms .. " arms", 0)
