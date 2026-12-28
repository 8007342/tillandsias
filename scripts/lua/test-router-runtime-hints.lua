#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2708-6y8m, spec:inference-policy-router
--
-- test-router-runtime-hints.lua — advisory runtime hints on /v1/delegate
-- (opencode-router.mjs, 2708-6y8m). Opt-in by OPENCODE_ROUTER_HINTS=1.
-- Arms (live, against a stub Lemonade that records what reaches it):
--   1 OFF       flag unset: the forwarded call carries no x-tillandsias-hints
--   2 ON        flag set: the header is a JSON list, every hint carries name,
--               value, source and sampled_at, and residency is among them
--   3 BODY      the forwarded body is byte-identical with and without hints, so
--               a backend that ignores the header is served exactly as before
--   4 NO-LOADS  the router issued no load call in either run
--   5 CADENCE   HINT_SAMPLE_MS (comments stripped) is >= 60000: no sub-minute sampler
--   6 EXPERIMENT OPENCODE_ROUTER_EXPERIMENT + the metrics socket: exactly one
--               router.delegate_outcome line per delegated call, no task text
--               (2724-v2qd: the socket also carries one router.decision span
--               lane=delegate per call; it is counted by kind, never as an outcome)
--   7 EXP-OFF   the socket set without an experiment name: no delegate_outcome is sent
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-runtime-hints.lua
-- Verdict: ok:router-runtime-hints:<n> arms | violation:router-runtime-hints:<n>-failed

local NAME = "router-runtime-hints"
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

local REL = "target/plan-scratch/router-runtime-hints-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local CODE = "Qwen3-4B-GGUF"
fs.write(REL .. "/lemonade.mjs", table.concat({
    'import http from "node:http";',
    'import { appendFileSync } from "node:fs";',
    'const [port, log] = process.argv.slice(2);',
    'http.createServer((req, res) => {',
    '  let raw = ""; req.on("data", c => raw += c); req.on("end", () => {',
    '    if (req.url.endsWith("/health")) { res.writeHead(200, { "content-type": "application/json" });',
    '      return res.end(JSON.stringify({ status: "ok", all_models_loaded: [{ model_name: "' .. CODE .. '", type: "llm", status: "ready" }] })); }',
    '    appendFileSync(log, JSON.stringify({ url: req.url, hints: req.headers["x-tillandsias-hints"] ?? null, body: raw }) + "\\n");',
    '    res.writeHead(200, { "content-type": "application/json" });',
    '    res.end(JSON.stringify({ choices: [{ message: { role: "assistant", content: "served" } }] }));',
    '  });',
    '}).listen(Number(port), "127.0.0.1");',
}, "\n") .. "\n")
-- A stub tray: appends every received line to <log> and answers ok.
fs.write(REL .. "/tray.mjs", table.concat({
    'import net from "node:net";',
    'import { appendFileSync, writeFileSync } from "node:fs";',
    'const [sock, log] = process.argv.slice(2);',
    'writeFileSync(log, "");',
    'net.createServer(c => { let b = ""; c.on("data", d => { b += d; let i;',
    '  while ((i = b.indexOf("\\n")) >= 0) { appendFileSync(log, b.slice(0, i + 1)); b = b.slice(i + 1); c.write("ok:curated-event\\n"); } });',
    '  c.on("end", () => c.end()); }).listen(sock);',
}, "\n") .. "\n")
fs.write(REL .. "/roles.json", json.encode({ profiles = { windows = { roles = { CODE = { CODE } } } } }))
fs.write(REL .. "/call.req", json.encode({ role = "CODE", task = "hint-task", excerpt_ids = {} }))

local base = 20000 + (time.now_ms() % 15000)
local P_LEM, P_RT = tostring(base), tostring(base + 2)
local SH = fixture.posix_shell()
-- The socket is ./t.sock from the run's own directory: a Unix socket path holds
-- about 107 characters (sun_path, 2793-69kq), and a deep checkout's absolute
-- path is longer, which failed arm 7 with EADDRINUSE in a joint preflight.
local driver = table.concat({
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; lp="$2"; rp="$3"; router="$4"; curl="$5"',
    ': >"$d/lemonade.log"',
    'node "$d/lemonade.mjs" "$lp" "$d/lemonade.log" 2>/dev/null & l=$!',
    'start() { env OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$lp/api/v1" \\',
    '  OPENCODE_ROUTER_ROLES_FILE="$d/roles.json" OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" OPENCODE_ROUTER_HOST_PROFILE=windows "$@" node "$router" 2>>"$d/router.err" & r=$!',
    '  for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$rp/health" >/dev/null 2>&1 && break; sleep 0.1; done; }',
    'post() { "$curl" -sS -m 20 -D "$d/$1.hdr" -o "$d/$1.body" -H "content-type: application/json" --data-binary "@$d/call.req" "http://localhost:$rp/v1/delegate"; }',
    'start OPENCODE_ROUTER_HINTS=',
    'post off',
    'kill "$r" 2>/dev/null; wait "$r" 2>/dev/null',
    'start OPENCODE_ROUTER_HINTS=1',
    'post on',
    'kill "$r" 2>/dev/null; wait "$r" 2>/dev/null',
    'case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) sock="//./pipe/rrh-$$";; *) sock="./t.sock"; cd "$d";; esac',
    'node "$d/tray.mjs" "$sock" "$d/tray.log" 2>"$d/tray.err" & t=$!; sleep 0.5',
    'start OPENCODE_ROUTER_HINTS=1 OPENCODE_ROUTER_EXPERIMENT=hints-v1 OPENCODE_ROUTER_METRICS_SOCKET="$sock"',
    'post exp; sleep 0.5',
    'kill "$r" 2>/dev/null; wait "$r" 2>/dev/null; cp "$d/tray.log" "$d/tray-exp.log"',
    'start OPENCODE_ROUTER_METRICS_SOCKET="$sock"',
    'post expoff; sleep 0.5',
    'kill "$r" "$l" "$t" 2>/dev/null; wait 2>/dev/null; exit 0',
}, "\n") .. "\n"
local run = proc.run({ argv = { SH, "-s", ABS, P_LEM, P_RT, ROOT .. "/" .. ROUTER, curl }, stdin = driver, timeout_ms = 120000 })

