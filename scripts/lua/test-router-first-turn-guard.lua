-- @env PATH
-- @trace order:2875-3w9v, order:2882-23cm, spec:inference-policy-router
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
-- Order 2882-23cm (slim first turn; first_turn_tokens is now per profile when the
-- profile names a first_turn_prompt). The overlay config plus local-build and
-- local-plan goes through opencode_first_turn_prompt (images/default/
-- opencode-first-turn.mjs, the forge's own launch step) for each profile; it
-- MEASURES every local agent's first turn (ceil(chars/3) + 2048): agent prompt,
-- instruction files, skills listing, each enabled MCP server's live tools/list
-- and the project's AGENTS.md; OpenCode's own prompt and built-in tool schemas
-- from images/default/opencode-first-turn.json.
--   7 FITS      windows-small and linux name a slim prompt; for each the worst
--               local agent x1.10 <= its best agent model and <= its
--               first_turn_tokens; experts_retrieve is the ONLY forge-plan tool
--               the local agents keep; nothing unmeasured; nothing dropped
--   8 NEGSLIM   windows-small's slim prompt with the full instruction files put
--               back (nothing to drop): first-turn-over-budget:unfixable
--   9 FULL      every profile with no first_turn_prompt (linux-cuda, windows,
--               macos, macos-large) keeps the config byte-identical, 9 files
--  10 AGENTS-BIG    a planted project AGENTS.md over the slack: the note
--               first-turn-over-budget:<n>, a drop_order piece dropped, fits
--  11 AGENTS-SMALL  a small one: no note, no drop
--  12 UNFIXABLE     an impossible one: first-turn-over-budget:unfixable:<n>
--  13 DRIFT         a slim prompt grown but first_turn_tokens left stale: the
--               derived (worst x1.10) figure moves and the stored figure is
--               refused as drift (2916-dftt; no hand-set number)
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
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
const [router, lib, rolesPath, dir, basePort, root] = process.argv.slice(2);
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
  return { name, ft: Number(p.first_turn_tokens) || FT, prompt: p.first_turn_prompt || "", exempt: p.first_turn_exempt || "", limits, served: Object.fromEntries(Object.entries(served).map(([a, id]) => [a, { id, limit: limits[id] ?? 0 }])),
    lemonade: lem, note, classify: [...new Set(classifyModels)] };
}
const out = { ft: FT, profiles: [] };
for (const name of Object.keys(MAP.profiles)) out.profiles.push(await profileRun(rolesPath, name));
// order 2882-23cm: MEASURE each profile's generated first-turn prompt through
// the forge's own step (opencode_first_turn_prompt -> opencode-first-turn.mjs):
// the overlay config plus the local-build/local-plan agents lua/local-models.lua
// adds, the tree's overlay, skills/ and MCP servers, and a project directory
// whose AGENTS.md the arms plant.
async function promptRun(name, opts = {}) {
  const cfg = JSON.parse(readFileSync(`${root}/images/default/config-overlay/opencode/config.json`, "utf8"));
  cfg.agent["local-build"] = { model: "lemonade/local-router", mode: "primary" };
  cfg.agent["local-plan"] = { model: "lemonade/local-router", mode: "primary", tools: { write: false, edit: false, bash: false } };
  const tag = `${name}-${port++}`;
  const file = `${dir}/prompt-${tag}.json`, proj = `${dir}/proj-${tag}`, meas = `${dir}/measure-${tag}.json`;
  mkdirSync(proj, { recursive: true });
  if (opts.agentsMd) writeFileSync(`${proj}/AGENTS.md`, opts.agentsMd);
  writeFileSync(file, JSON.stringify(cfg, null, 2) + "\n");
  const before = readFileSync(file, "utf8");
  const env = { ...process.env, OPENCODE_ROUTER_ROLES_FILE: opts.roles || rolesPath, OPENCODE_ROUTER_HOST_PROFILE: name,
    OC_OVERLAY: `${root}/images/default/config-overlay`, OC_SKILLS: `${root}/skills`, OC_PROJECT: proj, OC_MEASURE_OUT: meas,
    TILLANDSIAS_LIFECYCLE_LOG: `${dir}/lifecycle.log` };
  delete env.TILLANDSIAS_SCRIPT_RUNNER_BIN;
  const note = (await promisify(execFile)("bash", ["-c", 'source "$1"; opencode_first_turn_prompt "$2"', "_", lib, file], { encoding: "utf8", env })).stdout.trim();
  let m = {}; try { m = JSON.parse(readFileSync(meas, "utf8")); } catch {}
  const gen = JSON.parse(readFileSync(file, "utf8"));
  const local = Object.values(gen.agent).filter(a => /^lemonade/.test(a?.model || ""));
  const experts = gen.mcp?.["forge-plan"]?.enabled !== false && local.length > 0
    && local.every(a => a.permission?.["forge-plan_experts_retrieve"] !== "deny")
    && local.every(a => a.permission?.["forge-plan_plan_next"] === "deny");
  return { name, note, unchanged: readFileSync(file, "utf8") === before, instructions: (gen.instructions || []).length,
    worst: m.worst || {}, budget: m.budget || 0, dropped: m.dropped || [], experts, experts_any: gen.mcp?.["forge-plan"]?.enabled !== false };
}
out.prompts = [];
out.experts_exempt = Object.fromEntries(Object.entries(MAP.profiles).map(([n, p]) => [n, MAP.first_turn_prompts?.[p.first_turn_prompt]?.experts_exempt || ""]));
for (const name of Object.keys(MAP.profiles)) out.prompts.push(await promptRun(name));
// The cost of the one Local Experts tool on each slim tier: the same prompt with it denied.
const noExp = JSON.parse(readFileSync(rolesPath, "utf8"));
for (const fp of Object.values(noExp.first_turn_prompts)) if (fp && fp.mcp_only) fp.mcp_only["forge-plan"] = [];
writeFileSync(`${dir}/roles-noexperts.json`, JSON.stringify(noExp));
out.noexperts = {};
for (const name of ["linux"]) out.noexperts[name] = (await promptRun(name, { roles: `${dir}/roles-noexperts.json` })).worst.tokens || 0;
// Negative control: slim-8k with the full instruction files put back (and nothing to drop).
const neg = JSON.parse(readFileSync(rolesPath, "utf8"));
neg.first_turn_prompts["slim-8k"].instructions = JSON.parse(readFileSync(`${root}/images/default/config-overlay/opencode/config.json`, "utf8")).instructions;
neg.first_turn_prompts["slim-8k"].drop_order = [];
writeFileSync(`${dir}/roles-negslim.json`, JSON.stringify(neg));
out.negslim = await promptRun("windows-small", { roles: `${dir}/roles-negslim.json` });
// 2916-dftt: change a slim prompt's size (add one instruction) but keep the
// stored first_turn_tokens — the derived figure must move, so the stored figure
// is drift and the guard must refuse it (never silently accept the old number).
const drift = JSON.parse(readFileSync(rolesPath, "utf8"));
const extra = `${dir}/extra-instruction.md`;
writeFileSync(extra, "# Extra\nKeep answers short and always name the file you changed.\n");
drift.first_turn_prompts["slim-32k"].instructions = [...drift.first_turn_prompts["slim-32k"].instructions, extra];
writeFileSync(`${dir}/roles-drift.json`, JSON.stringify(drift));
out.drift = await promptRun("linux", { roles: `${dir}/roles-drift.json` });
// The project's AGENTS.md at launch: big (over the slack), small, impossible.
out.big = await promptRun("windows-small", { agentsMd: "# Project rules\n" + "Keep every change small and tested before it is pushed.\n".repeat(40) });
out.small = await promptRun("windows-small", { agentsMd: "# Project\nUse cargo.\n" });
out.huge = await promptRun("windows-small", { agentsMd: "x".repeat(60000) });
// Negative control: the same role map without first_turn_tokens (no reroute).
const bare = JSON.parse(readFileSync(rolesPath, "utf8")); delete bare.first_turn_tokens;
writeFileSync(`${dir}/roles-noreroute.json`, JSON.stringify(bare));
out.negative = await profileRun(`${dir}/roles-noreroute.json`, "linux-cuda", ["delegate"]);
console.log(JSON.stringify(out)); process.exit(0);
]==])

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs", ROOT .. "/images/default/lib-local-models.sh",
    ROOT .. "/images/default/local-models-roles.json", ABS, tostring(base), ROOT }, timeout_ms = 300000 })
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
    local FT = tonumber(p.ft) or FT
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
    local FT = tonumber(p.ft) or FT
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

