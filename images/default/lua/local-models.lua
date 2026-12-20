-- @trace order:2473-ocla, order:2480-pilr, order:2572-lmpa, order:2573-lmlb, spec:default-image
-- @class observing
-- @env LEMONADE_MODELS_ANSWER OPENCODE_CONFIG_FILE LEMONADE_CATALOG_FILE LOCAL_MODELS_SOURCE
-- @read-env LEMONADE_MODELS_ANSWER OPENCODE_CONFIG_FILE LEMONADE_CATALOG_FILE LOCAL_MODELS_SOURCE
--
-- local-models.lua — the body of lemonade_opencode_config (images/default/
-- lib-local-models.sh), run by `tillandsias-plan script run --helper`
-- (openspec forge-lua-helpers). It replaces the jq filters: new forge code
-- carries no jq (coordinator ruling 2026-11-28).
--
-- Argument 1, the mode:
--   opencode  print $OPENCODE_CONFIG_FILE (OpenCode config.json) with a
--             provider "lemonade" (baseURL = argument 2) and two primary
--             agents, local-build and local-plan, on the chosen model
--             (order 2473-ocla). Choice rule: a tool-calling model first,
--             then the largest context_length, then the smallest id.
--   best      print the local-router model id alone
--   default-agent <name>  print $OPENCODE_CONFIG_FILE with default_agent = <name>
--             (the Local Models lane, order 2573-lmlb)
--
-- `local-router` (order 2480-pilr) is the name the local agents use. The
-- server resolves no model alias, so it is a generated entry whose request
-- carries the resolved id: a lemonade model keyed `local-router` with an `id`
-- override. The choice: the first `coder` row of
-- $LEMONADE_CATALOG_FILE (images/models/lemonade-catalog.tsv, rows in the
-- tray's GPU > NPU > CPU order) that the answer lists; with none, a
-- tool-calling model, then device by recipe (GPU > NPU > CPU), then the
-- largest context_length, then the smallest id.
--
-- LOCAL_MODELS_SOURCE=ollama: the answer is the forge's ollama `GET /v1/models`
-- (no labels, no downloaded flag), the CPU fallback used when Lemonade is
-- unreachable. Every id that is not an embedding, reranker or speech model is
-- a chat model.
-- Exit 3 with `refused:local-models:no-local-chat-model` on stderr when the answer
-- lists no downloaded chat or tool-calling model; 2 on a bad call.
--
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

local SOURCE = env.get("LOCAL_MODELS_SOURCE") or "lemonade"

local function chat_models(answer)
    local out = {}
    if SOURCE == "ollama" then
        for _, m in ipairs((answer and answer.data) or {}) do
            local id = type(m.id) == "string" and m.id:lower() or ""
            if id ~= "" and not (id:find("embed", 1, true) or id:find("rerank", 1, true)
                or id:find("whisper", 1, true) or id:find("tts", 1, true)) then
                out[#out + 1] = { id = m.id, labels = { "chat" } }
            end
        end
        return out
    end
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

-- Device rank of a Lemonade recipe: GPU 3, NPU 2, CPU 1, unknown 0.
local function device(m)
    local r = type(m.recipe) == "string" and m.recipe:lower() or ""
    local id = m.id:lower()
    if r == "flm" or r:find("npu", 1, true) or r == "oga-hybrid" or id:find("%-flm$") or id:find("%-npu$") then return 2 end
    if r == "oga-cpu" or r:find("cpu", 1, true) then return 1 end
    if r == "llamacpp" or r:find("vulkan", 1, true) or r:find("rocm", 1, true) or r:find("cuda", 1, true) then return 3 end
    return 0
end

-- The catalog's `coder` ids, in file order. Unreadable or absent: none.
local function catalog_coders()
    local path = env.get("LEMONADE_CATALOG_FILE") or ""
    if path == "" then return {} end
    local ok, raw = pcall(fs.read, path)
    if not ok or not raw then return {} end
    local ids = {}
    for line in (raw .. "\n"):gmatch("([^\n]*)\n") do
        local role, id = line:match("^([^\t#][^\t]*)\t([^\t]+)")
        if role == "coder" then ids[#ids + 1] = id end
    end
    return ids
end

local function choose(models)
    local by_id = {}
    for _, m in ipairs(models) do by_id[m.id] = m end
    if SOURCE ~= "ollama" then
        for _, id in ipairs(catalog_coders()) do
            if by_id[id] then return by_id[id] end
        end
    end
    local function rank(m)
        return has(m.labels, "tool-calling") and 1 or 0, device(m), tonumber(m.context_length) or 0
    end
    local best
    for _, m in ipairs(models) do
        if not best then best = m else
            local mt, md, mc = rank(m)
            local bt, bd, bc = rank(best)
            if mt ~= bt then if mt > bt then best = m end
            elseif md ~= bd then if md > bd then best = m end
            elseif mc ~= bc then if mc > bc then best = m end
            elseif m.id < best.id then best = m end
        end
    end
    return best
end

-- A helper may not call verdict.*: a refusal is the ONLY line on stdout, and
-- lemonade_opencode_config turns a `refused:` first line into its error.
local function die(_, msg)
    print(msg)
    error("__refused__", 0)
end

local function main()
local mode = arg[1]
-- default-agent <name> (order 2573-lmlb): print $OPENCODE_CONFIG_FILE with
-- default_agent set to <name>. Needs no Lemonade answer.
if mode == "default-agent" then
    local name, cpath = arg[2], env.get("OPENCODE_CONFIG_FILE") or ""
    if not name or name == "" or cpath == "" then
        die(2, "refused:local-models:usage (OPENCODE_CONFIG_FILE=<config.json> local-models.lua default-agent <name>)")
    end
    local rok, craw = pcall(fs.read, cpath)
    if not rok or not craw then die(2, "refused:local-models:opencode-config-unreadable:" .. cpath) end
    local jok, cfg = pcall(json.parse, craw)
    if not jok or type(cfg) ~= "table" then die(2, "refused:local-models:opencode-config-not-json") end
    cfg.default_agent = name
    print(json.encode(cfg))
    return
end
local answer_path = env.get("LEMONADE_MODELS_ANSWER") or ""
if mode ~= "opencode" and mode ~= "best" then
    die(2, "refused:local-models:usage (local-models.lua opencode <base-url> | best)")
end
if answer_path == "" then die(2, "refused:local-models:no-answer (LEMONADE_MODELS_ANSWER unset)") end

local ok, raw = pcall(fs.read, answer_path)
if not ok or not raw then die(2, "refused:local-models:answer-unreadable:" .. answer_path) end
local pok, answer = pcall(json.parse, raw)
if not pok then die(2, "refused:local-models:answer-not-json") end

local models = chat_models(answer)
if #models == 0 then
    die(3, "refused:local-models:no-local-chat-model (Lemonade lists no downloaded chat or tool-calling model)")
end

local best = choose(models)

if mode == "best" then
    print(best.id)
elseif mode == "opencode" then
    local base = arg[2]
    local cpath = env.get("OPENCODE_CONFIG_FILE") or ""
    if not base or base == "" or cpath == "" then
        die(2, "refused:local-models:usage (OPENCODE_CONFIG_FILE=<config.json> local-models.lua opencode <base-url>)")
    end
    local rok, craw = pcall(fs.read, cpath)
    if not rok or not craw then die(2, "refused:local-models:opencode-config-unreadable:" .. cpath) end
    local jok, cfg = pcall(json.parse, craw)
    if not jok or type(cfg) ~= "table" then die(2, "refused:local-models:opencode-config-not-json") end
    -- 2938-qxq6: OpenCode 1.19.6 sends a prior assistant turn's reasoning back
    -- (as reasoning_content) only when the model declares interleaved.field
    -- (provider/transform.ts). Without it the next turn re-renders that turn
    -- WITHOUT the reasoning the slot's KV cache holds, and llama-server
    -- re-prefills from there on every turn.
    local REASONING = { field = "reasoning_content" }
    local mlist = {}
    for _, m in ipairs(models) do mlist[m.id] = { name = m.id .. " (Lemonade, local)", interleaved = REASONING } end
    mlist["local-router"] = { id = best.id, name = "local-router → " .. best.id .. " (Lemonade, local)", interleaved = REASONING }
    cfg.provider = cfg.provider or {}
    cfg.provider.lemonade = {
        npm = "@ai-sdk/openai-compatible",
        name = "Lemonade Server (host, local models)",
        options = { baseURL = base, apiKey = "lemonade-local" },
        models = mlist,
    }
    cfg.agent = cfg.agent or {}
    local chosen = "lemonade/local-router"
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
end
end

local done, err = pcall(main)
if not done and err ~= "__refused__" then error(err, 0) end
