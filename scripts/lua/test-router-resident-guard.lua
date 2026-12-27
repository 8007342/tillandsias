#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2935-w5e4, order:2953-a6cq, order:2976-aghe, spec:inference-policy-router
--
-- test-router-resident-guard.lua — operator incident 2026-12-17 21:38 on
-- macuahuitl (linux-cuda, A5000 24.5 GB): with Qwen4-35B-A3B, the 4B router
-- and the embedder resident, the forge router (opencode-router.mjs) sent a turn
-- to Qwen3.6-35B-A3B-MTP-GGUF. Its mmproj OOMed the GPU, lemond evicted every
-- model and reloaded Qwen3.6 at its default ctx 32768, the next 80278-token
-- turn got 400 exceed_context, OpenCode hard-stopped, and the embedder was gone.
-- A stub Lemonade on an OS-assigned localhost port; each scenario runs a fresh
-- router with a minimal explicit env (no inherited OPENCODE_ROUTER_* or
-- TILLANDSIAS_*), started only once the stub listens, ready once /health answers.
--   1 OVERFLOW    a turn past the resident large model's ctx, with a second
--                 large model downloaded but not resident: refused (400
--                 context_length_exceeded), nothing sent upstream
--   2 NO-SECOND   an image turn whose only vision model is a second large
--                 model: served by the resident large model, images stripped,
--                 note router:vision-unavailable-resident-only; never loads
--   3 BUSY        the primary answers busy twice: retried on the primary, the
--                 non-resident large fallback is never asked
--   4 SMALL-NOFIT a small non-resident FAST model bigger than the free VRAM is
--                 never loaded; the resident model serves
--   5 EVICT-ALL   only the stray large model is resident: drift is logged
--                 (reapplied 0), nothing is loaded or unloaded by the forge
--                 (FORGE-ROUTER-8: the host owns load), no cold load of Big-A
--   6 WRONG-CTX   the main model at the wrong ctx: drift logged, no forge load
--   7 RETRY-OK    a 500 then a 200 is served after a back-off; router.decision
--                 logs attempt, backoff_ms and retry_reason
--   8 EXHAUSTED   a persistent 500 ends in a named 503 refusal
--                 (upstream-retries-exhausted) after exactly N+1 tries
--   9 STREAM      control: a stream cut after its first bytes is never retried
--  10 IDENTICAL   control: nothing failing, the upstream body is byte-identical
--                 to the client's with the model set, and no load/unload is sent
--  11 UNKNOWN-CTX a model with no context_length is never chosen for a turn
--                 past the default: an unknown context does not fit
--  13 NO-CLASSIFIER the 4B classifier is not resident: no load, CODE on the
--                 resident primary, router.decision classifier_absent: true
--  12 KVU-SEQ     with fit_by_seq, an ~80k turn fits a resident kv-unified
--                 131072 model by its whole pool (the old share said 58982)
--  14 RELAY-FITS  a Windows relay refuses /system-info and reports free memory in
--                 /health: a small model whose file AND context cache fit is served
--  15 KV-NOFIT    doris 2026-12-18: the file fits, file plus cache does not (the
--                 GPU 4B took 12.5 GB and left 14 MiB of RAM): never loaded
--  16 KV-Q8       a q8_0 cache is about half the size: the same room is enough
--  17 RAM-SHORT   unified memory: less free RAM than free GPU memory decides
--  18 RELAY-NULL  control: an unreadable relay figure does not fit
--  19 KV-SHARED   (2953-a6cq) the lane's rendered KV table equals the role map's
--  20 KV-PARITY   router kvMib and lane _tll_kv_per_1k agree for 3 models x f16/q8_0
--  21 CLASSIFIER-CACHE-RAM (2976-aghe) the linux-cuda CPU classifier (ngl 0) is
--                 bounded at cache_ram 2048 in the role map AND --cache-ram 2048 in the lane
-- Arms 1, 2, 4, 5, 6, 7, 8, 11, 12 and 13 are red (5 and 6: no drift is logged) on linux-next before 2935-w5e4.
-- 14 and 16 are red before 2918-hy7e reads the relay's figure; 15 and 17 are red
-- when it is read but compared with the file size only.
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-resident-guard.lua
-- Verdict: ok:router-resident-guard:<n> arms | violation:router-resident-guard:<n>-failed

