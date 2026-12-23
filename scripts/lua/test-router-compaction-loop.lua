#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2943-f7su, spec:inference-policy-router
--
-- test-router-compaction-loop.lua — operator incidents 2026-12-18:
-- yolanda (Windows, windows-small, ctx 8192): the fixed prompt (system + tools)
-- alone was ~30k tokens; the router's overflow 400 made OpenCode compact (which
-- succeeded), re-send the same-size turn, get the overflow again, every ~55 s,
-- forever (62 refusals in 26 min); the router logged none of them and named a
-- non-resident Qwen3-1.7B. macuahuitl (linux-cuda, Qwen4 per-slot 131072): one
-- tool output took a turn to 133810 > 131072 with no compaction, ~2 h stall.
--
-- OpenCode 1.19.6's own classification is replayed here (read from the pinned
-- binary opencode-linux-x64-1.19.6): a provider error is a context overflow
-- (compact and re-send) when its message matches the OVERFLOW list below, its
-- status is 413 or error.code is context_length_exceeded; any other error is
-- retried when the status is 408/409/429/5xx or its message or body matches the
-- RETRY list; else the session stops and shows it.
--
-- A stub Lemonade on an OS-assigned localhost port (it answers /tokenize, so
-- counts are exact), and the real router:
--   1 LIMITS-CUDA    the real linux-cuda role map: Qwen4-35B-A3B's limit.context
--                    is its per-sequence limit 131072, limit.input 114688,
--                    limit.output 16384 (2952-5rcx; was 8192), from /v1/limits and in the written
--                    opencode.json, which also gets compaction {auto, prune}
--   2 LIMITS-SMALL   the real windows-small role map: the 4B says 8192 / 7168 / 2048
--   3 OVERFLOW-SHAPE a turn past the limit whose fixed part fits: 400 that
--                    OpenCode classifies as a context overflow (it compacts)
--   4 FIXED-PROMPT   a fixed part (system + tools + first user) over the limit:
--                    ONE final 400 naming refused:router:fixed-prompt-exceeds-context
--                    that OpenCode neither compacts on nor retries
--   5 AFTER-COMPACT  an overflow right after a compaction (OpenCode's synthetic
--                    "Continue if you have next steps" text, or a compaction
--                    request seen in the session) is final, not another compaction
--   6 REPEATED       the same refused request 3 times in a session: the 3rd is final
--   7 TRIM           a compaction request over the limit is trimmed to fit and
--                    forwarded; the latest user request and the instructions stay;
--                    note router:compaction-trimmed with bytes before and after
--   8 RESIDENT-NAME  the refusal names the resident Qwen3-4B, not Qwen3-1.7B
--   9 LOGGED         every refusal is in the router log (agent, tokens, model)
--                    and router.decision (refusal, agent)
--  10 SEQ-PRESEND    Qwen4 at pool 262144, per-slot 131072, resident: a 133810-
--                    token turn is refused in the overflow shape, never sent
--  11 IDENTICAL      control: an in-budget turn's body is byte-identical
-- Arms 1, 2 and 4-10 are red on linux-next before 2943-f7su (3 and 11 are controls that hold).
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-compaction-loop.lua
-- Verdict: ok:router-compaction-loop:<n> arms | violation:router-compaction-loop:<n>-failed

local NAME = "router-compaction-loop"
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

