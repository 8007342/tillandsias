#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2844-7aax, order:2557-qemb, order:2810-m76n, spec:inference-policy-router
--
-- test-forge-embed-model-backend.lua — the forge's TILLANDSIAS_EMBED_MODEL
-- follows the BACKEND (order 2844-7aax): a Lemonade endpoint gets a Lemonade
-- id (the role map's EMBED, else the benchmark default), an ollama endpoint
-- keeps nomic-embed-text, and an ollama name against Lemonade is refused by
-- name as a typed token. Runs the REAL images/default/lib-embed-endpoint.sh
-- and scripts/spec-index-ensure.sh; the Lemonade is a localhost URL nothing
-- answers (no network, no model, no download).
--   1 LEMONADE  a Lemonade-backed lane resolves the role map's Lemonade id
--   2 OLLAMA    an ollama-backed lane keeps nomic-embed-text
--   3 REFUSED   a planted ollama name against the fake Lemonade is refused:
--               refused:embed-model:ollama-name-on-lemonade:nomic-embed-text, rc 1
--   4 ENSURE    spec-index-ensure.sh refuses the same pair by name before it
--               keys a chunk store (the model id keys it, 2810-m76n): no store
--   5 COMMON    lib-common.sh guards the inherited model before its default
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-embed-model-backend.lua
-- Verdict: ok:forge-embed-model-backend:<n> arms | violation:forge-embed-model-backend:<n>-failed

local NAME = "forge-embed-model-backend"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (lib-embed-endpoint.sh reads the role map with node)") end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or nil end

local REL = "target/plan-scratch/emb-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/roles.json", '{"profiles":{"linux":{"roles":{"EMBED":["Fixture-Embed-GGUF"]}}}}\n')
local LIB = ROOT .. "/images/default/lib-embed-endpoint.sh"
local LEM = "http://localhost:13305/api/v1"
local OLL = "http://inference:11434/v1"
local SH = require("common.fixture").posix_shell()
fs.write(REL .. "/drive.sh", table.concat({
    '. "$1" || exit 3',
    'shift',
    'case "$1" in',
    '  model) embed_model_for_backend ;;',
    '  guard) embed_model_guard "$2" "$3" ;;',
    '  ensure) bash "$2" 2>&1 ;;',
    'esac',
}, "\n") .. "\n")
local SCRUB = { "env", "-u", "TILLANDSIAS_EMBED_ENDPOINT", "-u", "TILLANDSIAS_EMBED_MODEL",
    "-u", "TILLANDSIAS_LEMONADE_URL", "-u", "TILLANDSIAS_LEMONADE_TRANSPORT", "-u", "TILLANDSIAS_EMBED_ENDPOINT_VERDICT",
    "-u", "OPENCODE_ROUTER_HOST_PROFILE", "-u", "TILLANDSIAS_INFERENCE_TIER", "-u", "TILLANDSIAS_SCRIPT_RUNNER_BIN",
    "-u", "TILLANDSIAS_SPEC_INDEX_STORE", "TILLANDSIAS_ROLE_MAP_FILE=" .. ABS .. "/roles.json" }
local function sh(env, args)
    local argv = {}
    for _, a in ipairs(SCRUB) do argv[#argv + 1] = a end
    for _, e in ipairs(env) do argv[#argv + 1] = e end
    for _, a in ipairs({ SH, ABS .. "/drive.sh", LIB }) do argv[#argv + 1] = a end
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run({ argv = argv, timeout_ms = 60000 })
    return text.trim(r.stdout or ""), r.code, (r.stdout or "") .. (r.stderr or "")
end

local o1 = sh({ "TILLANDSIAS_EMBED_ENDPOINT=" .. LEM }, { "model" })
arm("1 LEMONADE a Lemonade-backed lane resolves the role map's Lemonade id", o1 == "Fixture-Embed-GGUF", o1)
local o2 = sh({ "TILLANDSIAS_EMBED_ENDPOINT=" .. OLL }, { "model" })
arm("2 OLLAMA an ollama-backed lane keeps nomic-embed-text", o2 == "nomic-embed-text", o2)
local o3, c3 = sh({}, { "guard", LEM, "nomic-embed-text" })
local o3b, c3b = sh({}, { "guard", OLL, "nomic-embed-text" })
arm("3 REFUSED a planted ollama name against the fake Lemonade is refused by name",
    o3 == "refused:embed-model:ollama-name-on-lemonade:nomic-embed-text" and c3 == 1
        and o3b == "ok:embed-model:ollama:nomic-embed-text" and c3b == 0, o3 .. " rc=" .. tostring(c3) .. " / " .. o3b)

local IDX = ABS .. "/idx"
local o4, _, raw4 = sh({ "TILLANDSIAS_EMBED_ENDPOINT=" .. LEM, "TILLANDSIAS_EMBED_MODEL=nomic-embed-text",
    "TILLANDSIAS_SPEC_INDEX_DIR=" .. IDX, "TILLANDSIAS_SPEC_INDEX_STORE=" .. ABS .. "/store" },
    { "ensure", ROOT .. "/scripts/spec-index-ensure.sh" })
local st = proc.run({ argv = { "test", "-e", ABS .. "/store" } })
arm("4 ENSURE spec-index-ensure refuses the pair by name and keys no chunk store",
    o4:find("blocked:spec-index:refused:embed-model:ollama-name-on-lemonade:nomic-embed-text", 1, true) ~= nil
        and st.code ~= 0, raw4)

local lc = rd("images/default/lib-common.sh") or ""
local g = lc:find("embed_model_guard", 1, true)
local d = lc:find('export TILLANDSIAS_EMBED_MODEL="nomic-embed-text"', 1, true)
arm("5 COMMON lib-common guards the inherited model before its ollama default",
    g ~= nil and d ~= nil and g < d, tostring(g) .. " < " .. tostring(d))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
