-- @trace order:2551-rclc, order:2554-acgr, order:2809-uwxq, spec:inference-policy-router
-- @class observing
-- @env OPENCODE_CONFIG_FILE OPENCODE_AUTH_LIST_FILE OPENCODE_MODELS_FILE
-- @read-env OPENCODE_CONFIG_FILE OPENCODE_AUTH_LIST_FILE OPENCODE_MODELS_FILE
--
-- opencode-cloud-agents.lua — the body of opencode_cloud_agents_config
-- (images/default/lib-local-models.sh), run by `tillandsias-plan script run
-- --helper`. It adds the cloud subagents of "Router Cloud + LemonadeLocal"
-- (FORGE-ROUTER-1) to $OPENCODE_CONFIG_FILE and prints the result.
--
-- Inputs (files, never credentials):
--   OPENCODE_AUTH_LIST_FILE  the text `opencode auth list` printed: provider
--                            NAMES only. An "OpenAI" line means a login exists.
--   OPENCODE_MODELS_FILE     the text `opencode models openai` printed: the
--                            model list of the OpenCode installed in this forge.
--
-- Output (stdout): line 1 is the new config as one-line JSON; every further
-- line is `cloud-list:<model>`, one allowed cloud model (names only, never a
-- key). The CALLER writes those to the router's OPENCODE_ROUTER_CLOUD_FILE:
-- that file lives in the forge's $TMPDIR, outside the repository root, and
-- the runtime's fs.* is repo-scoped (order 2809-uwxq), so this helper never
-- writes it itself.
--
-- Big Pickle (cloud-big-pickle, in the overlay) is always allowed. With an
-- OpenAI login, the LATEST version of each family Luna, Terra, Sol and Astra,
-- and its -fast variant when listed, becomes a subagent cloud-<model id>.
-- Every cloud subagent may task only lemon-* (local) agents (FORGE-ROUTER-3).
-- Prints `refused:cloud-agents:<why>` as its only line on a bad call.

local FAMILIES = { "luna", "terra", "sol", "astra" }

local function die(msg)
    print(msg)
    error("__refused__", 0)
end

local function read(path)
    if not path or path == "" then return "" end
    local ok, s = pcall(fs.read, path)
    return (ok and s) or ""
end

local function version_key(v)
    local parts = {}
    for n in v:gmatch("%d+") do parts[#parts + 1] = tonumber(n) end
    return parts
end

local function newer(a, b)
    local x, y = version_key(a), version_key(b)
    for i = 1, math.max(#x, #y) do
        local p, q = x[i] or 0, y[i] or 0
        if p ~= q then return p > q end
    end
    return false
end

local function main()
    local cpath = env.get("OPENCODE_CONFIG_FILE") or ""
    if cpath == "" then die("refused:cloud-agents:usage (OPENCODE_CONFIG_FILE unset)") end
    local craw = read(cpath)
    if craw == "" then die("refused:cloud-agents:config-unreadable:" .. cpath) end
    local jok, cfg = pcall(json.parse, craw)
    if not jok or type(cfg) ~= "table" then die("refused:cloud-agents:config-not-json") end

    -- Presence only: strip ANSI, look for a provider line naming OpenAI.
    local auth = read(env.get("OPENCODE_AUTH_LIST_FILE")):gsub("\27%[[%d;]*m", "")
    local signed_in = false
    for line in auth:gmatch("[^\n]+") do
        if line:lower():match("^[^%w]*openai%f[^%w]") then signed_in = true end
    end

    local list = { "opencode/big-pickle" }
    cfg.agent = cfg.agent or {}
    if signed_in then
        local seen, latest = {}, {}
        for id in read(env.get("OPENCODE_MODELS_FILE")):gmatch("[^%s]+") do
            id = id:gsub("^openai/", "")
            local base, fast = id, ""
            if id:sub(-5) == "-fast" then base, fast = id:sub(1, -6), "-fast" end
            local ver, fam = base:match("^gpt%-(%d[%d%.]*)%-(%a+)$")
            if ver then
                seen[id] = true
                if fast == "" then
                    for _, f in ipairs(FAMILIES) do
                        if fam == f and (not latest[f] or newer(ver, latest[f])) then latest[f] = ver end
                    end
                end
            end
        end
        for _, f in ipairs(FAMILIES) do
            local v = latest[f]
            if v then
                for _, id in ipairs({ "gpt-" .. v .. "-" .. f, "gpt-" .. v .. "-" .. f .. "-fast" }) do
                    if seen[id] then
                        list[#list + 1] = "openai/" .. id
                        cfg.agent["cloud-" .. id] = {
                            model = "openai/" .. id,
                            mode = "subagent",
                            description = "Cloud subagent on OpenAI " .. id .. " for Router Cloud + LemonadeLocal. May delegate busy work to local lemon-* subagents; never to another cloud agent.",
                            permission = { task = { ["*"] = "deny", ["lemon-*"] = "allow" } },
                        }
                    end
                end
            end
        end
    end

    print(json.encode(cfg))
    for _, m in ipairs(list) do print("cloud-list:" .. m) end
end

local ok, err = pcall(main)
if not ok and err ~= "__refused__" then print("refused:cloud-agents:error:" .. tostring(err)) end
