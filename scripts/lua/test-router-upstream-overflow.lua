#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2952-5rcx, order:2965-g4cx, spec:inference-policy-router
--
-- test-router-upstream-overflow.lua — macuahuitl 2026-12-18 23:20Z: a
-- demon_attack `opencode run` lane (OpenCode 1.19.6, Qwen4-35B-A3B per-slot
-- 131072) filled the slot DURING generation (n_tokens 131071, truncated), the
-- tool call was cut mid-JSON ("JSON Parse error: Unterminated string"), the
-- next request was 131783 > 131072, llama-server's exceed_context_size_error
-- reached OpenCode raw, `opencode run` exited 1 and the lane was torn down.
--
-- OpenCode 1.19.6's classification is replayed (pinned opencode-linux-x64-1.19.6):
-- an HTTP error is an overflow when its message matches the overflow list, its
-- status is 413 or error.code is context_length_exceeded; an IN-STREAM {error}
-- chunk is an overflow only when its error.message parses as
-- {type:"error",error:{code:"context_length_exceeded"}} (the default branch of
-- its error parser), else it is unknown and the run stops.
--
-- A stub Lemonade on an OS-assigned localhost port, and the real router:
--   1 UPSTREAM-400     an upstream 400 exceed_context_size_error is answered in
--                      the overflow shape, never passed raw
--   2 UPSTREAM-STREAM  the same error inside a 200 event stream (Lemonade's
--                      streamed answer) is a 400 in the overflow shape
--   3 CONSERVATIVE     no /tokenize, Qwen4 resident: a turn whose chars/3
--                      estimate is under 131072 but whose conservative count
--                      is over is caught (overflow shape), never sent
--   4 TRIM-TO-FIT      a normal turn over the per-slot limit is trimmed and
--                      sent: system, the latest user message and the latest
--                      tool result whole, the older tool result head+tail;
--                      note router:turn-trimmed with bytes before and after
--   5 MAX-TOKENS-CAP   a ~120k turn asking max_tokens 32000 is sent with
--                      max_tokens at most the room left in the 131072 slot
--   6 TRUNCATED-CALL   finish_reason "length" inside a tool call (JSON and
--                      streamed) is the overflow shape OpenCode compacts on,
--                      never a success; note router:truncated-tool-call
--   7 RESERVE          Qwen4's limit.output is 16384 and OpenCode's trigger
--                      (limit.input - min(20000, limit.output)) is <= 100000,
--                      live and written
--   8 IDENTICAL        control: an in-budget turn's body is byte-identical
--   9 GUESSED-NO-WAIVER (2965-g4cx, macuahuitl 2026-12-19 06:34Z) a CODE model
--                      with no param_set, downloaded but not resident (its
--                      262144 is chat_ctx_size taken as one slot), does not
--                      waive Qwen4's per-slot guard: the turn is trimmed
-- Arms 2-7 are red on linux-next before 2952-5rcx (1 and 8 hold).
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-upstream-overflow.lua
-- Verdict: ok:router-upstream-overflow:<n> arms | violation:router-upstream-overflow:<n>-failed

local NAME = "router-upstream-overflow"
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

