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
-- local-plan goes through opencode_first_turn_prompt for each profile and every
-- local agent's first turn is MEASURED (ceil(chars/3) + 2048): agent prompt,
-- instruction files, skills listing and each enabled MCP server's live
-- tools/list from the tree; OpenCode's own prompt and built-in tool schemas
-- from openspec/groundtruth/context/opencode-first-turn.json.
--   7 FITS      windows-small and linux name a slim prompt; for each slim
--               profile the worst local agent x1.10 <= its best agent model and
--               <= its first_turn_tokens (which must cover it); nothing unmeasured
--   8 NEGSLIM   windows-small's slim prompt with the full instruction files put
--               back no longer fits 8192: caught
--   9 FULL      every profile with no first_turn_prompt (linux-cuda, windows,
--               macos, macos-large) keeps the config byte-identical, 9 files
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
import { readFileSync, writeFileSync, readdirSync } from "node:fs";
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
// order 2882-23cm: MEASURE each profile's generated first-turn prompt. The config is
// the overlay plus the local-build/local-plan agents lua/local-models.lua adds,
// put through opencode_first_turn_prompt (the forge's own step) for the profile.
// Forge pieces are measured from the tree: agent prompts, instruction files,
// the skills listing (skills/, which the image copies to /opt/skills) and each enabled MCP server's live
// tools/list; OpenCode's own pieces come from the pinned capture.
const FX = JSON.parse(readFileSync(`${root}/openspec/groundtruth/context/opencode-first-turn.json`, "utf8"));
const esc = t => JSON.stringify(t).length - 2;
const overlay = p => p.replace("/home/forge/.config-overlay/", `${root}/images/default/config-overlay/`);
const mcpChars = {};
for (const server of ["forge-plan", "project-info", "git-tools", "host-browser"]) {
  const init = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"guard","version":"1"}}}\n{"jsonrpc":"2.0","method":"notifications/initialized"}\n{"jsonrpc":"2.0","id":2,"method":"tools/list"}\n';
  const env = { ...process.env, PROJECT_ROOT: root }; delete env.TILLANDSIAS_SCRIPT_RUNNER_BIN; delete env.TILLANDSIAS_CONTROL_SOCKET;
  let n = null;
  try {
    const r = await new Promise(res => { const c = execFile("bash", [`${root}/images/default/config-overlay/mcp/${server}.sh`], { env, timeout: 60000, maxBuffer: 1 << 24 }, (e, so) => res(so || "")); c.stdin.end(init); });
    const line = r.split("\n").find(l => l.includes('"tools":['));
    const tools = line ? JSON.parse(line).result.tools : null;
    if (tools?.length) n = JSON.stringify(tools.map(t => ({ type: "function", function: { name: `${server}_${t.name}`, description: t.description || "",
      parameters: { ...t.inputSchema, additionalProperties: t.inputSchema?.additionalProperties ?? false } } }))).length;
  } catch {}
  mcpChars[server] = n; // null: the server could not answer offline (host-browser is tray-served)
}
let skillChars = FX.skills_header_chars;
for (const d of readdirSync(`${root}/skills`, { withFileTypes: true })) {
  if (!d.isDirectory()) continue;
  let md = ""; try { md = readFileSync(`${root}/skills/${d.name}/SKILL.md`, "utf8"); } catch { continue; }
  const fm = (md.match(/^---\n([\s\S]*?)\n---/) || [])[1] || "";
  const desc = (fm.match(/^description:\s*(.*)$/m) || [])[1] || "";
  skillChars += esc(`  <skill>\n    <name>${d.name}</name>\n    <description>${desc.replace(/^["']|["']$/g, "")}</description>\n    <location>/home/forge/.config/opencode/skills/${d.name}/SKILL.md</location>\n  </skill>\n`);
}
function measureAgent(cfg, name) {
  const a = cfg.agent[name], perm = (a.permission && typeof a.permission === "object") ? a.permission : {};
  const off = t => perm[t] === "deny" || a.tools?.[t] === false;
  let sys = (typeof a.prompt === "string" ? esc(a.prompt) : FX.base_prompt_chars) + FX.envelope_chars;
  for (const f of cfg.instructions || []) sys += esc(`Instructions from: ${f}\n${readFileSync(overlay(f), "utf8")}\n`);
  let tools = 0, unmeasured = [];
  for (const [t, c] of Object.entries(FX.builtin_tool_chars)) if (!off(t)) tools += c;
  if (!off("skill")) sys += skillChars;
  const on = Object.entries(cfg.mcp || {}).filter(([, m]) => m.enabled !== false).map(([k]) => k);
  if (on.length) tools += FX.mcp_resource_tool_chars;
  for (const k of on) { if (mcpChars[k] == null) unmeasured.push(k); else tools += mcpChars[k]; }
  const chars = sys + FX.messages_overhead_chars + tools;
  return { agent: name, chars, tokens: Math.ceil(chars / 3) + 2048, unmeasured };
}
async function promptRun(name, mutate) {
  const cfg = JSON.parse(readFileSync(`${root}/images/default/config-overlay/opencode/config.json`, "utf8"));
  cfg.agent["local-build"] = { model: "lemonade/local-router", mode: "primary" };
  cfg.agent["local-plan"] = { model: "lemonade/local-router", mode: "primary", tools: { write: false, edit: false, bash: false } };
  const file = `${dir}/prompt-${name}-${port++}.json`;
  writeFileSync(file, JSON.stringify(cfg, null, 2) + "\n");
  const before = readFileSync(file, "utf8");
  const env = { ...process.env, OPENCODE_ROUTER_ROLES_FILE: rolesPath, OPENCODE_ROUTER_HOST_PROFILE: name }; delete env.TILLANDSIAS_SCRIPT_RUNNER_BIN;
  const note = (await promisify(execFile)("bash", ["-c", 'source "$1"; opencode_first_turn_prompt "$2"', "_", lib, file], { encoding: "utf8", env })).stdout.trim();
  const gen = JSON.parse(readFileSync(file, "utf8"));
  if (mutate) mutate(gen);
  const agents = Object.keys(gen.agent).filter(k => /^lemonade/.test(gen.agent[k]?.model || "")).map(k => measureAgent(gen, k));
  const worst = agents.reduce((m, x) => x.tokens > m.tokens ? x : m, { tokens: 0 });
  return { name, note, unchanged: readFileSync(file, "utf8") === before, instructions: (gen.instructions || []).length, worst, agents };
}
out.mcp = mcpChars; out.skills_chars = skillChars;
out.prompts = [];
for (const name of Object.keys(MAP.profiles)) out.prompts.push(await promptRun(name));
// Negative control: the slim windows-small prompt with the full instruction files put back.
const full = JSON.parse(readFileSync(`${root}/images/default/config-overlay/opencode/config.json`, "utf8")).instructions;
out.negslim = await promptRun("windows-small", g => { g.instructions = full.slice(); });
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

