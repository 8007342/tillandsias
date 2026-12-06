-- @trace spec:ci-release, order:2628-5u4f
-- @env PATH HOME XDG_CONFIG_HOME GH_CONFIG_DIR GH_TOKEN GITHUB_TOKEN TILLANDSIAS_REPO TILLANDSIAS_GH
--
-- resolve-smoke-release.lua — which published release the curl-install smoke
-- should exercise, by channel (plan order 305, operator directive 2026-07-15).
-- Port of scripts/resolve-smoke-release.sh (shell-to-lua debt, 2628-5u4f).
--
--   daily  (DEFAULT): the newest release INCLUDING prereleases — the latest
--          daily, which is what the next promotion candidate will be.
--   stable: the newest NON-prerelease — what /releases/latest resolves to and
--          what the README install URLs serve. Smoke it once after a promotion.
--
-- Usage: tillandsias-plan script run scripts/lua/resolve-smoke-release.lua -- [daily|stable]
-- GRAMMAR (the verdict line; feed base to install.sh as TILLANDSIAS_RELEASE_BASE):
--   ok:smoke-release:channel:<daily|stable> tag:v#.#.#.# base:https://...   (0)
--   refused:smoke-release:bad-channel:<c>                                   (2)
--   blocked:smoke-release:no-release:<channel>                              (1)
-- The .sh printed `channel:… tag:… base:…` and `refused:no-release:…`;
-- neither is a door verdict word, so both now carry a grammar word first.
--
-- Seams: TILLANDSIAS_REPO (default 8007342/tillandsias), TILLANDSIAS_GH (the gh to run).

local REPO = env.get("TILLANDSIAS_REPO") or ""
if REPO == "" then REPO = "8007342/tillandsias" end
local GH = env.get("TILLANDSIAS_GH") or ""
if GH == "" then GH = "gh" end
local CHANNEL = arg[1] or "daily"

-- Canonical tag grammar: rejects junk like a double-'v' historical tag that
-- would otherwise sort first by API order.
local function parse(tag)
    local a, b, c, d = tag:match("^v(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a then return nil end
    return { tonumber(a), tonumber(b), tonumber(c), tonumber(d) }
end
local function newer(x, y)
    for i = 1, 4 do if x[i] ~= y[i] then return x[i] > y[i] end end
    return false
end
local function gh(args)
    local a = { GH }
    for _, x in ipairs(args) do a[#a + 1] = x end
    local ok, r = pcall(proc.run, { argv = a, timeout_ms = 120000 })
    if not ok or r.code ~= 0 then return "" end
    return r.stdout or ""
end

local function no_release(why)
    log.raw("No " .. CHANNEL .. " release found for " .. REPO .. ": " .. why .. "\n")
    verdict.emit("blocked:smoke-release:no-release:" .. CHANNEL, 1)
end

local tag
if CHANNEL == "daily" then
    -- Newest well-formed release of ANY kind: filter to the grammar, then the
    -- highest version, robust to API order AND to stray malformed tags.
    local best, bestv
    for l in gh{ "api", "--paginate", "repos/" .. REPO .. "/releases", "--jq", ".[].tag_name" }:gmatch("[^\n]+") do
        local t = text.trim(l)
        local v = parse(t)
        if v and (not bestv or newer(v, bestv)) then best, bestv = t, v end
    end
    tag = best
elseif CHANNEL == "stable" then
    tag = text.trim(gh{ "api", "repos/" .. REPO .. "/releases/latest", "--jq", ".tag_name" })
    if tag ~= "" and tag ~= "null" and not parse(tag) then
        no_release("the resolved tag '" .. tag .. "' is malformed (expected v#.#.#.#)")
    end
else
    log.raw("usage: resolve-smoke-release.lua -- [daily|stable]\n")
    verdict.emit("refused:smoke-release:bad-channel:" .. CHANNEL, 2)
end

if not tag or tag == "" or tag == "null" then
    no_release("a stable channel needs at least one promoted release")
end
-- Per-tag download base works for BOTH channels and pins the exact artifact.
verdict.emit("ok:smoke-release:channel:" .. CHANNEL .. " tag:" .. tag
    .. " base:https://github.com/" .. REPO .. "/releases/download/" .. tag, 0)
