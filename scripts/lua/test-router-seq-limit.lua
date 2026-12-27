#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2965-g4cx, order:2935-w5e4, order:2875-3w9v, order:2765-6kud, spec:inference-policy-router
--
-- test-router-seq-limit.lua — OpenCode's limit.context for each local model is
-- what ONE sequence of that model's server can hold, so OpenCode compacts
-- BEFORE lemond refuses. Operator-requested 2026-12-15, coordinator-measured on
-- macuahuitl: Qwen4-35B-A3B runs at ctx 131072 and Qwen3-4B at 32768, both
-- --parallel 4 --kv-unified, yet every lemonade-router model advertised a flat
-- 65536 whatever the server held.
--
-- The rule (seqLimit in images/default/opencode-router.mjs, mirrored in
-- opencode_router_limits in images/default/lib-local-models.sh): np 1 -> ctx;
-- without --kv-unified -> floor(ctx / np); with it -> min(ctx,
-- the whole ctx since 2935-w5e4, capped by kv_unified_per_slot). A model with no ctx info
-- keeps today's limit (its pool, the profile's chat_ctx_size).
--
-- Live arms, against a stub Lemonade reached BY NAME (localhost), no network:
--   1 LIVE      GET /v1/limits per model: unified np 4 at 131072 -> 131072,
--               unified np 4 at 32768 -> 32768, split np 4 at 65536 -> 16384,
--               unified np 2 at 65536 -> 65536, np 1 at 65536 -> 65536, and a
--               role model with no param_set -> chat_ctx_size 131072 (fallback)
--   2 WRITE     opencode_router_limits writes those per-model limits (and
--               output = a quarter, at most 16384) into opencode.json, from
--               the router's /v1/limits (not the static fallback)
--   3 STATIC    with the router down, the same per-model limits from the role
--               map's param_sets; a model without one keeps chat_ctx_size
--   4 REAL      the real role map's linux-cuda profile: Qwen4-35B-A3B says
--               131072 (262144 unified, capped by kv_unified_per_slot), and
--               Qwen3-4B 32768 (2935-w5e4: one sequence may use the whole
--               unified pool; the old share said 58982 and rerouted an 80k turn)
--   5 NEGATIVE  negative control: today's flat 65536 on every model is caught
--               as over-claiming for the models whose server holds less
--   6 POSITIVE  positive control: the written limits over-claim nothing
--   7 ALIAS-CUDA (2965-g4cx) linux-cuda with Qwen3.6-MTP (no param_set)
--               downloaded: auto gets Qwen4's per-slot 131072/114688/16384,
--               live and static (macuahuitl 06:34Z: it got the 262144 pool)
--   8 NOTE      the startup note says "context 131072 per-slot"
--   9 PARITY    every profile: static == router per chat model and alias
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-seq-limit.lua
-- Verdict: ok:router-seq-limit:<n> arms | violation:router-seq-limit:<n>-failed

local NAME = "router-seq-limit"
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

local REL = "target/plan-scratch/router-seq-limit-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import { spawn, execFile } from "node:child_process"; import { promisify } from "node:util"; import { lookup } from "node:dns/promises";
import { readFileSync, writeFileSync } from "node:fs";
const [router, lib, realRoles, dir, basePort] = process.argv.slice(2);
const ps = (model, ctx_size, np, unified) => ({ model, backend: "llamacpp:cuda", ctx_size, np, ...(unified ? { kv_unified: 1 } : {}) });
const roles = dir + "/roles.json";
writeFileSync(roles, JSON.stringify({ profiles: { t: { max_resident: 6, chat_ctx_size: 131072,
  roles: { CODE: ["Main"], THINK: ["Main"], FAST: ["Small"], DELEGATE: ["Split", "Two", "One", "Bare"] },
  preload: ["Main", "Small", "Split", "Two", "One"],
  param_sets: { a: ps("Main", 131072, 4, true), b: ps("Small", 32768, 4, true), c: ps("Split", 65536, 4, false),
    d: ps("Two", 65536, 2, true), e: ps("One", 65536, 1, true) } } } }));
