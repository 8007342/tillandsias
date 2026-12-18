-- @env PATH
-- inputs: images/inference/lemonade-lane.sh
-- @trace order:2941-5cc6, order:2935-w5e4, order:2875-3w9v, spec:inference-container
--
-- test-inference-lemonade-profile-reapply.lua — incident 2026-12-17 on macuahuitl
-- (linux-cuda): a failed cold load made lemond evict every model and retry; the
-- profile came back at the wrong ctx and without the embedder. The forge router only
-- detects that (FORGE-ROUTER-8: the forge never loads), so the inference lane's watch
-- (tillandsias_lemonade_reapply_tick in images/inference/lemonade-lane.sh) puts the
-- resident list back.
--
-- Behavioural: a stub Lemonade (node) on an OS-assigned localhost port records every
-- request; the lane is sourced by sh with a minimal env and its tick is run.
--   1 EVICT-ALL  nothing resident: embedder, classifier, primary are loaded IN THAT
--                ORDER, each at its ctx with its saved args (options re-saved first),
--                note:lane:profile-reapplied:<models>
--   2 WRONG-CTX  the primary at the wrong ctx: unloaded, then reloaded at its ctx;
--                nothing else is loaded
--   3 STRAY      a large non-profile model resident: unloaded before the first load
--   4 THROTTLE   loads keep failing, cap 2: two failed re-applies, then
--                note:lane:reapply-throttled and no load on the third tick
--   5 DISABLED   TILLANDSIAS_LANE_REAPPLY=0, and config/manual-residency: no request
--   6 CONTROL    the residency matches: no load, no unload
--   7 BUSY       a model still loading: the tick waits, no load
--   8 SMALL      a small non-profile model beside a matching profile is left alone
-- Red on linux-next before 2941-5cc6 (no tick exists).
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-lemonade-profile-reapply.lua
-- Verdict: ok:inference-lemonade-profile-reapply:<n> arms | violation:...

local NAME = "inference-lemonade-profile-reapply"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (the stub Lemonade is node)") end

local REL = "target/plan-scratch/" .. NAME .. "-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

fs.write(REL .. "/drive.mjs", [==[
import http from "node:http"; import { spawn } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
const [lane, dir, PATH] = process.argv.slice(2);
// The resident list under test: embedder, classifier, primary; the primary's args
// carry ' and " exactly as the real Qwen4 line does.
const WANT = [
  "Emb|8192|-b 2048 -ub 2048 --parallel 4 --kv-unified",
  "Cls|32768|-ub 512 -fa on --parallel 4",
  `Big|131072|--n-cpu-moe 36 --chat-template-kwargs '{"preserve_thinking":true}' --reasoning-budget-message "Budget exhausted; answer now."`].join("\n");
const CAT = [{ id: "Emb", size: 4.5 }, { id: "Cls", size: 2.5 }, { id: "Big", size: 21 },
  { id: "Stray", size: 20 }, { id: "Tiny", size: 0.6 }].map(m => ({ ...m, downloaded: true, recipe: "llamacpp" }));
const ld = (m, ctx, status = "ready") => ({ model_name: m, type: m === "Emb" ? "embedding" : "llm", status,
  recipe_options: { ctx_size: ctx, llamacpp_args: m === "Big" ? `--chat-template-kwargs '{"a":{"b":1}}'` : "" } });
const MATCH = () => [ld("Emb", 8192), ld("Cls", 32768), ld("Big", 131072)];
let S;
const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
  const json = (v, s = 200) => { res.writeHead(s, { "content-type": "application/json" }); res.end(JSON.stringify(v, null, 1)); };
  const u = req.url.replace(/^\/api\/v1/, ""); let b = {}; try { b = raw ? JSON.parse(raw) : {}; } catch { b = { bad: raw }; }
  S.calls.push({ m: req.method, u, b });
  if (u === "/health") return json({ status: "ok", max_models: { llm: 3, embedding: 1 }, all_models_loaded: S.loaded });
  if (u === "/models") return json({ object: "list", data: CAT });
  if (u === "/unload") { S.loaded = S.loaded.filter(l => l.model_name !== b.model_name); return json({ status: "success" }); }
  if (/^\/models\/[^/]+\/options$/.test(u)) return json({ status: "success" });
  if (u === "/load") {
    if (S.failLoads) return json({ error: { message: "llama-server failed to start" } }, 500);
    S.loaded = S.loaded.filter(l => l.model_name !== b.model_name).concat([ld(b.model_name, b.ctx_size)]);
    return json({ status: "success" });
  }
  json({ error: "unknown " + u }, 404); }); });