local REL = "target/plan-scratch/router-compaction-loop-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import net from "node:net"; import { spawn, execFile } from "node:child_process";
import { promisify } from "node:util";
import { writeFileSync, readFileSync, mkdirSync } from "node:fs";
const [router, lib, realRoles, dir, PATH] = process.argv.slice(2);
// OpenCode 1.19.6 (opencode-linux-x64-1.19.6): the overflow list and the retry list, verbatim.
const OVERFLOW = [/prompt is too long/i,/request_too_large/i,/input is too long for requested model/i,/exceeds the context window/i,/exceeds (?:the )?(?:model'?s )?maximum context length(?: of [\d,]+ tokens?|\s*\([\d,]+\))/i,/input token count.*exceeds the maximum/i,/tokens in request more than max tokens allowed/i,/maximum prompt length is \d+/i,/reduce the length of the messages/i,/maximum context length is \d+ tokens/i,/exceeds (?:the )?maximum allowed input length of [\d,]+ tokens?/i,/input \(\d+ tokens\) is longer than the model'?s context length \(\d+ tokens\)/i,/exceeds the limit of \d+/i,/exceeds the available context size/i,/greater than the context length/i,/context window exceeds limit/i,/exceeded model token limit/i,/context[_ ]length[_ ]exceeded/i,/request entity too large/i,/request body too large/i,/multimodal data size is too large/i,/context length is only \d+ tokens/i,/input length.*exceeds.*context length/i,/prompt too long; exceeded (?:max )?context length/i,/too large for model with \d+ maximum context length/i,/prompt has [\d,]+ tokens?, but the configured context size is [\d,]+ tokens?/i,/model_context_window_exceeded/i,/too many tokens/i,/token limit exceeded/i];
const RETRY = [/429|500|502|503|504|524/i,/rate increased too quickly|rate limit|rate-limit|rate_limit|too many requests/i,/overloaded|service unavailable|service_unavailable|service-unavailable|internal error|internal_error|internal server error|server error|server_error|server-error|provider returned error|provider_returned_error|provider-returned-error/i,/terminated|fetch failed|failed to fetch|network[-_\s]error|upstream connect|connection error|connection refused|connection lost|socket connection was closed|socket hang up|reset before headers|getaddrinfo|enotfound|eai_again|econnrefused|econnreset|etimedout/i,/^timeout$|\b(?:request|response|connection|network|stream|read) (?:timeout|timed out|time out)\b/i,/try your request again|retry your request|resource exhausted|resource_exhausted/i,/\btry again (?:later|in\b)|\b(?:currently|temporarily) at capacity\b/i];
const opencodeSees = (status, body) => {
  let j = null; try { j = JSON.parse(body); } catch {}
  const msg = String(j?.error?.message ?? "");
  if (OVERFLOW.some(r => r.test(msg)) || status === 413 || j?.error?.code === "context_length_exceeded") return "overflow";
  if (status === 408 || status === 409 || status === 429 || status >= 500 || RETRY.some(r => r.test(msg) || r.test(body))) return "retry";
  return "final";
};
const SMALL = "Qwen3-4B-Instruct-2507-GGUF", TINY = "Qwen3-1.7B-GGUF", Q4 = "Qwen4-35B-A3B-GGUF";
let S;
const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
  const json = (v, s = 200) => { res.writeHead(s, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
  const u = req.url;
  if (u.endsWith("/models")) return json({ data: S.cat });
  if (u.endsWith("/health")) return json({ status: "ok", max_models: { llm: -1 }, all_models_loaded: S.loaded });
  if (u.endsWith("/system-info")) return json({ devices: { gpu: { free_vram_gb: 2 } } });
  if (u.endsWith("/tokenize")) { const b = JSON.parse(raw); return json({ count: Math.ceil(String(b.content).length / 3) }); }
  if (u.endsWith("/load") || u.endsWith("/unload")) { S.calls.push({ op: "load" }); return json({ ok: true }); }
  if (u.endsWith("/chat/completions")) {
    const b = JSON.parse(raw); S.calls.push({ op: "chat", model: b.model }); S.bodies.push(raw);
    return json({ model: b.model, choices: [{ message: { role: "assistant", content: "SERVED:" + b.model }, finish_reason: "stop" }] });
  }
  json({ error: "unknown " + u }, 404); }); });
await new Promise(r => stub.listen(0, "localhost", r));
const sport = stub.address().port;
const freePort = () => new Promise(r => { const s = net.createServer().listen(0, "localhost", () => { const p = s.address().port; s.close(() => r(p)); }); });
const llm = (id, ctx, size = 3) => ({ id, size, labels: ["chat", "tool-calling"], recipe: "llamacpp", context_length: ctx, downloaded: true });
const loaded = (id, ctx) => ({ model_name: id, type: "llm", status: "ready", recipe_options: { ctx_size: ctx } });
// windows-small-like: both chat models 8192, only the 4B resident.
const smallProf = { max_resident: 3, chat_ctx_size: 8192, preload: [SMALL],
  roles: { ROUTER: [TINY, SMALL], FAST: [TINY, SMALL], DELEGATE: [TINY, SMALL], CODE: [TINY, SMALL], THINK: [TINY, SMALL], VISION: [], EMBED: [] },
  param_sets: { a: { model: SMALL, ctx_size: 8192 }, b: { model: TINY, ctx_size: 8192 } } };
