#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2691-pmru, spec:inference-policy-router
--
-- test-router-context-meter.lua — the forge router (opencode-router.mjs) meters
-- the body it forwards on every LOCAL turn and says so in eight headers (the
-- contract agreed with yoga's B0 meter, 2685-8mn5):
--   x-context-chars          JSON(messages)+JSON(tools) length, the router's own count
--   x-context-schema-chars   JSON(tools) length
--   x-context-tokens         estimated or calibrated tokens for the whole body
--   x-context-schema-tokens  the same for the tools
--   x-context-token-source   est-chars/3 | calibrated:<model>
--   x-context-budget         the profile's first-turn budget in tokens (0 = none)
--   x-context-profile        the role-map profile name
--   x-context-over           0 | 1
-- Arms (live, against a stub Lemonade that records what reaches it):
--   1 HEADERS   a plain turn carries all eight; chars matches the body the
--               router forwarded, and schema-chars is 2 for no tools ("[]")
--   2 TOOLS     a tool-carrying turn: schema-chars is JSON(tools), tokens >= ceil(chars/3)
--   3 STREAM    a streamed turn carries the headers too
--   4 PROFILE   OPENCODE_ROUTER_HOST_PROFILE=windows -> budget 8192, profile windows
--   5 OVER-EST  over budget on the chars/3 ESTIMATE only: reported (over=1) and
--               still forwarded, because an estimate never refuses a turn
--               (yoga: chars/3 under-counts tool turns by 51% on Qwen3-4B)
--   6 OVER-CAL  over budget on a CALIBRATED count: a typed explain() answer that
--               names the budget, headers present, and Lemonade never sees the turn
--   7 EXPERTS   a tillandsias-experts/* turn carries no x-context-* header
--               (expert-serve owns its own context)
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-context-meter.lua
-- Verdict: ok:router-context-meter:<n> arms | violation:router-context-meter:<n>-failed

local NAME = "router-context-meter"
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

local REL = "target/plan-scratch/router-meter-" .. tostring(time.now_ms())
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
local BIG = string.rep("lorem ipsum dolor sit amet ", 1400) -- ~37.8k chars: ~12.6k est tokens, over 8192

-- run A: default profile (no budget) — plain, tools, stream
fs.write(REL .. "/a-plain.req", '{"model":"code","messages":' .. msgs("write a function") .. '}')
fs.write(REL .. "/a-tools.req", '{"model":"code","messages":' .. msgs("read src/config.lua") .. ',"tools":' .. TOOLS .. '}')
fs.write(REL .. "/a-stream.req", '{"model":"code","stream":true,"messages":' .. msgs("write a function") .. '}')
fs.write(REL .. "/a-xexperts.req", '{"model":"tillandsias-experts/spec","messages":' .. msgs("q") .. '}')
-- run B: windows profile, estimate only — a small turn and an over-budget turn
fs.write(REL .. "/b-small.req", '{"model":"code","messages":' .. msgs("write a function") .. '}')
fs.write(REL .. "/b-big.req", '{"model":"code","messages":' .. msgs(BIG) .. '}')
-- run C: windows profile with a calibration for the model — the over-budget turn
fs.write(REL .. "/c-big.req", '{"model":"code","messages":' .. msgs(BIG) .. '}')
fs.write(REL .. "/calibration.json", json.encode({ models = { [MODEL] = { chars_per_token = 4.0, tool_base_tokens = 120, per_tool_tokens = 20 } } }))

local SH = fixture.posix_shell()
local function run(name, port, envs)
    fs.write(REL .. "/lemonade-" .. name .. ".log", "")
    local driver = table.concat({
        'export PATH="/usr/bin:/bin:$PATH"',
        'node "$1/lemonade.mjs" "$2" "$1/lemonade-' .. name .. '.log" 2>/dev/null & l=$!',
        'sleep 0.5',
        'bash "$1/drive.sh" "$1" "$3" "$4" "$2" "$5" ' .. name .. ' "${@:6}"',
        'kill "$l" 2>/dev/null; wait "$l" 2>/dev/null; exit 0',
    }, "\n") .. "\n"
    local argv = { SH, "-s", ABS, P_LEM, ROOT .. "/" .. ROUTER, tostring(port), curl }
    for _, e in ipairs(envs) do argv[#argv + 1] = e end
    return proc.run({ argv = argv, stdin = driver, timeout_ms = 120000 })
end
local ra = run("a", base + 1, { "OPENCODE_ROUTER_HOST_PROFILE=" })
local rb = run("b", base + 2, { "OPENCODE_ROUTER_HOST_PROFILE=windows" })
local rc = run("c", base + 3, { "OPENCODE_ROUTER_HOST_PROFILE=windows", "OPENCODE_ROUTER_CALIBRATION_FILE=" .. ABS .. "/calibration.json" })

local function rd(n) local ok, s = pcall(fs.read, REL .. "/" .. n); return ok and s or "" end
-- header names carry "-", a Lua pattern operator: escape before matching
local function hdr(n, h) return (rd(n .. ".hdr"):lower():match("\n" .. (h:gsub("%-", "%%-")) .. ": ([^\r\n]*)")) end
local function forwarded(name)
    local t = {}
    for line in rd("lemonade-" .. name .. ".log"):gmatch("[^\n]+") do
        local ok, e = pcall(json.parse, line); if ok and type(e) == "table" then t[#t + 1] = e end
    end
    return t
end
local diag = " | a.err=" .. rd("a.err") .. " rc=" .. tostring(ra.code) .. " " .. (ra.stderr or "")
local KEYS = { "x-context-chars", "x-context-schema-chars", "x-context-tokens", "x-context-schema-tokens",
    "x-context-token-source", "x-context-budget", "x-context-profile", "x-context-over" }
local function all_present(n)
    local miss = {}
    for _, k in ipairs(KEYS) do if hdr(n, k) == nil then miss[#miss + 1] = k end end
    return #miss == 0, table.concat(miss, ",")
end

-- 1 headers on a plain turn; chars equals what Lemonade received
local fa = forwarded("a")
local plain_chars = fa[1] and fa[1].chars
local ok1, miss1 = all_present("a-plain")
arm("1 HEADERS a plain local turn carries all eight x-context-* headers; chars = the forwarded body's count",
    ok1 and plain_chars ~= nil and tonumber(hdr("a-plain", "x-context-chars")) == plain_chars
        and hdr("a-plain", "x-context-schema-chars") == "2" and hdr("a-plain", "x-context-over") == "0"
        and hdr("a-plain", "x-context-token-source") == "est-chars/3",
    "missing=" .. miss1 .. " fwd_chars=" .. tostring(plain_chars) .. " hdr=" .. rd("a-plain.hdr") .. diag)

-- 2 tools
local tc = tonumber(hdr("a-tools", "x-context-chars") or "")
local ts = tonumber(hdr("a-tools", "x-context-schema-chars") or "")
local tt = tonumber(hdr("a-tools", "x-context-tokens") or "")
arm("2 TOOLS schema-chars is JSON(tools); tokens >= ceil(chars/3)",
    ts == #TOOLS and tc ~= nil and tt ~= nil and tt >= math.ceil(tc / 3)
        and tonumber(hdr("a-tools", "x-context-schema-tokens") or "") ~= nil,
    "hdr=" .. rd("a-tools.hdr"))

-- 3 stream
local ok3, miss3 = all_present("a-stream")
arm("3 STREAM a streamed local turn carries the headers", ok3 and rd("a-stream.body"):find("[DONE]", 1, true) ~= nil,
    "missing=" .. miss3 .. " hdr=" .. rd("a-stream.hdr"))

-- 4 profile
arm("4 PROFILE windows -> budget 8192, profile windows; default profile -> budget 0",
    hdr("b-small", "x-context-budget") == "8192" and hdr("b-small", "x-context-profile") == "windows"
        and hdr("a-plain", "x-context-budget") == "0",
    "b=" .. rd("b-small.hdr") .. " a.budget=" .. tostring(hdr("a-plain", "x-context-budget")) .. " b.err=" .. rd("b.err"))

-- 5 over on an estimate: reported, still forwarded
local fb = forwarded("b")
local big_forwarded = false
for _, e in ipairs(fb) do if e.chars > 30000 then big_forwarded = true end end
arm("5 OVER-EST over budget on the chars/3 estimate is reported (over=1) and still forwarded",
    hdr("b-big", "x-context-over") == "1" and hdr("b-big", "x-context-token-source") == "est-chars/3"
        and big_forwarded and rd("b-big.body"):find("served", 1, true) ~= nil,
    "hdr=" .. rd("b-big.hdr") .. " forwarded=" .. #fb .. " body=" .. rd("b-big.body"):sub(1, 200))

-- 6 over on a calibrated count: refused with a typed answer, never forwarded
local fc = forwarded("c")
local cb = rd("c-big.body")
arm("6 OVER-CAL over budget on a calibrated count -> typed explain() naming the budget; Lemonade never sees it",
    #fc == 0 and hdr("c-big", "x-context-over") == "1"
        and (hdr("c-big", "x-context-token-source") or ""):find("calibrated:" .. MODEL:lower(), 1, true) ~= nil
        and cb:find("8192", 1, true) ~= nil and cb:find("chat.completion", 1, true) ~= nil,
    "forwarded=" .. #fc .. " hdr=" .. rd("c-big.hdr") .. " body=" .. cb:sub(1, 300) .. " c.err=" .. rd("c.err"))

-- 7 experts turns are not metered
arm("7 EXPERTS a tillandsias-experts/* turn carries no x-context-* header",
    rd("a-xexperts.hdr") ~= "" and not rd("a-xexperts.hdr"):lower():find("x-context-", 1, true),
    "hdr=" .. rd("a-xexperts.hdr"))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
