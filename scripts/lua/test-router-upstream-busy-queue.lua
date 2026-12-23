#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2956-pgqh, spec:inference-policy-router
--
-- test-router-upstream-busy-queue.lua — the forge router (opencode-router.mjs)
-- queues a host relay's 429 lane-concurrency-cap instead of surfacing it, and
-- never calls Lemonade unreachable because one of its own probes stalled.
-- doris 2026-12-19: four turns at once through the Windows host relay; three
-- answered 503 "Lemonade is unreachable" after 5, 10 and 15 s (the relay's
-- refresh_lanes lock stalled /models, then released the herd into the cap).
--   1 CAP-TWICE    the chat send answers 429 lane-concurrency-cap twice, then
--                  200: the turn is served, with router:upstream-busy-wait notes
--   2 CAP-FOREVER  429 lane-concurrency-cap on every send: after the bound ONE
--                  400 router_refused_final refused:router:upstream-busy:<n>,
--                  never a 503
--   3 HEALTH-HANG  /health hangs while chat works: the turn is served on the
--                  last good probe, note router:probe-stale:<age_s>
--   4 COALESCE     eight concurrent turns (four on the Experts lane, which skips
--                  serial()): at most one /health and one /models in flight
--   5 CONTROL      a normal turn's upstream body is byte-identical and its
--                  decision carries neither new note
--   6 CLOSED       every chat send's connection closes with no status line
--                  (the relay past its 60 s stale bound, doris #2562): bounded
--                  retries, then ONE 400 router_refused_final
--                  refused:router:upstream-unreachable:<n>, never a 503
-- A stub Lemonade on an OS-assigned localhost port, and the real router.
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-upstream-busy-queue.lua
-- Verdict: ok:router-upstream-busy-queue:<n> arms | violation:router-upstream-busy-queue:<n>-failed

local NAME = "router-upstream-busy-queue"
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

local REL = "target/plan-scratch/router-upstream-busy-queue-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import net from "node:net"; import { spawn } from "node:child_process";
import { writeFileSync, readFileSync, mkdirSync } from "node:fs";
const [router, dir, PATH] = process.argv.slice(2);
const M = "Warm-9B";
const CAP = "refused:lemonade-relay:lane-concurrency-cap\nhint: wait for this lane's other requests to finish\n";
const S = { capLeft: 0, close: false, hang: false, delay: 0, inflight: { "/health": 0, "/models": 0 }, max: { "/health": 0, "/models": 0 }, bodies: [] };
const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", async () => {
  const json = (v, s = 200) => { res.writeHead(s, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
  const probe = async (key, v) => {
    if (key === "/health" && S.hang) return; // never answers
    S.inflight[key]++; S.max[key] = Math.max(S.max[key], S.inflight[key]);
    if (S.delay) await new Promise(r => setTimeout(r, S.delay));
    S.inflight[key]--; json(v);
  };
  const u = req.url;
  if (u.endsWith("/models")) return probe("/models", { data: [{ id: M, context_length: 65536, downloaded: true, labels: ["chat", "tool-calling"], recipe: "llamacpp", size: 9 }] });
  if (u.endsWith("/health")) return probe("/health", { status: "ok", max_models: { llm: -1 }, all_models_loaded: [{ model_name: M, type: "llm", status: "ready", recipe_options: { ctx_size: 65536 } }] });
  if (u.endsWith("/chat/completions")) {
    S.bodies.push(raw);
    if (S.close) return req.socket.destroy();
    if (S.capLeft !== 0) { if (S.capLeft > 0) S.capLeft--; res.writeHead(429, { "content-type": "text/plain" }); return res.end(CAP); }
    return json({ model: M, choices: [{ message: { role: "assistant", content: "SERVED:" + M }, finish_reason: "stop" }] });
  }
  json({ error: "unknown " + u }, 404); }); });
