#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2705-s9pv, order:1129-4su6, order:1152-y3bv
-- @env PATH TILLANDSIAS_REMEDY_PROC_VERSION
--
-- plan-rebuild-remedy.lua — the ONE rebuild line a host that holds a STALE
-- plan binary can actually run, for the pre-push hook's plan-only lane.
--
-- WHY: after a plan-crate change lands, every host's plan-only push is refused
-- "the resolved plan binary is STALE". When no fresher build exists the hook
-- printed `cargo build --release -p tillandsias-plan`, which a Silverblue host
-- without a host linker cannot run (yoga: "linker `cc` not found"). Its build
-- path is the tillandsias-builder toolbox, which build.sh itself re-execs into.
--
-- CHOICE, first match wins:
--   wsl        /proc/version names Microsoft  -> scripts/with-wsl2-builder.sh
--   toolbox    no host cargo or no host cc, and a `tillandsias-builder`
--              toolbox exists                  -> scripts/with-tillandsias-builder.sh
--   cargo      host cargo and cc               -> plain cargo
--   none       nothing can build here          -> say so, never a line that fails
-- Then the binary to push with: <target>/release/tillandsias-plan, where
-- <target> is --target (the hook passes CARGO_TARGET_DIR or ./target).
--
-- Usage: tillandsias-plan script run scripts/lua/plan-rebuild-remedy.lua [-- --target <dir>]
-- Output (stdout): "REMEDY: <one line>" and "  then:   TILLANDSIAS_PLAN_BIN=<path> git push ..."
-- Verdict (last line): ok:plan-rebuild-remedy:<wsl|toolbox|cargo> | could-not-run:plan-rebuild-remedy:no-toolchain

local fixture = require "common.fixture"
local target = "./target"
do
    local i = 1
    while i <= #(arg or {}) do
        if arg[i] == "--target" then target = arg[i + 1] or target; i = i + 1 end
        i = i + 1
    end
end

local function is_wsl()
    local pv = env.get("TILLANDSIAS_REMEDY_PROC_VERSION") or "/proc/version"
    local ok, body = pcall(fs.read, pv)
    return ok and body and body:lower():find("microsoft", 1, true) ~= nil
end
local function has_builder_toolbox()
    if not fixture.which("toolbox") then return false end
    local r = proc.run{ argv = { "toolbox", "list", "-c" }, timeout_ms = 20000 }
    return r.code == 0 and (r.stdout or ""):find("tillandsias-builder", 1, true) ~= nil
end

local CHECK = " && bash scripts/check-plan-binary-current.sh"
local BUILD = "cargo build --release -p tillandsias-plan"
local kind, line
if is_wsl() then
    kind, line = "wsl", "bash scripts/with-wsl2-builder.sh " .. BUILD .. CHECK
else
    local host_ok = fixture.which("cargo") and (fixture.which("cc") or fixture.which("gcc"))
    if not host_ok and has_builder_toolbox() then
        kind, line = "toolbox", "bash scripts/with-tillandsias-builder.sh " .. BUILD .. CHECK
    elseif host_ok then
        kind, line = "cargo", BUILD .. CHECK
    end
end

if not kind then
    out.line("REMEDY: no cargo with a linker on this host and no tillandsias-builder toolbox; rebuild tillandsias-plan on a host that has one, or install a Rust toolchain and a C linker here")
    verdict.emit("could-not-run:plan-rebuild-remedy:no-toolchain", 3)
end
out.line("REMEDY: " .. line)
out.line("  then:   TILLANDSIAS_PLAN_BIN=" .. target .. "/release/tillandsias-plan git push ...")
verdict.emit("ok:plan-rebuild-remedy:" .. kind, 0)
