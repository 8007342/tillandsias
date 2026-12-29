#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_MCP_LIVE_BUILD_STAMP TILLANDSIAS_MCP_LIVE_BUILD_MAX_AGE TILLANDSIAS_MCP_LIVE_BUILD_NOW TILLANDSIAS_AGENT_ID TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:823-u3k9, order:799-j4xd, order:801-m9tk, order:737-zcj5, order:1388, order:2761-h4fg
-- @trace invariant:plan_is_queried_via_mcp_server_avoiding_heuristic_parsing
--
-- check-mcp-live-build.lua — is the MCP server the agent REACHES running the
-- code on disk? Ported from scripts/check-mcp-live-build.sh (2761-h4fg,
-- shell-to-lua): every check/attest verdict line and exit is the .sh's. Its
-- in-file `fixture` mode is scripts/lua/test-mcp-live-build.lua, which runs
-- it against this file and the pre-port .sh side by side.
--
-- THE DEFECT (823-u3k9). On 2026-08-18 spec_answer recited prose order 799-j4xd
-- had removed from disk the day before, while check-mcp-expert-health printed
-- ok:experts-healthy. The index, the file and L0 were fine; the PROCESS the
-- agent's tool surface reached had loaded the old file and never reloaded. A
-- subprocess cannot ask that process anything (a fresh launch re-reads the
-- file, which is the defect's blind spot), so the cycle ATTESTS what its own
-- live tool reported (expert_capability's `server_build: <server>=<id>
-- source=<path>` line) and this compares that id with the file on disk.
--
-- GRAMMAR (exactly one line on stdout):
--   ok:live-build-current:<server>                       (0)
--   stale:live-server-build:<server>:<attested>!=<disk>  (1) process predates the file
--   stale:live-server-build-unreported:<server>          (1) server predates the emitter
--   unavailable:server-source-unreadable | build-id-unknown (2)
--   unattested:no-live-build-claim | live-build-claim-stale (3)
--   attest: ok:live-build-attested:<server>=<id> (0) | refused:attest-* (2)
-- With several servers attested, `check` reports the WORST (stale > unavailable
-- > unattested > ok; a current forge-plan must not hide a stale project-info);
-- `check <server>` judges one.
--
-- THE BUILD ID is the first 12 hex of `tillandsias-plan hash sha256 <file>`,
-- exactly what images/default/lib-mcp-build-id.sh computes for the servers
-- themselves; this asks the same binary rather than restating the hash.
--
-- NAMED DIFFERENCES from the .sh: `show` adds ok:mcp-live-build-show after the
-- stamp, because the runner requires a verdict; a usage error adds
-- refused:usage on stdout (the .sh: usage text only on stderr; both exit 2).
--
-- Seams: TILLANDSIAS_MCP_LIVE_BUILD_STAMP (default <git-dir>/tillandsias-mcp-live-build),
-- TILLANDSIAS_MCP_LIVE_BUILD_MAX_AGE (default 14400 s), TILLANDSIAS_MCP_LIVE_BUILD_NOW,
-- TILLANDSIAS_PLAN_BIN.
--
-- Usage: tillandsias-plan script run scripts/lua/check-mcp-live-build.lua [-- check [<server>]|attest <server>=<build-id> --source <path> [--agent ID]|show]

local function run(argv, stdin)
    return proc.run({ argv = argv, stdin = stdin, timeout_ms = 30000 })
end
local function trim(s) return text.trim(s or "") end

local top = run({ "git", "rev-parse", "--show-toplevel" })
local ROOT = (top.code == 0 and trim(top.stdout) ~= "") and trim(top.stdout) or "."
local gd = run({ "git", "rev-parse", "--absolute-git-dir" })
local GIT_DIR = (gd.code == 0 and trim(gd.stdout) ~= "") and trim(gd.stdout) or ".git"
local STAMP = env.get("TILLANDSIAS_MCP_LIVE_BUILD_STAMP") or ""
if STAMP == "" then STAMP = GIT_DIR .. "/tillandsias-mcp-live-build" end
local MAX_AGE = tonumber(env.get("TILLANDSIAS_MCP_LIVE_BUILD_MAX_AGE") or "") or 14400

local function now_epoch()
    local n = env.get("TILLANDSIAS_MCP_LIVE_BUILD_NOW") or ""
    if n ~= "" then return tonumber(n) or 0 end
    return math.floor(time.now_ms() / 1000)
end

local function read_file(p)
    local r = run({ "cat", p })
    if r.code ~= 0 then return nil end
    return r.stdout or ""
end

local PLAN = (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.named_plan_binary() or nil end)() or ""
if PLAN == "" then
    PLAN = ROOT .. "/target/release/tillandsias-plan"
    if run({ "test", "-x", PLAN }).code ~= 0 then PLAN = (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.plan_binary() or nil end)() end
end
-- `unknown` when the file is unreadable or no hash comes back: never a guess.
local function build_id(file)
    if PLAN == "" or run({ "test", "-r", file }).code ~= 0 then return "unknown" end
    local r = run({ PLAN, "hash", "sha256", file })
    local s = trim(r.stdout)
    if r.code ~= 0 or s == "" or s:find("[^0-9a-f]") then return "unknown" end
    return s:sub(1, 12)
end

local function field(line, name)
    for tok in (line or ""):gmatch("%S+") do
        local v = tok:match("^" .. name .. "=(.+)$")
        if v then return v end
    end
    return nil
end

local USAGE = [[usage: check-mcp-live-build.sh [check|attest <server>=<build-id> --source <path> [--agent ID]|show|fixture]

  How to attest, for an agent that has the experts on its tool surface:
    1. call the LIVE tool  mcp__forge-plan__expert_capability
    2. read the `server_build: forge-plan=<id> source=<path>` line it returns
    3. check-mcp-live-build.sh attest forge-plan=<id> --source <path>

  If the answer carries NO `server_build:` line, that IS the finding — the
  running server predates the emitter. Attest it as such, do not skip:
       check-mcp-live-build.sh attest forge-plan=unreported --source <path>

  Step 1 must go through the agent's OWN tool surface. Shelling out to the
  server script launches a fresh process and re-measures the file, which is the
  precise defect this check exists to detect.]]
local function usage() log.raw(USAGE) end

-- One attested line -> verdict, code.
local function judge(line)
    local server, attested, src = field(line, "server"), field(line, "build"), field(line, "source")
    if not server or not attested or not src then return "unattested:no-live-build-claim", 3 end
    local se = field(line, "epoch")
    if se and se:match("^%d+$") then
        local age = now_epoch() - tonumber(se)
        if age < 0 then age = 0 end
        if age > MAX_AGE then return "unattested:live-build-claim-stale", 3 end
    end
    local abs = src:sub(1, 1) == "/" and src or (ROOT .. "/" .. src)
    if run({ "test", "-r", abs }).code ~= 0 then return "unavailable:server-source-unreadable", 2 end
    local ondisk = build_id(abs)
    if attested == "unreported" then return "stale:live-server-build-unreported:" .. server, 1 end
    if ondisk == "unknown" or attested == "unknown" then return "unavailable:build-id-unknown", 2 end
    if attested ~= ondisk then return "stale:live-server-build:" .. server .. ":" .. attested .. "!=" .. ondisk, 1 end
    return "ok:live-build-current:" .. server, 0
end

local args = arg or {}
local mode = args[1] or "check"

if mode == "attest" then
    local claim = args[2] or ""
    local server, build = claim:match("^([^=]*)=(.*)$")
    if not server or server == "" or build == "" then
        usage(); verdict.emit("refused:attest-needs-a-server-and-build-id", 2)
    end
    local src, agent = "", env.get("TILLANDSIAS_AGENT_ID") or ""
    if agent == "" then agent = "unknown" end
    local i = 3
    while i <= #args do
        if args[i] == "--source" then src = args[i + 1] or ""; i = i + 2
        elseif args[i] == "--agent" then agent = (args[i + 1] ~= nil and args[i + 1] ~= "") and args[i + 1] or "unknown"; i = i + 2
        else i = i + 1 end
    end
    if src == "" then usage(); verdict.emit("refused:attest-needs-the-source-path-the-server-reported", 2) end
    local dir = STAMP:match("^(.*)/[^/]*$")
    if dir and dir ~= "" then run({ "mkdir", "-p", dir }) end
    -- One line per server: the others are kept, this server's line replaced.
    local keep = {}
    for l in ((read_file(STAMP) or "") .. "\n"):gmatch("([^\n]*)\n") do
        if l ~= "" and not l:find(" server=" .. server .. " ", 1, true) then keep[#keep + 1] = l end
    end
    local d = run({ "date", "-u", "+%Y-%m-%dT%H:%M:%SZ" })
    local ts = (d.code == 0 and trim(d.stdout) ~= "") and trim(d.stdout) or "unknown"
    keep[#keep + 1] = string.format("ts=%s epoch=%d server=%s build=%s source=%s agent=%s",
        ts, now_epoch(), server, build, src, agent)
    if run({ "tee", STAMP }, table.concat(keep, "\n") .. "\n").code ~= 0 then
        verdict.emit("refused:attest-unwritable-stamp", 2)
    end
    verdict.emit("ok:live-build-attested:" .. server .. "=" .. build, 0)
elseif mode == "check" then
    local body = read_file(STAMP) or ""
    local want = args[2] or ""
    if want ~= "" then
        local sel = ""
        for l in (body .. "\n"):gmatch("([^\n]*)\n") do
            if l:find(" server=" .. want .. " ", 1, true) then sel = l; break end
        end
        local v, c = judge(sel)
        verdict.emit(v, c)
    end
    local RANK = { [1] = 4, [2] = 3, [3] = 2, [0] = 1 }
    local worst_v, worst_c
    for l in (body .. "\n"):gmatch("([^\n]*)\n") do
        if l ~= "" then
            local v, c = judge(l)
            if worst_c == nil or RANK[c] > RANK[worst_c] then worst_v, worst_c = v, c end
        end
    end
    if worst_c == nil then worst_v, worst_c = judge("") end
    verdict.emit(worst_v, worst_c)
elseif mode == "show" then
    local body = read_file(STAMP)
    if body then
        for l in (body .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then out.line(l) end end
    else
        out.line("(no live-build attestation at " .. STAMP .. ")")
    end
    verdict.emit("ok:mcp-live-build-show", 0)
else
    usage()
    verdict.emit("refused:usage", 2)
end
