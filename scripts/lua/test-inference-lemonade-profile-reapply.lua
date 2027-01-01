#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- inputs: images/inference/lemonade-lane.sh
-- @trace order:2941-5cc6, order:2944-w9ms, order:2935-w5e4, order:2875-3w9v, spec:inference-container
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
--   9 NGL        (2944-w9ms) the lane's linux-cuda Qwen4 line renders -ngl 99 beside
--                --n-cpu-moe 36, and every resident line carries -ngl 99
--  10 SAME-ARGS  with the real resident list, the preload's saved options and the
--                re-apply's /load send the same args per model (-lv 4 on both when TILLANDSIAS_LANE_LOAD_VERBOSITY=4)
--  11 OFFLOAD    a fixture lemond log: "offloaded 41/41" gives note:lane:offload:<m>:41/41
--                only; "offloaded 30/41" on a -ngl 99 line gives offload-partial; on a
--                line without -ngl 99 it gives the plain note only; no log line gives
--                offload-unknown
--  13 VERBOSITY-OFF TILLANDSIAS_LANE_LOAD_VERBOSITY empty (default): no -lv sent, one
--                offload-unknown:verbosity-off per load
--  12 CONTROL    no profile other than linux-cuda declares ngl or mmproj_offload, so
--                their rendered args are unchanged
-- 2950-sviz (macuahuitl 2026-12-18: the watch died under the entrypoint's set -e on
-- the first drift; the 4B was never restored; and the profile did not fit 24 GB):
--  14 SET-E      the WATCH under set -e, fresh state dir, the classifier missing: it
--                is re-loaded (profile-reapplied) and a second tick still runs
--  15 HELPER-FAIL under set -e, /models answers 500: the watch survives two ticks
--  16 EXIT-LOG   a watch that exits logs note:lane:reapply-watch-exited:<rc>
--  17 WONT-FIT   free VRAM too small beside residents: no load, one
--                note:lane:reapply-wont-fit:<m>:<need>/<free> over two ticks
--  18 FITS       enough free VRAM: the missing model is loaded
--  19 JSON       args with " ' \ and a tab reach lemond unchanged through a JSON
--                parser, in the preload's options and in the re-apply's /load
-- Red on linux-next before 2941-5cc6 (no tick exists); 9-11 red before 2944-w9ms;
-- 9 (classifier -ngl 0) and 14-18 red before 2950-sviz.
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
import { mkdirSync, writeFileSync, appendFileSync } from "node:fs";
const [lane, dir, PATH] = process.argv.slice(2);
// The resident list under test: embedder, classifier, primary; the primary's args
// carry ' and " exactly as the real Qwen4 line does.
const WANT = [
  "Emb|8192|-b 2048 -ub 2048 --parallel 4 --kv-unified",
  "Cls|32768|-ub 512 -fa on --parallel 4",
  `Big|131072|--n-cpu-moe 36 --chat-template-kwargs '{"preserve_thinking":true}' --reasoning-budget-message "Budget exhausted; answer now."`].join("\n");
