#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2765-6kud, spec:inference-policy-router
--
-- test-router-turn-count.lua — the router never refuses a turn on a bare
-- ceil(chars/3)+2048 estimate. Operator live session 2026-12-10: the last
-- measured prompt was 42,999 tokens, the estimate said ~70,216, and the turn was
-- refused against a 65536 context. And OpenCode carried no limit for any
-- lemonade model, so it never compacted.
-- Live arms, against a stub Lemonade reached BY NAME (localhost) that counts
-- tokens like a tokenizer (one per non-ASCII char, one per 4.77 ASCII chars),
-- answers usage.prompt_tokens, and answers a llama-server context overflow (400)
-- past a model's n_ctx. Run A offers no /tokenize; run B does.
--   1 ROUTES   A: a 43k-token, ~205k-char turn routes to the 65536 model
--   2 OVER     A and B: an 84k-token turn is HTTP 400, error.code context_length_exceeded
--              (what OpenCode compacts on), its message advising /compact,
--              before sending (B, exact count) and mapped from the server's 400 (A)
--   3 DENSE    B: 50k CJK chars (est ~17k, real ~50k) are counted by /tokenize and
--              go to the 65536 model; A: the same turn's server overflow is the
--              typed refusal, never a raw 400
--   4 COMPACT  A: a /compact request on a full (~57k-token) session routes
--   5 LIMITS   opencode_router_limits writes limit.context and limit.output on
--              every lemonade-router and lemonade model: live from the router's
--              /v1/limits (per model: the local-router alias gets its 32768), and static from the role map when the router is down
--   7 POOL     a shared --kv-unified pool's "Context size has been exceeded." (500) is the same typed 400
--   8 COMPACT-AT  OpenCode's threshold (v1.19.6 overflow.ts) under the written
--              limits: a ~31k session does not compact, one at the limit does,
--              once; limit.context alone would compact at ~33.5k (control)
--   6 CONTROL  negative control: a 2k-token turn still goes to the role's first model
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-turn-count.lua
-- Verdict: ok:router-turn-count:<n> arms | violation:router-turn-count:<n>-failed

local NAME = "router-turn-count"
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

local REL = "target/plan-scratch/router-turn-count-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/roles.json", json.encode({ profiles = { windows = { max_resident = 5, chat_ctx_size = 65536,
    roles = { THINK = { "Big-65k" }, FAST = { "Small-32k" } } } } }))
