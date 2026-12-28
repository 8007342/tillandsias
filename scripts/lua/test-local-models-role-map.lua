#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2574-lmrc, order:2587-rbsy, order:2656-qc8s, spec:inference-policy-router
--
-- test-local-models-role-map.lua — the Local Models router (operator direction
-- 2026-12-04): a per-host role map as DATA, an NPU router on Windows, the big
-- Qwen models for heavy turns, small delegators, subagents, bounded residency,
-- busy back-off, and a hook for the tray's load forecast. Live arms run
-- images/default/opencode-router.mjs under node against a fake Lemonade.
--   1 DATA       images/default/local-models-roles.json: windows ROUTER starts
--                with an FLM (NPU) model, no profile's ROUTER is gpt-oss, linux
--                max_resident <= 3 with CODE unset, preload within max_resident
--   2 PROFILE    live, windows: the judge is qwen3-it-4b-FLM and a CODE turn
--                goes to Qwen3.6-35B-A3B-MTP-GGUF
--   3 NO-FLM     live, windows, no FLM listed: the judge falls back to
--                Qwen3-4B-Instruct-2507-GGUF (never gpt-oss)
--   4 BUSY       live: two 503 busy replies with retry_after, then success: the
--                router waits and returns the model's answer
--   5 BUSY-CAP   live: always busy: after 1 + 4 tries the answer says
--                "resource busy, try again" as a retryable 503 + Retry-After
--                (2865-85zs); no /load; /v1/route stays local
--   6 RESIDENT   live, linux: 3 models loaded and the CODE override not loaded:
--                the router picks a loaded model instead of evicting one
--   7 FORECAST   live: a forecast hook answering admit:false makes the router
--                answer busy without calling the model (hook for the tray's load forecast)
--   8 SUBAGENTS  the overlay has lemon-delegate and lemon-coder on role-pinned
--                router models; lemon-* may task only lemon-*; depth 3
--   9 WIRED      opencode_router_start passes the host profile; the image
--                ships the role map beside the router
--  10 POOL-FULL  live (2587-rbsy): a fake lemond that, like the real one,
--                ALWAYS answers 200 and evicts silently; /health reports the
--                llm pool full (3 of max_models.llm 3) and the embedding pool
--                empty. The router answers busy and sends no request that
--                would load a model (no judge call, no chat call, no eviction):
--                the empty slot in the other pool does not count
--  11 POOL-FREE  live (2587-rbsy): one free llm slot: the target is sent and
--                served, nothing evicted
--  12 UNLIMITED  live (2587-rbsy): the 2026.48.3 shape, every max_models -1
--                (unlimited): the role map's max_resident bounds the pool
--  13 EMPTIED    live (2587-rbsy): /health empties after a failed load; the
--                router does not read that as free capacity
--  14 DOWNSIZED  live (2690-4e6h): Lemonade 2026.50.7's "downsized" status is
--                loaded and serving; "loading" is still in flight. Judged on the
--                caller, a fake big-GPU and a tiny host: one verdict (2919-pccf)
--  15 PLACEMENT  static (2656-qc8s, 2945-5zut): the role map's placement block
--                orders N, NF, I, G, C (Intel NPU, AMD NPU, iGPU, GPU, CPU);
--                each NPU row is one of the two accepted token/engine pairs
--                (npu:intel:openvino on openvino, npu:amd:flm on flm) and names
--                no model to pull (the router owns load and pull). Negative
--                controls on in-memory copies (order swapped, N on the AMD
--                token, NF on the Intel token, NF on openvino, N on llama.cpp,
--                N or NF pinning a model) must each be refused.
--  The fake's /health is the real 2026.48.3 entry shape (model_name, type,
--  slot_pool, is_busy, is_streaming, pinned, status, backend_url).
-- Red before 2574-lmrc; arms 10-11 red before 2587-rbsy. Without node the live arms
-- are not run and the verdict is could-not-run naming node (2611-m2w7), never ok.
--
-- Usage: tillandsias-plan script run scripts/lua/test-local-models-role-map.lua
-- Verdict: ok:local-models-role-map:<n> arms | violation:local-models-role-map:<n>-failed
--          | could-not-run:local-models-role-map:node is not on this host's PATH ...