const smallState = () => ({ cat: [llm(TINY, 8192, 2), llm(SMALL, 8192)], loaded: [loaded(SMALL, 8192)] });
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
      OPENCODE_ROUTER_FIRST_TURN_FILE: `${d}/none.json`,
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
        writeFileSync(cfg, JSON.stringify({ provider: { "lemonade-router": { models: { auto: { name: "auto" } } },
          lemonade: { models: Object.fromEntries(rq.limits.map(id => [id, { id, name: id }])) } } }));
        const lenv = { PATH, HOME: `${d}/home`, OPENCODE_ROUTER_PORT: String(rp), OPENCODE_ROUTER_ROLES_FILE: roles,
          OPENCODE_ROUTER_HOST_PROFILE: profileName, OPENCODE_ROUTER_LIMITS_WAIT_MS: "3000" };
        try {
          const note = (await promisify(execFile)("bash", ["-c", 'source "$1"; opencode_router_limits "$2"', "_", lib, cfg], { encoding: "utf8", env: lenv })).stdout.trim();
          replies[replies.length - 1].written = JSON.parse(readFileSync(cfg, "utf8"));
          replies[replies.length - 1].note = note;
        } catch (e) { replies[replies.length - 1].note = String(e.message || e).slice(0, 300); }
        continue;
      }
      const before = S.bodies.length;
      let r = { status: 0 };
      try {
        const x = await fetch(`http://localhost:${rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(30000),
          headers: { "content-type": "application/json", ...(rq.session ? { "x-opencode-session-id": rq.session } : {}) }, body: JSON.stringify(rq.payload) });
        const t = await x.text(); let j = null; try { j = JSON.parse(t); } catch {}
        r = { status: x.status, refusal: x.headers.get("x-router-refusal"), code: j?.error?.code ?? null,
          msg: j?.error?.message ?? "", content: j?.choices?.[0]?.message?.content ?? null, sees: x.status >= 400 ? opencodeSees(x.status, t) : "ok" };
      } catch (e) { r.err = String(e.message || e); }
      r.sentLen = S.bodies.slice(before).map(b => b.length);
      r.sent = S.bodies.slice(before).map(b => b.slice(0, 30000));
      replies.push(r);
    }
    await new Promise(s => setTimeout(s, 300));
    p.kill();
    let decisions = []; try { decisions = readFileSync(`${d}/decisions.ndjson`, "utf8").trim().split("\n").filter(Boolean).map(l => JSON.parse(l)); } catch {}
    return { replies, calls: S.calls, decisions, log: err };
  }
  return { replies: [], calls: [], decisions: [], log: "router did not start" };
}
const tool = [{ type: "function", function: { name: "bash", description: "run a command", parameters: { type: "object", properties: { cmd: { type: "string" } } } } }];
const turn = (msgs, model = "code") => ({ model, tools: tool, messages: msgs });
const sys = t => ({ role: "system", content: t });
const out = {};
// 1, 2: the real role map.
out.cuda = await scenario(null, { cat: [llm(Q4, 262144, 20), llm(SMALL, 32768)], loaded: [loaded(Q4, 262144), loaded(SMALL, 32768)] },
  [{ limits: [Q4, SMALL] }], "linux-cuda", realRoles);
out.small = await scenario(null, { cat: [llm("qwen3-it-4b-FLM", 8192), llm(SMALL, 8192), llm(TINY, 8192, 2)], loaded: [loaded(SMALL, 8192)] },
  [{ limits: [SMALL] }], "windows-small", realRoles);
// 3, 8: history over the limit, fixed part small.
const history = [sys("You are a coding agent."), { role: "user", content: "fix the build" },
  { role: "assistant", content: "z".repeat(36000) }, { role: "user", content: "and now the tests" }];
out.overflow = await scenario(smallProf, smallState(), [{ payload: turn(history), session: "ses_over" }]);
// 4: the fixed part alone is over the limit (yolanda: ~30k on 8192).
out.fixed = await scenario(smallProf, smallState(), [{ payload: turn([sys("s".repeat(90000)), { role: "user", content: "hello" }]), session: "ses_fixed" }]);
// 5: after a compaction: the synthetic continue text; and a compaction seen in the session.
const synthetic = [...history, { role: "assistant", content: "summary" },
  { role: "user", content: "Continue if you have next steps, or stop and ask for clarification if you are unsure how to proceed." }];
out.afterText = await scenario(smallProf, smallState(), [{ payload: turn(synthetic), session: "ses_after1" }]);
const compactReq = (conv) => ({ model: "auto", messages: [sys("You are a helpful AI assistant tasked with summarizing conversations."),
  { role: "user", content: `Here is the conversation so far:\n\n<conversation>\n${conv}\n</conversation>\n\nCreate a new anchored summary from the conversation history in the <conversation> tags above so another coding agent can continue the work.` }] });
out.afterSeen = await scenario(smallProf, smallState(), [
  { payload: compactReq("[User]: fix the build\n\n[Assistant]: done"), session: "ses_after2" },
  { payload: turn(history), session: "ses_after2" }]);
// 6: the same refused request three times.
out.repeat = await scenario(smallProf, smallState(), [1, 2, 3].map(() => ({ payload: turn(history), session: "ses_rep" })));
// 7: a compaction request far past 8192.
const entries = ["[User]: FIRST-REQUEST please fix the build"];
for (let i = 0; i < 30; i++) entries.push(i % 2 ? `[Assistant tool call]: bash({"cmd":"make test ${i}"})` : `[Tool result]: ${"log line ".repeat(500)}${i}`);
for (let i = 0; i < 4; i++) entries.push(`[Assistant]: step ${i} ${"ok ".repeat(60)}`);
entries.push("[User]: LATEST-REQUEST-MARKER now run the lint too");
entries.push("[Assistant]: will do");
out.trim = await scenario(smallProf, smallState(), [{ payload: compactReq(entries.join("\n\n")), session: "ses_trim" }]);
// 10: macuahuitl: Qwen4 pool 262144, per-slot 131072, resident; ~133810 tokens.
const q4Prof = { max_resident: 3, chat_ctx_size: 262144, preload: [Q4],
  roles: { ROUTER: [Q4], FAST: [Q4], DELEGATE: [Q4], CODE: [Q4], THINK: [Q4], VISION: [], EMBED: [] },
  param_sets: { a: { model: Q4, ctx_size: 262144, np: 4, kv_unified: 1, kv_unified_per_slot: 131072 } } };
out.seq = await scenario(q4Prof, { cat: [llm(Q4, 262144, 20)], loaded: [loaded(Q4, 262144)] },
  [{ payload: turn([sys("You are a coding agent."), { role: "user", content: "run the suite" }, { role: "assistant", content: "t".repeat(401000) }, { role: "user", content: "why" }]), session: "ses_seq" }]);
// 11: control.
const plain = turn([sys("You are a coding agent."), { role: "user", content: "hello" }]);
out.identical = await scenario(smallProf, smallState(), [{ payload: plain, session: "ses_ok" }]);
out.identical.expected = JSON.stringify({ ...plain, model: String(out.identical.replies[0]?.content ?? "").replace(/^SERVED:/, "") });
console.log(JSON.stringify(out)); stub.close(); process.exit(0);
]==])

local run = proc.run({ argv = { "env", "-i", "PATH=" .. (env.get("PATH") or "/usr/bin:/bin"), "node", ABS .. "/drive.mjs",
    ROOT .. "/images/default/opencode-router.mjs", ROOT .. "/images/default/lib-local-models.sh",
    ROOT .. "/images/default/local-models-roles.json", ABS, env.get("PATH") or "/usr/bin:/bin" }, timeout_ms = 300000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end

local function show(t) return type(t) == "table" and json.encode(t) or tostring(t) end
local function chats(s) local c = 0; for _, x in ipairs((s or {}).calls or {}) do if x.op == "chat" then c = c + 1 end end; return c end
local function rep(s, i) return ((s or {}).replies or {})[i] or {} end
local function has(s, needle) return tostring(s or ""):find(needle, 1, true) ~= nil end

local function limitsOk(s, id, ctx, input, output)
    local l = rep(s, 1)
    local live = ((l.limits or {}).models or {})[id] or {}
    local w = ((((l.written or {}).provider or {}).lemonade or {}).models or {})[id] or {}
    local wl = w.limit or {}
    local comp = (l.written or {}).compaction or {}
    return live.context == ctx and live.input == input and live.output == output
        and wl.context == ctx and wl.input == input and wl.output == output
        and comp.auto == true and comp.prune == true
end
arm("1 LIMITS-CUDA linux-cuda Qwen4-35B-A3B: limit.context 131072 (per-seq), input 114688, output 16384, live and written; compaction auto+prune",
    limitsOk(r.cuda, "Qwen4-35B-A3B-GGUF", 131072, 114688, 16384), show(rep(r.cuda, 1).limits) .. " " .. tostring(rep(r.cuda, 1).note))
arm("2 LIMITS-SMALL windows-small Qwen3-4B: limit.context 8192, input 7168, output 2048, live and written",
    limitsOk(r.small, "Qwen3-4B-Instruct-2507-GGUF", 8192, 7168, 2048), show(rep(r.small, 1).limits) .. " " .. tostring(rep(r.small, 1).note))

local o = rep(r.overflow, 1)
arm("3 OVERFLOW-SHAPE a turn past the limit with a small fixed part: 400 OpenCode classifies as overflow (compacts), nothing sent",
    o.status == 400 and o.sees == "overflow" and chats(r.overflow) == 0, show(o))
local f = rep(r.fixed, 1)
arm("4 FIXED-PROMPT the fixed part over the limit: one final 400 refused:router:fixed-prompt-exceeds-context, neither compacted on nor retried",
    f.status == 400 and f.sees == "final" and f.refusal == "fixed-prompt-exceeds-context"
        and has(f.msg, "refused:router:fixed-prompt-exceeds-context:") and has(f.msg, "the slim prompt is not applied") and chats(r.fixed) == 0, show(f))
local a1, a2 = rep(r.afterText, 1), rep(r.afterSeen, 2)
arm("5 AFTER-COMPACT an overflow right after a compaction (synthetic continue text; compaction seen in the session) is final",
    a1.status == 400 and a1.sees == "final" and a1.refusal == "overflow-after-compaction"
        and rep(r.afterSeen, 1).status == 200 and a2.status == 400 and a2.sees == "final" and a2.refusal == "overflow-after-compaction",
    show(a1) .. " | " .. show(r.afterSeen.replies))
arm("6 REPEATED the same refused request: 1st and 2nd compact, the 3rd is final (refused:router:overflow-repeated)",
    rep(r["repeat"], 1).sees == "overflow" and rep(r["repeat"], 2).sees == "overflow" and rep(r["repeat"], 3).sees == "final"
        and rep(r["repeat"], 3).refusal == "overflow-repeated", show(r["repeat"].replies))
local t = rep(r.trim, 1)
local sent = (t.sent or {})[1] or ""
local td = (r.trim.decisions or {})[#(r.trim.decisions or {})] or {}
arm("7 TRIM a compaction request over the limit is trimmed and forwarded: under the limit, latest user request and instructions kept, note router:compaction-trimmed",
    t.status == 200 and #sent > 0 and ((t.sentLen or {})[1] or 1e9) < 8192 * 3 and has(sent, "LATEST-REQUEST-MARKER") and has(sent, "FIRST-REQUEST")
        and has(sent, "Create a new anchored summary") and has(sent, "elided to fit the context")
        and td.note == "router:compaction-trimmed" and type(td.bytes_before) == "number" and td.bytes_before > td.bytes_after
        and has(r.trim.log, "note=router:compaction-trimmed bytes_before="), show(t) .. " " .. show(td) .. " len=" .. #sent)
arm("8 RESIDENT-NAME the refusal names the resident Qwen3-4B, not the non-resident Qwen3-1.7B",
    has(o.msg, "Qwen3-4B-Instruct-2507-GGUF") and not has(o.msg, "Qwen3-1.7B") and has(f.msg, "Qwen3-4B-Instruct-2507-GGUF"), o.msg .. " | " .. f.msg)
local fd = (r.fixed.decisions or {})[#(r.fixed.decisions or {})] or {}
arm("9 LOGGED every refusal is in the router log (agent, tokens, model) and router.decision (refusal, agent)",
    has(r.fixed.log, "refusal router:fixed-prompt-exceeds-context agent=") and has(r.fixed.log, "model=Qwen3-4B-Instruct-2507-GGUF")
        and has(r.overflow.log, "refusal router:context-overflow agent=")
        and fd.refusal == "router:fixed-prompt-exceeds-context" and type(fd.agent) == "string" and type(fd.fixed_tokens) == "number",
    r.fixed.log .. " " .. show(fd))
local q = rep(r.seq, 1)
arm("10 SEQ-PRESEND Qwen4 (pool 262144, per-slot 131072, resident): a ~133810-token turn gets OpenCode's overflow shape, never sent",
    q.status == 400 and q.sees == "overflow" and chats(r.seq) == 0 and has(q.msg, "131072"), show(q))
local i = rep(r.identical, 1)
arm("11 IDENTICAL control: an in-budget turn's body is byte-identical",
    i.status == 200 and (i.sent or {})[1] == r.identical.expected, show(i) .. " want " .. tostring(r.identical.expected))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
