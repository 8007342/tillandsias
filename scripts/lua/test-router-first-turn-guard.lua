#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2875-3w9v, order:2882-23cm, order:2916-irmp, spec:inference-policy-router
--
-- test-router-first-turn-guard.lua — no OpenCode agent's resolved local model
-- has a per-sequence limit below OpenCode's first turn. Coordinator review of
-- #2450 (2026-12-15): linux-cuda's Qwen3-4B advertises 14745, but OpenCode's
-- first turn (system prompt, instructions, tools) is ~42.3k, so every agent
-- routed to the 4B (local-build/local-plan via local-router, lemon-delegate,
-- the router's fast/delegate picks) would overflow on turn one. Ruling (c)+(a):
-- the 4B serves only the router's own short classification call; an agent
-- whose model is below first_turn_tokens (images/default/local-models-roles.json,
-- the ONE place: ~42.3k coordinator-measured 2026-12-15, plus 10% = 46530; 2917-tgbj: re-measured with the nine instruction files present, 42519 x 1.10 = 46771) is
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
--  10 AGENTS-BIG    a planted project AGENTS.md over the slack (windows-small):
--               first-turn-over-budget:<n>, then agents-md-deferred:<n>; ONLY
--               project:agents-md dropped, forge-slim-facts.md kept, fits
--  11 AGENTS-SMALL  a small one: no note, no drop, preloaded whole (no defer file)
--  12 UNFIXABLE     a huge one with project:agents-md taken out of drop_order:
--               first-turn-over-budget:unfixable:<n> (negative control)
-- Order 2916-irmp (coordinator + operator 2026-12-16: the forge facts outrank
-- the project file; never truncate it; offer the Local Experts first):
--  13 POINTER-EXPERTS  linux (slim-32k keeps experts_retrieve) with a big
--               AGENTS.md: deferred, the pointer names experts_retrieve, the
--               local agents still have it, forge-quick-intro.md kept, fits
--  14 POINTER-CONTROL  windows-small now keeps experts_retrieve (below), so its
--               pointer names it too; control: windows-small with forge-plan
--               switched off again never names experts_retrieve or the Local
--               Experts and says read AGENTS.md; the huge AGENTS.md fits
--  15 NO-TRUNCATION    the router, given the launch's first-turn-defer.json, sends
--               upstream the pointer in place of the WHOLE block: no line of
--               the file, the other instruction intact; same when the file
--               changed on disk since launch; the pointer holds no file text
-- Operator 2026-12-17 via coordinator (agents chatty with the Local Experts,
-- targeted sub-agents; context never cut):
--  16 SLIM-TOOLS   windows-small (slim-8k, real overlay files): every local agent
--               keeps experts_retrieve, Router LemonadeLocal keeps task, and the
--               worst first turn fits 8192 / 1.10 with nothing dropped
--  17 MISSING-FILE an overlay without forge-slim-facts.md (v56.12.17.1 had no
--               instruction files at all): the step names the file
--               (instruction-missing) and still applies the slim prompt, never
--               "config unreadable"
-- Order 2994-9374 (a server whose tools the host provides is measured from a
-- record, never started):
--  26 LEAN         linux, a project with a lean-toolchain file (at its root, or two
--               folders down): the Lean server stays on, its recorded tools are
--               counted, nothing is unmeasured or dropped, and the worst first
--               turn x1.10 fits 32768; one inside .lake/ is not a Lean project
--  27 LEAN-UNKNOWN the same project with the record missing: lean is reported
--               unmeasured, not counted as free
--  28 LEAN-NOT-STARTED neither run starts lean-mcp (a planted one leaves a mark)
--  29 LEAN-DROPS   a Lean project whose AGENTS.md leaves no room gives up the
--               servers in drop_order; windows-small keeps lean off
-- Order 3001-5ccz (a project's roles, as `roles render` writes them):
--  30 ROLES-COUNTED linux: a role's name and purpose are in the first turn of
--               every agent that may call it, and of no other
--  31 ROLES-FIRST over budget on either slim tier the local roles go before any
--               other piece, and the config is then the one without roles
--  32 ROLES-AS-DECLARED a role keeps its own prompt and tool list on a slim
--               tier; one whose MCP server the tier switches off is left out
--  33 ROLES-OWN-TURN a role is measured by the tools it declares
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
import { readFileSync, writeFileSync, mkdirSync, cpSync, rmSync, existsSync } from "node:fs"; import { createHash } from "node:crypto";
const [router, lib, rolesPath, dir, basePort, root] = process.argv.slice(2);
const MAP = JSON.parse(readFileSync(rolesPath, "utf8"));
const FT = Number(MAP.first_turn_tokens) || 0;
const CHAT_ROLES = ["ROUTER", "DELEGATE", "FAST", "CODE", "THINK", "VISION"];
let MODELS = [], LOADED = [], classifyModels = [], LAST = null;
let COUNT = false; // true: the stub counts tokens (chars/4) instead of answering a fixed 3 and 10
const hosts = [...new Set((await lookup("localhost", { all: true })).map(a => a.address))];
const handler = (req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
  const send = v => { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
  if (req.url.endsWith("/models")) return send({ data: MODELS });
  if (req.url.endsWith("/health")) return send({ status: "ok", max_models: { llm: -1 },
    all_models_loaded: LOADED.map(([model_name, ctx_size]) => ({ model_name, type: "llm", status: "ready", recipe_options: { ctx_size } })) });
  let b = {}; try { b = JSON.parse(raw); } catch {}
  if (req.url.endsWith("/tokenize")) return send(COUNT ? { count: Math.ceil(String(b.content ?? "").length / 4) } : { tokens: [1, 2, 3] });
  if (b.max_tokens === 8) { classifyModels.push(b.model); return send({ choices: [{ message: { role: "assistant", content: "CODE" } }] }); }
  LAST = b;
  send({ model: b.model, choices: [{ message: { role: "assistant", content: "SERVED:" + b.model } }], usage: { prompt_tokens: COUNT ? Math.ceil(raw.length / 4) : 10, completion_tokens: 2 } });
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
async function startRouter(file, profile, extra = {}) {
  const rp = port++;
  const env = { ...process.env, OPENCODE_ROUTER_SUBAGENT_FILE: file + ".none", ...extra, OPENCODE_ROUTER_PORT: String(rp), TILLANDSIAS_LEMONADE_URL: `http://localhost:${base}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: profile,
    OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_ROLES_FILE: file, OPENCODE_ROUTER_CLOUD_FILE: file + ".none", NO_PROXY: "localhost", no_proxy: "localhost" };
  for (const k of Object.keys(env)) if (/^https?_proxy$/i.test(k) || k === "TILLANDSIAS_SCRIPT_RUNNER_BIN" || /^OPENCODE_ROUTER_MODEL_/.test(k)) delete env[k];
  const p = spawn(process.execPath, [router], { env, stdio: ["ignore", "ignore", "pipe"] });
  p.log = ""; p.stderr.on("data", d => p.log += d);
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
  mkdirSync(`${dir}/${tag}`, { recursive: true });
  const file = `${dir}/${tag}/config.json`, proj = `${dir}/proj-${tag}`, meas = `${dir}/measure-${tag}.json`;
  mkdirSync(proj, { recursive: true });
  if (opts.agentsMd) writeFileSync(`${proj}/AGENTS.md`, opts.agentsMd);
  if (opts.lean != null) { mkdirSync(`${proj}/${opts.lean}`, { recursive: true }); writeFileSync(`${proj}/${opts.lean}/lean-toolchain`, "leanprover/lean4:v4.37.1\n"); }
  // The lean server ships off; these arms are about a project that turns it on.
  if (opts.leanCmd) { cfg.mcp.lean.command = [opts.leanCmd]; cfg.mcp.lean.enabled = true; }
  if (opts.agentRoles) { Object.assign(cfg.agent, opts.agentRoles); writeFileSync(`${dir}/${tag}/agent-roles.json`, JSON.stringify({ agent: opts.agentRoles })); }
  writeFileSync(file, JSON.stringify(cfg, null, 2) + "\n");
  const before = readFileSync(file, "utf8");
  const env = { ...process.env, OPENCODE_ROUTER_ROLES_FILE: opts.roles || rolesPath, OPENCODE_ROUTER_HOST_PROFILE: name,
    OC_OVERLAY: opts.overlay || `${root}/images/default/config-overlay`, OC_SKILLS: `${root}/skills`, OC_PROJECT: proj, OC_MEASURE_OUT: meas,
    TILLANDSIAS_LIFECYCLE_LOG: `${dir}/lifecycle.log` };
  delete env.TILLANDSIAS_SCRIPT_RUNNER_BIN;
  const note = (await promisify(execFile)("bash", ["-c", 'source "$1"; opencode_first_turn_prompt "$2"', "_", opts.lib || lib, file], { encoding: "utf8", env })).stdout.trim();
  let m = {}; try { m = JSON.parse(readFileSync(meas, "utf8")); } catch {}
  const gen = JSON.parse(readFileSync(file, "utf8"));
  const local = Object.values(gen.agent).filter(a => /^lemonade/.test(a?.model || ""));
  const experts = gen.mcp?.["forge-plan"]?.enabled !== false && local.length > 0
    && local.every(a => a.permission?.["forge-plan_experts_retrieve"] !== "deny")
    && local.every(a => a.permission?.["forge-plan_plan_next"] === "deny");
  let defer = null; try { defer = JSON.parse(readFileSync(`${dir}/${tag}/first-turn-defer.json`, "utf8")); } catch {}
  let sub = null; try { sub = JSON.parse(readFileSync(`${dir}/${tag}/first-turn-subagent.json`, "utf8")); } catch {}
  // 2918-hy7e: what the step changed, apart from the delegate sub-agents.
  const rest = c => JSON.stringify({ ...c, agent: Object.fromEntries(Object.entries(c.agent).filter(([, a]) => !/\/delegate$/.test(a?.model || ""))) });
  return { name, note, gen: opts.keep ? gen : undefined, by_agent: Object.fromEntries((m.agents || []).map(a => [a.agent, a.tokens])), sub, subPath: `${dir}/${tag}/first-turn-subagent.json`, rest_unchanged: rest(gen) === rest(JSON.parse(before)),
    delegate_permission: gen.agent["lemon-delegate"]?.permission || {}, measure: m, unchanged: readFileSync(file, "utf8") === before, instructions: (gen.instructions || []).length,
    deferPath: `${dir}/${tag}/first-turn-defer.json`, task: local.filter(a => a.permission?.task !== "deny").length, tools_by: Object.fromEntries(Object.entries(gen.agent).filter(([, a]) => /^lemonade/.test(a?.model || ""))
      .map(([k, a]) => [k, { experts: a.permission?.["forge-plan_experts_retrieve"] !== "deny", task: a.permission?.task !== "deny" }])),
files: (gen.instructions || []).map(f => f.replace(/^.*\//, "")), project: m.project || {}, defer, proj,
    worst: m.worst || {}, budget: m.budget || 0, dropped: m.dropped || [], experts, lean_on: gen.mcp?.lean?.enabled !== false, experts_any: gen.mcp?.["forge-plan"]?.enabled !== false };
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
// The project's AGENTS.md at launch: big (over the slack), small, impossible.
out.big = await promptRun("windows-small", { agentsMd: "# Project rules\n" + "Keep every change small and tested before it is pushed.\n".repeat(40) });
out.small = await promptRun("windows-small", { agentsMd: "# Project\nUse cargo.\n" });
out.huge = await promptRun("windows-small", { agentsMd: "# Huge rules\n" + "Rule HUGE-LINE: every module documents its public surface in full.\n".repeat(900) });
const nodefer = JSON.parse(readFileSync(rolesPath, "utf8"));
for (const fp of Object.values(nodefer.first_turn_prompts)) if (fp?.drop_order) fp.drop_order = fp.drop_order.filter(x => !x.startsWith("project:"));
writeFileSync(`${dir}/roles-nodefer.json`, JSON.stringify(nodefer));
out.unfix = await promptRun("windows-small", { roles: `${dir}/roles-nodefer.json`, agentsMd: "x".repeat(60000) });
out.linuxBig = await promptRun("linux", { agentsMd: "# Linux rules\n" + "Rule LINUX-LINE: run the full test suite before every push.\n".repeat(1200) });
// 2994-9374: Lean projects on slim-32k. The planted lean-mcp leaves a mark if
// the launch step ever starts it; the bare folder has no recorded tool list.
const leanCmd = `${dir}/lean-mcp`, bareLib = `${dir}/bare`;
writeFileSync(leanCmd, `touch "${dir}/lean-started"\n`);
mkdirSync(bareLib, { recursive: true });
for (const f of ["lib-local-models.sh", "opencode-first-turn.mjs", "opencode-first-turn.json"]) cpSync(`${root}/images/default/${f}`, `${bareLib}/${f}`);
out.lean = {
  none: await promptRun("linux", { leanCmd }),
  root: await promptRun("linux", { leanCmd, lean: "." }),
  deep: await promptRun("linux", { leanCmd, lean: "proofs/core" }),
  lake: await promptRun("linux", { leanCmd, lean: ".lake/packages" }),
  unknown: await promptRun("linux", { leanCmd, lean: ".", lib: `${bareLib}/lib-local-models.sh` }),
  full: await promptRun("linux", { leanCmd, lean: ".", agentsMd: "# Rules\n" + "Rule LEAN-LINE: prove one lemma at a time and check it.\n".repeat(1200) }),
  small: await promptRun("windows-small", { leanCmd, lean: "." }),
  started: existsSync(`${dir}/lean-started`),
};
// 3001-5ccz: the roles of a project, in the form `roles render` gives them.
const role = (purpose, allow) => ({ description: purpose, mode: "subagent", model: "lemonade-router/delegate",
  permission: { "*": "deny", ...Object.fromEntries(allow.map(t => [t, "allow"])), task: { "*": "deny" } }, prompt: "ROLE-PROMPT find it.\n", steps: 4 });
{
  const purpose = "Finds lemmas. ".repeat(60), finder = { "lemon-finder": role(purpose, ["read", "grep", "glob"]) };
  const same = (a, b) => JSON.stringify(a.gen) === JSON.stringify(b.gen);
  const R = out.roles = { cost: Math.floor(purpose.length / 3) };
  const plain = await promptRun("linux", { keep: true }), with1 = await promptRun("linux", { keep: true, agentRoles: finder });
  R.plain = plain.by_agent; R.with1 = with1.by_agent; R.with1_dropped = with1.dropped;
  const cloud = await promptRun("linux", { agentRoles: { "cloud-finder": { ...finder["lemon-finder"], model: "opencode/big-pickle" } } });
  R.cloud = cloud.by_agent;
  // Enough purposes to go over the budget; without them it fits.
  const many = Object.fromEntries(Array.from({ length: 12 }, (_, i) => [`lemon-r${i}`, role("Proves one lemma. ".repeat(600), ["read"])]));
  R.first = [];
  for (const name of ["linux", "windows-small"]) {
    const q = await promptRun(name, { keep: true, agentRoles: many }), none = await promptRun(name, { keep: true });
    R.first.push({ name, dropped: q.dropped, same: same(q, none), tokens: q.worst.tokens, budget: q.budget, note: q.note });
  }
  const prover = { "lemon-prover": role("Proves.", ["read", "lean_*"]) };
  const small = await promptRun("windows-small", { keep: true, agentRoles: { ...finder, ...prover } });
  R.kept = JSON.stringify(small.gen.agent["lemon-finder"]) === JSON.stringify(finder["lemon-finder"]);
  R.small = { agents: Object.keys(small.gen.agent), note: small.note, dropped: small.dropped };
}
// 15: the router applies the launch's deferral to a local turn (stale file too).
async function deferTurn(q) {
  const agents = readFileSync(`${q.proj}/AGENTS.md`, "utf8");
  const sys = `You are an agent.\nInstructions from: ${q.proj}/AGENTS.md\n${agents}\nInstructions from: /home/forge/.config-overlay/opencode/instructions/forge-slim-facts.md\nFACTS-INTACT no gh\n`;
  shape(JSON.parse(readFileSync(rolesPath, "utf8")).profiles["windows-small"], "windows-small");
  const r = await startRouter(rolesPath, "windows-small", { OPENCODE_ROUTER_FIRST_TURN_FILE: q.deferPath });
  LAST = null;
  await fetch(`http://localhost:${r.rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(30000), headers: { "content-type": "application/json" },
    body: JSON.stringify({ model: "fast", messages: [{ role: "system", content: sys }, { role: "user", content: "hi" }] }) }).then(x => x.text()).catch(() => "");
  r.p.kill();
  return (LAST?.messages || []).filter(m => m.role === "system").map(m => typeof m.content === "string" ? m.content : JSON.stringify(m.content)).join("\n");
}
const offx = JSON.parse(readFileSync(rolesPath, "utf8"));
offx.first_turn_prompts["slim-8k"].mcp_off.push("forge-plan");
writeFileSync(`${dir}/roles-noexp8k.json`, JSON.stringify(offx));
out.bigNoExp = await promptRun("windows-small", { roles: `${dir}/roles-noexp8k.json`, agentsMd: "# Project rules\n" + "Keep every change small and tested before it is pushed.\n".repeat(120) });
// 17: an overlay with forge-slim-facts.md missing.
cpSync(`${root}/images/default/config-overlay`, `${dir}/overlay-missing`, { recursive: true });
rmSync(`${dir}/overlay-missing/opencode/instructions/forge-slim-facts.md`);
out.missing = await promptRun("windows-small", { overlay: `${dir}/overlay-missing` });
out.routed = await deferTurn(out.big);
writeFileSync(`${out.big.proj}/AGENTS.md`, readFileSync(`${out.big.proj}/AGENTS.md`, "utf8") + "Edited after launch.\n");
out.routedStale = await deferTurn(out.big);
// 2918-hy7e: the windows profile's delegate sub-agents on a slim prompt.
const INSTR = JSON.parse(readFileSync(`${root}/images/default/config-overlay/opencode/config.json`, "utf8")).instructions;
const block = f => `Instructions from: ${f}\n${readFileSync(f.replace("/home/forge/.config-overlay/", `${root}/images/default/config-overlay/`), "utf8")}`;
const fullSys = "You are an agent.\n" + INSTR.map(block).join("\n") + "\nEND-OF-SYSTEM";
async function subTurn(r, model, user, history = []) {
  LAST = null;
  const x = await fetch(`http://localhost:${r.rp}/v1/chat/completions`, { method: "POST", signal: AbortSignal.timeout(30000), headers: { "content-type": "application/json" },
    body: JSON.stringify({ model, tools: TOOLS, messages: [{ role: "system", content: fullSys }, ...history, { role: "user", content: user }] }) });
  const reply = await x.text();
  const id = (reply.match(/SERVED:([\w.\-]+)/) || [])[1] || "none";
  return { id, status: x.status, final: reply.includes("router_refused_final"), sys: model === "delegate" && r.sub ? LAST?.messages?.[0]?.content ?? "" : "",
    body: LAST ? createHash("sha256").update(JSON.stringify(LAST)).digest("hex") : "" };
}
const winRun = out.prompts.find(q => q.name === "windows");
const winMap = JSON.parse(readFileSync(rolesPath, "utf8")).profiles.windows;
const S = out.subagent = { fullChars: fullSys.length };
async function withRouter(roles, subFile, fn) {
  COUNT = true;
  shape(winMap, "windows");
  const r = await startRouter(roles, "windows", subFile ? { OPENCODE_ROUTER_SUBAGENT_FILE: subFile } : {});
  r.sub = Boolean(subFile);
  try { return await fn(r); } finally { r.p.kill(); COUNT = false; }
}
const LONG = "Line of earlier work.\n".repeat(3000); // ~16k tokens: past the NPU model, inside 65536
await withRouter(rolesPath, winRun.subPath, async r => {
  S.one = await subTurn(r, "delegate", "List the files.");
  S.two = await subTurn(r, "delegate", "Now count them.", [{ role: "user", content: "List the files." }, { role: "assistant", content: "a b" }]);
  S.long = await subTurn(r, "delegate", LONG);
  // One conversation, turn by turn, until it has outgrown the NPU model.
  const hist = []; S.grown = [];
  for (let i = 0; i < 6; i++) {
    const g = await subTurn(r, "delegate", `Step ${i}. ` + "Read the next part of the file. ".repeat(200), hist);
    S.grown.push({ id: g.id, status: g.status, final: g.final });
    hist.push({ role: "user", content: `Step ${i}. ` + "Read the next part of the file. ".repeat(200) }, { role: "assistant", content: "Done. ".repeat(50) });
  }
  const all = LOADED; LOADED = all.filter(([id]) => ["qwen3-it-4b-FLM", "Qwen4-35B-A3B-GGUF"].includes(id));
  MODELS = MODELS.filter(m => LOADED.some(([id]) => id === m.id));
  S.longBig = await subTurn(r, "delegate", LONG);
  shape(winMap, "windows");
  S.auto = await subTurn(r, "auto", "Write a function.");
  S.code = await subTurn(r, "code", "Write a function.");
  S.log = r.p.log;
});
await withRouter(rolesPath, null, async r => {
  S.offDelegate = await subTurn(r, "delegate", "List the files.");
  S.offAuto = await subTurn(r, "auto", "Write a function.");
  S.offCode = await subTurn(r, "code", "Write a function.");
});
const noSub = JSON.parse(readFileSync(rolesPath, "utf8"));
for (const p of Object.values(noSub.profiles)) { delete p.subagent_prompt; delete p.subagent_first_turn_tokens; }
writeFileSync(`${dir}/roles-nosub.json`, JSON.stringify(noSub));
await withRouter(`${dir}/roles-nosub.json`, winRun.subPath, async r => { S.nosubDelegate = await subTurn(r, "delegate", "List the files."); });
out.winNoSub = await promptRun("windows", { roles: `${dir}/roles-nosub.json` });
out.winHuge = await promptRun("windows", { agentsMd: "# Huge rules\n" + "Rule HUGE-LINE: every module documents its public surface in full.\n".repeat(900) });
const tight = JSON.parse(readFileSync(rolesPath, "utf8"));
for (const f of Object.values(tight.profiles.windows.param_sets)) if (f.model === "qwen3-it-4b-FLM") f.ctx_size = 4096;
writeFileSync(`${dir}/roles-tight.json`, JSON.stringify(tight));
out.winTight = await promptRun("windows", { roles: `${dir}/roles-tight.json` });
// Negative control: the same role map without first_turn_tokens (no reroute).
const bare = JSON.parse(readFileSync(rolesPath, "utf8")); delete bare.first_turn_tokens;
writeFileSync(`${dir}/roles-noreroute.json`, JSON.stringify(bare));
out.negative = await profileRun(`${dir}/roles-noreroute.json`, "linux-cuda", ["delegate"]);
// Exit only after the pipe took it all: on Linux an exit right after a write
// past the 64 KiB pipe buffer cuts the answer short.
process.stdout.write(JSON.stringify(out) + "\n", () => process.exit(0));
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
    for _, v in pairs(p.limits or {}) do if (tonumber(v) or 0) > b then b = tonumber(v) end end
    return b
end
local by = {}
for _, p in ipairs(r.profiles) do by[p.name] = p end
local fit_bad, full_bad, slim_seen = {}, {}, 0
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
        local ne = tonumber((r.noexperts or {})[q.name])
        if ne then out.line("experts: " .. q.name .. " forge-plan_experts_retrieve (with the MCP-resource tools it brings) costs " .. ((tonumber(w.tokens) or 0) - ne) .. " tokens of the first turn") end
        if type(w.unmeasured) == "table" and #w.unmeasured > 0 then fit_bad[#fit_bad + 1] = q.name .. ":unmeasurable:" .. table.concat(w.unmeasured, ",") end
        if need > best(p) then fit_bad[#fit_bad + 1] = q.name .. ":" .. need .. ">" .. best(p) end
        if (tonumber(p.ft) or 0) < need or (tonumber(p.ft) or 0) > best(p) then
            fit_bad[#fit_bad + 1] = q.name .. ":first_turn_tokens " .. tostring(p.ft) .. " not in [" .. need .. "," .. best(p) .. "]"
        end
        if #(q.dropped or {}) > 0 then fit_bad[#fit_bad + 1] = q.name .. ":dropped-with-no-project-file" end
        local exempt = ((MAPX or {})[q.name] or "")
        if exempt ~= "" then
            if q.experts_any or not exempt:find("^experts%-retrieve%-does%-not%-fit:") then fit_bad[#fit_bad + 1] = q.name .. ":experts_exempt-but-" .. (q.experts_any and "forge-plan-on" or "reason-unnamed") end
        elseif not q.experts then fit_bad[#fit_bad + 1] = q.name .. ":experts_retrieve-not-the-only-forge-plan-tool" end
    elseif (not q.unchanged and not (type(q.sub) == "table" and q.rest_unchanged)) or (tonumber(q.instructions) or 0) < 9 then
        full_bad[#full_bad + 1] = q.name .. ":changed=" .. tostring(not q.unchanged) .. ":instructions=" .. tostring(q.instructions)
    end
end
arm("7 FITS windows-small and linux: measured first turn x1.10 fits the best agent model and first_turn_tokens; experts_retrieve the only forge-plan tool, or a named experts_exempt",
    #fit_bad == 0 and slim_seen >= 2 and (by["windows-small"] or {}).prompt == "slim-8k" and (by["linux"] or {}).prompt == "slim-32k",
    table.concat(fit_bad, " ") .. " slim=" .. slim_seen)
local ng = r.negslim or {}
arm("8 NEGSLIM windows-small with the full instruction files put back: over budget, unfixable with nothing to drop",
    (tonumber((ng.worst or {}).tokens) or 0) > (tonumber(ng.budget) or 0) and (ng.note or ""):find("first-turn-over-budget:unfixable:", 1, true) ~= nil,
    tostring((ng.worst or {}).tokens) .. " " .. tostring(ng.note))
arm("9 FULL a profile with no first_turn_prompt (linux-cuda, ...) keeps the full prompt byte-identical",
    #full_bad == 0 and by["linux-cuda"] ~= nil and (by["linux-cuda"].prompt or "") == "", table.concat(full_bad, " "))
local function shown(q) return tostring((q.worst or {}).tokens) .. "/" .. tostring(q.budget) .. " dropped=" .. table.concat(q.dropped or {}, ",") .. " | " .. tostring(q.note) end
local big, small, huge, unfix, lbig = r.big or {}, r.small or {}, r.huge or {}, r.unfix or {}, r.linuxBig or {}
local function dfr(q) return type(q.defer) == "table" and q.defer or nil end
for _, x in ipairs({ { "big", big }, { "small", small }, { "huge", huge }, { "unfix", unfix }, { "linux-big", lbig } }) do
    out.line("agents-md: " .. x[1] .. " " .. shown(x[2]))
    if dfr(x[2]) then out.line("pointer: " .. x[1] .. " " .. tostring(dfr(x[2]).pointer)) end
end
local function has(list, v) for _, x in ipairs(list or {}) do if x == v then return true end end return false end
local function fits(q) return (tonumber((q.worst or {}).tokens) or 1e9) <= (tonumber(q.budget) or 0) end
local function ptr(q) return tostring((dfr(q) or {}).pointer or "") end
arm("10 AGENTS-BIG a big project AGENTS.md is deferred to the pointer (agents-md-deferred:<n>), the forge facts are kept, and the turn fits",
    (big.note or ""):find("note:first%-turn%-over%-budget:agents%-md%-deferred:%d") ~= nil and #(big.dropped or {}) == 1 and big.dropped[1] == "project:agents-md"
        and has(big.files, "forge-slim-facts.md") and fits(big) and ptr(big) ~= "" and not (big.note or ""):find("unfixable", 1, true),
    shown(big))
arm("11 AGENTS-SMALL a small project AGENTS.md is preloaded whole: no note, no drop, no pointer, fits",
    not (small.note or ""):find("over-budget", 1, true) and #(small.dropped or {}) == 0 and dfr(small) == nil
        and not (type(small.project) == "table" and small.project.deferred == true) and fits(small), shown(small))
arm("12 UNFIXABLE without the project:agents-md step a huge AGENTS.md says first-turn-over-budget:unfixable:<n>",
    (unfix.note or ""):find("first%-turn%-over%-budget:unfixable:%d") ~= nil and dfr(unfix) == nil, shown(unfix))
arm("13 POINTER-EXPERTS linux: a big AGENTS.md is deferred, the pointer offers the Local Experts (experts_retrieve) the local agents keep; facts kept; fits",
    ptr(lbig):find("Local Experts (experts_retrieve)", 1, true) ~= nil and lbig.experts == true and has(lbig.files, "forge-quick-intro.md")
        and has(lbig.dropped, "project:agents-md") and fits(lbig), shown(lbig) .. " | " .. ptr(lbig))
local nox = r.bigNoExp or {}
arm("14 POINTER-CONTROL windows-small names experts_retrieve now; with forge-plan off the pointer never names it or the Local Experts and says read AGENTS.md; huge fits",
    ptr(big):find("Local Experts (experts_retrieve)", 1, true) ~= nil and ptr(nox) ~= "" and not ptr(nox):find("xperts", 1, true)
        and ptr(nox):find("read AGENTS.md", 1, true) ~= nil and not nox.experts_any and fits(huge) and has(huge.files, "forge-slim-facts.md"),
    ptr(big) .. " | " .. ptr(nox) .. " | " .. ptr(huge))
local routed, stale = tostring(r.routed or ""), tostring(r.routedStale or "")
local function clean(t) return t:find(ptr(big), 1, true) ~= nil and t:find("FACTS-INTACT no gh", 1, true) ~= nil
    and not t:find("Keep every change small", 1, true) and not t:find("# Project rules", 1, true) and not t:find("Edited after launch", 1, true) end
arm("15 NO-TRUNCATION the router sends the pointer in place of the WHOLE AGENTS.md block (also when the file changed since launch); the pointer holds no file text",
    ptr(big) ~= "" and clean(routed) and clean(stale) and not ptr(big):find("Keep every change", 1, true) and not ptr(huge):find("HUGE-LINE", 1, true)
        and not ptr(lbig):find("LINUX-LINE", 1, true), routed:sub(1, 300) .. " || " .. stale:sub(1, 300))

local ws
for _, q in ipairs(r.prompts or {}) do if q.name == "windows-small" then ws = q end end
ws = ws or {}
local tb, allx = ws.tools_by or {}, true
for _, t in pairs(tb) do if not t.experts then allx = false end end
arm("16 SLIM-TOOLS windows-small: every local agent keeps experts_retrieve, Router LemonadeLocal keeps task, fits 8192 / 1.10 with nothing dropped",
    ws.experts == true and allx and (tb["Router LemonadeLocal"] or {}).task == true and fits(ws) and #(ws.dropped or {}) == 0,
    json.encode(tb) .. " " .. shown(ws))
local ms = r.missing or {}
arm("17 MISSING-FILE a missing forge-slim-facts.md is named (instruction-missing) and the slim prompt still applies, never config unreadable",
    (ms.note or ""):find("instruction%-missing:[^ ]*forge%-slim%-facts%.md") ~= nil and not (ms.note or ""):find("unreadable", 1, true)
        and (ms.note or ""):find("note:first-turn-prompt:slim-8k", 1, true) ~= nil, tostring(ms.note))

-- Order 2918-hy7e: on windows the delegate sub-agents run slim on the NPU 4B.
local sb, win = r.subagent or {}, {}
for _, q in ipairs(r.prompts or {}) do if q.name == "windows" then win = q end end
local function tbl(x) return type(x) == "table" and x or {} end
local function id(k) return tostring(tbl(sb[k]).id) end
local one, two = tostring(tbl(sb.one).sys or ""), tostring(tbl(sb.two).sys or "")
local wsub = tbl(win.sub)
out.line("subagent: windows first turn " .. tostring(wsub.tokens) .. " of " .. tostring(wsub.budget) .. "; system " .. tostring(sb.fullChars) .. " -> " .. #one .. " chars; pointer: " .. tostring(wsub.pointer))
arm("18 SUB-NPU windows: a delegate turn with the full instruction files is stripped and served by the NPU 4B; without the launch file it goes where it went before",
    id("one") == "qwen3-it-4b-FLM" and #one > 0 and #one < (tonumber(sb.fullChars) or 0) / 4 and id("offDelegate") == "Qwen3-4B-Instruct-2507-GGUF"
        and (tonumber(wsub.tokens) or 1e9) <= (tonumber(wsub.budget) or 0), id("one") .. " off=" .. id("offDelegate") .. " sys=" .. #one)
arm("19 SUB-POINTER the stripped prompt names every file left out and where to read it, keeps the slim facts and the text around the blocks",
    one:find("methodology.md", 1, true) ~= nil and one:find("web-services.md", 1, true) ~= nil and one:find("/home/forge/.config-overlay/opencode/instructions/", 1, true) ~= nil
        and one:find("forge-slim-facts.md\n", 1, true) ~= nil and one:find("END-OF-SYSTEM", 1, true) ~= nil and one:sub(1, 17) == "You are an agent.", one:sub(1, 400))
arm("20 SUB-PREFIX two delegate turns send the same system prompt, byte for byte", one ~= "" and one == two, #one .. " vs " .. #two)
arm("21 SUB-LONG a delegate turn past the NPU 4B after stripping goes to a wider model (the next delegate model; Qwen4 when only that is there), never a refusal",
    id("long") == "Qwen3-4B-Instruct-2507-GGUF" and id("longBig") == "Qwen4-35B-A3B-GGUF" and tbl(sb.long).status == 200, id("long") .. " " .. id("longBig"))
arm("22 SUB-OTHERS orchestrator and code turns are byte-identical with and without it, and so is a delegate turn of a profile without subagent_prompt",
    #tostring(tbl(sb.auto).body) == 64 and #tostring(tbl(sb.code).body) == 64 and #tostring(tbl(sb.offDelegate).body) == 64 and tbl(sb.auto).body == tbl(sb.offAuto).body and tbl(sb.code).body == tbl(sb.offCode).body
        and tbl(sb.nosubDelegate).body == tbl(sb.offDelegate).body, id("auto") .. " " .. id("offAuto") .. " nosub=" .. id("nosubDelegate"))
local path, grown_ok, moved = {}, true, false
for i, g in ipairs(tbl(sb.grown)) do
    path[i] = tostring(g.id)
    if g.status ~= 200 or g.final then grown_ok = false end
    if g.id == "Qwen3-4B-Instruct-2507-GGUF" then moved = true
    elseif g.id ~= "qwen3-it-4b-FLM" or moved then grown_ok = false end
end
arm("25 SUB-GROWS a delegate conversation starts on the NPU 4B, moves to the GPU 4B when it outgrows it, and is never refused",
    grown_ok and moved and path[1] == "qwen3-it-4b-FLM" and #path == 6, table.concat(path, " "))
local perm, hg, tg = tbl(win.delegate_permission), tbl(tbl(r.winHuge).sub), r.winTight or {}
arm("23 SUB-CONFIG the launch step changes only the delegate sub-agents; a huge AGENTS.md becomes their pointer; a model too small for the slim prompt, or no subagent_prompt, leaves the config as it was",
    win.rest_unchanged == true and win.unchanged == false and perm.task == "deny" and perm["project-info_*"] == "deny" and perm["forge-plan_experts_retrieve"] ~= "deny"
        and type(hg.project) == "table" and (hg.project.pointer or ""):find("AGENTS.md", 1, true) ~= nil and (tonumber(hg.tokens) or 1e9) <= (tonumber(hg.budget) or 0)
        and tg.unchanged == true and type(tg.sub) ~= "table" and (tg.note or ""):find("subagent-prompt:over-budget", 1, true) ~= nil
        and (r.winNoSub or {}).unchanged == true and type((r.winNoSub or {}).sub) ~= "table", tostring(win.note) .. " | " .. tostring(tg.note))
local before, after = tostring(sb.log or ""):match("note=router:subagent%-prompt%-stripped:(%d+)/(%d+)")
arm("24 SUB-LOG the router logs the size before and after", (tonumber(before) or 0) > (tonumber(after) or 1e9), tostring(sb.log):sub(1, 300))

local L = r.lean or {}
local function tok(q) return tonumber(((q or {}).worst or {}).tokens) or 0 end
local function un(q) local u = ((q or {}).worst or {}).unmeasured; return type(u) == "table" and table.concat(u, ",") or "?" end
local function same(q, n) return tok(q) == n and un(q) == "" and #(q.dropped or {}) == 0 and q.lean_on end
local lean_seen = "none=" .. tok(L.none) .. " root=" .. tok(L.root) .. " deep=" .. tok(L.deep) .. " lake=" .. tok(L.lake)
    .. " un=" .. un(L.root) .. " dropped=" .. table.concat((L.root or {}).dropped or {}, " ")
arm("26 LEAN linux: a Lean project keeps the Lean server, its recorded tools are counted, nothing dropped, and it fits",
    tok(L.none) > 0 and same(L.none, tok(L.none)) and same(L.root, tok(L.root)) and tok(L.root) - tok(L.none) > 4000
        and same(L.deep, tok(L.root)) and same(L.lake, tok(L.none)) and tok(L.root) * 1.10 <= 32768, lean_seen)
arm("27 LEAN-UNKNOWN without the recorded list lean is reported unmeasured", un(L.unknown) == "lean", un(L.unknown))
arm("28 LEAN-NOT-STARTED the launch step never starts lean-mcp", L.started == false, tostring(L.started))
arm("29 LEAN-DROPS over budget the Lean server goes with the others in drop_order; windows-small keeps it off",
    tok(L.full) <= (tonumber((L.full or {}).budget) or 0) and table.concat((L.full or {}).dropped or {}, " "):find("mcp:lean", 1, true) ~= nil
        and L.full.lean_on == false and L.small ~= nil and L.small.lean_on == false, table.concat((L.full or {}).dropped or {}, " ") .. " " .. tok(L.full))

local R = r.roles or {}
local callers, counted_bad = 0, {}
for agent, n in pairs(R.plain or {}) do
    local d, may = ((R.with1 or {})[agent] or 0) - n, agent:find("^local%-") or agent:find("^lemon%-") or agent:find("^Router ")
    if agent == "lemon-experts" then may = nil end
    if may and d >= R.cost and d < R.cost + 30 then callers = callers + 1
    elseif may or d ~= 0 then counted_bad[#counted_bad + 1] = agent .. ":+" .. d end
    if not agent:find("^local%-") and (R.cloud or {})[agent] ~= n then counted_bad[#counted_bad + 1] = agent .. ":cloud-counted" end
end
arm("30 ROLES-COUNTED linux: a role's name and purpose are in the first turn of every agent that may call it, and of no other",
    callers >= 4 and #counted_bad == 0 and #(R.with1_dropped or { 1 }) == 0, "cost " .. tostring(R.cost) .. " callers " .. callers .. " " .. table.concat(counted_bad, " "))
local first_bad = {}
for _, q in ipairs(R.first or {}) do
    if table.concat(q.dropped, ",") ~= "roles" or not q.same or q.tokens > q.budget then
        first_bad[#first_bad + 1] = q.name .. " dropped=" .. table.concat(q.dropped, ",") .. " same=" .. tostring(q.same) .. " " .. q.tokens .. "/" .. q.budget
    end
end
arm("31 ROLES-FIRST over budget on either slim tier the local roles go before any other piece, and nothing else changes",
    #(R.first or {}) == 2 and #first_bad == 0, table.concat(first_bad, " | "))
local RS = R.small or {}
arm("32 ROLES-AS-DECLARED windows-small: a role keeps its own prompt and tools; one that needs the Lean server it switches off is left out with its reason",
    R.kept == true and has(RS.agents, "lemon-finder") and not has(RS.agents, "lemon-prover") and #(RS.dropped or { 1 }) == 0
        and (RS.note or ""):find("note:agent-role:prover:unavailable:tool-not-in-lane:mcp:lean", 1, true) ~= nil,
    "kept=" .. tostring(R.kept) .. " agents=" .. table.concat(RS.agents or {}, ",") .. " " .. tostring(RS.note))
local own, coder = (R.with1 or {})["lemon-finder"], (R.plain or {})["lemon-coder"]
arm("33 ROLES-OWN-TURN a role is measured by the tools it declares, not by every tool of the lane",
    own ~= nil and coder ~= nil and own < coder - 3000, tostring(own) .. " vs lemon-coder " .. tostring(coder))

if #failed > 0 then
    out.line("remedy: agentModels() in images/default/opencode-router.mjs and the first-turn block of opencode_router_limits in images/default/lib-local-models.sh; a profile no model can serve names why in first_turn_exempt")
    verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1)
end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