local NAME = "router-resident-guard"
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

local REL = "target/plan-scratch/router-resident-guard-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import net from "node:net"; import { spawn } from "node:child_process";
import { writeFileSync, readFileSync, mkdirSync } from "node:fs";
const [router, dir, PATH] = process.argv.slice(2);
const CAT = [
  { id: "Small-4B", size: 3, labels: ["chat", "tool-calling"], recipe: "llamacpp", context_length: 32768 },
  { id: "Big-A", size: 20, labels: ["chat", "tool-calling", "reasoning"], recipe: "llamacpp", context_length: 32768 },
  { id: "Big-B", size: 21, labels: ["chat", "tool-calling", "vision", "reasoning"], recipe: "llamacpp", context_length: 262144 },
  { id: "Mid-6B", size: 6, labels: ["chat", "tool-calling"], recipe: "llamacpp", context_length: 32768 },
  { id: "Emb", size: 4, labels: ["embeddings"], recipe: "llamacpp", context_length: 8192 },
  { id: "NoCtx", size: 3, labels: ["chat", "tool-calling"], recipe: "llamacpp" }
].map(m => ({ ...m, downloaded: true }));
const profile = (o = {}) => ({ max_resident: 3, chat_ctx_size: 131072, preload: ["Small-4B", "Emb", "Big-A"],
  roles: { ROUTER: ["Small-4B"], FAST: ["Small-4B"], DELEGATE: ["Small-4B"], CODE: ["Big-A"], THINK: ["Big-A"], VISION: [], EMBED: ["Emb"], ...(o.roles || {}) },
  ...(o.fitBySeq ? { turn_knobs: { fit_by_seq: true, classes: {} } } : {}),
  param_sets: { a: { model: "Small-4B", ctx_size: 32768 }, b: { model: "Emb", ctx_size: 8192 },
    c: { model: "Big-A", ctx_size: o.bigCtx ?? 131072, ...(o.fitBySeq ? { np: 4, kv_unified: 1 } : {}) } } });
const loadedOf = (bigCtx = 131072) => [
  { model_name: "Small-4B", type: "llm", status: "ready", recipe_options: { ctx_size: 32768 } },
  { model_name: "Emb", type: "embedding", status: "ready", recipe_options: { ctx_size: 8192 } },
  { model_name: "Big-A", type: "llm", status: "ready", recipe_options: { ctx_size: bigCtx } }];
let S;
const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
  const json = (v, s = 200, h = {}) => { res.writeHead(s, { "content-type": "application/json", ...h }); res.end(JSON.stringify(v)); };
  const u = req.url;
  if (u.endsWith("/models")) return json({ data: CAT.filter(m => !S.hide.includes(m.id)) });
  if (u.endsWith("/health")) return json({ status: "ok", max_models: { llm: -1 }, all_models_loaded: S.loaded, ...(S.memory ? { tillandsias_memory: S.memory } : {}) });
  if (u.endsWith("/system-info")) return S.memory ? json({ error: "refused" }, 403) : json({ devices: { gpu: { free_vram_gb: 2 } } });
  if (u.endsWith("/tokenize")) return json({ error: "no" }, 404);
  if (u.endsWith("/unload")) { const b = JSON.parse(raw); S.calls.push({ op: "unload", model: b.model_name }); S.loaded = S.loaded.filter(l => l.model_name !== b.model_name); return json({ ok: true }); }
  if (u.endsWith("/load")) { const b = JSON.parse(raw); S.calls.push({ op: "load", model: b.model_name, ctx: b.ctx_size ?? null });
    S.loaded = S.loaded.filter(l => l.model_name !== b.model_name).concat([{ model_name: b.model_name, type: b.model_name === "Emb" ? "embedding" : "llm", status: "ready", recipe_options: { ctx_size: b.ctx_size } }]);
    return json({ ok: true }); }
  if (u.endsWith("/chat/completions")) {
    const b = JSON.parse(raw); S.calls.push({ op: "chat", model: b.model }); S.bodies.push(raw);
    const step = S.chat.length ? S.chat.shift() : S.chatDefault;
    if (step === "busy") return json({ error: { message: "busy", type: "busy" }, retry_after: 0 }, 503, { "retry-after": "0" });
    if (step === "500") return json({ error: { message: "llama-server exited", type: "server_error" } }, 500);
    if (step === "cut") { res.writeHead(200, { "content-type": "text/event-stream" }); res.write('data: {"choices":[{"delta":{"content":"par"}}]}\n\n'); return setTimeout(() => res.socket.destroy(), 50); }
    return json({ model: b.model, choices: [{ message: { role: "assistant", content: "SERVED:" + b.model }, finish_reason: "stop" }] });
  }
  json({ error: "unknown " + u }, 404); }); });
