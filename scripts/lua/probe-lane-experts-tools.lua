#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2886-j7yf, spec:forge-environment-discoverability
-- @env HOME LANE_CLAUDE_CONFIG LANE_CLAUDE_MEMORY LANE_FORGE_PLAN_SERVER
-- @read-env HOME LANE_CLAUDE_CONFIG LANE_CLAUDE_MEMORY
--
-- probe-lane-experts-tools.lua — run INSIDE a Claude forge lane, it lists the
-- tools the lane's forge-plan MCP server offers and checks that the lane is
-- wired to reach the Local Experts:
--   1 the lane's Claude config (~/.claude.json) registers forge-plan
--   2 that server's tools/list names experts_retrieve, spec_answer and
--     methodology_ask (asked over stdio, the way Claude Code asks)
--   3 ~/.claude/CLAUDE.md (linked to forge-agent-guidance.md by
--     link_forge_agent_guidance) carries the Local Experts section
--
-- Usage: tillandsias-plan script run scripts/lua/probe-lane-experts-tools.lua
-- Overrides (a fixture's scratch lane): LANE_CLAUDE_CONFIG, LANE_CLAUDE_MEMORY,
-- LANE_FORGE_PLAN_SERVER.
-- Verdict: ok:lane-experts-tools:<n> tools | violation:lane-experts-tools:<what>

local home = env.get("HOME") or ""
local function pick(k, d) local v = env.get(k); return (v and v ~= "") and v or d end
local opts = {
    ["claude-config"] = pick("LANE_CLAUDE_CONFIG", home .. "/.claude.json"),
    memory = pick("LANE_CLAUDE_MEMORY", home .. "/.claude/CLAUDE.md"),
    server = pick("LANE_FORGE_PLAN_SERVER", nil),
}

local NEED = { "experts_retrieve", "spec_answer", "methodology_ask" }
local missing = {}

-- 1: the config Claude Code reads its user-scope MCP servers from.
local server = opts.server
local okc, cfg = pcall(function() return json.parse(fs.read(opts["claude-config"])) end)
local entry = okc and type(cfg) == "table" and type(cfg.mcpServers) == "table" and cfg.mcpServers["forge-plan"] or nil
if type(entry) ~= "table" or type(entry.command) ~= "string" then
    missing[#missing + 1] = "config:no-forge-plan-server(" .. opts["claude-config"] .. ")"
elseif not server then
    server = entry.command
end

-- 2: the tools that server offers, over stdio.
local names = {}
if server then
    local req = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"probe-lane-experts-tools","version":"1"}}}\n'
        .. '{"jsonrpc":"2.0","method":"notifications/initialized"}\n'
        .. '{"jsonrpc":"2.0","id":2,"method":"tools/list"}\n'
    local r = proc.run{ argv = { require("common.fixture").posix_shell(), server }, stdin = req, timeout_ms = 60000 }
    for _, l in ipairs(text.lines(r.stdout or "")) do
        local ok, d = pcall(json.parse, l)
        if ok and type(d) == "table" and d.id == 2 and type(d.result) == "table" then
            for _, t in ipairs(d.result.tools or {}) do names[#names + 1] = t.name end
        end
    end
    out.line("tools: " .. (#names > 0 and table.concat(names, " ") or "<none>"))
    local have = {}
    for _, n in ipairs(names) do have[n] = true end
    for _, n in ipairs(NEED) do
        if not have[n] then missing[#missing + 1] = "tool:" .. n end
    end
end

-- 3: the instruction block.
local okm, mem = pcall(fs.read, opts.memory)
if not okm or not mem:find("<!-- tillandsias:local-experts ", 1, true) then
    missing[#missing + 1] = "memory:no-local-experts-block(" .. opts.memory .. ")"
end

if #missing == 0 then verdict.ok("lane-experts-tools:" .. #names .. " tools") end
verdict.emit("violation:lane-experts-tools:" .. table.concat(missing, ","), 1)
