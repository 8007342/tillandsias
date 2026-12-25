#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2938-qxq6, order:2916-irmp, order:2891-v9mr, spec:inference-policy-router
--
-- test-router-prefix-stable.lua — the forge router keeps a growing local
-- conversation APPEND-ONLY upstream (coordinator 2026-12-17: on macuahuitl the
-- llama-server slot select logged f_sim_best 0.50-0.64 every turn). The real
-- images/default/opencode-router.mjs under node, the shipped linux-cuda profile
-- (turn knobs on), against a stub Lemonade on localhost that records every
-- /chat/completions body byte for byte (no model, no GPU, no network). An
-- OpenCode-shaped session (system prompt with the env block and an
-- "Instructions from: <AGENTS.md>" block, eight tools, user / assistant
-- tool_calls / tool turns, a second user message) grows one step per request.
-- Each upstream body is serialised as the chat template walks it (tools, then
-- each message in order) and compared with the previous body sent to the SAME
-- model.
--   1 APPEND   pinned code lane: every body's serial starts with the previous
--              body's whole serial (byte-identical prefix up to its end)
--   2 AUTO     the auto lane (classifier call, knobs per class): the same, per
--              model; the classifier's own call is not a chat turn
--   3 DEFER    with first-turn-defer.json (2916-irmp) the AGENTS.md block is the
--              pointer line on EVERY turn and the session stays append-only
--   4 CONTROL  negative control: an earlier tool result rewritten (OpenCode's
--              prune shape, "[Old tool result content cleared]") diverges
--              before the previous body's end, at that message
--   5 DECISION router.decision carries prefix_stable true and
--              prefix_common_bytes == the previous serial's bytes on append
--              turns, false and fewer bytes on the control turn, none on a
--              model's first turn; both keys inside DECISION_FIELDS and curated.rs
--   6 ECHO     OpenCode 1.19.6 sends earlier reasoning back only for a model
--              with interleaved.field (provider/transform.ts:321-345); every
--              lemonade-router model in the config overlay and every model the
--              lemonade provider gets (lua/local-models.lua) declares
--              reasoning_content, so the slot's cached reasoning is re-sent
--              byte for byte instead of re-prefilled (the sessions above carry
--              reasoning_content on assistant turns and stay append-only)
-- node is needed (every arm is live); none: could-not-run.
-- Usage: tillandsias-plan script run scripts/lua/test-router-prefix-stable.lua
-- Verdict: ok:router-prefix-stable:<n> arms | violation:router-prefix-stable:<n>-failed

local NAME = "router-prefix-stable"
local fixture = require("common.fixture")
local ROOT = fixture.repo_root()

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (every arm runs the router)") end

local REL = "target/plan-scratch/router-prefix-stable-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local MJS = fs.read("images/default/opencode-router.mjs")
local OVERLAY = fs.read("images/default/config-overlay/opencode/config.json")
local LMLUA = fs.read("images/default/lua/local-models.lua")
local RS = fs.read("crates/tillandsias-metrics/src/curated.rs")

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import { spawn } from "node:child_process"; import { lookup } from "node:dns/promises";
import { readFileSync, writeFileSync, existsSync } from "node:fs";
const [router, roles, dir, basePort] = process.argv.slice(2);
const mk = (id, ctx) => ({ id, context_length: ctx, downloaded: true, recipe: "llamacpp", size: 4,
  checkpoint: `unsloth/${id}:Q4_K_M`, labels: ["chat", "tool-calling"] });
const MODELS = [mk("Qwen3-4B-Instruct-2507-GGUF", 65536), mk("Qwen4-35B-A3B-GGUF", 262144)];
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
    if (raw.includes("Classify the user's task")) return send({ choices: [{ message: { role: "assistant", content: "CODE" } }] });
    seen.push(raw);
    send({ choices: [{ message: { role: "assistant", content: "served" } }], usage: { prompt_tokens: 20, completion_tokens: 7 } });
  }); }).listen(base, h, r))));
// The serial the router's prefix_common_bytes is defined on.
const serial = b => [JSON.stringify(b.tools ?? []), ...(b.messages ?? []).map(m => JSON.stringify(m))].join("\n");
const agents = `${dir}/AGENTS.md`;
writeFileSync(agents, "# Project rules\n\n" + "Keep the build green and the plan current.\n".repeat(40));
const system = () => "You are OpenCode, the best coding agent on the planet.\n" + "Be concise and direct.\n".repeat(60) +
  "<env>\n  Working directory: /home/forge/src/demo\n  Is directory a git repo: yes\n  Platform: linux\n  Today's date: Thu Dec 17 2026\n</env>\n" +
  `Instructions from: ${agents}\n` + readFileSync(agents, "utf8") + "\nInstructions from: /home/forge/.config/opencode/forge.md\nForge facts.\n";
