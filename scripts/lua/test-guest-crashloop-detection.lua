-- @env PATH HOME CARGO_TARGET_DIR
-- @trace spec:guest-crashloop-detection, order:2410-g5vq
--
-- test-guest-crashloop-detection.lua — falsifiable, offline proof of host-side guest CRASH-LOOP
-- DETECTION. Ported from the .sh of the same name (2410-g5vq).
--
-- The host tier must tell a guest that is LOOPING (restarting over and over, never converging)
-- from one that is merely PROGRESSING SLOWLY, in a pinned, regex-testable grammar. The detector
-- (tillandsias-control-wire::crashloop, the state machine both the Windows and macOS trays
-- consume) is pure Rust, so the faithful proof is its unit suite rather than a re-implementation
-- that could pass while the shipped code is broken. Only that small crate is compiled.
--   1 the crashloop suite passes, and reports at least one test (an empty filter is not a pass)
--   2 POSITIVE a driven stop->start series trips the verdict within the window
--   3 POSITIVE a sealed-vault loop trips crash-loop:vault-unseal
--   4 NEGATIVE a slow, monotonically-progressing provision never trips
--
-- plan/issues/guest-crashloop-detection-and-ephemeral-reset-2026-07-17.md
-- Usage: tillandsias-plan script run scripts/lua/test-guest-crashloop-detection.lua
-- Verdict: ok:guest-crashloop-detection:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("guest-crashloop-detection")
local r = T:run{ "cargo", "test", "-p", "tillandsias-control-wire", "--lib", "crashloop", "--", "--nocapture",
    timeout_ms = 900000, env = { CARGO_TARGET_DIR = env.get("CARGO_TARGET_DIR") }, refusal_ok = true }
local log = (r.stdout or "") .. "\n" .. (r.stderr or "")
local passed = tonumber(log:match("test result: ok%. (%d+) passed; 0 failed") or "0")
T:arm("1 the crashloop suite passes and ran tests", r.code == 0 and passed > 0, "rc=" .. tostring(r.code) .. " passed=" .. passed .. " " .. log:sub(-600))
T:arm("2 POSITIVE a driven stop->start series trips", text.contains(log, "driven_restart_series_trips_crash_loop ... ok"))
T:arm("3 POSITIVE a sealed-vault loop trips", text.contains(log, "sealed_vault_loop_trips_vault_unseal_subsystem ... ok"))
T:arm("4 NEGATIVE a slow-but-progressing provision never trips", text.contains(log, "slow_but_progressing_provision_never_trips ... ok"))
T:finish()
