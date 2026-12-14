#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2700-jake, spec:inference-policy-router
--
-- test-router-delegate.lua — POST /v1/delegate on the forge router
-- (opencode-router.mjs), B-W2 of context-metered-local-experts-router.
-- Request: {role: "CODE"|"THINK", task, excerpt_ids: ["x1:..."], max_output_tokens}.
-- The caller names a role; the router resolves it from the profile's role map,
-- expands every excerpt id through expert-serve's /v1/expand, and sends one
-- resident-only call marked x-tillandsias-delegate (the relay core enforces the
-- host-wide cap of 1 per fat model and refuses an unresident model; its half is
-- pinned by the tillandsias-lemonade-relay unit tests).
-- Arms (live, against a stub Lemonade and a stub expert-serve that record what
-- reaches them):
--   1 NOT-RESIDENT  the role's model is not loaded: 409 unsupported:
--                   not-resident:CODE:<model>; no completion and no load reach Lemonade
--   2 BUSY          two concurrent calls to the fat THINK model: the first is
--                   served, the second is refused busy:<model> (never queued)
--   3 STALE         one stale id among good ones refuses the WHOLE call as
--                   stale:<id>; nothing reaches Lemonade (no partial context)
--   4 NO-ROLE       a role outside CODE/THINK, or one the profile does not map,
--                   is no-role:<role>
--   5 SERVED        a role whose first candidate is cold falls through to its
--                   first RESIDENT one; with a current id: 200, the model id in
--                   x-local-route-model, the x-context-* headers, the excerpt in
--                   the forwarded body, and the delegate marker on the request
--   6 NO-TEXT       no task or excerpt text in the router's stderr
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-delegate.lua
-- Verdict: ok:router-delegate:<n> arms | violation:router-delegate:<n>-failed

local NAME = "router-delegate"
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
local curl = fixture.which and fixture.which("curl") or "curl"

local REL = "target/plan-scratch/router-delegate-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local COLD = "Coder-Cold-GGUF"     -- CODE's first candidate, never loaded
local CODE = "Qwen3-4B-GGUF"       -- CODE's second candidate, loaded
local FAT = "Thinker-35B-GGUF"     -- THINK, loaded, one call at a time
local SECRET = "zebra-quartz-task-text"
local EXCERPT = "plum-excerpt-body-text"
local GOOD = "x1:aaaa:1-2:src/a.rs"
local STALE = "x1:old0:3-4:src/b.rs"

-- A stub Lemonade (standing in for the relay): COLD is unloaded; FAT holds one
-- call for 1.5 s and answers 503 Retry-After to a second while the first runs,
-- as the relay's fat-model cap does. Every request is logged.
fs.write(REL .. "/lemonade.mjs", table.concat({
    'import http from "node:http";',
    'import { appendFileSync } from "node:fs";',
    'const [port, log] = process.argv.slice(2);',
    'let fatBusy = false;',
    'http.createServer((req, res) => {',
    '  let raw = ""; req.on("data", c => raw += c); req.on("end", () => {',
    '    if (req.url.endsWith("/health")) { res.writeHead(200, { "content-type": "application/json" });',
    '      return res.end(JSON.stringify({ status: "ok", max_models: { llm: 2 }, all_models_loaded: [',
    '        { model_name: "' .. CODE .. '", type: "llm", status: "ready" }, { model_name: "' .. FAT .. '", type: "llm", status: "ready" }] })); }',
    '    let b = {}; try { b = JSON.parse(raw); } catch {}',
    '    appendFileSync(log, JSON.stringify({ url: req.url, model: b.model, marker: req.headers["x-tillandsias-delegate"] ?? null, body: raw }) + "\\n");',
    '    if (b.model === "' .. FAT .. '") {',
    '      if (fatBusy) { res.writeHead(503, { "content-type": "application/json", "retry-after": "5" });',
    '        return res.end(JSON.stringify({ error: "busy", reason: "pool_busy:inflight:' .. FAT .. '", retry_after_seconds: 5 })); }',
    '      fatBusy = true;',
    '      return setTimeout(() => { fatBusy = false; res.writeHead(200, { "content-type": "application/json" });',
    '        res.end(JSON.stringify({ model: b.model, choices: [{ message: { role: "assistant", content: "thought" } }] })); }, 1500); }',
    '    res.writeHead(200, { "content-type": "application/json" });',
    '    res.end(JSON.stringify({ model: b.model, choices: [{ message: { role: "assistant", content: "served" } }] }));',
    '  });',
    '}).listen(Number(port), "127.0.0.1");',
}, "\n") .. "\n")