await new Promise(r => stub.listen(0, "localhost", r));
const port = stub.address().port;
const out = {};
let n = 0;
function scenario(name, loaded, o = {}) {
  n++; const d = `${dir}/s${n}`; mkdirSync(`${d}/root/config`, { recursive: true }); mkdirSync(`${d}/home`, { recursive: true });
  if (o.manualFile) writeFileSync(`${d}/root/config/manual-residency`, "");
  S = { loaded, calls: [], failLoads: !!o.failLoads };
  const env = { PATH, HOME: `${d}/home`, LANG: "C", LEMONADE_HOST: "localhost", LEMONADE_PORT: String(port),
    LEMONADE_ROOT: `${d}/root`, TILLANDSIAS_LANE_REAPPLY_STATE: `${d}/state`, TILLANDSIAS_LEMONADE_CUDA_RESIDENT: WANT,
    TILLANDSIAS_INFERENCE_TIER: "gpu-cuda", ...(o.env || {}) };
  const ticks = o.ticks || 1;
  const sh = `. "$1"; command -v tillandsias_lemonade_reapply_tick >/dev/null || { echo NO-TICK; exit 3; }
    i=0; while [ "$i" -lt ${ticks} ]; do tillandsias_lemonade_reapply_tick; echo "TICK $i"; i=$((i + 1)); done`;
  // Async spawn: the stub answers on this same event loop.
  return new Promise(resolve => {
    const p = spawn("sh", ["-c", sh, "sh", lane], { env, stdio: ["ignore", "pipe", "pipe"] });
    let log = ""; p.stdout.on("data", c => log += c); p.stderr.on("data", c => log += c);
    const t = setTimeout(() => p.kill("SIGKILL"), 60000);
    p.on("close", code => { clearTimeout(t); out[name] = { code, log, calls: S.calls }; resolve(); });
  });
}
await scenario("evict", []);
await scenario("wrongctx", [ld("Emb", 8192), ld("Cls", 32768), ld("Big", 32768)]);
await scenario("stray", [ld("Emb", 8192), ld("Cls", 32768), ld("Stray", 32768)]);
await scenario("throttle", [], { failLoads: true, ticks: 3, env: { TILLANDSIAS_LANE_REAPPLY_MAX: "2", TILLANDSIAS_LANE_REAPPLY_BACKOFF_S: "0" } });
await scenario("disabled", [], { env: { TILLANDSIAS_LANE_REAPPLY: "0" } });
await scenario("manual", [], { manualFile: true });
await scenario("control", MATCH());
await scenario("busy", [ld("Emb", 8192), ld("Cls", 32768, "loading")]);
await scenario("small", MATCH().concat([ld("Tiny", 4096)]));
stub.close();
writeFileSync(`${dir}/result.json`, JSON.stringify(out));
]==])

local r = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/inference/lemonade-lane.sh", ABS, env.get("PATH") or "" },
    timeout_ms = 600000 })
local okr, raw = pcall(fs.read, REL .. "/result.json")
local okj, R = pcall(json.parse, okr and raw or "")
if r.code ~= 0 or not okj or type(R) ~= "table" then
    proc.run({ argv = { "rm", "-rf", ABS } })
    verdict.could_not_run(NAME, "the stub driver did not finish: " .. tostring(r.stderr or ""):sub(1, 400))
end

local function ops(s, kind)
    local o = {}
    for _, c in ipairs(R[s].calls) do
        if c.u == "/load" or c.u == "/unload" then
            if not kind or c.u == kind then o[#o + 1] = c.u:sub(2) .. ":" .. tostring(c.b.model_name) end
        elseif kind == "any" then o[#o + 1] = c.u end
    end
    return table.concat(o, " ")
end
local function ticked(s) return text.contains(R[s].log, "TICK 0") end
local function load_of(s, m)
    for _, c in ipairs(R[s].calls) do if c.u == "/load" and c.b.model_name == m then return c.b end end
end
local function show(s) return ops(s) .. " | " .. R[s].log:sub(1, 500) end

-- 1 EVICT-ALL
local big = load_of("evict", "Big") or {}
local emb = load_of("evict", "Emb") or {}
local opts_first = false
for _, c in ipairs(R.evict.calls) do
    if c.u == "/models/Emb/options" then opts_first = true; break end
    if c.u == "/load" then break end
end
arm("1 EVICT-ALL embedder, classifier, primary loaded in order at their ctx with their saved args",
    ticked("evict") and ops("evict") == "load:Emb load:Cls load:Big"
    and big.ctx_size == 131072 and emb.ctx_size == 8192 and (load_of("evict", "Cls") or {}).ctx_size == 32768
    and big.llamacpp_args == [[--n-cpu-moe 36 --chat-template-kwargs '{"preserve_thinking":true}' --reasoning-budget-message "Budget exhausted; answer now."]]
    and opts_first and text.contains(R.evict.log, "note:lane:profile-reapplied:Emb,Cls,Big"), show("evict"))
-- 2 WRONG-CTX
arm("2 WRONG-CTX the primary at the wrong ctx is unloaded and reloaded at 131072, nothing else loaded",
    ticked("wrongctx") and ops("wrongctx") == "unload:Big load:Big" and (load_of("wrongctx", "Big") or {}).ctx_size == 131072,
    show("wrongctx"))
-- 3 STRAY
arm("3 STRAY the large non-profile model is unloaded before the primary is loaded",
    ticked("stray") and ops("stray") == "unload:Stray load:Big", show("stray"))
-- 4 THROTTLE
local nload = select(2, ops("throttle", "/load"):gsub("load:", ""))
arm("4 THROTTLE two failed re-applies, then note:lane:reapply-throttled and no third",
    text.contains(R.throttle.log, "TICK 2") and nload == 6
    and select(2, R.throttle.log:gsub("note:lane:reapply%-failed", "")) == 2
    and text.contains(R.throttle.log, "note:lane:reapply-throttled"), "loads=" .. nload .. " " .. show("throttle"))
-- 5 DISABLED
arm("5 DISABLED TILLANDSIAS_LANE_REAPPLY=0 and config/manual-residency send no request at all",
    ticked("disabled") and ticked("manual") and #R.disabled.calls == 0 and #R.manual.calls == 0,
    #R.disabled.calls .. "/" .. #R.manual.calls .. " " .. show("disabled"))
-- 6 CONTROL
arm("6 CONTROL a matching residency: no load, no unload, no catalogue read",
    ticked("control") and ops("control") == "" and not text.contains(ops("control", "any"), "/models"), show("control"))
-- 7 BUSY
arm("7 BUSY a model still loading: the tick waits", ticked("busy") and ops("busy") == "", show("busy"))
-- 8 SMALL
arm("8 SMALL a small non-profile model beside the profile is left alone", ticked("small") and ops("small") == "", show("small"))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
