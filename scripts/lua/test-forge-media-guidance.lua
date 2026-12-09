-- @trace order:2711-iykj spec:inference-policy-router
-- @env PATH TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-forge-media-guidance.lua — the forge-start step that makes the media
-- tools known to every agent. It simulates the entrypoint step (no container):
-- the shipped config-overlay/mcp files are laid out under a scratch HOME as
-- the image lays them out (/home/forge/.config-overlay/mcp/), and the REAL
-- agent-profile.sh is sourced from there the way load_agent_profile sources
-- it, with the capability record in TILLANDSIAS_CAPABILITY_JSON as the tray
-- passes it at launch.
--
-- Arms:
--   1 PRESENT  a record with media models: the AGENTS.md / CLAUDE.md that the
--              harnesses read (linked by agent-profile.sh) holds the shipped
--              guidance AND a `media:` line per media kind; media-capabilities.txt
--              (what tellme prints) holds the same lines
--   2 BUDGET   that guidance fits the 8192-token first-turn budget (the
--              router's windows default, opencode-router.mjs CONTEXT_BUDGET,
--              chars/4)
--   3 RERUN    a second forge start writes the section once, not twice
--   4 ABSENT   a record with no media model: the guidance holds no `media:`
--              line, and media-capabilities.txt is empty
--   5 STALE    the media record past max_age: no `media:` line
--   6 NONE     no record at all: the shipped guidance, no `media:` line
--
-- The step needs a tillandsias-plan to run the Lua; the fixture hands it the
-- runner that is running this file (TILLANDSIAS_SCRIPT_RUNNER_BIN from
-- build.sh's _run_lua_decider, else the repo probe), never one on PATH.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-media-guidance.lua
-- Verdict: ok:forge-media-guidance-fixture:<n> | violation:forge-media-guidance-fixture:<n>

local fixture = require "common.fixture"
local T = fixture.new("forge-media-guidance-fixture")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
if not SH then verdict.emit("could-not-run:forge-media-guidance-fixture:no-shell", 3, "  why: no POSIX shell to source agent-profile.sh with\n  remedy: install bash") end
local PB = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or ""
if PB == "" then PB = fixture.plan_binary() end
if PB == "" then
    verdict.emit("could-not-run:forge-media-guidance-fixture:no-plan-binary", 3,
        "  why: no tillandsias-plan to run the forge step with\n  remedy: cargo build --release -p tillandsias-plan")
end

local MCP_FILES = { "agent-profile.sh", "forge-media-guidance.lua", "forge-media-lines.lua", "forge-agent-guidance.md" }
local SHIPPED = fs.read("images/default/config-overlay/mcp/forge-agent-guidance.md") or ""
local MEDIA_CAP = json.parse(fs.read("scripts/lua/testdata/render-surfaces/linux-media.json"))
local CPU_CAP = json.parse(fs.read("scripts/lua/testdata/render-surfaces/linux-cpu.json"))
local NOW = time.iso_utc()
MEDIA_CAP.observed_at, CPU_CAP.observed_at = NOW, NOW
local STALE_CAP = json.parse(json.encode(MEDIA_CAP))
STALE_CAP.observed_at = "2020-01-01T00:00:00Z"

local function rd(p) local ok, s = pcall(fs.read, p); return ok and s or "" end

-- One forge start: source agent-profile.sh in a fresh shell with HOME = dir.
local function start(dir, cap)
    fs.mkdir(dir.rel .. "/.config-overlay")
    fs.mkdir(dir.rel .. "/.config-overlay/mcp")
    for _, f in ipairs(MCP_FILES) do
        fs.write(dir.rel .. "/.config-overlay/mcp/" .. f, fs.read("images/default/config-overlay/mcp/" .. f))
    end
    fs.write(dir.rel .. "/go.sh", table.concat({
        "#!/usr/bin/env bash",
        'export HOME="$1" TILLANDSIAS_FORGE_PLAN_BIN="$2"',
        'export TILLANDSIAS_SHARED_SKILLS_ROOT="$1/no-skills"',
        'if [ -n "$3" ]; then export TILLANDSIAS_CAPABILITY_JSON="$3"; fi',
        'export TILLANDSIAS_CAPABILITY_FILE="$1/no-cap.json"',
        'source "$1/.config-overlay/mcp/agent-profile.sh"',
    }, "\n") .. "\n")
    return proc.run{ argv = { SH, dir.abs .. "/go.sh", dir.abs, PB, cap and json.encode(cap) or "" },
        timeout_ms = 60000, env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" } }
end
local function guidance(dir) return rd(dir.rel .. "/.config/opencode/AGENTS.md") end
local function media_lines(s) local n = 0 for _ in s:gmatch("\nmedia: ") do n = n + 1 end return n end

-- 1 PRESENT
local d1 = T:scratch("present")
local r1 = start(d1, MEDIA_CAP)
local g1 = guidance(d1)
T:arm("1 PRESENT the forge start ran", r1.code == 0, (r1.stdout or "") .. (r1.stderr or ""))
T:arm("1 PRESENT AGENTS.md keeps the shipped guidance", SHIPPED ~= "" and g1:find(SHIPPED:gsub("\n*$", ""), 1, true) ~= nil, #g1)
T:arm("1 PRESENT AGENTS.md lists the image tool",
    g1:find("\nmedia: you can make images with Flux-2-Klein-4B, Flux-2-Klein-9B-GGUF, SD-Turbo, +1 more", 1, true) ~= nil, g1)
T:arm("1 PRESENT AGENTS.md lists tts, transcribe, music, Studio and Blender", media_lines(g1) == 6, media_lines(g1))
T:arm("1 PRESENT CLAUDE.md is the same guidance", rd(d1.rel .. "/.claude/CLAUDE.md") == g1)
local txt = rd(d1.rel .. "/.cache/tillandsias/forge-guidance/media-capabilities.txt")
T:arm("1 PRESENT media-capabilities.txt holds the same lines", txt ~= "" and g1:find(txt, 1, true) ~= nil, txt)

-- 2 BUDGET
T:arm("2 BUDGET the guidance fits 8192 tokens", math.ceil(#g1 / 4) <= 8192, math.ceil(#g1 / 4))

-- 3 RERUN
start(d1, MEDIA_CAP)
local g3 = guidance(d1)
T:arm("3 RERUN the media section is written once", media_lines(g3) == 6 and select(2, g3:gsub("## Media tools in this forge", "")) == 1, media_lines(g3))

-- 4 ABSENT
local d4 = T:scratch("absent")
local r4 = start(d4, CPU_CAP)
local g4 = guidance(d4)
T:arm("4 ABSENT the forge start ran and linked the guidance", r4.code == 0 and g4 ~= "", (r4.stderr or "") .. #g4)
T:arm("4 ABSENT no media line", not g4:find("media: ", 1, true), g4)
T:arm("4 ABSENT media-capabilities.txt is empty", rd(d4.rel .. "/.cache/tillandsias/forge-guidance/media-capabilities.txt") == "")

-- 5 STALE
local d5 = T:scratch("stale")
start(d5, STALE_CAP)
local g5 = guidance(d5)
T:arm("5 STALE guidance linked, no media line", g5 ~= "" and not g5:find("media: ", 1, true), g5)

-- 6 NONE
local d6 = T:scratch("none")
start(d6, nil)
local g6 = guidance(d6)
T:arm("6 NONE the shipped guidance, no media line", g6 ~= "" and not g6:find("media: ", 1, true), g6)

T:finish()
