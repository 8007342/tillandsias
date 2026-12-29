#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:inference-policy-router
-- @trace order:2713-injn, order:2694-wkz5
--
-- check-capability-relay-disarm.lua — the Lemonade host relay disarms when
-- host mode turns off, and that disarm asks for a CAP rewrite (2713-injn).
-- The disarm hangs on the host-mode change EVENT; the relay holds no timer
-- (operator rule 2026-10-28: no polling faster than minutes).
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
local HOST = "crates/tillandsias-headless/src/lemonade_host.rs"

local DECL = "pub(crate) fn disarm_on_host_mode_off("
local CALL = "wait_for_disarm(events, &mut armed, crate::capability::request_refresh)"
local PUBLISH = "host_mode_sender().send_replace(Some(mode.clone()))"
-- Rule 2026-10-28: no polling faster than minutes. The relay has no timer at all.
local TIMERS = { "tokio::time::interval", "tokio::time::sleep", "std::thread::sleep" }
local TEARDOWN = "host.disarm_all().await"
local TEST = "fn relay_disarm_bumps_the_epoch_exactly_once()"

local function judge(relay, cap, host)
    if not relay or not cap or not host then return "unreadable" end
    if not relay:find(DECL, 1, true) then return "no-disarm-decision" end
    if not relay:find(CALL, 1, true) then return "disarm-does-not-request-refresh" end
    if not relay:find(TEARDOWN, 1, true) then return "lanes-not-torn-down" end
    for _, t in ipairs(TIMERS) do
        if relay:find(t, 1, true) then return "relay-polls" end
    end
    if not host:find(PUBLISH, 1, true) then return "no-host-mode-event" end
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
        log.raw("  remedy: restore wait_for_disarm(.., crate::capability::request_refresh) and host.disarm_all() in "
            .. RELAY .. " with no timer (rule 2026-10-28), the host-mode event in " .. HOST
            .. ", and the epoch fixture in " .. CAP)
        verdict.emit("violation:capability-relay-disarm:" .. name, 1)
    end
    arms = arms + 1
end

local real = judge(read(RELAY), read(CAP), read(HOST))
arm(real == "ok", "real-tree", RELAY .. " + " .. CAP .. " + " .. HOST .. " judged " .. real)

local GOOD_RELAY = DECL .. "\n" .. CALL .. "\n" .. TEARDOWN .. "\n"
local GOOD_CAP = TEST .. "\n"
local GOOD_HOST = PUBLISH .. "\n"
local neg = {
    { "refuses-unreadable", nil, GOOD_CAP, GOOD_HOST, "unreadable" },
    { "refuses-no-decision", CALL .. "\n" .. TEARDOWN, GOOD_CAP, GOOD_HOST, "no-disarm-decision" },
    { "refuses-disarm-without-refresh",
      DECL .. "\nwait_for_disarm(events, &mut armed, || {})\n" .. TEARDOWN, GOOD_CAP, GOOD_HOST,
      "disarm-does-not-request-refresh" },
    { "refuses-no-teardown", DECL .. "\n" .. CALL .. "\n", GOOD_CAP, GOOD_HOST, "lanes-not-torn-down" },
    { "refuses-a-polling-relay",
      GOOD_RELAY .. "tokio::time::interval(Duration::from_secs(30));\n", GOOD_CAP, GOOD_HOST, "relay-polls" },
    { "refuses-no-host-mode-event", GOOD_RELAY, GOOD_CAP, "request_refresh();\n", "no-host-mode-event" },
    { "refuses-no-fixture", GOOD_RELAY, "fn other()\n", GOOD_HOST, "no-epoch-fixture" },
}
for _, n in ipairs(neg) do
    local got = judge(n[2], n[3], n[4])
    arm(got == n[5], n[1], "judged " .. got .. ", want " .. n[5])
end
arm(judge(GOOD_RELAY, GOOD_CAP, GOOD_HOST) == "ok", "accepts-complete-wiring", "positive control")

verdict.emit("ok:capability-relay-disarm:" .. arms .. " arms", 0)
