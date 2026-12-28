#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2935-w5e4, order:2755-6zuw, spec:inference-policy-router
--
-- test-router-loaded-context.lua — a turn fits a model by the context the HOST
-- loads it with, not the idle default Lemonade's /models prints. doris
-- 2026-12-10: a 41,875-token session sat warm on Qwen3.6-35B-A3B, loaded at
-- 65536, which /models lists at 32768; its next turn went to a cold 27B that
-- /models lists at 65536, and the forge was silent for ten minutes.
-- Arms (live, stub Lemonade with doris's /models; pinned THINK turns):
--   1 WARM   40,000 estimated tokens stay on the warm 35B
--   2 COLD   with nothing but another model loaded, the 35B is still picked:
--            the profile's chat_ctx_size is what the relay loads it with
--   3 OVER   70,000 estimated tokens, past the loaded 65536, still move
--   4 SMALL  a 35B resident at 32768 is believed: the turn moves
--   5 THINK  a short turn goes to the 35B, the first THINK model
--   6 OTHER  a model outside the role map keeps the context /models prints
--   7 RELAY  through the host relay (TILLANDSIAS_LEMONADE_TRANSPORT=relay) a
--            model that is neither a role model nor resident is never picked:
--            the relay would refuse it 403 not-a-role (yolanda 2026-12-11).
--            Arm 3 is its control: the same turn direct goes to Wide-Other.
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-loaded-context.lua
-- Verdict: ok:router-loaded-context:<n> arms | violation:router-loaded-context:<n>-failed

local NAME = "router-loaded-context"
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

local REL = "target/plan-scratch/router-loaded-context-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/roles.json", json.encode({ profiles = { windows = { max_resident = 5, chat_ctx_size = 65536,
    -- 2935-w5e4: none of these is LARGE (a small role shares them, size 8), so
    -- the resident-only large-model guard (test-router-resident-guard.lua) stays
    -- out of the way and these arms test the context alone.
    roles = { THINK = { "Warm-35B", "Cold-27B" }, FAST = { "Warm-35B", "Cold-27B" } } } } }))

