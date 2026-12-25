#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:3078-w3gb, spec:inference-policy-router
--
-- test-router-dead-backend.lua — a model Lemonade lists as loaded but whose
-- engine cannot run it never takes the lane down (opencode-router.mjs).
-- yolanda 2026-12-23: FastFlowLM answered "Failed to load qwen3-it:4b model:
-- Failed to create hw queue (0xc01e0200)" about 20 times in 4 minutes. A
-- streamed turn got it as HTTP 200 plus one SSE error event, which the router
-- passed to OpenCode as an answer; the GPU model next in the role was not asked.
--   1 STREAM   the 200 + SSE error is not passed on: the next role model answers
--   2 JSON     the same for the HTTP 500 shape
--   3 MARKED   the next turn goes straight to the working model
--   4 AGAIN    after OPENCODE_ROUTER_DEAD_MODEL_S the first model is asked again
--   5 ALONE    with no other model: 503 + Retry-After naming the model, never 200
--   7 RACE     two turns at once on the dead model: both are answered by the
--              other model, whichever error arrives second
--   8 NAN      a non-number OPENCODE_ROUTER_DEAD_MODEL_S keeps the default window
--   6 OTHER    a plain 500 still retries the same model (control)
-- Live arms need node on PATH; without it the fixture cannot run.
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-dead-backend.lua
-- Verdict: ok:router-dead-backend:<n> arms | violation:router-dead-backend:<n>-failed

local NAME = "router-dead-backend"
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

local REL = "target/plan-scratch/router-dead-backend-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
local function roles(list)
    return json.encode({ profiles = { windows = { max_resident = 3, chat_ctx_size = 8192, roles = { THINK = list } } } })
