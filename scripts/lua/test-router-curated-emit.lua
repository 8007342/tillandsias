#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2699-thhe, spec:inference-policy-router
--
-- test-router-curated-emit.lua — OPENCODE_ROUTER_METRICS_SOCKET (2699-thhe A4):
-- the router PUSHES one ctx.first_turn event per process to the tray's curated
-- metrics socket, built from its x-context-* values; counts and ids, never text.
--   1 ONCE      set: an experts turn then three local turns give exactly ONE event
--   1b DECISION the three local turns give exactly three lane=chat router.decision events
--               (2722-eyvg), the experts turn one lane=expert (2778-zczq)
--   2 FIELDS    its keys are exactly the ctx.first_turn allowlist, and its tokens and
--               chars equal the first local turn's x-context-tokens / -chars
--   3 NOTEXT    the event line holds no prompt text, and every string is a token
--   4 UNSET     unset: the stub socket receives nothing though local turns ran
--   5 ABSENT    set to a path nobody listens on: turns are still served
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-curated-emit.lua
-- Verdict: ok:router-curated-emit:<n> arms | violation:router-curated-emit:<n>-failed

local NAME = "router-curated-emit"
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

local REL = "target/plan-scratch/router-curated-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local MODEL = "Qwen3-4B-GGUF"
-- A stub Lemonade: one downloaded chat model, already loaded; every completion is
-- appended to a log so an arm can tell whether a turn reached it.
fs.write(REL .. "/lemonade.mjs", table.concat({
    'import http from "node:http";',
    'import { appendFileSync } from "node:fs";',
    'const [port, log] = process.argv.slice(2);',
    'const M = "' .. MODEL .. '";',
    'http.createServer((req, res) => {',
    '  let raw = ""; req.on("data", c => raw += c); req.on("end", () => {',
    '    if (req.url.endsWith("/models")) { res.writeHead(200, { "content-type": "application/json" });',
    '      return res.end(JSON.stringify({ data: [{ id: M, downloaded: true, recipe: "llamacpp", size: 2.4, context_length: 32768, labels: ["chat", "tool-calling"] }] })); }',
    '    if (req.url.endsWith("/health")) { res.writeHead(200, { "content-type": "application/json" });',
    '      return res.end(JSON.stringify({ status: "ok", max_models: { llm: 1 }, all_models_loaded: [{ model_name: M, type: "llm", status: "ready", loaded: true }] })); }',
    '    let b = {}; try { b = JSON.parse(raw); } catch {}',
    '    if (b.max_tokens === 8) { res.writeHead(200, { "content-type": "application/json" });',
    '      return res.end(JSON.stringify({ choices: [{ message: { role: "assistant", content: "SIMPLE" } }] })); }',
    '    appendFileSync(log, JSON.stringify({ url: req.url, chars: JSON.stringify(b.messages).length + JSON.stringify(b.tools ?? []).length }) + "\\n");',
    '    if (b.stream) { res.writeHead(200, { "content-type": "text/event-stream" });',
    '      return res.end(\'data: {"choices":[{"delta":{"content":"ok"}}]}\\n\\ndata: [DONE]\\n\\n\'); }',
    '    res.writeHead(200, { "content-type": "application/json" });',
    '    res.end(JSON.stringify({ choices: [{ message: { role: "assistant", content: "served" } }] }));',
    '  });',
    '}).listen(Number(port), "127.0.0.1");',
}, "\n") .. "\n")

local base = 20000 + (time.now_ms() % 15000)
-- 3079-2ykj: on Windows node's local sockets are named pipes, which need a path
-- in the pipe namespace; a ./name.sock listen fails there. Elsewhere the short
-- relative path stays (sun_path, 2793-69kq). Unique per run through `base`.
local WIN = ((proc.run({ argv = { "uname", "-s" }, timeout_ms = 10000 }).stdout or ""):upper():find("MINGW")
    or (proc.run({ argv = { "uname", "-s" }, timeout_ms = 10000 }).stdout or ""):upper():find("MSYS")) ~= nil
local function S(name)
    if WIN then return "\\\\.\\pipe\\tillandsias-router-fixture-" .. tostring(base) .. "-" .. name end
    return "./" .. name .. ".sock"
end
local P_LEM = tostring(base)

