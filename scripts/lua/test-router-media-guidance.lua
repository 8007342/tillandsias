-- @env PATH
-- @trace order:2711-iykj, spec:inference-policy-router
--
-- test-router-media-guidance.lua — does a LOCAL model ever see the forge's
-- media lines? The real images/default/opencode-router.mjs runs under node
-- against a stub Lemonade that logs every body it receives (no live model, no
-- GPU). The guidance is the one the forge-start step renders: the shipped
-- forge-agent-guidance.md plus forge-media-lines.lua's lines for the
-- linux-media CAP fixture.
--   1 CHAT     a first chat turn as OpenCode composes it (system = the forge
--              guidance, AGENTS.md) reaches the local model with every media
--              line intact: the router forwards it, it does not trim
--   2 BUDGET   under the windows profile's 8192-token first-turn budget the
--              same turn is still forwarded (the guidance is not what trips it)
--   3 DELEGATE /v1/delegate composes its own request from the task alone; with
--              media-capabilities.txt present the body that reaches the model
--              carries the media lines (2711-iykj; before it, none)
--   4 NONE     with no media-capabilities.txt a delegated body has no media line
--
-- node is needed (every arm is live against the router); none: could-not-run.
-- Usage: tillandsias-plan script run scripts/lua/test-router-media-guidance.lua
-- Verdict: ok:router-media-guidance:<n> arms | violation:router-media-guidance:<n>-failed

local NAME = "router-media-guidance"
local fixture = require("common.fixture")
local ROOT = fixture.repo_root()
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (every arm runs the router)") end
local SH = fixture.posix_shell()
local curl = fixture.which and fixture.which("curl") or "curl"

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local REL = "target/plan-scratch/router-media-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

-- The guidance the forge-start step renders for a forge with media models.
local MEDIA = load(fs.read("images/default/config-overlay/mcp/forge-media-lines.lua"), "=forge-media-lines", "t")()
local cap = json.parse(fs.read("scripts/lua/testdata/render-surfaces/linux-media.json"))
local LINES = MEDIA.lines(cap)
if #LINES == 0 then verdict.could_not_run(NAME, "the linux-media fixture renders no media line") end
local BLOCK = table.concat(LINES, "\n") .. "\n"
local GUIDANCE = (fs.read("images/default/config-overlay/mcp/forge-agent-guidance.md") or ""):gsub("\n*$", "\n")
    .. "\n## Media tools in this forge\n\n" .. BLOCK
fs.mkdir(REL .. "/with"); fs.mkdir(REL .. "/without")
fs.write(REL .. "/with/media-capabilities.txt", BLOCK)

local MODEL = "Qwen3-4B-GGUF"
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
    '      return res.end(JSON.stringify({ status: "ok", max_models: { llm: 1 }, all_models_loaded: [{ model_name: M, type: "llm", status: "ready" }] })); }',
    '    let b = {}; try { b = JSON.parse(raw); } catch {}',
    '    if (b.max_tokens === 8) { res.writeHead(200, { "content-type": "application/json" });',
    '      return res.end(JSON.stringify({ choices: [{ message: { role: "assistant", content: "SIMPLE" } }] })); }',
    '    appendFileSync(log, JSON.stringify({ url: req.url, messages: b.messages }) + "\\n");',
    '    res.writeHead(200, { "content-type": "application/json" });',
    '    res.end(JSON.stringify({ choices: [{ message: { role: "assistant", content: "served" } }] }));',
    '  });',
    '}).listen(Number(port), "localhost");',
}, "\n") .. "\n")

