-- @trace spec:cheatsheets-license-tiered, spec:cheatsheet-source-layer
-- @env HOME CARGO_HOME CARGO_TARGET_DIR
-- preflight: serial — cargo-builds the tillandsias-policy binary into the shared target/ that other guards execute
--
-- fetch-cheatsheet-source.lua — PORTED from fetch-cheatsheet-source.sh: the
-- verbatim fetcher for the cheatsheet-source layer. A thin wrapper over
-- `tillandsias-policy fetch-cheatsheet-source` (no-python-runtime policy): it
-- builds the policy binary, then hands it the repo root and every argument
-- unchanged. The Rust side owns all fetching, the usage text and its exit codes.
--
--   skip:fetch-cheatsheet-source:cargo-absent (...)       exit 0
--   refused:fetch-cheatsheet-source:policy-build-failed   exit 1
--   skip:policy-binary-not-host-executable (...)          exit 0
--   ok:fetch-cheatsheet-source | violation:...:policy-rc-<n>
--
-- Usage: tillandsias-plan script run scripts/lua/fetch-cheatsheet-source.lua -- <URL> [--cite cheatsheets/<path>] [--manual-review] [--force]
--        tillandsias-plan script run scripts/lua/fetch-cheatsheet-source.lua -- --tier=bundled [--max-age-days N] [--dry-run]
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
    verdict.emit("skip:fetch-cheatsheet-source:cargo-absent (no toolchain on this host; nothing fetched)", 0)
end

local b = proc.run{ argv = { cargo, "build", "--quiet", "--manifest-path", ROOT .. "/Cargo.toml", "-p", "tillandsias-policy" },
    timeout_ms = 1800000 }
if not b.ok then
    log.raw(b.stderr or "")
    verdict.emit("refused:fetch-cheatsheet-source:policy-build-failed", 1,
        "  why: cargo could not build tillandsias-policy, so nothing was fetched\n  remedy: fix the build error above")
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

local argv = { POLICY, "fetch-cheatsheet-source", "--repo-root", ROOT }
for _, a in ipairs(arg or {}) do argv[#argv + 1] = a end
local p = proc.run{ argv = argv, timeout_ms = 600000 }
local e = text.trim(p.stderr or "")
if e ~= "" then log.raw(e) end
for _, l in ipairs(text.lines(p.stdout or "")) do print(l) end
if p.ok then verdict.emit("ok:fetch-cheatsheet-source", 0) end
verdict.emit("violation:fetch-cheatsheet-source:policy-rc-" .. tostring(p.code), p.code or 1,
    "  why: the Rust fetcher above refused or failed\n  remedy: read its output above")