-- One router run per configuration: drive.sh <dir> <router> <rport> <lport> <curl> <name> [ENV=V...]
-- posts every <name>-*.req it finds and stores headers and body beside it.
fs.write(REL .. "/drive.sh", table.concat({
    '#!/usr/bin/env bash',
    'export PATH="/usr/bin:/bin:$PATH"',
    'dir="$1"; router="$2"; rp="$3"; lp="$4"; curl="$5"; name="$6"; shift 6',
    'env "$@" OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$lp/api/v1" TILLANDSIAS_EXPERT_SERVE_PORT=1 OPENCODE_ROUTER_CLOUD_FILE="$dir/none.txt" node "$router" 2>"$dir/$name.err" & r=$!',
    'for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$rp/health" >/dev/null 2>&1 && break; sleep 0.1; done',
    'for q in "$dir/$name"-*.req; do b="${q%.req}"; "$curl" -sS -m 20 -D "$b.hdr" -o "$b.body" -H "content-type: application/json" --data-binary "@$q" "http://localhost:$rp/v1/chat/completions"; done',
    'kill "$r" 2>/dev/null; wait "$r" 2>/dev/null; exit 0',
}, "\n") .. "\n")

local function msgs(content) return '[{"role":"user","content":' .. json.encode(content) .. '}]' end
local TOOLS = '[{"type":"function","function":{"name":"read","description":"Read a file","parameters":{"type":"object","properties":{"filePath":{"type":"string"}},"required":["filePath"]}}}]'


