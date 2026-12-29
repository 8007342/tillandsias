#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_HOST_NAME TILLANDSIAS_HOST_OS TILLANDSIAS_HOST_SOURCE
-- @trace order:2863-wyby
--
-- probe-forge-host.lua — which host is this forge running on? One call, one line.
--
--   tillandsias-plan script run scripts/lua/probe-forge-host.lua
--
-- The launcher sets TILLANDSIAS_HOST_NAME, TILLANDSIAS_HOST_OS and
-- TILLANDSIAS_HOST_SOURCE on every forge (crates/tillandsias-headless/src/
-- host_identity.rs). This reads them and says so; it derives nothing itself,
-- because inside a forge every local clue (HOSTNAME=forge-<project>, uname,
-- /etc/os-release) describes the CONTAINER, not the machine.
--
-- Verdicts:
--   ok:forge-host:host=<name> os=<os> source=<how>         both known
--   unmeasured:forge-host:host=<name> os=<os> source=<how> the launcher said unknown, and why
--   refused:forge-host:unset:<VAR,...>                     the launcher set nothing: an older launcher

local NAME, OS, SRC = "TILLANDSIAS_HOST_NAME", "TILLANDSIAS_HOST_OS", "TILLANDSIAS_HOST_SOURCE"
local name, os_, src = env.get(NAME) or "", env.get(OS) or "", env.get(SRC) or ""

local missing = {}
if name == "" then missing[#missing + 1] = NAME end
if os_ == "" then missing[#missing + 1] = OS end
if #missing > 0 then
    verdict.emit("refused:forge-host:unset:" .. table.concat(missing, ","), 2,
        "why: this forge's launcher did not say which host it runs on (it predates order 2863-wyby, or this is not a forge)\n"
        .. "remedy: relaunch the forge from a current tillandsias; do not infer the host from HOSTNAME or uname inside the forge, they name the container")
end

local line = "forge-host:host=" .. name .. " os=" .. os_ .. " source=" .. (src ~= "" and src or "unstated")
if name == "unknown" or os_ == "unknown" then
    verdict.emit("unmeasured:" .. line, 0)
end
verdict.ok(line)
