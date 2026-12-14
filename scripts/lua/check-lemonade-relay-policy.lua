#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2456-lrly, order:2587-rbsy
-- @env LEMONADE_RELAY_FIXTURE_FILE
-- check-lemonade-relay-policy.lua: the forge -> host Lemonade relay keeps its
-- approved security policy (order 2456-lrly).
--
-- Two halves, both required:
--   1. STATIC: the route allowlist in lemonade_relay.rs is EXACTLY the
--      approved one. Adding a route (say /api/v1/pull) is a policy change, so
--      it must change this pin in the same diff, where review sees it.
--   2. RUN: the policy tests are run, not grepped: a name survives an emptied
--      or #[ignore]d body. The relay core is portable (no cfg gate), so any
--      host's cargo compiles the real module, not a stub.
--
-- Grammar (one line):
--   ok:lemonade-relay-policy-verified:<count>                    exit 0
--   skip:lemonade-relay-policy-unverifiable:no-cargo             exit 0
--   skip:lemonade-relay-policy-unverifiable:toolchain-blocked    exit 0 (Smart App Control)
--   violation:lemonade-relay-policy:allowlist-drift:<route>      exit 1
--   violation:lemonade-relay-policy:runner-failed                exit 1
--   violation:lemonade-relay-policy:missing-test:<name>          exit 1
--   violation:lemonade-relay-policy:embed-load-args-drift        exit 1
--   violation:lemonade-relay-policy:tests-failed:<name>          exit 1
-- Test seam: LEMONADE_RELAY_FIXTURE_FILE names a recorded cargo transcript.

-- 2677-abfu: the policy core moved to the shared crate; the tray keeps only hv
-- and the dark-flag test, so both crates' tests run below.
local SOURCE = "crates/tillandsias-lemonade-relay/src/lib.rs"

local APPROVED_ROUTES = {
    "GET /api/v1/models",
    -- 2587-rbsy: read-only residency for the forge router's busy decision.
    "GET /api/v1/health",
    "POST /api/v1/chat/completions",
    "POST /api/v1/completions",
    "POST /api/v1/embeddings",
    "POST /api/v1/reranking",
    "POST /api/v1/audio/transcriptions",
    "POST /api/v1/audio/speech",
    "POST /api/v1/images/generations",
    "POST /api/v1/images/edits",
    -- 2512-rups: the coordinator approved upscale on 2026-12-01 as an extension of
    -- the media allowlist (serialised, 600 s, behind the flag, RealESRGAN).
    "POST /api/v1/images/upscale",
}

local PINNED_TESTS = {
    "every_refused_route_is_a_named_403_and_opens_no_upstream_connection",
    "an_allowlisted_request_reaches_upstream_with_rebuilt_headers",
    "an_unapproved_model_is_refused_in_json_and_in_multipart",
    "content_length_with_transfer_encoding_is_refused",
    "an_oversized_body_is_refused_before_it_is_read",
    "a_bad_credential_is_dropped_silently_with_no_upstream_connection",
    "get_models_is_built_from_the_approved_set_without_upstream",
    "a_lane_at_its_concurrency_cap_is_refused",
    "the_tray_default_upstream_is_fixed_loopback_13305",
    -- round 2: the tray dials, the guest pairs
    "a_vm_restart_rearms_the_dialer_and_the_old_workers_exit",
    "a_dialed_connection_parks_past_the_preamble_timeout_then_obeys_every_rule",
    "a_lane_learned_from_the_guest_verifies_and_a_rotated_one_does_not",
    -- round 3: capped dial backoff
    "dial_backoff_is_1_2_4_then_capped_at_8_and_resets",
    "the_dial_worker_backs_off_and_resets_after_a_successful_dial",
    -- #1747 lands dark
    "the_tray_is_dark_when_the_flag_is_unset",
    -- 2557-qemb ruling (b): a failed host-side embed preload fails closed
    "withheld_embed_models_leave_the_approved_set",
    -- 2587-rbsy: /health is forwarded read-only; /load, /unload, /pull, /delete stay 403
    "get_health_is_forwarded_read_only",
    -- 2753-ndx6: the router's reads have their own bounded gate
    "a_lane_at_its_cap_can_still_read_models_and_health",
    "a_lanes_reads_are_bounded_and_never_lend_a_slot",
    -- 2753-q6mt: the lane cap is two unless the role map declares more slots
    "a_models_slots_are_its_declared_np_within_the_bound",
    "a_declared_model_passes_the_general_cap_and_no_other_does",
    "a_declared_model_is_capped_at_its_np_and_the_lane_at_the_bound",
    "a_media_body_never_uses_a_models_slots",
    -- 2683-g4e6 ruling (b): the chat guard loads only role models, bounded
    "an_unresident_model_outside_the_role_set_is_refused_and_never_loaded",
    "an_unresident_chat_model_is_preloaded_with_the_bounded_ctx_before_forwarding",
    "a_second_in_flight_request_to_a_fat_model_is_busy_until_the_first_ends",
}

