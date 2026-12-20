-- @env PATH
-- @trace order:3020-2es6, order:3019-w9zn, order:3012-zenj, spec:inference-container
--
-- test-inference-lemonade-ondemand-options.lua — at preload the inference lane
-- saves options for every downloaded chat model it does not keep resident, so a
-- model loaded ON DEMAND (a request naming it) does not get lemond's global
-- defaults (ctx 32768, no -ngl), which on lenovinha's 8 GB card spilled a 14B and
-- a 4B to RAM (2026-12-20). Rules agreed with doris under 3012-zenj: fill only
-- missing fields, never lower or change a saved value; -ngl 99 only when the fit
-- (the lane's one rule, _tll_need_mib) plus headroom is known to fit the free
-- VRAM; no -ngl when the fit is unknown; once at preload, no timer.
--
-- A stub Lemonade (node, OS-assigned localhost port, no network) answers
-- /models, /system-info and /models/<m>/options; the REAL lane function runs
-- under sh with a minimal env.
--   1 FITS          free VRAM ample: the 14B gets ctx 32768 and -b 2048 -ub 2048 -ngl 99
--   2 TIGHT         free VRAM 6 GB: the 14B gets ctx 32768 and no llamacpp_args
--   3 UNKNOWN-FREE  free VRAM unknown: no -ngl for anyone (negative control)
--   4 UNKNOWN-SIZE  a chat model with no catalogue size gets no -ngl
--   5 KEPT          a model whose ctx and args someone saved gets no request
--   6 PARTIAL       a saved ctx 65536 with no args is sent back as 65536 (never lowered)
--   7 RESIDENT      a model on the resident list gets no request
--   8 NON-CHAT      an embedder gets no request
--   9 OFF           TILLANDSIAS_LANE_ONDEMAND_OPTIONS=0 sends nothing
--  12 DARK-DEFAULT  unset sends nothing: off until the operator turns it on
--  10 WIRED         provision runs it once, after the residency, before the watch
--  11 ONE-RULE      the fit guard and this step both call _tll_need_mib
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-lemonade-ondemand-options.lua
-- Verdict: ok:inference-lemonade-ondemand-options:<n> arms | violation:...:<n>-failed

local NAME = "inference-lemonade-ondemand-options"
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
import { mkdirSync } from "node:fs";
const [lane, dir, PATH] = process.argv.slice(2);
const chat = ["chat", "tool-calling"];
const CAT = [
  { id: "Qwen3-14B-GGUF", size: 7.96, labels: chat, recipe_options: {} },
  { id: "Theirs-GGUF", size: 2.0, labels: chat, recipe_options: { ctx_size: 16384, llamacpp_args: "-ngl 20" } },
  { id: "Partial-GGUF", size: 2.0, labels: chat, recipe_options: { ctx_size: 65536 } },
  { id: "NoSize-GGUF", labels: chat, recipe_options: {} },
  { id: "Resident-GGUF", size: 2.0, labels: chat, recipe_options: {} },
  { id: "Qwen3-Embedding-0.6B-GGUF", size: 0.6, labels: ["embeddings"], recipe_options: {} },
  { id: "NotDownloaded-GGUF", size: 2.0, labels: chat, recipe_options: {}, downloaded: false },
].map(m => ({ downloaded: true, recipe: "llamacpp", ...m }));
let S;
const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {
  const json = (v, s = 200) => { res.writeHead(s, { "content-type": "application/json" }); res.end(JSON.stringify(v, null, 1)); };
  const u = req.url.replace(/^\/api\/v1/, ""); let b = {}; try { b = raw ? JSON.parse(raw) : {}; } catch { b = { bad: raw }; }
  S.calls.push({ m: req.method, u, b });
  if (u === "/system-info") return json(S.sysinfo);
  if (u === "/models") return json({ object: "list", data: CAT });
  if (/^\/models\/[^/]+\/options$/.test(u)) return json({ status: "success" });
  json({ error: "unknown " + u }, 404); }); });
await new Promise(r => stub.listen(0, "localhost", r));
const port = stub.address().port;
const out = {};
let n = 0;
function scenario(name, o = {}) {
  n++; const d = `${dir}/s${n}`; mkdirSync(`${d}/home`, { recursive: true });
  S = { calls: [], sysinfo: o.freeGb === null ? {} : { devices: { gpu: { free_vram_gb: o.freeGb ?? 200 } } } };
  const env = { PATH, HOME: `${d}/home`, LANG: "C", LEMONADE_HOST: "localhost", LEMONADE_PORT: String(port),
    TILLANDSIAS_LANE_REAPPLY_STATE: `${d}/state`, TILLANDSIAS_INFERENCE_TIER: "gpu-cuda",
    TILLANDSIAS_LEMONADE_CUDA_RESIDENT: "Resident-GGUF|32768|-ngl 99",
    TILLANDSIAS_LANE_NVIDIA_SMI: "false", TILLANDSIAS_LANE_ONDEMAND_OPTIONS: "1", ...(o.env || {}) };
  for (const k of Object.keys(env)) if (env[k] === undefined) delete env[k];
  const sh = `. "$1"; command -v tillandsias_lemonade_ondemand_options >/dev/null || { echo NO-FUNCTION; exit 3; }
    tillandsias_lemonade_ondemand_options; echo DONE`;
  return new Promise(resolve => {
    const p = spawn("sh", ["-c", sh, "sh", lane], { env, stdio: ["ignore", "pipe", "pipe"] });
    let log = ""; p.stdout.on("data", c => log += c); p.stderr.on("data", c => log += c);
    const t = setTimeout(() => p.kill("SIGKILL"), 60000);
    p.on("close", code => { clearTimeout(t); out[name] = { code, log, calls: S.calls }; resolve(); });
  });
}
await scenario("fits");
await scenario("tight", { freeGb: 6 });
await scenario("unknownfree", { freeGb: null });
await scenario("off", { env: { TILLANDSIAS_LANE_ONDEMAND_OPTIONS: "0" } });
await scenario("unset", { env: { TILLANDSIAS_LANE_ONDEMAND_OPTIONS: undefined } });
stub.close();
process.stdout.write(JSON.stringify(out));
]==])

