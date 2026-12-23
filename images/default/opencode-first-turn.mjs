// opencode-first-turn.mjs — the slim first-turn step of the forge's OpenCode
// config (order 2882-23cm). ONE code path for the forge launch
// (opencode_first_turn_prompt in lib-local-models.sh) and for
// scripts/lua/test-router-first-turn-guard.lua.
//
//   node opencode-first-turn.mjs <config.json>
//
// Environment (paths default to the forge image):
//   OC_ROLES      role map (local-models-roles.json)
//   OC_PROFILE    the resolved host profile (OPENCODE_ROUTER_HOST_PROFILE)
//   OC_PIECES     OpenCode's own pinned pieces (opencode-first-turn.json)
//   OC_OVERLAY    root that /home/forge/.config-overlay/ maps to
//   OC_SKILLS     the global skills directory (/opt/skills)
//   OC_PROJECT    the project directory OpenCode opens (its AGENTS.md / CLAUDE.md)
//
// A profile with no first_turn_prompt: the config is not touched. Otherwise the
// profile's prompt is applied (instructions, mcp_off, mcp_only, deny,
// local_prompt), then the first turn of every LOCAL agent (model lemonade*) is
// MEASURED as the router counts it (ceil(chars/3) + 2048) INCLUDING the
// project's AGENTS.md (else CLAUDE.md). Over the profile's budget
// (chat_ctx_size / 1.10) it says first-turn-over-budget:<n> and drops the
// prompt's drop_order pieces, lowest priority first, until it fits; if nothing
// is left it says first-turn-over-budget:unfixable:<n>. Never silent.
// Order 2916-irmp: the drop_order step `project:agents-md` DEFERS the project
// file instead of truncating it: the local agents' first turn carries ONE
// pointer line in its place (pointer() below; it offers the Local Experts first
// when the local agents keep experts_retrieve, else only reading the file), the
// step says first-turn-over-budget:agents-md-deferred:<n>, and the pointer is
// written to first-turn-defer.json beside the config, which the router
// (opencode-router.mjs deferProjectFile) applies to every local turn. The forge
// facts come AFTER it in drop_order: they are never dropped before it.
// Order 2918-hy7e: a profile with no first_turn_prompt may name a
// subagent_prompt: that prompt for the DELEGATE sub-agents only (model
// */delegate). See subagent() below.
// Order 3001-5ccz: agent-roles.json beside the config is what `tillandsias-plan
// roles render` printed for the project; the launch has already added its agents
// to the config. Their names and purposes count in the first turn of each agent
// that may call them, and the drop_order step `roles` removes the local ones. A
// role keeps the prompt and tools it declares: the slim prompt is not for it.
// Prints note: lines and the measurement as one `measure:` JSON line.
import { readFileSync, writeFileSync, renameSync, readdirSync, existsSync, rmSync } from "node:fs";
import { dirname } from "node:path";
import { execFileSync } from "node:child_process";

const env = process.env;
const cfgPath = process.argv[2];
const OVERLAY = env.OC_OVERLAY || "/home/forge/.config-overlay";
const SKILLS = env.OC_SKILLS || "/opt/skills";
const PROJECT = env.OC_PROJECT || process.cwd();
const esc = t => JSON.stringify(t).length - 2;
const overlay = p => p.replace("/home/forge/.config-overlay/", OVERLAY.replace(/\/?$/, "/"));
const say = l => console.log(l);

let map = {};
try { map = JSON.parse(readFileSync(env.OC_ROLES, "utf8")); } catch {}
const profile = map.profiles?.[env.OC_PROFILE] || {};
const name = profile.first_turn_prompt;
const subName = name ? "" : profile.subagent_prompt || "";
const subPath = String(cfgPath).replace(/[^/]*$/, "first-turn-subagent.json");
rmSync(subPath, { force: true });
if (!name) say(`note:first-turn-prompt:full (profile ${env.OC_PROFILE || "-"})`);
if (!name && !subName) process.exit(0);
const fp = map.first_turn_prompts?.[name || subName];
if (!fp) { say(`note:first-turn-prompt:not-set (profile ${env.OC_PROFILE} names ${name || subName}, which first_turn_prompts does not define)`); process.exit(0); }
const FX = JSON.parse(readFileSync(env.OC_PIECES, "utf8"));
let cfg = JSON.parse(readFileSync(cfgPath, "utf8"));

