#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:801-m9tk, order:803-bqte, order:2761-h4fg, spec:meta-orchestration
-- @env PATH
--
-- test-mcp-surface.lua — the scenarios scripts/check-mcp-surface.sh ran in its
-- own `fixture` mode, run against check-mcp-surface.lua AND the pre-port .sh
-- side by side (the .sh read from git: the live file while it exists, else the
-- parent of the commit that deleted it). Every step requires the expected line
-- and exit from the Lua, and the same line and exit from the .sh. Both write
-- their stamp into this fixture's scratch, never the checkout's git dir.
--
--   1 no handshake measurement yet refuses to rule: skip:no-health-log
--   2 a healthy handshake with nothing attested is NOT ok: unattested:no-surface-claim
--   3 THE DEFECT: healthy handshake + attested unexposed is its own state
--   4 both halves good is ok, and only then
--   5 NEGATIVE CONTROL an exposed claim cannot launder a down handshake
--   6 NEGATIVE CONTROL a stale claim expires; 7 a fresh one still counts
--   8 attest without a claim is refused, naming its usage
--   9 absent registration is absent, not unexposed
--  10 803-bqte a stamp the attest wrote is read back (no GNU-only parsing)
--  11 a usage error exits 2 on both (the Lua names it refused:usage)
--
-- Usage: tillandsias-plan script run scripts/lua/test-mcp-surface.lua
-- Verdict: ok:mcp-surface-fixture:<n> arms | violation:mcp-surface-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("mcp-surface-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local SH = fixture.which("bash")
if not SH then T:skip("no-bash (the pre-port .sh is bash)") end
local LUA = ROOT .. "/scripts/lua/check-mcp-surface.lua"
local SH_REL = "scripts/check-mcp-surface.sh"

local old_src, old_from = nil, "worktree"
if fs.exists(SH_REL) then old_src = fs.read(SH_REL) else
    local del = text.trim(T:run{ "git", "log", "-1", "--format=%H", "--diff-filter=D", "--", SH_REL, cwd = ROOT }.stdout or "")
    if del == "" then T:skip("no .sh and no commit deleting it (shallow clone?)") end
    local r = T:run{ "git", "show", del .. "^:" .. SH_REL, cwd = ROOT }
    if r.code ~= 0 then T:skip("cannot read " .. SH_REL .. " at " .. del:sub(1, 9) .. "^") end
    old_src, old_from = r.stdout, del:sub(1, 9) .. "^"
end

local W = T:scratch("surface")
fs.write(W.rel .. "/old.sh", old_src)
local STAMP, LOG = W.abs .. "/surface", W.abs .. "/health.jsonl"

local function both(args, now)
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs,
        TILLANDSIAS_MCP_SURFACE_STAMP = STAMP, TILLANDSIAS_EXPERT_HEALTH_LOG = LOG,
        TILLANDSIAS_MCP_SURFACE_NOW = tostring(now or 1000000) }
    local s = { SH, W.abs .. "/old.sh" }
    local l = { PLAN, "script", "run", LUA }
    if #args > 0 then l[#l + 1] = "--" end
    for _, a in ipairs(args) do s[#s + 1] = a; l[#l + 1] = a end
    s.cwd, s.env, s.timeout_ms = ROOT, e, 60000
    l.cwd, l.env, l.timeout_ms = ROOT, e, 60000
    local a = T:run(s)
    local sa = fs.exists(W.rel .. "/surface") and fs.read(W.rel .. "/surface") or nil
    local b = T:run(l)
    return { code = a.code, out = text.trim(a.stdout or ""), stamp = sa },
        { code = b.code, out = text.trim(b.stdout or "") }
end
local function log(body) fs.write(W.rel .. "/health.jsonl", body) end
local HEALTHY = '{"ts":"t","server":"forge-plan","state":"up","host":"h","stage":"full"}\n'
    .. '{"ts":"t","server":"project-info","state":"up","host":"h","stage":"full"}\n'
-- An attest run by EACH side in turn, so each reads a stamp it could have written.
local function attest(args, now)
    local a, b = both(args, now)
    return a, b
end

local n = 0
local function step(name, want, rc, args, now)
    n = n + 1
    local a, b = both(args or { "check" }, now)
    T:arm(n .. " " .. name .. ": " .. want, b.out == want and b.code == rc,
        "lua rc=" .. tostring(b.code) .. " out=" .. b.out)
    T:arm(n .. " " .. name .. " (parity with the .sh at " .. old_from .. ")", a.out == b.out and a.code == b.code,
        "sh rc=" .. tostring(a.code) .. " [" .. a.out .. "] | lua rc=" .. tostring(b.code) .. " [" .. b.out .. "]")
end

log("")
step("no health log refuses to rule", "skip:no-health-log", 3)
log(HEALTHY)
step("healthy handshake, unattested, is not ok", "unattested:no-surface-claim", 3)
attest({ "attest", "unexposed", "--tools", "none", "--agent", "fixture" })
step("THE DEFECT healthy handshake + unexposed surface is its own state", "unexposed:handshake-ok", 1)
attest({ "attest", "exposed", "--tools", "mcp__forge-plan__plan_answer", "--agent", "fixture" })
step("both halves good is ok", "ok:surface-exposed", 0)
log('{"ts":"t","server":"forge-plan","state":"down","host":"h","stage":"tool-call"}\n'
    .. '{"ts":"t","server":"project-info","state":"up","host":"h","stage":"full"}\n')
step("NEGATIVE CONTROL an exposed claim cannot launder a down handshake", "down:forge-plan", 2)
log(HEALTHY)
attest({ "attest", "exposed", "--agent", "fixture" }, 1000000)
step("NEGATIVE CONTROL a stale claim does not vouch for this cycle", "unattested:surface-claim-stale", 3, nil, 1000000 + 14401)
step("a fresh claim still counts", "ok:surface-exposed", 0, nil, 1000000 + 14399)

n = n + 1
do
    local a, b = both({ "attest" })
    local pre = "refused:attest-needs-a-claim:usage:"
    T:arm(n .. " attest without a claim is refused naming its usage",
        b.out:sub(1, #pre) == pre and b.code == 2, "lua rc=" .. tostring(b.code) .. " out=" .. b.out)
    T:arm(n .. " (parity with the .sh at " .. old_from .. ")", a.out == b.out and a.code == b.code,
        "sh rc=" .. tostring(a.code) .. " | lua rc=" .. tostring(b.code))
end

log('{"ts":"t","server":"forge-plan","state":"absent","host":"h"}\n')
step("absent registration is absent, not unexposed", "absent:not-registered", 2)

-- 10: the stamp each side writes has the same fields, and the other side reads it.
log(HEALTHY)
n = n + 1
do
    local a, b = both({ "attest", "unexposed", "--tools", "x,y", "--agent", "fx" })
    local lua_stamp = fs.exists(W.rel .. "/surface") and fs.read(W.rel .. "/surface") or ""
    local function strip(s) return (s or ""):gsub("^ts=%S+ ", "") end
    T:arm(n .. " the stamp each writes is the same record (ts aside)",
        strip(a.stamp) == strip(lua_stamp) and lua_stamp:match("^ts=%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ ") ~= nil,
        "sh=[" .. tostring(a.stamp) .. "] lua=[" .. lua_stamp .. "]")
    T:arm(n .. " the attest verdicts agree", a.out == b.out and a.code == b.code and b.out == "ok:surface-attested:unexposed",
        "sh=" .. a.out .. " lua=" .. b.out)
end

local a, b = both({ "bogus" })
n = n + 1
T:arm(n .. " a usage error exits 2 on both (the Lua names it refused:usage)",
    a.code == 2 and b.code == 2 and a.out == "" and b.out == "refused:usage",
    "sh rc=" .. tostring(a.code) .. " [" .. a.out .. "] | lua rc=" .. tostring(b.code) .. " [" .. b.out .. "]")

T:finish()