-- 2557-qemb ruling (b): the tray pre-loads the embed model host-side (the relay
-- keeps denying /load); its llamacpp_args are policy, pinned here.
local MODELS_SOURCE = "crates/tillandsias-lemonade-relay/src/embed.rs"
local EMBED_ARGS_PIN = 'pub const EMBED_LLAMACPP_ARGS: &str = "--parallel 1 -b 2048 -ub 2048";'


-- 1. Static allowlist pin.
local src = fs.read(SOURCE) or ""
local found, seen = {}, {}
for method, path in src:gmatch('method:%s*"(%u+)",%s*path:%s*"([^"]+)"') do
    local r = method .. " " .. path
    found[#found + 1] = r
    seen[r] = true
end
local approved = {}
for _, r in ipairs(APPROVED_ROUTES) do
    approved[r] = true
    if not seen[r] then verdict.emit("violation:lemonade-relay-policy:allowlist-drift:missing:" .. r, 1) end
end
for _, r in ipairs(found) do
    if not approved[r] then verdict.emit("violation:lemonade-relay-policy:allowlist-drift:added:" .. r, 1) end
end

if not text.contains(fs.read(MODELS_SOURCE) or "", EMBED_ARGS_PIN) then
    verdict.emit("violation:lemonade-relay-policy:embed-load-args-drift", 1)
end

-- 2. Run the policy tests.
local output
local fixture = env.get("LEMONADE_RELAY_FIXTURE_FILE")
if fixture ~= nil and fixture ~= "" then
    output = fs.read(fixture) or ""
else
    local cargo = require("common.fixture").which("cargo") or require("common.fixture").which("cargo.exe")
    if not cargo then verdict.emit("skip:lemonade-relay-policy-unverifiable:no-cargo", 0) end
    local core = proc.run({ argv = { cargo, "test", "-p", "tillandsias-lemonade-relay" }, timeout_ms = 170000 })
    local tray = proc.run({ argv = { cargo, "test", "-p", "tillandsias-windows-tray",
        "--bin", "tillandsias-windows-tray", "lemonade_relay" }, timeout_ms = 170000 })
    output = (core.stdout or "") .. "\n" .. (core.stderr or "") .. "\n"
        .. (tray.stdout or "") .. "\n" .. (tray.stderr or "")
end

if text.contains(output, "Application Control policy has blocked") then
    verdict.emit("skip:lemonade-relay-policy-unverifiable:toolchain-blocked", 0)
end
if not text.is_match(output, "(?m)^test .* \\.\\.\\. (ok|FAILED|ignored)") then
    for _, l in ipairs(text.lines(output)) do
        if l:find("^error") then out.line("  " .. l) end
    end
    verdict.emit("violation:lemonade-relay-policy:runner-failed", 1)
end
for _, t in ipairs(PINNED_TESTS) do
    if text.is_match(output, "(?m)^test .*" .. t .. " \\.\\.\\. FAILED") then
        verdict.emit("violation:lemonade-relay-policy:tests-failed:" .. t, 1)
    end
    if not text.is_match(output, "(?m)^test .*" .. t .. " \\.\\.\\. ok") then
        verdict.emit("violation:lemonade-relay-policy:missing-test:" .. t, 1)
    end
end

verdict.emit("ok:lemonade-relay-policy-verified:" .. tostring(#PINNED_TESTS), 0)
