#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2694-na4q, spec:inference-policy-router
--
-- test-router-meter-dump.lua — OPENCODE_ROUTER_METER_DUMP (2694-na4q): when set,
-- the router writes the FIRST metered local turn of its process to
-- <dir>/<ts>-<sha8>.json as {chars, schema_chars, model, body}, mode 0600.
-- The body holds prompt text, so it is opt-in: unset means nothing is written.
--   1 WRITTEN   set: exactly one file; its fields match the turn and its chars
--               equals that turn's x-context-chars header
--   2 FIRSTONLY set: a second and third local turn add no file
--   3 NOEXPERTS an experts turn sent first is not the one dumped (it is not metered)
--   4 MODE      the file is 0600 (skipped, and named, where the filesystem has
--               no POSIX modes: Windows/MSYS)
--   5 UNSET     unset: the would-be dump dir stays empty after local turns
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-meter-dump.lua
-- Verdict: ok:router-meter-dump:<n> arms | violation:router-meter-dump:<n>-failed

local NAME = "router-meter-dump"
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

local REL = "target/plan-scratch/router-dump-" .. tostring(time.now_ms())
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
-- run D: dump set. The experts turn goes first (glob order), then three local turns.
fs.mkdir(REL .. "/dump-d"); fs.mkdir(REL .. "/dump-u")
fs.write(REL .. "/d-1experts.req", '{"model":"tillandsias-experts/spec","messages":' .. msgs("experts first") .. '}')
fs.write(REL .. "/d-2local.req", '{"model":"code","messages":' .. msgs("SYNTHETIC-FIRST-TURN") .. ',"tools":' .. TOOLS .. '}')
fs.write(REL .. "/d-3local.req", '{"model":"code","messages":' .. msgs("second turn") .. '}')
fs.write(REL .. "/d-4local.req", '{"model":"code","messages":' .. msgs("third turn") .. '}')
-- run U: dump unset, a would-be dir that must stay empty
fs.write(REL .. "/u-1local.req", '{"model":"code","messages":' .. msgs("SYNTHETIC-FIRST-TURN") .. '}')
fs.write(REL .. "/u-2local.req", '{"model":"code","messages":' .. msgs("second turn") .. '}')
run("d", base + 1, { "OPENCODE_ROUTER_METER_DUMP=" .. ABS .. "/dump-d" })
run("u", base + 2, { "OPENCODE_ROUTER_CLOUD_FILE=" .. ABS .. "/dump-u/none.txt" })

local function rd(n) local ok, s = pcall(fs.read, REL .. "/" .. n); return ok and s or "" end
local function hdr(n, h) return (rd(n .. ".hdr"):lower():match("\n" .. (h:gsub("%-", "%%-")) .. ": ([^\r\n]*)")) end
local function listdir(d)
    local r = proc.run({ argv = { SH, "-s", d }, stdin = 'export PATH="/usr/bin:/bin:$PATH"; cd "$1" && for f in *; do [ -e "$f" ] && printf "%s %s\n" "$(stat -c %a "$f" 2>/dev/null || stat -f %Lp "$f" 2>/dev/null || echo ?)" "$f"; done; uname -s\n', timeout_ms = 30000 })
    local files, uname = {}, ""
    for line in (r.stdout or ""):gmatch("[^\n]+") do
        local mode, f = line:match("^(%S+) (.+)$")
        if mode and f then files[#files + 1] = { mode = mode, name = f } else uname = line end
    end
    return files, uname
end

local dfiles, uname = listdir(ABS .. "/dump-d")
local dump = nil
if #dfiles == 1 then local ok, v = pcall(json.parse, rd("dump-d/" .. dfiles[1].name)); if ok then dump = v end end
local body = dump and dump.body or {}
local first_msg = (((body.messages or {})[1]) or {}).content
arm("1 WRITTEN set: one file {chars, schema_chars, model, body}; chars = the turn's x-context-chars",
    dump ~= nil and dump.model == MODEL and first_msg == "SYNTHETIC-FIRST-TURN"
        and tonumber(dump.chars) == tonumber(hdr("d-2local", "x-context-chars") or "")
        and tonumber(dump.schema_chars) == #TOOLS and dfiles[1].name:match("^%d+%-%x%x%x%x%x%x%x%x%.json$") ~= nil,
    "files=" .. #dfiles .. " name=" .. tostring(dfiles[1] and dfiles[1].name) .. " hdr=" .. tostring(hdr("d-2local", "x-context-chars")) .. " d.err=" .. rd("d.err"))
arm("2 FIRSTONLY later local turns add no file", #dfiles == 1 and hdr("d-4local", "x-context-chars") ~= nil,
    "files=" .. #dfiles)
arm("3 NOEXPERTS the experts turn sent first is not the dump", first_msg ~= "experts first" and dump ~= nil,
    "first=" .. tostring(first_msg))
if uname:match("MINGW") or uname:match("MSYS") or uname:match("CYGWIN") then
    out.line("skip: 4 MODE — " .. uname .. " has no POSIX file modes (named, not passed)")
else
    arm("4 MODE the dump is 0600", #dfiles == 1 and dfiles[1].mode == "600", "mode=" .. tostring(dfiles[1] and dfiles[1].mode))
    -- 4b CONTROL (2731-zf49): the probe reads a real mode on this OS. A planted
    -- 0644 file must read 644; GNU-only `stat -c` read "?" on darwin, which no
    -- dump mode could ever match.
    fs.mkdir(REL .. "/mode-ctl")
    fs.write(REL .. "/mode-ctl/planted", "x")
    proc.run{ argv = { "chmod", "0644", ABS .. "/mode-ctl/planted" } }
    local cfiles = listdir(ABS .. "/mode-ctl")
    arm("4b CONTROL a planted 0644 file reads 644, so a non-0600 dump is refused",
        #cfiles == 1 and cfiles[1].mode == "644", "mode=" .. tostring(cfiles[1] and cfiles[1].mode))
end
local ufiles = listdir(ABS .. "/dump-u")
arm("5 UNSET unset: nothing written (the dir stays empty) though local turns ran",
    #ufiles == 0 and hdr("u-2local", "x-context-chars") ~= nil, "files=" .. #ufiles .. " hdr=" .. rd("u-2local.hdr"))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
