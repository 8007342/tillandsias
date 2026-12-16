-- @env PATH
-- @trace order:2875-3w9v, spec:inference-policy-router
--
-- test-router-first-turn-guard.lua — no OpenCode agent's resolved local model
-- has a per-sequence limit below OpenCode's first turn. Coordinator review of
-- #2450 (2026-12-15): linux-cuda's Qwen3-4B advertises 14745, but OpenCode's
-- first turn (system prompt, instructions, tools) is ~42.3k, so every agent
-- routed to the 4B (local-build/local-plan via local-router, lemon-delegate,
-- the router's fast/delegate picks) would overflow on turn one. Ruling (c)+(a):
-- the 4B serves only the router's own short classification call; an agent
-- whose model is below first_turn_tokens (images/default/local-models-roles.json,
-- the ONE place: ~42.3k coordinator-measured 2026-12-15, plus 10% = 46530) is
-- rerouted to a model at or above it.
--
-- Live, over EVERY profile of the real role map, against a stub Lemonade reached
-- BY NAME (localhost) listing that profile's chat role models as downloaded and
-- loaded (each at its param_set ctx_size, else chat_ctx_size):
--   1 AGENTS    every agent turn (auto, fast, delegate, code, think; with tools)
--               of a non-exempt profile is served by a model whose /v1/limits
--               context is >= first_turn_tokens
--   2 CONFIG    opencode_router_limits leaves no lemonade model, and no
--               local-router (local-build/local-plan), below first_turn_tokens
--               in a non-exempt profile (local-router planted on the smallest)
--   3 EXEMPT    a profile with first_turn_exempt really has no model at or above
--               first_turn_tokens, and its note says no-model-reaches-first-turn;
--               every other profile has one (never a silent overflow)
--   4 NEGATIVE  negative control: linux-cuda with first_turn_tokens removed (no
--               reroute), a delegate turn lands on the 4B and this guard flags it
--   5 POSITIVE  the router's own classification call on linux-cuda still goes
--               to Qwen3-4B-Instruct-2507-GGUF
--   6 REROUTE   linux-cuda fast and delegate turns are served by Qwen4-35B-A3B
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-first-turn-guard.lua
-- Verdict: ok:router-first-turn-guard:<n> arms | violation:router-first-turn-guard:<n>-failed

local NAME = "router-first-turn-guard"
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

local REL = "target/plan-scratch/router-first-turn-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import { spawn, execFile } from "node:child_process"; import { promisify } from "node:util"; import { lookup } from "node:dns/promises";
import { readFileSync, writeFileSync } from "node:fs";
const [router, lib, rolesPath, dir, basePort] = process.argv.slice(2);
const MAP = JSON.parse(readFileSync(rolesPath, "utf8"));
const FT = Number(MAP.first_turn_tokens) || 0;
const CHAT_ROLES = ["ROUTER", "DELEGATE", "FAST", "CODE", "THINK", "VISION"];
let MODELS = [], LOADED = [], classifyModels = [];
const hosts = [...new Set((await lookup("localhost", { all: true })).map(a => a.address))];
const handler = (req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
  const send = v => { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
  if (req.url.endsWith("/models")) return send({ data: MODELS });
  if (req.url.endsWith("/health")) return send({ status: "ok", max_models: { llm: -1 },
    all_models_loaded: LOADED.map(([model_name, ctx_size]) => ({ model_name, type: "llm", status: "ready", recipe_options: { ctx_size } })) });
  if (req.url.endsWith("/tokenize")) return send({ tokens: [1, 2, 3] });
  let b = {}; try { b = JSON.parse(raw); } catch {}
  if (b.max_tokens === 8) { classifyModels.push(b.model); return send({ choices: [{ message: { role: "assistant", content: "CODE" } }] }); }
  send({ model: b.model, choices: [{ message: { role: "assistant", content: "SERVED:" + b.model } }], usage: { prompt_tokens: 10, completion_tokens: 2 } });
}); };
const base = Number(basePort);
await Promise.all(hosts.map(h => new Promise(r => http.createServer(handler).listen(base, h, r))));
function shape(p, name) {
  const chat = [...new Set(CHAT_ROLES.flatMap(r => p.roles?.[r] || []))];
  const ctxOf = id => { for (const f of Object.values(p.param_sets || {})) if (f.model === id && f._treatment !== true && f.ctx_size) return f.ctx_size; return p.chat_ctx_size || 32768; };
  const vision = new Set(p.roles?.VISION || []);
  MODELS = chat.map(id => ({ id, context_length: 8192, downloaded: true, recipe: "llamacpp", size: /3[0-9]B|27B/.test(id) ? 22 : 4,
    labels: ["chat", "tool-calling", ...(vision.has(id) ? ["vision"] : [])] }));
  LOADED = chat.map(id => [id, ctxOf(id)]);
  return chat;
}
let port = base + 1;
async function startRouter(file, profile) {
  const rp = port++;
  const env = { ...process.env, OPENCODE_ROUTER_PORT: String(rp), TILLANDSIAS_LEMONADE_URL: `http://localhost:${base}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: profile,
    OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_ROLES_FILE: file, OPENCODE_ROUTER_CLOUD_FILE: file + ".none", NO_PROXY: "localhost", no_proxy: "localhost" };
  for (const k of Object.keys(env)) if (/^https?_proxy$/i.test(k) || k === "TILLANDSIAS_SCRIPT_RUNNER_BIN" || /^OPENCODE_ROUTER_MODEL_/.test(k)) delete env[k];
  const p = spawn(process.execPath, [router], { env, stdio: "ignore" });
  for (let i = 0; i < 80; i++) { try { if ((await fetch(`http://localhost:${rp}/health`)).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }
  return { p, rp };
}
const TOOLS = [{ type: "function", function: { name: "read", description: "read a file", parameters: { type: "object", properties: {} } } }];
async function turn(rp, model) {
  const x = await fetch(`http://localhost:${rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(30000), headers: { "content-type": "application/json" },
    body: JSON.stringify({ model, tools: TOOLS, messages: [{ role: "system", content: "You are an agent." }, { role: "user", content: "Write a function that adds two numbers." }] }) });
  return ((await x.text()).match(/SERVED:([\w.\-]+)/) || [])[1] || "none";
}
async function profileRun(file, name, agents = ["auto", "fast", "delegate", "code", "think"]) {
  const p = JSON.parse(readFileSync(file, "utf8")).profiles[name];
  const chat = shape(p, name);
  classifyModels = [];
  const r = await startRouter(file, name);
  const lim = await (await fetch(`http://localhost:${r.rp}/v1/limits`, { signal: AbortSignal.timeout(10000) })).json();
  const served = {};
  for (const a of agents) served[a] = await turn(r.rp, a);
  // The generated config: every chat model on the lemonade provider, local-router on the smallest.
  const smallest = chat.slice().sort((a, b) => (lim.models?.[a]?.context ?? 0) - (lim.models?.[b]?.context ?? 0))[0];
  const cfg = `${dir}/${name}-${port}.json`;
  writeFileSync(cfg, JSON.stringify({ provider: { "lemonade-router": { models: { auto: { name: "auto" }, delegate: { name: "delegate" } } },
    lemonade: { models: { ...Object.fromEntries(chat.map(id => [id, { name: id }])), "local-router": { id: smallest, name: "local-router" } } } },
    agent: { "local-build": { model: "lemonade/local-router" }, "local-plan": { model: "lemonade/local-router" } } }));
  const env = { ...process.env, OPENCODE_ROUTER_PORT: String(r.rp), OPENCODE_ROUTER_ROLES_FILE: file, OPENCODE_ROUTER_HOST_PROFILE: name, OPENCODE_ROUTER_LIMITS_WAIT_MS: "3000" };
  delete env.TILLANDSIAS_SCRIPT_RUNNER_BIN;
  const note = (await promisify(execFile)("bash", ["-c", 'source "$1"; opencode_router_limits "$2"', "_", lib, cfg], { encoding: "utf8", env })).stdout.trim();
  r.p.kill();
  const c = JSON.parse(readFileSync(cfg, "utf8"));
  const lem = Object.fromEntries(Object.entries(c.provider.lemonade.models).map(([k, m]) => [k, { id: m.id || k, context: m.limit?.context ?? 0 }]));
  const limits = Object.fromEntries(chat.map(id => [id, lim.models?.[id]?.context ?? 0]));
  return { name, exempt: p.first_turn_exempt || "", limits, served: Object.fromEntries(Object.entries(served).map(([a, id]) => [a, { id, limit: limits[id] ?? 0 }])),
    lemonade: lem, note, classify: [...new Set(classifyModels)] };
}
const out = { ft: FT, profiles: [] };
for (const name of Object.keys(MAP.profiles)) out.profiles.push(await profileRun(rolesPath, name));
// Negative control: the same role map without first_turn_tokens (no reroute).
const bare = JSON.parse(readFileSync(rolesPath, "utf8")); delete bare.first_turn_tokens;
writeFileSync(`${dir}/roles-noreroute.json`, JSON.stringify(bare));
out.negative = await profileRun(`${dir}/roles-noreroute.json`, "linux-cuda", ["delegate"]);
console.log(JSON.stringify(out)); process.exit(0);
]==])

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs", ROOT .. "/images/default/lib-local-models.sh",
    ROOT .. "/images/default/local-models-roles.json", ABS, tostring(base) }, timeout_ms = 300000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end
