#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2865-85zs, spec:inference-policy-router
--
-- test-router-transient-retry.lua — the forge router (opencode-router.mjs)
-- answers a TRANSIENT Local Models failure with a real HTTP error OpenCode
-- retries, and a PERMANENT refusal with the fail-soft assistant turn.
-- Operator 2026-12-14: long tasks must survive a busy host or a timeout.
-- Before 2865-85zs every class below answered HTTP 200 with a "try again"
-- assistant turn; OpenCode took it for a finished turn and stopped, so its
-- own retry (exponential, honours Retry-After) never ran.
--   1 BUSY        Lemonade 503 on every try: after the router's back-off,
--                 503 + Retry-After + an OpenAI-shaped error body
--   2 RATE        Lemonade 429 on every try: 429 + Retry-After
--   3 RESET       Lemonade resets the chat connection (closed, no status line):
--                 after bounded retries ONE 400 router_refused_final
--                 refused:router:upstream-unreachable:<n> (2956-pgqh, doris #2562:
--                 the relay refuses so past its stale bound), never a 503
--   4 UNREACHABLE nothing listening at Lemonade's URL: 503 + Retry-After
--   5 STREAM      a stream:true busy turn is a 503 too, never an event stream
--   6 REFUSED     a host-relay 403 refusal stays a 200 assistant turn naming it
--   7 OK          a served turn is untouched (positive control)
--   8 TIMEOUT     the OpenCode overlay gives the lemonade-router provider a
--                 request timeout of at least 30 min, so a slow local
--                 generation is not cut at OpenCode's default
-- Live arms need node on PATH; without it the fixture cannot run.
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-transient-retry.lua
-- Verdict: ok:router-transient-retry:<n> arms | violation:router-transient-retry:<n>-failed

local NAME = "router-transient-retry"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (every arm is live)") end

local REL = "target/plan-scratch/router-transient-retry-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/roles.json", json.encode({ profiles = { windows = { max_resident = 5, chat_ctx_size = 65536,
    roles = { THINK = { "Warm-9B" } } } } }))

-- The stub Lemonade's chat answer is set per turn through /stub-mode.
fs.write(REL .. "/drive.mjs", table.concat({
    'import http from "node:http"; import { spawn } from "node:child_process";',
    'const [router, roles, basePort] = process.argv.slice(2);',
    'const MODELS = [{ id: "Warm-9B", context_length: 65536, downloaded: true, labels: ["chat", "tool-calling"], recipe: "llamacpp", size: 9 }];',
    'let mode = "ok";',
    'const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {',
    '  const json = (v, s = 200, h = {}) => { res.writeHead(s, { "content-type": "application/json", ...h }); res.end(JSON.stringify(v)); };',
    '  if (req.url.endsWith("/models")) return json({ data: MODELS });',
    '  if (req.url.endsWith("/health")) return json({ status: "ok", max_models: { llm: -1 }, all_models_loaded: [{ model_name: "Warm-9B", type: "llm", status: "ready", recipe_options: { ctx_size: 65536 } }] });',
    '  if (mode === "busy") return json({ error: "busy", reason: "loading", retry_after_seconds: 1 }, 503, { "retry-after": "1" });',
    '  if (mode === "rate") return json({ error: { message: "slow down", type: "rate_limit" } }, 429, { "retry-after": "1" });',
    '  if (mode === "reset") return req.socket.destroy();',
    '  if (mode === "refused") { res.writeHead(403, { "content-type": "text/plain" }); return res.end("refused:lemonade-relay:not-a-role-model\\nhint: STUB-HINT"); }',
    '  json({ model: "Warm-9B", choices: [{ message: { role: "assistant", content: "SERVED:Warm-9B" }, finish_reason: "stop" }] }); }); });',
    'await new Promise(r => stub.listen(Number(basePort), "127.0.0.1", r));',
    'const start = async (rp, lemonPort) => {',
    '  const env = { ...process.env, OPENCODE_ROUTER_PORT: String(rp), TILLANDSIAS_LEMONADE_URL: `http://127.0.0.1:${lemonPort}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: "windows",',
    '    OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_CLOUD_FILE: roles + ".none", OPENCODE_ROUTER_BACKOFF_UNIT_MS: "1" };',
    '  for (const k of Object.keys(env)) if (/^https?_proxy$/i.test(k)) delete env[k];',
    '  const p = spawn(process.execPath, [router], { env, stdio: "ignore" }); const at = `http://localhost:${rp}`;',
    '  for (let i = 0; i < 80; i++) { try { if ((await fetch(at + "/health")).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }',
    '  return { p, at }; };',
    'const turn = async (at, m, stream = false) => { mode = m; const x = await fetch(at + "/v1/chat/completions", { method: "POST", signal: AbortSignal.timeout(30000),',
    '  headers: { "content-type": "application/json" }, body: JSON.stringify({ model: "think", stream, messages: [{ role: "user", content: "hello" }] }) });',
    '  const body = await x.text(); let j = null; try { j = JSON.parse(body); } catch {}',
    '  return { status: x.status, retry: x.headers.get("retry-after"), ctype: x.headers.get("content-type"), errType: j?.error?.type ?? null, errMsg: j?.error?.message ?? null,',
    '    content: j?.choices?.[0]?.message?.content ?? null, body: body.slice(0, 300) }; };',
    'const rp = Number(basePort) + 1; const a = await start(rp, basePort);',
    'const out = { busy: await turn(a.at, "busy"), rate: await turn(a.at, "rate"), reset: await turn(a.at, "reset"), stream: await turn(a.at, "busy", true),',
    '  refused: await turn(a.at, "refused"), ok: await turn(a.at, "ok") };',
    'a.p.kill(); const b = await start(rp + 1, Number(basePort) + 9); out.down = await turn(b.at, "ok"); b.p.kill();',
    'console.log(JSON.stringify(out)); stub.close(); process.exit(0);',
}, "\n") .. "\n")

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs", ABS .. "/roles.json", tostring(base) }, timeout_ms = 120000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end

