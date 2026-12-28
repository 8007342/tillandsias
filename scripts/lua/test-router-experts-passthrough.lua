#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2679-ssp7, spec:inference-policy-router
--
-- test-router-experts-passthrough.lua — the forge router (opencode-router.mjs)
-- offers the Local Experts as models and hands their turns to expert-serve
-- (the grounded loopback endpoint, localhost:11436) untouched. Lane W2 of
-- openspec/changes/hybrid-cloud-frontier-local-experts.
--   1 MODELS     GET /v1/models lists tillandsias-experts/{all,spec,code,
--                methodology,cheatsheet,retrieve} beside the existing router ids
--   2 FORWARD    POST /v1/chat/completions on tillandsias-experts/spec reaches
--                expert-serve with model "spec" and the rest of the body as sent;
--                the status, content type and body come back byte for byte
--   3 STREAM     a stream:true turn comes back as expert-serve's event stream,
--                byte for byte, under text/event-stream
--   4 STATUS     an expert-serve error status (404 on an id it does not serve)
--                is passed through, not rewritten into a router answer
--   5 DOWN       with expert-serve unreachable the router answers 502 naming
--                expert-serve and its port; it never falls back to Lemonade or
--                the cloud pick
--   6 NOLEMONADE an experts turn never touches Lemonade (a Lemonade stub that
--                counts requests sees zero)
--   7 REFUSAL    expert-serve's coverage refusal (HTTP 200, content "unsupported: ...",
--                tillandsias_envelope.confidence "unsupported") comes back byte for
--                byte; the shape is doris's live answer of 2026-12-07, so a harness
--                reads the refusal itself, never a router rewrite of it
-- Live arms need node on PATH; without it they are skipped and named.
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-experts-passthrough.lua
-- Verdict: ok:router-experts-passthrough:<n> arms | violation:router-experts-passthrough:<n>-failed

local NAME = "router-experts-passthrough"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local fixture = require("common.fixture")

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local ROUTER = "images/default/opencode-router.mjs"
local okr, src = pcall(fs.read, ROUTER)
if not okr or not src or src == "" then verdict.could_not_run(NAME, ROUTER .. " unreadable") end
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (every arm is live)") end
local curl = fixture.which and fixture.which("curl") or "curl"

local REL = "target/plan-scratch/router-experts-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local REFUSAL = '{"id":"chatcmpl-0","object":"chat.completion","model":"methodology","choices":[{"index":0,"message":{"role":"assistant","content":"unsupported: nothing in the full corpus is similar enough to this question (best score 0.53 < refusal floor 0.62) — likely out of coverage; TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR (coverage) and TILLANDSIAS_RETRIEVE_MIN_SCORE (per-chunk) tune the floors"},"finish_reason":"stop"}],"usage":{"prompt_tokens":0,"completion_tokens":0,"total_tokens":0},"rag_source_commit":"ba1a4b89b03ac6df0de5becdc3edf34320938e6d","tillandsias_envelope":{"answer":"unsupported: nothing in the full corpus is similar enough to this question (best score 0.53 < refusal floor 0.62)","citations":[],"freshness":{"source_commit":"ba1a4b89b03ac6df0de5becdc3edf34320938e6d","indexed_at":"2026-12-06T08:16:00Z"},"confidence":"unsupported"}}'

-- A stub expert-serve and a stub Lemonade. Each records what it received.
fs.write(REL .. "/stub.mjs", table.concat({
    'import http from "node:http";',
    'import { appendFileSync } from "node:fs";',
    'const [kind, port, log] = process.argv.slice(2);',
    'const REFUSAL = ' .. json.encode(REFUSAL) .. ';',
    'http.createServer((req, res) => {',
    '  let raw = "";',
    '  req.on("data", c => raw += c);',
    '  req.on("end", () => {',
    '    appendFileSync(log, JSON.stringify({ method: req.method, url: req.url, body: raw }) + "\\n");',
    '    if (kind === "lemonade") { res.writeHead(500); return res.end("lemonade-touched"); }',
    '    let p = {}; try { p = JSON.parse(raw); } catch {}',
    '    if (p.model === "methodology") { res.writeHead(200, { "content-type": "application/json" }); return res.end(REFUSAL); }',
    '    if (p.model === "nope") { res.writeHead(404, { "content-type": "application/json" }); return res.end(\'{"error":{"message":"STUB-UNKNOWN-MODEL"}}\'); }',
    '    if (p.stream) { res.writeHead(200, { "content-type": "text/event-stream" });',
    '      return res.end(\'data: {"marker":"STUB-SSE-1"}\\n\\ndata: {"marker":"STUB-SSE-2"}\\n\\ndata: [DONE]\\n\\n\'); }',
    '    res.writeHead(200, { "content-type": "application/json; charset=stub" });',
    '    res.end(\'{"id":"stub-1","object":"chat.completion","marker":"STUB-VERBATIM-7f3a",  "spacing":"kept"}\');',
    '  });',
    '}).listen(Number(port), "127.0.0.1");',
}, "\n") .. "\n")

