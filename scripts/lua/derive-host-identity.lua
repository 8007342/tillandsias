#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:851-gpb5, order:2895-csx4
-- @env PATH TILLANDSIAS_HOST_KIND TILLANDSIAS_ACCEL_DEV_ROOT
--
-- derive-host-identity.lua — print this host's identity slug. The derivation,
-- its grammar and its reasons are lib/lua/common/host_identity.lua, which Lua
-- callers require directly.
--
-- Usage: tillandsias-plan script run scripts/lua/derive-host-identity.lua [-- --explain]
-- Output: the slug (or one component a line), then the verdict line.
--   ok:derive-host-identity:(slug|explain|usage)      0
--   refused:derive-host-identity:unknown-argument:<a> 2

local id = require("common.host_identity")
local a = (arg or {})[1] or ""
if a == "--help" or a == "-h" then
    out.line("usage: derive-host-identity.lua [--explain]")
    out.line("")
    out.line("Prints one deterministic slug: <osgroup>-<cpu>-<accel>-<hostname>")
    out.line("Unique by hostname; descriptive in every other component.")
    out.line("Read-only. Needs no podman and no network.")
    out.line("")
    out.line("  --explain   print each component on its own line")
    verdict.emit("ok:derive-host-identity:usage", 0)
elseif a == "--explain" then
    out.line("os_group\t" .. id.os_group())
    out.line("cpu\t" .. id.cpu())
    out.line("accel\t" .. id.accel())
    out.line("hostname\t" .. id.hostname())
    verdict.emit("ok:derive-host-identity:explain", 0)
elseif a ~= "" then
    log.raw("error: unknown argument " .. a)
    verdict.emit("refused:derive-host-identity:unknown-argument:" .. a, 2)
end
out.line(id.slug())
verdict.emit("ok:derive-host-identity:slug", 0)