// 2935-w5e4 (coordinator ruling 2026-12-17): with --kv-unified one sequence may use the whole pool,
// so a unified model's limit is its ctx; the earlier own-plus-one-spare-less-10% share under-counted.
const WANT = { Main: 131072, Small: 32768, Split: 16384, Two: 65536, One: 65536, Bare: 131072 };
const IDS = Object.keys(WANT);
const cfg = dir + "/config.json";
const baseCfg = { provider: { "lemonade-router": { models: { auto: { name: "auto" } } },
  lemonade: { models: Object.fromEntries(IDS.map(id => [id, { id, name: id }])) } } };
const model = id => ({ id, context_length: 32768, downloaded: true, labels: ["chat", "tool-calling"], recipe: "llamacpp", size: 4 });
let MODELS = IDS.map(model);
const hosts = [...new Set((await lookup("localhost", { all: true })).map(a => a.address))];
async function stub(port) {
  const handler = (req, res) => { req.resume(); req.on("end", () => {
    const send = v => { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };
    if (req.url.endsWith("/models")) return send({ data: MODELS });
    if (req.url.endsWith("/health")) return send({ status: "ok", max_models: { llm: -1 }, all_models_loaded: [] });
    send({ choices: [] }); }); };
  await Promise.all(hosts.map(h => new Promise(r => http.createServer(handler).listen(port, h, r))));
}
async function startRouter(up, rp, file, profile) {
  const env = { ...process.env, OPENCODE_ROUTER_PORT: String(rp), TILLANDSIAS_LEMONADE_URL: `http://localhost:${up}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: profile,
    OPENCODE_ROUTER_ROLES_FILE: file, OPENCODE_ROUTER_CLOUD_FILE: file + ".none", NO_PROXY: "localhost", no_proxy: "localhost" };
  for (const k of Object.keys(env)) if (/^https?_proxy$/i.test(k) || k === "TILLANDSIAS_SCRIPT_RUNNER_BIN") delete env[k];
  const p = spawn(process.execPath, [router], { env, stdio: "ignore" });
  for (let i = 0; i < 80; i++) { try { if ((await fetch(`http://localhost:${rp}/health`)).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }
  return p;
}
const getLimits = async rp => (await fetch(`http://localhost:${rp}/v1/limits`, { signal: AbortSignal.timeout(10000) })).json();
const runLimits = async (port, file, profile, rolesFile) => { writeFileSync(file, JSON.stringify(baseCfg));
  const env = { ...process.env, OPENCODE_ROUTER_PORT: String(port), OPENCODE_ROUTER_ROLES_FILE: rolesFile, OPENCODE_ROUTER_HOST_PROFILE: profile, OPENCODE_ROUTER_LIMITS_WAIT_MS: "1500" };
  delete env.TILLANDSIAS_SCRIPT_RUNNER_BIN;
  const note = (await promisify(execFile)("bash", ["-c", 'source "$1"; opencode_router_limits "$2"', "_", lib, file], { encoding: "utf8", env })).stdout.trim();
  const c = JSON.parse(readFileSync(file, "utf8"));
  return { note, limits: Object.fromEntries(Object.entries(c.provider.lemonade.models).map(([k, m]) => [k, m.limit || {}])),
    auto: c.provider["lemonade-router"].models.auto.limit || {} };
};
// 2965-g4cx: the same, with the given lemonade model ids and the alias.
const runLimitsAll = async (port, file, profile, rolesFile, ids) => {
  writeFileSync(file, JSON.stringify({ provider: { "lemonade-router": { models: { auto: { name: "auto" } } },
    lemonade: { models: Object.fromEntries(ids.map(id => [id, { id, name: id }])) } } }));
  const env = { ...process.env, OPENCODE_ROUTER_PORT: String(port), OPENCODE_ROUTER_ROLES_FILE: rolesFile, OPENCODE_ROUTER_HOST_PROFILE: profile, OPENCODE_ROUTER_LIMITS_WAIT_MS: "1500" };
  delete env.TILLANDSIAS_SCRIPT_RUNNER_BIN;
  const note = (await promisify(execFile)("bash", ["-c", 'source "$1"; opencode_router_limits "$2"', "_", lib, file], { encoding: "utf8", env })).stdout.trim();
  const c = JSON.parse(readFileSync(file, "utf8"));
  const lem = c.provider.lemonade?.models || {};
  return { note, auto: c.provider["lemonade-router"].models.auto.limit || {},
    models: Object.fromEntries(ids.map(id => [id, lem[id]?.limit?.context ?? 0])) };
};
// The verifier the negative control runs: a model whose advertised context is
// above what one sequence of its server holds over-claims.
const overclaims = (limits, want) => Object.keys(want).filter(id => !(limits[id]?.context > 0) || limits[id].context > want[id]);
const base = Number(basePort);
await stub(base);
const out = {};
const r1 = await startRouter(base, base + 1, roles, "t");
const live = await getLimits(base + 1);
out.live = Object.fromEntries(IDS.map(id => [id, live.models?.[id]?.context ?? 0]));
out.liveOut = Object.fromEntries(IDS.map(id => [id, live.models?.[id]?.output ?? 0]));
out.write = await runLimits(base + 1, cfg + ".live", "t", roles);
r1.kill();
out.static = await runLimits(base + 9, cfg + ".static", "t", roles);
// The real role map, linux-cuda profile.
MODELS = ["Qwen4-35B-A3B-GGUF", "Qwen3-4B-Instruct-2507-GGUF"].map(model);
const r2 = await startRouter(base, base + 2, realRoles, "linux-cuda");
const real = await getLimits(base + 2);
out.real = { qwen4: real.models?.["Qwen4-35B-A3B-GGUF"]?.context ?? 0, small: real.models?.["Qwen3-4B-Instruct-2507-GGUF"]?.context ?? 0 };
r2.kill();
// 2965-g4cx PARITY: for EVERY profile of the real role map, every chat-role
// model downloaded (Qwen3.6-35B-A3B-MTP too, which has no param_set), the
// router's /v1/limits and the static path agree per model and on the routed
// aliases' limit; and linux-cuda's alias says Qwen4's per-slot 131072.
const rm = JSON.parse(readFileSync(realRoles, "utf8"));
const CHAT = ["ROUTER", "DELEGATE", "FAST", "CODE", "THINK", "VISION"];
out.parity = {};
let port = base + 20;
for (const [name, p] of Object.entries(rm.profiles || {})) {
  const ids = [...new Set(CHAT.flatMap(r => p.roles?.[r] || []))];
  if (!ids.length) continue;
  MODELS = ids.map(model);
  const lc = cfg + "." + name;
  writeFileSync(lc + ".models", "");
  const rp = port++;
  const rr = await startRouter(base, rp, realRoles, name);
  const lv = await getLimits(rp);
  const lw = await runLimitsAll(rp, lc + ".live", name, realRoles, ids);
  rr.kill();
  const st = await runLimitsAll(port++ + 500, lc + ".static", name, realRoles, ids);
  out.parity[name] = { router: { top: lv.context, input: lv.input, output: lv.output,
      models: Object.fromEntries(ids.map(id => [id, lv.models?.[id]?.context ?? 0])) },
    live: lw, static: st };
}
const flat = Object.fromEntries(IDS.map(id => [id, { context: 65536, output: 8192 }]));
out.negative = overclaims(flat, WANT);
out.positive = overclaims(out.write.limits, WANT);
out.want = WANT;
console.log(JSON.stringify(out)); process.exit(0);
]==])

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs", ROOT .. "/images/default/lib-local-models.sh",
    ROOT .. "/images/default/local-models-roles.json", ABS, tostring(base) }, timeout_ms = 120000,
    -- 3066-gdk6: a gate exports TILLANDSIAS_* and CARGO_TARGET_DIR for its own product; the router must not see them.
    env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" } })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end