const TOOLS = ["bash", "read", "edit", "write", "glob", "grep", "task", "experts_retrieve"].map(n => ({ type: "function",
  function: { name: n, description: `The ${n} tool.`, parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] } } }));
// OpenCode-shaped steps: each request is the previous one plus the assistant's
// reply and the tool result (or a new user message).
function conversation(steps) {
  const m = [{ role: "system", content: system() }, { role: "user", content: "Fix the failing test in src/lib.rs." }];
  for (let i = 1; i < steps; i++) {
    if (i === 4) { m.push({ role: "assistant", content: "Done: the test passes.", reasoning_content: "The test passes now." }, { role: "user", content: "Now add a regression test." }); continue; }
    m.push({ role: "assistant", content: "", reasoning_content: `I should read f${i}.`, tool_calls: [{ id: `call_${i}`, type: "function", function: { name: "read", arguments: JSON.stringify({ path: `src/f${i}.rs` }) } }] },
      { role: "tool", tool_call_id: `call_${i}`, content: `fn f${i}() {}\n`.repeat(30) });
  }
  return m;
}
const STEPS = 7;
let port = base;
async function session(name, model, defer, mutate) {
  port += 1;
  const file = `${dir}/${name}.ndjson`;
  const env = { PATH: process.env.PATH, OPENCODE_ROUTER_PORT: String(port), TILLANDSIAS_LEMONADE_URL: `http://localhost:${base}/api/v1`,
    OPENCODE_ROUTER_HOST_PROFILE: "linux-cuda", OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_DECISION_FILE: file,
    OPENCODE_ROUTER_CLOUD_FILE: `${dir}/none.txt`, OPENCODE_ROUTER_FIRST_TURN_FILE: defer ? `${dir}/defer.json` : `${dir}/no-defer.json`,
    TILLANDSIAS_EXPERT_SERVE_PORT: "1", NO_PROXY: "localhost", no_proxy: "localhost" };
  const p = spawn(process.execPath, [router], { env, stdio: ["ignore", "ignore", "pipe"] });
  let err = ""; p.stderr.on("data", c => err += c);
  for (let i = 0; i < 80; i++) { try { if ((await fetch(`http://localhost:${port}/health`)).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }
  const sent = [];
  for (let s = 1; s <= STEPS; s++) {
    seen = [];
    const messages = conversation(s);
    if (mutate && s === STEPS) messages[3].content = "[Old tool result content cleared]";
    const r = await fetch(`http://localhost:${port}/v1/chat/completions`, { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ model: `lemonade-router/${model}`, stream: false, tools: TOOLS, messages }), signal: AbortSignal.timeout(20000) });
    await r.text();
    sent.push(...seen);
  }
  await new Promise(s => setTimeout(s, 300));
  p.kill();
  const events = existsSync(file) ? readFileSync(file, "utf8").split("\n").filter(Boolean).map(l => JSON.parse(l)).filter(e => e.kind === "router.decision") : [];
  // Per model: does each body start with the previous one's whole serial, and where do they first differ?
  const last = new Map(), turns = [];
  for (const raw of sent) {
    const b = JSON.parse(raw), cur = serial(b), prev = last.get(b.model);
    let i = 0;
    if (prev !== undefined) { const n = Math.min(prev.length, cur.length); while (i < n && prev[i] === cur[i]) i++; }
    turns.push({ model: b.model, first: prev === undefined, append: prev !== undefined && i === prev.length,
      common: Buffer.byteLength(cur.slice(0, i)), prevBytes: prev === undefined ? 0 : Buffer.byteLength(prev),
      pointer: cur.includes("POINTER-LINE"), agentsBody: cur.includes("Keep the build green") });
    last.set(b.model, cur);
  }
  return { turns, events, err: err.slice(0, 400) };
}
writeFileSync(`${dir}/defer.json`, JSON.stringify({ path: agents, pointer: "POINTER-LINE: read AGENTS.md through the Local Experts first.\n" }));
const out = {
  code: await session("code", "code", false, false),
  auto: await session("auto", "auto", false, false),
  defer: await session("defer", "code", true, false),
  control: await session("control", "code", false, true),
};
writeFileSync(`${dir}/result.json`, JSON.stringify(out)); process.exit(0);
]==])

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs",
    ROOT .. "/images/default/local-models-roles.json", ABS, tostring(base) }, timeout_ms = 240000 })
local okj, r = pcall(function() return json.parse(fs.read(REL .. "/result.json")) end)
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end

