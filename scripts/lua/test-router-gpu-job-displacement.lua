#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2961-ahdu, order:2918-ciqi, spec:inference-policy-router
--
-- test-router-gpu-job-displacement.lua — the router half of 2918-ciqi. When a
-- GPU job needs the room, the host relay (doris's #2571) unloads the big chat
-- model, keeps a small stand-in loaded and adds to /health
--   tillandsias_gpu_job: { active, displaced: [<model>], since_ms, until_hint_ms }
-- The router routes around `displaced`, re-routes the 503
-- pool_busy:displaced-by-gpu-job:<model> race once, and holds a turn no resident
-- model holds until the model is back. Operator ruling: nothing about it is
-- said to the user or the model (notes and the log only).
-- A stub Lemonade on an OS-assigned localhost port, the real router, a fresh
-- router per scenario with a minimal explicit env.
--   1 STAND-IN  Qwen4 displaced: the turn goes to the stand-in, note
--               router:displaced-by-gpu-job:Qwen4; no load, no wording upstream
--   2 RACE      /health has not shown it yet; the send answers 503
--               pool_busy:displaced-by-gpu-job:Qwen4: Qwen4 asked ONCE, the same
--               turn re-routed to the stand-in
--   3 HELD      a streamed turn past the stand-in's 8192 is held (": keepalive"
--               comments) until displaced clears, then served by Qwen4
--   4 MAX-WAIT  never clears: after OPENCODE_ROUTER_GPU_HOLD_S one final
--               router_refused_final refused:router:upstream-busy:held-<s>s, nothing sent
--   5 CONTROL   the field absent: the upstream body is byte-identical, no note
--   6 RETURN    after displaced clears the next turn goes back to Qwen4
-- Arms 1-4 and 6 are red on linux-next before 2961-ahdu.
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-gpu-job-displacement.lua
-- Verdict: ok:router-gpu-job-displacement:<n> arms | violation:router-gpu-job-displacement:<n>-failed

local NAME = "router-gpu-job-displacement"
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

local REL = "target/plan-scratch/router-gpu-job-displacement-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import net from "node:net"; import { spawn } from "node:child_process";
import { writeFileSync, readFileSync, mkdirSync } from "node:fs";
const [router, dir, PATH] = process.argv.slice(2);
const CAT = [
  { id: "Stand-4B", size: 3, labels: ["chat", "tool-calling"], recipe: "flm", context_length: 8192 },
  { id: "Qwen4", size: 20, labels: ["chat", "tool-calling", "reasoning"], recipe: "llamacpp", context_length: 131072 },
  { id: "Emb", size: 1, labels: ["embeddings"], recipe: "llamacpp", context_length: 8192 }
].map(m => ({ ...m, downloaded: true }));
const PROFILE = { max_resident: 3, chat_ctx_size: 131072, preload: ["Stand-4B", "Emb", "Qwen4"],
  roles: { ROUTER: ["Stand-4B"], FAST: ["Stand-4B"], DELEGATE: ["Stand-4B"], CODE: ["Qwen4"], THINK: ["Qwen4"], VISION: [], EMBED: ["Emb"] },
  param_sets: { a: { model: "Stand-4B", ctx_size: 8192 }, b: { model: "Emb", ctx_size: 8192 }, c: { model: "Qwen4", ctx_size: 131072 } } };