local FT = tonumber(r.ft) or 0
if FT <= 0 then verdict.could_not_run(NAME, "images/default/local-models-roles.json names no first_turn_tokens") end

-- The guard: every agent's resolved model below FT, in a profile that is not exempt.
local function guard(p)
    local bad = {}
    if p.exempt ~= "" then return bad end
    for agent, s in pairs(p.served) do
        if (tonumber(s.limit) or 0) < FT then bad[#bad + 1] = p.name .. ":" .. agent .. "->" .. s.id .. "(" .. tostring(s.limit) .. ")" end
    end
    for key, m in pairs(p.lemonade) do
        if (tonumber(m.context) or 0) < FT then bad[#bad + 1] = p.name .. ":lemonade/" .. key .. "->" .. m.id .. "(" .. tostring(m.context) .. ")" end
    end
    table.sort(bad)
    return bad
end
local function fits_any(p)
    for _, v in pairs(p.limits) do if (tonumber(v) or 0) >= FT then return true end end
    return false
end

local agent_bad, cfg_bad, exempt_bad = {}, {}, {}
for _, p in ipairs(r.profiles) do
    local row = {}
    for _, a in ipairs({ "auto", "fast", "delegate", "code", "think" }) do
        local s = p.served[a] or {}
        row[#row + 1] = a .. "=" .. tostring(s.id) .. "(" .. tostring(s.limit) .. ")"
    end
    local lr = p.lemonade["local-router"] or {}
    out.line("map: " .. p.name .. (p.exempt ~= "" and " [exempt]" or "") .. " " .. table.concat(row, " ")
        .. " local-router=" .. tostring(lr.id) .. "(" .. tostring(lr.context) .. ")")
    for _, b in ipairs(guard(p)) do
        if b:find(":lemonade/", 1, true) then cfg_bad[#cfg_bad + 1] = b else agent_bad[#agent_bad + 1] = b end
    end
    if p.exempt ~= "" then
        if fits_any(p) then exempt_bad[#exempt_bad + 1] = p.name .. ":stale-exemption" end
        if not p.note:find("no-model-reaches-first-turn", 1, true) then exempt_bad[#exempt_bad + 1] = p.name .. ":note " .. p.note end
    elseif not fits_any(p) then
        exempt_bad[#exempt_bad + 1] = p.name .. ":no-model-reaches-first-turn-without-first_turn_exempt"
    end
end
arm("1 AGENTS every non-exempt profile's agent turns land on a model at or above first_turn_tokens " .. FT,
    #agent_bad == 0 and #r.profiles >= 6, table.concat(agent_bad, " "))
arm("2 CONFIG no lemonade model or local-router below first_turn_tokens in a non-exempt profile", #cfg_bad == 0, table.concat(cfg_bad, " "))
arm("3 EXEMPT an exempt profile has no model at the first turn and says so; every other profile has one", #exempt_bad == 0, table.concat(exempt_bad, " "))
local neg = guard(r.negative)
arm("4 NEGATIVE linux-cuda without first_turn_tokens: delegate on the 4B is caught by the guard",
    r.negative.served.delegate and r.negative.served.delegate.id == "Qwen3-4B-Instruct-2507-GGUF" and #neg > 0, table.concat(neg, " "))
local cuda
for _, p in ipairs(r.profiles) do if p.name == "linux-cuda" then cuda = p end end
cuda = cuda or { classify = {}, served = {} }
arm("5 POSITIVE the router's own classification call on linux-cuda goes to the 4B",
    #cuda.classify == 1 and cuda.classify[1] == "Qwen3-4B-Instruct-2507-GGUF", table.concat(cuda.classify, ","))
arm("6 REROUTE linux-cuda fast and delegate turns are served by Qwen4-35B-A3B",
    (cuda.served.fast or {}).id == "Qwen4-35B-A3B-GGUF" and (cuda.served.delegate or {}).id == "Qwen4-35B-A3B-GGUF",
    tostring((cuda.served.fast or {}).id) .. " " .. tostring((cuda.served.delegate or {}).id))

if #failed > 0 then
    out.line("remedy: agentModels() in images/default/opencode-router.mjs and the first-turn block of opencode_router_limits in images/default/lib-local-models.sh; a profile no model can serve names why in first_turn_exempt")
    verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1)
end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
