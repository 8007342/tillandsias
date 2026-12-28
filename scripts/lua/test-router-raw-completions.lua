#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:3011-bx8e, spec:inference-policy-router
--
-- test-router-raw-completions.lua — the forge router serves a bare prompt on a
-- named lane at POST /v1/completions. A prover takes a proof state and returns
-- one tactic, so no chat template may touch the prompt. The lane's model id
-- never appears in a reply: agents do not see backends.
-- Arms (live, against a stub Lemonade):
--   1 ANSWER  the prompt arrives unchanged, for the lane's model, and the answer
--             names the lane (trunk: 404)
--   2 STREAM  a streamed answer arrives as it is written, and an id split over
--             two chunks is still replaced
--   3 LIST    GET /v1/models names the lane and not the model id
--   4 NAMES   the raw id, a chat role and an unknown name are refused, and
--             nothing is sent to Lemonade
--   5 CHAT    a chat turn that names the lane is refused, not given to another model
--   6 SLOT    two prompts on a one-slot model run one at a time, both served
--   7 LEAVES  a caller that leaves ends the request to Lemonade at once
--   8 COLD    a model that is not loaded and does not fit beside a large one is
--             refused with 503 and Retry-After, and nothing is sent
--   9 BROKEN  an answer cut off part way is a broken connection, not an end
--  10 ERROR   an error from Lemonade keeps its status and hides the id
--  11 SPAN    router.decision records the lane and the model that answered
--  12 SHIPPED the linux-cuda profile has the bfs-prover lane
--  13 REMEDY  every refusal names the request to send instead
--  14 TURN    (3013-qq2x) every reply, raw, chat, streamed or refused, carries
--             the id of its own router.decision record, and no two share one
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-raw-completions.lua
-- Verdict: ok:router-raw-completions:<n> arms | violation:router-raw-completions:<n>-failed

local fixture = require "common.fixture"
local NAME = "router-raw-completions"
local T = fixture.new(NAME)
local ROOT = fixture.repo_root()
local ROUTER = "images/default/opencode-router.mjs"
if proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 }).code ~= 0 then
    verdict.could_not_run(NAME, "node not on PATH (every arm is live)")
end

local ID = "user.Prover-7B-Q4"
local dir = T:scratch()
fs.write(dir.rel .. "/roles.json", json.encode({ profiles = { test = { max_resident = 3, fat = { "Big" },
    raw_lanes = { prover = ID, missing = "user.Not-Downloaded" }, roles = { CODE = { "Big" }, FAST = { "Big" } } } } }))

