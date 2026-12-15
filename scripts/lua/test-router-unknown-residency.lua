#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2753-ndx6, order:2587-rbsy, spec:inference-policy-router
--
-- test-router-unknown-residency.lua — a forge router that cannot read which
-- models Lemonade holds never sends a request that could evict one.
-- The defect: residency() answered null on a 429, a timeout or a bad /health
-- body, and admits(null) was true, so the eviction guard was off exactly when
-- the host was busiest (the Windows relay counts the router's own /health read
-- against the lane cap, so two running answers were enough).
-- Arms (live, against a stub Lemonade that records every completion):
--   1 CONTROL    /health answers and the model is loaded: served, once
--   2 RETRIED    /health is 429 twice, then shows the model loaded: served
--   3 REFUSED    /health is always 429: busy answer, no completion sent
--   4 FULL       /health is 429 twice, then shows a full pool without the
--                model: busy answer, no completion sent
--   5 ABSENT     /health is 404: busy answer naming the read, none sent
--   6 MALFORMED  /health is 200 without all_models_loaded: none sent
--   7 MEDIA      an image request under an always-429 /health: 503, none sent
--   8 JUDGE      an unpinned turn under an always-429 /health: the classifier
--                is not asked either
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-unknown-residency.lua
-- Verdict: ok:router-unknown-residency:<n> arms | violation:...:<n>-failed

local NAME = "router-unknown-residency"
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

