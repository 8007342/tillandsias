#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2722-eyvg, order:2724-v2qd, order:2930-frvk, spec:inference-policy-router
--
-- test-router-decision-span.lua — router.decision (lane A of openspec change
-- router-adaptive-runtime-and-ab-testing, exit criteria A1 and A3): the real
-- images/default/opencode-router.mjs under node, against a stub Lemonade and a
-- stub tray socket (no live model, no GPU, no network beyond localhost).
--   1 SPAN     socket set, one local turn on the linux-cuda profile: exactly one
--              router.decision line naming model, param_set, ttft, tok_out, outcome ok
--   2 TWIN     its param_set is the role map's key for that model (the router's
--              paramSetId() agrees with the Lua and Rust twins) and np/ctx match it
--   3 KEYS     its keys are inside the ROUTER_DECISION allowlist and hold every
--              required field
--   4 NOTEXT   the socket log holds no prompt text; every string is a token
--   5 PARAM    a role map with --parallel 1 for that model (key left stale) gives
--              the np=1 vector id, not the key: one changed arg is a new id
--   6 FILE     no socket, OPENCODE_ROUTER_DECISION_FILE set: one NDJSON line
--   7 UNSET    neither set: nothing is written though the turn ran
--   8 FITFAIL  a turn no model can hold (exactly counted by the stub's /tokenize,
--              2765-6kud): outcome fit_fail, model "-", still a span
--   9 TUNED    2727-w6xp C.1: TILLANDSIAS_ROUTER_TUNINGS_DIR holding the shared
--              fixture (scripts/lua/testdata/router-tunings, the one
--              tuning_store_tests.rs loads): tune_host and tune_project are the
--              loader's pinned layer digest
--  10 EXPIRED  the same tuning past its expires_at: both layers "-"
--  11 FORGED   the verdict record edited (no longer hashes to its id), and a
--              tuning without verdict_id: "-"
--  12 NOTUNE   the env emptied: no tune_host/tune_project key at all
--  13 NOWRITE  after every tuned run the mounted dir holds exactly the files it
--              was given, byte for byte (the router reads, never writes)
--  14 DELEGATE 2724-v2qd: one POST /v1/delegate (role CODE): exactly one
--              router.decision, lane=delegate, role CODE, the resident model,
--              outcome ok, tok_out 7, keys inside the allowlist, every string a
--              token and no task text on the socket; the answer is still served
--  15 DREFUSE  a delegated call refused for an unknown role still emits exactly
--              one span: lane=delegate, outcome fit_fail, model "-"
--
-- Env toggles are pinned per run: every router run is started through `env`
-- with OPENCODE_ROUTER_HOST_PROFILE, OPENCODE_ROUTER_ROLES_FILE,
-- OPENCODE_ROUTER_METRICS_SOCKET, OPENCODE_ROUTER_DECISION_FILE,
-- TILLANDSIAS_ROUTER_TUNINGS_DIR, OPENCODE_ROUTER_MODEL_CODE and
-- OPENCODE_ROUTER_HINTS set or emptied explicitly, so a caller's environment cannot change an arm.
-- node is needed (every arm is live); none: could-not-run. build.sh runs this
-- through the tillandsias-builder toolbox when the host has no node.
-- Usage: tillandsias-plan script run scripts/lua/test-router-decision-span.lua
-- Verdict: ok:router-decision-span:<n> arms | violation:router-decision-span:<n>-failed

local NAME = "router-decision-span"
local fixture = require("common.fixture")
local ROOT = fixture.repo_root()
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (every arm runs the router)") end
local SH = fixture.posix_shell()
local curl = fixture.which and fixture.which("curl") or "curl"

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local ROLES = "images/default/local-models-roles.json"
local roles = json.parse(fs.read(ROLES))
local MODEL = "Qwen3-4B-Instruct-2507-GGUF"
local KEY, FIELDS
for k, f in pairs(((roles.profiles or {})["linux-cuda"] or {}).param_sets or {}) do
    if f.model == MODEL then KEY, FIELDS = k, f end