end
fs.write(REL .. "/two.json", roles({ "Npu-4B", "Gpu-4B" }))
fs.write(REL .. "/one.json", roles({ "Npu-4B" }))
-- The stub's Npu-4B is dead, broken or well by `mode`; Gpu-4B always answers.
fs.write(REL .. "/drive.mjs", table.concat({
    'import http from "node:http"; import { spawn } from "node:child_process";',
    'const [router, dir, basePort] = process.argv.slice(2);',
    'const MSG = "Failed to load qwen3-it:4b model: Failed to create hw queue (0xc01e0200):\\nEven after the video memory manager split the DMA buffer";',
    'const row = id => ({ id, context_length: 8192, downloaded: true, labels: ["chat", "tool-calling"], recipe: "flm", size: 3 });',
    'let mode = "dead", ids = ["Npu-4B", "Gpu-4B"], asked = [];',
    'const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", async () => {',
    '  const json = (v, s = 200) => { res.writeHead(s, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };',
    '  if (req.url.endsWith("/models")) return json({ data: ids.map(row) });',
    '  if (req.url.endsWith("/health")) return json({ status: "ok", max_models: { llm: -1 }, all_models_loaded: ids.map(id => ({ model_name: id, type: "llm", status: "ready", recipe_options: { ctx_size: 8192 } })) });',
    '  if (!req.url.endsWith("/chat/completions")) return json({}, 404);',
    '  const b = JSON.parse(raw); asked.push(b.model);',
    '  const sse = v => { res.writeHead(200, { "content-type": "text/event-stream" }); res.end(`data: ${JSON.stringify(v)}\\n\\n` + (v.error ? "" : "data: [DONE]\\n\\n")); };',
    '  if (b.model === "Npu-4B" && mode === "dead") await new Promise(s => setTimeout(s, 300));',
    '  if (b.model === "Npu-4B" && mode === "dead") return b.stream ? sse({ error: { code: 500, message: MSG, type: "server_error" } }) : json({ error: { code: 500, details: { response: { error: { message: MSG } } }, message: MSG } }, 500);',
    '  if (b.model === "Npu-4B" && mode === "boom") return json({ error: { message: "boom" } }, 500);',
    '  if (b.stream) return sse({ model: b.model, choices: [{ delta: { content: "SERVED:" + b.model }, finish_reason: "stop" }] });',
    '  json({ model: b.model, choices: [{ message: { role: "assistant", content: "SERVED:" + b.model }, finish_reason: "stop" }] }); }); });',
    'await new Promise(r => stub.listen(Number(basePort), "127.0.0.1", r));',
    'let port = Number(basePort);',
    'const start = async (file, deadS) => { const rp = ++port;',
    '  const env = { ...process.env, OPENCODE_ROUTER_PORT: String(rp), TILLANDSIAS_LEMONADE_URL: `http://127.0.0.1:${basePort}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: "windows",',
    '    OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_ROLES_FILE: `${dir}/${file}`, OPENCODE_ROUTER_CLOUD_FILE: dir + "/none", OPENCODE_ROUTER_BACKOFF_UNIT_MS: "1", OPENCODE_ROUTER_DEAD_MODEL_S: String(deadS) };',
    '  for (const k of Object.keys(env)) if (/^https?_proxy$/i.test(k)) delete env[k];',
    '  const p = spawn(process.execPath, [router], { env, stdio: "ignore" }); const at = `http://localhost:${rp}`;',
    '  for (let i = 0; i < 80; i++) { try { if ((await fetch(at + "/health")).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }',
    '  return { p, at }; };',
    'const turn = async (at, stream, keep) => { if (!keep) asked = []; const x = await fetch(at + "/v1/chat/completions", { method: "POST", signal: AbortSignal.timeout(30000),',
    '  headers: { "content-type": "application/json" }, body: JSON.stringify({ model: "think", stream, messages: [{ role: "user", content: "hello" }] }) });',
    '  const body = await x.text(); return { status: x.status, retry: x.headers.get("retry-after"), asked: asked.join(","), body: body.slice(0, 500) }; };',
    'const out = {};',
    'const a = await start("two.json", 300); out.stream = await turn(a.at, true); out.marked = await turn(a.at, true); a.p.kill();',
    'const b = await start("two.json", 1); out.json = await turn(b.at, false); mode = "well"; await new Promise(s => setTimeout(s, 1300)); out.again = await turn(b.at, false); b.p.kill();',
    'mode = "dead"; const e = await start("two.json", "soon"); asked = []; out.race = await Promise.all([turn(e.at, true, true), turn(e.at, false, true)]); out.nan = await turn(e.at, true); e.p.kill();',
    'mode = "boom"; const c = await start("two.json", 300); out.other = await turn(c.at, false); c.p.kill();',
    'mode = "dead"; ids = ["Npu-4B"]; const d = await start("one.json", 300); out.alone = await turn(d.at, true); out.alone2 = await turn(d.at, false); d.p.kill();',
    'console.log(JSON.stringify(out)); stub.close(); process.exit(0);',
}, "\n") .. "\n")

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs", ABS, tostring(base) }, timeout_ms = 120000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end
local function served(t, id) return t.status == 200 and t.body:find("SERVED:" .. id, 1, true) ~= nil and not t.body:find("hw queue", 1, true) end
local function show(t) return json.encode(t) end
arm("1 STREAM a dead model's 200 + SSE error is routed to the next model", served(r.stream, "Gpu-4B") and r.stream.asked == "Npu-4B,Gpu-4B", show(r.stream))
arm("2 JSON the HTTP 500 shape is too", served(r.json, "Gpu-4B") and r.json.asked == "Npu-4B,Gpu-4B", show(r.json))
arm("3 MARKED the next turn does not ask the dead model", served(r.marked, "Gpu-4B") and r.marked.asked == "Gpu-4B", show(r.marked))
arm("4 AGAIN a recovered model is used after the mark expires", served(r.again, "Npu-4B"), show(r.again))
local function alone(t) return t.status == 503 and tonumber(t.retry or "") ~= nil and t.body:find("backend-dead", 1, true) ~= nil and t.body:find("Npu-4B", 1, true) ~= nil end
arm("5 ALONE with no other model it is a 503 naming the model, never a 200", alone(r.alone) and alone(r.alone2), show({ r.alone, r.alone2 }))
arm("7 RACE two turns at once on a dead model are both served by the live one", served(r.race[1], "Gpu-4B") and served(r.race[2], "Gpu-4B"), show(r.race))
arm("8 NAN a non-number window keeps the default", served(r.nan, "Gpu-4B") and r.nan.asked == "Gpu-4B", show(r.nan))
arm("6 OTHER a plain 500 still retries the same model", r.other.status == 503 and r.other.asked:find("^Npu%-4B,Npu%-4B") ~= nil and not r.other.asked:find("Gpu", 1, true), show(r.other))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