-- One scratch dir per run, made by mktemp. 2794-gana: it was named by
-- now_ms alone, so runs started in the same millisecond (a parallel gate)
-- shared it: each overwrote the others' stub, logs and headers, and the first
-- to finish rm -rf'd it under the rest (status=nil, sent=2).
fs.mkdir("target/plan-scratch")
local mk = proc.run({ argv = { "mktemp", "-d", ROOT .. "/target/plan-scratch/router-unknown-residency-XXXXXXXX" }, timeout_ms = 15000 })
local ABS = text.trim(mk.stdout or "")
if mk.code ~= 0 or ABS:sub(1, #ROOT + 1) ~= ROOT .. "/" then verdict.could_not_run(NAME, "mktemp -d under target/plan-scratch did not answer") end
local REL = ABS:sub(#ROOT + 2)

local WANTED = "Wanted-Coder-GGUF"
local OTHER = "Other-LLM-GGUF"

-- argv: ports log mode. The stub listens on a port the kernel assigns, asks
-- the kernel for a second free port for the router, and only then writes
-- "<stub port> <router port>" to <ports> (atomically, by rename), so the file
-- existing means the stub is accepting. 2794-gana: the ports used to be
-- 20000 + (now_ms % 15000), so litmuses started in the same few milliseconds
-- (a parallel gate) drew overlapping ranges and one router sent another run's
-- turn to a foreign stub (sent=2) or found its port taken (no answer); and
-- nothing waited for the stub, so under load the first turn met a closed port
-- and the router answered "Lemonade is unreachable".
-- mode is <bad reads>:<then>, where <then> is ok (the
-- model is loaded) or full (a full pool without it); or 404; or malformed.
fs.write(REL .. "/lemonade.mjs", table.concat({
    'import http from "node:http";',
    'import net from "node:net";',
    'import { appendFileSync, writeFileSync, renameSync } from "node:fs";',
    'const [ports, log, mode] = process.argv.slice(2);',
    'const [bad, then] = mode.split(":"); let reads = 0;',
    'const json = (res, code, v) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };',
    'http.createServer((req, res) => {',
    '  let raw = ""; req.on("data", c => raw += c); req.on("end", () => {',
    '    if (req.url.endsWith("/health")) {',
    '      reads++;',
    '      if (mode === "404") return json(res, 404, { error: "not found" });',
    '      if (mode === "malformed") return json(res, 200, { status: "ok" });',
    '      if (reads <= Number(bad)) return json(res, 429, { error: { message: "refused:lemonade-relay:lane-concurrency-cap" } });',
    '      return json(res, 200, { status: "ok", max_models: { llm: 1, image: 1 },',
    '        all_models_loaded: [{ model_name: then === "ok" ? "' .. WANTED .. '" : "' .. OTHER .. '", type: "llm", status: "ready" }] });',
    '    }',
    '    if (req.url.endsWith("/models")) return json(res, 200, { data: [{ id: "' .. WANTED .. '", downloaded: true,',
    '      labels: ["chat", "tool-calling"], recipe: "llamacpp", size: 2, context_length: 65536 }] });',
    '    let b = {}; try { b = JSON.parse(raw); } catch {}',
    '    appendFileSync(log, JSON.stringify({ url: req.url, model: b.model }) + "\\n");',
    '    json(res, 200, { model: b.model, choices: [{ message: { role: "assistant", content: "SERVED-BY-STUB" } }] });',
    '  });',
    '}).listen(0, "127.0.0.1", function () {',
    '  const lp = this.address().port, probe = net.createServer();',
    '  probe.listen(0, "127.0.0.1", () => { const rp = probe.address().port; probe.close(() => {',
    '    writeFileSync(ports + ".tmp", lp + " " + rp + "\\n"); renameSync(ports + ".tmp", ports); }); });',
    '});',
}, "\n") .. "\n")

fs.write(REL .. "/roles.json", json.encode({ profiles = {
    windows = { roles = { ROUTER = { WANTED }, CODE = { WANTED }, THINK = { WANTED }, IMAGE = { "Img-GGUF" } } } } }))
fs.write(REL .. "/code.req", json.encode({ model = "code", messages = { { role = "user", content = "fix it" } } }))
fs.write(REL .. "/auto.req", json.encode({ model = "auto", messages = { { role = "user", content = "fix it" } } }))
fs.write(REL .. "/image.req", json.encode({ model = "Img-GGUF", prompt = "a leaf" }))

local CASES = {
    { "1", "0:ok", "/v1/chat/completions", "code" },
    { "2", "2:ok", "/v1/chat/completions", "code" },
    { "3", "999:ok", "/v1/chat/completions", "code" },
    { "4", "2:full", "/v1/chat/completions", "code" },
    { "5", "404", "/v1/chat/completions", "code" },
    { "6", "malformed", "/v1/chat/completions", "code" },
    { "7", "999:ok", "/v1/images/generations", "image" },
    { "8", "999:ok", "/v1/chat/completions", "auto" },
}
local lines = {
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; router="$2"; curl="$3"',
    -- Readiness is waited for, never slept on: the stub is up once its ports
    -- file exists, the router once ITS /health names this stub as upstream
    -- (a foreign listener on the port cannot pass). 300 x 50 ms is a ceiling
    -- for a node start on a loaded host, not a delay.
    'one() { n="$1"; mode="$2"; url="$3"; req="$4"; : >"$d/$n.log"',
    '  node "$d/lemonade.mjs" "$d/$n.ports" "$d/$n.log" "$mode" 2>>"$d/stub.err" & l=$!',
    '  for i in $(seq 1 300); do [ -s "$d/$n.ports" ] && break; sleep 0.05; done',
    '  read lp rp <"$d/$n.ports" || { echo "arm $n: stub never listened" >>"$d/router.err"; kill "$l" 2>/dev/null; wait "$l" 2>/dev/null; return; }',
    '  env OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$lp/api/v1" OPENCODE_ROUTER_HOST_PROFILE=windows \\',
    '    OPENCODE_ROUTER_BACKOFF_UNIT_MS=20 OPENCODE_ROUTER_ROLES_FILE="$d/roles.json" OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" node "$router" 2>>"$d/router.err" & r=$!',
    '  for i in $(seq 1 300); do "$curl" -fsS -m 1 "http://localhost:$rp/health" 2>/dev/null | grep -q ":$lp/api/v1" && break; sleep 0.05; done',
    '  "$curl" -sS -m 20 -D "$d/$n.hdr" -o "$d/$n.body" -H "content-type: application/json" --data-binary "@$d/$req.req" "http://localhost:$rp$url"',
    '  kill "$r" "$l" 2>/dev/null; wait "$r" "$l" 2>/dev/null; }',
}
for _, c in ipairs(CASES) do
    lines[#lines + 1] = string.format("one %s %s %s %s", c[1], c[2], c[3], c[4])
end
lines[#lines + 1] = "exit 0"
local run = proc.run({ argv = { fixture.posix_shell(), "-s", ABS, ROOT .. "/" .. ROUTER, curl },
    stdin = table.concat(lines, "\n") .. "\n", timeout_ms = 150000 })

local function rd(n) local ok, s = pcall(fs.read, REL .. "/" .. n); return ok and s or "" end
local function status(n) return tonumber((rd(n .. ".hdr"):match("^HTTP/[%d%.]+ (%d+)"))) end
local function sent(n) local _, c = rd(n .. ".log"):gsub("[^\n]+", ""); return c end
local function busy(n) return rd(n .. ".body"):find("busy", 1, true) ~= nil end
local function unread(n) return rd(n .. ".body"):find("could not read which models", 1, true) ~= nil end
local function got(n)
    return "status=" .. tostring(status(n)) .. " sent=" .. sent(n) .. " body=" .. rd(n .. ".body"):sub(1, 220)
        .. " | rc=" .. tostring(run.code) .. " " .. rd("router.err"):sub(1, 160)
end
local function served(n) return status(n) == 200 and sent(n) == 1 and rd(n .. ".body"):find("SERVED-BY-STUB", 1, true) ~= nil end

arm("1 CONTROL a readable /health with the model loaded serves the turn", served("1"), got("1"))
arm("2 RETRIED two 429 reads then a loaded model serves the turn", served("2"), got("2"))
arm("3 REFUSED an always-429 /health answers busy and sends nothing", status("3") == 200 and sent("3") == 0 and unread("3"), got("3"))
arm("4 FULL two 429 reads then a full pool answers busy and sends nothing", status("4") == 200 and sent("4") == 0 and busy("4"), got("4"))
arm("5 ABSENT a 404 /health answers busy and sends nothing", status("5") == 200 and sent("5") == 0 and unread("5"), got("5"))
arm("6 MALFORMED a /health with no model list answers busy and sends nothing", status("6") == 200 and sent("6") == 0 and unread("6"), got("6"))
arm("7 MEDIA an image request under an always-429 /health is 503 and sends nothing", status("7") == 503 and sent("7") == 0 and unread("7"), got("7"))
arm("8 JUDGE an unpinned turn under an always-429 /health asks no classifier and sends nothing", status("8") == 200 and sent("8") == 0 and unread("8"), got("8"))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