local r = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/inference/lemonade-lane.sh", ABS, env.get("PATH") or "" },
    timeout_ms = 300000 })
local ok, R = pcall(json.parse, r.stdout or "")
if not ok or type(R) ~= "table" then
    proc.run({ argv = { "rm", "-rf", ABS } })
    verdict.could_not_run(NAME, "the stub driver gave no result: " .. tostring(r.stderr):sub(1, 400))
end

-- The options body each model got in scenario s (nil = no request).
local function sent(s, m)
    for _, c in ipairs((R[s] or {}).calls or {}) do
        if c.u == "/models/" .. m .. "/options" then return c.b end
    end
    return nil
end
local function show(s) return ((R[s] or {}).log or ""):sub(1, 600) end
local function args(b) return b and b.llamacpp_args end

local big = sent("fits", "Qwen3-14B-GGUF")
arm("1 FITS ample free VRAM: the 14B gets ctx 32768 and -b 2048 -ub 2048 -ngl 99",
    big ~= nil and big.ctx_size == 32768 and args(big) == "-b 2048 -ub 2048 -ngl 99", show("fits"))
local tight = sent("tight", "Qwen3-14B-GGUF")
arm("2 TIGHT 6 GB free: the 14B gets ctx 32768 and no llamacpp_args",
    tight ~= nil and tight.ctx_size == 32768 and args(tight) == nil, show("tight"))
local anyngl = false
for _, c in ipairs((R.unknownfree or {}).calls or {}) do
    if c.b and type(c.b.llamacpp_args) == "string" and c.b.llamacpp_args:find("-ngl", 1, true) then anyngl = true end
end
arm("3 UNKNOWN-FREE free VRAM unknown: no request carries -ngl",
    sent("unknownfree", "Qwen3-14B-GGUF") ~= nil and not anyngl, show("unknownfree"))
local ns = sent("fits", "NoSize-GGUF")
arm("4 UNKNOWN-SIZE a chat model with no size gets ctx 32768 and no -ngl",
    ns ~= nil and ns.ctx_size == 32768 and args(ns) == nil, show("fits"))
arm("5 KEPT a model whose ctx and args someone saved gets no request",
    sent("fits", "Theirs-GGUF") == nil and text.contains(R.fits.log, "ondemand-options:Theirs-GGUF:kept"), show("fits"))
local part = sent("fits", "Partial-GGUF")
arm("6 PARTIAL a saved ctx 65536 is sent back unchanged (never lowered), -ngl added as it fits",
    part ~= nil and part.ctx_size == 65536 and args(part) == "-b 2048 -ub 2048 -ngl 99", show("fits"))
arm("7 RESIDENT a model on the resident list gets no request", sent("fits", "Resident-GGUF") == nil, show("fits"))
arm("8 NON-CHAT an embedder and a model not downloaded get no request",
    sent("fits", "Qwen3-Embedding-0.6B-GGUF") == nil and sent("fits", "NotDownloaded-GGUF") == nil, show("fits"))
local offcalls = 0
for _, c in ipairs((R.off or {}).calls or {}) do if c.u:find("/options", 1, true) or c.u == "/models" then offcalls = offcalls + 1 end end
arm("9 OFF TILLANDSIAS_LANE_ONDEMAND_OPTIONS=0 sends nothing", offcalls == 0 and text.contains(R.off.log, "DONE"), show("off"))
local unsetcalls = 0
for _, c in ipairs((R.unset or {}).calls or {}) do if c.u:find("/options", 1, true) or c.u == "/models" then unsetcalls = unsetcalls + 1 end end
arm("12 DARK-DEFAULT with the flag unset nothing is sent (dark landing: off until the operator turns it on)",
    unsetcalls == 0 and text.contains(R.unset.log, "DONE"), show("unset"))

local lane = fs.read("images/inference/lemonade-lane.sh")
local res_at = lane:find("\n        tillandsias_lemonade_cuda_residency\n", 1, true)
local od_at = lane:find("\n        tillandsias_lemonade_ondemand_options\n", 1, true)
local watch_at = lane:find("\n        tillandsias_lemonade_reapply_watch\n", 1, true)
arm("10 WIRED provision runs it once, after the residency and before the watch",
    res_at ~= nil and od_at ~= nil and watch_at ~= nil and res_at < od_at and od_at < watch_at,
    tostring(res_at) .. " " .. tostring(od_at) .. " " .. tostring(watch_at))
local guard = lane:match("\n_tll_fit_filter%(%) {(.-)\n}\n") or ""
local step = lane:match("\ntillandsias_lemonade_ondemand_options%(%) {(.-)\n}\n") or ""
arm("11 ONE-RULE the fit guard and this step both call _tll_need_mib, and the guard no longer inlines the formula",
    guard:find("_tll_need_mib", 1, true) ~= nil and step:find("_tll_need_mib", 1, true) ~= nil
        and guard:find("g * 1024 * 1.1", 1, true) == nil, "guard/step")

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
