-- @env PATH
-- @trace order:2891-v9mr, spec:inference-policy-router
--
-- test-router-turn-knobs.lua — per-class turn knobs in the forge router
-- (operator question 2026-12-16): the real images/default/opencode-router.mjs
-- under node, against a stub Lemonade on localhost that records every
-- /chat/completions body byte for byte (no live model, no GPU, no network).
-- The "before" router is the one at BASE (linux-next before 2891-v9mr), read
-- with git show into the scratch dir.
--   1 DEFAULTS  the shipped role map (linux-cuda): for every class (pinned fast,
--               code, think, vision, delegate, and auto with its classifier call)
--               the bodies sent upstream are byte-identical to BASE's
--   2 CONTROL   negative control: FAST with thinking false and max_tokens 256
--               changes the FAST body to exactly BASE's plus
--               chat_template_kwargs.enable_thinking=false and max_tokens 256;
--               CODE (no knob) stays byte-identical
--   3 CLIENT    a client's own enable_thinking and a smaller max_tokens win
--   4 BUDGET    measured per-request at llama.cpp b12973 (server-common.cpp:1683-1697):
--               THINK reasoning_budget 512 sends reasoning_budget_tokens 512; a
--               class with thinking false never sends it; no default body has a
--               reasoning_budget_tokens or thinking_budget_tokens
--   5 SEQFIT    a ~20k-token turn whose role prefers Small (ctx 32768, np 4,
--               kv-unified: 14745 per sequence): fit_by_seq off picks Small
--               (today: the pool fits), on picks Big (131072); the span names
--               est_ctx and seq_limit
--   6 EVENT     router.decision carries class, model, thinking, reasoning_budget,
--               max_tokens, est_ctx, seq_limit, tokens_in, tokens_out,
--               latency_ms, outcome, ts_ms, provider, model_version; its keys are
--               inside DECISION_FIELDS and curated.rs ROUTER_DECISION; a
--               default span has no knob keys
--   7 OTEL      every OTEL_MAP key is a decision field; model, tokens_in,
--               tokens_out and max_tokens map to their gen_ai.* names; the
--               shipped turn_knobs are all off
-- node is needed (arms 1-6 are live); none: could-not-run.
-- Usage: tillandsias-plan script run scripts/lua/test-router-turn-knobs.lua
-- Verdict: ok:router-turn-knobs:<n> arms | violation:router-turn-knobs:<n>-failed

local NAME = "router-turn-knobs"
local fixture = require("common.fixture")
local sh = require("common.shell")
local ROOT = fixture.repo_root()
local BASE = "5a67c9b841136d3270d6d580d2d04e7a2ac89795"

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (every live arm runs the router)") end

local REL = "target/plan-scratch/router-turn-knobs-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local before = sh.run("before-router", 'git -C "$1" show "$2:images/default/opencode-router.mjs" > "$3"',
    { args = { ROOT, BASE, ABS .. "/router-before.mjs" }, env = { GIT_CEILING_DIRECTORIES = fixture.plain_path(ROOT .. "/..") } })
if before.outcome ~= "ran" then verdict.could_not_run(NAME, "git show " .. BASE .. " failed (shallow clone?): " .. (before.stderr or "")) end

local ROLES = ROOT .. "/images/default/local-models-roles.json"
local MJS = fs.read("images/default/opencode-router.mjs")
local RS = fs.read("crates/tillandsias-metrics/src/curated.rs")

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import { spawn } from "node:child_process"; import { lookup } from "node:dns/promises";
import { readFileSync, writeFileSync, existsSync } from "node:fs";
const [after, before, shipped, dir, basePort] = process.argv.slice(2);
const MODEL = "Qwen3-4B-Instruct-2507-GGUF";
const mk = (id, ctx) => ({ id, context_length: ctx, downloaded: true, recipe: "llamacpp", size: 4,
  checkpoint: `unsloth/${id}:Q4_K_M`, labels: ["chat", "tool-calling", "vision"] });
