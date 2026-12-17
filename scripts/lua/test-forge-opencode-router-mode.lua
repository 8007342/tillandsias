#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2550-lrtr, order:2556-lhrn, spec:inference-policy-router
--
-- test-forge-opencode-router-mode.lua — every forge ships the local OpenCode
-- router (FORGE-ROUTER-1, req 7c3e91a2) and the "Router LemonadeLocal" mode,
-- and the mode fails SOFT: it is always listed, and when Lemonade cannot be
-- reached it answers with why instead of vanishing.
--   1 OVERLAY   config.json carries provider lemonade-router (openai-compatible,
--               http://localhost:13306/v1, model auto) and the primary agent
--               "Router LemonadeLocal" on lemonade-router/auto, statically
--               (not added by a probe), with Build/Plan defaults untouched
--   2 ROUTER    images/default/opencode-router.mjs binds loopback (localhost) only, takes
--               its upstream from TILLANDSIAS_LEMONADE_URL, serves /health, and
--               names no model-download path
--   3 IMAGE     the Containerfile COPYs the router into the image
--   4 WIRED     the OpenCode entrypoint starts the router after the overlay
--   5 UNAVAIL   probe-gated local agents absent: the router mode is still in
--               the config (lemonade_opencode_config leaves it in place)
--   6 FAILSOFT  live: node runs the router against an unreachable Lemonade;
--               /health answers, and a chat completion (plain and streamed)
--               is a 503 whose error says Lemonade is unreachable, so OpenCode
--               retries it (2865-85zs; a 200 turn before). Skipped
--               (named, not passed) when node is not on PATH.
--   7 DEFAULTS  (order 2553-lxbn) the router names the benchmark-picked role
--               defaults (cheatsheets/runtime/lemonade-role-model-benchmark.md),
--               each overridable by OPENCODE_ROUTER_MODEL_<ROLE>, and no longer
--               prefers an NPU (ryzenai-llm) judge
--   8 ROLES     live, against a fake Lemonade: with the defaults downloaded the
--               classifier is Qwen3-4B-Instruct-2507-GGUF and a CODE turn goes to
--               gpt-oss-20b-mxfp4-GGUF; an override wins; a default that is not
--               downloaded falls back to capability scoring. Skipped like 6.
--   9 READABLE  (order 2556-lhrn, R1) no Lemonade/router default names
--               127.0.0.1:13305 or 127.0.0.1:13306; each says localhost
--  10 DUALSTACK live: the router started with no host override answers
--               /health to an IPv4 client (curl -4 localhost) and, when the
--               host has ::1, to an IPv6 one (curl -6 localhost). Skipped like 6.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-opencode-router-mode.lua
-- Verdict: ok:forge-opencode-router-mode:<n> arms | violation:forge-opencode-router-mode:<n>-failed

local NAME = "forge-opencode-router-mode"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local PLAN = require("common.fixture").plan_binary()
if PLAN == nil or PLAN == "" then verdict.could_not_run(NAME, "no plan binary") end

local passed, failed, skipped = 0, {}, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or nil end

local OVERLAY = "images/default/config-overlay/opencode/config.json"
local overlay = rd(OVERLAY)
if not overlay then verdict.could_not_run(NAME, OVERLAY .. " unreadable") end
local ok, cfg = pcall(json.parse, overlay)
if not ok or type(cfg) ~= "table" then verdict.could_not_run(NAME, OVERLAY .. " is not JSON") end

-- 1 overlay
local prov = (cfg.provider or {})["lemonade-router"] or {}
local agent = (cfg.agent or {})["Router LemonadeLocal"] or {}
arm("1 OVERLAY lemonade-router provider (auto) + primary agent \"Router LemonadeLocal\", defaults kept",
    prov.npm == "@ai-sdk/openai-compatible" and (prov.options or {}).baseURL == "http://localhost:13306/v1"
        and (prov.models or {}).auto ~= nil
        and agent.mode == "primary" and agent.model == "lemonade-router/auto"
        and cfg.default_agent == "build" and cfg.model == "opencode/big-pickle",
    "provider=" .. json.encode(prov) .. " agent=" .. json.encode(agent))

-- 2 router source
local ROUTER = "images/default/opencode-router.mjs"
local src = rd(ROUTER) or ""
arm("2 ROUTER loopback-only, upstream from TILLANDSIAS_LEMONADE_URL, /health, no download path",
    src ~= "" and src:find('"localhost"', 1, true) ~= nil and src:find("0.0.0.0", 1, true) == nil
        and src:find("TILLANDSIAS_LEMONADE_URL", 1, true) ~= nil and src:find("/health", 1, true) ~= nil
        and src:find("13306", 1, true) ~= nil
        and src:find("/pull", 1, true) == nil and src:find("/install", 1, true) == nil,
    ROUTER .. " bytes=" .. #src)

-- 3 image
local cf = rd("images/default/Containerfile") or ""
arm("3 IMAGE Containerfile copies the router",
    cf:find("COPY opencode-router.mjs /usr/local/lib/tillandsias/opencode-router.mjs", 1, true) ~= nil, "no COPY line")

-- 4 wired
local ep = rd("images/default/entrypoint-forge-opencode.sh") or ""
local s_ovl = ep:find("\napply_opencode_config_overlay", 1, true)
local s_rt = ep:find("\nopencode_router_start", 1, true)
local lib = rd("images/default/lib-local-models.sh") or ""
arm("4 WIRED entrypoint starts the router after the overlay; lib defines it",
    s_ovl and s_rt and s_rt > s_ovl and lib:find("opencode_router_start()", 1, true) ~= nil,
    tostring(s_ovl) .. "/" .. tostring(s_rt))

-- 5 the probe-gated generator leaves the mode alone when Lemonade is down
local REL = "target/plan-scratch/opencode-router-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/cfg.json", overlay)
fs.write(REL .. "/drive.sh", table.concat({
    "#!/usr/bin/env bash",
    'lib="$1"; shift',
    '. "$lib"',
    'lemonade_opencode_config "$@"',
}, "\n") .. "\n")
local r5 = proc.run({ argv = { "env", "TILLANDSIAS_LEMONADE_URL=http://127.0.0.1:1/api/v1", "TILLANDSIAS_PLAN_BIN=" .. PLAN,
    require("common.fixture").posix_shell(), ABS .. "/drive.sh", ROOT .. "/images/default/lib-local-models.sh", ABS .. "/cfg.json" }, timeout_ms = 60000 })
local c5 = rd(REL .. "/cfg.json") or ""
arm("5 UNAVAIL router mode survives an unreachable Lemonade",
    r5.code == 0 and c5:find('"Router LemonadeLocal"', 1, true) ~= nil, "code=" .. tostring(r5.code))

-- 6 live fail-soft
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 or src == "" then
    skipped[#skipped + 1] = "6 FAILSOFT (node not on PATH or router absent)"
    out.line("skip: 6 FAILSOFT — node not on PATH or router absent")
else
    local port = tostring(20000 + (time.now_ms() % 20000))
    fs.write(REL .. "/live.sh", table.concat({
        "#!/usr/bin/env bash",
        'router="$1"; port="$2"',
        'OPENCODE_ROUTER_PORT="$port" TILLANDSIAS_LEMONADE_URL=http://127.0.0.1:1/api/v1 node "$router" 2>/dev/null &',
        'pid=$!',
        'for i in $(seq 1 50); do curl -fsS -m 1 "http://localhost:$port/health" >/dev/null 2>&1 && break; sleep 0.1; done',
        'echo "HEALTH:$(curl -sS -m 3 "http://localhost:$port/health")"',
        'echo "PLAIN:$(curl -sS -m 10 -w " HTTP%{http_code}" -H "content-type: application/json" -d \'{"model":"auto","messages":[{"role":"user","content":"hi"}]}\' "http://localhost:$port/v1/chat/completions")"',
        'echo "STREAM:$(curl -sS -m 10 -w " HTTP%{http_code}" -H "content-type: application/json" -d \'{"model":"auto","stream":true,"messages":[{"role":"user","content":"hi"}]}\' "http://localhost:$port/v1/chat/completions" | tr "\\n" " ")"',
        'kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; exit 0',
    }, "\n") .. "\n")
    local r6 = proc.run({ argv = { require("common.fixture").posix_shell(), ABS .. "/live.sh", ROOT .. "/" .. ROUTER, port }, timeout_ms = 60000 })
    local o = r6.stdout or ""
    local plain = o:match("PLAIN:([^\n]*)") or ""
    local stream = o:match("STREAM:([^\n]*)") or ""
    arm("6 FAILSOFT live: /health ok; plain and streamed completions are a retryable 503 saying Lemonade is unreachable",
        o:find('HEALTH:{"status":"ok"', 1, true) ~= nil
            and plain:find("HTTP503", 1, true) ~= nil and plain:find("Lemonade is unreachable", 1, true) ~= nil
            and plain:find('"error"', 1, true) ~= nil
            and stream:find("HTTP503", 1, true) ~= nil and stream:find("Lemonade is unreachable", 1, true) ~= nil
            and stream:find("data: [DONE]", 1, true) == nil,
        o .. (r6.stderr or ""))
end

-- 7 role defaults (2553-lxbn)
local defaults = {
    { "ROUTER", "Qwen3-4B-Instruct-2507-GGUF" }, { "FAST", "Qwen3.5-4B-MTP-GGUF" },
    { "CODE", "gpt-oss-20b-mxfp4-GGUF" }, { "THINK", "gpt-oss-20b-mxfp4-GGUF" },
    { "VISION", "gemma4-it-e4b-FLM" },
}
local miss7 = {}
for _, d in ipairs(defaults) do
    if src:find("OPENCODE_ROUTER_MODEL_" .. d[1], 1, true) == nil or src:find('"' .. d[2] .. '"', 1, true) == nil then
        miss7[#miss7 + 1] = d[1]
    end
end
arm("7 DEFAULTS benchmark role defaults present and overridable; no NPU-judge preference",
    #miss7 == 0 and src:find('recipe === "ryzenai-llm" && /npu/i', 1, true) == nil
        and src:find("lemonade-role-model-benchmark", 1, true) ~= nil,
    "missing=" .. table.concat(miss7, ","))

-- 8 live role picks against a fake Lemonade
if node.code ~= 0 or src == "" then
    skipped[#skipped + 1] = "8 ROLES (node not on PATH or router absent)"
    out.line("skip: 8 ROLES — node not on PATH or router absent")
else
    fs.write(REL .. "/fake-lemonade.mjs", table.concat({
        'import http from "node:http";',
        'const all = process.env.FAKE_MODELS.split(",");',
        'const m = id => ({ id, downloaded: true, recipe: "llamacpp", size: 4, labels: ["chat", "tool-calling"] });',
        'http.createServer(async (req, res) => {',
        '  let raw = ""; for await (const p of req) raw += p;',
        -- 2750-vpij: since 2587-rbsy the router GETs <base>/health (lemond's
        -- residency report) before it routes. A fake that JSON.parse()d that
        -- empty GET body crashed, and every later request was ECONNREFUSED.
        -- Answer it in lemond's shape (nothing loaded, llm pool unbounded), and
        -- 404 any other GET instead of dying.
        '  if (req.method === "GET" && req.url.endsWith("/health")) { res.writeHead(200, { "content-type": "application/json" }); return res.end(JSON.stringify({ status: "ok", all_models_loaded: [], max_models: { llm: -1 } })); }',
        '  if (req.method === "GET" && !req.url.endsWith("/models")) { res.writeHead(404, { "content-type": "application/json" }); return res.end("{}"); }',
        '  res.writeHead(200, { "content-type": "application/json" });',
        '  if (req.url.endsWith("/models")) return res.end(JSON.stringify({ data: all.map(m) }));',
        '  const b = JSON.parse(raw);',
        '  const judge = b.max_tokens === 8;',
        '  res.end(JSON.stringify({ choices: [{ message: { role: "assistant", content: judge ? "CODE" : "served-by:" + b.model } }] }));',
        '}).listen(Number(process.env.FAKE_PORT), "127.0.0.1");',
    }, "\n") .. "\n")
    fs.write(REL .. "/roles.sh", table.concat({
        "#!/usr/bin/env bash",
        'router="$1"; fake="$2"; fport="$3"; rport="$4"; models="$5"; shift 5',
        'FAKE_PORT="$fport" FAKE_MODELS="$models" node "$fake" 2>/dev/null & fpid=$!',
        'env "$@" OPENCODE_ROUTER_PORT="$rport" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$fport/api/v1" node "$router" 2>/dev/null & rpid=$!',
        'for i in $(seq 1 50); do curl -fsS -m 1 "http://localhost:$rport/health" >/dev/null 2>&1 && break; sleep 0.1; done',
        'curl -sS -m 10 -D - -H "content-type: application/json" -d \'{"model":"auto","messages":[{"role":"user","content":"write a function"}]}\' "http://localhost:$rport/v1/chat/completions" | tr -d "\\r"',
        'kill "$fpid" "$rpid" 2>/dev/null; wait 2>/dev/null; exit 0',
    }, "\n") .. "\n")
    local base = 20000 + (time.now_ms() % 15000)
    local function roles(n, models, envs)
        local argv = { require("common.fixture").posix_shell(), ABS .. "/roles.sh", ROOT .. "/" .. ROUTER, ABS .. "/fake-lemonade.mjs",
            tostring(base + 2 * n + 1), tostring(base + 2 * n + 2), models }
        for _, e in ipairs(envs or {}) do argv[#argv + 1] = e end
        local r = proc.run({ argv = argv, timeout_ms = 60000 })
        local o = (r.stdout or ""):lower()
        return o:match("x%-local%-route%-model: ([^\n]*)") or "", o:match("x%-local%-route%-judge: ([^\n]*)") or "", o
    end
    local ALL = "Qwen3-4B-Instruct-2507-GGUF,Qwen3.5-4B-MTP-GGUF,gpt-oss-20b-mxfp4-GGUF,gemma4-it-e4b-FLM,Qwen2.5-Coder-7B-Instruct-NPU"
    local m1, j1, o1 = roles(1, ALL)
    local m2 = roles(2, ALL, { "OPENCODE_ROUTER_MODEL_CODE=Qwen3.5-4B-MTP-GGUF" })
    local m3, j3 = roles(3, "Qwen2.5-Coder-7B-Instruct-NPU,Qwen3-14B-GGUF")
    arm("8 ROLES live: judge Qwen3-4B-Instruct-2507, CODE -> gpt-oss-20b; override wins; absent default -> scoring",
        j1 == "qwen3-4b-instruct-2507-gguf" and m1 == "gpt-oss-20b-mxfp4-gguf"
            and m2 == "qwen3.5-4b-mtp-gguf"
            and (m3 == "qwen2.5-coder-7b-instruct-npu" or m3 == "qwen3-14b-gguf") and j3 ~= "",
        "j1=" .. j1 .. " m1=" .. m1 .. " m2=" .. m2 .. " m3=" .. m3 .. " j3=" .. j3 .. " o1=" .. o1)
end

-- 9 readable defaults (2556-lhrn R1)
local DEFAULT_FILES = { ROUTER, OVERLAY, "images/default/lib-local-models.sh", "images/default/lib-embed-endpoint.sh",
    "images/default/entrypoint-forge-opencode.sh" }
local raw9 = {}
for _, f in ipairs(DEFAULT_FILES) do
    local s = rd(f) or ""
    if s:find("127.0.0.1:13305", 1, true) or s:find("127.0.0.1:13306", 1, true) or s:find("127.0.0.1/${port}", 1, true) then
        raw9[#raw9 + 1] = f
    end
end
arm("9 READABLE no default names 127.0.0.1 for Lemonade or the router; localhost:13305 is the default",
    #raw9 == 0 and src:find("http://localhost:13305/api/v1", 1, true) ~= nil
        and (rd("images/default/lib-local-models.sh") or ""):find('LEMONADE_DEFAULT_URL="http://localhost:13305/api/v1"', 1, true) ~= nil
        and (rd("images/default/lib-embed-endpoint.sh") or ""):find("http://localhost:13305/api/v1", 1, true) ~= nil,
    "raw=" .. table.concat(raw9, ","))

-- 10 live dual-stack listener
if node.code ~= 0 or src == "" then
    skipped[#skipped + 1] = "10 DUALSTACK (node not on PATH or router absent)"
    out.line("skip: 10 DUALSTACK — node not on PATH or router absent")
else
    local port = tostring(40000 + (time.now_ms() % 20000))
    fs.write(REL .. "/dual.sh", table.concat({
        "#!/usr/bin/env bash",
        'router="$1"; port="$2"',
        'OPENCODE_ROUTER_PORT="$port" TILLANDSIAS_LEMONADE_URL=http://localhost:1/api/v1 node "$router" 2>/dev/null &',
        'pid=$!',
        'for i in $(seq 1 50); do curl -fsS -m 1 "http://localhost:$port/health" >/dev/null 2>&1 && break; sleep 0.1; done',
        'echo "V4:$(curl -4 -sS -m 3 "http://localhost:$port/health" 2>&1)"',
        'echo "IP4:$(curl -sS -m 3 "http://127.0.0.1:$port/health" 2>&1)"',
        [[if node -e "require('net').createServer().listen(0,'::1',function(){this.close()}).on('error',()=>process.exit(1))" 2>/dev/null; then]],
        '  echo "V6:$(curl -6 -sS -m 3 "http://localhost:$port/health" 2>&1)"',
        'else echo "V6:no-ipv6-loopback"; fi',
        'kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; exit 0',
    }, "\n") .. "\n")
    local r10 = proc.run({ argv = { require("common.fixture").posix_shell(), ABS .. "/dual.sh", ROOT .. "/" .. ROUTER, port }, timeout_ms = 60000 })
    local o = r10.stdout or ""
    local v6 = o:match("V6:([^\n]*)") or ""
    arm("10 DUALSTACK live: IPv4 clients reach the router via localhost (and IPv6 too when ::1 exists)",
        o:find('V4:{"status":"ok"', 1, true) ~= nil and o:find('IP4:{"status":"ok"', 1, true) ~= nil
            and (v6 == "no-ipv6-loopback" or v6:find('{"status":"ok"', 1, true) == 1),
        o .. (r10.stderr or ""))
end

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms" .. (#skipped > 0 and (" (skipped: " .. table.concat(skipped, "; ") .. ")") or ""), 0)
