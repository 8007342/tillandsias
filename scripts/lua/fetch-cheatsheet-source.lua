#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:cheatsheet-source-layer, spec:cheatsheets-license-tiered, order:2679-uemx
-- @env HOME CARGO_HOME CARGO_TARGET_DIR XDG_CACHE_HOME
-- @env-profile net-egress
--
-- fetch-cheatsheet-source.lua — PORTED from fetch-cheatsheet-source.sh
-- (2679-uemx): the verbatim fetcher for the cheatsheet-source layer, run by
-- the tillandsias-policy binary (`fetch-cheatsheet-source`), which this builds
-- and hands the tree to. The net-egress profile forwards the proxy and CA
-- variables, so a forge's egress proxy still applies to the policy binary's curl.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/fetch-cheatsheet-source.lua -- <URL> [--cite cheatsheets/<path>] [--manual-review] [--force]
--   tillandsias-plan script run scripts/lua/fetch-cheatsheet-source.lua -- --tier=bundled [--max-age-days N] [--dry-run]
--
-- The policy binary's own output is relayed unchanged; the last line is the
-- door's verdict: ok:cheatsheet-source-fetch | violation:cheatsheet-source-fetch:policy-rc-<n>
-- | refused:no-runnable-tillandsias-policy (...).

local pb = require("common.policybin")
local ROOT = pb.root()
local POLICY = pb.resolve_or_refuse(ROOT)
local rc = pb.exec(POLICY, "fetch-cheatsheet-source", ROOT, arg or {})
if rc == 0 then verdict.emit("ok:cheatsheet-source-fetch", 0) end
verdict.emit("violation:cheatsheet-source-fetch:policy-rc-" .. tostring(rc), (rc >= 1 and rc <= 3) and rc or 1,
    "  why: the policy fetcher refused (its own lines above name the cause)\n"
    .. "  remedy: follow the fetcher's remedy above")