local NAME = "local-models-role-map"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local SH = require("common.fixture").posix_shell()
local ROUTER = ROOT .. "/images/default/opencode-router.mjs"
local REL = "target/plan-scratch/local-models-role-map-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
local passed, failed, skipped = 0, {}, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or "" end
local function pj(s) local ok, v = pcall(json.parse, s); return (ok and type(v) == "table") and v or {} end

-- 1 data
local map = pj(rd("images/default/local-models-roles.json"))
local P = map.profiles or {}
local win, lin = P.windows or {}, P.linux or {}
local function list(p, r) return ((p.roles or {})[r]) or {} end
local bad1 = {}
if not tostring(list(win, "ROUTER")[1] or ""):match("%-FLM$") then bad1[#bad1 + 1] = "windows ROUTER[1] not FLM" end
for pname, p in pairs(P) do
    for _, id in ipairs(list(p, "ROUTER")) do
        if tostring(id):lower():find("gpt%-oss") then bad1[#bad1 + 1] = pname .. " ROUTER has gpt-oss" end
    end
    if #(p.preload or {}) > (tonumber(p.max_resident) or 0) then bad1[#bad1 + 1] = pname .. " preload > max_resident" end
end
if not (tonumber(lin.max_resident) and tonumber(lin.max_resident) <= 3) then bad1[#bad1 + 1] = "linux max_resident" end
if #list(lin, "CODE") ~= 0 then bad1[#bad1 + 1] = "linux CODE set" end
if list(lin, "ROUTER")[1] ~= "Qwen3-4B-Instruct-2507-GGUF" then bad1[#bad1 + 1] = "linux ROUTER" end
if list(win, "CODE")[1] ~= "Qwen3.6-35B-A3B-MTP-GGUF" then bad1[#bad1 + 1] = "windows CODE" end
arm("1 DATA per-host role map: NPU router on windows, no gpt-oss router, linux <= 3 resident", not table.is_empty(P) and #bad1 == 0,
    table.concat(bad1, ", "))

-- 8 subagents (static)
local oc = pj(rd("images/default/config-overlay/opencode/config.json"))
local ag = oc.agent or {}
local prov = (((oc.provider or {})["lemonade-router"] or {}).models) or {}
local function only_lemon(a)
    local t = ((a or {}).permission or {}).task or {}
    if t["*"] ~= "deny" or t["lemon-*"] ~= "allow" then return false end
    for k, v in pairs(t) do if k ~= "*" and k ~= "lemon-*" and v == "allow" then return false end end
    return true
end
local d, c, r = ag["lemon-delegate"] or {}, ag["lemon-coder"] or {}, ag["Router LemonadeLocal"] or {}
arm("8 SUBAGENTS lemon-delegate and lemon-coder on role-pinned models; lemon-* task only lemon-*; depth 3",
    d.model == "lemonade-router/delegate" and d.mode == "subagent" and only_lemon(d)
        and c.model == "lemonade-router/code" and c.mode == "subagent" and only_lemon(c)
        and only_lemon(r) and only_lemon(ag["lemon-router"]) and oc.subagent_depth == 3
        and prov.delegate ~= nil and prov.code ~= nil,
    json.encode({ d = d, c = c, r = r.permission, prov = prov }))

-- 9 wired
local lib = rd("images/default/lib-local-models.sh")
local cf = rd("images/default/Containerfile")
arm("9 WIRED the router start passes the host profile; the image ships the role map",
    lib:find("OPENCODE_ROUTER_HOST_PROFILE", 1, true) ~= nil
        and cf:find("local-models-roles.json /usr/local/lib/tillandsias/local-models-roles.json", 1, true) ~= nil,
    "lib/Containerfile")

-- 15 placement (static, 2656-qc8s)
local function placement_problems(m)
    local pb = (m or {}).placement or {}
    local rows, probs = pb.rows or {}, {}
    if table.concat(pb.order or {}, ",") ~= "N,NF,I,G,C" then probs[#probs + 1] = "order is not N,NF,I,G,C" end
    -- The two accepted token/engine pairs; a row is right only on its own.
    local want = { N = { "npu:intel:openvino", "openvino" }, NF = { "npu:amd:flm", "flm" } }
    for _, id in ipairs({ "N", "NF" }) do
        local n = rows[id] or {}
        if n.device ~= "npu" then probs[#probs + 1] = id .. " device is not npu" end
        if n.requires ~= want[id][1] or n.engine ~= want[id][2] then
            probs[#probs + 1] = id .. " pairs " .. tostring(n.requires) .. " with " .. tostring(n.engine)
        end
        if n.models ~= nil or n.preload ~= nil or n.pull ~= nil then probs[#probs + 1] = id .. " names a model to load or pull" end
    end
    for _, id in ipairs({ "I", "G", "C" }) do
        if not (rows[id] or {}).requires then probs[#probs + 1] = id .. " has no requires" end
    end
    return probs
end
local pctl = {
    { "order swapped", function(m) m.placement.order = { "I", "N", "G", "C" } end },
    { "N on the AMD token", function(m) m.placement.rows.N.requires = "npu:amd:flm" end },
    { "NF on the Intel token", function(m) m.placement.rows.NF.requires = "npu:intel:openvino" end },
    { "NF on openvino", function(m) m.placement.rows.NF.engine = "openvino" end },
    { "N on llama.cpp", function(m) m.placement.rows.N.engine = "llamacpp" end },
    { "N pins a model", function(m) m.placement.rows.N.models = { "Some-OV-Model" } end },
    { "NF pins a model", function(m) m.placement.rows.NF.models = { "qwen3-it-4b-FLM" } end },
}
local pmissed = {}
for _, c in ipairs(pctl) do
    local m = pj(rd("images/default/local-models-roles.json"))
    if m.placement and m.placement.rows and m.placement.rows.N and m.placement.rows.NF then c[2](m) end
    if #placement_problems(m) == 0 then pmissed[#pmissed + 1] = c[1] end
end
local pprobs = placement_problems(map)
arm("15 PLACEMENT order N,NF,I,G,C; N on npu:intel:openvino/openvino, NF on npu:amd:flm/flm, neither pulls; 7 negative controls refused",
    #pprobs == 0 and #pmissed == 0,
    table.concat(pprobs, ", ") .. (#pmissed > 0 and (" controls not caught: " .. table.concat(pmissed, ", ")) or ""))

-- live arms
-- A missing router is the tree's fault (FAIL). A missing node is the host's
-- (2611-m2w7: lenovinha's release tier read "ok:...:3 arms (skipped: ...)",
-- which the arm-count pin then failed as if the router had regressed). The
-- live arms are never counted as passed without node: the run stops as
-- could-not-run, naming node, after the static arms have been judged.
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 10000 })
local src = rd("images/default/opencode-router.mjs")
local LIVE = { "2 PROFILE", "3 NO-FLM", "4 BUSY", "5 BUSY-CAP", "6 RESIDENT", "7 FORECAST", "10 POOL-FULL", "11 POOL-FREE", "12 UNLIMITED", "13 EMPTIED", "14 DOWNSIZED" }
if src == "" then
    for _, n in ipairs(LIVE) do arm(n, false, "images/default/opencode-router.mjs is missing or unreadable") end
elseif node.code ~= 0 then
    for _, n in ipairs(LIVE) do skipped[#skipped + 1] = n end
else
    fs.mkdir(REL)
    fs.write(REL .. "/fake.mjs", table.concat({
        'import http from "node:http";',
        'import { writeFileSync, renameSync } from "node:fs";',
        'const all = (process.env.FAKE_MODELS || "").split(",").filter(Boolean);',
        'const loaded = (process.env.FAKE_LOADED || "").split(",").filter(Boolean).map(s => s.split(":"));',
        'const maxModels = process.env.FAKE_MAX ? Object.fromEntries(process.env.FAKE_MAX.split("/").map(kv => kv.split("=")).map(([k, v]) => [k, Number(v)])) : undefined;',
        'const typeOf = id => /Embedding/.test(id) ? "embedding" : "llm";',
        '// FAKE_STATUS=id=status,...: a loaded model whose status is not ready (2690-4e6h).',
        'const statusOf = Object.fromEntries((process.env.FAKE_STATUS || "").split(",").filter(Boolean).map(kv => kv.split("=")));',
        'const isLoaded = id => loaded.some(([l]) => l === id);',
        '// Like lemond 2026.48.3: a request for a model that is not loaded, into a full pool, evicts silently.',
        'const evicts = id => maxModels && !isLoaded(id) && loaded.filter(([l, t]) => (t || typeOf(l)) === typeOf(id)).length >= (maxModels[typeOf(id)] > 0 ? maxModels[typeOf(id)] : Infinity);',
        'const busy = process.env.FAKE_BUSY || "0";',
        'let health = 0;',
        'const stats = { chat: 0, judge: 0, evict: 0, load: 0, models: 0, forecast: 0 };',
        'const m = id => ({ id, downloaded: true, recipe: /FLM$/.test(id) ? "flm" : "llamacpp", size: 4, labels: typeOf(id) === "embedding" ? ["embeddings"] : ["chat", "tool-calling"] });',
        'http.createServer(async (req, res) => {',
        '  let raw = ""; for await (const p of req) raw += p;',
        '  const json = (s, o, h = {}) => { res.writeHead(s, { "content-type": "application/json", ...h }); res.end(JSON.stringify(o)); };',
        '  if (req.url === "/__stats") return json(200, stats);',
        '  if (req.url.startsWith("/forecast")) { stats.forecast++; return json(200, { admit: false, reason: "fake forecast says no room" }); }',
        '  if (req.url.endsWith("/load") || req.url.endsWith("/unload")) { stats.load++; return json(200, {}); }',
        '  if (req.url.endsWith("/health")) { health++; const now = process.env.FAKE_DROP && health > 1 ? [] : loaded;',
        '    return json(200, { status: "ok", max_models: maxModels, all_models_loaded: now.map(([model_name, type]) => ({ model_name, type: type || typeOf(model_name),',
        '      slot_pool: "standard/" + (type || typeOf(model_name)), is_busy: false, is_streaming: false, pinned: false, status: statusOf[model_name] || "ready",',
        '      backend_url: "http://localhost:8001/v1" })) }); }',
        '  if (req.url.endsWith("/models")) { stats.models++; return json(200, { data: all.map(m) }); }',
        '  const b = JSON.parse(raw || "{}");',
        '  if (evicts(b.model)) stats.evict++;',
        '  if (b.max_tokens === 8) stats.judge++;',
        '  if (b.max_tokens === 8) return json(200, { choices: [{ message: { role: "assistant", content: "CODE" } }] });',
        '  stats.chat++;',
        '  if (busy === "always" || stats.chat <= Number(busy)) return json(503, { error: { message: "model busy", type: "busy" }, retry_after: 1 }, { "retry-after": "1" });',
        '  json(200, { choices: [{ message: { role: "assistant", content: "served-by:" + b.model } }] });',
        '}).listen(0, "localhost", function () {',
        '  // 2919-pccf: an OS-assigned port, published (atomically) only once listening.',
        '  const f = process.env.FAKE_PORT_FILE; writeFileSync(f + ".t", String(this.address().port)); renameSync(f + ".t", f);',
        '});',
    }, "\n") .. "\n")
    -- 2919-pccf: hermetic. The router sees ONLY what an arm passes: env -i drops
    -- every inherited OPENCODE_ROUTER_* / TILLANDSIAS_* / TMPDIR (a host's own
    -- router env, its /tmp/opencode-router-cloud.txt, its tunings dir), HOME and
    -- TMPDIR are the call's scratch. No guessed ports: the fake takes a port the
    -- OS hands it and the router starts only once the fake answers; a router
    -- port lost to another listener is retried on a fresh one. "@FAKE@" in an
    -- arm's env names the fake's base URL.
    fs.write(REL .. "/run.sh", [==[#!/usr/bin/env bash
router="$1"; fake="$2"; dir="$3"; path="$4"; body="$5"; shift 5
mkdir -p "$dir/home" "$dir/tmp"
base=(env -i PATH="$PATH" HOME="$dir/home" TMPDIR="$dir/tmp" LANG=C.UTF-8 OPENCODE_ROUTER_CLOUD_FILE="$dir/cloud.txt")
"${base[@]}" "$@" FAKE_PORT_FILE="$dir/fport" node "$fake" 2>"$dir/fake.err" & fpid=$!
fport=""; for i in $(seq 1 300); do [ -s "$dir/fport" ] && fport=$(cat "$dir/fport") && break; sleep 0.1; done
envs=(); for e in "$@"; do envs+=("${e//@FAKE@/http://localhost:$fport}"); done
rpid=""; rport=""
for try in 1 2 3 4 5; do
  rport=$(node -e 'const s=require("net").createServer().listen(0,"localhost",()=>{console.log(s.address().port);s.close()})')
  : >"$dir/router.err"
  "${base[@]}" "${envs[@]}" OPENCODE_ROUTER_PORT="$rport" TILLANDSIAS_LEMONADE_URL="http://localhost:$fport/api/v1" OPENCODE_ROUTER_BACKOFF_UNIT_MS=20 node "$router" 2>"$dir/router.err" & rpid=$!
  up=""; for i in $(seq 1 300); do kill -0 "$rpid" 2>/dev/null || break; curl -fsS -m 1 "http://localhost:$rport/health" >/dev/null 2>&1 && up=1 && break; sleep 0.1; done
  if [ -n "$up" ] && ! grep -q "EADDRINUSE" "$dir/router.err"; then break; fi
  kill "$rpid" 2>/dev/null; wait "$rpid" 2>/dev/null; rpid=""
done
curl -sS -m 30 -D - -H "content-type: application/json" -d "$body" "http://localhost:$rport$path" | tr -d "\r"
echo; echo "STATS:$(curl -sS -m 3 "http://localhost:$fport/__stats")"
kill "$fpid" $rpid 2>/dev/null; wait 2>/dev/null; exit 0
]==])
    local CODE_TURN = '{"model":"auto","messages":[{"role":"user","content":"write a function"}]}'
    local calls = 0
    local function live(n, path, body, envs, outer)
        calls = calls + 1
        local argv = { SH, ABS .. "/run.sh", ROUTER, ABS .. "/fake.mjs", ABS .. "/c" .. n .. "-" .. calls, path, body }
        for _, e in ipairs(envs or {}) do argv[#argv + 1] = e end
        local res = proc.run({ argv = argv, env = outer, timeout_ms = 120000 })
        local o = res.stdout or ""
        local low = o:lower()
        return low:match("x%-local%-route%-model: ([^\n]*)") or "", low:match("x%-local%-route%-judge: ([^\n]*)") or "",
            o, pj(o:match("STATS:([^\n]*)") or "")
    end
    local WIN = "qwen3-it-4b-FLM,gemma4-it-e4b-FLM,Qwen3-4B-Instruct-2507-GGUF,Qwen4-35B-A3B-GGUF,Qwen3.6-35B-A3B-MTP-GGUF,gpt-oss-20b-mxfp4-GGUF,Qwen3.5-4B-MTP-GGUF"
    local m2, j2, o2 = live(1, "/v1/chat/completions", CODE_TURN, { "OPENCODE_ROUTER_HOST_PROFILE=windows", "FAKE_MODELS=" .. WIN })
    arm("2 PROFILE windows: NPU judge qwen3-it-4b-FLM, CODE -> Qwen3.6-35B-A3B-MTP-GGUF",
        j2 == "qwen3-it-4b-flm" and m2 == "qwen3.6-35b-a3b-mtp-gguf", "j=" .. j2 .. " m=" .. m2 .. " " .. o2)
    local _, j3, o3 = live(2, "/v1/chat/completions", CODE_TURN, { "OPENCODE_ROUTER_HOST_PROFILE=windows",
        "FAKE_MODELS=Qwen3-4B-Instruct-2507-GGUF,Qwen3.6-35B-A3B-MTP-GGUF,gpt-oss-20b-mxfp4-GGUF" })
    arm("3 NO-FLM windows without an FLM model: judge Qwen3-4B-Instruct-2507-GGUF", j3 == "qwen3-4b-instruct-2507-gguf", "j=" .. j3 .. " " .. o3)
    local m4, _, o4, s4 = live(3, "/v1/chat/completions", CODE_TURN, { "OPENCODE_ROUTER_HOST_PROFILE=windows", "FAKE_MODELS=" .. WIN, "FAKE_BUSY=2" })
    arm("4 BUSY two busy replies then success: the router backs off and returns the answer",
        o4:find("served-by:Qwen3.6-35B-A3B-MTP-GGUF", 1, true) ~= nil and s4.chat == 3, "chat=" .. tostring(s4.chat) .. " " .. o4)
    local _, _, o5, s5 = live(4, "/v1/chat/completions", CODE_TURN, { "OPENCODE_ROUTER_HOST_PROFILE=windows", "FAKE_MODELS=" .. WIN, "FAKE_BUSY=always" })
    local _, _, o5b = live(5, "/v1/route", CODE_TURN, { "OPENCODE_ROUTER_HOST_PROFILE=windows", "FAKE_MODELS=" .. WIN, "FAKE_BUSY=always" })
    arm("5 BUSY-CAP always busy: 1+4 tries, a resource-busy answer, no /load, /v1/route stays local",
        o5:find("resource busy, try again in a minute, and wait longer each time", 1, true) ~= nil and o5:find("HTTP/1.1 503", 1, true) ~= nil and o5:lower():find("retry-after", 1, true) ~= nil
            and s5.chat == 5 and s5.load == 0 and o5b:find('"target":"local"', 1, true) ~= nil,
        "chat=" .. tostring(s5.chat) .. " load=" .. tostring(s5.load) .. " " .. o5 .. " ROUTE " .. o5b)
    local m6, _, o6 = live(6, "/v1/chat/completions", CODE_TURN, { "OPENCODE_ROUTER_HOST_PROFILE=linux",
        "OPENCODE_ROUTER_MODEL_CODE=Big-Coder-GGUF",
        "FAKE_MODELS=Qwen3-4B-Instruct-2507-GGUF,Big-Coder-GGUF,Mid-Coder-GGUF,Qwen3-Embedding-0.6B-GGUF",
        "FAKE_LOADED=Qwen3-Embedding-0.6B-GGUF:embedding,Qwen3-4B-Instruct-2507-GGUF:llm,Mid-Coder-GGUF:llm,Other-LLM-GGUF:llm",
        "FAKE_MAX=llm=3/embedding=1" })
    arm("6 RESIDENT linux, 3 loaded, CODE override not loaded: a loaded model serves, none evicted",
        m6 ~= "" and m6 ~= "big-coder-gguf" and (m6 == "mid-coder-gguf" or m6 == "qwen3-4b-instruct-2507-gguf"), "m=" .. m6 .. " " .. o6)
    local _, _, o7, s7 = live(7, "/v1/chat/completions", CODE_TURN, { "OPENCODE_ROUTER_HOST_PROFILE=windows", "FAKE_MODELS=" .. WIN,
        "OPENCODE_ROUTER_FORECAST_URL=@FAKE@/forecast" })
    arm("7 FORECAST a forecast hook that refuses makes the answer busy, with no model call (the tray's load forecast hook)",
        o7:find("resource busy, try again", 1, true) ~= nil and s7.chat == 0 and (s7.forecast or 0) >= 1
            and src:find("OPENCODE_ROUTER_FORECAST_URL", 1, true) ~= nil,
        "chat=" .. tostring(s7.chat) .. " forecast=" .. tostring(s7.forecast) .. " " .. o7)
    -- 10/11: per-pool residency (2587-rbsy). Loaded llm models are not chat-listed,
    -- so no loaded model can stand in: the only choices are busy or evict.
    local POOL = { "OPENCODE_ROUTER_HOST_PROFILE=windows", "FAKE_MODELS=" .. WIN .. ",Qwen3-Embedding-0.6B-GGUF",
        "FAKE_MAX=llm=3/embedding=3" }
    local function with(t, extra) local r = {} for _, v in ipairs(t) do r[#r + 1] = v end r[#r + 1] = extra return r end
    local _, _, o10, s10 = live(8, "/v1/chat/completions", CODE_TURN,
        with(POOL, "FAKE_LOADED=Busy-A-GGUF:llm,Busy-B-GGUF:llm,Busy-C-GGUF:llm"))
    arm("10 POOL-FULL llm pool full (embedding pool empty), lemond never busy: busy answer, no judge/chat call, no eviction",
        o10:find("resource busy, try again", 1, true) ~= nil and o10:find("HTTP/1.1 503", 1, true) ~= nil and o10:lower():find("retry-after", 1, true) ~= nil
            and s10.chat == 0 and s10.judge == 0 and s10.evict == 0 and s10.load == 0,
        "chat=" .. tostring(s10.chat) .. " judge=" .. tostring(s10.judge) .. " evict=" .. tostring(s10.evict) .. " " .. o10)
    local m11, _, o11, s11 = live(9, "/v1/chat/completions", CODE_TURN,
        with(POOL, "FAKE_LOADED=Busy-A-GGUF:llm,Busy-B-GGUF:llm"))
    arm("11 POOL-FREE one free llm slot: the CODE pick is sent and served, nothing evicted",
        m11 == "qwen3.6-35b-a3b-mtp-gguf" and s11.chat == 1 and s11.evict == 0,
        "m=" .. m11 .. " chat=" .. tostring(s11.chat) .. " evict=" .. tostring(s11.evict) .. " " .. o11)
    -- 12: the doris shape, every pool -1 (unlimited): the role map's max_resident
    -- (windows 5) bounds the llm pool; -1 is never read as zero.
    local UNL = "FAKE_MAX=classification=-1/embedding=-1/image=-1/llm=-1/reranking=-1/transcription=-1/tts=-1"
    local W12 = { "OPENCODE_ROUTER_HOST_PROFILE=windows", "FAKE_MODELS=" .. WIN, UNL }
    local _, _, o12, s12 = live(10, "/v1/chat/completions", CODE_TURN,
        with(W12, "FAKE_LOADED=Busy-A-GGUF:llm,Busy-B-GGUF:llm,Busy-C-GGUF:llm,Busy-D-GGUF:llm,Busy-E-GGUF:llm"))
    local m12b, _, o12b, s12b = live(11, "/v1/chat/completions", CODE_TURN,
        with(W12, "FAKE_LOADED=Busy-A-GGUF:llm,Busy-B-GGUF:llm,Busy-C-GGUF:llm,Qwen3-Embedding-0.6B-GGUF:embedding"))
    arm("12 UNLIMITED max_models all -1: max_resident 5 bounds llm (5 loaded: busy, no call); 3 loaded: sent",
        o12:find("resource busy, try again", 1, true) ~= nil and s12.chat == 0 and s12.judge == 0
            and m12b == "qwen3.6-35b-a3b-mtp-gguf" and s12b.chat == 1,
        "chat=" .. tostring(s12.chat) .. " judge=" .. tostring(s12.judge) .. " m=" .. m12b .. " " .. o12 .. o12b)
    -- 13: a failed load empties all_models_loaded; the empty list right after a
    -- full one is not free capacity (busy, no call).
    local _, _, o13, s13 = live(12, "/v1/chat/completions", CODE_TURN,
        with(with(POOL, "FAKE_LOADED=Busy-A-GGUF:llm,Busy-B-GGUF:llm,Busy-C-GGUF:llm"), "FAKE_DROP=1"))
    arm("13 EMPTIED an empty all_models_loaded right after a full one (failed load) is not free capacity",
        o13:find("resource busy, try again", 1, true) ~= nil and s13.chat == 0 and s13.judge == 0,
        "chat=" .. tostring(s13.chat) .. " judge=" .. tostring(s13.judge) .. " " .. o13)
    -- 14 (2690-4e6h): Lemonade 2026.50.7 marks an idle loaded model
    -- "downsized" (still loaded, still serves). A full llm pool whose CODE
    -- model is loaded-but-downsized is served by it, not answered busy; a
    -- "loading" one is still a load in flight (busy).
    local FULLD = "FAKE_LOADED=Qwen3.6-35B-A3B-MTP-GGUF:llm,Busy-A-GGUF:llm,Busy-B-GGUF:llm"
    -- 2919-pccf: arm 14 went red twice on macuahuitl's land queue (A5000 24 GB,
    -- a live lemond at inference:13305) on a tree green elsewhere. Its verdict
    -- must not depend on the host, so it is judged under three hosts: the
    -- caller's own env, a BIG host (a fake nvidia-smi reporting 24 GB first on
    -- PATH, a live-looking lemond URL, the caller's router env leaking a CODE
    -- override, relay transport, a forecast hook, a slow back-off and a /tmp
    -- cloud list) and a TINY host (a fake 1 GB nvidia-smi, a 512-token budget).
    -- Each host must reach the same, unweakened verdict.
    fs.mkdir(REL .. "/hosts/big/bin"); fs.mkdir(REL .. "/hosts/tiny/bin")
    local function fakegpu(h, mib)
        fs.write(REL .. "/hosts/" .. h .. "/bin/nvidia-smi", "#!/bin/sh\necho 'NVIDIA RTX A5000, " .. mib .. " MiB, " .. mib .. " MiB'\n")
        proc.run({ argv = { "chmod", "+x", ABS .. "/hosts/" .. h .. "/bin/nvidia-smi" } })
    end
    fakegpu("big", 24564); fakegpu("tiny", 1024)
    fs.write(REL .. "/hosts/big/opencode-router-cloud.txt", "openai/gpt-9-sol opencode/big-pickle\n")
    local PATH0 = env.get("PATH") or "/usr/bin:/bin"
    local HOSTS = {
        { "caller", nil },
        { "big", { PATH = ABS .. "/hosts/big/bin:" .. PATH0, TMPDIR = ABS .. "/hosts/big",
            TILLANDSIAS_LEMONADE_URL = "http://inference:13305/api/v1", TILLANDSIAS_LEMONADE_TRANSPORT = "relay",
            OPENCODE_ROUTER_MODEL_CODE = "gpt-oss-20b-mxfp4-GGUF", OPENCODE_ROUTER_HOST_PROFILE = "linux",
            OPENCODE_ROUTER_FORECAST_URL = "http://localhost:9/forecast", OPENCODE_ROUTER_BACKOFF_UNIT_MS = "1000",
            OPENCODE_ROUTER_ROLES_FILE = ABS .. "/hosts/big/missing.json", TILLANDSIAS_ROUTER_TUNINGS_DIR = ABS .. "/hosts/big" } },
        { "tiny", { PATH = ABS .. "/hosts/tiny/bin:" .. PATH0, OPENCODE_ROUTER_CONTEXT_BUDGET = "512" } },
    }
    local verdicts, got14 = {}, {}
    for _, h in ipairs(HOSTS) do
        local m14, _, o14, s14 = live(13, "/v1/chat/completions", CODE_TURN,
            with(with(POOL, FULLD), "FAKE_STATUS=Qwen3.6-35B-A3B-MTP-GGUF=downsized"), h[2])
        local _, _, o14b, s14b = live(14, "/v1/chat/completions", CODE_TURN,
            with(with(POOL, FULLD), "FAKE_STATUS=Qwen3.6-35B-A3B-MTP-GGUF=loading"), h[2])
        local ok = m14 == "qwen3.6-35b-a3b-mtp-gguf" and s14.chat == 1 and s14.evict == 0
            and o14b:find("resource busy, try again", 1, true) ~= nil and s14b.chat == 0
        verdicts[#verdicts + 1] = h[1] .. "=" .. (ok and "ok" or "red")
        if not ok then got14[#got14 + 1] = h[1] .. ": m=" .. m14 .. " chat=" .. tostring(s14.chat) .. " evict=" .. tostring(s14.evict) .. " | " .. o14 .. " | " .. o14b end
    end
    arm("14 DOWNSIZED a loaded-but-downsized role model serves (no busy, no evict); a loading one is still busy; the same on a caller, a big-GPU and a tiny host",
        #got14 == 0, table.concat(verdicts, " ") .. " " .. table.concat(got14, " || "))
    proc.run({ argv = { "rm", "-rf", ABS } })
end

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
if #skipped > 0 then
    verdict.could_not_run(NAME, "node is not on this host's PATH; the live arms (" .. table.concat(skipped, ", ")
        .. ") run the router under node. Install node (any LTS) on the host, or run where it is")
end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