-- A stub expert-serve /v1/expand: GOOD is current, STALE is bound to another commit.
fs.write(REL .. "/experts.mjs", table.concat({
    'import http from "node:http";',
    'import { appendFileSync } from "node:fs";',
    'const [port, log] = process.argv.slice(2);',
    'http.createServer((req, res) => {',
    '  let raw = ""; req.on("data", c => raw += c); req.on("end", () => {',
    '    let b = {}; try { b = JSON.parse(raw); } catch {}',
    '    appendFileSync(log, JSON.stringify({ url: req.url, id: b.id }) + "\\n");',
    '    res.writeHead(b.id === "' .. GOOD .. '" ? 200 : 409, { "content-type": "application/json" });',
    '    res.end(JSON.stringify(b.id === "' .. GOOD .. '" ? { confidence: "retrieved", id: b.id, text: "' .. EXCERPT .. '" }',
    '      : { answer: "unsupported: stale: index serves aaaa", confidence: "unsupported", stale: true }));',
    '  });',
    '}).listen(Number(port), "127.0.0.1");',
}, "\n") .. "\n")

-- windows: CODE falls through COLD to the resident CODE (arm 5); cold: CODE
-- names only COLD, so no candidate is resident (arm 1).
fs.write(REL .. "/roles.json", json.encode({ profiles = {
    windows = { roles = { CODE = { COLD, CODE }, THINK = { FAT } }, context_budget = 8192 },
    cold = { roles = { CODE = { COLD } } } } }))

local base = 20000 + (time.now_ms() % 15000)
local P_LEM, P_EXP, P_RT = tostring(base), tostring(base + 1), tostring(base + 2)

local function req(name, t)
    fs.write(REL .. "/" .. name .. ".req", json.encode(t))
end
req("1-cold", { role = "CODE", task = SECRET, excerpt_ids = {} })
req("3-stale", { role = "CODE", task = SECRET, excerpt_ids = { GOOD, STALE } })
req("4-fast", { role = "FAST", task = SECRET, excerpt_ids = {} })
req("5-ok", { role = "CODE", task = SECRET, excerpt_ids = { GOOD }, max_output_tokens = 256 })
req("2-think", { role = "THINK", task = SECRET, excerpt_ids = {} })

local SH = fixture.posix_shell()
-- The router runs three times: the cold profile (arm 1), the windows profile
-- (arms 2, 3, 4, 5) and no profile (arm 4b: CODE is unmapped, the built-in
-- defaults are never used).
local driver = table.concat({
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; lp="$2"; ep="$3"; rp="$4"; router="$5"; curl="$6"',
    ': >"$d/lemonade.log"; : >"$d/experts.log"',
    'node "$d/lemonade.mjs" "$lp" "$d/lemonade.log" 2>/dev/null & l=$!',
    'node "$d/experts.mjs" "$ep" "$d/experts.log" 2>/dev/null & e=$!',
    'start() { env OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$lp/api/v1" TILLANDSIAS_EXPERT_SERVE_PORT="$ep" \\',
    '  OPENCODE_ROUTER_ROLES_FILE="$d/roles.json" OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" "$@" node "$router" 2>>"$d/router.err" & r=$!',
    '  for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$rp/health" >/dev/null 2>&1 && break; sleep 0.1; done; }',
    'post() { "$curl" -sS -m 20 -D "$d/$1.hdr" -o "$d/$1.body" -H "content-type: application/json" --data-binary "@$d/$2.req" "http://localhost:$rp/v1/delegate"; }',
    'start OPENCODE_ROUTER_HOST_PROFILE=cold',
    'post 1-cold 1-cold',
    'kill "$r" 2>/dev/null; wait "$r" 2>/dev/null',
    'start OPENCODE_ROUTER_HOST_PROFILE=windows',
    'post 3-stale 3-stale; post 4-fast 4-fast; post 5-ok 5-ok',
    'n=$(wc -l <"$d/lemonade.log"); echo "$n" >"$d/before-think.n"',
    'post 2a 2-think & a=$!; sleep 0.4; post 2b 2-think; wait "$a"',
    'kill "$r" 2>/dev/null; wait "$r" 2>/dev/null',
    'start OPENCODE_ROUTER_HOST_PROFILE=',
    'post 4b 1-cold',
    'kill "$r" "$l" "$e" 2>/dev/null; wait 2>/dev/null; exit 0',
}, "\n") .. "\n"
local run = proc.run({ argv = { SH, "-s", ABS, P_LEM, P_EXP, P_RT, ROOT .. "/" .. ROUTER, curl }, stdin = driver, timeout_ms = 120000 })

