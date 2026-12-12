-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:737-zcj5, order:741-t66e, order:741-2izr, order:741-na2c, order:770-f6u4, order:2826-xpwu
--
-- test-mcp-expert-health.lua — scripts/lua/check-mcp-expert-health.lua over
-- scripted MCP servers. Ported from the .sh's embedded `fixture` mode
-- (2826-xpwu); every scenario and expectation is the .sh's.
--
-- Each fake server is a tiny sh loop that answers `initialize` (and, when
-- given, `tools/call`) with a fixed frame, so the probe's whole judgement — a
-- valid InitializeResult, then a valid tool answer — is exercised without a
-- live expert. The ADVERSARIAL scenarios are frames that LOOK healthy to a
-- grep (they contain "result") but are not; each must read as DOWN.
--
-- Output: one `ok:` / `FAIL:` line per scenario, then
--   ok: all mcp-expert-health scenarios passed   (the litmus reads it)
--   ok:mcp-expert-health:<n> | violation:mcp-expert-health:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("mcp-expert-health")
local ROOT = fixture.repo_root()
local RUNNER = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or env.get("TILLANDSIAS_PLAN_BIN") or ""
if RUNNER == "" then RUNNER = fixture.plan_binary() end
if RUNNER == "" then T:skip("no-plan-binary") end
local SUBJECT = ROOT .. "/scripts/lua/check-mcp-expert-health.lua"
local W = T:scratch()
local D = W.abs
local LOG, REG = D .. "/health.jsonl", D .. "/reg.json"

local OK_FRAME = '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"fixture","version":"1.0.0"}}}'
local TOOL_FRAME = '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"expert_capability: now=plan-answer after_relaunch=plan-answer skew=none blocked_capabilities=- lost_on_relaunch=-"}]}}'
local TOOL_ERR_FRAME = '{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"exec failed"}}'
local TOOL_BINERR_FRAME = '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"ERROR: the tillandsias-plan binary is not installed."}]}}'