local base = 20000 + (time.now_ms() % 15000)
-- run <name> <rport> <lport> <path> <req> [ENV=V...]: one router, one request.
local DRIVER = table.concat({
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; router="$2"; curl="$3"; name="$4"; rp="$5"; lp="$6"; path="$7"; shift 7',
    ': > "$d/$name.log"',
    'node "$d/lemonade.mjs" "$lp" "$d/$name.log" 2>/dev/null & l=$!',
    'env "$@" OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://localhost:$lp/api/v1" TILLANDSIAS_EXPERT_SERVE_PORT=1 OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" OPENCODE_ROUTER_MODEL_CODE=' .. MODEL .. ' node "$router" 2>"$d/$name.err" & r=$!',
    'for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$rp/health" >/dev/null 2>&1 && break; sleep 0.1; done',
    '"$curl" -sS -m 20 -D "$d/$name.hdr" -o "$d/$name.body" -H "content-type: application/json" --data-binary "@$d/$name.req" "http://localhost:$rp$path"',
    'kill "$r" "$l" 2>/dev/null; wait "$r" "$l" 2>/dev/null; exit 0',
}, "\n") .. "\n"
local function run(name, n, path, req, envs)
    fs.write(REL .. "/" .. name .. ".req", req)
    local argv = { SH, "-s", ABS, ROOT .. "/images/default/opencode-router.mjs", curl, name,
        tostring(base + 2 * n), tostring(base + 2 * n + 1), path }
    for _, e in ipairs(envs or {}) do argv[#argv + 1] = e end
    proc.run({ argv = argv, stdin = DRIVER, timeout_ms = 120000 })
    local ok, log = pcall(fs.read, REL .. "/" .. name .. ".log")
    local bodies = {}
    for line in ((ok and log) or ""):gmatch("[^\n]+") do
        local okp, v = pcall(json.parse, line)
        if okp then bodies[#bodies + 1] = v end
    end
    return bodies
end
local function all_lines_in(messages)
    local text = json.encode(messages or {})
    for _, l in ipairs(LINES) do if not text:find(json.encode(l):sub(2, -2), 1, true) then return false, l end end
    return true
end
local function has_media(messages) return json.encode(messages or {}):find("media: ", 1, true) ~= nil end
local function err(name) local ok, s = pcall(fs.read, REL .. "/" .. name .. ".err"); return ok and s or "" end

local TURN = json.encode({ model = "lemonade-router/code", stream = false, messages = {
    { role = "system", content = GUIDANCE },
    { role = "user", content = "Make me an image of a bromeliad." } } })

-- 1 CHAT
local b1 = run("chat", 1, "/v1/chat/completions", TURN, {})
local ok1, miss1 = all_lines_in(b1[1] and b1[1].messages)
arm("1 CHAT the first turn reaches the local model with every media line", #b1 == 1 and ok1, (miss1 or "") .. " bodies=" .. #b1 .. " " .. err("chat"))

-- 2 BUDGET (windows profile)
local b2 = run("budget", 2, "/v1/chat/completions", TURN, { "OPENCODE_ROUTER_HOST_PROFILE=windows" })
local ok2 = all_lines_in(b2[1] and b2[1].messages)
arm("2 BUDGET under the windows first-turn budget the turn is forwarded intact", #b2 == 1 and ok2, "bodies=" .. #b2 .. " " .. err("budget"))

-- 3 DELEGATE with media lines
local DEL = json.encode({ role = "CODE", task = "Can you make an image of a bromeliad?", excerpt_ids = {} })
local b3 = run("delegate", 3, "/v1/delegate", DEL, { "TILLANDSIAS_FORGE_GUIDANCE_DIR=" .. ABS .. "/with" })
local ok3, miss3 = all_lines_in(b3[1] and b3[1].messages)
arm("3 DELEGATE a delegated body carries every media line", #b3 == 1 and ok3, (miss3 or "") .. " bodies=" .. #b3 .. " " .. err("delegate"))

-- 4 NONE
local b4 = run("none", 4, "/v1/delegate", DEL, { "TILLANDSIAS_FORGE_GUIDANCE_DIR=" .. ABS .. "/without" })
arm("4 NONE no media file: a delegated body has no media line", #b4 == 1 and not has_media(b4[1] and b4[1].messages), "bodies=" .. #b4 .. " " .. err("none"))

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1, "  failed: " .. table.concat(failed, "; ")) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