local function rd(n) local ok, s = pcall(fs.read, REL .. "/" .. n); return ok and s or "" end
local lem = {}
for line in rd("lemonade.log"):gmatch("[^\n]+") do
    local ok, e = pcall(json.parse, line); if ok and type(e) == "table" then lem[#lem + 1] = e end
end
local diag = " | rc=" .. tostring(run.code) .. " n=" .. #lem .. " err=" .. rd("router.err"):sub(1, 300)
local off, on = lem[1], lem[2]
local function lines(n) local t = {} for l in rd(n):gmatch("[^\n]+") do t[#t + 1] = l end return t end

arm("1 OFF flag unset: no hints header on the forwarded call",
    #lem == 4 and off ~= nil and type(off.hints) ~= "string", (off and tostring(off.hints) or "nil") .. diag)

local hints = nil
if on and type(on.hints) == "string" then local ok, v = pcall(json.parse, on.hints); if ok then hints = v end end
local complete, resident = hints ~= nil and #hints >= 1, false
for _, h in ipairs(hints or {}) do
    if type(h) ~= "table" or not h.name or h.value == nil or not h.source or h.source == "" or not h.sampled_at then complete = false end
    if type(h) == "table" and h.name == "resident" then resident = true end
end
arm("2 ON every hint names value, source and sampled_at; residency is among them",
    complete and resident, (on and tostring(on.hints) or "nil") .. diag)

arm("3 BODY the forwarded body is byte-identical with and without hints",
    off ~= nil and on ~= nil and off.body == on.body and off.body ~= "", "off=" .. tostring(off and off.body) .. " on=" .. tostring(on and on.body))

local loads = 0
for _, e in ipairs(lem) do if (e.url or ""):find("load", 1, true) then loads = loads + 1 end end
arm("4 NO-LOADS the router issued no load call", loads == 0 and #lem == 4, "loads=" .. loads .. diag)

local code = src:gsub("//[^\n]*", "")
local ms = tonumber(code:match("const HINT_SAMPLE_MS = (%d+);"))
local intervals = 0
for _ in code:gmatch("setInterval%(sampleHost, HINT_SAMPLE_MS%)") do intervals = intervals + 1 end
arm("5 CADENCE the host sampler runs every HINT_SAMPLE_MS >= 60000, once",
    ms ~= nil and ms >= 60000 and intervals == 1, "ms=" .. tostring(ms) .. " intervals=" .. intervals)

-- Lines of one kind only: the socket also carries router.decision spans (2724-v2qd).
local function of_kind(all, kind)
    local t = {}
    for _, l in ipairs(all) do
        local ok, v = pcall(json.parse, l)
        if ok and type(v) == "table" and v.kind == kind then t[#t + 1] = v end
    end
    return t
end
local exp_all = lines("tray-exp.log")
local exp = of_kind(exp_all, "router.delegate_outcome")
local ev = (#exp == 1) and exp[1] or nil
-- The decision spans are delegate-lane and carry no task text either; a span of any
-- other kind on this socket would be an unexpected emit, so the total is pinned too.
local exp_spans = of_kind(exp_all, "router.decision")
local spans_ok = #exp_all == #exp + #exp_spans
for _, sp in ipairs(exp_spans) do if sp.lane ~= "delegate" then spans_ok = false end end
arm("6 EXPERIMENT one router.delegate_outcome per delegated call, no task text",
    ev ~= nil and ev.kind == "router.delegate_outcome" and ev.experiment == "hints-v1" and ev.role == "CODE"
        and ev.status == 200 and type(ev.latency_ms) == "number" and ev.hints == true
        and spans_ok and not rd("tray-exp.log"):find("hint-task", 1, true),
    "outcomes=" .. #exp .. " spans=" .. #exp_spans .. " lines=" .. #exp_all .. " " .. rd("tray-exp.log"):sub(1, 300) .. " err=" .. (rd("router.err"):gsub("Lemonade router listening[^\n]*\n", "")):sub(1, 400))
arm("7 EXP-OFF the socket without an experiment name receives no delegate_outcome",
    #of_kind(lines("tray.log"), "router.delegate_outcome") == #exp and #exp == 1, "tray=" .. rd("tray.log"):sub(1, 300) .. " trayerr=" .. rd("tray.err"):gsub("%s+", " "):sub(1, 500))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
