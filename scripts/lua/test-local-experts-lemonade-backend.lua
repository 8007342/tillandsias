#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2552-lexl, order:2557-qemb, order:2799-px3k, spec:inference-policy-router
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
--  10 HOSTLOAD (2799-px3k, FORGE-ROUTER-8) lemonade_embed_prepare POSTs no
--              /load: GET <base>/health lists the embed model -> ok:host-preloaded
--              (the Linux host preloads it with the batch args by default)
--  11 FALLBACK default not downloaded -> 4B, else nomic v1, else any embeddings
--              model; a note names the missing default; nothing downloads
--  12 PENDING  the host has not loaded it (or /health is unreachable): a typed
--              note:lemonade-embed-prepare:host-preload-pending, rc 0, no /load;
--              an operator model is never replaced
--  13 ORDER    the lifecycle runs prepare after the backend and before the index
--  14 RELAY    ruling (b): on Windows (relay transport) the tray pre-loads, so
--              the forge POSTs no /load and keeps a listed model (fallback too)
--  15 CLOSED   relay /models lists no embed model (the tray's preload failed and
--              withheld them): a note, and TILLANDSIAS_EMBED_ENDPOINT is unset so
--              experts degrade as with no endpoint, never a 500
--  16 LAUNCHED (2562-lxwr) the env a Windows launcher really hands the forge
--              (TILLANDSIAS_LEMONADE_URL + TILLANDSIAS_LEMONADE_TRANSPORT=relay,
--              no TILLANDSIAS_HOST_OS) selects Lemonade and the relay branch:
--              embed endpoint set, no forge /load
--  17 LAUNCHER both headless forge builders inject that env, gated on
--              relay_env_live(): a tray armed the relay OR this Linux host is
--              in host mode (2609-kncz moved the gate off bare armed();
--              linux_relay_tests.rs forbids the old call). The arm also pins
--              that relay_env_live() still includes armed(), so the Windows
--              case it was written for cannot silently drop out.
--              2782-cy8p: since 2764-kezp both builders call
--              forge_lemonade_env(), which passes relay_env_live() into
--              forge_lemonade_env_for(), whose relay_live branch returns
--              lemonade_relay_forge_env(true). The arm pins that chain; a
--              mutated copy with one builder's call removed must fail.
--  18 NOLOAD   (2799-px3k) no forge script or template under images/default
--              loads or pulls a model: no non-comment line names /load,
--              /api/pull or `ollama pull`. NEGATIVE CONTROL: a planted line in
--              a copy fails the same scan.
--  19 NAMED    (2862-m7m2) a Linux forge with no Lemonade URL falls back to
--              ollama WITH a named reason (no-lemonade-url, or the launcher's
--              typed TILLANDSIAS_LEMONADE_UNAVAILABLE), never silently
--  20 NOLIT    (2862-m7m2) the derived ollama endpoint is a NAME: in a forge
--              before HOST_KIND is exported (HOME=/home/forge + the launcher's
--              FORGE_SPEC_INDEX_ROOT) it is inference:11434, on a host
--              localhost:11434; no numeric loopback literal in the verdict or
--              in lib-embed-endpoint.sh / lib-dev-env.sh; every forge
--              entrypoint exports HOST_KIND before sourcing lib-common.sh
--  21 NOTBUILT (2862-m7m2) start_forge_experts_async writes its state before
--              any return (no-project-cloned, else building before the
--              synchronous steps), and an absent state file renders a reason
--              (not-built:never-started), never a bare degraded(not-built)
--  22 ENCLAVE  (2862-m7m2, operator correction 2026-12-14) a Linux forge whose
--              inference container's Lemonade serves gets backend=lemonade,
--              URL inference:13305 and the role-map EMBED (linux 0.6B,
--              linux-cuda 4B)
--  23 ENCLAVEDOWN the same URL not serving: ollama, reason
--              enclave-lemonade-not-serving, no numeric loopback literal
--
-- Usage: tillandsias-plan script run scripts/lua/test-local-experts-lemonade-backend.lua
-- Verdict: ok:local-experts-lemonade-backend:<n> arms | violation:local-experts-lemonade-backend:<n>-failed