let MODELS = [mk(MODEL, 65536)];
let seen = [];
const hosts = [...new Set((await lookup("localhost", { all: true })).map(a => a.address))];
const base = Number(basePort);
await Promise.all(hosts.map(h => new Promise(r => http.createServer((req, res) => {
  let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
    const send = (v, s = 200) => { res.writeHead(s, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
    if (req.url.endsWith("/models")) return send({ data: MODELS });
    if (req.url.endsWith("/health")) return send({ status: "ok", max_models: { llm: -1 },
      all_models_loaded: MODELS.map(m => ({ model_name: m.id, type: "llm", status: "ready" })) });
    if (req.url.endsWith("/tokenize")) return send({ error: "no" }, 404);
    seen.push(raw);
    if (raw.includes("Classify the user's task")) return send({ choices: [{ message: { role: "assistant", content: "CODE" } }] });
    send({ choices: [{ message: { role: "assistant", content: "served" } }], usage: { prompt_tokens: 20, completion_tokens: 7 } });
  }); }).listen(base, h, r))));
let port = base;
async function session(name, router, roles, profile, turns) {
  port += 1;
  const file = `${dir}/${name}.ndjson`;
  const env = { PATH: process.env.PATH, OPENCODE_ROUTER_PORT: String(port), TILLANDSIAS_LEMONADE_URL: `http://localhost:${base}/api/v1`,
    OPENCODE_ROUTER_HOST_PROFILE: profile, OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_DECISION_FILE: file,
    OPENCODE_ROUTER_CLOUD_FILE: `${dir}/none.txt`, TILLANDSIAS_EXPERT_SERVE_PORT: "1", NO_PROXY: "localhost", no_proxy: "localhost" };
  const p = spawn(process.execPath, [router], { env, stdio: ["ignore", "ignore", "pipe"] });
  let err = ""; p.stderr.on("data", c => err += c);
  for (let i = 0; i < 80; i++) { try { if ((await fetch(`http://localhost:${port}/health`)).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }
  const bodies = {};
  for (const [key, req] of turns) {
    seen = [];
    const r = await fetch(`http://localhost:${port}/v1/chat/completions`, { method: "POST",
      headers: { "content-type": "application/json" }, body: JSON.stringify(req), signal: AbortSignal.timeout(20000) });
    await r.text();
    bodies[key] = seen;
  }
  await new Promise(s => setTimeout(s, 300));
  p.kill();
  const events = existsSync(file) ? readFileSync(file, "utf8").split("\n").filter(Boolean).map(l => JSON.parse(l)) : [];
  return { bodies, events, err: err.slice(0, 400) };
}
const turn = (model, extra = {}) => ({ model: `lemonade-router/${model}`, stream: false, temperature: 0.2,
  messages: [{ role: "user", content: `synthetic ${model} turn` }], ...extra });
const CLASSES = ["fast", "code", "think", "vision", "delegate", "auto"].map(c => [c, turn(c)]);
const map = JSON.parse(readFileSync(shipped, "utf8"));
const withKnobs = (classes, fit) => { const m = structuredClone(map); m.turn_knobs = { fit_by_seq: fit, classes }; return m; };
const knobFile = `${dir}/roles-knobs.json`;
writeFileSync(knobFile, JSON.stringify(withKnobs({ FAST: { thinking: false, max_tokens: 256 },
  THINK: { reasoning_budget: 512 }, VISION: { thinking: false, reasoning_budget: 512 } }, false)));
const out = {};
out.before = await session("before", before, shipped, "linux-cuda", CLASSES);
out.after = await session("after", after, shipped, "linux-cuda", CLASSES);
out.knobs = await session("knobs", after, knobFile, "linux-cuda", [...CLASSES,
  ["client", turn("fast", { max_tokens: 100, chat_template_kwargs: { enable_thinking: true } })]]);
// SEQFIT: FAST prefers Small; a ~20k-token turn fits Small's pool but not its sequence.
const seqRoles = fit => ({ turn_knobs: { fit_by_seq: fit, classes: {} }, profiles: { t: { max_resident: 4,
  roles: { FAST: ["Small", "Big"], CODE: ["Big"], THINK: ["Big"] }, preload: ["Small", "Big"],
  llamacpp_args: { Small: "--parallel 4 --kv-unified" } } } });
writeFileSync(`${dir}/seq-off.json`, JSON.stringify(seqRoles(false)));
writeFileSync(`${dir}/seq-on.json`, JSON.stringify(seqRoles(true)));
MODELS = [mk("Small", 32768), mk("Big", 131072)];
const long = [["long", turn("fast", { messages: [{ role: "user", content: "x".repeat(60000) }] })]];
out.seqOff = await session("seqoff", after, `${dir}/seq-off.json`, "t", long);
out.seqOn = await session("seqon", after, `${dir}/seq-on.json`, "t", long);
for (const s of [out.seqOff, out.seqOn]) s.bodies.long = (s.bodies.long || []).map(b => JSON.stringify({ model: JSON.parse(b).model }));
writeFileSync(`${dir}/result.json`, JSON.stringify(out)); process.exit(0);
]==])

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs",
    ABS .. "/router-before.mjs", ROLES, ABS, tostring(base) }, timeout_ms = 240000 })