end
if not KEY then verdict.could_not_run(NAME, ROLES .. " linux-cuda has no param_set for " .. MODEL) end
local NP, CTX = tonumber(FIELDS.np), tonumber(FIELDS.ctx_size)
-- The np=1 twin of the same set: a shared vector at the role map's ctx_size
-- (2875-3w9v: the 4B runs at 32768 now; the 65536 twin stays a vector).
local NP1_ID
for _, v in ipairs(json.parse(fs.read("scripts/lua/testdata/param-set/vectors.json")).vectors or {}) do
    if v.fields.model == MODEL and tonumber(v.fields.np) == 1 and tonumber(v.fields.ctx_size) == CTX
        and tonumber(v.fields.ngl) == tonumber(FIELDS.ngl)  -- 2944-w9ms: ngl too
        and tonumber(v.fields.cache_ram) == tonumber(FIELDS.cache_ram) then NP1_ID = v.id end  -- 2976-aghe: cache_ram too
end
if not NP1_ID then verdict.could_not_run(NAME, "vectors.json has no np=1 vector for " .. MODEL) end

local REL = "target/plan-scratch/router-decision-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

-- A role map whose param_set for MODEL runs --parallel 1, key left as it was.
roles.profiles["linux-cuda"].param_sets[KEY].np = 1
fs.write(REL .. "/roles-np1.json", json.encode(roles))

fs.write(REL .. "/lemonade.mjs", table.concat({
    'import http from "node:http";',
    'const [port] = process.argv.slice(2);',
    'const M = "' .. MODEL .. '";',
    'http.createServer((req, res) => {',
    '  let raw = ""; req.on("data", c => raw += c); req.on("end", () => {',
    '    if (req.url.endsWith("/models")) { res.writeHead(200, { "content-type": "application/json" });',
    '      return res.end(JSON.stringify({ data: [{ id: M, downloaded: true, recipe: "llamacpp", size: 2.4, context_length: 65536, labels: ["chat", "tool-calling"] }] })); }',
    '    if (req.url.endsWith("/health")) { res.writeHead(200, { "content-type": "application/json" });',
    '      return res.end(JSON.stringify({ status: "ok", max_models: { llm: 3 }, all_models_loaded: [{ model_name: M, type: "llm", status: "ready" }] })); }',
    '    // 2765-6kud: an estimate never refuses; arm 8 needs an exact count, so this stub tokenizes (2 chars a token).',
    '    if (req.url.endsWith("/tokenize")) { res.writeHead(200, { "content-type": "application/json" });',
    '      return res.end(JSON.stringify({ count: Math.ceil(JSON.parse(raw).content.length / 2) })); }',
    '    res.writeHead(200, { "content-type": "application/json" });',
    '    res.end(JSON.stringify({ choices: [{ message: { role: "assistant", content: "served" } }], usage: { prompt_tokens: 20, completion_tokens: 7 } }));',
    '  });',
    '}).listen(Number(port), "localhost");',
}, "\n") .. "\n")

-- A stub tray: appends every line it receives, answers ok.
fs.write(REL .. "/tray.mjs", table.concat({
    'import net from "node:net";',
    'import { appendFileSync, writeFileSync } from "node:fs";',
    'const [sock, log] = process.argv.slice(2);',
    'writeFileSync(log, "");',
    'net.createServer(c => { let b = ""; c.on("data", d => { b += d; let i;',
    '  while ((i = b.indexOf("\\n")) >= 0) { appendFileSync(log, b.slice(0, i + 1)); b = b.slice(i + 1); c.write("ok:curated-event\\n"); } });',
    '  c.on("end", () => c.end()); }).listen(sock);',
}, "\n") .. "\n")

