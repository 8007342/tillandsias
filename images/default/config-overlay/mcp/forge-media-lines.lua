-- @trace order:2711-iykj spec:inference-policy-router
--
-- forge-media-lines.lua: the ONE place that turns a capability record (CAP,
-- order 2686-wvip) into `media:` lines. Not run on its own: render-surfaces.lua
-- and forge-media-guidance.lua load it (load(fs.read(path))()) and call
--   M.trusted(cap, now_iso) -> cap or nil, mode   (the schema's stale rule)
--   M.lines(cap)            -> ordered array of lines, empty when none
--
-- One line per PRESENT media capability; a capability that is absent has no
-- line. Each line names at most MAX_MODELS models so the first-turn block
-- stays inside its budget. Wording is a DRAFT pending the operator's OK.

local M = {}

M.MAX_MODELS = 3

-- ISO-8601 UTC -> unix seconds, without the host timezone (os.time is local).
-- Takes the extended form (2026-12-08T12:00:00Z, the CAP) and the compact one
-- time.iso_utc() returns (20261208t120000z).
function M.iso_secs(s)
    local y, mo, d, h, mi, se = tostring(s):match("^(%d%d%d%d)%-?(%d%d)%-?(%d%d)[Tt](%d%d):?(%d%d):?(%d%d)")
    if not y then return nil end
    y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
    if mo <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(se)
end

-- The record when it may be trusted, else nil plus the retrieve-only reason.
function M.trusted(cap, now_iso)
    if type(cap) ~= "table" then return nil, "retrieve-only:no-record" end
    if cap.schema_version ~= 1 then return nil, "retrieve-only:schema-" .. tostring(cap.schema_version) end
    local seen, age, now = M.iso_secs(cap.observed_at), tonumber(cap.max_age_secs), M.iso_secs(now_iso)
    if not seen or not age or not now then return nil, "retrieve-only:bad-observed_at" end
    if now - seen > age then return nil, string.format("retrieve-only:stale-%ds", now - seen) end
    return cap, "live"
end

local KINDS = {
    { "image", "make images", "POST /api/v1/images/generations" },
    { "tts", "speak text aloud (TTS)", "POST /api/v1/audio/speech" },
    { "transcribe", "transcribe audio (STT)", "POST /api/v1/audio/transcriptions" },
    { "music", "make music and sound effects", nil },
}

function M.lines(cap)
    local out = {}
    if type(cap) ~= "table" then return out end
    local caps = type(cap.capabilities) == "table" and cap.capabilities or {}
    local media = type(cap.media) == "table" and cap.media or {}
    local afford = {}
    for _, a in ipairs(type(media.affordances) == "table" and media.affordances or {}) do afford[a] = true end
    for _, k in ipairs(KINDS) do
        local kind, verb, route = k[1], k[2], k[3]
        local l = type(media[kind]) == "table" and media[kind] or {}
        local names = {}
        for i, id in ipairs(l) do
            if i > M.MAX_MODELS then names[#names + 1] = "+" .. (#l - M.MAX_MODELS) .. " more" break end
            names[#names + 1] = tostring(id)
        end
        if caps[kind] == true and #names > 0 then
            local line = "media: you can " .. verb .. " with " .. table.concat(names, ", ")
            if route and afford["relay-media"] then line = line .. " via " .. route .. " on the lemonade relay" end
            out[#out + 1] = line
        end
    end
    if afford.studio then out[#out + 1] = "media: Studio image pipelines (ComfyUI-style) are available" end
    if afford.blender then out[#out + 1] = "media: headless Blender (blender -b) is available for 3D renders" end
    return out
end

return M
