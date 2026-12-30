#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_MCP_SURFACE_STAMP TILLANDSIAS_EXPERT_HEALTH_LOG TILLANDSIAS_MCP_SURFACE_MAX_AGE TILLANDSIAS_MCP_SURFACE_NOW TILLANDSIAS_AGENT_ID TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:801-m9tk, order:737-zcj5, order:770-f6u4, order:531, order:1125-92xa, order:2761-h4fg
-- @trace invariant:plan_is_queried_via_mcp_server_avoiding_heuristic_parsing
--
-- check-mcp-surface.lua — does the AGENT actually have the experts, or does the
-- handshake merely say the servers are alive? Ported from
-- scripts/check-mcp-surface.sh (2761-h4fg, shell-to-lua): every check/attest
-- verdict line and exit is the .sh's. Its in-file `fixture` mode is
-- scripts/lua/test-mcp-surface.lua, which runs it against this file and the
-- pre-port .sh side by side.
--
-- THE DEFECT (order-531 shape, third recurrence). For three consecutive windows
-- cycles (2026-08-15..17) check-mcp-expert-health printed ok:experts-healthy
-- while NOT ONE mcp__forge-plan__* / mcp__project-info__* tool was on the
-- session's tool surface. The probe was answering a different question:
--   HANDSHAKE  "if I launch the registered command, does it serve MCP?"
--              script-observable, falsifiable, covered by the probe.
--   SURFACE    "did THIS agent session get those tools bound?"
--              not observable from a subprocess at all.
-- So the fact is split along what is knowable: the PROBE measures the
-- handshake, the CYCLE ATTESTS the surface (`attest exposed|unexposed`), and
-- this check JOINS them. The attestation is exactly as trustworthy as the
-- agent writing it; what it buys is that the state becomes SAYABLE
-- (unexposed:handshake-ok), that silence reads unattested and never ok:, and
-- that a stale claim expires. It cannot catch an agent attesting `exposed`
-- while holding no tools; that residual is stated, not papered over.
--
-- GRAMMAR (exactly one line on stdout):
--   ok:surface-exposed                handshake ok AND the cycle attests exposure (0)
--   unexposed:handshake-ok            servers healthy, tools absent from the session (1)
--   down:<csv>                        the handshake itself failed (2)
--   absent:not-registered             no expected expert registered here (2)
--   unattested:no-surface-claim       no attestation this cycle (3)
--   unattested:surface-claim-stale    the claim predates the freshness window (3)
--   skip:no-health-log                the handshake probe has not run yet (3)
--   attest: ok:surface-attested:<claim> (0) | refused:attest-needs-a-claim:usage:... (2)
--           | refused:attest-unwritable-stamp (2)
-- ADVISORY, NEVER A GATE: the exit code is for branching, not for failing a cycle.
--
-- NAMED DIFFERENCES from the .sh: `show` prints the stamp (or its absence line)
-- then ok:mcp-surface-show, because the runner requires a verdict; a usage
-- error prints refused:usage on stdout (the .sh: stderr only; both exit 2);
-- an unresolvable health-log path adds refused:metrics:unresolvable-log-path
-- on stdout too (the .sh: stderr only; both exit 2).
--
-- THE HEALTH-LOG PATH (1125-92xa, 890-t9pu): the reader and the writer
-- (check-mcp-expert-health.lua) must resolve one path. The .sh sourced
-- scripts/metrics-log-path.sh; the runner refuses a bash child, so this asks
-- the plan binary's `metrics-log-path`, the Rust mirror of that rule which
-- test-metrics-log-path-agreement.lua holds equal to it. When it cannot be
-- asked, this refuses exactly as the .sh did (refused:metrics:... on stderr,
-- exit 2) rather than guessing /tmp.
--
-- Seams: TILLANDSIAS_MCP_SURFACE_STAMP (attestation path, default
-- <git-dir>/tillandsias-mcp-surface), TILLANDSIAS_EXPERT_HEALTH_LOG,
-- TILLANDSIAS_MCP_SURFACE_MAX_AGE (default 14400 s), TILLANDSIAS_MCP_SURFACE_NOW.
--
-- Usage: tillandsias-plan script run scripts/lua/check-mcp-surface.lua [-- check|attest <exposed|unexposed> [--tools <csv>] [--agent <id>]|show]

local function run(argv, stdin)
    return proc.run({ argv = argv, stdin = stdin, timeout_ms = 30000 })
end
local function trim(s) return text.trim(s or "") end

local gd = run({ "git", "rev-parse", "--absolute-git-dir" })
local GIT_DIR = (gd.code == 0 and trim(gd.stdout) ~= "") and trim(gd.stdout) or ".git"
local STAMP = env.get("TILLANDSIAS_MCP_SURFACE_STAMP") or ""
if STAMP == "" then STAMP = GIT_DIR .. "/tillandsias-mcp-surface" end
local MAX_AGE = tonumber(env.get("TILLANDSIAS_MCP_SURFACE_MAX_AGE") or "") or 14400

local function now_epoch()
    local n = env.get("TILLANDSIAS_MCP_SURFACE_NOW") or ""
    if n ~= "" then return tonumber(n) or 0 end
    return math.floor(time.now_ms() / 1000)
end