fs.write(REL .. "/drive.mjs", table.concat({
    'import http from "node:http"; import { spawn } from "node:child_process";',
    'const [router, roles, basePort] = process.argv.slice(2);',
    'const model = (id, context_length) => ({ id, context_length, downloaded: true, labels: ["chat", "tool-calling"], recipe: "llamacpp", size: 8 });',
    'const MODELS = [model("Warm-35B", 32768), model("Cold-27B", 65536), model("Wide-Other", 262144), model("Narrow-Other", 32768)];',
    'let loaded = [], flat = false;',
    'const stub = http.createServer((req, res) => { let raw = ""; req.on("data", c => raw += c); req.on("end", () => {',
    '  const json = v => { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };',
    '  if (req.url.endsWith("/models")) return json({ data: MODELS });',
    '  if (req.url.endsWith("/health")) return json({ status: "ok", max_models: { llm: -1 }, all_models_loaded: loaded.map(([model_name, ctx_size]) => ({ model_name, type: "llm", status: "ready", ...(flat ? { ctx_size } : { recipe_options: { ctx_size } }) })) });',
    '  // 2935-w5e4: free memory for the cold-load guard: room for any of these, so the arms test the context alone.',
    '  if (req.url.endsWith("/system-info")) return json({ devices: { gpu: { free_vram_gb: 200 } } });',
    '  json({ model: JSON.parse(raw).model, choices: [{ message: { role: "assistant", content: "SERVED:" + JSON.parse(raw).model } }] }); }); });',
    'await new Promise(r => stub.listen(Number(basePort), "127.0.0.1", r));',
    'const rp = Number(basePort) + 1;',
    'const env = { ...process.env, OPENCODE_ROUTER_PORT: String(rp), TILLANDSIAS_LEMONADE_URL: `http://127.0.0.1:${basePort}/api/v1`, OPENCODE_ROUTER_HOST_PROFILE: "windows", OPENCODE_ROUTER_CONTEXT_BUDGET: "900000", OPENCODE_ROUTER_ROLES_FILE: roles, OPENCODE_ROUTER_CLOUD_FILE: roles + ".none" };',
    'for (const k of Object.keys(env)) if (/^https?_proxy$/i.test(k)) delete env[k];',
    'const r = spawn(process.execPath, [router], { env, stdio: "ignore" }); const at = `http://localhost:${rp}`;',
    'for (let i = 0; i < 80; i++) { try { if ((await fetch(at + "/health")).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }',
    '// The router estimates chars / 3 + 2048 tokens.',
    'const turn = async (tokens, l) => { loaded = l; const x = await fetch(at + "/v1/chat/completions", { method: "POST", signal: AbortSignal.timeout(20000), headers: { "content-type": "application/json" },',
    '  body: JSON.stringify({ model: "think", messages: [{ role: "user", content: "x".repeat((tokens - 2048) * 3) }] }) }); return ((await x.text()).match(/SERVED:([\\w-]+)/) || [])[1] || "none"; };',
    'const out = { warm: await turn(40000, [["Warm-35B", 65536]]), cold: await turn(40000, [["Narrow-Other", 32768]]), over: await turn(70000, [["Warm-35B", 65536]]),',
    '  small: await turn(40000, [["Warm-35B", 32768]]), think: await turn(3000, [["Warm-35B", 65536]]) };',
    'flat = true; out.flat = await turn(40000, [["Warm-35B", 32768]]); flat = false;', -- the relay's /health lists ctx_size flat
    'r.kill(); const rp2 = rp + 1; const r2 = spawn(process.execPath, [router], { env: { ...env, OPENCODE_ROUTER_PORT: String(rp2), TILLANDSIAS_LEMONADE_TRANSPORT: "relay" }, stdio: "ignore" });',
    'const at2 = `http://localhost:${rp2}`; for (let i = 0; i < 80; i++) { try { if ((await fetch(at2 + "/health")).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }',
    'loaded = [["Warm-35B", 65536]]; const x2 = await fetch(at2 + "/v1/chat/completions", { method: "POST", signal: AbortSignal.timeout(20000), headers: { "content-type": "application/json" },',
    '  body: JSON.stringify({ model: "think", messages: [{ role: "user", content: "x".repeat((70000 - 2048) * 3) }] }) }); out.relay = ((await x2.text()).match(/SERVED:([\\w-]+)/) || [])[1] || "none"; r2.kill();',
    'MODELS.splice(0, 2); const r3 = spawn(process.execPath, [router], { env, stdio: "ignore" }); for (let i = 0; i < 80; i++) { try { if ((await fetch(at + "/health")).ok) break; } catch {} await new Promise(s => setTimeout(s, 100)); }',
    'out.other = await turn(40000, [["Cold-27B", 65536]]); r3.kill();',
    'console.log(JSON.stringify(out)); stub.close(); process.exit(0);',
}, "\n") .. "\n")

local base = 20000 + (time.now_ms() % 15000)
local run = proc.run({ argv = { "node", ABS .. "/drive.mjs", ROOT .. "/images/default/opencode-router.mjs", ABS .. "/roles.json", tostring(base) }, timeout_ms = 90000 })
local okj, r = pcall(json.parse, (run.stdout or ""):match("{.*}") or "")
if not okj or type(r) ~= "table" then
    verdict.could_not_run(NAME, "the driver gave no result: rc=" .. tostring(run.code) .. " " .. (run.stderr or ""):sub(1, 300))
end

arm("1 WARM a turn inside the loaded context stays on the warm model", r.warm == "Warm-35B", r.warm)
arm("2 COLD an unloaded role model fits by the profile's chat_ctx_size", r.cold == "Warm-35B", r.cold)
arm("3 OVER a turn past the loaded context moves", r.over == "Wide-Other", r.over)
arm("4 SMALL a model resident with a smaller context is believed", r.small == "Cold-27B", r.small)
arm("5 THINK a short turn goes to the first THINK model", r.think == "Warm-35B", r.think)
arm("6 OTHER a model outside the role map keeps what /models prints", r.other == "Wide-Other", r.other)
arm("8 FLAT the tray relay's /health shape (ctx_size beside model_name) is believed too", r.flat == "Cold-27B", r.flat)
arm("7 RELAY through the relay a non-role, non-resident model is never picked", r.relay ~= nil and r.relay ~= "Wide-Other", r.relay)

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
