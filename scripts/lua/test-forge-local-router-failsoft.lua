-- @env PATH
-- @trace order:2480-pilr, order:2454-lhar, order:2455-lomp, order:2473-ocla, spec:default-image
--
-- test-forge-local-router-failsoft.lua — the local-model lanes default to the
-- `local-router` entry and fail soft when Lemonade is unreachable (default-image
-- requirement "Local-model lanes default to the local router and fail soft when
-- Lemonade is unreachable", req-id 487605c4). Runs the REAL functions in
-- images/default/lib-local-models.sh and lua/local-models-pi.lua, with no network:
-- an unreachable Lemonade is a closed loopback port, and answers are stub files.
--
--   1 RELAY-OFF     nothing listens where the relay would: local_models_prepare
--                   exits 0 and prints ONE note: line naming TILLANDSIAS_LEMONADE_RELAY
--   2 NOT-RUNNING   the relay answers 502 refused:lemonade-relay:upstream-unreachable:
--                   the cause is "Lemonade is not running on the host"
--   3 PI-ROUTER     Pi's settings default to provider local-router, whose one model
--                   is the best local model (tool-calling, then GPU > NPU > CPU)
--   4 OC-ROUTER     OpenCode's lemonade provider has a model keyed local-router whose
--                   id is the best model; local-build and local-plan use it
--   5 OMP-ROUTER    omp's models.yml carries a local-router provider on the best model,
--                   and config.yml sets modelRoles default and plan to local-router/<id>
--   6 FALLBACK      Lemonade unreachable but the forge's ollama answers: Pi still
--                   defaults to local-router, on the fallback base URL, skipping embeddings
--   7 WIRED         the Pi and Omp entrypoints call local_models_prepare, have no
--                   `exit 1` on an unreachable Lemonade, and keep one command per step
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-local-router-failsoft.lua
-- Verdict: ok:forge-local-router-failsoft:8 arms | violation:forge-local-router-failsoft:<n>-failed

local NAME = "forge-local-router-failsoft"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local PLAN = require("common.fixture").plan_binary()
if PLAN == nil or PLAN == "" then verdict.could_not_run(NAME, "no plan binary to run lua/local-models-pi.lua with") end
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
    '    (prepare) local_models_prepare "$@"; rc=$?; echo "state=${LOCAL_MODELS_STATE:-}"; exit $rc ;;',
    '    (classify) lemonade_classify "$@" ;;',
    '    (pi) lemonade_pi_config "$@" ;;',
    '    (omp) lemonade_omp_config "$@" ;;',
    '    (opencode) lemonade_opencode_config "$@" ;;',
    'esac',
}, "\n") .. "\n")

