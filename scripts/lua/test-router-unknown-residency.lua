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

local REL = "target/plan-scratch/router-unknown-residency-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local WANTED = "Wanted-Coder-GGUF"
local OTHER = "Other-LLM-GGUF"

-- argv: port log mode. mode is <bad reads>:<then>, where <then> is ok (the
-- model is loaded) or full (a full pool without it); or 404; or malformed.
fs.write(REL .. "/lemonade.mjs", table.concat({
    'import http from "node:http";',
    'import { appendFileSync } from "node:fs";',
    'const [port, log, mode] = process.argv.slice(2);',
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
    '}).listen(Number(port), "127.0.0.1");',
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
local base = 20000 + (time.now_ms() % 15000)
local lines = {
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; router="$2"; curl="$3"',
    'one() { n="$1"; mode="$2"; url="$3"; req="$4"; lp="$5"; rp="$6"; : >"$d/$n.log"',
    '  node "$d/lemonade.mjs" "$lp" "$d/$n.log" "$mode" 2>/dev/null & l=$!',
    '  env OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$lp/api/v1" OPENCODE_ROUTER_HOST_PROFILE=windows \\',
    '    OPENCODE_ROUTER_BACKOFF_UNIT_MS=20 OPENCODE_ROUTER_ROLES_FILE="$d/roles.json" OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" node "$router" 2>>"$d/router.err" & r=$!',
    '  for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$rp/health" >/dev/null 2>&1 && break; sleep 0.1; done',
    '  "$curl" -sS -m 20 -D "$d/$n.hdr" -o "$d/$n.body" -H "content-type: application/json" --data-binary "@$d/$req.req" "http://localhost:$rp$url"',
    '  kill "$r" "$l" 2>/dev/null; wait "$r" "$l" 2>/dev/null; }',
}
for i, c in ipairs(CASES) do
    lines[#lines + 1] = string.format("one %s %s %s %s %d %d", c[1], c[2], c[3], c[4], base + 2 * i, base + 2 * i + 1)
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
