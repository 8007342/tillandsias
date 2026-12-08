-- @trace order:2685-3262 order:2711-iykj spec:inference-policy-router
-- @env RENDER_CAP RENDER_OVERLAY RENDER_OUT RENDER_NOW
--
-- render-surfaces.lua: B1 of the context-metered local-experts router.
-- Renders every agent harness surface in a forge from ONE capability record
-- (CAP, order 2686-wvip; schema
-- openspec/specs/inference-policy-router/capability-record.schema.json):
--
--   opencode/config.json      providers, agents, MCPs, instructions
--   claude/mcp.json           mcpServers
--   copilot/mcp-config.json   mcpServers
--   antigravity/mcp_config.json mcpServers
--   AGENTS.md                 the core prompt block plus one capability line,
--                             then one `media:` line per present media
--                             capability (2711-iykj)
--   forge-core-prompt.md      the core prompt plus the same media lines
--   media-capabilities.txt    the media lines alone, for `tellme about media`
--                             (empty when none is present)
--
-- Gating (from CAP .capabilities):
--   local_chat    -> the lemonade-router provider, every lemon-* agent, both
--                    Router * LemonadeLocal agents, and lemon-* task grants
--   local_experts -> the tillandsias-experts provider and the
--                    local-experts / lemon-experts agents
--   vision        -> the lemonade-router "vision" model
--   delegate      -> the lemonade-router "delegate" model and lemon-delegate,
--                    only when CAP .roles has a DELEGATE model
-- A record that is missing, unparseable, of another schema_version, or STALE
-- (observed_at + max_age_secs before now) renders RETRIEVE-ONLY: every local
-- capability false (the schema's own stale rule). The forge-plan MCP stays,
-- so retrieval still works.
--
-- The core prompt (config-overlay/opencode/instructions/forge-core-prompt.md) is written ONCE and
-- every lane reads that same text: opencode through `instructions`, the
-- other harnesses through AGENTS.md.
--
-- Inputs: RENDER_CAP (record path), RENDER_OVERLAY (default
-- images/default/config-overlay), RENDER_OUT (output dir, required),
-- RENDER_NOW (ISO UTC instant, for fixtures; default now).

local OVERLAY = (env.get("RENDER_OVERLAY") or "images/default/config-overlay"):gsub("/$", "")
local OUT = (env.get("RENDER_OUT") or ""):gsub("/$", "")
local CAP_PATH = env.get("RENDER_CAP") or ""
if OUT == "" then
    verdict.emit("refused:render-surfaces:no-out", 2, "  why: set RENDER_OUT to the directory the surfaces are written to")
end

-- ISO-8601 UTC -> unix seconds, without the host timezone (os.time is local).
local function iso_secs(s)
    local y, mo, d, h, mi, se = tostring(s):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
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

local function read_json(path)
    local okr, raw = pcall(fs.read, path)
    if not okr or not raw then return nil, "unreadable" end
    local okp, v = pcall(json.parse, raw)
    if not okp or type(v) ~= "table" then return nil, "not-json" end
    return v
end

-- ── the record, and the reason it is or is not trusted ──
local cap, why = nil, "no-record"
if CAP_PATH ~= "" then cap, why = read_json(CAP_PATH) end
local mode = "live"
if not cap then
    mode = "retrieve-only:" .. why
elseif cap.schema_version ~= 1 then
    mode, cap = "retrieve-only:schema-" .. tostring(cap.schema_version), nil
else
    local seen, age = iso_secs(cap.observed_at), tonumber(cap.max_age_secs)
    local now = iso_secs(env.get("RENDER_NOW") or time.iso_utc())
    if not seen or not age or not now then
        mode, cap = "retrieve-only:bad-observed_at", nil
    elseif now - seen > age then
        mode = string.format("retrieve-only:stale-%ds", now - seen)
        cap = nil
    end
end
local caps = (cap and cap.capabilities) or {}
local local_chat = caps.local_chat == true
local local_experts = caps.local_experts == true
local vision = local_chat and caps.vision == true
local delegate = local_chat and cap ~= nil and type(cap.roles) == "table" and type(cap.roles.DELEGATE) == "table" and #cap.roles.DELEGATE > 0

-- ── opencode ──
local oc = read_json(OVERLAY .. "/opencode/config.json")
if not oc then
    verdict.emit("could-not-run:render-surfaces:no-opencode-overlay", 3, "  why: " .. OVERLAY .. "/opencode/config.json is missing or not JSON")
end
local function lemonade_agent(name, a)
    return name:match("^lemon%-") or name:match("LemonadeLocal") or tostring(a.model or ""):match("^lemonade%-router/")
end
local function experts_agent(name, a)
    return name == "local-experts" or tostring(a.model or ""):match("^tillandsias%-experts/")
end
for name, a in pairs(oc.agent or {}) do
    local drop = false
    if experts_agent(name, a) then drop = not local_experts
    elseif lemonade_agent(name, a) then drop = not local_chat
    end
    if name == "lemon-delegate" and not delegate then drop = true end
    if drop then
        oc.agent[name] = nil
    elseif not local_chat and type(a.permission) == "table" and type(a.permission.task) == "table" then
        a.permission.task["lemon-*"] = nil
    end
end
if oc.provider then
    if not local_chat then oc.provider["lemonade-router"] = nil end
    if not local_experts then oc.provider["tillandsias-experts"] = nil end
    local lr = oc.provider["lemonade-router"]
    if lr and lr.models then
        if not vision then lr.models.vision = nil end
        if not delegate then lr.models.delegate = nil end
    end
end
local CORE = "/home/forge/.config-overlay/opencode/instructions/forge-core-prompt.md"
local instr = { CORE }
for _, p in ipairs(oc.instructions or {}) do if p ~= CORE then instr[#instr + 1] = p end end
oc.instructions = instr

-- ── the other MCP surfaces: the same server set, read from their overlays ──
local mcp_files = { "claude/mcp.json", "copilot/mcp-config.json", "antigravity/mcp_config.json" }
local rendered = {}
for _, rel in ipairs(mcp_files) do
    local doc = read_json(OVERLAY .. "/" .. rel)
    if not doc or type(doc.mcpServers) ~= "table" then
        verdict.emit("could-not-run:render-surfaces:bad-overlay:" .. rel, 3, "  why: " .. OVERLAY .. "/" .. rel .. " has no mcpServers object")
    end
    rendered[rel] = doc
end

-- ── AGENTS.md: the core prompt, verbatim, and the capability line ──
local okc, core = pcall(fs.read, OVERLAY .. "/opencode/instructions/forge-core-prompt.md")
if not okc or not core or core == "" then
    verdict.emit("could-not-run:render-surfaces:no-core-prompt", 3, "  why: " .. OVERLAY .. "/opencode/instructions/forge-core-prompt.md is missing")
end
local function yn(b) return b and "yes" or "no" end
local capline = string.format("capability: mode=%s profile=%s tier=%s local_chat=%s local_experts=%s vision=%s delegate=%s cloud=%s",
    mode, tostring(cap and cap.profile or "unknown"), tostring(cap and cap.accel and cap.accel.tier or "unknown"),
    yn(local_chat), yn(local_experts), yn(vision), yn(delegate), yn(cap == nil or caps.cloud ~= false))
local agents_md = "<!-- tillandsias:forge-core BEGIN (render-surfaces.lua; do not edit) -->\n"
    .. core:gsub("\n*$", "\n") .. "\n" .. capline .. "\n<!-- tillandsias:forge-core END -->\n"

-- ── media lines (2711-iykj): one per present capability, none when absent ──
-- Wording is a DRAFT pending the operator's OK. Each line names at most
-- MEDIA_MAX_MODELS models so the first-turn block stays inside its budget.
local MEDIA_MAX_MODELS = 3
local media = (cap and type(cap.media) == "table") and cap.media or {}
local afford = {}
for _, a in ipairs(type(media.affordances) == "table" and media.affordances or {}) do afford[a] = true end
local function models(kind)
    local l = type(media[kind]) == "table" and media[kind] or {}
    local names = {}
    for i, id in ipairs(l) do
        if i > MEDIA_MAX_MODELS then names[#names + 1] = "+" .. (#l - MEDIA_MAX_MODELS) .. " more" break end
        names[#names + 1] = tostring(id)
    end
    return names
end
local MEDIA_KINDS = {
    { "image", "make images", "POST /api/v1/images/generations" },
    { "tts", "speak text aloud (TTS)", "POST /api/v1/audio/speech" },
    { "transcribe", "transcribe audio (STT)", "POST /api/v1/audio/transcriptions" },
    { "music", "make music and sound effects", nil },
}
local media_lines = {}
for _, k in ipairs(MEDIA_KINDS) do
    local kind, verb, route = k[1], k[2], k[3]
    local names = models(kind)
    if cap and caps[kind] == true and #names > 0 then
        local line = "media: you can " .. verb .. " with " .. table.concat(names, ", ")
        if route and afford["relay-media"] then line = line .. " via " .. route .. " on the lemonade relay" end
        media_lines[#media_lines + 1] = line
    end
end
if cap and afford.studio then media_lines[#media_lines + 1] = "media: Studio image pipelines (ComfyUI-style) are available" end
if cap and afford.blender then media_lines[#media_lines + 1] = "media: headless Blender (blender -b) is available for 3D renders" end
local media_block = #media_lines > 0 and (table.concat(media_lines, "\n") .. "\n") or ""
agents_md = "<!-- tillandsias:forge-core BEGIN (render-surfaces.lua; do not edit) -->\n"
    .. core:gsub("\n*$", "\n") .. "\n" .. capline .. "\n" .. media_block .. "<!-- tillandsias:forge-core END -->\n"
local core_out = core:gsub("\n*$", "\n") .. (media_block ~= "" and ("\n" .. media_block) or "")

-- ── write ──
for _, d in ipairs({ OUT, OUT .. "/opencode", OUT .. "/claude", OUT .. "/copilot", OUT .. "/antigravity" }) do pcall(fs.mkdir, d) end
fs.write(OUT .. "/opencode/config.json", json.encode(oc) .. "\n")
for rel, doc in pairs(rendered) do fs.write(OUT .. "/" .. rel, json.encode(doc) .. "\n") end
fs.write(OUT .. "/forge-core-prompt.md", core_out)
-- always written, EMPTY when no media capability is present, so a stale list never survives a re-render
fs.write(OUT .. "/media-capabilities.txt", media_block)
fs.write(OUT .. "/AGENTS.md", agents_md)

local agents = {}
for name in pairs(oc.agent or {}) do agents[#agents + 1] = name end
table.sort(agents)
print(capline)
for _, l in ipairs(media_lines) do print(l) end
-- the first-turn block every lane reads: its size, so a budget check can hold it
print(string.format("first-turn-block: chars=%d est_tokens=%d", #agents_md, math.ceil(#agents_md / 4)))
print("agents: " .. table.concat(agents, ","))
verdict.emit("ok:render-surfaces:" .. mode .. ":agents=" .. #agents, 0)