local base = 20000 + (time.now_ms() % 15000)
local P_ROUTER, P_EXPERTS, P_LEMON, P_DEAD = tostring(base), tostring(base + 1), tostring(base + 2), tostring(base + 3)

-- The driver sets PATH itself: a POSIX PATH handed from a native runner is re-translated.
fs.write(REL .. "/drive.sh", table.concat({
    '#!/usr/bin/env bash',
    'export PATH="/usr/bin:/bin:$PATH"',
    'dir="$1"; router="$2"; pr="$3"; pe="$4"; pl="$5"; pd="$6"; curl="$7"',
    'node "$dir/stub.mjs" experts "$pe" "$dir/experts.log" 2>/dev/null & s1=$!',
    'node "$dir/stub.mjs" lemonade "$pl" "$dir/lemonade.log" 2>/dev/null & s2=$!',
    'run_router() { OPENCODE_ROUTER_PORT="$pr" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$pl/api/v1" TILLANDSIAS_EXPERT_SERVE_PORT="$1" OPENCODE_ROUTER_CLOUD_FILE="$dir/none.txt" node "$router" 2>"$dir/router.err" & r=$!',
    '  for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$pr/health" >/dev/null 2>&1 && break; sleep 0.1; done; }',
    'stop_router() { kill "$r" 2>/dev/null; wait "$r" 2>/dev/null; }',
    'post() { "$curl" -sS -m 15 -D "$dir/$1.hdr" -o "$dir/$1.body" -H "content-type: application/json" --data-binary "@$dir/$1.req" "http://localhost:$pr/v1/chat/completions"; }',
    'run_router "$pe"',
    '"$curl" -sS -m 10 -o "$dir/models.body" "http://localhost:$pr/v1/models"',
    'post fwd; post sse; post nope; post refusal',
    'stop_router',
    'run_router "$pd"',
    'post down',
    'stop_router',
    'kill "$s1" "$s2" 2>/dev/null; wait 2>/dev/null; exit 0',
}, "\n") .. "\n")
local FWD = '{"model":"tillandsias-experts/spec","messages":[{"role":"user","content":"where is FORGE-ROUTER-1?"}],"temperature":0}'
fs.write(REL .. "/fwd.req", FWD)
fs.write(REL .. "/sse.req", '{"model":"tillandsias-experts/code","stream":true,"messages":[{"role":"user","content":"q"}]}')
fs.write(REL .. "/nope.req", '{"model":"tillandsias-experts/nope","messages":[{"role":"user","content":"q"}]}')
fs.write(REL .. "/refusal.req", '{"model":"tillandsias-experts/methodology","messages":[{"role":"user","content":"What is this project tech stack?"}]}')
fs.write(REL .. "/down.req", '{"model":"tillandsias-experts/all","messages":[{"role":"user","content":"q"}]}')
fs.write(REL .. "/experts.log", ""); fs.write(REL .. "/lemonade.log", "")

local r = proc.run({ argv = { fixture.posix_shell(), "-s", ABS, ROOT .. "/" .. ROUTER, P_ROUTER, P_EXPERTS, P_LEMON, P_DEAD, curl },
    stdin = fs.read(REL .. "/drive.sh"), timeout_ms = 120000 })
local function rd(n) local ok, s = pcall(fs.read, REL .. "/" .. n); return ok and s or "" end
local diag = " | driver rc=" .. tostring(r.code) .. " " .. (r.stderr or "") .. " router.err=" .. rd("router.err")

