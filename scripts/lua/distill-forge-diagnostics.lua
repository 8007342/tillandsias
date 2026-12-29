#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:default-image, spec:forge-as-only-runtime
-- @trace spec:cli-diagnostics, spec:runtime-diagnostics-stream
-- @env HOME CARGO_HOME CARGO_TARGET_DIR PATH
-- preflight: serial — cargo-builds the tillandsias-policy binary into the shared target/ that other guards execute
--
-- distill-forge-diagnostics.lua — PORTED from distill-forge-diagnostics.sh:
-- summarize raw forge diagnostics into durable plan/ records. A thin wrapper
-- over `tillandsias-policy distill-forge-diagnostics` (no-python-runtime
-- policy): it builds the policy binary, then hands it the repo root and every
-- argument unchanged. The Rust side reads target/forge-diagnostics/, writes the
-- dated summary to plan/diagnostics/, and owns all of its output.
--
--   skip:distill-forge-diagnostics:cargo-absent (...)       exit 0
--   refused:distill-forge-diagnostics:policy-build-failed   exit 1
--   skip:policy-binary-not-host-executable (...)            exit 0
--   ok:distill-forge-diagnostics | violation:...:policy-rc-<n>
--
-- Usage: tillandsias-plan script run scripts/lua/distill-forge-diagnostics.lua [-- --latest <path> | --all]
--
-- RUN-DON'T-STAT (770-ifeg): the policy binary is the first candidate that
-- RUNS — $CARGO_TARGET_DIR/debug then target/debug, each bare then .exe — as
-- plan-binary-probe.sh resolve_target_binary does (same resolver as
-- check-cheatsheet-tiers.lua).

local top = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
local ROOT = text.trim(top.stdout or "")
if not top.ok or ROOT == "" then ROOT = "." end

local function runs(bin, a) local p = proc.run{ argv = { bin, a }, timeout_ms = 60000 }; return p.code ~= nil and p.code ~= 126 and p.code ~= 127, p end
local cargo = require("common.cargosites").resolve(function(bin) return (runs(bin, "--version")) end)
if not cargo then
    verdict.emit("skip:distill-forge-diagnostics:cargo-absent (no toolchain on this host; nothing distilled; " .. require("common.cargosites").searched() .. ")", 0)
end

local b = proc.run{ argv = { cargo, "build", "--quiet", "--manifest-path", ROOT .. "/Cargo.toml", "-p", "tillandsias-policy" },
    timeout_ms = 1800000 }
if not b.ok then
    log.raw(b.stderr or "")
    verdict.emit("refused:distill-forge-diagnostics:policy-build-failed", 1,
        "  why: cargo could not build tillandsias-policy, so nothing was distilled\n  remedy: fix the build error above")
end

local ctd = env.get("CARGO_TARGET_DIR") or ""
if ctd ~= "" and not ctd:find("^/") and not ctd:find("^%a:") then ctd = ROOT .. "/" .. ctd end
local dirs = {}
if ctd ~= "" then dirs[#dirs + 1] = ctd .. "/debug" end
dirs[#dirs + 1] = ROOT .. "/target/debug"
local POLICY = nil
for _, d in ipairs(dirs) do
    for _, c in ipairs({ d .. "/tillandsias-policy", d .. "/tillandsias-policy.exe" }) do
        if select(1, runs(c, "--help")) then POLICY = c; break end
    end
    if POLICY then break end
end
if not POLICY then
    verdict.emit("skip:policy-binary-not-host-executable (no runnable tillandsias-policy under target/debug or CARGO_TARGET_DIR)", 0)
end

local argv = { POLICY, "distill-forge-diagnostics", "--repo-root", ROOT }
for _, a in ipairs(arg or {}) do argv[#argv + 1] = a end
local p = proc.run{ argv = argv, timeout_ms = 600000 }
local e = text.trim(p.stderr or "")
if e ~= "" then log.raw(e) end
for _, l in ipairs(text.lines(p.stdout or "")) do print(l) end
if p.ok then verdict.emit("ok:distill-forge-diagnostics", 0) end
verdict.emit("violation:distill-forge-diagnostics:policy-rc-" .. tostring(p.code), p.code or 1,
    "  why: the Rust distiller above reported a problem\n  remedy: read its output; the raw log is under target/forge-diagnostics/")