local base = 20000 + (time.now_ms() % 15000)
-- 3079-2ykj: on Windows node's local sockets are named pipes, which need a path
-- in the pipe namespace; a ./name.sock listen fails there. Elsewhere the short
-- relative path stays (sun_path, 2793-69kq). Unique per run through `base`.
local WIN = ((proc.run({ argv = { "uname", "-s" }, timeout_ms = 10000 }).stdout or ""):upper():find("MINGW")
    or (proc.run({ argv = { "uname", "-s" }, timeout_ms = 10000 }).stdout or ""):upper():find("MSYS")) ~= nil
local function S(name)
    if WIN then return "\\\\.\\pipe\\tillandsias-router-fixture-" .. tostring(base) .. "-" .. name end
    return "./" .. name .. ".sock"
end
-- The sockets are named RELATIVE to the scratch dir, where the stub tray and the router
-- both run: sun_path holds 107 bytes and node cuts a longer path silently, so from a
-- worktree under target/work every socket of a run became ONE path and all arms after
-- the first read ECONNREFUSED (2793-69kq).
-- run: one stub Lemonade, one stub tray, one router, one request; then wait a
-- moment for the fire-and-forget span to land.
local DRIVER = table.concat({
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; router="$2"; curl="$3"; name="$4"; rp="$5"; lp="$6"; path="$7"; sock="$8"; shift 8',
    'cd "$d" || exit 1',
    'node "$d/lemonade.mjs" "$lp" 2>/dev/null & l=$!',
    'node "$d/tray.mjs" "$sock" "$d/tray-$name.log" 2>/dev/null & t=$!',
    'sleep 0.5',
    'env "$@" OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://localhost:$lp/api/v1" TILLANDSIAS_EXPERT_SERVE_PORT=1 OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" OPENCODE_ROUTER_FORECAST_URL= OPENCODE_ROUTER_EXPERIMENT= node "$router" 2>"$d/$name.err" & r=$!',
    'for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$rp/health" >/dev/null 2>&1 && break; sleep 0.1; done',
    '"$curl" -sS -m 20 -D "$d/$name.hdr" -o "$d/$name.body" -H "content-type: application/json" --data-binary "@$d/$name.req" "http://localhost:$rp$path"',
    'sleep 0.5',
    'kill "$r" "$l" "$t" 2>/dev/null; wait "$r" "$l" "$t" 2>/dev/null; exit 0',
}, "\n") .. "\n"
local function run(name, n, req, envs, path)
    fs.write(REL .. "/" .. name .. ".req", req)
    local argv = { SH, "-s", ABS, ROOT .. "/images/default/opencode-router.mjs", curl, name,
        tostring(base + 2 * n), tostring(base + 2 * n + 1), path or "/v1/chat/completions", S(name) }
    for _, e in ipairs(envs) do argv[#argv + 1] = e end
    proc.run({ argv = argv, stdin = DRIVER, timeout_ms = 120000 })
end
local function rd(n) local ok, s = pcall(fs.read, REL .. "/" .. n); return ok and s or "" end
local function decisions(s)
    local t = {}
    for l in s:gmatch("[^\n]+") do
        local ok, v = pcall(json.parse, l)
        if ok and type(v) == "table" and v.kind == "router.decision" then t[#t + 1] = v end
    end
    return t
end
local function env(sock, file, roles_file, tunings)
    return { "OPENCODE_ROUTER_HOST_PROFILE=linux-cuda", "OPENCODE_ROUTER_ROLES_FILE=" .. (roles_file or ROOT .. "/" .. ROLES),
        "OPENCODE_ROUTER_METRICS_SOCKET=" .. (sock or ""), "OPENCODE_ROUTER_DECISION_FILE=" .. (file or ""),
        "TILLANDSIAS_ROUTER_TUNINGS_DIR=" .. (tunings or ""), "OPENCODE_ROUTER_MODEL_CODE=", "OPENCODE_ROUTER_HINTS=" }
end

local SECRET = "SYNTHETIC-PROMPT-TEXT fix the parser"
local TURN = json.encode({ model = "lemonade-router/fast", stream = false,
    messages = { { role = "user", content = SECRET } } })

run("s", 1, TURN, env(S("s")))
local slog = rd("tray-s.log")
local sd = decisions(slog)
local ev = sd[1] or {}
arm("1 SPAN one router.decision naming model, param_set, ttft, tok_out and outcome ok",
    #sd == 1 and ev.model == MODEL and type(ev.param_set) == "string" and tonumber(ev.ttft) ~= nil
        and tonumber(ev.tok_out) == 7 and ev.outcome == "ok" and ev.lane == "chat",
    "spans=" .. #sd .. " log=" .. slog .. " err=" .. rd("s.err"))
arm("2 TWIN param_set is the role map key; np/ctx are the declared ones",
    ev.param_set == KEY and ev.params_source == "declared" and tonumber(ev.np) == NP
        and tonumber(ev.ctx) == CTX and ev.kv_unified == true,
    "param_set=" .. tostring(ev.param_set) .. " key=" .. KEY)

local ALLOW = {}
for _, k in ipairs({ "v", "kind", "session", "trace", "span", "parent", "harness", "profile", "host_class",
    "lane", "role", "model", "model_digest", "candidates", "rejected_fit", "rejected_busy", "pinned_role",
    "tokens", "budget", "over", "param_set", "params_source", "np", "ctx", "kv_unified", "batch", "ubatch",
    "tune_session", "tune_project", "tune_host", "exp", "arm", "warm", "cold_load_ms",
    "queue_wait", "ttft", "total", "tok_out", "tok_s_x100", "outcome",
    -- 2891-v9mr: the per-turn decision fields (test-router-turn-knobs.lua holds their values)
    "ts_ms", "provider", "model_version", "class", "thinking", "reasoning_budget", "max_tokens", "est_ctx", "seq_limit",
    "tokens_in", "tokens_out", "latency_ms",
    -- 2930-frvk: the turn's agent kind, task id and previous calls (test-router-turn-knobs.lua arm 13 holds their values)
    "agent", "tools_sig", "tools_offered", "conv", "tool_calls", "task_calls", "experts_calls", "tool_names",
    -- 2938-qxq6: prompt-prefix stability (test-router-prefix-stable.lua holds their values)
    "prefix_stable", "prefix_common_bytes",
    -- 2918-gnyp: turns still waiting for the model (test-router-model-slots.lua holds its values)
    "queue_depth",
    "refusal", "fixed_tokens", "bytes_before", "bytes_after" }) do ALLOW[k] = true end
local REQUIRED = { "v", "kind", "session", "trace", "harness", "profile", "lane", "role", "model", "candidates",
    "param_set", "params_source", "total", "outcome" }
local stray = {}
for k in pairs(ev) do if not ALLOW[k] then stray[#stray + 1] = k end end
local missing = {}
for _, k in ipairs(REQUIRED) do if ev[k] == nil then missing[#missing + 1] = k end end
arm("3 KEYS inside the ROUTER_DECISION allowlist, every required field present",
    #sd == 1 and #stray == 0 and #missing == 0,
    "stray=" .. table.concat(stray, ",") .. " missing=" .. table.concat(missing, ","))

local tokens_ok = #sd == 1
for _, v in pairs(ev) do
    if type(v) == "string" and (#v == 0 or #v > 128 or v:find("[^%w%._:/%+%-]")) then tokens_ok = false end
end
arm("4 NOTEXT no prompt text on the socket; every string is a token",
    slog ~= "" and not slog:find("SYNTHETIC", 1, true) and not slog:find("parser", 1, true) and tokens_ok, slog)

run("p", 2, TURN, env(S("p"), nil, ABS .. "/roles-np1.json"))
local pd = decisions(rd("tray-p.log"))
arm("5 PARAM --parallel 1 in the role map gives a new id (the np=1 vector), not the stale key",
    #pd == 1 and pd[1].param_set == NP1_ID and pd[1].param_set ~= KEY and tonumber(pd[1].np) == 1,
    "param_set=" .. tostring(pd[1] and pd[1].param_set) .. " want=" .. NP1_ID .. " err=" .. rd("p.err"))

run("f", 3, TURN, env(nil, ABS .. "/decisions.ndjson"))
local fd = decisions(rd("decisions.ndjson"))
arm("6 FILE no socket: one NDJSON router.decision line in the local file",
    #fd == 1 and fd[1].param_set == KEY and not rd("decisions.ndjson"):find("SYNTHETIC", 1, true),
    "file=" .. rd("decisions.ndjson") .. " err=" .. rd("f.err"))

run("u", 4, TURN, env(nil, nil))
arm("7 UNSET neither set: nothing written, turn still served",
    rd("tray-u.log") == "" and rd("u.body"):find("served", 1, true) ~= nil,
    "log=" .. rd("tray-u.log") .. " body=" .. rd("u.body"))

local BIG = json.encode({ model = "lemonade-router/fast", stream = false,
    messages = { { role = "user", content = string.rep("x ", 120000) } } })
run("x", 5, BIG, env(S("x")))
local xd = decisions(rd("tray-x.log"))
arm("8 FITFAIL a turn no model holds: outcome fit_fail, model -",
    #xd == 1 and xd[1].outcome == "fit_fail" and xd[1].model == "-" and xd[1].param_set == "-",
    "log=" .. rd("tray-x.log") .. " err=" .. rd("x.err"))

-- 2727-w6xp C.1: the durable tunings the tray binds read-only into a forge.
local TFIX = "scripts/lua/testdata/router-tunings"
local expect = json.parse(fs.read(TFIX .. "/expect.json"))
local VID = expect.verdict_id
local HOST_RAW = fs.read(TFIX .. "/host.json")
local VERDICT_RAW = fs.read(TFIX .. "/verdicts/" .. VID .. ".json")
local written = {}
local function tunings(name, host, verdict)
    local d = REL .. "/" .. name
    fs.mkdir(d .. "/verdicts")
    fs.write(d .. "/host.json", host); fs.write(d .. "/project.json", host)
    fs.write(d .. "/verdicts/" .. VID .. ".json", verdict)
    written[#written + 1] = { d, host, verdict }
    return ROOT .. "/" .. d
end
local function tuned(name, n, dir)
    run(name, n, TURN, env(S(name), nil, nil, dir))
    return decisions(rd("tray-" .. name .. ".log"))[1] or {}
end

local tv = tuned("tv", 6, tunings("tun-valid", HOST_RAW, VERDICT_RAW))
arm("9 TUNED a valid host and project tuning give the loader's pinned digest",
    tv.tune_host == expect.host_digest and tv.tune_project == expect.host_digest,
    "tune_host=" .. tostring(tv.tune_host) .. " tune_project=" .. tostring(tv.tune_project)
        .. " want=" .. expect.host_digest .. " err=" .. rd("tv.err"))

local EXPIRED = HOST_RAW:gsub('"expires_at": "2099%-01%-01T00:00:00Z"', '"expires_at": "2020-01-01T00:00:00Z"')
local te = tuned("te", 7, tunings("tun-expired", EXPIRED, VERDICT_RAW))
arm("10 EXPIRED a tuning past its expires_at counts as absent",
    EXPIRED ~= HOST_RAW and te.tune_host == "-" and te.tune_project == "-",
    "tune_host=" .. tostring(te.tune_host) .. " err=" .. rd("te.err"))

local FORGED = VERDICT_RAW:gsub('"diff": %-12%.25', '"diff": -12.5')
local tf = tuned("tf", 8, tunings("tun-forged", HOST_RAW, FORGED))
local NOID = HOST_RAW:gsub('%s*"verdict_id": "[0-9a-f]+",', "")
local tn = tuned("tn", 9, tunings("tun-noid", NOID, VERDICT_RAW))
arm("11 FORGED an edited verdict record, or a tuning without verdict_id, counts as absent",
    FORGED ~= VERDICT_RAW and NOID ~= HOST_RAW and tf.tune_host == "-" and tf.tune_project == "-"
        and tn.tune_host == "-",
    "forged=" .. tostring(tf.tune_host) .. " noid=" .. tostring(tn.tune_host))

arm("12 NOTUNE the env emptied: the span carries no durable layer key",
    #sd == 1 and ev.tune_host == nil and ev.tune_project == nil,
    "tune_host=" .. tostring(ev.tune_host))

local intact, why = #written == 4, "runs=" .. #written
for _, w in ipairs(written) do
    local ls = proc.run({ argv = { "ls", "-A", ROOT .. "/" .. w[1], ROOT .. "/" .. w[1] .. "/verdicts" } })
    local names = {}
    for l in (ls.stdout or ""):gmatch("[^\n]+") do
        if l ~= "" and not l:find(":$") then names[#names + 1] = l end
    end
    table.sort(names)
    local list = table.concat(names, ",")
    local want = table.concat({ VID .. ".json", "host.json", "project.json", "verdicts" }, ",")
    if ls.code ~= 0 or list ~= want or rd(w[1]:sub(#REL + 2) .. "/host.json") ~= w[2]
        or rd(w[1]:sub(#REL + 2) .. "/verdicts/" .. VID .. ".json") ~= w[3] then
        intact, why = false, w[1] .. " holds " .. list
    end
end
arm("13 NOWRITE the tunings dir holds exactly what it was given after every run", intact, why)

-- 2724-v2qd: the /v1/delegate path. The CODE role is pinned to the stub's
-- resident model (a later `env` assignment wins over env()'s emptied one); no
-- excerpt ids, so no expert-serve is needed.
local DSECRET = "SYNTHETIC-DELEGATE-TASK refactor the lexer"
local function delegated(name, n, role)
    local e = env(S(name))
    e[#e + 1] = "OPENCODE_ROUTER_MODEL_CODE=" .. MODEL
    run(name, n, json.encode({ role = role, task = DSECRET, max_output_tokens = 64 }), e, "/v1/delegate")
    local log = rd("tray-" .. name .. ".log")
    return decisions(log), log
end
local dd, dlog = delegated("dl", 10, "CODE")
local de = dd[1] or {}
local dstray, dtok = {}, #dd == 1
for k, v in pairs(de) do
    if not ALLOW[k] then dstray[#dstray + 1] = k end
    if type(v) == "string" and (#v == 0 or #v > 128 or v:find("[^%w%._:/%+%-]")) then dtok = false end
end
arm("14 DELEGATE one /v1/delegate call: one router.decision, lane=delegate, allowlisted, no text",
    #dd == 1 and de.lane == "delegate" and de.role == "CODE" and de.model == MODEL and de.outcome == "ok"
        and tonumber(de.tok_out) == 7 and #dstray == 0 and dtok
        and not dlog:find("SYNTHETIC", 1, true) and not dlog:find("lexer", 1, true)
        and rd("dl.body"):find("served", 1, true) ~= nil,
    "spans=" .. #dd .. " stray=" .. table.concat(dstray, ",") .. " log=" .. dlog .. " err=" .. rd("dl.err"))
local rd2, rlog = delegated("dr", 11, "NOPE")
arm("15 DREFUSE a refused delegated call (unknown role) still emits exactly one span, outcome fit_fail",
    #rd2 == 1 and rd2[1].lane == "delegate" and rd2[1].outcome == "fit_fail" and rd2[1].model == "-",
    "spans=" .. #rd2 .. " log=" .. rlog .. " err=" .. rd("dr.err"))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
