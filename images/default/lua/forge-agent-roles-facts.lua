-- @trace order:3001-mpym, spec:project-agent-roles
-- @class observing
-- @env AGENT_ROLES_HARNESS AGENT_ROLES_CONFIG AGENT_ROLES_NATIVE
-- @read-env AGENT_ROLES_HARNESS AGENT_ROLES_CONFIG AGENT_ROLES_NATIVE
--
-- forge-agent-roles-facts.lua — the lane's facts for `tillandsias-plan roles
-- render` (openspec/changes/project-agent-roles, sections 3, 4 and 6), read
-- from the config this forge already wrote. Run by agent_roles_install
-- (images/default/lib-common.sh) through `tillandsias-plan script run --helper`.
--
-- Inputs:
--   AGENT_ROLES_HARNESS  claude-code or opencode
--   AGENT_ROLES_CONFIG   the harness's generated config: ~/.claude.json, or
--                        ~/.config/opencode/config.json
--   AGENT_ROLES_NATIVE   agent names the harness has without us, one per line
--                        (the project's own agent files, and the user's)
--
-- Output (stdout): the facts as one JSON line, or `refused:agent-roles-facts:<why>`.
--
-- Nothing is chosen here. Tools are the harness's own plus the MCP servers the
-- config runs; experts and messages come with forge-plan, which serves both.
-- The local tiers are the models of the image's own lemon-delegate and
-- lemon-coder (the design's DELEGATE and CODE roles). The cloud tiers are not
-- defined yet, so no cloud model is given and a cloud role is left out with a note.

local BUILTIN = { "read", "search", "edit", "shell", "web" }
local LOCAL_TIERS = { ["local-small"] = "lemon-delegate", ["local-large"] = "lemon-coder" }

local function die(msg)
    print(msg)
    error("__refused__", 0)
end

local function main()
    local harness = env.get("AGENT_ROLES_HARNESS") or ""
    if harness ~= "claude-code" and harness ~= "opencode" then die("refused:agent-roles-facts:harness:" .. harness) end
    local path = env.get("AGENT_ROLES_CONFIG") or ""
    local ok, raw = pcall(fs.read, path)
    if not ok or not raw or raw == "" then die("refused:agent-roles-facts:config-unreadable:" .. path) end
    local jok, cfg = pcall(json.parse, raw)
    if not jok or type(cfg) ~= "table" then die("refused:agent-roles-facts:config-not-json:" .. path) end

    local tools = {}
    for _, t in ipairs(BUILTIN) do tools[#tools + 1] = t end
    local servers = (harness == "opencode" and cfg.mcp or cfg.mcpServers) or {}
    local names = {}
    for name in pairs(servers) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do tools[#tools + 1] = "mcp:" .. name end
    if servers["forge-plan"] then
        tools[#tools + 1] = "experts"
        tools[#tools + 1] = "messages"
    end

    local models, native, agents = {}, {}, (harness == "opencode" and cfg.agent) or {}
    if harness == "opencode" then
        for tier, agent in pairs(LOCAL_TIERS) do
            local model = type(agents[agent]) == "table" and agents[agent].model
            if type(model) == "string" and model ~= "" then models[tier] = model end
        end
    end
    for name in pairs(agents) do native[#native + 1] = name end
    for line in (env.get("AGENT_ROLES_NATIVE") or ""):gmatch("[^\n]+") do
        local name = line:match("^%s*(.-)%s*$")
        if name ~= "" then native[#native + 1] = name end
    end
    table.sort(native)
    -- An empty map must stay a JSON object: the renderer reads `models` as one.
    local m = table.is_empty(models) and "{}" or json.encode(models)
    print(('{"tools":%s,"models":%s,"native_agents":%s}'):format(
        json.encode(tools), m, #native > 0 and json.encode(native) or "[]"))
end

local ok, err = pcall(main)
if not ok and err ~= "__refused__" then print("refused:agent-roles-facts:" .. tostring(err)) end
