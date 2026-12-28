#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2480-pilr, order:2473-ocla, order:2572-lmpa, spec:default-image
--
-- test-forge-local-router-failsoft.lua — the forge's local OpenCode agents use
-- the `local-router` entry and fail soft when Lemonade is unreachable
-- (default-image requirement, req-id 487605c4). Runs the REAL functions in
-- images/default/lib-local-models.sh and lua/local-models.lua, with no network:
-- an unreachable Lemonade is a closed loopback port, and answers are stub files.
-- (2572-lmpa removed the Pi and Oh My Pi lanes and their arms.)
--
--   1 RELAY-OFF     nothing listens where the relay would: lemonade_probe prints
--                   ONE note: line naming TILLANDSIAS_LEMONADE_RELAY and returns 1
--   2 NOT-RUNNING   the relay answers 502 refused:lemonade-relay:upstream-unreachable:
--                   the cause is "Lemonade is not running on the host"
--   4 OC-ROUTER     OpenCode's lemonade provider has a model keyed local-router whose
--                   id is the best model; local-build and local-plan use it
--   4b OC-UNTOUCHED unreachable Lemonade leaves config.json byte-identical
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-local-router-failsoft.lua
-- Verdict: ok:forge-local-router-failsoft:4 arms | violation:forge-local-router-failsoft:<n>-failed

local NAME = "forge-local-router-failsoft"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local PLAN = require("common.fixture").plan_binary()
if PLAN == nil or PLAN == "" then verdict.could_not_run(NAME, "no plan binary to run lua/local-models.lua with") end
local SH = require("common.fixture").posix_shell()
local LIB = ROOT .. "/images/default/lib-local-models.sh"

local REL = "target/plan-scratch/local-router-failsoft-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or nil end
local function pj(rel)
    local ok, v = pcall(json.parse, rd(rel) or "")
    return (ok and type(v) == "table") and v or {}