local function rd(n) local ok, s = pcall(fs.read, REL .. "/" .. n); return ok and s or "" end
local function hdr(n, h) return (rd(n .. ".hdr"):lower():match("\n" .. (h:gsub("%-", "%%-")) .. ": ([^\r\n]*)")) end
local function status(n) return tonumber((rd(n .. ".hdr"):match("^HTTP/[%d%.]+ (%d+)"))) end
local function answer(n) local ok, v = pcall(json.parse, rd(n .. ".body")); return ok and type(v) == "table" and v.answer or nil end
local function logged(file)
    local t = {}
    for line in rd(file):gmatch("[^\n]+") do
        local ok, e = pcall(json.parse, line); if ok and type(e) == "table" then t[#t + 1] = e end
    end
    return t
end
local lem = logged("lemonade.log")
local function reached(model)
    local n = 0
    for _, e in ipairs(lem) do if e.model == model or (e.url or ""):find("load", 1, true) then n = n + 1 end end
    return n
end
local diag = " | rc=" .. tostring(run.code) .. " err=" .. rd("router.err"):sub(1, 300) .. " " .. (run.stderr or ""):sub(1, 200)

-- 1 not resident
arm("1 NOT-RESIDENT an unloaded role model is 409 not-resident:CODE:<model>; no completion or load reaches Lemonade",
    status("1-cold") == 409 and answer("1-cold") == "unsupported: not-resident:CODE:" .. COLD
        and reached(COLD) == 0,
    "status=" .. tostring(status("1-cold")) .. " body=" .. rd("1-cold.body"):sub(1, 200) .. diag)

-- 2 busy: the second concurrent call is refused, not queued
local think = 0
for _, e in ipairs(lem) do if e.model == FAT then think = think + 1 end end
local a2, b2 = status("2a"), status("2b")
arm("2 BUSY a second concurrent THINK call is refused busy:<model> while the first is served",
    a2 == 200 and b2 == 503 and answer("2b") == "unsupported: busy:" .. FAT and think == 2
        and hdr("2b", "retry-after") ~= nil,
    "a=" .. tostring(a2) .. " b=" .. tostring(b2) .. " body=" .. rd("2b.body"):sub(1, 200) .. " think=" .. think .. diag)

-- 3 stale: whole call refused, nothing forwarded
-- Only arm 5's call may reach Lemonade for CODE: the stale call sends nothing,
-- not even the context its one good id expanded to.
local code_fwd = 0 -- arm 1 (cold) must not have fallen through to CODE either
for _, e in ipairs(lem) do if e.model == CODE then code_fwd = code_fwd + 1 end end
arm("3 STALE one stale id refuses the whole call as stale:<id>; no partial context is sent",
    status("3-stale") == 409 and answer("3-stale") == "unsupported: stale:" .. STALE and code_fwd == 1,
    "status=" .. tostring(status("3-stale")) .. " body=" .. rd("3-stale.body"):sub(1, 200) .. " code_fwd=" .. code_fwd)

-- 4 no role
arm("4 NO-ROLE FAST, and CODE under no profile, are no-role:<role> (no built-in default)",
    answer("4-fast") == "unsupported: no-role:FAST" and answer("4b") == "unsupported: no-role:CODE"
        and status("4-fast") == 422,
    "fast=" .. rd("4-fast.body"):sub(1, 160) .. " 4b=" .. rd("4b.body"):sub(1, 160))

-- 5 served: model id, headers, excerpt in the body, marker on the request
local fwd5 = nil
for _, e in ipairs(lem) do if e.model == CODE then fwd5 = e end end
local body5 = fwd5 and (json.parse(fwd5.body) or {}) or {}
arm("5 SERVED resident CODE: 200, x-local-route-model, x-context-* headers, excerpt forwarded, marker set",
    status("5-ok") == 200 and hdr("5-ok", "x-local-route-model") == CODE:lower()
        and hdr("5-ok", "x-context-tokens") ~= nil and hdr("5-ok", "x-context-profile") == "windows"
        and fwd5 ~= nil and fwd5.marker == "CODE" and fwd5.body:find(EXCERPT, 1, true) ~= nil
        and fwd5.body:find(GOOD, 1, true) ~= nil and body5.max_tokens == 256,
    "status=" .. tostring(status("5-ok")) .. " hdr=" .. rd("5-ok.hdr"):sub(1, 400)
        .. " fwd=" .. tostring(fwd5 and fwd5.body:sub(1, 200)) .. diag)

-- 6 no prompt text in any log the router writes
local err = rd("router.err")
arm("6 NO-TEXT the router's stderr carries no task or excerpt text",
    not err:find(SECRET, 1, true) and not err:find(EXCERPT, 1, true) and status("5-ok") ~= nil,
    "stderr=" .. err:sub(1, 300))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