const CAT = [{ id: "Emb", size: 4.5 }, { id: "Cls", size: 2.5 }, { id: "Big", size: 21 },
  { id: "Qwen3-Embedding-4B-GGUF", size: 4.5 }, { id: "Qwen3-4B-Instruct-2507-GGUF", size: 2.5 }, { id: "Qwen4-35B-A3B-GGUF", size: 21 },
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
  if (u === "/system-info") return json(S.sysinfo);
  if (u === "/models") return S.failModels ? json({ error: "boom" }, 500) : json({ object: "list", data: CAT });
  if (u === "/unload") { S.loaded = S.loaded.filter(l => l.model_name !== b.model_name); return json({ status: "success" }); }
  if (/^\/models\/[^/]+\/options$/.test(u)) return json({ status: "success" });
  if (u === "/load") {
    if (S.failLoads) return json({ error: { message: "llama-server failed to start" } }, 500);
    S.loaded = S.loaded.filter(l => l.model_name !== b.model_name).concat([ld(b.model_name, b.ctx_size)]);
    // 2944-w9ms: what llama-server prints while it loads, as lemond inherits it.
    const nm = S.offload[b.model_name];
    if (nm) appendFileSync(S.log, `llama_model_load: tensors\nload_tensors: offloaded ${nm} layers to GPU\nload_tensors: CUDA0 model buffer size = 1.0 MiB\n`);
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
  S = { loaded, calls: [], failLoads: !!o.failLoads, failModels: !!o.failModels, offload: o.offload || {}, log: `${d}/lemond.log`,
    sysinfo: { devices: { gpu: { free_vram_gb: o.freeGb ?? 200 }, cpu: { free_ram_gb: 200 } } } };
  writeFileSync(S.log, "lemond starting\n");
  const env = { PATH, HOME: `${d}/home`, LANG: "C", LEMONADE_HOST: "localhost", LEMONADE_PORT: String(port),
    LEMONADE_ROOT: `${d}/root`, TILLANDSIAS_LANE_REAPPLY_STATE: `${d}/state`,
    TILLANDSIAS_LANE_LEMOND_LOG: S.log, TILLANDSIAS_INFERENCE_TIER: "gpu-cuda", TILLANDSIAS_LANE_CUDA_TOTAL_MIB: "24564", ...(o.env || {}) };
  if (!o.realList) env.TILLANDSIAS_LEMONADE_CUDA_RESIDENT = o.want ?? WANT;
  const ticks = o.ticks || 1;
  const fn = o.preload ? "tillandsias_lemonade_cuda_residency" : "tillandsias_lemonade_reapply_tick";
  // 2950-sviz: o.watch runs the long-lived watch under set -e, as entrypoint.sh does.
  const sh = o.watch ? `set -e; . "$1"; ${o.pre || ""}
    TILLANDSIAS_LANE_REAPPLY_INTERVAL_S=0 TILLANDSIAS_LANE_REAPPLY_TICKS=${ticks}
    export TILLANDSIAS_LANE_REAPPLY_INTERVAL_S TILLANDSIAS_LANE_REAPPLY_TICKS
    tillandsias_lemonade_reapply_watch; echo "WATCH-RETURNED"`
    : `. "$1"; command -v ${fn} >/dev/null || { echo NO-TICK; exit 3; }
    i=0; while [ "$i" -lt ${ticks} ]; do ${fn}; echo "TICK $i"; i=$((i + 1)); done`;
  // Async spawn: the stub answers on this same event loop.
  return new Promise(resolve => {
    const p = spawn("sh", ["-c", sh, "sh", lane], { env, stdio: ["ignore", "pipe", "pipe"] });
    let log = ""; p.stdout.on("data", c => log += c); p.stderr.on("data", c => log += c);
    const t = setTimeout(() => p.kill("SIGKILL"), o.watch ? 20000 : 60000);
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
// 2944-w9ms: the real resident list, through the preload and the re-apply.
const REAL = { "Qwen3-Embedding-4B-GGUF": "37/37", "Qwen3-4B-Instruct-2507-GGUF": "41/41", "Qwen4-35B-A3B-GGUF": "30/41" };
const V4 = { TILLANDSIAS_LANE_LOAD_VERBOSITY: "4" };
await scenario("preload", [], { realList: true, preload: true, offload: REAL, env: V4 });
await scenario("reapply", [], { realList: true, offload: REAL, env: V4 });
// Default (verbosity off): no -lv sent, one verbosity-off note per load, log not read.
await scenario("vdefault", [], { realList: true, offload: REAL });
// Cls has no -ngl 99: a short count is reported, not called partial. Big prints no line.
// 2940-tey7: an 8 GB card, and a card nvidia-smi cannot read, take the small list.
await scenario("smallcard", [], { realList: true, preload: true, env: { TILLANDSIAS_LANE_CUDA_TOTAL_MIB: "8192" } });
await scenario("unknowncard", [], { realList: true, preload: true, env: { TILLANDSIAS_LANE_CUDA_TOTAL_MIB: "" } });
await scenario("nopin", [], { offload: { Emb: "37/37", Cls: "30/41" }, env: V4 });
// 2950-sviz
const NOCLS = () => [ld("Emb", 8192), ld("Big", 131072)];
await scenario("sete", NOCLS(), { watch: true, ticks: 2 });
await scenario("helperfail", NOCLS(), { watch: true, ticks: 2, failModels: true });
await scenario("exitlog", NOCLS(), { watch: true, ticks: 5, pre: "tillandsias_lemonade_reapply_tick() { exit 7; }" });
await scenario("wontfit", NOCLS(), { ticks: 2, freeGb: 4 });
await scenario("fits", NOCLS(), { freeGb: 16 });
const JARGS = `-ub 512 --chat-template-kwargs '{"enable_thinking":false}' --x "a\\b\\\"c" --t "x\ty"`;
const JWANT = `Cls|32768|${JARGS}`;
await scenario("jsonpre", [], { want: JWANT, preload: true });
await scenario("jsonre", [ld("Emb", 8192)], { want: JWANT });
out.jargs = JARGS;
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
arm("1 EVICT-ALL embedder, classifier, primary loaded in order at their ctx with their saved args (no -lv by default, 2944-w9ms)",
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

-- 9 NGL
local LANE = fs.read("images/inference/lemonade-lane.sh")
local body = LANE:match("RESIDENT_DEFAULT=%$%(cat <<'RESIDENT'\n(.-)\nRESIDENT\n") or ""
local q4 = body:match("Qwen4%-35B%-A3B%-GGUF|%d+|([^\n]*)") or ""
local nres = 0
for _ in body:gmatch("[^\n]+") do nres = nres + 1 end
local cls = body:match("Qwen3%-4B%-Instruct%-2507%-GGUF|(%d+|[^\n]*)") or ""
local embl = body:match("Qwen3%-Embedding%-4B%-GGUF|%d+|([^\n]*)") or ""
arm("9 NGL Qwen4 renders -ngl 99 with --n-cpu-moe 36, the embedder -ngl 99, the classifier -ngl 0 at ctx 32768 (2950-sviz)",
    (" " .. q4 .. " "):find(" %-ngl 99 ") ~= nil and (" " .. q4 .. " "):find(" %-%-n%-cpu%-moe 36 ") ~= nil
    and (" " .. embl .. " "):find(" %-ngl 99 ") ~= nil
    and cls:match("^32768|") ~= nil and (" " .. cls .. " "):find(" %-ngl 0 ") ~= nil and nres == 3, cls .. " || " .. q4)
-- 10 SAME-ARGS
local function sent(s, path_of)
    local t = {}
    for _, c in ipairs(R[s].calls) do
        local m = path_of(c)
        if m and c.b.llamacpp_args then t[m] = c.b.llamacpp_args end
    end
    return t
end
local pre = sent("preload", function(c) return c.u:match("^/models/([^/]+)/options$") end)
local rea = sent("reapply", function(c) return c.u == "/load" and c.b.model_name or nil end)
local same, nsame, why = true, 0, ""
for _, line in ipairs({ "Qwen3-Embedding-4B-GGUF", "Qwen3-4B-Instruct-2507-GGUF", "Qwen4-35B-A3B-GGUF" }) do
    if not pre[line] or pre[line] ~= rea[line] then same = false; why = why .. line .. ": " .. tostring(pre[line]) .. " vs " .. tostring(rea[line]) .. "; " end
    nsame = nsame + 1
end
local qa = rea["Qwen4-35B-A3B-GGUF"] or ""
arm("10 SAME-ARGS the preload's saved options and the re-apply's /load send the same args for all three, Qwen4's with -ngl 99 --n-cpu-moe 36 -lv 4",
    same and nsame == 3 and text.contains(qa, "-ngl 99 --n-cpu-moe 36") and qa:sub(-6) == " -lv 4", why .. qa)
-- 11 OFFLOAD
local function has(s, n) return text.contains(R[s].log, n) end
arm("11 OFFLOAD 41/41 gives the note only; 30/41 under -ngl 99 gives offload-partial; without -ngl 99 the plain note; no line gives offload-unknown",
    has("preload", "note:lane:offload:Qwen3-4B-Instruct-2507-GGUF:41/41")
    and not has("preload", "offload-partial:Qwen3-4B-Instruct-2507-GGUF")
    and has("preload", "note:lane:offload:Qwen4-35B-A3B-GGUF:30/41")
    and has("preload", "note:lane:offload-partial:Qwen4-35B-A3B-GGUF:30/41")
    and has("reapply", "note:lane:offload:Qwen3-Embedding-4B-GGUF:37/37")
    and has("reapply", "note:lane:offload-partial:Qwen4-35B-A3B-GGUF:30/41")
    and has("nopin", "note:lane:offload:Cls:30/41") and not has("nopin", "offload-partial")
    and has("nopin", "note:lane:offload-unknown:Big:no-offload-line"),
    R.preload.log:sub(1, 600) .. " || " .. R.nopin.log:sub(1, 400))
-- 13 VERBOSITY-OFF
local vd = R.vdefault
local nlv, noff = 0, select(2, vd.log:gsub("note:lane:offload%-unknown:[^:]+:verbosity%-off", ""))
for _, c in ipairs(vd.calls) do if c.b.llamacpp_args and text.contains(c.b.llamacpp_args, "-lv") then nlv = nlv + 1 end end
arm("13 VERBOSITY-OFF by default no load sends -lv, each of the 3 loads logs offload-unknown:verbosity-off once, and no offload note is read",
    nlv == 0 and noff == 3 and not text.contains(vd.log, "note:lane:offload:"), "lv=" .. nlv .. " off=" .. noff .. " " .. vd.log:sub(1, 400))
-- 12 CONTROL
local roles = json.parse(fs.read("images/default/local-models-roles.json"))
local leak = {}
for pname, p in pairs(roles.profiles or {}) do
    if pname ~= "linux-cuda" and pname ~= "linux-cuda-small" then
        for _, f in pairs(p.param_sets or {}) do
            if f.ngl ~= nil or f.mmproj_offload ~= nil then leak[#leak + 1] = pname end
        end
        for m, a in pairs(p.llamacpp_args or {}) do
            if (" " .. a .. " "):find(" %-ngl ") or a:find("mmproj%-offload") then leak[#leak + 1] = pname .. ":" .. m end
        end
    end
end
arm("12 CONTROL no profile other than linux-cuda and linux-cuda-small declares ngl or mmproj_offload", #leak == 0, table.concat(leak, ","))

-- 2940-tey7 arms
local function small_ok(s)
    local m = load_of(s, "Qwen3.5-4B-MTP-GGUF")
    return ops(s) == "load:Qwen3-Embedding-0.6B-GGUF load:Qwen3.5-4B-MTP-GGUF"
        and m ~= nil and text.contains(R[s].log, "Qwen3.5-4B-MTP-GGUF (ctx 131072)")
end
arm("20 SMALL-CARD an 8 GB card preloads the 0.6B embedder and ONE chat model, Qwen3.5-4B-MTP at 131072", small_ok("smallcard"), show("smallcard"))
arm("21 UNKNOWN-CARD a card of unknown size takes the small list too", small_ok("unknowncard"), show("unknowncard"))
arm("22 LARGE-CARD control: a 24 GB card keeps linux-cuda's list", ops("preload"):find("Qwen4%-35B%-A3B%-GGUF") ~= nil, show("preload"))
-- 2950-sviz arms
local function count(s, u) local k = 0; for _, c in ipairs(R[s].calls) do if c.u == u then k = k + 1 end end; return k end
arm("14 SET-E the watch under set -e with a fresh state dir re-loads the missing classifier and runs a second tick",
    ops("sete") == "load:Cls" and text.contains(R.sete.log, "note:lane:profile-reapplied:Cls")
    and count("sete", "/health") >= 2 and text.contains(R.sete.log, "WATCH-RETURNED"), show("sete"))
arm("15 HELPER-FAIL under set -e a failing /models does not kill the watch: two ticks, no load",
    ops("helperfail") == "" and count("helperfail", "/models") == 2 and text.contains(R.helperfail.log, "WATCH-RETURNED"),
    show("helperfail"))
arm("16 EXIT-LOG a watch that exits logs note:lane:reapply-watch-exited:<rc>",
    text.contains(R.exitlog.log, "note:lane:reapply-watch-exited:7")
    and text.contains(R.sete.log, "note:lane:reapply-watch-exited:0"), R.exitlog.log:sub(1, 300))
local nwf = select(2, R.wontfit.log:gsub("note:lane:reapply%-wont%-fit:Cls:", ""))
arm("17 WONT-FIT free VRAM too small beside residents: no load, one reapply-wont-fit note over two ticks",
    ops("wontfit") == "" and nwf == 1 and text.contains(R.wontfit.log, "note:lane:reapply-wont-fit:Cls:7424/4096"),
    "notes=" .. nwf .. " " .. show("wontfit"))
arm("18 FITS enough free VRAM: the missing classifier is loaded", ops("fits") == "load:Cls"
    and not text.contains(R.fits.log, "wont-fit"), show("fits"))
local jpre = sent("jsonpre", function(c) return c.u:match("^/models/([^/]+)/options$") end)
local jre = load_of("jsonre", "Cls") or {}
arm("19 JSON args with quotes, backslashes and a tab round-trip through a JSON parser (preload options and re-apply /load)",
    R.jargs ~= nil and jpre.Cls == R.jargs and jre.llamacpp_args == R.jargs,
    tostring(R.jargs) .. " | " .. tostring(jpre.Cls) .. " | " .. tostring(jre.llamacpp_args))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
