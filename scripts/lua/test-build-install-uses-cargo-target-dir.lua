#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- inputs: build.sh
-- @trace order:2948-nars, order:1807-shtg, spec:dev-build
--
-- test-build-install-uses-cargo-target-dir.lua — build.sh reads every binary cargo
-- built through ${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}. Since 1807-shtg a worktree
-- builds into ONE shared CARGO_TARGET_DIR, so a read of $SCRIPT_DIR/target/... looks
-- where nothing was built. Measured on yoga 2026-12-18: --install from a worktree
-- refused "Portable headless launcher not found at <worktree>/target/x86_64-..."
-- while the launcher sat in the shared target.
--
--   1 no read of a built tillandsias binary names $SCRIPT_DIR/target directly
--   2 the install path's musl launcher read goes through CARGO_TARGET_DIR
--   3 NEGATIVE CONTROL arm 1's check finds the defect in a copy with it put back
--
-- Usage: tillandsias-plan script run scripts/lua/test-build-install-uses-cargo-target-dir.lua
-- Verdict: ok:build-install-uses-cargo-target-dir:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("build-install-uses-cargo-target-dir")
local SRC = fs.read("build.sh")

-- A built binary named tillandsias (not tillandsias-plan etc.) under a cargo
-- profile directory, read straight from the checkout's own target/.
local function direct_reads(s)
    local hits = {}
    for line in s:gmatch("[^\n]+") do
        for _, prof in ipairs({ "debug", "release", "x86_64%-unknown%-linux%-musl/release" }) do
            if line:find("%$SCRIPT_DIR/target/" .. prof .. '/tillandsias"') then
                hits[#hits + 1] = line:gsub("^%s+", "")
            end
        end
    end
    return hits
end

local hits = direct_reads(SRC)
T:arm("1 no read of a built tillandsias binary names $SCRIPT_DIR/target directly", #hits == 0, table.concat(hits, " | "))
T:arm("2 the install path reads the musl launcher through CARGO_TARGET_DIR",
    text.contains(SRC, 'RELEASE_BIN="${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/x86_64-unknown-linux-musl/release/tillandsias"'),
    "the musl RELEASE_BIN line does not resolve through CARGO_TARGET_DIR")
local broken = SRC:gsub("%${CARGO_TARGET_DIR:%-%$SCRIPT_DIR/target}/x86_64", "$SCRIPT_DIR/target/x86_64")
T:arm("3 NEGATIVE CONTROL the check finds the defect when it is put back", broken ~= SRC and #direct_reads(broken) > 0,
    "the control copy was not broken, or arm 1's check missed it")
T:finish()