end
local function notes(s)
    local n = {}
    for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do
        if l:match("^note:local%-models:") then n[#n + 1] = l end
    end
    return n
end

fs.mkdir(REL)
-- Lemonade's `GET /api/v1/models`. The catalog's first `coder` row present
-- (images/models/lemonade-catalog.tsv, GPU > NPU > CPU) must win, although an
-- uncatalogued tool-calling GPU model has a larger context and the NPU one too.
fs.write(REL .. "/lemonade.json", json.encode({ data = {
    { id = "Uncatalogued-Coder-GGUF", downloaded = true, labels = { "chat", "tool-calling" }, context_length = 262144, recipe = "llamacpp" },
    { id = "Qwen3-Coder-30B-A3B-Instruct-GGUF", downloaded = true, labels = { "chat", "tool-calling" }, context_length = 32768, recipe = "llamacpp" },
    { id = "qwen3.5-9b-FLM", downloaded = true, labels = { "chat", "tool-calling" }, context_length = 65536, recipe = "flm" },
    { id = "Qwen3-14B-GGUF", downloaded = true, labels = { "chat" }, context_length = 131072, recipe = "llamacpp" },
    { id = "nomic-embed-text-v1-GGUF", downloaded = true, labels = { "embeddings" } },
} }))
local BEST = "Qwen3-Coder-30B-A3B-Instruct-GGUF"
-- ollama's OpenAI-compatible `GET /v1/models` (no labels, no downloaded flag).
fs.write(REL .. "/ollama.json", json.encode({ object = "list", data = {
    { id = "nomic-embed-text:latest", object = "model", owned_by = "library" },
    { id = "qwen2.5:0.5b", object = "model", owned_by = "library" },
} }))
fs.write(REL .. "/oc.json", json.encode({ ["$schema"] = "https://opencode.ai/config.json" }))
fs.write(REL .. "/relay-502.txt", "refused:lemonade-relay:upstream-unreachable\n")

fs.write(REL .. "/drive.sh", table.concat({
    "#!/usr/bin/env bash",
    'lib="$1"; mode="$2"; shift 2',
    '. "$lib"',
    'case "$mode" in',
    '    (probe) lemonade_probe "$@"; echo "rc=$?"; exit 0 ;;',
    '    (classify) lemonade_classify "$@" ;;',
    '    (opencode) lemonade_opencode_config "$@" ;;',
    'esac',
}, "\n") .. "\n")

local BASE = "http://lemonade.test:13305/api/v1"
-- Port 1 on loopback: nothing listens, so connect is refused at once.
local CLOSED = "http://127.0.0.1:1/api/v1"
local function run(mode, args, env)
    local argv = { "env", "TILLANDSIAS_PLAN_BIN=" .. PLAN, "TILLANDSIAS_LEMONADE_URL=" .. BASE }
    for _, e in ipairs(env or {}) do argv[#argv + 1] = e end
    argv[#argv + 1] = SH; argv[#argv + 1] = ABS .. "/drive.sh"; argv[#argv + 1] = LIB; argv[#argv + 1] = mode
    for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
    return proc.run({ argv = argv, timeout_ms = 60000 })
end

-- 1 relay off: nothing on the relay port.
local r1 = run("probe", { ABS .. "/probe-off.json" }, { "TILLANDSIAS_LEMONADE_URL=" .. CLOSED })
local n1 = notes(r1.stdout)
arm("1 RELAY-OFF one note: naming TILLANDSIAS_LEMONADE_RELAY, probe returns 1, caller goes on",
    r1.code == 0 and #n1 == 1 and n1[1]:find("relay-off", 1, true) ~= nil
        and n1[1]:find("TILLANDSIAS_LEMONADE_RELAY", 1, true) ~= nil
        and (r1.stdout or ""):find("rc=1", 1, true) ~= nil,
    "code=" .. tostring(r1.code) .. " out=" .. (r1.stdout or "") .. " err=" .. (r1.stderr or ""))

-- 2 relay on, Lemonade down: curl -f exit 22, HTTP 502, the relay's refusal body.
local r2 = run("classify", { "22", "502", ABS .. "/relay-502.txt" })
local r2b = run("classify", { "7", "000", "" })
arm("2 NOT-RUNNING a relay 502 upstream-unreachable is lemonade-not-running; connect refused is relay-off",
    r2.code == 0 and (r2.stdout or ""):find("lemonade-not-running", 1, true) ~= nil
        and (r2.stdout or ""):find("not running on the host", 1, true) ~= nil
        and (r2b.stdout or ""):find("relay-off", 1, true) ~= nil,
    "502:" .. (r2.stdout or "") .. (r2.stderr or "") .. " 7:" .. (r2b.stdout or ""))

-- 4 OpenCode Tab agents on lemonade/local-router.
local r4 = run("opencode", { ABS .. "/oc.json", ABS .. "/lemonade.json" })
local oc = pj(REL .. "/oc.json")
local ocm = ((((oc.provider or {}).lemonade or {}).models or {})["local-router"]) or {}
local ag = oc.agent or {}
arm("4 OC-ROUTER lemonade model local-router resolves to the best id; local-build and local-plan use it",
    r4.code == 0 and ocm.id == BEST
        and (ag["local-build"] or {}).model == "lemonade/local-router"
        and (ag["local-plan"] or {}).model == "lemonade/local-router",
    "code=" .. tostring(r4.code) .. " " .. json.encode(oc))

local before = rd(REL .. "/oc.json") or ""
local r4b = run("opencode", { ABS .. "/oc.json" }, { "TILLANDSIAS_LEMONADE_URL=" .. CLOSED })
-- (the 2473 contract: unreachable Lemonade leaves config.json byte-identical)
arm("4b OC-UNTOUCHED unreachable Lemonade leaves OpenCode's config.json byte-identical",
    r4b.code == 0 and (rd(REL .. "/oc.json") or "") == before, "code=" .. tostring(r4b.code))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
