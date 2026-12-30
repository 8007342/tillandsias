#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2809-qnbf, spec:inference-policy-router
--
-- test-router-tokenize-relay.lua — yolanda-windows gap 4 (measured 2026-12-11):
-- with transport=relay the router POSTed /api/v1/tokenize and the Windows
-- Lemonade relay refused it route-not-allowed, turn after turn. The relay keeps
-- the route closed (Lemonade does not proxy llama-server's /tokenize); the
-- router must not ask it there, and elsewhere must not repeat a refusal.
--
-- A FAKE RELAY reached by name (localhost) answers /models, /health and
-- /chat/completions, and refuses POST /api/v1/tokenize with the relay's 403
-- refused:lemonade-relay:route-not-allowed:/api/v1/tokenize (after 300 ms, so
-- concurrent turns overlap the ask), counting every tokenize call. Every turn
-- is near the small model's context, so the router WOULD count it by /tokenize.
--   1 RELAY-SEQ     transport=relay, 6 sequential turns: 0 tokenize calls, all served
--   2 RELAY-CONC    transport=relay, 6 concurrent turns: 0 tokenize calls, all served
--   3 TYPED         over the relay each count is an estimate (source not "tokenize")
--   4 CACHED        no transport set, 6 concurrent + 6 sequential turns: exactly 1 call
--   5 CONTROL-OLD   negative control: the pre-fix router (b8730c92d) with
--                   transport=relay, 3 router lives of 2 turns: refused once per
--                   life (its cache was in-process only), 3 refusals
--   6 CONTROL-NEAR  negative control: the pre-fix router asks it over the relay at all
--   7 RELAY-LIVES   the same 3 lives with the fix: 0 tokenize calls
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-tokenize-relay.lua
-- Verdict: ok:router-tokenize-relay:<n> arms | violation:router-tokenize-relay:<n>-failed

local fixture = require("common.fixture")
local NAME = "router-tokenize-relay"
local T = fixture.new(NAME)
local ROOT = fixture.repo_root()
local PRE_FIX = "b8730c92d3aa59efa4eafe3109d69793b89f9d78"

local node = T:run{ "node", "--version", timeout_ms = 15000 }
if node.status ~= "exited" or node.code ~= 0 then T:skip("node-not-on-path") end

local d = T:scratch("drive")
local old = T:run{ "git", "-C", ROOT, "show", PRE_FIX .. ":images/default/opencode-router.mjs", timeout_ms = 30000 }
if old.status ~= "exited" or old.code ~= 0 or (old.stdout or "") == "" then
    T:refuse("setup-failed", "git show " .. PRE_FIX .. " (the pre-fix router) gave nothing: " .. tostring(old.stderr))
end
fs.write(d.rel .. "/old-router.mjs", old.stdout)
fs.write(d.rel .. "/roles.json", json.encode({ profiles = { windows = { max_resident = 5, chat_ctx_size = 65536,
    roles = { THINK = { "Big-65k" }, FAST = { "Small-8k" } } } } }))

fs.write(d.rel .. "/drive.mjs", [==[
import http from "node:http"; import { spawn } from "node:child_process"; import { lookup } from "node:dns/promises";
const [newRouter, oldRouter, roles, basePort] = process.argv.slice(2);
const CTX = { "Big-65k": 65536, "Small-8k": 8192 };
const model = id => ({ id, context_length: CTX[id], downloaded: true, labels: ["chat", "tool-calling"], recipe: "llamacpp", size: 22 });
const MODELS = Object.keys(CTX).map(model);
const hosts = [...new Set((await lookup("localhost", { all: true })).map(a => a.address))];
const servers = [];
// The fake Windows relay: /api/v1/tokenize is route-not-allowed, counted.
async function relay(port) {
  const st = { tokenize: 0 };
  const handler = (req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
    const send = (code, v) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
    if (req.url.endsWith("/models")) return send(200, { data: MODELS });
    if (req.url.endsWith("/health")) return send(200, { status: "ok", max_models: { llm: -1 },
      all_models_loaded: MODELS.map(m => ({ model_name: m.id, type: "llm", status: "ready", recipe_options: { ctx_size: CTX[m.id] } })) });
    if (req.url.includes("tokenize")) { st.tokenize++;
      return setTimeout(() => { res.writeHead(403, { "content-type": "text/plain" }); res.end("refused:lemonade-relay:route-not-allowed:/api/v1/tokenize"); }, 300); }
    const b = JSON.parse(raw);
    send(200, { model: b.model, choices: [{ message: { role: "assistant", content: "SERVED:" + b.model } }], usage: { prompt_tokens: 1000, completion_tokens: 3 } });
  }); };
  await Promise.all(hosts.map(h => new Promise(r => { const s = http.createServer(handler); servers.push(s); s.listen(port, h, r); })));
  return st;
}
async function startRouter(file, up, rp, relayTransport) {
  const env = { ...process.env, OPENCODE_ROUTER_PORT: String(rp), TILLANDSIAS_LEMONADE_URL: `http://localhost:${up}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: "windows",
    OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_CLOUD_FILE: roles + ".none", NO_PROXY: "localhost", no_proxy: "localhost" };
  delete env.TILLANDSIAS_LEMONADE_TRANSPORT;
  if (relayTransport) env.TILLANDSIAS_LEMONADE_TRANSPORT = "relay";
  for (const k of Object.keys(env)) if (/^https?_proxy$/i.test(k)) delete env[k];
  const p = spawn(process.execPath, [file], { env, stdio: "ignore" });
  for (let i = 0; i < 80; i++) { try { if ((await fetch(`http://localhost:${rp}/health`)).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }
  return p;
}
// ~3.4k estimated tokens: near the 8192 context, so the router would ask /tokenize.
const turn = async (rp, i) => {
  const x = await fetch(`http://localhost:${rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(30000), headers: { "content-type": "application/json" },
    body: JSON.stringify({ model: "fast", messages: [{ role: "user", content: `turn ${i} ` + "x".repeat(10000) }] }) });
  const t = await x.text();
  return { status: x.status, served: (t.match(/SERVED:([\w-]+)/) || [])[1] || "none", source: x.headers.get("x-context-count-source") || "-" };
};
const seq = async rp => { const r = []; for (let i = 0; i < 6; i++) r.push(await turn(rp, i)); return r; };
const conc = rp => Promise.all([0, 1, 2, 3, 4, 5].map(i => turn(rp, i)));
const base = Number(basePort), out = {}, procs = [];
async function scenario(key, file, relayTransport, drive, off) {
  const st = await relay(base + off); const p = await startRouter(file, base + off, base + off + 1, relayTransport); procs.push(p);
  const turns = await drive(base + off + 1);
  out[key] = { tokenize: st.tokenize, turns };
}
await scenario("relaySeq", newRouter, true, seq, 0);
await scenario("relayConc", newRouter, true, conc, 2);
await scenario("cached", newRouter, false, async rp => [...await conc(rp), ...await seq(rp)], 4);
await scenario("oldConc", oldRouter, true, conc, 6);
// Three router lives on one relay, two turns each: every lane launch is a fresh router.
async function lives(key, file, off) {
  const st = await relay(base + off); const turns = [];
  for (let l = 0; l < 3; l++) { const p = await startRouter(file, base + off, base + off + 1 + l, true);
    turns.push(await turn(base + off + 1 + l, 0), await turn(base + off + 1 + l, 1)); p.kill(); }
  out[key] = { tokenize: st.tokenize, turns };
}
await lives("oldLives", oldRouter, 8);
await lives("relayLives", newRouter, 12);
console.log(JSON.stringify(out)); procs.forEach(p => p.kill()); servers.forEach(s => s.close()); process.exit(0);
]==])

local base = 20000 + (time.now_ms() % 15000)
local run = T:run{ "node", d.abs .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs", d.abs .. "/old-router.mjs",
    d.abs .. "/roles.json", tostring(base), timeout_ms = 180000 }
if run.status ~= "exited" then T:refuse("driver-did-not-exit", tostring(run.status) .. " " .. tostring(run.stderr)) end
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" or not r.relayLives then
    T:refuse("driver-gave-no-result", "rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end

local function all_served(s) for _, t in ipairs(s.turns) do if t.served == "none" then return false end end return #s.turns > 0 end
local function sources(s) local o = {} for _, t in ipairs(s.turns) do o[#o + 1] = t.source end return table.concat(o, ",") end
local function none_exact(s) for _, t in ipairs(s.turns) do if t.source == "tokenize" or t.source == "-" then return false end end return true end
local function show(s) return "tokenize=" .. tostring(s.tokenize) .. " turns=" .. #s.turns .. " sources=" .. sources(s) end

T:arm("1 RELAY-SEQ transport=relay, 6 sequential turns: 0 tokenize calls, all served", r.relaySeq.tokenize == 0 and all_served(r.relaySeq), show(r.relaySeq))
T:arm("2 RELAY-CONC transport=relay, 6 concurrent turns: 0 tokenize calls, all served", r.relayConc.tokenize == 0 and all_served(r.relayConc), show(r.relayConc))
T:arm("3 TYPED over the relay every count is an estimate, never tokenize", none_exact(r.relaySeq) and none_exact(r.relayConc), show(r.relaySeq))
T:arm("4 CACHED no transport, 12 turns (6 concurrent): exactly 1 tokenize call", r.cached.tokenize == 1 and all_served(r.cached) and #r.cached.turns == 12, show(r.cached))
T:arm("5 CONTROL-OLD the pre-fix router, 3 lives over the relay: a refused tokenize per life", r.oldLives.tokenize == 3 and all_served(r.oldLives), show(r.oldLives))
T:arm("6 CONTROL-NEAR the pre-fix router asks /tokenize over the relay at all", r.oldConc.tokenize > 0 and all_served(r.oldConc), show(r.oldConc))
T:arm("7 RELAY-LIVES the fixed router, 3 lives over the relay: 0 tokenize calls", r.relayLives.tokenize == 0 and all_served(r.relayLives) and #r.relayLives.turns == 6, show(r.relayLives))

T:finish()