const L = id => ({ model_name: id, type: id === "Emb" ? "embedding" : "llm", status: "ready", recipe_options: { ctx_size: id === "Qwen4" ? 131072 : 8192 } });
const ALL = ["Stand-4B", "Emb", "Qwen4"], OUT = ["Stand-4B", "Emb"];
const job = d => ({ active: d.length > 0, displaced: d, since_ms: d.length ? 1766000000000 : null, until_hint_ms: null });
let S;
function restore() { S.loaded = ALL; if (S.gpu) S.gpu = job([]); }
const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
  const json = (v, s = 200, h = {}) => { res.writeHead(s, { "content-type": "application/json", ...h }); res.end(JSON.stringify(v)); };
  const u = req.url;
  if (S.restoreAt && Date.now() >= S.restoreAt) { S.restoreAt = 0; restore(); }
  if (u.endsWith("/models")) return json({ data: CAT });
  if (u.endsWith("/health")) return json({ status: "ok", max_models: { llm: -1 }, all_models_loaded: S.loaded.map(L), ...(S.gpu ? { tillandsias_gpu_job: S.gpu } : {}) });
  if (u.endsWith("/system-info")) return json({ devices: { gpu: { free_vram_gb: 64 } } });
  if (u.endsWith("/tokenize")) return json({ error: "no" }, 404);
  if (u.endsWith("/load") || u.endsWith("/unload")) { S.calls.push({ op: u.endsWith("/load") ? "load" : "unload" }); return json({ ok: true }); }
  if (u.endsWith("/chat/completions")) {
    const b = JSON.parse(raw); S.calls.push({ op: "chat", model: b.model }); S.bodies.push(raw);
    if (S.race && b.model === "Qwen4") {
      S.race = false; S.loaded = OUT; S.gpu = job(["Qwen4"]);
      return json({ error: "busy", reason: "pool_busy:displaced-by-gpu-job:Qwen4", retry_after_seconds: 5, hint: "x" }, 503, { "retry-after": "5" });
    }
    if (S.displacedSend && b.model === "Qwen4") return json({ error: "no" }, 500);
    if (b.stream) { res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { content: "SERVED:" + b.model } }] })}\n\n`); return res.end("data: [DONE]\n\n"); }
    return json({ model: b.model, choices: [{ message: { role: "assistant", content: "SERVED:" + b.model }, finish_reason: "stop" }] });
  }
  json({ error: "unknown " + u }, 404); }); });
await new Promise(r => stub.listen(0, "localhost", r));
const sport = stub.address().port;
const freePort = () => new Promise(r => { const s = net.createServer().listen(0, "localhost", () => { const p = s.address().port; s.close(() => r(p)); }); });
let n = 0;
async function scenario(st, turns, extraEnv = {}) {
  n++; const d = `${dir}/s${n}`; mkdirSync(`${d}/home`, { recursive: true });
  writeFileSync(`${d}/roles.json`, JSON.stringify({ profiles: { strix: PROFILE } }));
  for (let tries = 0; tries < 5; tries++) {
    S = { loaded: st.loaded, gpu: st.gpu ?? null, race: Boolean(st.race), restoreAt: 0, calls: [], bodies: [] };
    const rp = await freePort(); let err = "";
    const env = { PATH, HOME: `${d}/home`, TMPDIR: `${d}/home`, LANG: "C.UTF-8", OPENCODE_ROUTER_PORT: String(rp),
      TILLANDSIAS_LEMONADE_URL: `http://localhost:${sport}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: "strix",
      OPENCODE_ROUTER_ROLES_FILE: `${d}/roles.json`, OPENCODE_ROUTER_CLOUD_FILE: `${d}/cloud.none`,
      OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_BACKOFF_UNIT_MS: "1", OPENCODE_ROUTER_RETRY_ATTEMPTS: "3",
      OPENCODE_ROUTER_DECISION_FILE: `${d}/decisions.ndjson`, ...extraEnv };
    const p = spawn(process.execPath, [router], { env, stdio: ["ignore", "ignore", "pipe"] });
    p.stderr.on("data", c => err += c);
    let up = false;
    for (let i = 0; i < 150 && p.exitCode === null; i++) { try { if ((await fetch(`http://localhost:${rp}/health`)).ok) { up = true; break; } } catch {} await new Promise(s => setTimeout(s, 100)); }
    if (!up || /EADDRINUSE/.test(err)) { p.kill(); continue; }
    const rs = [];
    for (const t of turns) {
      if (t.before) t.before(S);
      if (t.restoreAfterMs) S.restoreAt = Date.now() + t.restoreAfterMs;
      let r = { status: 0 };
      try {
        const x = await fetch(`http://localhost:${rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(30000),
          headers: { "content-type": "application/json" }, body: JSON.stringify(t.payload) });
        r = { status: x.status, refusal: x.headers.get("x-router-refusal"), ctype: x.headers.get("content-type") };
        const body = await x.text(); r.raw = body.slice(0, 4000);
        let j = null; try { j = JSON.parse(body); } catch {}
        r.code = j?.error?.code ?? null; r.msg = j?.error?.message ?? null; r.content = j?.choices?.[0]?.message?.content ?? null;
      } catch (e) { r.err = String(e.message || e); }
      r.calls = S.calls.splice(0); r.bodies = S.bodies.splice(0).map(b => b.slice(0, 2000));
      rs.push(r);
    }
    await new Promise(s => setTimeout(s, 300));
    p.kill();
    let decisions = []; try { decisions = readFileSync(`${d}/decisions.ndjson`, "utf8").trim().split("\n").filter(Boolean).map(l => JSON.parse(l)); } catch {}
    return { turns: rs, decisions, log: err.split("\n").filter(l => /note=router:(displaced|held|hold)/.test(l)) };
  }
  return { turns: [], decisions: [], log: [] };
}
const msg = (content, stream = false) => ({ model: "think", messages: [{ role: "user", content }], ...(stream ? { stream: true } : {}) });
const long = "x".repeat(60000); // ~20k tokens by chars/3: past the stand-in's 8192
const o = {};
const plain = msg("hello");
o.standin = await scenario({ loaded: OUT, gpu: job(["Qwen4"]) }, [{ payload: plain }]);
o.standin.expected = JSON.stringify({ ...plain, model: "Stand-4B" });
o.race = await scenario({ loaded: ALL, gpu: job([]), race: true }, [{ payload: msg("hello") }]);
o.held = await scenario({ loaded: OUT, gpu: job(["Qwen4"]) }, [{ payload: msg(long, true), restoreAfterMs: 250 }], { OPENCODE_ROUTER_GPU_HOLD_S: "20000" });
o.maxwait = await scenario({ loaded: OUT, gpu: job(["Qwen4"]) }, [{ payload: msg(long) }], { OPENCODE_ROUTER_GPU_HOLD_S: "400" });
o.control = await scenario({ loaded: ALL }, [{ payload: plain }]);
o.control.expected = JSON.stringify({ ...plain, model: "Qwen4" });
o.ret = await scenario({ loaded: OUT, gpu: job(["Qwen4"]) }, [{ payload: msg("hello") }, { payload: msg("hello again"), before: () => restore() }]);
console.log(JSON.stringify(o)); stub.close(); process.exit(0);
]==])

local run = proc.run({ argv = { "env", "-i", "PATH=" .. (env.get("PATH") or "/usr/bin:/bin"), "node", ABS .. "/drive.mjs",
    ROOT .. "/images/default/opencode-router.mjs", ABS, env.get("PATH") or "/usr/bin:/bin" }, timeout_ms = 300000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end

local function show(t) return type(t) == "table" and json.encode(t) or tostring(t) end
local function chats(t, model)
    local c = 0
    for _, x in ipairs((t or {}).calls or {}) do if x.op == "chat" and (model == nil or x.model == model) then c = c + 1 end end
    return c
end
local function loads(t)
    local c = 0
    for _, x in ipairs((t or {}).calls or {}) do if x.op ~= "chat" then c = c + 1 end end
    return c
end
local function noted(s, note)
    for _, d in ipairs((s or {}).decisions or {}) do
        if type(d.note) == "string" and d.note:find(note, 1, true) then return true end
    end
    return false
end
-- No sentence about the GPU job reaches the user (the reply) or the model (the body sent).
local WORDS = { "displac", "gpu", "image job", "studio" }
local function silent(t)
    local hay = string.lower((t.raw or "") .. table.concat(t.bodies or {}, ""))
    for _, w in ipairs(WORDS) do if hay:find(w, 1, true) then return false end end
    return true
end
-- The operator's sentence (2026-12-19), OPENCODE_ROUTER_GPU_HOLD_S=400 in arm 4.
local HELD_MSG = "Router LemonadeLocal refused this turn (refused:router:upstream-busy:held-400s): no loaded model could take a turn this large within 400 s. Remedy: wait for the turns already running to finish, then ask again."
local function turn(s, i) return ((s or {}).turns or {})[i] or {} end

local t = turn(r.standin, 1)
arm("1 STAND-IN displaced Qwen4: the turn goes to the stand-in, noted, nothing loaded, nothing said",
    t.status == 200 and t.content == "SERVED:Stand-4B" and chats(t, "Qwen4") == 0 and loads(t) == 0 and
    (t.bodies or {})[1] == r.standin.expected and noted(r.standin, "router:displaced-by-gpu-job:Qwen4") and silent(t),
    show({ t = t, d = r.standin.decisions }))

t = turn(r.race, 1)
arm("2 RACE a 503 pool_busy:displaced-by-gpu-job:Qwen4 marks it at once: Qwen4 asked once, the turn re-routed to the stand-in",
    t.status == 200 and t.content == "SERVED:Stand-4B" and chats(t, "Qwen4") == 1 and chats(t, "Stand-4B") == 1 and
    noted(r.race, "router:displaced-by-gpu-job:Qwen4") and silent(t), show({ t = t, d = r.race.decisions }))

t = turn(r.held, 1)
local _, kas = string.gsub(t.raw or "", ": keepalive\n\n", "")
arm("3 HELD an oversize streamed turn is held with SSE keepalives until displaced clears, then served by Qwen4",
    t.status == 200 and (t.raw or ""):find("SERVED:Qwen4", 1, true) ~= nil and kas >= 2 and chats(t, "Stand-4B") == 0 and
    chats(t, "Qwen4") == 1 and (t.raw or ""):find("^: keepalive\n\n") ~= nil and silent(t) and loads(t) == 0,
    show({ t = t, keepalives = kas, log = r.held.log }))

t = turn(r.maxwait, 1)
arm("4 MAX-WAIT never cleared: one final router_refused_final refused:router:upstream-busy:held-<s>s in the operator's sentence, nothing sent, nothing said",
    t.status == 400 and t.code == "router_refused_final" and type(t.refusal) == "string" and
    t.refusal == "refused:router:upstream-busy:held-400s" and chats(t) == 0 and t.msg == HELD_MSG and loads(t) == 0 and silent(t),
    show(t))

t = turn(r.control, 1)
arm("5 CONTROL the field absent: served by Qwen4, the upstream body byte-identical, no displacement note",
    t.status == 200 and t.content == "SERVED:Qwen4" and #(t.bodies or {}) == 1 and t.bodies[1] == r.control.expected and
    not noted(r.control, "displaced") and #(r.control.log or {}) == 0, show({ t = t, d = r.control.decisions }))

local a, b = turn(r.ret, 1), turn(r.ret, 2)
arm("6 RETURN after displaced clears the next turn goes back to Qwen4 (no stickiness to the stand-in)",
    a.content == "SERVED:Stand-4B" and b.status == 200 and b.content == "SERVED:Qwen4" and chats(b, "Stand-4B") == 0,
    show({ a = a, b = b }))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