local okj, r = pcall(function() return json.parse(fs.read(REL .. "/result.json")) end)
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end

local CLASSES = { "fast", "code", "think", "vision", "delegate", "auto" }
local function same(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b or #a == 0 then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end
local function last(t) return type(t) == "table" and t[#t] or "" end
local function body(s) local ok, v = pcall(json.parse, s or ""); return ok and type(v) == "table" and v or {} end

-- 1 DEFAULTS
local diff = {}
for _, c in ipairs(CLASSES) do
    if not same(r.before.bodies[c], r.after.bodies[c]) then diff[#diff + 1] = c end
end
arm("1 DEFAULTS shipped role map: upstream bodies byte-identical to BASE for every class",
    #diff == 0, "differ=" .. table.concat(diff, ",") .. " err=" .. tostring(r.after.err) .. tostring(r.before.err))

-- 2 CONTROL
local bf, kf = body(last(r.before.bodies.fast)), body(last(r.knobs.bodies.fast))
local kfx = body(last(r.knobs.bodies.fast)); kfx.chat_template_kwargs = nil; kfx.max_tokens = nil
arm("2 CONTROL FAST thinking=false max_tokens=256 changes exactly the FAST body; CODE stays identical",
    last(r.knobs.bodies.fast) ~= last(r.before.bodies.fast)
        and type(kf.chat_template_kwargs) == "table" and kf.chat_template_kwargs.enable_thinking == false
        and kf.max_tokens == 256 and json.encode(kfx) == json.encode(bf)
        and same(r.knobs.bodies.code, r.before.bodies.code),
    last(r.knobs.bodies.fast))

-- 3 CLIENT
local cb = body(last(r.knobs.bodies.client))
arm("3 CLIENT a client's enable_thinking=true and max_tokens 100 win over the knob",
    type(cb.chat_template_kwargs) == "table" and cb.chat_template_kwargs.enable_thinking == true and cb.max_tokens == 100,
    last(r.knobs.bodies.client))

-- 4 BUDGET
local tb, vb = body(last(r.knobs.bodies.think)), body(last(r.knobs.bodies.vision))
local leaked = false
for _, c in ipairs(CLASSES) do
    for _, s in ipairs(r.after.bodies[c] or {}) do
        if s:find("reasoning_budget_tokens", 1, true) or s:find("thinking_budget_tokens", 1, true) then leaked = true end
    end
end
arm("4 BUDGET reasoning_budget_tokens sent per request when set, never with thinking off, never by default",
    tb.reasoning_budget_tokens == 512 and vb.reasoning_budget_tokens == nil
        and type(vb.chat_template_kwargs) == "table" and vb.chat_template_kwargs.enable_thinking == false and not leaked,
    "think=" .. last(r.knobs.bodies.think) .. " vision=" .. last(r.knobs.bodies.vision))

-- 5 SEQFIT
local so, sn = body(last(r.seqOff.bodies.long)), body(last(r.seqOn.bodies.long))
local eo, en = r.seqOff.events[1] or {}, r.seqOn.events[1] or {}
arm("5 SEQFIT fit_by_seq off keeps Small (pool fits); on picks Big (Small's sequence holds 14745)",
    so.model == "Small" and sn.model == "Big" and en.seq_limit == 131072 and eo.seq_limit == 14745
        and tonumber(en.est_ctx) and en.est_ctx > 14745 and en.est_ctx < 32768,
    "off=" .. tostring(so.model) .. " on=" .. tostring(sn.model) .. " ev=" .. json.encode(en) .. " err=" .. tostring(r.seqOn.err))

-- 6 EVENT
local MJS_FIELDS, RS_FIELDS = {}, {}
local set = MJS:match('const DECISION_FIELDS = new Set%(%[(.-)%]%)') or ""
for k in set:gmatch('"([%w_]+)"') do MJS_FIELDS[k] = true end
local block = RS:match("const ROUTER_DECISION: &%[Field%] = &%[(.-)%];") or ""
for k in block:gmatch('%a+%("([%w_]+)"') do RS_FIELDS[k] = true end
local function find(evs, role)
    for _, e in ipairs(evs or {}) do if e.role == role then return e end end
    return {}
end
local fe, te, de = find(r.knobs.events, "FAST"), find(r.knobs.events, "THINK"), find(r.after.events, "FAST")
local stray = {}
for _, e in ipairs({ fe, te, de }) do
    for k, v in pairs(e) do
        if not MJS_FIELDS[k] or not RS_FIELDS[k] then stray[#stray + 1] = k end
        if type(v) == "string" and (#v == 0 or #v > 128 or v:find("[^%w%._:/%+%-]")) then stray[#stray + 1] = k .. "=text" end
    end
end
arm("6 EVENT router.decision names the turn's class, knobs, sizing, usage and provenance; keys allowlisted",
    fe.class == "pinned:FAST" and fe.model == "Qwen3-4B-Instruct-2507-GGUF" and fe.thinking == false
        and fe.max_tokens == 256 and tonumber(fe.est_ctx) and fe.seq_limit == 14745
        and fe.tokens_in == 20 and fe.tokens_out == 7 and tonumber(fe.latency_ms) and fe.outcome == "ok"
        and tonumber(fe.ts_ms) and fe.ts_ms > 1700000000000 and fe.provider == "lemonade" and fe.model_version == "Q4_K_M"
        and te.reasoning_budget == 512 and de.outcome == "ok" and de.thinking == nil and de.max_tokens == nil
        and de.reasoning_budget == nil and #stray == 0 and not table.is_empty(MJS_FIELDS) and not table.is_empty(RS_FIELDS),
    "fast=" .. json.encode(fe) .. " stray=" .. table.concat(stray, ","))

-- 7 OTEL + shipped defaults
local otel = MJS:match("export const OTEL_MAP = {(.-)};") or ""
local omap, obad = {}, {}
for k, v in otel:gmatch('([%w_]+): "([%w%._]+)"') do
    omap[k] = v
    if not MJS_FIELDS[k] then obad[#obad + 1] = k end
end
local shipped = json.parse(fs.read("images/default/local-models-roles.json")).turn_knobs or {}
local on = shipped.fit_by_seq ~= false
for _, k in pairs(shipped.classes or {}) do
    for _, f in ipairs({ "thinking", "reasoning_budget", "max_tokens" }) do
        if k[f] ~= nil and k[f] ~= json.null then on = true end
    end
end
arm("7 OTEL mapping covers decision fields with gen_ai.* names; shipped knobs are all off",
    #obad == 0 and omap.model == "gen_ai.request.model" and omap.tokens_in == "gen_ai.usage.input_tokens"
        and omap.tokens_out == "gen_ai.usage.output_tokens" and omap.max_tokens == "gen_ai.request.max_tokens"
        and not on and shipped.classes ~= nil,
    "bad=" .. table.concat(obad, ",") .. " on=" .. tostring(on))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then
    out.line("remedy: knobsFor()/applyKnobs()/fitsFor()/decisionEvent() in images/default/opencode-router.mjs, turn_knobs in images/default/local-models-roles.json, ROUTER_DECISION in crates/tillandsias-metrics/src/curated.rs")
    verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1)
end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