local function eq_all(got, field)
    local bad = {}
    for id, want in pairs(r.want) do
        local v = got[id]
        if field then v = (v or {})[field] end
        if v ~= want then bad[#bad + 1] = id .. "=" .. tostring(v) .. "(want " .. want .. ")" end
    end
    table.sort(bad)
    return #bad == 0, table.concat(bad, " ")
end
local function out_ok(limits)
    for id, l in pairs(limits) do
        local want = math.max(1024, math.min(16384, math.floor((r.want[id] or 0) / 4)))
        if l.output ~= want then return false, id .. " output " .. tostring(l.output) end
    end
    return true, ""
end

local ok1, why1 = eq_all(r.live)
arm("1 LIVE /v1/limits gives each model its per-sequence share (unified np 4/2, split np 4, np 1, no-param_set fallback)", ok1, why1)
local ok2, why2 = eq_all(r.write.limits, "context")
local ok2o, why2o = out_ok(r.write.limits)
arm("2 WRITE opencode_router_limits writes the per-model limits from the router's /v1/limits", ok2 and ok2o
    and r.write.note:find("opencode-limits:set", 1, true) ~= nil and r.write.note:find("static-profile", 1, true) == nil,
    why2 .. " " .. why2o .. " " .. r.write.note)
local ok3, why3 = eq_all(r.static.limits, "context")
arm("3 STATIC with the router down, the same limits from the role map's param_sets", ok3 and r.static.note:find("static-profile", 1, true) ~= nil,
    why3 .. " " .. r.static.note)
arm("4 REAL linux-cuda: Qwen4-35B-A3B 131072 (262144 unified, capped by kv_unified_per_slot 131072; 2935-w5e4), Qwen3-4B 32768",
    r.real.qwen4 == 131072 and r.real.small == 32768, json.encode(r.real))
-- 2965-g4cx arms.
local P = r.parity or {}
local cuda = P["linux-cuda"] or {}
local ca, cs = (cuda.live or {}).auto or {}, (cuda.static or {}).auto or {}
arm("7 ALIAS-CUDA linux-cuda with Qwen3.6-MTP (no param_set) downloaded: the routed alias gets Qwen4's per-slot 131072/114688/16384, live and static (was the 262144 pool)",
    (cuda.router or {}).top == 131072 and ca.context == 131072 and ca.input == 114688 and ca.output == 16384
    and cs.context == 131072 and cs.input == 114688 and cs.output == 16384
    and ((cuda.router or {}).models or {})["Qwen4-35B-A3B-GGUF"] == 131072,
    json.encode(cuda.router) .. " live=" .. json.encode(ca) .. " static=" .. json.encode(cs))
arm("8 NOTE the startup note names the per-slot context (live and static)",
    ((cuda.live or {}).note or ""):find("context 131072 per-slot", 1, true) ~= nil
    and ((cuda.static or {}).note or ""):find("context 131072 per-slot", 1, true) ~= nil
    and ((cuda.static or {}).note or ""):find("static-profile", 1, true) ~= nil,
    tostring((cuda.live or {}).note) .. " | " .. tostring((cuda.static or {}).note))
local bad, seen = {}, 0
for name, v in pairs(P) do
    seen = seen + 1
    local la, sa = (v.live or {}).auto or {}, (v.static or {}).auto or {}
    if (v.router or {}).top ~= la.context or la.context ~= sa.context or la.input ~= sa.input or la.output ~= sa.output then
        bad[#bad + 1] = name .. ":alias router=" .. tostring((v.router or {}).top) .. " live=" .. tostring(la.context) .. " static=" .. tostring(sa.context)
    end
    for id, c in pairs((v.router or {}).models or {}) do
        local lc, sc = ((v.live or {}).models or {})[id], ((v.static or {}).models or {})[id]
        -- 0 in both: below first_turn_tokens, not offered to OpenCode (the same drop in both paths).
        if lc ~= sc or (lc ~= 0 and c ~= lc) then bad[#bad + 1] = name .. ":" .. id .. " router=" .. tostring(c) .. " live=" .. tostring(lc) .. " static=" .. tostring(sc) end
    end
end
table.sort(bad)
local ws = P["windows-small"] or {}
arm("9 PARITY every profile: the static path equals the router's seqLimit per chat model and on the alias (windows-small 8192 included)",
    seen >= 5 and #bad == 0 and ((ws.static or {}).auto or {}).context == 8192 and (ws.router or {}).top == 8192,
    "profiles=" .. seen .. " " .. table.concat(bad, "; "))
local neg = table.concat(r.negative or {}, ",")
arm("5 NEGATIVE today's flat 65536 is caught for the models whose server holds less",
    -- 2935-w5e4: Main (unified 131072) now holds more than 65536, so it is not caught.
    neg:find("Small", 1, true) and neg:find("Split", 1, true) and not neg:find("Main", 1, true) and not neg:find("One", 1, true), neg)
arm("6 POSITIVE the written limits over-claim nothing", #(r.positive or {}) == 0, table.concat(r.positive or {}, ","))

if #failed > 0 then
    out.line("remedy: seqLimit()/limits() in images/default/opencode-router.mjs and opencode_router_limits in images/default/lib-local-models.sh must agree")
    verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1)
end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