-- order 2882-23cm: each profile's MEASURED first turn fits its best agent model.
local function best(p)
    local b = 0
    for _, v in pairs(p.limits) do if (tonumber(v) or 0) > b then b = tonumber(v) end end
    return b
end
local by = {}
for _, p in ipairs(r.profiles) do by[p.name] = p end
local fit_bad, full_bad, slim_seen = {}, {}, 0
do
    local m = {}
    for _, k in ipairs({ "forge-plan", "project-info", "git-tools", "host-browser" }) do
        local v = (r.mcp or {})[k]
        m[#m + 1] = k .. "=" .. (type(v) == "number" and tostring(v) or "unmeasured")
    end
    out.line("measured: skills-listing=" .. tostring(r.skills_chars) .. " chars, mcp schema chars " .. table.concat(m, " "))
end
for _, q in ipairs(r.prompts or {}) do
    local p = by[q.name] or {}
    local w = q.worst or {}
    local need = math.ceil((tonumber(w.tokens) or 0) * 1.10)
    out.line("prompt: " .. q.name .. " " .. (p.prompt ~= "" and p.prompt or "full") .. " worst=" .. tostring(w.agent) .. " "
        .. tostring(w.tokens) .. " tokens (x1.10 = " .. need .. ") best-model=" .. best(p) .. " first_turn_tokens=" .. tostring(p.ft)
        .. " instructions=" .. tostring(q.instructions))
    if p.prompt ~= nil and p.prompt ~= "" then
        slim_seen = slim_seen + 1
        if #(w.unmeasured or {}) > 0 then fit_bad[#fit_bad + 1] = q.name .. ":unmeasurable:" .. table.concat(w.unmeasured, ",") end
        if need > best(p) then fit_bad[#fit_bad + 1] = q.name .. ":" .. need .. ">" .. best(p) end
        if (tonumber(p.ft) or 0) < need or (tonumber(p.ft) or 0) > best(p) then
            fit_bad[#fit_bad + 1] = q.name .. ":first_turn_tokens " .. tostring(p.ft) .. " not in [" .. need .. "," .. best(p) .. "]"
        end
    elseif not q.unchanged or (tonumber(q.instructions) or 0) < 9 then
        full_bad[#full_bad + 1] = q.name .. ":changed=" .. tostring(not q.unchanged) .. ":instructions=" .. tostring(q.instructions)
    end
end
arm("7 FITS every slim profile's measured first turn x1.10 fits its best agent model and its own first_turn_tokens",
    #fit_bad == 0 and slim_seen >= 2 and by["windows-small"] and by["windows-small"].prompt ~= "" and by["linux"] and by["linux"].prompt ~= "",
    table.concat(fit_bad, " ") .. " slim=" .. slim_seen)
local ng = (r.negslim or {}).worst or {}
local ngneed = math.ceil((tonumber(ng.tokens) or 0) * 1.10)
arm("8 NEGSLIM windows-small with the full instruction files put back no longer fits: caught",
    ngneed > best(by["windows-small"] or { limits = {} }), tostring(ng.tokens) .. " tokens")
arm("9 FULL a profile with no first_turn_prompt (linux-cuda, ...) keeps the full prompt byte-identical",
    #full_bad == 0 and by["linux-cuda"] ~= nil and (by["linux-cuda"].prompt or "") == "", table.concat(full_bad, " "))

if #failed > 0 then
    out.line("remedy: agentModels() in images/default/opencode-router.mjs and the first-turn block of opencode_router_limits in images/default/lib-local-models.sh; a profile no model can serve names why in first_turn_exempt")
    verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1)
end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