await new Promise(r => stub.listen(0, "localhost", r));
const sport = stub.address().port;
const freePort = () => new Promise(r => { const s = net.createServer().listen(0, "localhost", () => { const p = s.address().port; s.close(() => r(p)); }); });
let n = 0;
async function scenario(prof, st, payload, extraEnv = {}) {
  n++; const d = `${dir}/s${n}`; mkdirSync(`${d}/home`, { recursive: true });
  writeFileSync(`${d}/roles.json`, JSON.stringify({ profiles: { cuda: prof } }));
  S = { loaded: st.loaded, chat: [...(st.chat || [])], chatDefault: st.chatDefault || "ok", hide: st.hide || [], memory: st.memory || null, calls: [], bodies: [] };
  for (let tries = 0; tries < 5; tries++) {
    const rp = await freePort(); let err = "";
    const env = { PATH, HOME: `${d}/home`, TMPDIR: `${d}/home`, LANG: "C.UTF-8", OPENCODE_ROUTER_PORT: String(rp),
      TILLANDSIAS_LEMONADE_URL: `http://localhost:${sport}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: "cuda",
      OPENCODE_ROUTER_ROLES_FILE: `${d}/roles.json`, OPENCODE_ROUTER_CLOUD_FILE: `${d}/cloud.none`,
      OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_BACKOFF_UNIT_MS: "1", OPENCODE_ROUTER_RETRY_ATTEMPTS: "3",
      OPENCODE_ROUTER_DECISION_FILE: `${d}/decisions.ndjson`, ...extraEnv };
    const p = spawn(process.execPath, [router], { env, stdio: ["ignore", "ignore", "pipe"] });
    p.stderr.on("data", c => err += c);
    let up = false;
    for (let i = 0; i < 150 && p.exitCode === null; i++) { try { if ((await fetch(`http://localhost:${rp}/health`)).ok) { up = true; break; } } catch {} await new Promise(s => setTimeout(s, 100)); }
    if (!up || /EADDRINUSE/.test(err)) { p.kill(); continue; }
    let r = { status: 0 };
    try {
      const x = await fetch(`http://localhost:${rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(30000),
        headers: { "content-type": "application/json" }, body: JSON.stringify(payload) });
      r = { status: x.status, refusal: x.headers.get("x-router-refusal"), model: x.headers.get("x-local-route-model") };
      try { const t = await x.text(); let j = null; try { j = JSON.parse(t); } catch {}
        r.code = j?.error?.code ?? null; r.msg = (j?.error?.message ?? "").slice(0, 300); r.content = j?.choices?.[0]?.message?.content ?? null;
      } catch (e) { r.bodyErr = String(e.message || e); }
    } catch (e) { r.err = String(e.message || e); }
    await new Promise(s => setTimeout(s, 300));
    p.kill();
    let decisions = []; try { decisions = readFileSync(`${d}/decisions.ndjson`, "utf8").trim().split("\n").filter(Boolean).map(l => JSON.parse(l)); } catch {}
    return { ...r, calls: S.calls, bodies: S.bodies.map(b => b.slice(0, 2000)), decisions };
  }
  return { status: -1, calls: [], bodies: [], decisions: [] };
}
const msg = (content) => ({ model: "think", messages: [{ role: "user", content }] });
// 2943-f7su: an over-limit turn after a short first exchange (its fixed part fits).
const msgLong = (content) => ({ model: "think", messages: [{ role: "user", content: "start" }, { role: "assistant", content: "ok" }, { role: "user", content }] });
const big = "x".repeat(180000); // ~60k tokens by chars/3
const outv = {};
outv.overflow = await scenario(profile({ bigCtx: 32768 }), { loaded: loadedOf(32768) }, msgLong(big));
outv.vision = await scenario(profile(), { loaded: loadedOf() }, { model: "think", messages: [{ role: "user", content: [
  { type: "text", text: "what is in this picture" }, { type: "image_url", image_url: { url: "data:image/png;base64,AAAA" } }] }] });
outv.busy = await scenario(profile({ roles: { CODE: ["Big-A", "Big-B"], THINK: ["Big-A", "Big-B"] } }), { loaded: loadedOf(), chat: ["busy", "busy"] }, msg("hello"));
outv.small = await scenario(profile({ roles: { FAST: ["Mid-6B"] } }), { loaded: loadedOf() }, { ...msg("hello"), model: "fast" });
outv.evict = await scenario(profile(), { loaded: [{ model_name: "Big-B", type: "llm", status: "ready", recipe_options: { ctx_size: 32768 } }] }, msg("hello"));
outv.wrongctx = await scenario(profile(), { loaded: loadedOf(32768) }, msg("hello"));
outv.retry = await scenario(profile(), { loaded: loadedOf(), chat: ["500"] }, msg("hello"));
outv.exhausted = await scenario(profile(), { loaded: loadedOf(), chatDefault: "500" }, msg("hello"));
outv.stream = await scenario(profile(), { loaded: loadedOf(), chat: ["cut"] }, { ...msg("hello"), stream: true });
outv.noctx = await scenario(profile({ bigCtx: 32768 }), { loaded: [loadedOf()[0]], hide: ["Big-B"] }, msgLong(big));
outv.kvu = await scenario(profile({ fitBySeq: true }), { loaded: loadedOf() }, msg("y".repeat(240000)));
outv.noclass = await scenario(profile(), { loaded: loadedOf().slice(1) }, { ...msg("write a sort function"), model: "auto" }, { OPENCODE_ROUTER_REAPPLY_GAP_MS: "0" });
// 2918-hy7e: Mid-6B at ctx 65536 is 6758 MiB of file (x 1.1) and 9216 of f16 cache (4896 at q8_0).
const relayed = (gpu, ram) => ({ ram: { total_mib: 63096, free_mib: ram }, gpus: [{ kind: "unified", total_mib: 48587, free_mib: gpu }] });
for (const [k, mem, kv] of [["relayFits", relayed(17000, 22000)], ["kvNofit", relayed(12000, 17000)], ["kvQ8", relayed(12000, 17000), { ctk: "q8_0", ctv: "q8_0" }],
  ["ramShort", relayed(17000, 12000)], ["relayNull", relayed(null, null)]]) {
  const prof = profile({ roles: { FAST: ["Mid-6B"] } });
  prof.param_sets.d = { model: "Mid-6B", ctx_size: 65536, ...(kv || {}) };
  outv[k] = await scenario(prof, { loaded: loadedOf(), memory: mem }, { ...msg("hello"), model: "fast" });
}
const plain = msg("hello");
outv.identical = await scenario(profile(), { loaded: loadedOf() }, plain);
outv.identical.expected = JSON.stringify({ ...plain, model: "Big-A" });
console.log(JSON.stringify(outv)); stub.close(); process.exit(0);
]==])

local run = proc.run({ argv = { "env", "-i", "PATH=" .. (env.get("PATH") or "/usr/bin:/bin"), "node", ABS .. "/drive.mjs",
    ROOT .. "/images/default/opencode-router.mjs", ABS, env.get("PATH") or "/usr/bin:/bin" }, timeout_ms = 300000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end

local function show(t) return type(t) == "table" and json.encode(t) or tostring(t) end
local function ops(t, op, model)
    local c = 0
    for _, x in ipairs((t or {}).calls or {}) do
        if x.op == op and (model == nil or x.model == model) then c = c + 1 end
    end
    return c
end
local function loadOf(t, model)
    for _, x in ipairs((t or {}).calls or {}) do if x.op == "load" and x.model == model then return x end end
    return nil
end
local function lastDecision(t)
    local d = (t or {}).decisions or {}
    return d[#d] or {}
end

local o = r.overflow
arm("1 OVERFLOW a turn past the resident ctx is refused (400 context_length_exceeded), nothing sent",
    o.status == 400 and o.code == "context_length_exceeded" and ops(o, "chat") == 0 and ops(o, "load") == 0, show(o))
local v = r.vision
arm("2 NO-SECOND an image turn stays on the resident large model, images stripped, no second large model, no load",
    v.status == 200 and ops(v, "chat", "Big-B") == 0 and ops(v, "chat", "Big-A") == 1 and ops(v, "load") == 0
        and not tostring((v.bodies or {})[1] or ""):find("image_url", 1, true)
        and lastDecision(v).note == "router:vision-unavailable-resident-only", show(v))
local b = r.busy
arm("3 BUSY a busy primary is retried; the non-resident large fallback is never asked",
    b.status == 200 and ops(b, "chat", "Big-A") == 3 and ops(b, "chat", "Big-B") == 0 and ops(b, "load") == 0, show(b))
local s = r.small
arm("4 SMALL-NOFIT a small model bigger than the free VRAM is never loaded; the resident model serves",
    s.status == 200 and ops(s, "chat", "Mid-6B") == 0 and ops(s, "load") == 0 and ops(s, "chat") == 1, show(s))
local e = r.evict
arm("5 EVICT-ALL drift (only a stray large model resident) is detected and logged; the forge loads and unloads nothing (FORGE-ROUTER-8) and the turn stays on what is resident",
    e.status == 200 and ops(e, "load") == 0 and ops(e, "unload") == 0 and ops(e, "chat", "Big-A") == 0
        and lastDecision(e).reapplied == 0, show(e))
local w = r.wrongctx
arm("6 WRONG-CTX the main model at the wrong ctx is detected as drift; no forge load, the turn is served by the resident model",
    w.status == 200 and ops(w, "load") == 0 and ops(w, "unload") == 0 and lastDecision(w).reapplied == 0, show(w))
local t = r.retry
local td = lastDecision(t)
arm("7 RETRY-OK a 500 then a 200 is served; router.decision logs attempt, backoff_ms and retry_reason",
    t.status == 200 and ops(t, "chat") == 2 and td.attempt == 1 and type(td.backoff_ms) == "number" and td.retry_reason == "5xx", show(t))
local x = r.exhausted
arm("8 EXHAUSTED a persistent 500 is a named 503 refusal after exactly 4 tries",
    x.status == 503 and x.refusal == "upstream-retries-exhausted" and ops(x, "chat") == 4
        and tostring(x.msg or ""):find("refused:upstream-retries-exhausted", 1, true) ~= nil, show(x))
local st = r.stream
arm("9 STREAM control: a stream cut after its first bytes is not retried", ops(st, "chat") == 1, show(st))
local q = r.noclass
local qd = lastDecision(q)
arm("13 NO-CLASSIFIER the classifier not resident: nothing is loaded, the turn goes to the resident primary as CODE, classifier_absent logged",
    q.status == 200 and ops(q, "load") == 0 and ops(q, "chat", "Small-4B") == 0 and ops(q, "chat", "Big-A") == 1
        and qd.classifier_absent == true and qd.class == "CODE", show(q))
local i = r.identical
arm("10 IDENTICAL control: nothing failing, the body is byte-identical and nothing is loaded",
    i.status == 200 and (i.bodies or {})[1] == i.expected and ops(i, "load") == 0 and ops(i, "unload") == 0, show(i))

local nc = r.noctx
arm("11 UNKNOWN-CTX a model with no context_length is never chosen for a turn past the default (fail closed)",
    ops(nc, "chat", "NoCtx") == 0 and ops(nc, "chat") == 0 and nc.status == 400 and nc.code == "context_length_exceeded", show(nc))
local k = r.kvu
arm("12 KVU-SEQ an ~80k turn fits the resident kv-unified 131072 model by its whole pool, never a second large model",
    k.status == 200 and ops(k, "chat", "Big-A") == 1 and ops(k, "chat", "Big-B") == 0 and ops(k, "load") == 0, show(k))

local function small(name, t, served)
    arm(name, t.status == 200 and ops(t, "chat") == 1 and ops(t, "chat", "Mid-6B") == (served and 1 or 0) and ops(t, "load") == 0, show(t))
end
small("14 RELAY-FITS the free memory a relay reports in /health is used: file and context cache fit, the small model serves", r.relayFits, true)
small("15 KV-NOFIT the file fits but file plus context cache does not: never loaded, the resident model serves", r.kvNofit, false)
small("16 KV-Q8 a q8_0 cache fits where an f16 one does not", r.kvQ8, true)
small("17 RAM-SHORT on unified memory the smaller of free GPU memory and free RAM decides", r.ramShort, false)
small("18 RELAY-NULL control: an unreadable figure does not fit", r.relayNull, false)

-- Order 2953-a6cq: ONE context-cache table (kv_mib_per_1k_f16 in the role map).
-- 19 KV-SHARED  the lane's rendered table is exactly the role map's
-- 20 KV-PARITY  the router's kvMib and the lane's _tll_kv_per_1k give the same
--               cache need for Qwen4, the 4B and the embedder at f16 and q8_0
local ROLES = ROOT .. "/images/default/local-models-roles.json"
local LANE = ROOT .. "/images/inference/lemonade-lane.sh"
local KV_MODELS = { "Qwen4-35B-A3B-GGUF", "Qwen3-4B-Instruct-2507-GGUF", "Qwen3-Embedding-4B-GGUF" }
local KV_TYPES = { f16 = "-ngl 99", q8_0 = "-fa on -ctk q8_0 -ctv q8_0 --parallel 4" }
local router_src = fs.read(ROOT .. "/images/default/opencode-router.mjs") or ""
local a = router_src:find("function loadKvTable()", 1, true)
local b = router_src:find("// Whether sending to `model`", 1, true)
fs.write(REL .. "/kvparity.mjs", 'import { readFileSync } from "node:fs";\nlet PROFILE = {};\n'
    .. (a and b and router_src:sub(a, b - 1) or "throw new Error('kvMib not found');\n"):gsub("import%.meta%.url", "'file:///nonexistent/'")
    .. [==[
const [models, types] = JSON.parse(process.argv[2]);
const out = { table: KV_TABLE, need: {} };
for (const id of models) for (const [t, args] of Object.entries(types)) {
  PROFILE = { param_sets: {}, llamacpp_args: { [id]: args } };
  out.need[`${id}|${t}`] = kvMib(id, 65536);
}
console.log(JSON.stringify(out));
]==])
local rk = proc.run({ argv = { "node", ABS .. "/kvparity.mjs", json.encode({ KV_MODELS, KV_TYPES }) },
    env = { PATH = env.get("PATH") or "", OPENCODE_ROUTER_ROLES_FILE = ROLES }, timeout_ms = 30000 })
local rj = (rk.code == 0 and json.parse(text.trim(rk.stdout or ""))) or { table = {}, need = {} }
local lane_src = fs.read(LANE) or ""
local lane_tbl = {}
for k, v in (lane_src:match("TILLANDSIAS_LANE_KV_MIB_PER_1K_F16_DEFAULT='([^']*)'") or ""):gmatch("([^|\n]+)|([0-9.]+)") do
    lane_tbl[k] = tonumber(v)
end
local same, nkeys = true, 0
for k, v in pairs(rj.table or {}) do
    nkeys = nkeys + 1
    if lane_tbl[k] ~= tonumber(v) then same = false end
end
for k in pairs(lane_tbl) do if (rj.table or {})[k] == nil then same = false end end
arm("19 KV-SHARED the lane's rendered KV table equals the role map's kv_mib_per_1k_f16",
    same and nkeys >= 2 and lane_tbl.default ~= nil, json.encode({ roles = rj.table, lane = lane_tbl, err = rk.stderr }))
local lines = { ". '" .. LANE .. "' >/dev/null 2>&1 || exit 3" }
for _, m in ipairs(KV_MODELS) do
    for t, args in pairs(KV_TYPES) do
        lines[#lines + 1] = "printf '%s %s ' '" .. m .. "|" .. t .. "' \"$(_tll_kv_per_1k '" .. m .. "' '" .. args .. "')\"; echo"
    end
end
fs.write(REL .. "/kvlane.sh", table.concat(lines, "\n") .. "\n")
local lk = proc.run({ argv = { require("common.fixture").posix_shell(), ABS .. "/kvlane.sh" }, env = { PATH = env.get("PATH") or "" }, timeout_ms = 30000 })
local agree, seen, diff = true, 0, {}
for key, per1k in (lk.stdout or ""):gmatch("(%S+) ([0-9.]+)") do
    seen = seen + 1
    local lane_need = 65536 / 1024 * tonumber(per1k)
    local router_need = tonumber((rj.need or {})[key])
    if not router_need or math.abs(lane_need - router_need) > 0.01 then
        agree = false; diff[#diff + 1] = key .. " lane=" .. lane_need .. " router=" .. tostring(router_need)
    end
end
arm("20 KV-PARITY router and lane compute the same context-cache need for 3 models x f16/q8_0 (4B q8_0 = 76.5 MiB/1k)",
    agree and seen == 6 and math.abs(tonumber((rj.need or {})["Qwen3-4B-Instruct-2507-GGUF|q8_0"] or 0) - 64 * 76.5) < 0.01,
    table.concat(diff, "; ") .. " seen=" .. seen .. " " .. (lk.stderr or ""))

-- Order 2976-aghe: 21 CLASSIFIER-CACHE-RAM. macuahuitl 2026-12-19: the default
-- prompt cache grew ~134 MiB a classifier prompt with no plateau; 2048 MiB holds
-- ~15 recent prompts. Both copies (role-map param_set, lane resident line) carry it.
local roles_j = json.parse(fs.read(ROLES) or "{}") or {}
local cuda = ((roles_j.profiles or {})["linux-cuda"] or {}).param_sets or {}
local role_cram, role_n = nil, 0
for _, ps in pairs(cuda) do
    if ps.model == "Qwen3-4B-Instruct-2507-GGUF" and ps.ngl == 0 then role_cram = ps.cache_ram; role_n = role_n + 1 end
end
local lane_line = lane_src:match("\nQwen3%-4B%-Instruct%-2507%-GGUF|[0-9]+|([^\n]*)") or ""
local lane_cram = tonumber(lane_line:match("%-%-cache%-ram (%d+)") or "")
arm("21 CLASSIFIER-CACHE-RAM the linux-cuda CPU classifier's prompt cache is 2048 MiB in the role map and the lane",
    role_n == 1 and role_cram == 2048 and lane_cram == 2048 and lane_line:find("-ngl 0 ", 1, true) ~= nil,
    json.encode({ role_n = role_n, role = role_cram, lane = lane_line }))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
