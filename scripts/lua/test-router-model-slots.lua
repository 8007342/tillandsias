#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2753-q6mt, order:2753-ndx6, spec:inference-policy-router
--
-- test-router-model-slots.lua — the forge router lets as many answers run on a
-- model as the role map gives it slots, and still selects and loads one turn at
-- a time. A model's slots are the --parallel / -np of its llamacpp_args in the
-- profile; a model without an entry, or on the fat list, has one.
-- Arms (live, against a stub Lemonade that counts what overlaps):
--   1 OVERLAP   4 turns on a resident 4-slot model: 4 answers run at once
--   2 ONE       3 turns on a resident model with no entry: one at a time, all served
--   3 FAT       a fat model with a --parallel entry still runs one at a time
--   4 SELECT    during 1, 2 and 3 no two /models or /health reads overlap, and
--               there were reads to overlap
--   5 LOAD      4 turns on a COLD 4-slot model: one request loads it, the other
--               three are sent only after it is loaded
--   6 TWOLOADS  turns on two different cold models: the loads never overlap
--   7 ABORT     a turn whose client leaves while it waits for a slot gives its
--               place up, and the next turn is served
--   8 DEPTH     2918-gnyp: each router.decision says how many turns still wait
--               for the model when its own finished: three turns on a one-slot
--               model say 1, 0, 0; four on a four-slot model all say 0
--   9 LEAVES    3010-7cev: a client that leaves while the model is still silent
--               ends the request to Lemonade at once, so the GPU is freed, and
--               the next turn on that one-slot model is served
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-model-slots.lua
-- Verdict: ok:router-model-slots:<n> arms | violation:router-model-slots:<n>-failed

local NAME = "router-model-slots"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local fixture = require("common.fixture")

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local ROUTER = "images/default/opencode-router.mjs"
local okr, src = pcall(fs.read, ROUTER)
if not okr or not src or src == "" then verdict.could_not_run(NAME, ROUTER .. " unreadable") end
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (every arm is live)") end

local REL = "target/plan-scratch/router-model-slots-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local FOUR, ONE, FAT, COLD2 = "Four-Slot-GGUF", "One-Slot-GGUF", "Fat-GGUF", "Cold-Two-GGUF"
fs.write(REL .. "/roles.json", json.encode({ profiles = { windows = { max_resident = 5,
    fat = { FAT }, llamacpp_args = { [FOUR] = "--parallel 4 --kv-unified", [FAT] = "-np 4" },
    roles = { CODE = { FOUR }, FAST = { ONE }, THINK = { FAT }, DELEGATE = { COLD2 } } } } }))