local BASE = "http://lemonade.test:13305/api/v1"
-- Port 1 on loopback: nothing listens, so connect is refused at once.
local CLOSED = "http://127.0.0.1:1/api/v1"
local CLOSED_FB = "http://127.0.0.1:1/v1"
local function run(mode, args, env)
    local argv = { "env", "TILLANDSIAS_PLAN_BIN=" .. PLAN, "TILLANDSIAS_LEMONADE_URL=" .. BASE,
        "TILLANDSIAS_LOCAL_FALLBACK_URL=" .. CLOSED_FB }
    for _, e in ipairs(env or {}) do argv[#argv + 1] = e end
    argv[#argv + 1] = "bash"; argv[#argv + 1] = ABS .. "/drive.sh"; argv[#argv + 1] = LIB; argv[#argv + 1] = mode
    for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
    return proc.run({ argv = argv, timeout_ms = 60000 })
end

-- 1 relay off: nothing on the relay port, no fallback either.
local r1 = run("prepare", { "pi", ABS .. "/pi-off" }, { "TILLANDSIAS_LEMONADE_URL=" .. CLOSED })
local n1 = notes(r1.stdout)
arm("1 RELAY-OFF exit 0, one note: naming TILLANDSIAS_LEMONADE_RELAY, state none",
    r1.code == 0 and #n1 == 1 and n1[1]:find("relay-off", 1, true) ~= nil
        and n1[1]:find("TILLANDSIAS_LEMONADE_RELAY", 1, true) ~= nil
        and (r1.stdout or ""):find("state=none", 1, true) ~= nil,
    "code=" .. tostring(r1.code) .. " out=" .. (r1.stdout or "") .. " err=" .. (r1.stderr or ""))

-- 2 relay on, Lemonade down: curl -f exit 22, HTTP 502, the relay's refusal body.
local r2 = run("classify", { "22", "502", ABS .. "/relay-502.txt" })
local r2b = run("classify", { "7", "000", "" })
arm("2 NOT-RUNNING a relay 502 upstream-unreachable is lemonade-not-running; connect refused is relay-off",
    r2.code == 0 and (r2.stdout or ""):find("lemonade-not-running", 1, true) ~= nil
        and (r2.stdout or ""):find("not running on the host", 1, true) ~= nil
        and (r2b.stdout or ""):find("relay-off", 1, true) ~= nil,
    "502:" .. (r2.stdout or "") .. (r2.stderr or "") .. " 7:" .. (r2b.stdout or ""))

-- 3 Pi defaults to local-router.
local r3 = run("pi", { ABS .. "/lemonade.json", ABS .. "/pi" })
local pim, pis = pj(REL .. "/pi/models.json"), pj(REL .. "/pi/settings.json")
local lr = (pim.providers or {})["local-router"] or {}
local lrm = lr.models or {}
arm("3 PI-ROUTER settings default to local-router; its one model is the best local model",
    r3.code == 0 and pis.defaultProvider == "local-router" and pis.defaultModel == BEST
        and #lrm == 1 and (lrm[1] or {}).id == BEST and lr.baseUrl == BASE
        and ((pim.providers or {}).lemonade or {}).baseUrl == BASE,
    "code=" .. tostring(r3.code) .. " " .. json.encode(pis) .. " err=" .. (r3.stderr or ""))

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

-- 5 omp: a static local-router provider beside the discovering lemonade one.
local r5 = run("omp", { ABS .. "/omp", ABS .. "/lemonade.json" })
local oky, my = pcall(yaml.parse, rd(REL .. "/omp/models.yml") or "")
if not oky or type(my) ~= "table" then my = {} end
local okc, cy = pcall(yaml.parse, rd(REL .. "/omp/config.yml") or "")
if not okc or type(cy) ~= "table" then cy = {} end
local roles = cy.modelRoles or {}
local olr = (my.providers or {})["local-router"] or {}
local olm = olr.models or {}
arm("5 OMP-ROUTER models.yml has a local-router provider on the best model, beside lemonade; modelRoles default/plan",
    r5.code == 0 and olr.baseUrl == BASE and #olm == 1 and (olm[1] or {}).id == BEST
        and roles.default == "local-router/" .. BEST and roles.plan == "local-router/" .. BEST
        and ((my.providers or {}).lemonade or {}).baseUrl == BASE,
    "code=" .. tostring(r5.code) .. " " .. (rd(REL .. "/omp/models.yml") or "<none>") .. " roles=" .. json.encode(roles) .. " err=" .. (r5.stderr or ""))

-- 6 fallback: Lemonade unreachable, the forge's ollama answers.
local FB = "http://inference.test:11434/v1"
local r6 = run("prepare", { "pi", ABS .. "/pi-fb" }, { "TILLANDSIAS_LEMONADE_URL=" .. CLOSED,
    "TILLANDSIAS_LOCAL_FALLBACK_URL=" .. FB, "LOCAL_MODELS_FALLBACK_ANSWER=" .. ABS .. "/ollama.json" })
local fm, fs6 = pj(REL .. "/pi-fb/models.json"), pj(REL .. "/pi-fb/settings.json")
local flr = (fm.providers or {})["local-router"] or {}
local n6 = notes(r6.stdout)
arm("6 FALLBACK unreachable Lemonade: local-router on the fallback URL, a chat model not an embedding",
    r6.code == 0 and fs6.defaultProvider == "local-router" and fs6.defaultModel == "qwen2.5:0.5b"
        and flr.baseUrl == FB and #n6 == 1 and n6[1]:find("relay-off", 1, true) ~= nil
        and (r6.stdout or ""):find("state=fallback", 1, true) ~= nil,
    "code=" .. tostring(r6.code) .. " out=" .. (r6.stdout or "") .. " err=" .. (r6.stderr or ""))

-- 7 wired: entrypoints fail soft; one command between each mark and done.
local function one_command_per_step(src)
    local bad, inside, count = {}, false, 0
    for l in (src .. "\n"):gmatch("([^\n]*)\n") do
        local t = text.trim(l)
        if t == "forge_step_mark" then inside, count = true, 0
        elseif t:match("^forge_step_done ") then
            if inside and count ~= 1 then bad[#bad + 1] = t .. "(" .. count .. ")" end
            inside = false
        elseif inside and t ~= "" and not t:match("^#") then count = count + 1 end
    end
    return #bad == 0, table.concat(bad, ",")
end
local epi = rd("images/default/entrypoint-forge-pi.sh") or ""
local eomp = rd("images/default/entrypoint-forge-omp.sh") or ""
local okp, badp = one_command_per_step(epi)
local oko, bado = one_command_per_step(eomp)
local function no_exit_on_unreachable(src)
    return src:find("Lemonade Server did not answer", 1, true) == nil
end
arm("7 WIRED entrypoints call local_models_prepare, no exit on unreachable Lemonade, one command per step",
    epi:find("\nlocal_models_prepare pi ", 1, true) ~= nil and eomp:find("\nlocal_models_prepare omp ", 1, true) ~= nil
        and no_exit_on_unreachable(epi) and okp and oko,
    "pi-steps=" .. badp .. " omp-steps=" .. bado)

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