local SH = fixture.posix_shell()
local function run(name, port, envs)
    fs.write(REL .. "/lemonade-" .. name .. ".log", "")
    local driver = table.concat({
        'export PATH="/usr/bin:/bin:$PATH"',
        'node "$1/lemonade.mjs" "$2" "$1/lemonade-' .. name .. '.log" 2>/dev/null & l=$!',
        -- relative: sun_path holds 107 bytes and node cuts a longer path silently (2793-69kq)
        'cd "$1" || exit 1',
        -- single quotes: inside double quotes a shell turns the pipe path's leading backslash pair into one
        'node "$1/tray.mjs" ' .. "'" .. S(name) .. "'" .. ' "$1/tray-' .. name .. '.log" 2>/dev/null & t=$!',
        'sleep 0.5',
        'bash "$1/drive.sh" "$1" "$3" "$4" "$2" "$5" ' .. name .. ' "${@:6}"',
        'kill "$l" "$t" 2>/dev/null; wait "$l" "$t" 2>/dev/null; exit 0',
    }, "\n") .. "\n"
    local argv = { SH, "-s", ABS, P_LEM, ROOT .. "/" .. ROUTER, tostring(port), curl }
    for _, e in ipairs(envs) do argv[#argv + 1] = e end
    return proc.run({ argv = argv, stdin = driver, timeout_ms = 120000 })
end

-- A stub tray: listens on <sock>, appends every received line to <log>, answers ok.
fs.write(REL .. "/tray.mjs", table.concat({
    'import net from "node:net";',
    'import { appendFileSync, writeFileSync } from "node:fs";',
    'const [sock, log] = process.argv.slice(2);',
    'writeFileSync(log, "");',
    'net.createServer(c => { let b = ""; c.on("data", d => { b += d; let i;',
    '  while ((i = b.indexOf("\\n")) >= 0) { appendFileSync(log, b.slice(0, i + 1)); b = b.slice(i + 1); c.write("ok:curated-event:ctx.first_turn\\n"); } });',
    '  c.on("end", () => c.end()); }).listen(sock);',
}, "\n") .. "\n")

fs.write(REL .. "/s-1experts.req", '{"model":"tillandsias-experts/spec","messages":' .. msgs("experts first") .. '}')
fs.write(REL .. "/s-2local.req", '{"model":"code","messages":' .. msgs("SYNTHETIC-FIRST-TURN") .. ',"tools":' .. TOOLS .. '}')
fs.write(REL .. "/s-3local.req", '{"model":"code","messages":' .. msgs("second turn") .. '}')
fs.write(REL .. "/s-4local.req", '{"model":"code","messages":' .. msgs("third turn") .. '}')
fs.write(REL .. "/u-1local.req", '{"model":"code","messages":' .. msgs("SYNTHETIC-FIRST-TURN") .. '}')
fs.write(REL .. "/u-2local.req", '{"model":"code","messages":' .. msgs("second turn") .. '}')
fs.write(REL .. "/a-1local.req", '{"model":"code","messages":' .. msgs("SYNTHETIC-FIRST-TURN") .. '}')
run("s", base + 1, { "OPENCODE_ROUTER_METRICS_SOCKET=" .. S("s") })
run("u", base + 2, {})
run("a", base + 3, { "OPENCODE_ROUTER_METRICS_SOCKET=" .. S("nobody-listens") })

local function rd(n) local ok, s = pcall(fs.read, REL .. "/" .. n); return ok and s or "" end
local function hdr(n, h) return (rd(n .. ".hdr"):lower():match("\n" .. (h:gsub("%-", "%%-")) .. ": ([^\r\n]*)")) end
local function lines(s) local t = {}; for l in s:gmatch("[^\n]+") do t[#t + 1] = l end; return t end

local slog = rd("tray-s.log")
-- 2722-eyvg: the same socket also carries one router.decision per local turn, so
-- count by kind; the once-per-process bound on ctx.first_turn stays exact.
local all, sl, dl = lines(slog), {}, {}
for _, l in ipairs(all) do
    local ok, v = pcall(json.parse, l)
    local k = ok and type(v) == "table" and v.kind or nil
    if k == "ctx.first_turn" then sl[#sl + 1] = l elseif k == "router.decision" then dl[#dl + 1] = l end
end
arm("1 ONCE experts + three local turns give exactly one ctx.first_turn event", #sl == 1 and hdr("s-4local", "x-context-chars") ~= nil,
    "first_turn=" .. #sl .. " events=" .. #all .. " s.err=" .. rd("s.err"))
-- 2778-zczq (FORGE-ROUTER-7): the experts turn has its own span, lane=expert.
local lanes = {}
for _, l in ipairs(dl) do
    local ok, v = pcall(json.parse, l)
    local lane = ok and type(v) == "table" and v.lane or "?"
    lanes[lane] = (lanes[lane] or 0) + 1
end
arm("1b DECISION three local turns give three lane=chat router.decision events, the experts turn one lane=expert, and no other kind is sent",
    #dl == 4 and lanes.chat == 3 and lanes.expert == 1 and #all == #sl + #dl,
    "router.decision=" .. #dl .. " chat=" .. tostring(lanes.chat) .. " expert=" .. tostring(lanes.expert) .. " events=" .. #all)
local ev = {}
if #sl == 1 then local ok, v = pcall(json.parse, sl[1]); if ok and type(v) == "table" then ev = v end end
local WANT = { "budget", "chars", "harness", "kind", "model", "over", "profile", "schema_chars", "schema_tokens",
    "session", "token_source", "tokens", "v" }
local keys = {}
for k in pairs(ev) do keys[#keys + 1] = k end
table.sort(keys)
arm("2 FIELDS keys are the ctx.first_turn allowlist; tokens/chars equal the first local turn's headers",
    table.concat(keys, ",") == table.concat(WANT, ",") and ev.v == 1 and ev.kind == "ctx.first_turn"
        and tonumber(ev.tokens) == tonumber(hdr("s-2local", "x-context-tokens") or "")
        and tonumber(ev.chars) == tonumber(hdr("s-2local", "x-context-chars") or ""),
    "keys=" .. table.concat(keys, ",") .. " line=" .. tostring(sl[1]))
local tokens_ok = true
for _, k in ipairs({ "session", "harness", "profile", "model", "token_source" }) do
    local s = ev[k]
    if type(s) ~= "string" or #s == 0 or #s > 128 or s:find("[^%w%._:/%+%-]") then tokens_ok = false end
end
arm("3 NOTEXT the event holds no prompt text and every string is a token",
    #sl == 1 and not slog:find("SYNTHETIC", 1, true) and not slog:find("second turn", 1, true) and not slog:find("experts first", 1, true) and tokens_ok, tostring(sl[1]))
arm("4 UNSET unset: the stub socket received nothing though local turns ran",
    rd("tray-u.log") == "" and hdr("u-2local", "x-context-chars") ~= nil, "log=" .. rd("tray-u.log"))
arm("5 ABSENT a socket nobody listens on: the turn is still served",
    hdr("a-1local", "x-context-chars") ~= nil and rd("a-1local.body"):find("served", 1, true) ~= nil,
    "hdr=" .. rd("a-1local.hdr") .. " err=" .. rd("a.err"))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