fs.write(REL .. "/config.json", json.encode({ provider = {
    ["lemonade-router"] = { models = { auto = { name = "auto" }, think = { name = "think" } } },
    lemonade = { models = { ["Big-65k"] = { name = "Big-65k" }, ["local-router"] = { id = "Small-32k", name = "lr" } } } } }))

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import { spawn, execFile } from "node:child_process"; import { promisify } from "node:util"; import { lookup } from "node:dns/promises";
import { readFileSync, copyFileSync } from "node:fs";
const [router, lib, roles, cfg, basePort] = process.argv.slice(2);
const CTX = { "Big-65k": 65536, "Small-32k": 32768 };
const model = (id, context_length) => ({ id, context_length, downloaded: true, labels: ["chat", "tool-calling"], recipe: "llamacpp", size: 22 });
const MODELS = [model("Big-65k", 65536), model("Small-32k", 32768)];
const tokens = s => { let n = 0, a = 0; for (const ch of s) { if (ch.charCodeAt(0) > 127) n++; else a++; } return n + Math.ceil(a / 4.77); };
const hosts = [...new Set((await lookup("localhost", { all: true })).map(a => a.address))];
async function stub(port, offerTokenize) {
  const handler = (req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
    const send = (code, v) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
    if (req.url.endsWith("/models")) return send(200, { data: MODELS });
    if (req.url.endsWith("/health")) return send(200, { status: "ok", max_models: { llm: -1 },
      all_models_loaded: MODELS.map(m => ({ model_name: m.id, type: "llm", status: "ready", recipe_options: { ctx_size: CTX[m.id] } })) });
    if (req.url.endsWith("/tokenize")) return offerTokenize ? send(200, { tokens: new Array(tokens(JSON.parse(raw).content)).fill(1) }) : send(404, { error: "not found" });
    const b = JSON.parse(raw); const n = tokens(JSON.stringify(b.messages));
    // llama-server when a --kv-unified pool shared by --parallel slots runs out (every active slot fails).
    if (JSON.stringify(b.messages).includes("POOL-EXHAUSTED")) return send(500, { error: { code: 500, type: "server_error", message: "Context size has been exceeded." } });
    if (n > CTX[b.model]) return send(400, { error: { code: 400, type: "exceed_context_size_error", n_prompt_tokens: n, n_ctx: CTX[b.model],
      message: "the request exceeds the available context size, try increasing it" } });
    send(200, { model: b.model, choices: [{ message: { role: "assistant", content: "SERVED:" + b.model } }], usage: { prompt_tokens: n, completion_tokens: 3 } });
  }); };
  await Promise.all(hosts.map(h => new Promise(r => http.createServer(handler).listen(port, h, r))));
}
async function startRouter(up, rp) {
  const env = { ...process.env, OPENCODE_ROUTER_PORT: String(rp), TILLANDSIAS_LEMONADE_URL: `http://localhost:${up}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: "windows",
    OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_CLOUD_FILE: roles + ".none", NO_PROXY: "localhost", no_proxy: "localhost" };
  for (const k of Object.keys(env)) if (/^https?_proxy$/i.test(k)) delete env[k];
  const p = spawn(process.execPath, [router], { env, stdio: "ignore" });
  for (let i = 0; i < 80; i++) { try { if ((await fetch(`http://localhost:${rp}/health`)).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }
  return p;
}
const turn = async (rp, modelName, content, extra = []) => {
  const x = await fetch(`http://localhost:${rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(30000), headers: { "content-type": "application/json" },
    // 2943-f7su: a long turn follows a short first exchange, so its fixed part
    // (system + tools + first user message) fits and the refusal is the
    // compaction-shaped overflow, not the final fixed-prompt one.
    body: JSON.stringify({ model: modelName, messages: [...extra, ...(content.length > 20000 ? [{ role: "user", content: "start" }, { role: "assistant", content: "ok" }] : []), { role: "user", content }] }) });
  const t = await x.text();
  let b = {}; try { b = JSON.parse(t); } catch {}
  return { status: x.status, served: (t.match(/SERVED:([\w-]+)/) || [])[1] || "none",
    refused: x.status === 400 && b.error?.code === "context_length_exceeded" && /refused:context-overflow/.test(b.error?.message) && /\/compact/.test(b.error?.message),
    raw400: x.status === 400 && b.error?.code !== "context_length_exceeded", source: x.headers.get("x-context-count-source") || "-", text: t.slice(0, 200) };
};
const base = Number(basePort);
await stub(base, false); await stub(base + 2, true);
const ra = await startRouter(base, base + 1), rb = await startRouter(base + 2, base + 3);
const A = base + 1, B = base + 3, cjk = "漢".repeat(50000);
const out = {};
out.control = await turn(A, "think", "x".repeat(6000));
out.routes = await turn(A, "think", "x".repeat(205000));
out.overA = await turn(A, "think", "x".repeat(400000));
out.denseA = await turn(A, "fast", cjk);
const history = []; for (let i = 0; i < 26; i++) history.push({ role: i % 2 ? "assistant" : "user", content: "y".repeat(10400) });
out.compact = await turn(A, "auto", "Provide a detailed prompt for continuing our conversation above. Focus on information that would be helpful for continuing the conversation.",
  [{ role: "system", content: "You are a helpful AI assistant tasked with summarizing conversations." }, ...history]);
out.pool = await turn(A, "think", "POOL-EXHAUSTED short turn");
out.denseB = await turn(B, "fast", cjk);
out.overB = await turn(B, "think", "x".repeat(400000));
// Async: the stub Lemonade lives in this process and must keep answering.
const runLimits = async (port, file) => { copyFileSync(cfg, file);
  const note = (await promisify(execFile)("bash", ["-c", 'source "$1"; opencode_router_limits "$2"', "_", lib, file], { encoding: "utf8",
    env: { ...process.env, OPENCODE_ROUTER_PORT: String(port), OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_HOST_PROFILE: "windows", OPENCODE_ROUTER_LIMITS_WAIT_MS: "1500" } })).stdout.trim();
  let c = {}; try { c = JSON.parse(readFileSync(file, "utf8")); } catch {}
  const all = ["lemonade-router", "lemonade"].flatMap(p => Object.values(c.provider?.[p]?.models || {}));
  return { note, auto: c.provider?.["lemonade-router"]?.models?.auto?.limit ?? {}, ok: all.length === 4 && all.every(m => m.limit?.context === (port === A && m.id ? CTX[m.id] : 65536) && m.limit?.output === Math.max(1024, Math.min(16384, Math.floor(m.limit.context / 4)))) }; // 2952-5rcx: at most 16384
};
try { out.limitsLive = await runLimits(A, cfg + ".live"); } catch (e) { out.limitsLive = { note: String(e.message).slice(0, 200), ok: false }; }
try { out.limitsStatic = await runLimits(base + 4, cfg + ".static"); } catch (e) { out.limitsStatic = { note: String(e.message).slice(0, 200), ok: false }; }
console.log(JSON.stringify(out)); ra.kill(); rb.kill(); process.exit(0);
]==])

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs", ROOT .. "/images/default/lib-local-models.sh",
    ABS .. "/roles.json", ABS .. "/config.json", tostring(base) }, timeout_ms = 180000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end
local function show(t) return t and (t.served .. " status=" .. tostring(t.status) .. " source=" .. t.source .. " " .. t.text) or "nil" end

arm("1 ROUTES a 43k-token ~205k-char turn routes to the 65536 model", r.routes.served == "Big-65k", show(r.routes))
arm("2a OVER an exact over-limit count is a typed refusal advising /compact", r.overB.refused and r.overB.served == "none", show(r.overB))
arm("2b OVER a server overflow is the same typed refusal", r.overA.refused and not r.overA.raw400, show(r.overA))
arm("3a DENSE dense text is counted by /tokenize and fits by the real count", r.denseB.served == "Big-65k" and r.denseB.source == "tokenize", show(r.denseB))
arm("3b DENSE without /tokenize, an under-counted turn is a typed refusal, not a raw 400", r.denseA.refused and not r.denseA.raw400, show(r.denseA))
arm("4 COMPACT a /compact request on a full session routes", r.compact.served == "Big-65k", show(r.compact))
arm("5a LIMITS live limits from the router on every lemonade model", r.limitsLive.ok and (r.limitsLive.note or ""):find("source live", 1, true) ~= nil, r.limitsLive.note)
arm("5b LIMITS static limits from the role map when the router is down", r.limitsStatic.ok and (r.limitsStatic.note or ""):find("static-profile", 1, true) ~= nil, r.limitsStatic.note)
arm("7 POOL a shared-pool 'Context size has been exceeded.' 500 is the typed 400", r.pool.refused, show(r.pool))
-- OpenCode v1.19.6 session/overflow.ts: with no limit.input, compaction fires at
-- tokens >= context - min(limit.output, 32000) || 32000 (provider/transform.ts
-- maxOutputTokens; OUTPUT_TOKEN_MAX 32_000). A model of OpenCode, not OpenCode live.
local function usable(ctx, output)
    local o = math.min(output or 0, 32000); if o == 0 then o = 32000 end
    return ctx - o
end
local BASELINE = 31635 -- the measured first turn of a forge session (2764-kjun)
local lim = r.limitsLive.auto or {}
local u = usable(lim.context or 0, lim.output)
arm("8a COMPACT-AT a ~31k session does not compact under the written limits", BASELINE + 2048 < u, u)
arm("8b COMPACT-AT a session at the limit compacts", (lim.context or 0) > 0 and u <= (lim.context or 0) - 1024, u)
arm("8c COMPACT-AT after one compaction (baseline + an 8k summary) it does not compact again", BASELINE + 8192 < u, u)
arm("8d CONTROL limit.context alone compacts a ~31k session at once (why output is set)", BASELINE + 2048 >= usable(lim.context or 0, nil), usable(lim.context or 0, nil))
arm("6 CONTROL a short turn still goes to the role's first model", r.control.served == "Big-65k", show(r.control))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