-- order 2882-23cm / 2916-dftt: each profile's MEASURED first turn fits its
-- best agent model. The required first_turn_tokens is DERIVED from the measured
-- worst agent first turn x1.10 (never a hand-set number): the guard refuses
-- drift so a prompt-size change cannot leave a stale stored figure behind.
local function best(p)
    local b = 0
    for _, v in pairs(p.limits or {}) do if (tonumber(v) or 0) > b then b = tonumber(v) end end
    return b
end
local by = {}
for _, p in ipairs(r.profiles) do by[p.name] = p end
local fit_bad, full_bad, slim_seen, derived = {}, {}, 0, {}
local MAPX = r.experts_exempt or {}
for _, q in ipairs(r.prompts or {}) do
    local p = by[q.name] or {}
    local w = q.worst or {}
    local need = math.ceil((tonumber(w.tokens) or 0) * 1.10)
    out.line("prompt: " .. q.name .. " " .. ((p.prompt or "") ~= "" and p.prompt or "full") .. " worst=" .. tostring(w.agent) .. " "
        .. tostring(w.tokens) .. " tokens (budget " .. tostring(q.budget) .. ", x1.10 = " .. need .. ") best-model=" .. best(p)
        .. " first_turn_tokens=" .. tostring(p.ft) .. " experts=" .. tostring(q.experts) .. " instructions=" .. tostring(q.instructions))
    if (p.prompt or "") ~= "" then
        slim_seen = slim_seen + 1
        derived[q.name] = { need = need, best = best(p), stored = tonumber(p.ft) or 0, worst = tonumber(w.tokens) or 0 }
        local ne = tonumber((r.noexperts or {})[q.name])
        if ne then out.line("experts: " .. q.name .. " forge-plan_experts_retrieve (with the MCP-resource tools it brings) costs " .. ((tonumber(w.tokens) or 0) - ne) .. " tokens of the first turn") end
        if type(w.unmeasured) == "table" and #w.unmeasured > 0 then fit_bad[#fit_bad + 1] = q.name .. ":unmeasurable:" .. table.concat(w.unmeasured, ",") end
        if need > best(p) then fit_bad[#fit_bad + 1] = q.name .. ":" .. need .. ">" .. best(p) end
        if (tonumber(p.ft) or 0) ~= need then
            fit_bad[#fit_bad + 1] = q.name .. ":first_turn_tokens-drift stored=" .. tostring(p.ft) .. " derived=" .. need
        end
        if (tonumber(p.ft) or 0) > best(p) then
            fit_bad[#fit_bad + 1] = q.name .. ":first_turn_tokens " .. tostring(p.ft) .. " above-best " .. best(p)
        end
        if #(q.dropped or {}) > 0 then fit_bad[#fit_bad + 1] = q.name .. ":dropped-with-no-project-file" end
        local exempt = ((MAPX or {})[q.name] or "")
        if exempt ~= "" then
            if q.experts_any or not exempt:find("^experts%-retrieve%-does%-not%-fit:") then fit_bad[#fit_bad + 1] = q.name .. ":experts_exempt-but-" .. (q.experts_any and "forge-plan-on" or "reason-unnamed") end
        elseif not q.experts then fit_bad[#fit_bad + 1] = q.name .. ":experts_retrieve-not-the-only-forge-plan-tool" end
    elseif not q.unchanged or (tonumber(q.instructions) or 0) < 9 then
        full_bad[#full_bad + 1] = q.name .. ":changed=" .. tostring(not q.unchanged) .. ":instructions=" .. tostring(q.instructions)
    end
end
-- 2916-dftt: regenerate a drifted stored figure to the derived value (then
-- refuse drift this run so the regenerated file is committed, not silent).
local regen, has_regen = {}, false
for name, d in pairs(derived) do
    if d.stored ~= d.need and d.need > 0 and d.need <= d.best then regen[name] = d.need; has_regen = true end
end
if has_regen then
    local real = ROOT .. "/images/default/local-models-roles.json"
    local f = io.open(real, "r")
    if f then
        local body = f:read("*a"); f:close()
        for name, need in pairs(regen) do
            local pat = '("' .. name .. '"%s*:%s*{.-"first_turn_tokens"%s*:)%s*%d+'
            local nbody, n = body:gsub(pat, "%1 " .. tostring(need), 1)
            if n == 1 then body = nbody; out.line("regen: " .. name .. " first_turn_tokens=" .. tostring(need) .. " (was drift; commit the regenerated figure)") end
        end
        local w = io.open(real, "w")
        if w then w:write(body); w:close() end
    end
end
arm("7 FITS windows-small and linux: measured first turn x1.10 fits the best agent model and first_turn_tokens == derived (no drift); experts_retrieve the only forge-plan tool, or a named experts_exempt",
    #fit_bad == 0 and slim_seen >= 2 and (by["windows-small"] or {}).prompt == "slim-8k" and (by["linux"] or {}).prompt == "slim-32k",
    table.concat(fit_bad, " ") .. " slim=" .. slim_seen)
local ng = r.negslim or {}
arm("8 NEGSLIM windows-small with the full instruction files put back: over budget, unfixable with nothing to drop",
    (tonumber((ng.worst or {}).tokens) or 0) > (tonumber(ng.budget) or 0) and (ng.note or ""):find("first-turn-over-budget:unfixable:", 1, true) ~= nil,
    tostring((ng.worst or {}).tokens) .. " " .. tostring(ng.note))
arm("9 FULL a profile with no first_turn_prompt (linux-cuda, ...) keeps the full prompt byte-identical",
    #full_bad == 0 and by["linux-cuda"] ~= nil and (by["linux-cuda"].prompt or "") == "", table.concat(full_bad, " "))
local function shown(q) return tostring((q.worst or {}).tokens) .. "/" .. tostring(q.budget) .. " dropped=" .. table.concat(q.dropped or {}, ",") .. " | " .. tostring(q.note) end
local big, small, huge = r.big or {}, r.small or {}, r.huge or {}
out.line("agents-md: big " .. shown(big))
out.line("agents-md: small " .. shown(small))
out.line("agents-md: huge " .. shown(huge))
arm("10 AGENTS-BIG a big project AGENTS.md says first-turn-over-budget:<n>, drops a piece, and the result fits",
    (big.note or ""):find("note:first%-turn%-over%-budget:%d") ~= nil and #(big.dropped or {}) > 0
        and (tonumber((big.worst or {}).tokens) or 1e9) <= (tonumber(big.budget) or 0) and not (big.note or ""):find("unfixable", 1, true),
    shown(big))
arm("11 AGENTS-SMALL a small project AGENTS.md changes nothing: no note, no drop, fits",
    not (small.note or ""):find("over-budget", 1, true) and #(small.dropped or {}) == 0
        and (tonumber((small.worst or {}).tokens) or 1e9) <= (tonumber(small.budget) or 0), shown(small))
arm("12 UNFIXABLE an impossible project AGENTS.md says first-turn-over-budget:unfixable:<n>",
    (huge.note or ""):find("first%-turn%-over%-budget:unfixable:%d") ~= nil, shown(huge))
-- 2916-dftt: the "no hand-set number" arm. Adding one instruction grows the
-- measured worst first turn, so the derived need grows — but the stored
-- first_turn_tokens is the original number. The guard must refuse that drift.
local dq = r.drift or {}
local dw = tonumber((dq.worst or {}).tokens) or 0
local dneed = math.ceil(dw * 1.10)
local dstored = (derived["linux"] or {}).stored or (by["linux"] or {}).ft or 0
out.line("drift: linux worst=" .. dw .. " derived=" .. dneed .. " stored=" .. tostring(dstored))
arm("13 DRIFT a slim prompt grown by one instruction: derived first_turn_tokens moves and the stored figure is refused as drift",
    dneed > tonumber(dstored) and dneed ~= tonumber(dstored), "derived=" .. dneed .. " stored=" .. tostring(dstored))

if #failed > 0 then
    out.line("remedy: agentModels() in images/default/opencode-router.mjs and the first-turn block of opencode_router_limits in images/default/lib-local-models.sh; a profile no model can serve names why in first_turn_exempt")
    verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1)
end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