-- 1 models
local mb = rd("models.body")
local okm, models = pcall(json.parse, mb)
local ids = {}
if okm and type(models) == "table" then for _, m in ipairs(models.data or {}) do ids[m.id or ""] = true end end
local missing = {}
for _, d in ipairs({ "all", "spec", "code", "methodology", "cheatsheet", "retrieve" }) do
    if not ids["tillandsias-experts/" .. d] then missing[#missing + 1] = d end
end
arm("1 MODELS /v1/models lists tillandsias-experts/{all,spec,code,methodology,cheatsheet,retrieve} and keeps auto",
    #missing == 0 and ids["auto"] == true, "missing=" .. table.concat(missing, ",") .. " body=" .. mb .. diag)

-- what expert-serve received
local got = {}
for line in rd("experts.log"):gmatch("[^\n]+") do
    local ok, e = pcall(json.parse, line); if ok and type(e) == "table" then got[#got + 1] = e end
end
local function received(model)
    for _, e in ipairs(got) do
        local ok, b = pcall(json.parse, e.body or "")
        if ok and type(b) == "table" and b.model == model then return e, b end
    end
end

-- 2 forward
local e2, b2 = received("spec")
local hdr = rd("fwd.hdr")
arm("2 FORWARD tillandsias-experts/spec reaches expert-serve as model spec, rest of the body as sent; answer byte for byte",
    e2 ~= nil and e2.url == "/v1/chat/completions" and e2.method == "POST"
        and b2.temperature == 0 and type(b2.messages) == "table" and b2.messages[1].content == "where is FORGE-ROUTER-1?"
        and rd("fwd.body") == '{"id":"stub-1","object":"chat.completion","marker":"STUB-VERBATIM-7f3a",  "spacing":"kept"}'
        and hdr:match("^HTTP/[%d.]+ 200") ~= nil and hdr:lower():find("content-type: application/json; charset=stub", 1, true) ~= nil,
    "received=" .. tostring(e2 and e2.body) .. " body=" .. rd("fwd.body") .. " hdr=" .. hdr .. diag)

-- 3 stream
arm("3 STREAM a stream:true experts turn comes back as expert-serve's event stream, byte for byte",
    received("code") ~= nil
        and rd("sse.body") == 'data: {"marker":"STUB-SSE-1"}\n\ndata: {"marker":"STUB-SSE-2"}\n\ndata: [DONE]\n\n'
        and rd("sse.hdr"):lower():find("content-type: text/event-stream", 1, true) ~= nil,
    "body=" .. rd("sse.body") .. " hdr=" .. rd("sse.hdr"))

-- 4 status
arm("4 STATUS expert-serve's 404 is passed through, not rewritten",
    rd("nope.hdr"):match("^HTTP/[%d.]+ 404") ~= nil and rd("nope.body") == '{"error":{"message":"STUB-UNKNOWN-MODEL"}}',
    "hdr=" .. rd("nope.hdr") .. " body=" .. rd("nope.body"))

-- 5 down
local db = rd("down.body")
arm("5 DOWN expert-serve unreachable -> 502 naming expert-serve and its port; no Lemonade or cloud answer",
    rd("down.hdr"):match("^HTTP/[%d.]+ 502") ~= nil and db:find("expert-serve", 1, true) ~= nil
        and db:find(P_DEAD, 1, true) ~= nil and db:find("cloud", 1, true) == nil and db:find("lemonade-touched", 1, true) == nil,
    "hdr=" .. rd("down.hdr") .. " body=" .. db)

-- 6 no lemonade (positive checkpoint: the experts stub did receive turns this run)
local lem = rd("lemonade.log")
arm("6 NOLEMONADE experts turns never touch Lemonade",
    #got >= 1 and lem == "", "experts_seen=" .. #got .. " lemonade_log=" .. lem)

-- 7 refusal
local rb = rd("refusal.body")
local okb, rj = pcall(json.parse, rb)
arm("7 REFUSAL a coverage refusal (200, content unsupported:, confidence unsupported) comes back byte for byte",
    rd("refusal.hdr"):match("^HTTP/[%d.]+ 200") ~= nil and rb == REFUSAL and okb and type(rj) == "table"
        and (rj.tillandsias_envelope or {}).confidence == "unsupported"
        and ((((rj.choices or {})[1] or {}).message or {}).content or ""):sub(1, 12) == "unsupported:",
    "hdr=" .. rd("refusal.hdr") .. " body=" .. rb)

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