// Order 2994-9374: a server whose tools come from the host is never started to
// be measured (lean's first start builds an image). recorded_mcp_tools in
// opencode-first-turn.json names the tools/list recorded for it, and the file
// that must be in the project, as cli/lean looks for it: without that file the
// server offers no tools. null: the record is missing, so it stays unmeasured.
function recordedTools({ file, project_file: wanted }) {
  const has = (dir, depth) => {
    let all = []; try { all = readdirSync(dir, { withFileTypes: true }); } catch {}
    return all.some(d => d.name === wanted) || (depth > 1 && all.some(d => d.isDirectory() && d.name !== ".lake" && has(`${dir}/${d.name}`, depth - 1)));
  };
  if (!has(PROJECT, 3)) return [];
  const at = dirname(env.OC_PIECES);
  for (const f of [`${at}/${file}`, `${at}/cli/${file}`]) { // the image, the repository
    try { return JSON.parse(readFileSync(f, "utf8").split("\n").find(l => l.startsWith("tools/list\t")).split("\t")[1]).tools; } catch {}
  }
  return null;
}
// Live tools/list of an MCP server the config starts (a local command). null:
// it did not answer (host-browser is served by the tray).
const mcpCache = {};
function mcpTools(server) {
  if (server in mcpCache) return mcpCache[server];
  let tools = null;
  const cmd = cfg.mcp?.[server]?.command, recorded = FX.recorded_mcp_tools?.[server];
  if (recorded) return (mcpCache[server] = recordedTools(recorded));
  if (Array.isArray(cmd) && cmd.length) {
    const init = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"first-turn","version":"1"}}}\n{"jsonrpc":"2.0","method":"notifications/initialized"}\n{"jsonrpc":"2.0","id":2,"method":"tools/list"}\n';
    const e = { ...env }; delete e.TILLANDSIAS_SCRIPT_RUNNER_BIN; delete e.TILLANDSIAS_CONTROL_SOCKET;
    try {
      const out = execFileSync("bash", [overlay(cmd[0]), ...cmd.slice(1)], { input: init, env: e, timeout: 30000, maxBuffer: 1 << 24, stdio: ["pipe", "pipe", "ignore"] }).toString();
      const line = out.split("\n").find(l => l.includes('"tools":['));
      tools = line ? JSON.parse(line).result.tools : null;
    } catch {}
  }
  return (mcpCache[server] = tools);
}
const toolChars = (server, t) => JSON.stringify({ type: "function", function: { name: `${server}_${t.name}`, description: t.description || "",
  parameters: { ...t.inputSchema, additionalProperties: t.inputSchema?.additionalProperties ?? false } } }).length;