local NAME = "local-experts-lemonade-backend"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local LIB = ROOT .. "/images/default/lib-embed-endpoint.sh"
-- 2750-vpij: the library reads role maps and /models answers with node, so
-- without node arms 1, 2, 8, 11 and 14-16 measure node's absence, not the
-- backend. Say could-not-run instead of reporting seven false failures (the
-- test-router-delegate.lua gate).
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (lib-embed-endpoint.sh reads JSON with node)") end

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
    'if [ -n "${FAKE_BIN:-}" ]; then b="$FAKE_BIN"; command -v cygpath >/dev/null 2>&1 && b="$(cygpath -u "$b")"; export PATH="$b:$PATH"; fi',
    '. "$1" || exit 3',
    'declare -F local_experts_backend_env >/dev/null || { echo "MISSING"; exit 4; }',
    'local_experts_backend_env >/dev/null',
    'echo "BACKEND=${TILLANDSIAS_LOCAL_EXPERTS_BACKEND:-}"',
    'echo "EMBED=${TILLANDSIAS_EMBED_ENDPOINT:-}"',
    'echo "SYNTH=${TILLANDSIAS_SPEC_EXPERT_ENDPOINT:-}"',
    'echo "EMODEL=${TILLANDSIAS_EMBED_MODEL:-}"',
    'echo "IMODEL=${TILLANDSIAS_INFERENCE_MODEL:-}"',
    'echo "REASON=${TILLANDSIAS_LOCAL_EXPERTS_BACKEND_REASON:-}"',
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
-- 2862-m7m2: the enclave Lemonade is probed; a fake curl stands in for a
-- serving (exit 0) or silent (exit 7) inference container. No network.
fs.mkdir(REL .. "/up"); fs.mkdir(REL .. "/down")
fs.write(REL .. "/up/curl", "#!/usr/bin/env bash\nexit 0\n")
fs.write(REL .. "/down/curl", "#!/usr/bin/env bash\nexit 7\n")
proc.run({ argv = { "chmod", "+x", ABS .. "/up/curl", ABS .. "/down/curl" } })
local UP, DOWN = "FAKE_BIN=" .. ABS .. "/up", "FAKE_BIN=" .. ABS .. "/down"
local ll = run({ UP, "TILLANDSIAS_HOST_OS=Fedora Silverblue 45", "TILLANDSIAS_LEMONADE_URL=" .. IL,
    "TILLANDSIAS_EMBED_MODEL=nomic-embed-text" })
arm("8 LINUXLEM Linux with a Lemonade URL embeds with Qwen3-Embedding-0.6B on lemond",
    ll.BACKEND == "lemonade" and ll.EMBED == IL and ll.EMODEL == "Qwen3-Embedding-0.6B-GGUF", ll.raw)
local ens = rd("scripts/spec-index-ensure.sh") or ""
local fs0 = ens:find('fingerprint="$(', 1, true)
local fe = fs0 and ens:find('INDEX_DIR=', fs0, true)
local fp = (fs0 and fe) and ens:sub(fs0, fe) or ""
arm("9 KEYED spec-index fingerprint includes the embed model",
    fp:find('"$EMBED_MODEL"', 1, true) ~= nil, fp)