local REL = "target/plan-scratch/router-upstream-overflow-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import net from "node:net"; import { spawn, execFile } from "node:child_process";
import { promisify } from "node:util";
import { writeFileSync, readFileSync, mkdirSync } from "node:fs";
const [router, lib, realRoles, dir, PATH] = process.argv.slice(2);
const OVERFLOW = [/prompt is too long/i,/exceeds the context window/i,/exceeds the available context size/i,/context[_ ]length[_ ]exceeded/i,/too many tokens/i,/token limit exceeded/i,/maximum context length is \d+ tokens/i];
const httpSees = (status, body) => {
  let j = null; try { j = JSON.parse(body); } catch {}
  const msg = String(j?.error?.message ?? "");
  if (OVERFLOW.some(r => r.test(msg)) || status === 413 || j?.error?.code === "context_length_exceeded") return "overflow";
  return "other";
};
// OpenCode 1.19.6 on an in-stream {error} chunk: the inner object goes to Qr.
const streamSees = body => {
  for (const ev of body.split("\n\n")) {
    const d = ev.split("\n").filter(l => l.startsWith("data:")).map(l => l.slice(5).trim()).join("");
    let j = null; try { j = JSON.parse(d); } catch {}
    if (!j?.error) continue;
    const t = j.error; let r = t;
    if (typeof t.message === "string") { try { const p = JSON.parse(t.message); if (p && typeof p === "object") r = p; } catch {} }
    return r?.type === "error" && r?.error?.code === "context_length_exceeded" ? "overflow" : "unknown";
  }
  return "none";
};
const Q4 = "Qwen4-35B-A3B-GGUF";
const ERR = { error: { code: 400, message: "request (131783 tokens) exceeds the available context size (131072 tokens), try increasing it", type: "exceed_context_size_error", n_prompt_tokens: 131783, n_ctx: 131072 } };
let S;
const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
  const json = (v, s = 200) => { res.writeHead(s, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
  const sse = evs => { res.writeHead(200, { "content-type": "text/event-stream" }); res.end(evs.map(e => `data: ${typeof e === "string" ? e : JSON.stringify(e)}\n\n`).join("")); };
  const u = req.url;
  if (u.endsWith("/models")) return json({ data: S.cat });
  if (u.endsWith("/health")) return json({ status: "ok", max_models: { llm: -1 }, all_models_loaded: S.loaded });
  if (u.endsWith("/system-info")) return json({ devices: { gpu: { free_vram_gb: 2 } } });
  if (u.endsWith("/tokenize")) { if (S.noTokenize) return json({ error: "no" }, 404); const b = JSON.parse(raw); return json({ count: Math.ceil(String(b.content).length / 3) }); }
  if (u.endsWith("/load") || u.endsWith("/unload")) { S.calls.push({ op: "load" }); return json({ ok: true }); }
  if (u.endsWith("/chat/completions")) {
    const b = JSON.parse(raw); S.calls.push({ op: "chat", model: b.model }); S.bodies.push(raw);
    if (raw.includes("MARK-400")) return json(ERR, 400);
    if (raw.includes("MARK-SSE-ERR")) return sse([ERR]);
    if (raw.includes("MARK-TRUNC-JSON")) return json({ model: b.model, choices: [{ index: 0, finish_reason: "length", message: { role: "assistant", content: null,
      tool_calls: [{ id: "c1", type: "function", function: { name: "bash", arguments: "{\"cmd\":\"echo hel" } }] } }], usage: { prompt_tokens: 128891, completion_tokens: 2180 } });
    if (raw.includes("MARK-TRUNC-SSE")) return sse([
      { choices: [{ index: 0, delta: { role: "assistant" } }] },
      { choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: "c1", type: "function", function: { name: "bash", arguments: "{\"cmd\":" } }] } }] },
      { choices: [{ index: 0, delta: { tool_calls: [{ index: 0, function: { arguments: "\"echo hel" } }] } }] },
      { choices: [{ index: 0, delta: {}, finish_reason: "length" }], usage: { prompt_tokens: 128891, completion_tokens: 2180 } }, "[DONE]"]);
    return json({ model: b.model, choices: [{ message: { role: "assistant", content: "SERVED:" + b.model }, finish_reason: "stop" }] });
  }
  json({ error: "unknown " + u }, 404); }); });
await new Promise(r => stub.listen(0, "localhost", r));
const sport = stub.address().port;
const freePort = () => new Promise(r => { const s = net.createServer().listen(0, "localhost", () => { const p = s.address().port; s.close(() => r(p)); }); });
const llm = (id, ctx, size = 3) => ({ id, size, labels: ["chat", "tool-calling"], recipe: "llamacpp", context_length: ctx, downloaded: true });
const loaded = (id, ctx) => ({ model_name: id, type: "llm", status: "ready", recipe_options: { ctx_size: ctx } });
const q4Prof = { max_resident: 3, chat_ctx_size: 262144, preload: [Q4],
  roles: { ROUTER: [Q4], FAST: [Q4], DELEGATE: [Q4], CODE: [Q4], THINK: [Q4], VISION: [], EMBED: [] },
  param_sets: { a: { model: Q4, ctx_size: 262144, np: 4, kv_unified: 1, kv_unified_per_slot: 131072 } } };