-- a server that answers initialize, and tools/call when a frame is given
local function loop_srv(file, init, tool, banner)
    local l = { "#!/bin/sh" }
    if banner then l[#l + 1] = 'i=0; while [ $i -lt 120 ]; do printf "%s\\n" "INFO banner padding padding padding padding padding padding padding"; i=$((i+1)); done' end
    l[#l + 1] = "while IFS= read -r _l; do"
    l[#l + 1] = '  case "$_l" in'
    l[#l + 1] = "    *'\"method\":\"initialize\"'*) printf '%s\\n' '" .. init .. "' ;;"
    if tool then l[#l + 1] = "    *'\"method\":\"tools/call\"'*) printf '%s\\n' '" .. tool .. "' ;;" end
    l[#l + 1] = "  esac"
    l[#l + 1] = "done"
    fs.write(W.rel .. "/" .. file, table.concat(l, "\n") .. "\n")
    return D .. "/" .. file
end
local OK = loop_srv("ok.sh", OK_FRAME, TOOL_FRAME)
local HSERR = loop_srv("hserr.sh", OK_FRAME, TOOL_ERR_FRAME)
local HSMUTE = loop_srv("hsmute.sh", OK_FRAME, nil)
local BINERR = loop_srv("binerr.sh", OK_FRAME, TOOL_BINERR_FRAME)
local CHATTY = loop_srv("chatty.sh", OK_FRAME, TOOL_FRAME, true)
fs.write(W.rel .. "/envsrv.sh", '#!/bin/sh\n[ "$FIXTURE_MARKER" = ok ] || exit 1\nexec sh \'' .. OK .. "'\n")
fs.write(W.rel .. "/fakebash.sh", "#!/bin/sh\nshift $# 2>/dev/null || true\nexec sh '" .. OK .. "'\n")
T:must{ "chmod", "+x", D .. "/fakebash.sh" }

local function srv(cmd, arg) return { command = cmd, args = json.array({ arg }) } end
local function reg(a, b) return json.encode({ mcpServers = { ["forge-plan"] = a, ["project-info"] = b } }) end
local S = {
    ok = srv("sh", OK), chatty = srv("sh", CHATTY), hserr = srv("sh", HSERR), hsmute = srv("sh", HSMUTE), binerr = srv("sh", BINERR),
    env = { command = "sh", args = json.array({ D .. "/envsrv.sh" }), env = { FIXTURE_MARKER = "ok" } },
    cred = { command = "sh", args = json.array({ OK }), env = { FIXTURE_TOKEN = "x" } },
    err = srv("echo", '{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"init failed","data":"no \\"result\\" available"}}'),
    null = srv("echo", '{"jsonrpc":"2.0","id":1,"result":null}'),
    empty = srv("echo", '{"jsonrpc":"2.0","id":1,"result":{}}'),
    log = srv("echo", 'INFO starting up, no "result" yet'),
    bad = { command = "false" },
}

-- run the subject over a registration; -> verdict line, exit code
local function subject(regjson, extra)
    fs.write(W.rel .. "/reg.json", regjson)
    fs.write(W.rel .. "/health.jsonl", "")
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_MCP_REGISTRATION = REG,
        TILLANDSIAS_EXPERT_HEALTH_LOG = LOG, TILLANDSIAS_MCP_PROBE_TIMEOUT = "5" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = T:run{ RUNNER, "script", "run", SUBJECT, cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 120000 }
    local lines = text.lines(text.trim(r.stdout or ""))
    return lines[#lines] or "", r.code, r.stdout or ""
end
local function health() return fs.read(W.rel .. "/health.jsonl") or "" end
local function has(s, p) return s:find(p, 1, true) ~= nil end
local function case(name, regjson, want_v, want_rc)
    local v, rc = subject(regjson)
    T:arm(name .. " (" .. v .. " rc=" .. tostring(rc) .. ")", v == want_v and rc == want_rc, "expected '" .. want_v .. "' rc=" .. want_rc)
end

case("healthy-both-answer (also pins args are honoured)", reg(S.ok, S.ok), "ok:experts-healthy", 0)
case("outage-both-down", reg(S.bad, S.bad), "down:forge-plan,project-info", 1)
case("partial-outage-names-only-the-down-one", reg(S.ok, S.bad), "down:project-info", 1)
case("absent-registration-names-no-expected-expert", '{"mcpServers":{"git-tools":{"command":"true"}}}', "absent:not-registered", 2)
case("ADVERSARIAL error-frame-embedding-the-word-result is DOWN", reg(S.err, S.ok), "down:forge-plan", 1)
case("ADVERSARIAL result-null is DOWN (not a valid InitializeResult)", reg(S.null, S.ok), "down:forge-plan", 1)
case("ADVERSARIAL plain-log-line-containing-result is DOWN", reg(S.log, S.log), "down:forge-plan,project-info", 1)
case("ADVERSARIAL empty-result-object is DOWN (missing required fields)", reg(S.empty, S.ok), "down:forge-plan", 1)
case("chatty-banner-then-valid-frame is HEALTHY (no byte truncation)", reg(S.chatty, S.ok), "ok:experts-healthy", 0)
case("registration-env-is-honoured (absent env would read as an outage)", reg(S.env, S.ok), "ok:experts-healthy", 0)
case("ADVERSARIAL malformed-args-string is DOWN not absent", reg({ command = "echo", args = "not-an-array" }, S.ok), "down:forge-plan", 1)
case("ADVERSARIAL non-string-command is DOWN not absent", reg({ command = 42 }, S.ok), "down:forge-plan", 1)
case("ADVERSARIAL handshake-then-tools-call-ERROR is DOWN (tool-call depth)", reg(S.hserr, S.ok), "down:forge-plan", 1)
case("ADVERSARIAL handshake-then-SILENCE on tools/call is DOWN", reg(S.hsmute, S.ok), "down:forge-plan", 1)
case("ADVERSARIAL valid-frame-carrying-wrapper-exec-error-text is DOWN (pinned grammar, the 2026-08-16 live shape)", reg(S.binerr, S.ok), "down:forge-plan", 1)

-- NEW in the port (2826-xpwu): the runner never hands a child a credential-shaped env
-- name (2029-39bt). Such a registration must read DOWN at the registration stage,
-- one well-formed verdict, never a script error.
do
    local v2, rc2 = subject(reg(S.cred, S.ok))
    local h2 = health()
    T:arm("credential-shaped registration env is DOWN at the registration stage, not a script error (" .. v2 .. " rc=" .. tostring(rc2) .. ")",
        v2 == "down:forge-plan" and rc2 == 1 and has(h2, '"server":"forge-plan","state":"down"') and has(h2, '"stage":"registration"'), h2)
end

subject(reg(S.hserr, S.bad))
local h = health()
T:arm("stage-tokens-separate-handshake-dead-from-tool-call-dead",
    has(h, '"server":"forge-plan","state":"down"') and has(h, '"stage":"tool-call"') and has(h, '"stage":"handshake"'), h)

local bash_srv = { command = "bash", args = json.array({ OK }) }
local v = subject(reg(bash_srv, bash_srv), { TILLANDSIAS_MCP_PROBE_OS = "MINGW64_NT-fixture", TILLANDSIAS_MCP_HARNESS_BASH = D .. "/fakebash.sh" })
h = health()
T:arm("launcher-fidelity-rewrites-bash-and-records-choice (" .. v .. ")", has(h, '"launcher":"' .. D .. '/fakebash.sh"'), h)

subject(reg(S.ok, S.ok), { TILLANDSIAS_MCP_PROBE_OS = "Linux" })
h = health()
T:arm("launcher-recorded-verbatim-off-windows", has(h, '"launcher":"sh"'), h)

local _, _, so = subject(reg(S.ok, S.ok))
local n = 0
for _, l in ipairs(text.lines(so)) do
    if l == "ok:experts-healthy" or l:match("^down:[a-z0-9-]+[a-z0-9,-]*$") or l == "absent:not-registered" or l:match("^skip:[a-z0-9-]+$") then n = n + 1 end
end
-- every stdout line is counted, so a second well-formed line is visible
T:arm("grammar-exactly-one-line", n == 1 and #text.lines(text.trim(so)) == 1, "well-formed lines=" .. n .. " in: " .. so)

subject(reg(S.bad, S.ok))
h = health()
T:arm("health-log-records-both-states", has(h, '"server":"forge-plan","state":"down"') and has(h, '"server":"project-info","state":"up"'), h)

if #T.failed == 0 then out.line("ok: all mcp-expert-health scenarios passed") end
T:finish({ ok = function(k) return "ok:mcp-expert-health:" .. k end })
