-- @trace order:2711-iykj spec:inference-policy-router
-- @env TILLANDSIAS_CAPABILITY_JSON TILLANDSIAS_CAPABILITY_FILE TILLANDSIAS_FORGE_GUIDANCE FORGE_MEDIA_OVERLAY FORGE_MEDIA_OUT FORGE_MEDIA_NOW
--
-- forge-media-guidance.lua: the forge-start step that tells every agent which
-- media tools this forge has. Run by agent-profile.sh (render_forge_media_guidance)
-- before it links the forge guidance as each harness's user-level
-- AGENTS.md / CLAUDE.md / GEMINI.md, so the file those links point at is the
-- one written here.
--
-- Reads the capability record the tray passed at launch
-- (TILLANDSIAS_CAPABILITY_JSON; TILLANDSIAS_CAPABILITY_FILE as a fallback),
-- applies the schema's stale rule, and writes into FORGE_MEDIA_OUT:
--   forge-agent-guidance.md  the shipped guidance, plus a media section with
--                            one `media:` line per present capability; the
--                            section is absent when none is present
--   media-capabilities.txt   the same lines alone (empty when none), which
--                            `tellme about media` prints
-- The lines come from forge-media-lines.lua, the module render-surfaces.lua
-- uses, so the two surfaces cannot drift.
--
-- Verdict: ok:forge-media-guidance:<n>-lines:<mode> | could-not-run:forge-media-guidance:<why>

local OVERLAY = (env.get("FORGE_MEDIA_OVERLAY") or "/home/forge/.config-overlay"):gsub("/$", "")
local OUT = (env.get("FORGE_MEDIA_OUT") or ""):gsub("/$", "")
if OUT == "" then
    verdict.emit("could-not-run:forge-media-guidance:no-out", 2,
        "  why: FORGE_MEDIA_OUT names no directory to write the guidance into\n  remedy: run it through agent-profile.sh render_forge_media_guidance, which sets it")
end

local function read(path)
    local ok, body = pcall(fs.read, path)
    if ok and body then return body end
end

local okm, msrc = pcall(fs.read, OVERLAY .. "/mcp/forge-media-lines.lua")
local MEDIA = okm and msrc and load(msrc, "=forge-media-lines", "t")()
if not MEDIA then
    verdict.emit("could-not-run:forge-media-guidance:no-media-module", 2,
        "  why: " .. OVERLAY .. "/mcp/forge-media-lines.lua is missing\n  remedy: rebuild the forge image; the module ships in config-overlay/mcp/")
end

local raw = env.get("TILLANDSIAS_CAPABILITY_JSON")
if not raw or raw == "" then raw = read(env.get("TILLANDSIAS_CAPABILITY_FILE") or "/run/tillandsias/capability.json") end
local cap
if raw then
    local okp, v = pcall(json.parse, raw)
    if okp and type(v) == "table" then cap = v end
end
local mode
cap, mode = MEDIA.trusted(cap, env.get("FORGE_MEDIA_NOW") or time.iso_utc())
local lines = MEDIA.lines(cap)

-- The shipped guidance is the source; never our own output (a re-run would
-- append the section twice).
local out_guidance = OUT .. "/forge-agent-guidance.md"
local src = env.get("TILLANDSIAS_FORGE_GUIDANCE")
if not src or src == "" or src == out_guidance then src = OVERLAY .. "/mcp/forge-agent-guidance.md" end
local guidance = read(src) or ""

local block = #lines > 0 and (table.concat(lines, "\n") .. "\n") or ""
local body = guidance
if block ~= "" then
    body = guidance:gsub("\n*$", "\n") .. "\n## Media tools in this forge\n\n"
        .. "Use a tool listed here rather than saying you cannot; `tellme about media` prints this list.\n\n"
        .. block
end

pcall(fs.mkdir, OUT)
fs.write(out_guidance, body)
fs.write(OUT .. "/media-capabilities.txt", block)
for _, l in ipairs(lines) do out.line(l) end
verdict.emit("ok:forge-media-guidance:" .. #lines .. "-lines:" .. mode, 0)
