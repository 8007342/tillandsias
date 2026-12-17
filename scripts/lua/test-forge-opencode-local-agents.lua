#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2473-ocla, order:2456-lrly, spec:default-image
--
-- test-forge-opencode-local-agents.lua — the OpenCode lane offers local-model
-- agents (local-build, local-plan) on Tab ONLY when the host's Lemonade Server
-- lists a usable model. Runs the REAL lemonade_opencode_config in
-- images/default/lib-local-models.sh against a stub /models answer (a file; no
-- network) and against an unreachable URL:
--   1 AGENTS       provider lemonade (openai-compatible, baseURL from the env,
--                  only downloaded chat/tool-calling models) and two primary
--                  agents: local-build (full tools) and local-plan (write, edit,
--                  bash off), both on lemonade/local-router (2480-pilr), whose id is the choice
--   2 RULE         the chosen model is the tool-calling one with the largest
--                  context_length (ties: smallest id), never a bigger chat-only
--   3 UNAVAILABLE  Lemonade unreachable: config byte-identical, exit 0, one
--                  note:opencode-local:lemonade-unavailable line
--   4 EMPTY        no selectable model: config byte-identical, exit 0, a note
--   5 WIRED        the OpenCode entrypoint sources the lib, exports NO_PROXY
--                  for Lemonade and calls the generator after the overlay
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-opencode-local-agents.lua
-- Verdict: ok:forge-opencode-local-agents:5 arms | violation:forge-opencode-local-agents:<n>-failed

local NAME = "forge-opencode-local-agents"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local PLAN = require("common.fixture").plan_binary()
if PLAN == nil or PLAN == "" then verdict.could_not_run(NAME, "no plan binary to run lua/local-models.lua with") end
local LIB = ROOT .. "/images/default/lib-local-models.sh"
local OVERLAY = "images/default/config-overlay/opencode/config.json"

local REL = "target/plan-scratch/opencode-local-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or nil end

local overlay = rd(OVERLAY)
if not overlay then verdict.could_not_run(NAME, OVERLAY .. " unreadable") end
fs.mkdir(REL)
for _, n in ipairs({ "a", "b", "c", "d" }) do fs.write(REL .. "/cfg-" .. n .. ".json", overlay) end
fs.write(REL .. "/models.json", json.encode({ data = {
    { id = "Small-Tool", downloaded = true, labels = { "chat", "tool-calling" }, context_length = 32768 },
    { id = "Big-Tool", downloaded = true, labels = { "tool-calling" }, context_length = 131072 },
    { id = "Alt-Tool", downloaded = true, labels = { "chat", "tool-calling" }, context_length = 131072 },
    { id = "Huge-Chat", downloaded = true, labels = { "chat" }, context_length = 262144 },
    { id = "Not-Downloaded", downloaded = false, labels = { "tool-calling" }, context_length = 999999 },
    { id = "nomic-embed", downloaded = true, labels = { "embeddings" } },
    { id = "Chat-But-Audio", downloaded = true, labels = { "chat", "audio" } },
} }))
fs.write(REL .. "/empty.json", json.encode({ data = {
    { id = "nomic-embed", downloaded = true, labels = { "embeddings" } },
} }))
fs.write(REL .. "/drive.sh", table.concat({
    "#!/usr/bin/env bash",
    'lib="$1"; shift',
    '. "$lib"',
    'lemonade_opencode_config "$@"',
}, "\n") .. "\n")

local BASE = "http://lemonade.test:13305/api/v1"
local function run(args, url)
    local argv = { "env", "TILLANDSIAS_LEMONADE_URL=" .. (url or BASE), "TILLANDSIAS_PLAN_BIN=" .. PLAN, "bash", ABS .. "/drive.sh", LIB }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return proc.run({ argv = argv, timeout_ms = 60000 })
end
local function parsed(n)
    local ok, t = pcall(json.parse, rd(REL .. "/cfg-" .. n .. ".json") or "")
    return (ok and type(t) == "table") and t or {}
end

-- 1/2 with a usable answer
local r1 = run({ ABS .. "/cfg-a.json", ABS .. "/models.json" })
local c = parsed("a")
local prov = (c.provider or {}).lemonade or {}
local ids = {}
for k, _ in pairs(prov.models or {}) do ids[#ids + 1] = k end
table.sort(ids)
local ag = c.agent or {}
local lb, lp = ag["local-build"] or {}, ag["local-plan"] or {}
local lpt = lp.tools or {}
arm("1 AGENTS lemonade provider + local-build/local-plan primaries; defaults and existing agents kept",
    r1.code == 0 and prov.npm == "@ai-sdk/openai-compatible" and (prov.options or {}).baseURL == BASE
        and table.concat(ids, ",") == "Alt-Tool,Big-Tool,Huge-Chat,Small-Tool,local-router"
        and lb.mode == "primary" and lp.mode == "primary" and lb.tools == nil
        and lpt.write == false and lpt.edit == false and lpt.bash == false
        and c.default_agent == "build" and c.model == "opencode/big-pickle"
        and ag["local-experts"] ~= nil and (c.provider or {}).ollama ~= nil and c.mcp ~= nil,
    "code=" .. tostring(r1.code) .. " ids=" .. table.concat(ids, ",") .. " out=" .. (r1.stdout or "") .. " err=" .. (r1.stderr or ""))
-- 2480-pilr: the agents name lemonade/local-router; its `id` is the choice.
local lrm = (prov.models or {})["local-router"] or {}
arm("2 RULE local-router resolves to tool-calling first, then largest context_length, then smallest id",
    lb.model == "lemonade/local-router" and lp.model == "lemonade/local-router" and lrm.id == "Alt-Tool",
    tostring(lb.model) .. "/" .. tostring(lp.model) .. " id=" .. tostring(lrm.id))

-- 3 unreachable
local r3 = run({ ABS .. "/cfg-b.json" }, "http://127.0.0.1:1/api/v1")
local both3 = (r3.stdout or "") .. (r3.stderr or "")
arm("3 UNAVAILABLE config unchanged, exit 0, one note line",
    r3.code == 0 and rd(REL .. "/cfg-b.json") == overlay
        and both3:find("note:opencode-local:lemonade-unavailable", 1, true) ~= nil,
    "code=" .. tostring(r3.code) .. " " .. both3)

-- 4 nothing selectable
local r4 = run({ ABS .. "/cfg-c.json", ABS .. "/empty.json" })
local both4 = (r4.stdout or "") .. (r4.stderr or "")
arm("4 EMPTY config unchanged, exit 0, a note line",
    r4.code == 0 and rd(REL .. "/cfg-c.json") == overlay
        and both4:find("note:opencode-local:no-local-chat-model", 1, true) ~= nil,
    "code=" .. tostring(r4.code) .. " " .. both4)

-- 5 wired
local ep = rd("images/default/entrypoint-forge-opencode.sh") or ""
local s_lib = ep:find("source /usr/local/lib/tillandsias/lib-local-models.sh", 1, true)
local s_ovl = ep:find("\napply_opencode_config_overlay", 1, true)
local s_gen = ep:find("\nlemonade_opencode_config ", 1, true)
local s_np = ep:find("lemonade_export_no_proxy", 1, true)
arm("5 WIRED entrypoint sources the lib, exports NO_PROXY, generates after the overlay",
    s_lib and s_ovl and s_gen and s_np and s_gen > s_ovl,
    tostring(s_lib) .. "/" .. tostring(s_ovl) .. "/" .. tostring(s_gen) .. "/" .. tostring(s_np))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
