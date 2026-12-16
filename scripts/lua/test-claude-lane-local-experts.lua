-- @trace order:2886-j7yf, spec:forge-environment-discoverability
--
-- test-claude-lane-local-experts.lua — the Claude forge lane reaches the Local
-- Experts the way the opencode lane does: the forge-plan MCP server is in its
-- config, ~/.claude/CLAUDE.md tells it (and its sub-agents) to ask them first,
-- and probe-lane-experts-tools.lua lists the tools from inside the lane.
--
--   1 WIRED    mcp.json registers forge-plan; the image ships local-experts.md
--              and the Claude entrypoint seeds it
--   2 SEED     md-block on a fresh CLAUDE.md writes the block; a second run is
--              `keep`; a stale block is replaced in place and the operator's
--              own lines on both sides survive
--   3 BAD      an overlay with no begin/end markers answers bad-overlay
--   4 PROBE    a scratch lane seeded by 2 passes the probe, naming the three
--              tools; the same lane without the block is refused (mutant)
--
-- Verdict: ok:claude-lane-local-experts:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("claude-lane-local-experts")
local ROOT = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then T:skip("no-plan-binary") end

local BLOCK = "images/default/config-overlay/claude/local-experts.md"
local MOD = "images/default/lua/agent-config-seed.lua"

-- 1
local okm, mcp = pcall(function() return json.parse(fs.read("images/default/config-overlay/claude/mcp.json")) end)
local has_server = okm and type(mcp.mcpServers) == "table" and type(mcp.mcpServers["forge-plan"]) == "table"
local cf = fs.read("images/default/Containerfile")
local ep = fs.read("images/default/entrypoint-forge-claude.sh")
local lib = fs.read("images/default/lib-common.sh")
local ships = fs.exists(BLOCK) and cf:find("COPY config-overlay/claude/local-experts.md ", 1, true) ~= nil
local seeds = ep:find("\nseed_claude_local_experts_block", 1, true) ~= nil
    and lib:find("\nseed_claude_local_experts_block() {", 1, true) ~= nil
T:arm("1 WIRED forge-plan in mcp.json, block shipped and seeded", has_server and ships and seeds,
    "server=" .. tostring(has_server) .. " ships=" .. tostring(ships) .. " seeds=" .. tostring(seeds))

local function seed(file, overlay)
    local r = T:run{ PB, "script", "run", "--helper", MOD, "md-block", cwd = ROOT,
        env = { AGENT_SEED_FILE = file or "", AGENT_SEED_OVERLAY = overlay } }
    return (r.stdout or ""), r.code
end

-- 2
local d = T:scratch("seed")
local block_text = fs.exists(BLOCK) and fs.read(BLOCK) or ""
local fresh = fs.exists(BLOCK) and seed("", ROOT .. "/" .. BLOCK) or ""
local mem = d.rel .. "/CLAUDE.md"
fs.write(mem, fresh)
local again = seed(d.abs .. "/CLAUDE.md", ROOT .. "/" .. BLOCK)
local stale = "# mine above\n\n" .. block_text:gsub("ask them first", "OLD TEXT", 1) .. "\n# mine below\n"
fs.write(mem, stale)
local replaced = seed(d.abs .. "/CLAUDE.md", ROOT .. "/" .. BLOCK)
local blk = text.trim(block_text)
T:arm("2 SEED fresh writes, rerun keeps, stale replaced in place",
    blk ~= "" and text.trim(fresh) == blk and text.trim(again) == "keep"
        and replaced:find("# mine above", 1, true) == 1 and replaced:find("# mine below", 1, true) ~= nil
        and replaced:find(blk, 1, true) ~= nil and not replaced:find("OLD TEXT", 1, true),
    "fresh=" .. #fresh .. " again=" .. text.trim(again) .. " replaced=" .. #replaced)

-- 3
local bad = d.rel .. "/bad.md"
fs.write(bad, "## no markers\n")
local b = seed("", d.abs .. "/bad.md")
T:arm("3 BAD overlay without markers is refused", text.trim(b) == "bad-overlay", "got=" .. text.trim(b))

-- 4
local lane = T:scratch("lane")
fs.write(lane.rel .. "/claude.json", json.encode({ mcpServers = { ["forge-plan"] = {
    type = "stdio", command = ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh", args = {} } } }))
fs.write(lane.rel .. "/CLAUDE.md", fresh)
fs.write(lane.rel .. "/EMPTY.md", "# nothing here\n")
local function probe(memfile)
    local r = T:run{ PB, "script", "run", "scripts/lua/probe-lane-experts-tools.lua", cwd = ROOT, timeout_ms = 120000,
        env = { LANE_CLAUDE_CONFIG = lane.abs .. "/claude.json", LANE_CLAUDE_MEMORY = lane.abs .. "/" .. memfile } }
    return r.stdout or ""
end
local good, mutant = probe("CLAUDE.md"), probe("EMPTY.md")
local listed = good:find("experts_retrieve", 1, true) and good:find("spec_answer", 1, true) and good:find("methodology_ask", 1, true)
T:arm("4 PROBE seeded lane passes and lists the tools; unseeded lane refused",
    listed and good:find("\nok:lane-experts-tools:", 1, true) ~= nil
        and mutant:find("violation:lane-experts-tools:memory:no-local-experts-block", 1, true) ~= nil,
    "good=" .. (text.lines(text.trim(good))[#text.lines(text.trim(good))] or "") .. " mutant=" .. (text.lines(text.trim(mutant))[#text.lines(text.trim(mutant))] or ""))

T:finish()
