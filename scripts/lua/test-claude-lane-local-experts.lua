#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2886-j7yf, spec:forge-environment-discoverability
--
-- test-claude-lane-local-experts.lua — the Claude forge lane reaches the Local
-- Experts the way the opencode lane does: the forge-plan MCP server is in its
-- config, the forge guidance every harness loads as user-level instructions
-- (forge-agent-guidance.md, linked as ~/.claude/CLAUDE.md, ~/.codex/AGENTS.md,
-- ~/.gemini/GEMINI.md, ~/.config/opencode/AGENTS.md) tells it to ask them
-- first, and probe-lane-experts-tools.lua lists the tools from inside a lane.
--
--   1 WIRED    mcp.json registers forge-plan; the guidance has the Local
--              Experts section naming experts_retrieve, spec_answer and
--              methodology_ask
--   2 LINK     agent-profile.sh, sourced in a scratch HOME, links
--              ~/.claude/CLAUDE.md to that guidance
--   3 PROBE    that scratch lane passes the probe, which lists the three
--              tools over stdio; a lane whose guidance lacks the section is
--              refused (mutant)
--
-- Verdict: ok:claude-lane-local-experts:<n> arms | violation:...

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("claude-lane-local-experts")
local ROOT = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then T:skip("no-plan-binary") end

local GUIDE = "images/default/config-overlay/mcp/forge-agent-guidance.md"
local MARK = "<!-- tillandsias:local-experts "

-- 1
local okm, mcp = pcall(function() return json.parse(fs.read("images/default/config-overlay/claude/mcp.json")) end)
local has_server = okm and type(mcp.mcpServers) == "table" and type(mcp.mcpServers["forge-plan"]) == "table"
local g = fs.read(GUIDE)
local at = g:find(MARK, 1, true)
local sec = at and g:sub(at, (g:find("\n## ", at, true) or #g)) or ""
local names = sec:find("experts_retrieve", 1, true) and sec:find("spec_answer", 1, true) and sec:find("methodology_ask", 1, true)
T:arm("1 WIRED forge-plan in mcp.json; guidance names the three tools", has_server and names ~= nil,
    "server=" .. tostring(has_server) .. " section=" .. tostring(at ~= nil) .. " names=" .. tostring(names ~= nil))

-- 2
local function lane(guide_abs)
    local d = T:scratch("lane")
    -- strict = false: agent-profile.sh is sourced into login shells and is
    -- not written for set -u. Every other TILLANDSIAS_* is dropped so only
    -- the guidance path is in play.
    shell.run("link-guidance", [[
for v in $(compgen -e); do
    case "$v" in TILLANDSIAS_FORGE_GUIDANCE) ;; TILLANDSIAS_*) unset "$v" ;; esac
done
. "$1/images/default/config-overlay/mcp/agent-profile.sh"
]], { args = { ROOT }, cwd = d.abs, timeout_ms = 60000, strict = false,
        env = { HOME = d.abs, TILLANDSIAS_FORGE_GUIDANCE = guide_abs } })
    fs.write(d.rel .. "/claude.json", json.encode({ mcpServers = { ["forge-plan"] = {
        type = "stdio", command = ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh", args = {} } } }))
    return d
end
local good = lane(ROOT .. "/" .. GUIDE)
local linked = fs.exists(good.rel .. "/.claude/CLAUDE.md") and fs.read(good.rel .. "/.claude/CLAUDE.md") == g
T:arm("2 LINK agent-profile.sh links ~/.claude/CLAUDE.md to the guidance", linked, "linked=" .. tostring(linked))

-- 3
local function probe(d)
    local r = T:run{ PB, "script", "run", "scripts/lua/probe-lane-experts-tools.lua", cwd = ROOT, timeout_ms = 120000,
        env = { LANE_CLAUDE_CONFIG = d.abs .. "/claude.json", LANE_CLAUDE_MEMORY = d.abs .. "/.claude/CLAUDE.md" } }
    return r.stdout or ""
end
local mut_dir = T:scratch("mutant-guide")
local stripped = at and (g:sub(1, at - 1) .. g:sub((g:find("\n## ", at, true) or #g) + 1)) or g
fs.write(mut_dir.rel .. "/guide.md", stripped)
local bad = lane(mut_dir.abs .. "/guide.md")
local p_good, p_bad = probe(good), probe(bad)
local listed = p_good:find("experts_retrieve", 1, true) and p_good:find("spec_answer", 1, true) and p_good:find("methodology_ask", 1, true)
local function last(s) local l = text.lines(text.trim(s)); return l[#l] or "" end
T:arm("3 PROBE linked lane passes and lists the tools; guidance without the section refused",
    listed ~= nil and p_good:find("\nok:lane-experts-tools:", 1, true) ~= nil
        and p_bad:find("violation:lane-experts-tools:memory:no-local-experts-block", 1, true) ~= nil,
    "good=" .. last(p_good) .. " bad=" .. last(p_bad))

T:finish()