const q4State = (extra = {}) => ({ cat: [llm(Q4, 262144, 20)], loaded: [loaded(Q4, 262144)], ...extra });
let n = 0;
async function scenario(prof, st, requests, profileName = "t", rolesFile = null) {
  n++; const d = `${dir}/s${n}`; mkdirSync(`${d}/home`, { recursive: true });
  const roles = rolesFile ?? `${d}/roles.json`;
  if (!rolesFile) writeFileSync(roles, JSON.stringify({ profiles: { [profileName]: prof } }));
  S = { ...st, calls: [], bodies: [] };
  for (let tries = 0; tries < 5; tries++) {
    const rp = await freePort(); let err = "";
    const env = { PATH, HOME: `${d}/home`, TMPDIR: `${d}/home`, LANG: "C.UTF-8", OPENCODE_ROUTER_PORT: String(rp),
      TILLANDSIAS_LEMONADE_URL: `http://localhost:${sport}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: profileName,
      OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_CLOUD_FILE: `${d}/cloud.none`,
      OPENCODE_ROUTER_FIRST_TURN_FILE: `${d}/none.json`, OPENCODE_ROUTER_RECOVERABLE_FILE: `${d}/recoverable`,
      OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_BACKOFF_UNIT_MS: "1",
      OPENCODE_ROUTER_DECISION_FILE: `${d}/decisions.ndjson` };
    const p = spawn(process.execPath, [router], { env, stdio: ["ignore", "ignore", "pipe"] });
    p.stderr.on("data", c => err += c);
    let up = false;
    for (let i = 0; i < 150 && p.exitCode === null; i++) { try { if ((await fetch(`http://localhost:${rp}/health`)).ok) { up = true; break; } } catch {} await new Promise(s => setTimeout(s, 100)); }
    if (!up || /EADDRINUSE/.test(err)) { p.kill(); continue; }
    const replies = [];
    for (const rq of requests) {
      if (rq.limits) {
        replies.push({ limits: await (await fetch(`http://localhost:${rp}/v1/limits`, { signal: AbortSignal.timeout(10000) })).json() });
        const cfg = `${d}/opencode.json`;
        writeFileSync(cfg, JSON.stringify({ provider: { lemonade: { models: Object.fromEntries(rq.limits.map(id => [id, { id, name: id }])) } } }));
        const lenv = { PATH, HOME: `${d}/home`, OPENCODE_ROUTER_PORT: String(rp), OPENCODE_ROUTER_ROLES_FILE: roles,
          OPENCODE_ROUTER_HOST_PROFILE: profileName, OPENCODE_ROUTER_LIMITS_WAIT_MS: "3000" };
        try {
          await promisify(execFile)("bash", ["-c", 'source "$1"; opencode_router_limits "$2"', "_", lib, cfg], { encoding: "utf8", env: lenv });
          replies[replies.length - 1].written = JSON.parse(readFileSync(cfg, "utf8"));
        } catch (e) { replies[replies.length - 1].note = String(e.message || e).slice(0, 300); }
        continue;
      }
      const before = S.bodies.length;
      let r = { status: 0 };
      try {
        const x = await fetch(`http://localhost:${rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(30000),
          headers: { "content-type": "application/json", "x-opencode-session-id": rq.session }, body: JSON.stringify(rq.payload) });
        const t = await x.text();
        r = { status: x.status, ctype: x.headers.get("content-type"), body: t.slice(0, 1200), sees: x.status >= 400 ? httpSees(x.status, t) : streamSees(t) };
      } catch (e) { r.err = String(e.message || e); }
      r.sent = S.bodies.slice(before);
      replies.push(r);
    }
    await new Promise(s => setTimeout(s, 300));
    p.kill();
    return { replies, calls: S.calls, log: err };
  }
  return { replies: [], calls: [], log: "router did not start" };
}
const tool = [{ type: "function", function: { name: "bash", description: "run a command", parameters: { type: "object", properties: { cmd: { type: "string" } } } } }];
const turn = (msgs, extra = {}) => ({ model: "code", tools: tool, messages: msgs, ...extra });
const sys = { role: "system", content: "SYSTEM-MARKER You are a coding agent." };
// A realistic history, so the fixed part (system + tools + first user) is a small share.
const small = mark => turn([sys, { role: "user", content: "start" }, { role: "assistant", content: "h".repeat(20000) }, { role: "user", content: `run it ${mark}` }]);
// Summaries only: a sent body of ~400k chars is not echoed back whole.
const brief = s => ({ ...s, replies: s.replies.map(r => ({ ...r, sent: (r.sent || []).map(b => {
  let j = {}; try { j = JSON.parse(b); } catch {}
  const msgs = j.messages || [];
  return { len: b.length, max_tokens: j.max_tokens ?? null, sys: msgs.some(m => m.role === "system" && String(m.content).includes("SYSTEM-MARKER")),
    latestUser: msgs.some(m => m.role === "user" && String(m.content).includes("LATEST-USER-MARKER")),
    latestTool: msgs.find(m => m.role === "tool" && m.tool_call_id === "b")?.content?.length ?? -1,
    oldTool: msgs.find(m => m.role === "tool" && m.tool_call_id === "a")?.content?.length ?? -1,
    elided: b.includes("chars elided to fit the context"), same: null };
}) })) });
const out = {};
out.u400 = brief(await scenario(q4Prof, q4State(), [{ payload: small("MARK-400"), session: "s1" }]));
out.uStream = brief(await scenario(q4Prof, q4State(), [{ payload: { ...small("MARK-SSE-ERR"), stream: true }, session: "s2" }]));
// chars/3 ~ 120k (under 131072); x1.2 ~ 144k (over).
out.cons = brief(await scenario(q4Prof, q4State({ noTokenize: true }), [{ payload: turn([sys, { role: "user", content: "go" }, { role: "assistant", content: "t".repeat(360000) }, { role: "user", content: "why" }]), session: "s3" }]));
const call = id => ({ role: "assistant", content: null, tool_calls: [{ id, type: "function", function: { name: "bash", arguments: "{\"cmd\":\"make\"}" } }] });
out.trim = brief(await scenario(q4Prof, q4State(), [{ payload: turn([sys, { role: "user", content: "LATEST-USER-MARKER fix it" },
  call("a"), { role: "tool", tool_call_id: "a", content: "OLD ".repeat(90000) }, call("b"), { role: "tool", tool_call_id: "b", content: "NEW ".repeat(15000) }]), session: "s4" }]));
out.cap = brief(await scenario(q4Prof, q4State(), [{ payload: turn([sys, { role: "user", content: "go" }, { role: "assistant", content: "c".repeat(360000) }, { role: "user", content: "next" }], { max_tokens: 32000 }), session: "s5" }]));
out.trunc = brief(await scenario(q4Prof, q4State(), [{ payload: small("MARK-TRUNC-JSON"), session: "s6" }, { payload: { ...small("MARK-TRUNC-SSE"), stream: true }, session: "s7" }]));
out.limits = await scenario(null, { cat: [llm(Q4, 262144, 20)], loaded: [loaded(Q4, 262144)] }, [{ limits: [Q4] }], "linux-cuda", realRoles);
// 2965-g4cx: a CODE model with no param_set (Qwen3.6-MTP shape: chat_ctx_size
// 262144 taken as one slot), downloaded but not resident, must not waive the
// per-slot guard for the resident Qwen4: the same over-slot turn is trimmed.
const Q36 = "Qwen3.6-35B-A3B-MTP-GGUF";
const q36Prof = { ...q4Prof, roles: { ...q4Prof.roles, CODE: [Q4, Q36], THINK: [Q4, Q36] } };
out.guessed = brief(await scenario(q36Prof, { cat: [llm(Q4, 262144, 20), llm(Q36, 32768, 20)], loaded: [loaded(Q4, 262144)] }, [{ payload: turn([sys, { role: "user", content: "LATEST-USER-MARKER fix it" },
  call("a"), { role: "tool", tool_call_id: "a", content: "OLD ".repeat(90000) }, call("b"), { role: "tool", tool_call_id: "b", content: "NEW ".repeat(15000) }]), session: "s9" }]));
const plain = small("hello");
const idr = await scenario(q4Prof, q4State(), [{ payload: plain, session: "s8" }]);
out.identical = { status: idr.replies[0]?.status, same: idr.replies[0]?.sent?.[0] === JSON.stringify({ ...plain, model: Q4 }) };
console.log(JSON.stringify(out)); stub.close(); process.exit(0);
]==])

local run = proc.run({ argv = { "env", "-i", "PATH=" .. (env.get("PATH") or "/usr/bin:/bin"), "node", ABS .. "/drive.mjs",
    ROOT .. "/images/default/opencode-router.mjs", ROOT .. "/images/default/lib-local-models.sh",
    ROOT .. "/images/default/local-models-roles.json", ABS, env.get("PATH") or "/usr/bin:/bin" }, timeout_ms = 300000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300) .. " out=" .. (run.stdout or ""):sub(1, 300) .. " len=" .. #(run.stdout or ""))
end

local function show(t) return type(t) == "table" and json.encode(t) or tostring(t) end
local function chats(s) local c = 0; for _, x in ipairs((s or {}).calls or {}) do if x.op == "chat" then c = c + 1 end end; return c end
local function rep(s, i) return ((s or {}).replies or {})[i] or {} end
local function sent(s, i) return (rep(s, i).sent or {})[1] or {} end
local function has(s, needle) return tostring(s or ""):find(needle, 1, true) ~= nil end
local function brief(x) local c = {}; for k, v in pairs(x) do if k ~= "same" then c[k] = v end end; return show(c) end

local a = rep(r.u400, 1)
arm("1 UPSTREAM-400 an upstream 400 exceed_context_size_error is the overflow shape (code context_length_exceeded), never raw",
    a.status == 400 and a.sees == "overflow" and has(a.body, "context_length_exceeded") and not has(a.body, "exceed_context_size_error"), show(a))
local b = rep(r.uStream, 1)
arm("2 UPSTREAM-STREAM the same error inside a 200 event stream is a 400 overflow, never a raw in-stream error",
    b.status == 400 and b.sees == "overflow" and has(b.body, "context_length_exceeded") and not has(b.body, "exceed_context_size_error"), show(b))
local c = rep(r.cons, 1)
arm("3 CONSERVATIVE no /tokenize, Qwen4 resident: chars/3 ~120k < 131072 but the conservative count is over: overflow shape, never sent",
    c.status == 400 and c.sees == "overflow" and chats(r.cons) == 0 and has(c.body, "131072"), show(c))
local t, ts = rep(r.trim, 1), sent(r.trim, 1)
arm("4 TRIM-TO-FIT a normal turn over the per-slot limit is trimmed and sent: system, latest user, latest tool result whole; note router:turn-trimmed",
    t.status == 200 and ts.sys == true and ts.latestUser == true and ts.latestTool == 60000 and ts.oldTool >= 0 and ts.oldTool < 2000
        and ts.elided == true and ts.len < 131072 * 3 and has(r.trim.log, "note=router:turn-trimmed bytes_before="), show(t.status) .. " " .. brief(ts) .. " " .. tostring(r.trim.log):sub(1, 400))
local m, ms = rep(r.cap, 1), sent(r.cap, 1)
arm("5 MAX-TOKENS-CAP a ~120k turn asking 32000 is sent with max_tokens within the slot room",
    m.status == 200 and type(ms.max_tokens) == "number" and ms.max_tokens < 32000 and ms.max_tokens >= 2048
        and ms.max_tokens <= 131072 - 120000, show(m.status) .. " " .. brief(ms))
local j1, j2 = rep(r.trunc, 1), rep(r.trunc, 2)
arm("6 TRUNCATED-CALL finish_reason length inside a tool call: JSON is a 400 overflow, streamed ends in an error OpenCode classifies as overflow",
    j1.status == 400 and j1.sees == "overflow" and j2.status == 200 and j2.sees == "overflow" and not has(j2.body, "[DONE]")
        and has(r.trunc.log, "note=router:truncated-tool-call"), show(j1) .. " | " .. show(j2))
local l = rep(r.limits, 1)
local live = ((l.limits or {}).models or {})["Qwen4-35B-A3B-GGUF"] or {}
local w = (((((l.written or {}).provider or {}).lemonade or {}).models or {})["Qwen4-35B-A3B-GGUF"] or {}).limit or {}
local function usable(x) return (x.input or 0) - math.min(20000, x.output or 0) end
arm("7 RESERVE Qwen4 limit.output 16384, OpenCode's trigger input - min(20000, output) <= 100000, live and written",
    live.output == 16384 and w.output == 16384 and usable(live) <= 100000 and usable(w) <= 100000 and usable(w) > 0, show(live) .. " " .. show(w))
local g, gs = rep(r.guessed, 1), sent(r.guessed, 1)
arm("9 GUESSED-NO-WAIVER a non-resident CODE model with no param_set (guessed 262144) does not waive Qwen4's per-slot guard: the over-slot turn is trimmed, sent to Qwen4",
    g.status == 200 and gs.elided == true and gs.len < 131072 * 3 and has(r.guessed.log, "note=router:turn-trimmed bytes_before="),
    show(g.status) .. " " .. brief(gs) .. " " .. tostring(r.guessed.log):sub(1, 400))
arm("8 IDENTICAL control: an in-budget turn's body is byte-identical",
    r.identical.status == 200 and r.identical.same == true, show(r.identical))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