let skillChars = null;
function skills() {
  if (skillChars != null) return skillChars;
  skillChars = FX.skills_header_chars;
  let dirs = [];
  try { dirs = readdirSync(SKILLS, { withFileTypes: true }).filter(d => d.isDirectory()); } catch {}
  for (const d of dirs) {
    let md = ""; try { md = readFileSync(`${SKILLS}/${d.name}/SKILL.md`, "utf8"); } catch { continue; }
    const fm = (md.match(/^---\n([\s\S]*?)\n---/) || [])[1] || "";
    const desc = ((fm.match(/^description:\s*(.*)$/m) || [])[1] || "").replace(/^["']|["']$/g, "");
    skillChars += esc(`  <skill>\n    <name>${d.name}</name>\n    <description>${desc}</description>\n    <location>/home/forge/.config/opencode/skills/${d.name}/SKILL.md</location>\n  </skill>\n`);
  }
  return skillChars;
}
// OpenCode loads the project's AGENTS.md, else its CLAUDE.md, as an instruction.
function projectChars() {
  for (const f of ["AGENTS.md", "CLAUDE.md"]) {
    const p = `${PROJECT}/${f}`;
    if (existsSync(p)) { try { return { file: f, path: p, chars: esc(`Instructions from: ${p}\n${readFileSync(p, "utf8")}\n`) }; } catch {} }
  }
  return { file: "", chars: 0 };
}
// 3001-5ccz: no file, no roles.
let roles = {};
try { roles = JSON.parse(readFileSync(String(cfgPath).replace(/[^/]*$/, "agent-roles.json"), "utf8")).agent || {}; } catch {}
const isRole = k => Object.hasOwn(roles, k);
// OpenCode's permission maps: * is a wildcard and the last matching rule wins.
const matches = (pat, s) => new RegExp("^" + pat.split("*").map(x => x.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*") + "$").test(s);
const rule = (map, s) => Object.entries(map).reduce((v, [p, e]) => matches(p, s) ? e : v, undefined);
// What the roles add to the task tool of an agent that may call them.
function roleChars(k, a) {
  const task = a.permission?.task;
  return Object.entries(cfg.agent).filter(([r]) => isRole(r) && r !== k && (!task || typeof task !== "object" || rule(task, r) !== "deny"))
    .reduce((n, [r, x]) => n + esc(`- ${r}: ${x.description || ""}\n`), 0);
}
const isLocal = a => a && typeof a.model === "string" && /^lemonade/.test(a.model);
const missing = new Set();
// The Local Experts are offered only where every local agent keeps the tool.
function hasExperts() {
  const local = Object.entries(cfg.agent || {}).filter(([k, a]) => isLocal(a) && !isRole(k)).map(([, a]) => a);
  return cfg.mcp?.["forge-plan"] && cfg.mcp["forge-plan"].enabled !== false && local.length > 0
    && local.every(a => a.permission?.["forge-plan_experts_retrieve"] !== "deny" && a.tools?.["forge-plan_experts_retrieve"] !== false);
}
// 2916-irmp: the ONE line a deferred project file becomes (wording for operator
// review; the operator may amend). Never names a tool the local agents lack.
function pointer(file, tokens) {
  return hasExperts()
    ? `This project's rules (${file}, ${tokens} tokens) are not preloaded: ask the Local Experts (experts_retrieve) before editing, or read ${file}.`
    : `This project's rules (${file}, ${tokens} tokens) are not preloaded: read ${file} before editing.`;
}
let deferred = false;
function projectPiece() {
  const proj = projectChars();
  if (!deferred || !proj.file) return proj;
  const tokens = Math.ceil(proj.chars / 3);
  const line = pointer(proj.file, tokens);
  return { ...proj, deferred: true, tokens, pointer: line, chars: esc(line + "\n") };
}

// Deny, for one agent, the tools the prompt leaves out.
function applyAgent(k, a) {
  const p = (a.permission && typeof a.permission === "object") ? a.permission : {};
  for (const t of fp.deny || []) p[t] = "deny";
  // 2916-irmp: deny_by_agent adds denials per local agent (by name, else *).
  for (const t of fp.deny_by_agent?.[k] ?? fp.deny_by_agent?.["*"] ?? []) p[t] = "deny";
  // mcp_only: of that server, ONLY the named tools; each other tool is denied
  // by name (OpenCode 1.19.6: a wildcard deny with a later allow removes all).
  for (const [server, keep] of Object.entries(fp.mcp_only || {})) {
    for (const t of mcpTools(server) || []) if (!keep.includes(t.name)) p[`${server}_${t.name}`] = "deny";
  }
  a.permission = p;
  const prompt = fp.local_prompt?.[k] ?? fp.local_prompt?.["*"];
  if (typeof prompt === "string") a.prompt = prompt;
}

function apply() {
  if (Array.isArray(fp.instructions)) cfg.instructions = fp.instructions.slice();
  for (const m of fp.mcp_off || []) if (cfg.mcp?.[m]) cfg.mcp[m].enabled = false;
  for (const [k, a] of Object.entries(cfg.agent || {})) {
    if (!isRole(k)) { if (isLocal(a)) applyAgent(k, a); continue; }
    // A role without one of its tools is left out, not offered with fewer.
    const gone = (fp.mcp_off || []).find(s => a.permission?.[`${s}_*`] === "allow");
    if (gone) { delete cfg.agent[k]; say(`note:agent-role:${k.replace(/^(lemon|cloud)-/, "")}:unavailable:tool-not-in-lane:mcp:${gone}`); }
  }
}

function measureAgent(k, proj) {
  const a = cfg.agent[k], perm = (a.permission && typeof a.permission === "object") ? a.permission : {};
  const off = isRole(k) ? t => { const e = rule(perm, t === "write" ? "edit" : t); return e === "deny" || (typeof e === "object" && !Object.values(e).includes("allow")); }
    : t => perm[t] === "deny" || a.tools?.[t] === false || Object.keys(perm).some(p => p.endsWith("_*") && perm[p] === "deny" && t.startsWith(p.slice(0, -1)));
  let sys = (typeof a.prompt === "string" ? esc(a.prompt) : FX.base_prompt_chars) + FX.envelope_chars + proj.chars;
  for (const f of cfg.instructions || []) {
    // 2916-irmp: a missing instruction file is named, never a crash (on
    // v56.12.17.1 the image had none and this step died "config unreadable",
    // so the slim prompt was never applied).
    let t; try { t = readFileSync(overlay(f), "utf8"); } catch { missing.add(f); continue; }
    sys += esc(`Instructions from: ${f}\n${t}\n`);
  }
  if (!off("skill")) sys += skills();
  let tools = 0;
  const unmeasured = [];
  for (const [t, c] of Object.entries(FX.builtin_tool_chars)) if (!off(t)) tools += c;
  if (!off("task")) tools += roleChars(k, a);
  // OpenCode 1.19.6 sends its three MCP-resource tools whenever any MCP server
  // is enabled; a permission deny does not remove them (measured, 2882-23cm).
  if (Object.values(cfg.mcp || {}).some(m => m.enabled !== false)) {
    for (const c of Object.values(FX.mcp_resource_tool_chars_each)) tools += c;
  }
  for (const [server, m] of Object.entries(cfg.mcp || {})) {
    if (m.enabled === false) continue;
    if (perm[`${server}_*`] === "deny") continue;
    const list = mcpTools(server);
    if (!list) { unmeasured.push(server); continue; }
    for (const t of list) if (!off(`${server}_${t.name}`)) tools += toolChars(server, t);
  }
  const chars = sys + FX.messages_overhead_chars + tools;
  return { agent: k, chars, tokens: Math.ceil(chars / 3) + 2048, unmeasured };
}
function measure() {
  const proj = projectPiece();
  const agents = Object.keys(cfg.agent || {}).filter(k => isLocal(cfg.agent[k])).map(k => measureAgent(k, proj));
  const worst = agents.reduce((m, x) => x.tokens > m.tokens ? x : m, { agent: "-", tokens: 0, chars: 0, unmeasured: [] });
  return { worst, agents, project: proj };
}
// One drop_order step, applied to every local agent (instructions and MCP
// servers are global in OpenCode).
function drop(step) {
  const [kind, what] = step.split(":", 2);
  if (kind === "project") deferred = true;
  else if (kind === "roles") { for (const k of Object.keys(cfg.agent || {})) if (isRole(k) && isLocal(cfg.agent[k])) delete cfg.agent[k]; }
  else if (kind === "instruction") cfg.instructions = (cfg.instructions || []).filter(f => !f.endsWith("/" + what));
  else if (kind === "mcp") { if (cfg.mcp?.[what]) cfg.mcp[what].enabled = false; }
  else for (const a of Object.values(cfg.agent || {})) {
    if (!isLocal(a)) continue;
    a.permission = (a.permission && typeof a.permission === "object") ? a.permission : {};
    if (kind === "deny") a.permission[what] = "deny";
    else if (kind === "mcp-tool") a.permission[what] = "deny";
  }
}

const write = (path, v) => { writeFileSync(path + ".tmp", JSON.stringify(v, null, 2) + "\n"); renameSync(path + ".tmp", path); };
// Order 2918-hy7e. The prompt for the DELEGATE sub-agents alone. Tools are
// denied per agent here, but OpenCode's instruction files are global: the ones
// to leave out are written to first-turn-subagent.json, and the router replaces
// them, on DELEGATE turns only, by the prompt's own files and ONE pointer line
// that says where the rest can be read. Measured against the ctx the profile
// gives the first DELEGATE model; when it does not fit, nothing is changed.
function subagent() {
  const keys = Object.keys(cfg.agent || {}).filter(k => !isRole(k) && isLocal(cfg.agent[k]) && /\/delegate$/.test(cfg.agent[k].model));
  if (!keys.length) return say(`note:subagent-prompt:no-delegate-agent (profile ${env.OC_PROFILE})`);
  const first = profile.roles?.DELEGATE?.[0];
  const set = Object.values(profile.param_sets || {}).find(s => s.model === first && s._treatment !== true && s.ctx_size);
  const limit = Math.floor((Number(set?.ctx_size) || Number(profile.chat_ctx_size) || 0) / 1.10);
  const full = cfg, strip = (cfg.instructions || []).filter(f => !(fp.instructions || []).includes(f));
  const out = structuredClone(cfg);
  for (const k of keys) {
    applyAgent(k, out.agent[k]);
    for (const s of fp.mcp_off || []) if (out.mcp?.[s]) out.agent[k].permission[`${s}_*`] = "deny";
  }
  cfg = { ...out, instructions: fp.instructions || [] }; // what a DELEGATE turn carries
  const experts = keys.every(k => cfg.mcp?.["forge-plan"] && cfg.mcp["forge-plan"].enabled !== false && cfg.agent[k].permission["forge-plan_experts_retrieve"] !== "deny");
  const ask = experts ? "ask the Local Experts (experts_retrieve), or " : "";
  const dirs = [...new Set(strip.map(f => f.replace(/[^/]*$/, "")))].join(", ");
  const line = strip.length ? `Forge rules not preloaded: ${strip.map(f => f.replace(/^.*\//, "")).join(", ")}. Before relying on one, ${ask}read it in ${dirs}.` : "";
  let proj = projectChars(), project = null;
  const size = () => keys.map(k => measureAgent(k, { chars: proj.chars + esc(line + "\n") })).reduce((m, x) => x.tokens > m.tokens ? x : m);
  let w = size();
  if (w.tokens > limit && proj.file) {
    const tokens = Math.ceil(proj.chars / 3);
    const rule = `This project's rules (${proj.file}, ${tokens} tokens) are not preloaded: ${ask}read ${proj.file} before editing.`;
    project = { path: proj.path, pointer: rule };
    proj = { ...proj, chars: esc(rule + "\n") };
    w = size();
  }
  for (const f of missing) say(`note:subagent-prompt:instruction-missing:${f}`);
  if (w.tokens > limit || w.unmeasured.length) {
    cfg = full;
    return say(`note:subagent-prompt:over-budget:${w.tokens} (profile ${env.OC_PROFILE}, ${first} holds ${limit}${w.unmeasured.length ? ", unmeasured " + w.unmeasured.join(" ") : ""}; sub-agents keep the full prompt)`);
  }
  const add = (fp.instructions || []).filter(f => !missing.has(f)).map(f => `Instructions from: ${f}\n${readFileSync(overlay(f), "utf8")}`);
  write(cfgPath, out);
  write(subPath, { order: "2918-hy7e", prompt: subName, tokens: w.tokens, budget: limit, strip: strip.map(f => ({ path: f, file: overlay(f) })), add, pointer: line, project });
  say(`note:subagent-prompt:${subName} (profile ${env.OC_PROFILE}, worst ${w.agent} ${w.tokens} of ${limit}, ${strip.length} instruction files left out of delegate turns${project ? ", " + proj.file + " deferred" : ""})`);
}
if (subName) { subagent(); process.exit(0); }

apply();
const budget = Math.floor((Number(profile.chat_ctx_size) || 0) / 1.10);
let m = measure();
const dropped = [];
if (budget > 0 && m.worst.tokens > budget) {
  say(`note:first-turn-over-budget:${m.worst.tokens} (profile ${env.OC_PROFILE}, budget ${budget}, worst ${m.worst.agent}${m.project.file ? ", project " + m.project.file : ""}; dropping ${name} pieces in drop_order)`);
  for (const step of fp.drop_order || []) {
    if (step.startsWith("project:") && !m.project.file) continue;
    if (step === "roles" && !Object.entries(cfg.agent || {}).some(([k, a]) => isRole(k) && isLocal(a))) continue;
    drop(step); dropped.push(step);
    m = measure();
    if (step.startsWith("project:")) say(`note:first-turn-over-budget:agents-md-deferred:${m.project.tokens} (profile ${env.OC_PROFILE}, ${m.project.file} not preloaded; pointer: ${m.project.pointer})`);
    if (m.worst.tokens <= budget) break;
  }
  // A later drop (the Local Experts) may change what the pointer may offer.
  if (deferred) m = measure();
  if (m.worst.tokens > budget) say(`note:first-turn-over-budget:unfixable:${m.worst.tokens} (profile ${env.OC_PROFILE}, budget ${budget}, every drop_order piece dropped)`);
}
writeFileSync(cfgPath + ".tmp", JSON.stringify(cfg, null, 2) + "\n");
renameSync(cfgPath + ".tmp", cfgPath);
// The router reads this to put the pointer in place of the whole file on local turns.
const deferPath = cfgPath.replace(/[^/]*$/, "first-turn-defer.json");
if (m.project.deferred) writeFileSync(deferPath, JSON.stringify({ order: "2916-irmp", file: m.project.file, path: m.project.path, tokens: m.project.tokens, pointer: m.project.pointer }) + "\n");
else rmSync(deferPath, { force: true });
for (const f of missing) say(`note:first-turn-prompt:instruction-missing:${f} (OpenCode will not load it; measured without it)`);
say(`note:first-turn-prompt:${name} (profile ${env.OC_PROFILE}, worst ${m.worst.agent} ${m.worst.tokens} of ${budget}, ${(cfg.instructions || []).length} instruction files${dropped.length ? ", dropped " + dropped.join(" ") : ""})`);
say("measure:" + JSON.stringify({ profile: env.OC_PROFILE, prompt: name, budget, worst: m.worst, project: m.project, dropped,
  agents: m.agents.map(a => ({ agent: a.agent, tokens: a.tokens })) }));