-- One node driver holds the stub, starts the router and runs every case, so
-- overlap is measured in one process. Prints one JSON line of results.
fs.write(REL .. "/drive.mjs", table.concat({
    'import http from "node:http";',
    'import { spawn } from "node:child_process";',
    'import { readFileSync, writeFileSync } from "node:fs";',
    'const [router, roles, basePort] = process.argv.slice(2);',
    'const ALL = ["' .. FOUR .. '", "' .. ONE .. '", "' .. FAT .. '", "' .. COLD2 .. '"];',
    'const wait = ms => new Promise(r => setTimeout(r, ms));',
    'const text = [], json = (res, c, v) => { res.writeHead(c, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };',
    'let leftAt = 0, warm, reads, maxReads, nReads, run, maxRun, loads, maxLoads, nLoads, served;',
    'const reset = w => { warm = new Set(["Always-Loaded-GGUF", ...w]); reads = maxReads = nReads = 0; run = {}; maxRun = {}; loads = maxLoads = nLoads = 0; served = []; };',
    'reset([]);',
    'const stub = http.createServer((req, res) => {',
    '  let raw = ""; req.on("data", c => raw += c); req.on("end", async () => {',
    '    if (req.method === "GET") {',
    '      reads++; nReads++; maxReads = Math.max(maxReads, reads); await wait(40); reads--;',
    '      if (req.url.endsWith("/models")) return json(res, 200, { data: ALL.map(id => ({ id, downloaded: true, labels: ["chat", "tool-calling"], recipe: "llamacpp", size: 2, context_length: 65536 })) });',
    '      return json(res, 200, { status: "ok", max_models: { llm: 5 }, all_models_loaded: [...warm].map(id => ({ model_name: id, type: "llm", status: "ready" })) });',
    '    }',
    '    const b = JSON.parse(raw);',
    '    run[b.model] = (run[b.model] || 0) + 1; maxRun[b.model] = Math.max(maxRun[b.model] || 0, run[b.model]);',
    '    served.push(b.messages[0].content);',
    '    if (b.messages[0].content === "silent") { res.on("close", () => { leftAt = Date.now(); run[b.model]--; }); return; }',
    '    if (!warm.has(b.model)) { loads++; nLoads++; maxLoads = Math.max(maxLoads, loads); await wait(400); warm.add(b.model); loads--; }',
    '    await wait(600); run[b.model]--;',
    '    json(res, 200, { model: b.model, choices: [{ message: { role: "assistant", content: "SERVED" } }] });',
    '  });',
    '});',
    'await new Promise(r => stub.listen(Number(basePort), "127.0.0.1", r));',
    'const rp = Number(basePort) + 1;',
    'const env = { ...process.env, OPENCODE_ROUTER_PORT: String(rp), TILLANDSIAS_LEMONADE_URL: `http://127.0.0.1:${basePort}/api/v1`,',
    '  OPENCODE_ROUTER_HOST_PROFILE: "windows", OPENCODE_ROUTER_BACKOFF_UNIT_MS: "20", OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_CLOUD_FILE: roles + ".none", OPENCODE_ROUTER_METRICS_SOCKET: "", OPENCODE_ROUTER_DECISION_FILE: roles + ".dec" };',
    'const depths = async n => { for (let i = 0; i < 50; i++) { let d = []; try { d = readFileSync(roles + ".dec", "utf8").trim().split("\\n").map(l => JSON.parse(l)); } catch {} if (d.length >= n) { writeFileSync(roles + ".dec", ""); return d.map(x => x.queue_depth ?? null); } await wait(50); } return []; };',
    'for (const k of Object.keys(env)) if (/^https?_proxy$/i.test(k)) delete env[k];',
    'const r = spawn(process.execPath, [router], { env, stdio: "ignore" });',
    'const at = `http://localhost:${rp}`;',
    'for (let i = 0; i < 80; i++) { try { if ((await fetch(at + "/health")).ok) break; } catch {} await wait(100); }',
    'const turn = async (model, name, signal, stream) => { try { const t = AbortSignal.timeout(8000); const x = await fetch(at + "/v1/chat/completions", { method: "POST", signal: signal ? AbortSignal.any([signal, t]) : t, headers: { "content-type": "application/json" },',
    '  body: JSON.stringify({ model, stream, messages: [{ role: "user", content: name }] }) }); return (await x.text()).includes("SERVED"); } catch { return false; } };',
    'const snap = ok => ({ ok: ok.filter(Boolean).length, maxRun, maxReads, nReads, nLoads, maxLoads, served });',
    'const out = {};',
    'reset(ALL); out.overlap = snap(await Promise.all(["a", "b", "c", "d"].map(n => turn("code", n)))); out.overlap.depths = await depths(4);',
    'reset(ALL); out.one = snap(await Promise.all(["a", "b", "c"].map(n => turn("fast", n)))); out.one.depths = await depths(3);',
    'reset(ALL); out.fat = snap(await Promise.all(["a", "b"].map(n => turn("think", n))));',
    'reset([]); out.load = snap(await Promise.all(["a", "b", "c", "d"].map(n => turn("code", n))));',
    'reset([]); out.two = snap(await Promise.all([turn("code", "a"), turn("delegate", "b")]));',
    'reset(ALL); { const first = turn("fast", "first"); await wait(350); const c = new AbortController(); const gone = turn("fast", "gone", c.signal);',
    '  await wait(150); c.abort(); const last = turn("fast", "last"); out.abort = snap([await first, await gone, await last]); }',
    'out.leaves = []; for (const stream of [false, true]) { reset(ALL); leftAt = 0; const c = new AbortController(); const gone = turn("fast", "silent", c.signal, stream);',
    '  for (let i = 0; i < 100 && !served.length; i++) await wait(50); const asked = served.length; const cut = Date.now(); c.abort(); await gone;',
    '  for (let i = 0; i < 60 && !leftAt; i++) await wait(50); out.leaves.push({ asked, ms: leftAt ? leftAt - cut : -1, next: await turn("fast", "next") }); }',
    'console.log(JSON.stringify(out)); r.kill(); stub.close(); process.exit(0);',
}, "\n") .. "\n")

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/" .. ROUTER, ABS .. "/roles.json", tostring(base) }, timeout_ms = 90000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end
local function got(k) return json.encode(r[k]) end
local function peak(k, m) return (r[k].maxRun or {})[m] or 0 end

arm("1 OVERLAP four turns on a resident 4-slot model run four answers at once", r.overlap.ok == 4 and peak("overlap", FOUR) == 4, got("overlap"))
arm("2 ONE a model with no slot entry runs one at a time and serves all", r.one.ok == 3 and peak("one", ONE) == 1, got("one"))
arm("3 FAT a fat model runs one at a time whatever its args say", r.fat.ok == 2 and peak("fat", FAT) == 1, got("fat"))
arm("4 SELECT no two turns read /models or /health at once",
    r.overlap.maxReads == 1 and r.one.maxReads == 1 and r.fat.maxReads == 1 and r.overlap.nReads >= 8,
    r.overlap.maxReads .. "/" .. r.one.maxReads .. "/" .. r.fat.maxReads .. " of " .. r.overlap.nReads)
arm("5 LOAD four turns on a cold model send one load", r.load.ok == 4 and r.load.nLoads == 1, got("load"))
arm("6 TWOLOADS two cold models never load at once", r.two.ok == 2 and r.two.nLoads == 2 and r.two.maxLoads == 1, got("two"))
local sent = table.concat(r.abort.served or {}, ",")
arm("7 ABORT a turn that leaves while waiting gives its place up", r.abort.ok == 2 and sent == "first,last", got("abort"))
arm("8 DEPTH a finished turn says how many still wait for its model",
    json.encode(r.one.depths) == "[1,0,0]" and json.encode(r.overlap.depths) == "[0,0,0,0]",
    json.encode(r.one.depths) .. " " .. json.encode(r.overlap.depths))

local freed = #r.leaves == 2
for _, l in ipairs(r.leaves) do freed = freed and l.asked == 1 and l.ms >= 0 and l.ms < 1000 and l.next end
arm("9 LEAVES a client that leaves a silent model frees it at once, streamed or not", freed, json.encode(r.leaves))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