local function appendOnly(s, want)
    local n, bad = 0, {}
    for i, t in ipairs(s.turns or {}) do
        if not t.first then
            n = n + 1
            if not t.append then bad[#bad + 1] = i .. ":" .. t.model .. "@" .. t.common .. "/" .. t.prevBytes end
        end
    end
    return n >= want and #bad == 0, "compared=" .. n .. " diverged=" .. table.concat(bad, ",") .. " err=" .. tostring(s.err)
end

-- 1 APPEND
local ok1, got1 = appendOnly(r.code, 6)
arm("1 APPEND pinned code lane: each upstream body starts with the previous body's whole serial", ok1, got1)

-- 2 AUTO
local ok2, got2 = appendOnly(r.auto, 6)
arm("2 AUTO auto lane with linux-cuda knobs: append-only per model", ok2, got2)

-- 3 DEFER
local okd, gotd = appendOnly(r.defer, 6)
local allPointer = #(r.defer.turns or {}) > 0
for _, t in ipairs(r.defer.turns or {}) do if not t.pointer or t.agentsBody then allPointer = false end end
arm("3 DEFER first-turn-defer.json: the pointer replaces AGENTS.md on every turn and the session stays append-only",
    okd and allPointer, gotd .. " pointer_every_turn=" .. tostring(allPointer))

-- 4 CONTROL
local ct = (r.control.turns or {})[#(r.control.turns or {})] or {}
arm("4 CONTROL an earlier tool result rewritten (prune shape) diverges before the previous body's end",
    ct.append == false and type(ct.common) == "number" and ct.common > 0 and ct.common < ct.prevBytes,
    json.encode(ct))

-- 5 DECISION
local MJS_FIELDS, RS_FIELDS = {}, {}
for k in (MJS:match('const DECISION_FIELDS = new Set%(%[(.-)%]%)') or ""):gmatch('"([%w_]+)"') do MJS_FIELDS[k] = true end
for k in (RS:match("const ROUTER_DECISION: &%[Field%] = &%[(.-)%];") or ""):gmatch('%a+%("([%w_]+)"') do RS_FIELDS[k] = true end
local bad5 = {}
local function check(s, controlLast)
    local evs, turns = s.events or {}, s.turns or {}
    if #evs ~= #turns or #turns == 0 then bad5[#bad5 + 1] = "events=" .. #evs .. "/turns=" .. #turns; return end
    for i, t in ipairs(turns) do
        local e = evs[i]
        if t.first then
            if e.prefix_stable ~= nil or e.prefix_common_bytes ~= nil then bad5[#bad5 + 1] = i .. ":first-has-fields" end
        elseif controlLast and i == #turns then
            if e.prefix_stable ~= false or e.prefix_common_bytes ~= t.common then
                bad5[#bad5 + 1] = i .. ":control " .. tostring(e.prefix_stable) .. "/" .. tostring(e.prefix_common_bytes) .. " want " .. t.common end
        elseif e.prefix_stable ~= true or e.prefix_common_bytes ~= t.prevBytes then
            bad5[#bad5 + 1] = i .. ":" .. tostring(e.prefix_stable) .. "/" .. tostring(e.prefix_common_bytes) .. " want " .. t.prevBytes
        end
    end
end
check(r.code, false); check(r.control, true)
for _, k in ipairs({ "prefix_stable", "prefix_common_bytes" }) do
    if not MJS_FIELDS[k] then bad5[#bad5 + 1] = k .. ":not-in-DECISION_FIELDS" end
    if not RS_FIELDS[k] then bad5[#bad5 + 1] = k .. ":not-in-curated.rs" end
end
arm("5 DECISION router.decision prefix_stable/prefix_common_bytes match the measured prefix; keys curated",
    #bad5 == 0, table.concat(bad5, " "))

-- 6 ECHO
local bad6 = {}
local okc, cfg = pcall(json.parse, OVERLAY)
local rm = okc and type(cfg) == "table" and cfg.provider and cfg.provider["lemonade-router"] and cfg.provider["lemonade-router"].models or {}
local nm = 0
for id, m in pairs(rm) do
    nm = nm + 1
    if type(m.interleaved) ~= "table" or m.interleaved.field ~= "reasoning_content" then bad6[#bad6 + 1] = "lemonade-router/" .. id end
end
local _, nl = LMLUA:gsub("interleaved = REASONING", "")
if not LMLUA:find('local REASONING = { field = "reasoning_content" }', 1, true) or nl < 2 then bad6[#bad6 + 1] = "local-models.lua:" .. nl end
arm("6 ECHO every local model declares interleaved.field reasoning_content (overlay and lemonade provider)",
    nm >= 6 and #bad6 == 0, "models=" .. nm .. " missing=" .. table.concat(bad6, ","))

if #failed > 0 then
    out.line("remedy: prefixTrack()/deferProjectFile()/applyKnobs()/decisionEvent() in images/default/opencode-router.mjs, ROUTER_DECISION in crates/tillandsias-metrics/src/curated.rs")
    verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1)
end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