local function show(t) return type(t) == "table" and json.encode(t) or tostring(t) end
local function transient(t, status)
    return type(t) == "table" and t.status == status and tonumber(t.retry or "") ~= nil and tonumber(t.retry) >= 1
        and type(t.errType) == "string" and type(t.errMsg) == "string" and t.errMsg ~= ""
end

arm("1 BUSY a busy host after the back-off is 503 + Retry-After + an error body", transient(r.busy, 503), show(r.busy))
arm("2 RATE a rate-limited host is 429 + Retry-After", transient(r.rate, 429), show(r.rate))
arm("3 RESET a reset chat connection is one final 400 refused:router:upstream-unreachable, never 503",
    type(r.reset) == "table" and r.reset.status == 400 and r.reset.errType == "invalid_request_error" and type(r.reset.retry) ~= "string", show(r.reset))
arm("4 UNREACHABLE nothing at Lemonade's URL is 503 + Retry-After", transient(r.down, 503), show(r.down))
arm("5 STREAM a busy stream:true turn is a 503, not an event stream",
    transient(r.stream, 503) and not tostring(r.stream.ctype or ""):find("event-stream", 1, true), show(r.stream))
arm("6 REFUSED a host 403 refusal stays a 200 assistant turn naming it",
    type(r.refused) == "table" and r.refused.status == 200 and type(r.refused.retry) ~= "string"
        and tostring(r.refused.content or ""):find("refused", 1, true) ~= nil, show(r.refused))
arm("7 OK a served turn is untouched",
    type(r.ok) == "table" and r.ok.status == 200 and tostring(r.ok.content or ""):find("SERVED:Warm-9B", 1, true) ~= nil, show(r.ok))

local okc, cfg = pcall(json.parse, fs.read("images/default/config-overlay/opencode/config.json"))
local opts = okc and type(cfg) == "table" and ((cfg.provider or {})["lemonade-router"] or {}).options or {}
arm("8 TIMEOUT the lemonade-router provider's request timeout is >= 30 min (or off)",
    opts.timeout == false or (tonumber(opts.timeout) or 0) >= 1800000, tostring(opts.timeout))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