-- One node driver holds the stub, starts the router and runs every case.
-- Prints one JSON line of results.
fs.write(dir.rel .. "/drive.mjs", [==[
import http from "node:http";
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
const [router, roles, ID] = process.argv.slice(2);
const wait = ms => new Promise(r => setTimeout(r, ms));
const until = async (f, ms = 5000) => { for (let t = 0; t < ms && !f(); t += 20) await wait(20); return f(); };
let loaded = ["Big", ID], posts = [], open = 0, most = 0, left = false;
const json = (res, code, v) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
const stub = http.createServer((req, res) => {
  let raw = ""; req.on("data", c => raw += c); req.on("end", async () => {
    if (req.url.endsWith("/models")) return json(res, 200, { data: [["Big", 30], [ID, 5]].map(([id, size]) =>
      ({ id, size, downloaded: true, labels: ["chat", "tool-calling"], recipe: "llamacpp", context_length: 32768 })) });
    if (req.url.endsWith("/health")) return json(res, 200, { status: "ok", max_models: { llm: 3 },
      all_models_loaded: loaded.map(id => ({ model_name: id, type: "llm", status: "ready" })) });
    if (req.method !== "POST") return json(res, 404, {});
    const b = JSON.parse(raw); posts.push({ url: req.url, body: b });
    const line = text => `data: ${JSON.stringify({ model: ID, choices: [{ text }] })}\n\n`;
    if (b.prompt === "silent") return res.on("close", () => { left = true; });
    if (b.prompt === "bad") return json(res, 400, { error: { message: `${ID} cannot` } });
    if (b.prompt === "cut") { res.writeHead(200, { "content-type": "text/event-stream" }); res.write(line("par")); await wait(100); return res.destroy(); }
    if (b.stream) {
      res.writeHead(200, { "content-type": "text/event-stream" });
      const second = line("flow"), at = second.indexOf(ID) + 6;
      res.write(line("exact ")); await wait(500);
      res.write(second.slice(0, at)); await wait(100); res.write(second.slice(at));
      return res.end("data: [DONE]\n\n");
    }
    open++; most = Math.max(most, open); await wait(200); open--;
    json(res, 200, { model: ID, choices: [{ text: "exact foo" }], usage: { prompt_tokens: 7, completion_tokens: 3 } });
  });
});
await new Promise(r => stub.listen(0, "127.0.0.1", r));
const spare = http.createServer(); await new Promise(r => spare.listen(0, "127.0.0.1", r));
const rp = spare.address().port; await new Promise(r => spare.close(r));
const env = { PATH: process.env.PATH, SystemRoot: process.env.SystemRoot, OPENCODE_ROUTER_PORT: String(rp),
  TILLANDSIAS_LEMONADE_URL: `http://127.0.0.1:${stub.address().port}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: "test",
  OPENCODE_ROUTER_BACKOFF_UNIT_MS: "5", OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_CLOUD_FILE: roles + ".none",
  OPENCODE_ROUTER_DECISION_FILE: roles + ".dec" };
for (const k of Object.keys(env)) if (env[k] === undefined) delete env[k];
const r = spawn(process.execPath, [router], { env, stdio: "ignore" });
const at = `http://localhost:${rp}`;
for (let i = 0; i < 100; i++) { try { if ((await fetch(at + "/health")).ok) break; } catch {} await wait(100); }
const PROMPT = "  h : a = b\n\u22a2 b = a :::";
const ask = (body, o = {}) => fetch(at + (o.path || "/v1/completions"), { method: "POST", headers: { "content-type": "application/json" },
  signal: o.signal ?? AbortSignal.timeout(10000), body: JSON.stringify(body) });
const read = async x => ({ status: x.status, text: await x.text(), retry: x.headers.get("retry-after"), headers: JSON.stringify([...x.headers]) });
const out = {};
out.answer = { ...await read(await ask({ model: "prover", prompt: PROMPT, max_tokens: 9 })), sent: posts };
out.same = posts[0]?.body.prompt === PROMPT;
posts = [];
{ const x = await ask({ model: "prover", prompt: "s", stream: true }); const began = Date.now(); let text = "", first = -1; const d = new TextDecoder();
  for await (const c of x.body) { if (first < 0) first = Date.now() - began; text += d.decode(c, { stream: true }); }
  out.stream = { status: x.status, text, first, total: Date.now() - began }; }
out.list = await (await fetch(at + "/v1/models")).text();
posts = []; out.names = [];
for (const model of [ID, "code", "nobody", ""]) out.names.push((await ask({ model, prompt: "x" })).status);
out.namesSent = posts.length;
out.nameText = await (await ask({ model: "nobody", prompt: "x" })).text();
out.chat = { ...await read(await ask({ model: "prover", messages: [{ role: "user", content: "x" }] }, { path: "/v1/chat/completions" })), sent: posts.length };
most = 0; out.slot = { ok: (await Promise.all(["a", "b"].map(p => ask({ model: "prover", prompt: p })))).map(x => x.status) }; out.slot.most = most;
{ posts = []; const c = new AbortController(); const gone = ask({ model: "prover", prompt: "silent" }, { signal: c.signal }).catch(() => null);
  await until(() => posts.length); const t = Date.now(); c.abort(); await gone; await until(() => left, 2000); out.leaves = { left, ms: Date.now() - t }; }
loaded = ["Big"]; posts = []; out.cold = { ...await read(await ask({ model: "prover", prompt: "x" })), sent: posts.length };
out.gone = await read(await ask({ model: "missing", prompt: "x" }));
loaded = ["Big", ID];
try { const x = await ask({ model: "prover", prompt: "cut", stream: true }); out.broken = { ended: true, text: await x.text() }; } catch (e) { out.broken = { ended: false }; }
out.error = await read(await ask({ model: "prover", prompt: "bad" }));
{ const turn = async (body, path) => { const x = await ask(body, { path }); await x.text(); return { id: x.headers.get("x-local-route-turn"), status: x.status }; };
  const chat = { messages: [{ role: "user", content: "x" }] }, at = "/v1/chat/completions";
  out.turns = [await turn({ model: "prover", prompt: "x" }), await turn({ model: "prover", prompt: "x", stream: true }),
    await turn({ model: "code", ...chat }, at), await turn({ model: "code", ...chat, stream: true }, at)];
  loaded = ["Big"]; out.turns.push(await turn({ model: "prover", prompt: "x" })); loaded = ["Big", ID]; }
await wait(100); try { out.spans = readFileSync(roles + ".dec", "utf8").trim().split("\n").map(l => JSON.parse(l)); } catch { out.spans = []; }
console.log(JSON.stringify(out)); r.kill(); stub.close(); process.exit(0);
]==])

local run = proc.run({ argv = { "node", dir.abs .. "/drive.mjs", ROOT .. "/" .. ROUTER, dir.abs .. "/roles.json", ID }, timeout_ms = 90000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    T:refuse("driver", "rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 400))
end
local function has(s, needle) return (s or ""):find(needle, 1, true) ~= nil end
local function got(v) return json.encode(v):sub(1, 500) end

local sent = r.answer.sent[1] or { body = {} }
T:arm("1 ANSWER the prompt arrives unchanged and the answer names the lane",
    r.answer.status == 200 and r.same and #r.answer.sent == 1 and sent.url == "/api/v1/completions" and sent.body.model == ID
        and sent.body.max_tokens == 9 and sent.body.messages == nil and has(r.answer.text, "exact foo")
        and has(r.answer.text, '"prover"') and not has(r.answer.text .. r.answer.headers, ID), got(r.answer))
T:arm("2 STREAM the answer arrives as it is written, with no id in it",
    r.stream.status == 200 and r.stream.total - r.stream.first > 300 and has(r.stream.text, "exact ") and has(r.stream.text, "flow")
        and has(r.stream.text, "[DONE]") and not has(r.stream.text, ID), got(r.stream))
T:arm("3 LIST the list names the lane and not the model", has(r.list, '"prover"') and not has(r.list, ID), r.list)
T:arm("4 NAMES a raw id, a chat role and an unknown name are refused and nothing is sent",
    json.encode(r.names) == "[404,404,404,404]" and r.namesSent == 0, got(r.names) .. " sent " .. r.namesSent)
T:arm("5 CHAT a chat turn that names the lane is refused", r.chat.status == 400 and r.chat.sent == 0 and has(r.chat.text, "/v1/completions"), got(r.chat))
T:arm("6 SLOT two prompts on one slot run one at a time", json.encode(r.slot.ok) == "[200,200]" and r.slot.most == 1, got(r.slot))
T:arm("7 LEAVES a caller that leaves ends the request at once", r.leaves.left and r.leaves.ms < 1000, got(r.leaves))
T:arm("8 COLD a model that does not fit is refused and nothing is sent",
    r.cold.status == 503 and r.cold.retry ~= nil and r.cold.sent == 0 and not has(r.cold.text, ID), got(r.cold))
T:arm("9 BROKEN a cut answer does not read as a finished one", r.broken.ended == false, got(r.broken))
T:arm("10 ERROR keeps its status and hides the id", r.error.status == 400 and has(r.error.text, "prover cannot") and not has(r.error.text, ID), got(r.error))
local span = r.spans[1] or {}
T:arm("11 SPAN the record names the lane, the model and the tokens",
    span.class == "raw:prover" and span.model == ID and span.outcome == "ok" and span.tokens_in == 7 and span.tokens_out == 3, got(span))
local shipped = json.parse(fs.read("images/default/local-models-roles.json")).profiles["linux-cuda"].raw_lanes or {}
T:arm("12 SHIPPED linux-cuda has the bfs-prover lane", type(shipped["bfs-prover"]) == "string", got(shipped))
T:arm("13 REMEDY every refusal names the request to send instead",
    has(r.nameText, "prover") and has(r.nameText, "POST /v1/chat/completions")
        and has(r.chat.text, "POST /v1/completions") and has(r.chat.text, 'prompt')
        and has(r.cold.text, "try again") and r.gone.status == 404 and has(r.gone.text, "GET /v1/models"),
    got({ r.gone, r.cold.text:sub(1, 120) }))
local by, ids = {}, {}
for _, s in ipairs(r.spans) do by[s.trace] = s.model end
local want, all = { ID, ID, "Big", "Big", ID }, #r.turns == 5
for i, t in ipairs(r.turns) do
    all = all and t.id ~= nil and not ids[t.id or ""] and by[t.id or ""] == want[i]
    ids[t.id or ""] = true
end
T:arm("14 TURN every reply carries the id of its own record", all and r.turns[5].status == 503, got(r.turns) .. got(by))
T:finish()