await new Promise(r => stub.listen(0, "localhost", r));
const sport = stub.address().port;
const freePort = () => new Promise(r => { const s = net.createServer().listen(0, "localhost", () => { const p = s.address().port; s.close(() => r(p)); }); });
mkdirSync(`${dir}/home`, { recursive: true });
writeFileSync(`${dir}/roles.json`, JSON.stringify({ profiles: { t: { max_resident: 5, chat_ctx_size: 65536, roles: { THINK: [M] } } } }));
const decisions = `${dir}/decisions.ndjson`;
let p, rp, err = "";
for (let tries = 0; tries < 5; tries++) {
  rp = await freePort(); err = "";
  const env = { PATH, HOME: `${dir}/home`, TMPDIR: `${dir}/home`, LANG: "C.UTF-8", OPENCODE_ROUTER_PORT: String(rp),
    TILLANDSIAS_LEMONADE_URL: `http://localhost:${sport}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: "t",
    OPENCODE_ROUTER_ROLES_FILE: `${dir}/roles.json`, OPENCODE_ROUTER_CLOUD_FILE: `${dir}/cloud.none`,
    OPENCODE_ROUTER_FIRST_TURN_FILE: `${dir}/none.json`, OPENCODE_ROUTER_RECOVERABLE_FILE: `${dir}/recoverable`,
    OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_BACKOFF_UNIT_MS: "1", OPENCODE_ROUTER_DECISION_FILE: decisions };
  p = spawn(process.execPath, [router], { env, stdio: ["ignore", "ignore", "pipe"] });
  p.stderr.on("data", c => err += c);
  let up = false;
  for (let i = 0; i < 150 && p.exitCode === null; i++) { try { if ((await fetch(`http://localhost:${rp}/health`)).ok) { up = true; break; } } catch {} await new Promise(s => setTimeout(s, 100)); }
  if (up && !/EADDRINUSE/.test(err)) break;
  p.kill(); p = null;
}
if (!p) { console.log(JSON.stringify({ fatal: "router did not start: " + err.slice(0, 300) })); process.exit(0); }
const lines = () => { try { return readFileSync(decisions, "utf8").trim().split("\n").filter(Boolean).map(l => JSON.parse(l)); } catch { return []; } };
const payload = (extra = {}) => ({ model: "think", messages: [{ role: "user", content: "hello" }], ...extra });
const turn = async (pl = payload()) => {
  const before = S.bodies.length, seen = lines().length;
  const x = await fetch(`http://localhost:${rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(60000),
    headers: { "content-type": "application/json" }, body: JSON.stringify(pl) });
  const body = await x.text(); let j = null; try { j = JSON.parse(body); } catch {}
  await new Promise(s => setTimeout(s, 50));
  const d = lines().slice(seen);
  return { status: x.status, refusal: x.headers.get("x-router-refusal"), retry: x.headers.get("retry-after"), code: j?.error?.code ?? null,
    msg: j?.error?.message ?? null, content: j?.choices?.[0]?.message?.content ?? null, sent: S.bodies.slice(before), note: d.map(e => e.note || "").join("+") };
};
const out = {};
const plain = payload();
out.control = await turn(plain);
out.control.same = out.control.sent[0] === JSON.stringify({ ...plain, model: M });
out.control.sent = out.control.sent.length;
S.capLeft = 2; out.capTwice = await turn(); out.capTwice.sent = out.capTwice.sent.length;
S.capLeft = -1; out.capForever = await turn(); out.capForever.sent = out.capForever.sent.length; S.capLeft = 0;
S.hang = true; out.hang = await turn(); out.hang.sent = out.hang.sent.length; S.hang = false;
S.close = true; out.closed = await turn(); out.closed.sent = out.closed.sent.length; S.close = false;
S.delay = 300;
const many = await Promise.all([0, 1, 2, 3].flatMap(() => [turn(), turn(payload({ lane: "expert" }))]));
S.delay = 0;
out.coalesce = { statuses: many.map(t => t.status), max: S.max };
p.kill();
out.log = err.slice(-1500);
console.log(JSON.stringify(out)); stub.close(); process.exit(0);
]==])

local run = proc.run({ argv = { "env", "-i", "PATH=" .. (env.get("PATH") or "/usr/bin:/bin"), "node", ABS .. "/drive.mjs",
    ROOT .. "/images/default/opencode-router.mjs", ABS, env.get("PATH") or "/usr/bin:/bin" }, timeout_ms = 240000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" or r.fatal then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300) .. " " .. tostring(okj and r and r.fatal or ""))
end

local function show(t) return type(t) == "table" and json.encode(t) or tostring(t) end
local function has(s, needle) return tostring(s or ""):find(needle, 1, true) ~= nil end
local function count(s, needle)
    local n, i = 0, 1
    while true do local a, b = tostring(s or ""):find(needle, i, true); if not a then return n end; n = n + 1; i = b + 1 end
end

local c2 = r.capTwice or {}
arm("1 CAP-TWICE 429 lane-concurrency-cap twice then 200: served, two router:upstream-busy-wait notes",
    c2.status == 200 and has(c2.content, "SERVED:Warm-9B") and c2.sent == 3 and count(c2.note, "router:upstream-busy-wait:") >= 2, show(c2))
local cf = r.capForever or {}
arm("2 CAP-FOREVER cap on every send: one 400 router_refused_final refused:router:upstream-busy:<n> after the bound, never 503",
    cf.status == 400 and cf.code == "router_refused_final" and tostring(cf.refusal or ""):match("^refused:router:upstream%-busy:%d+$") ~= nil
        and type(cf.retry) ~= "string" and not has(cf.msg, "503") and not has(cf.msg, "unreachable") and (cf.sent or 0) >= 2, show(cf))
local h = r.hang or {}
arm("3 HEALTH-HANG /health hangs, chat works: served on the last good probe, note router:probe-stale",
    h.status == 200 and has(h.content, "SERVED:Warm-9B") and has(h.note, "router:probe-stale:"), show(h))
local co = r.coalesce or {}
local all200 = type(co.statuses) == "table" and #co.statuses == 8
for _, s in ipairs(co.statuses or {}) do if s ~= 200 then all200 = false end end
arm("4 COALESCE eight concurrent turns (four Experts-lane): all served, at most one /health and one /models in flight",
    all200 and (co.max or {})["/health"] == 1 and (co.max or {})["/models"] == 1, show(co))
local ct = r.control or {}
arm("5 CONTROL a normal turn: byte-identical upstream body, no busy-wait or probe-stale note",
    ct.status == 200 and ct.same == true and ct.sent == 1 and not has(ct.note, "upstream-busy") and not has(ct.note, "probe-stale"), show(ct))

local cl = r.closed or {}
arm("6 CLOSED a chat connection closed with no status line: bounded retries, one 400 router_refused_final refused:router:upstream-unreachable:<n>, never 503",
    cl.status == 400 and cl.code == "router_refused_final" and tostring(cl.refusal or ""):match("^refused:router:upstream%-unreachable:%d+$") ~= nil
        and type(cl.retry) ~= "string" and (cl.sent or 0) >= 2 and (cl.sent or 0) <= 5, show(cl))

if #failed > 0 then out.line("router log tail: " .. tostring(r.log or ""):sub(-800)) end
proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