local function health_log()
    local p = env.get("TILLANDSIAS_EXPERT_HEALTH_LOG") or ""
    if p ~= "" then return p end
    local bin = (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.named_plan_binary() or nil end)() or ""
    if bin == "" then bin = "target/release/tillandsias-plan" end
    local top = run({ "git", "rev-parse", "--show-toplevel" })
    local root = top.code == 0 and trim(top.stdout) or ""
    local r = run({ bin, "metrics-log-path", "forge-expert-health.jsonl", root })
    if r.code == 0 and trim(r.stdout) ~= "" then return trim(r.stdout) end
    log.raw("refused:metrics:unresolvable-log-path")
    log.raw("  the plan binary (" .. bin .. ") could not answer metrics-log-path, and this")
    log.raw("  invocation needs it to default a path for 'forge-expert-health.jsonl'.")
    log.raw("  Silently substituting /tmp put this log's reader on a different path from its")
    log.raw("  writer (1125-92xa: 901 records written, 0 readable by their own reader).")
    log.raw("  FIX: build the plan binary, or name the log explicitly —")
    log.raw("    TILLANDSIAS_EXPERT_HEALTH_LOG=<path> tillandsias-plan script run scripts/lua/check-mcp-surface.lua")
    verdict.emit("refused:metrics:unresolvable-log-path", 2)
end

local function read_file(p)
    local r = run({ "cat", p })
    if r.code ~= 0 then return nil end
    return r.stdout or ""
end

-- The handshake half, from the JSONL cycle-metrics also reads. Last state
-- wins per server; a line counts only if it names both server and state.
local function handshake_state()
    local body = read_file(health_log())
    if body == nil or body == "" then return "no-log" end
    local last, order = {}, {}
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        if line:find('"server":', 1, true) then
            local srv = line:match('"server"%s*:%s*"([^"]*)"') or ""
            local st = line:match('"state"%s*:%s*"([^"]*)"') or ""
            if srv ~= "" and st ~= "" then
                if last[srv] == nil then order[#order + 1] = srv end
                last[srv] = st
            end
        end
    end
    if #order == 0 then return "no-log" end
    local down, absent = {}, 0
    for _, s in ipairs(order) do
        if last[s] == "down" then down[#down + 1] = s
        elseif last[s] == "absent" then absent = absent + 1 end
    end
    if #down > 0 then return "down:" .. table.concat(down, ",") end
    if absent == #order then return "absent" end
    return "ok"
end

local function stamp_field(name)
    local body = read_file(STAMP)
    if body == nil then return nil end
    for tok in body:gmatch("%S+") do
        local v = tok:match("^" .. name:gsub("%-", "%%-") .. "=(.+)$")
        if v then return v end
    end
    return nil
end

local args = arg or {}
local mode = args[1] or "check"

if mode == "attest" then
    local claim = args[2] or ""
    if claim ~= "exposed" and claim ~= "unexposed" then
        verdict.emit("refused:attest-needs-a-claim:usage: check-mcp-surface.sh attest <exposed|unexposed> [--tools <csv>] [--agent <id>]; the surface is the one fact only the agent can report, so it must be stated, never defaulted", 2)
    end
    local tools, agent = "-", env.get("TILLANDSIAS_AGENT_ID") or ""
    if agent == "" then agent = "unknown" end
    local i = 3
    while i <= #args do
        if args[i] == "--tools" then tools = (args[i + 1] ~= nil and args[i + 1] ~= "") and args[i + 1] or "-"; i = i + 2
        elseif args[i] == "--agent" then agent = (args[i + 1] ~= nil and args[i + 1] ~= "") and args[i + 1] or "unknown"; i = i + 2
        else i = i + 1 end
    end
    local dir = STAMP:match("^(.*)/[^/]*$")
    if dir and dir ~= "" then run({ "mkdir", "-p", dir }) end
    local d = run({ "date", "-u", "+%Y-%m-%dT%H:%M:%SZ" })
    local ts = (d.code == 0 and trim(d.stdout) ~= "") and trim(d.stdout) or "unknown"
    local line = string.format("ts=%s epoch=%d claim=%s tools=%s agent=%s\n",
        ts, now_epoch(), claim, tools, agent)
    local w = run({ "tee", STAMP }, line)
    if w.code ~= 0 then verdict.emit("refused:attest-unwritable-stamp", 2) end
    verdict.emit("ok:surface-attested:" .. claim, 0)
elseif mode == "check" then
    local hs = handshake_state()
    if hs == "no-log" then verdict.emit("skip:no-health-log", 3) end
    if hs:sub(1, 5) == "down:" then verdict.emit(hs, 2) end
    if hs == "absent" then verdict.emit("absent:not-registered", 2) end
    local claim = stamp_field("claim")
    if claim == nil or claim == "" then verdict.emit("unattested:no-surface-claim", 3) end
    local se = stamp_field("epoch")
    if se and se:match("^%d+$") then
        local age = now_epoch() - tonumber(se)
        if age < 0 then age = 0 end
        if age > MAX_AGE then verdict.emit("unattested:surface-claim-stale", 3) end
    end
    if claim == "exposed" then verdict.emit("ok:surface-exposed", 0) end
    if claim == "unexposed" then verdict.emit("unexposed:handshake-ok", 1) end
    verdict.emit("unattested:no-surface-claim", 3)
elseif mode == "show" then
    local body = read_file(STAMP)
    if body then out.line((body:gsub("\n$", ""))) else out.line("(no surface attestation at " .. STAMP .. ")") end
    verdict.emit("ok:mcp-surface-show", 0)
else
    log.raw("usage: check-mcp-surface.sh [check|attest <exposed|unexposed> [--tools <csv>] [--agent <id>]|show|fixture]")
    verdict.emit("refused:usage", 2)
end
