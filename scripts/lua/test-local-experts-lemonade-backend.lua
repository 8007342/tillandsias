-- @env PATH
-- @trace order:2552-lexl, order:2557-qemb, spec:inference-policy-router
--
-- test-local-experts-lemonade-backend.lua — FORGE-ROUTER-2 (req 4b8d0f6e):
-- Local Experts keeps its tab; on Windows and macOS hosts its embedding and
-- synthesis backend is host Lemonade (the relay URL), on Linux it stays ollama.
-- Runs the REAL local_experts_backend_env in images/default/lib-embed-endpoint.sh.
--   1 WINDOWS  TILLANDSIAS_HOST_OS=Windows: backend=lemonade, embed + synth
--              endpoints = the Lemonade URL, placeholder models exported
--   2 MACOS    TILLANDSIAS_HOST_OS="macOS 15.4": same
--   3 LINUX    TILLANDSIAS_HOST_OS="Fedora Silverblue 43": backend=ollama and
--              the derived ollama endpoint and model are left untouched
--   4 EXPLICIT an operator TILLANDSIAS_EMBED_ENDPOINT / models always win
--   5 TAB      the overlay still has the local-experts primary agent
--   6 WIRED    the lifecycle lane resolves the backend before warming, and the
--              ollama warm step is skipped on the lemonade backend
--   7 QWEN     (2557-qemb) the lemonade embedding default is Qwen3-Embedding-0.6B-GGUF;
--              the benchmark sheet names 4B as the quality override and the
--              llamacpp_args the embedding load needs (n_ubatch 512 -> HTTP 500)
--   8 LINUXLEM a Linux forge with TILLANDSIAS_LEMONADE_URL takes Lemonade + Qwen
--   9 KEYED    the spec-index fingerprint covers the embed model, so a nomic
--              index is never reused for a Qwen build
--
-- Usage: tillandsias-plan script run scripts/lua/test-local-experts-lemonade-backend.lua
-- Verdict: ok:local-experts-lemonade-backend:<n> arms | violation:local-experts-lemonade-backend:<n>-failed

local NAME = "local-experts-lemonade-backend"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local LIB = ROOT .. "/images/default/lib-embed-endpoint.sh"

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or nil end

local REL = "target/plan-scratch/lexl-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/drive.sh", table.concat({
    "#!/usr/bin/env bash",
    '. "$1" || exit 3',
    'declare -F local_experts_backend_env >/dev/null || { echo "MISSING"; exit 4; }',
    'local_experts_backend_env >/dev/null',
    'echo "BACKEND=${TILLANDSIAS_LOCAL_EXPERTS_BACKEND:-}"',
    'echo "EMBED=${TILLANDSIAS_EMBED_ENDPOINT:-}"',
    'echo "SYNTH=${TILLANDSIAS_SPEC_EXPERT_ENDPOINT:-}"',
    'echo "EMODEL=${TILLANDSIAS_EMBED_MODEL:-}"',
    'echo "IMODEL=${TILLANDSIAS_INFERENCE_MODEL:-}"',
}, "\n") .. "\n")

