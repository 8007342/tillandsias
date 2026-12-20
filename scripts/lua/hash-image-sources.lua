#!/usr/bin/env -S tillandsias-plan script run
-- @env PWD
-- @trace spec:init-incremental-builds, order:2924-5j9m
--
-- hash-image-sources.lua — print the content hash of an image's sources; the rules
-- are in lib/lua/common/image_sources.lua. build-image.sh tags the image with it.
--
-- Usage: tillandsias-plan script run scripts/lua/hash-image-sources.lua -- IMAGE_NAME IMAGE_DIR REPO_ROOT
-- Verdict: ok:image-sources:<64 hex>           0
--          refused:image-sources:<image>       1   the reason and remedy are on stderr
--          refused:image-sources:usage         2

local fixture = require "common.fixture"
local here = fixture.native_path(env.get("PWD") or "")
local function abs(p)
    p = fixture.native_path(p)
    if p == "." then return here end
    if p:match("^/") or p:match("^%a:") then return p end
    return here .. "/" .. p:gsub("^%./", "")
end
local name, dir, root = arg[1], arg[2], arg[3]
if not root or arg[4] then
    log.raw("  why: three arguments are needed\n  remedy: pass IMAGE_NAME IMAGE_DIR REPO_ROOT, e.g. git images/git \"$PWD\"")
    verdict.emit("refused:image-sources:usage", 2)
end
local h, why, remedy = require("common.image_sources").hash(name, abs(dir), abs(root))
if not h then
    log.raw("  why: " .. why .. "\n  remedy: " .. remedy)
    verdict.emit("refused:image-sources:" .. name, 1)
end
verdict.emit("ok:image-sources:" .. h, 0)