-- ── 2557-qemb follow-up: /load args and downloaded-model fallback ─────────
fs.mkdir(REL .. "/bin")
fs.write(REL .. "/bin/curl", table.concat({
    "#!/usr/bin/env bash",
    'url=""; body=""; post=0',
    'while [ $# -gt 0 ]; do case "$1" in -d) body="$2"; shift ;; -X) [ "$2" = POST ] && post=1; shift ;; -o|-m|-H) shift ;; http*) url="$1" ;; esac; shift; done',
    'case "$url" in',
    '  */models) [ -n "$FAKE_MODELS" ] && cat "$FAKE_MODELS" || exit 7 ;;',
    '  */health) [ -n "$FAKE_HEALTH" ] && cat "$FAKE_HEALTH" || exit 7 ;;',
    '  */load) printf "%s\n" "$body" >> "$FAKE_LOG"; exit "${FAKE_LOAD_RC:-0}" ;;',
    '  */pull*) echo PULL >> "$FAKE_LOG" ;;',
    'esac',
}, "\n") .. "\n")
proc.run({ argv = { "chmod", "+x", ABS .. "/bin/curl" } })
fs.write(REL .. "/prep.sh", table.concat({
    "#!/usr/bin/env bash",
    'b="$2"; command -v cygpath >/dev/null 2>&1 && b="$(cygpath -u "$b")"; export PATH="$b:$PATH"',
    '. "$1" || exit 3',
    'declare -F lemonade_embed_prepare >/dev/null || { echo "MISSING"; exit 4; }',
    'export TILLANDSIAS_LOCAL_EXPERTS_BACKEND=lemonade TILLANDSIAS_EMBED_ENDPOINT=http://lem:1/api/v1',
    'export TILLANDSIAS_EMBED_MODEL="${PREP_MODEL:-$LOCAL_EXPERTS_LEMONADE_EMBED_MODEL_DEFAULT}"',
    'lemonade_embed_prepare; echo "RC=$?"',
    'echo "EMODEL=$TILLANDSIAS_EMBED_MODEL"',
    'echo "EEP=${TILLANDSIAS_EMBED_ENDPOINT:-}"',
}, "\n") .. "\n")
local function models(list)
    local d = {}
    for _, m in ipairs(list) do d[#d + 1] = { id = m[1], downloaded = m[2], labels = m[3] } end
    return json.encode({ data = d })
end
local n = 0
local function prep(list, env, health)
    n = n + 1
    local mf, lf = ABS .. "/models" .. n .. ".json", ABS .. "/load" .. n .. ".log"
    fs.write(REL .. "/models" .. n .. ".json", models(list))
    fs.write(REL .. "/load" .. n .. ".log", "")
    local argv = { "env", "FAKE_MODELS=" .. mf, "FAKE_LOG=" .. lf }
    if health then
        local hl = {}
        for _, id in ipairs(health) do hl[#hl + 1] = { model_name = id, type = "embedding" } end
        fs.write(REL .. "/health" .. n .. ".json", json.encode({ status = "ok", all_models_loaded = hl }))
        argv[#argv + 1] = "FAKE_HEALTH=" .. ABS .. "/health" .. n .. ".json"
    end
    for _, e in ipairs(env or {}) do argv[#argv + 1] = e end
    argv[#argv + 1] = SH; argv[#argv + 1] = ABS .. "/prep.sh"; argv[#argv + 1] = LIB; argv[#argv + 1] = ABS .. "/bin"
    local r = proc.run({ argv = argv, timeout_ms = 30000 })
    local o = (r.stdout or "") .. (r.stderr or "")
    return { raw = o, model = o:match("EMODEL=([^\n]*)"), rc = o:match("RC=(%d+)"), ep = o:match("EEP=([^\n]*)"),
        log = rd(REL .. "/load" .. n .. ".log") or "" }
end
local E = { "embeddings" }
local q = prep({ { "Qwen3-Embedding-0.6B-GGUF", true, E }, { "nomic-embed-text-v1-GGUF", true, E } }, nil,
    { "Qwen3-Embedding-0.6B-GGUF" })
arm("10 HOSTLOAD no forge /load; the host-loaded embed model is confirmed from /health",
    q.model == "Qwen3-Embedding-0.6B-GGUF" and q.log == "" and q.rc == "0"
        and q.raw:find("ok:lemonade-embed-prepare:host-preloaded:Qwen3-Embedding-0.6B-GGUF", 1, true) ~= nil,
    q.raw .. q.log)
local f4 = prep({ { "Qwen3-Embedding-0.6B-GGUF", false, E }, { "nomic-embed-text-v1-GGUF", true, E }, { "Qwen3-Embedding-4B-GGUF", true, E } })
local fn = prep({ { "Other-Embed-GGUF", true, E }, { "nomic-embed-text-v1-GGUF", true, E }, { "Qwen3-4B-Instruct-2507-GGUF", true, { "chat" } } })
local fo = prep({ { "Qwen3-4B-Instruct-2507-GGUF", true, { "chat" } }, { "Other-Embed-GGUF", true, E } })
arm("11 FALLBACK 4B > nomic v1 > any, note names the missing default, no download",
    f4.model == "Qwen3-Embedding-4B-GGUF" and fn.model == "nomic-embed-text-v1-GGUF" and fo.model == "Other-Embed-GGUF"
        and f4.raw:find("default-missing:Qwen3-Embedding-0.6B-GGUF", 1, true) ~= nil
        and (f4.log .. fn.log .. fo.log) == "",
    f4.raw .. "|" .. fn.raw .. "|" .. fo.raw)
local rf = prep({ { "Qwen3-Embedding-0.6B-GGUF", true, E } }, nil, { "Some-Other-GGUF" })
local nh = prep({ { "Qwen3-Embedding-0.6B-GGUF", true, E } })
local op = prep({ { "Qwen3-Embedding-4B-GGUF", true, E } }, { "PREP_MODEL=op-embed" }, { "Qwen3-Embedding-4B-GGUF" })
arm("12 PENDING host has not loaded it: typed note, rc 0, no /load; operator model kept",
    rf.rc == "0" and rf.log == "" and nh.rc == "0" and nh.log == ""
        and rf.raw:find("note:lemonade-embed-prepare:host-preload-pending:Qwen3-Embedding-0.6B-GGUF", 1, true) ~= nil
        and nh.raw:find("note:lemonade-embed-prepare:host-preload-pending", 1, true) ~= nil
        and op.model == "op-embed" and op.rc == "0" and op.log == ""
        and op.raw:find("host-preload-pending:op-embed", 1, true) ~= nil,
    rf.raw .. "|" .. nh.raw .. "|" .. op.raw)
-- The relay builds /models from the approved set: ids only, no downloaded/labels.
local function relay(list, env)
    local rows = {}
    for _, id in ipairs(list) do rows[#rows + 1] = { id } end
    local e = { "TILLANDSIAS_HOST_OS=Windows" }
    for _, x in ipairs(env or {}) do e[#e + 1] = x end
    return prep(rows, e)
end
local rw = relay({ "Qwen3-Embedding-0.6B-GGUF", "Chat" })
local rf4 = relay({ "Qwen3-Embedding-4B-GGUF", "Chat" })
arm("14 RELAY Windows: no forge /load, listed model kept, fallback by listed id",
    rw.log == "" and rw.model == "Qwen3-Embedding-0.6B-GGUF" and rw.ep ~= ""
        and rf4.log == "" and rf4.model == "Qwen3-Embedding-4B-GGUF", rw.raw .. rw.log .. "|" .. rf4.raw)
local rc = relay({ "Chat" })
arm("15 CLOSED withheld embed models: note, endpoint unset, rc 0",
    rc.rc == "0" and rc.ep == "" and rc.log == ""
        and rc.raw:find("note:lemonade-embed-prepare:embed-model-unavailable", 1, true) ~= nil, rc.raw)
-- 2562-lxwr: what the launcher really sends. No TILLANDSIAS_HOST_OS anywhere.
local RL = "http://localhost:13305/api/v1" -- lemonade_lane::lemonade_relay_forge_env (2718-nexe)
local lw = run({ "TILLANDSIAS_LEMONADE_URL=" .. RL, "TILLANDSIAS_LEMONADE_TRANSPORT=relay" })
local lp = prep({ { "Qwen3-Embedding-0.6B-GGUF" }, { "Chat" } }, { "TILLANDSIAS_LEMONADE_TRANSPORT=relay" })
arm("16 LAUNCHED relay env without HOST_OS: Lemonade backend, embed endpoint set, no forge /load",
    lw.BACKEND == "lemonade" and lw.EMBED == RL and lw.EMODEL == "Qwen3-Embedding-0.6B-GGUF"
        and lp.log == "" and lp.ep ~= "" and lp.rc == "0"
        and lp.raw:find("ok:lemonade-embed-prepare:relay:host-preloaded", 1, true) ~= nil,
    lw.raw .. "|" .. lp.raw .. lp.log)
local hm = rd("crates/tillandsias-headless/src/main.rs") or ""
local ll_src = rd("crates/tillandsias-headless/src/lemonade_lane.rs") or ""
local live_fn = ll_src:match("fn relay_env_live%(%)%s*%->%s*bool%s*(%b{})") or ""
local env_fn = ll_src:match("fn forge_lemonade_env%(%)%s*%->%s*[^{]-(%b{})") or ""
local env_for = ll_src:match("fn forge_lemonade_env_for%((.-)\n}") or ""
-- 2782-cy8p: the launcher chain. Each builder calls forge_lemonade_env();
-- it feeds relay_env_live() into forge_lemonade_env_for(), whose live branch
-- returns the relay env. No builder may call the relay env on bare armed().
local function launcher_ok(main_src)
    local _, c = main_src:gsub("crate::lemonade_lane::forge_lemonade_env%(%)", "")
    local _, s = main_src:gsub("lemonade_relay_forge_env%(crate::lemonade_lane::armed%(%)%)", "")
    return c >= 2 and s == 0, c, s
end
local ok17, calls, stale = launcher_ok(hm)
-- NEGATIVE CONTROL: one builder's call removed must fail the same check.
local mutated = hm:gsub("crate::lemonade_lane::forge_lemonade_env%(%)", "Vec::<(&str, String)>::new()", 1)
local neg17 = launcher_ok(mutated)
arm("17 LAUNCHER both forge builders inject the relay env when the relay is live (armed or Linux host mode)",
    ok17 and not neg17
        and env_fn:find("relay_env_live()", 1, true) ~= nil
        and env_for:find("lemonade_relay_forge_env(true)", 1, true) ~= nil
        and live_fn:find("armed()", 1, true) ~= nil
        and ll_src:find('"TILLANDSIAS_LEMONADE_TRANSPORT"', 1, true) ~= nil,
    "forge_lemonade_env calls=" .. calls .. " bare armed() calls=" .. stale
        .. " negative-control-passed=" .. tostring(neg17) .. " relay_env_live body=" .. live_fn)
local s_prep = lc:find("lemonade_embed_prepare >>/tmp/forge-lifecycle.log", 1, true)
local s_idx = lc:find("ensure_forge_spec_index >>/tmp/forge-lifecycle.log", 1, true)
arm("13 ORDER prepare runs after the backend, before the spec index",
    s_prep and s_be and s_idx and s_be < s_prep and s_prep < s_idx, tostring(s_prep))

-- ── 18 NOLOAD (2799-px3k): FORGE-ROUTER-8, the host owns load and pull ──
-- Forge scripts and templates: every tracked non-Markdown file under
-- images/default. A comment line (#, --, //) may name the route; code and
-- prompt text may not.
local PAT = { "/load[\"'%s/]", "/load$", "/api/pull", "/api/v1/pull", "ollama pull" }
local function comment(line)
    local t = line:match("^%s*(.-)$") or ""
    return t:sub(1, 1) == "#" or t:sub(1, 2) == "--" or t:sub(1, 2) == "//" or t:sub(1, 1) == "*"
end
local function offenders(name, body)
    local hits = {}
    local ln = 0
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        ln = ln + 1
        if not comment(line) then
            for _, p in ipairs(PAT) do
                if line:find(p) then hits[#hits + 1] = name .. ":" .. ln; break end
            end
        end
    end
    return hits
end
local ls = proc.run({ argv = { "git", "-C", ROOT, "ls-files", "images/default" }, timeout_ms = 30000 })
local scanned, hits = 0, {}
for f in (ls.stdout or ""):gmatch("[^\n]+") do
    if not f:find("%.md$") and not f:find("%.json$") and not f:find("%.png$") and not f:find("%.svg$")
        and (not f:find("/cheatsheets/", 1, true) or f:find("%.tmpl$")) then
        local body = rd(f)
        if body then
            scanned = scanned + 1
            for _, h in ipairs(offenders(f, body)) do hits[#hits + 1] = h end
        end
    end
end
-- NEGATIVE CONTROL: a planted line in a copy of the real library fails.
local planted = offenders("planted", (rd("images/default/lib-embed-endpoint.sh") or "")
    .. '\ncurl -fsS -X POST -d "{}" "$_lep_base/load"\n')
local planted_pull = offenders("planted", "Pull it: curl http://inference:11434/api/pull -d x\n")
arm("18 NOLOAD no forge script or template loads or pulls a model (negative control: a planted line fails)",
    scanned > 20 and #hits == 0 and #planted == 1 and #planted_pull == 1,
    "scanned=" .. scanned .. " hits=" .. table.concat(hits, ",") .. " planted=" .. #planted .. "/" .. #planted_pull)

-- 2862-m7m2: the fallback is named, and every derived endpoint is a name.
local lr = run({ "TILLANDSIAS_HOST_OS=Fedora Silverblue 45" })
local lu = run({ "TILLANDSIAS_LEMONADE_UNAVAILABLE=lemonade-not-running" })
arm("19 NAMED no Lemonade URL: ollama with a named reason, never silent",
    lr.BACKEND == "ollama" and lr.REASON == "no-lemonade-url"
        and (rd("images/default/lib-embed-endpoint.sh") or ""):find("ok:local-experts-backend:ollama:reason=%s", 1, true) ~= nil
        and lu.BACKEND == "ollama" and lu.REASON == "lemonade-not-running", lr.raw .. "|" .. lu.raw)
fs.write(REL .. "/resolve.sh", table.concat({
    "#!/usr/bin/env bash",
    'b="$2"; command -v cygpath >/dev/null 2>&1 && b="$(cygpath -u "$b")"; export PATH="$b:$PATH"',
    '. "$1" || exit 3',
    'echo "VERDICT=${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-}"',
    'resolve_embed_endpoint >/dev/null; echo "VERDICT=${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-}"',
}, "\n") .. "\n")
fs.write(REL .. "/any-models.json", json.encode({ data = {} }))
local function resolve(env)
    local argv = { "env", "-u", "TILLANDSIAS_EMBED_ENDPOINT", "-u", "TILLANDSIAS_EMBED_ENDPOINT_VERDICT",
        "-u", "TILLANDSIAS_INFERENCE_ENDPOINT", "-u", "OLLAMA_HOST", "-u", "TILLANDSIAS_LEMONADE_URL",
        "-u", "TILLANDSIAS_LEMONADE_TRANSPORT", "-u", "TILLANDSIAS_HOST_KIND", "-u", "FORGE_SPEC_INDEX_ROOT",
        "FAKE_MODELS=" .. ABS .. "/any-models.json" }
    for _, e in ipairs(env) do argv[#argv + 1] = e end
    argv[#argv + 1] = SH; argv[#argv + 1] = ABS .. "/resolve.sh"; argv[#argv + 1] = LIB; argv[#argv + 1] = ABS .. "/bin"
    local r = proc.run({ argv = argv, timeout_ms = 30000 })
    local o = (r.stdout or "") .. (r.stderr or "")
    local v = nil
    for x in o:gmatch("VERDICT=([^\n]*)") do v = x end
    return { raw = o, v = v or "" }
end
local early = resolve({ "HOME=/home/forge", "FORGE_SPEC_INDEX_ROOT=/opt/tillandsias/spec-index" })
local kind = resolve({ "TILLANDSIAS_HOST_KIND=forge" })
local host = resolve({ "HOME=/var/home/op" })
local LOOP = "127" .. ".0.0.1"
local libsrc = (rd("images/default/lib-embed-endpoint.sh") or "") .. (rd("images/default/config-overlay/mcp/lib-dev-env.sh") or "")
local order_bad = {}
for _, e in ipairs({ "antigravity", "claude", "codex", "copilot", "opencode", "opencode-web" }) do
    local src = rd("images/default/entrypoint-forge-" .. e .. ".sh") or ""
    local k = src:find('\nexport TILLANDSIAS_HOST_KIND="forge"', 1, true)
    local c = src:find("\nsource /usr/local/lib/tillandsias/lib-common.sh", 1, true)
    if not (k and c and k < c) then order_bad[#order_bad + 1] = e end
end
do
    local src = rd("images/default/entrypoint-terminal.sh") or ""
    local k = src:find('\nexport TILLANDSIAS_HOST_KIND="forge"', 1, true)
    local c = src:find("\nsource /usr/local/lib/tillandsias/lib-common.sh", 1, true)
    if not (k and c and k < c) then order_bad[#order_bad + 1] = "terminal" end
end
arm("20 NOLIT forge derives inference:11434 before HOST_KIND, host localhost:11434, no numeric loopback anywhere",
    early.v == "ok:embed-endpoint:derived:http://inference:11434/v1"
        and kind.v == "ok:embed-endpoint:derived:http://inference:11434/v1"
        and host.v == "ok:embed-endpoint:derived:http://localhost:11434/v1"
        and not (early.raw .. kind.raw .. host.raw):find(LOOP, 1, true)
        and not libsrc:find(LOOP, 1, true) and #order_bad == 0,
    early.v .. "|" .. kind.v .. "|" .. host.v .. "|order_bad=" .. table.concat(order_bad, ","))
local function body_of(src, fn)
    local a = src:find("\n" .. fn .. "() {", 1, true)
    local b = a and src:find("\n}\n", a, true)
    return (a and b) and src:sub(a, b) or ""
end
local sfe = body_of(lc, "start_forge_experts_async")
local ret1 = sfe:find("return 0", 1, true)
local nopr = sfe:find("_forge_experts_set_state degraded no-project-cloned", 1, true)
local bld = sfe:find("_forge_experts_set_state building", 1, true)
local sync1 = sfe:find("_forge_spec_index_root_for_session", 1, true)
local fpl = rd("images/default/config-overlay/mcp/forge-plan.sh") or ""
local bare = "printf 'degraded(not-built)"
arm("21 NOTBUILT state written before every return; absent state names never-started",
    nopr and ret1 and nopr < ret1 and bld and sync1 and bld < sync1
        and body_of(lc, "forge_experts_state_line"):find("degraded(not-built:never-started)", 1, true) ~= nil
        and not lc:find(bare, 1, true) and not fpl:find(bare, 1, true),
    tostring(nopr) .. "/" .. tostring(ret1) .. "/" .. tostring(bld) .. "/" .. tostring(sync1))

-- 2862-m7m2 (operator correction 2026-12-14): on Linux the only Lemonade is
-- the inference container's. Serving -> lemonade, inference:13305, and the
-- role map's EMBED for the profile (linux 0.6B, linux-cuda 4B: the router's
-- choice, not a constant). Silent -> ollama with a named reason.
local function role_embed(profile)
    local ok2, rm = pcall(json.parse, rd("images/default/local-models-roles.json") or "")
    local p = ok2 and type(rm) == "table" and (rm.profiles or {})[profile] or {}
    return ((p.roles or {}).EMBED or {})[1]
end
local eu = run({ UP, "TILLANDSIAS_LEMONADE_URL=" .. IL, "OPENCODE_ROUTER_HOST_PROFILE=linux" })
local ec = run({ UP, "TILLANDSIAS_LEMONADE_URL=" .. IL, "OPENCODE_ROUTER_HOST_PROFILE=linux-cuda" })
arm("22 ENCLAVE the inference container's Lemonade serving: lemonade at inference:13305 with the role-map EMBED",
    eu.BACKEND == "lemonade" and eu.EMBED == IL and eu.EMODEL == role_embed("linux")
        and eu.EMODEL == "Qwen3-Embedding-0.6B-GGUF"
        and ec.BACKEND == "lemonade" and ec.EMODEL == role_embed("linux-cuda") and ec.EMODEL ~= nil,
    eu.raw .. "|" .. ec.raw)
local ed = run({ DOWN, "TILLANDSIAS_LEMONADE_URL=" .. IL })
arm("23 ENCLAVEDOWN not serving: ollama with reason enclave-lemonade-not-serving, no numeric loopback",
    ed.BACKEND == "ollama" and ed.REASON == "enclave-lemonade-not-serving"
        and not ed.raw:find("127" .. ".0.0.1", 1, true), ed.raw)

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