local SH = require("common.fixture").posix_shell()
local LEM = "http://localhost:13305/api/v1" -- readable default (order 2556-lhrn, R1)
local function run(env)
    local argv = { "env", "-u", "TILLANDSIAS_EMBED_ENDPOINT", "-u", "TILLANDSIAS_SPEC_EXPERT_ENDPOINT",
        "-u", "TILLANDSIAS_EMBED_MODEL", "-u", "TILLANDSIAS_INFERENCE_MODEL", "-u", "TILLANDSIAS_LEMONADE_URL",
        "-u", "TILLANDSIAS_EMBED_ENDPOINT_VERDICT" }
    for _, e in ipairs(env) do argv[#argv + 1] = e end
    argv[#argv + 1] = SH; argv[#argv + 1] = ABS .. "/drive.sh"; argv[#argv + 1] = LIB
    local r = proc.run({ argv = argv, timeout_ms = 30000 })
    local o = r.stdout or ""
    local t = { raw = o .. (r.stderr or "") }
    for k, v in o:gmatch("([A-Z]+)=([^\n]*)") do t[k] = v end
    return t
end
local function lemonade(t)
    return t.BACKEND == "lemonade" and t.EMBED == LEM and t.SYNTH == LEM
        and t.EMODEL == "Qwen3-Embedding-0.6B-GGUF" and t.IMODEL == "Qwen3-4B-Instruct-2507-GGUF"
end

local w = run({ "TILLANDSIAS_HOST_OS=Windows" })
arm("1 WINDOWS backend is host Lemonade via the relay URL", lemonade(w), w.raw)
local m = run({ "TILLANDSIAS_HOST_OS=macOS 15.4" })
arm("2 MACOS backend is host Lemonade via the relay URL", lemonade(m), m.raw)
local l = run({ "TILLANDSIAS_HOST_OS=Fedora Silverblue 43", "TILLANDSIAS_EMBED_ENDPOINT=http://inference:11434/v1",
    "TILLANDSIAS_EMBED_ENDPOINT_VERDICT=ok:embed-endpoint:derived:http://inference:11434/v1", "TILLANDSIAS_EMBED_MODEL=nomic-embed-text" })
arm("3 LINUX stays on ollama, nothing rewritten",
    l.BACKEND == "ollama" and l.EMBED == "http://inference:11434/v1" and l.SYNTH == ""
        and l.EMODEL == "nomic-embed-text" and l.IMODEL == "", l.raw)
local x = run({ "TILLANDSIAS_HOST_OS=Windows", "TILLANDSIAS_EMBED_ENDPOINT=http://op:1/v1",
    "TILLANDSIAS_EMBED_ENDPOINT_VERDICT=ok:embed-endpoint:explicit:http://op:1/v1",
    "TILLANDSIAS_EMBED_MODEL=op-embed", "TILLANDSIAS_INFERENCE_MODEL=op-chat" })
arm("4 EXPLICIT operator endpoint and models win",
    x.EMBED == "http://op:1/v1" and x.EMODEL == "op-embed" and x.IMODEL == "op-chat", x.raw)

local ov = rd("images/default/config-overlay/opencode/config.json") or ""
local ok, cfg = pcall(json.parse, ov)
local le = (ok and type(cfg) == "table") and ((cfg.agent or {})["local-experts"] or {}) or {}
arm("5 TAB local-experts stays a primary agent", le.mode == "primary", json.encode(le))

local lc = rd("images/default/lib-common.sh") or ""
local s_be = lc:find("local_experts_backend_env >>/tmp/forge-lifecycle.log", 1, true)
local s_warm = lc:find("warm_tier_model_fail_soft >>/tmp/forge-lifecycle.log", 1, true)
local skip = lc:find('TILLANDSIAS_LOCAL_EXPERTS_BACKEND:-}" = lemonade', 1, true)
arm("6 WIRED backend resolved before the warm; warm skips ollama on lemonade",
    s_be and s_warm and s_be < s_warm and skip ~= nil, tostring(s_be) .. "/" .. tostring(s_warm) .. "/" .. tostring(skip))

local sheet = rd("cheatsheets/runtime/lemonade-role-model-benchmark.md") or ""
arm("7 QWEN sheet names the 0.6B default, the 4B override and the embedding load args",
    sheet:find("| Embeddings | Qwen3-Embedding-0.6B-GGUF", 1, true) ~= nil
        and sheet:find("Qwen3-Embedding-4B-GGUF", 1, true) ~= nil
        and sheet:find("--parallel 1 -b 2048 -ub 2048", 1, true) ~= nil, "sheet rows")

local IL = "http://inference:13305/api/v1"
local ll = run({ "TILLANDSIAS_HOST_OS=Fedora Silverblue 45", "TILLANDSIAS_LEMONADE_URL=" .. IL,
    "TILLANDSIAS_EMBED_MODEL=nomic-embed-text" })
arm("8 LINUXLEM Linux with a Lemonade URL embeds with Qwen3-Embedding-0.6B on lemond",
    ll.BACKEND == "lemonade" and ll.EMBED == IL and ll.EMODEL == "Qwen3-Embedding-0.6B-GGUF", ll.raw)
local ens = rd("scripts/spec-index-ensure.sh") or ""
local fs0 = ens:find('fingerprint="$(', 1, true)
local fe = fs0 and ens:find('INDEX_DIR=', fs0, true)
local fp = (fs0 and fe) and ens:sub(fs0, fe) or ""
arm("9 KEYED spec-index fingerprint includes the embed model",
    fp:find('"$EMBED_MODEL"', 1, true) ~= nil, fp)

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
