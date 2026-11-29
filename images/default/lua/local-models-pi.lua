-- @trace order:2454-lhar, order:2473-ocla, spec:default-image
-- @class observing
-- @env LEMONADE_MODELS_ANSWER PI_SETTINGS_FILE OPENCODE_CONFIG_FILE
-- @read-env LEMONADE_MODELS_ANSWER PI_SETTINGS_FILE OPENCODE_CONFIG_FILE
--
-- local-models-pi.lua — the body of lemonade_pi_config (images/default/
-- lib-local-models.sh), run by `tillandsias-plan script run --helper`
-- (openspec forge-lua-helpers). It replaces the jq filters: new forge code
-- carries no jq (coordinator ruling 2026-11-28).
--
-- Argument 1, the mode:
--   models    print pi's models.json for the Lemonade answer in
--             $LEMONADE_MODELS_ANSWER, with baseUrl = argument 2
--   settings  print settings.json: $PI_SETTINGS_FILE (when it exists) with
--             defaultProvider, defaultModel and enabledModels set
--   opencode  print $OPENCODE_CONFIG_FILE (OpenCode config.json) with a
--             provider "lemonade" (baseURL = argument 2) and two primary
--             agents, local-build and local-plan, on the chosen model
--             (order 2473-ocla). Choice rule: a tool-calling model first,
--             then the largest context_length, then the smallest id.
-- Exit 3 with `refused:pi-config:no-local-chat-model` on stderr when the answer
-- lists no downloaded chat or tool-calling model; 2 on a bad call.
--
-- Pi has no model discovery, so its list is generated from the answer.
-- Only downloaded models labelled chat or tool-calling are kept, and none
-- labelled for another modality.

local OTHER = { image = true, audio = true, tts = true, transcription = true,
    embeddings = true, embedding = true, ["3d"] = true, reranking = true }

local function has(labels, want)
    for _, l in ipairs(labels or {}) do
        if l == want then return true end
    end
    return false
end

local function chat_models(answer)
    local out = {}
    for _, m in ipairs((answer and answer.data) or {}) do
        local labels = m.labels or {}
        local chat = has(labels, "chat") or has(labels, "tool-calling")
        local other = false
        for _, l in ipairs(labels) do
            if OTHER[l] then other = true end
        end
        if m.downloaded == true and chat and not other and type(m.id) == "string" then
            out[#out + 1] = m
        end
    end
    return out
end

-- A helper may not call verdict.*: a refusal is the ONLY line on stdout, and
-- lemonade_pi_config turns a `refused:` first line into its error.
local function die(_, msg)
    print(msg)
    error("__refused__", 0)
end

local function main()
local mode = arg[1]
local answer_path = env.get("LEMONADE_MODELS_ANSWER") or ""
if mode ~= "models" and mode ~= "settings" and mode ~= "opencode" then
    die(2, "refused:pi-config:usage (local-models-pi.lua models <base-url> | settings | opencode <base-url>)")
end
if answer_path == "" then die(2, "refused:pi-config:no-answer (LEMONADE_MODELS_ANSWER unset)") end

local ok, raw = pcall(fs.read, answer_path)
if not ok or not raw then die(2, "refused:pi-config:answer-unreadable:" .. answer_path) end
local pok, answer = pcall(json.parse, raw)
if not pok then die(2, "refused:pi-config:answer-not-json") end

local models = chat_models(answer)
if #models == 0 then
    die(3, "refused:pi-config:no-local-chat-model (Lemonade lists no downloaded chat or tool-calling model)")
end

if mode == "opencode" then
    local base = arg[2]
    local cpath = env.get("OPENCODE_CONFIG_FILE") or ""
    if not base or base == "" or cpath == "" then
        die(2, "refused:pi-config:usage (OPENCODE_CONFIG_FILE=<config.json> local-models-pi.lua opencode <base-url>)")
    end
    local rok, craw = pcall(fs.read, cpath)
    if not rok or not craw then die(2, "refused:pi-config:opencode-config-unreadable:" .. cpath) end
    local jok, cfg = pcall(json.parse, craw)
    if not jok or type(cfg) ~= "table" then die(2, "refused:pi-config:opencode-config-not-json") end
    local best
    local function rank(m)
        return has(m.labels, "tool-calling") and 1 or 0, tonumber(m.context_length) or 0
    end
    for _, m in ipairs(models) do
        if not best then best = m else
            local mt, mc = rank(m)
            local bt, bc = rank(best)
            if mt > bt or (mt == bt and (mc > bc or (mc == bc and m.id < best.id))) then best = m end
        end
    end
    local mlist = {}
    for _, m in ipairs(models) do mlist[m.id] = { name = m.id .. " (Lemonade, local)" } end
    cfg.provider = cfg.provider or {}
    cfg.provider.lemonade = {
        npm = "@ai-sdk/openai-compatible",
        name = "Lemonade Server (host, local models)",
        options = { baseURL = base, apiKey = "lemonade-local" },
        models = mlist,
    }
    cfg.agent = cfg.agent or {}
    local chosen = "lemonade/" .. best.id
    cfg.agent["local-build"] = {
        model = chosen,
        mode = "primary",
        description = "Build on a LOCAL model served by the host's Lemonade Server (" .. best.id .. "); nothing leaves the machine (order 2473-ocla).",
    }
    cfg.agent["local-plan"] = {
        model = chosen,
        mode = "primary",
        description = "Plan on a LOCAL model served by the host's Lemonade Server (" .. best.id .. "): read-only, no write, edit or bash (order 2473-ocla).",
        tools = { write = false, edit = false, bash = false },
    }
    print(json.encode(cfg))
elseif mode == "models" then
    local base = arg[2]
    if not base or base == "" then die(2, "refused:pi-config:usage (local-models-pi.lua models <base-url>)") end
    local list = {}
    for _, m in ipairs(models) do
        local ctx = tonumber(m.context_length) or 8192
        if ctx < 1024 then ctx = 1024 end
        local input = { "text" }
        if has(m.labels, "vision") then input[#input + 1] = "image" end
        list[#list + 1] = {
            id = m.id,
            name = m.id,
            contextWindow = ctx,
            maxTokens = math.min(16384, math.floor(ctx / 4)),
            reasoning = has(m.labels, "reasoning"),
            input = json.array(input),
            compat = { supportsDeveloperRole = false, supportsStore = false },
        }
    end
    print(json.encode({
        providers = {
            lemonade = {
                baseUrl = base,
                api = "openai-completions",
                apiKey = "lemonade-local",
                models = json.array(list),
            },
        },
    }))
else
    -- The default prefers a model that can call tools.
    local default = models[1].id
    for _, m in ipairs(models) do
        if has(m.labels, "tool-calling") then default = m.id; break end
    end
    local settings = {}
    local spath = env.get("PI_SETTINGS_FILE") or ""
    if spath ~= "" then
        local rok, sraw = pcall(fs.read, spath)
        if rok and sraw and sraw:match("%S") then
            local jok, parsed = pcall(json.parse, sraw)
            if jok and type(parsed) == "table" then settings = parsed end
        end
    end
    settings.defaultProvider = "lemonade"
    settings.defaultModel = default
    settings.enabledModels = json.array({ "lemonade/*" })
    print(json.encode(settings))
end
end

local done, err = pcall(main)
if not done and err ~= "__refused__" then error(err, 0) end
