#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:823-u3k9, order:1388, order:2763-gz9t, spec:meta-orchestration
-- @env PATH
--
-- test-mcp-live-build.lua — the scenarios scripts/check-mcp-live-build.sh ran
-- in its own `fixture` mode, run against check-mcp-live-build.lua AND the
-- pre-port .sh side by side (the .sh read from git: the live file while it
-- exists, else the parent of the commit that deleted it). Each step requires
-- the expected line and exit from the Lua and the same from the .sh. Both
-- write their stamp into this fixture's scratch; the build id of a fixture
-- "server" file is computed by the same plan binary the Lua asks.
--
--   1 unattested is not ok
--   2 an attested id matching disk is current
--   3 THE DEFECT a process that predates the file is a named stale state
--   4 relaunching onto the fixed file clears it
--   5 unknown is never current; 6 an unreadable source is unavailable, not stale
--   7 a stale claim expires; 8 a fresh one counts
--   9 attest without a claim / without a source is refused
--  10 a server reporting no build is stale, not unknown
--  11 a current forge-plan does not hide a stale project-info; 12 each server by name;
--  13 a relaunched project-info clears and forge-plan survives
--  14 the worst server wins when it is the stamp's last line
--  15 the real forge-plan and project-info servers compute and report their build
--  16 a usage error exits 2 on both (the Lua names it refused:usage)
--
-- Usage: tillandsias-plan script run scripts/lua/test-mcp-live-build.lua
-- Verdict: ok:mcp-live-build-fixture:<n> arms | violation:mcp-live-build-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("mcp-live-build-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local SH = fixture.which("bash")
if not SH then T:skip("no-bash (the pre-port .sh is bash)") end
local LUA = ROOT .. "/scripts/lua/check-mcp-live-build.lua"
local SH_REL = "scripts/check-mcp-live-build.sh"

local old_src, old_from = nil, "worktree"
if fs.exists(SH_REL) then old_src = fs.read(SH_REL) else
    local del = text.trim(T:run{ "git", "log", "-1", "--format=%H", "--diff-filter=D", "--", SH_REL, cwd = ROOT }.stdout or "")
    if del == "" then T:skip("no .sh and no commit deleting it (shallow clone?)") end
    local r = T:run{ "git", "show", del .. "^:" .. SH_REL, cwd = ROOT }
    if r.code ~= 0 then T:skip("cannot read " .. SH_REL .. " at " .. del:sub(1, 9) .. "^") end
    old_src, old_from = r.stdout, del:sub(1, 9) .. "^"
end

local W = T:scratch("live-build")
-- The .sh resolves its library from <its dir>/../images/default, so it runs
-- from a scratch tree carrying both, exactly as the checkout lays them out.
fs.mkdir(W.rel .. "/scripts"); fs.mkdir(W.rel .. "/images"); fs.mkdir(W.rel .. "/images/default")
fs.write(W.rel .. "/scripts/old.sh", old_src)
fs.write(W.rel .. "/images/default/lib-mcp-build-id.sh", fs.read("images/default/lib-mcp-build-id.sh"))
local STAMP, SRC, PI = W.abs .. "/live-build", W.abs .. "/server.sh", W.abs .. "/project-info.sh"

local function id_of(rel)
    local r = T:run{ PLAN, "hash", "sha256", W.abs .. "/" .. rel }
    return text.trim(r.stdout or ""):sub(1, 12)
end
local function both(args, now)
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, TILLANDSIAS_PLAN_BIN = PLAN,
        TILLANDSIAS_MCP_LIVE_BUILD_STAMP = STAMP, TILLANDSIAS_MCP_LIVE_BUILD_NOW = tostring(now or 1000000) }
    local s = { SH, W.abs .. "/scripts/old.sh" }
    local l = { PLAN, "script", "run", LUA }
    if #args > 0 then l[#l + 1] = "--" end
    for _, a in ipairs(args) do s[#s + 1] = a; l[#l + 1] = a end
    s.cwd, s.env, s.timeout_ms = ROOT, e, 60000
    l.cwd, l.env, l.timeout_ms = ROOT, e, 60000
    local a = T:run(s)
    local b = T:run(l)
    return { code = a.code, out = text.trim(a.stdout or "") }, { code = b.code, out = text.trim(b.stdout or "") }
end
-- Attest through the Lua (its stamp is then read by BOTH sides: the stamp
-- format is part of the contract, so the .sh must read what the Lua wrote).
local function attest(args, now) both(args, now) end

local n = 0
local function step(name, want, rc, args, now)
    n = n + 1
    local a, b = both(args or { "check" }, now)
    T:arm(n .. " " .. name .. ": " .. want, b.out == want and b.code == rc,
        "lua rc=" .. tostring(b.code) .. " out=" .. b.out)
    T:arm(n .. " " .. name .. " (parity with the .sh at " .. old_from .. ")", a.out == b.out and a.code == b.code,
        "sh rc=" .. tostring(a.code) .. " [" .. a.out .. "] | lua rc=" .. tostring(b.code) .. " [" .. b.out .. "]")
end

fs.write(W.rel .. "/server.sh", "#!/bin/sh\necho v1\n")
local v1 = id_of("server.sh")
step("unattested is not ok", "unattested:no-live-build-claim", 3)
attest({ "attest", "forge-plan=" .. v1, "--source", SRC, "--agent", "fixture" })
step("an attested id matching disk is current", "ok:live-build-current:forge-plan", 0)
fs.write(W.rel .. "/server.sh", "#!/bin/sh\necho v2-the-fix-landed\n")
local v2 = id_of("server.sh")
step("THE DEFECT a process that predates the file is a named state", "stale:live-server-build:forge-plan:" .. v1 .. "!=" .. v2, 1)
attest({ "attest", "forge-plan=" .. v2, "--source", SRC, "--agent", "fixture" })
step("relaunching onto the fixed file clears it", "ok:live-build-current:forge-plan", 0)
attest({ "attest", "forge-plan=unknown", "--source", SRC, "--agent", "fixture" })
step("unknown is never current", "unavailable:build-id-unknown", 2)
attest({ "attest", "forge-plan=" .. v2, "--source", W.abs .. "/gone.sh", "--agent", "fixture" })
step("an unreadable source is unavailable, not stale", "unavailable:server-source-unreadable", 2)
attest({ "attest", "forge-plan=" .. v2, "--source", SRC }, 1000000)
step("a stale claim does not vouch for this cycle", "unattested:live-build-claim-stale", 3, nil, 1000000 + 14401)
step("a fresh claim still counts", "ok:live-build-current:forge-plan", 0, nil, 1000000 + 14399)
step("attest without a claim is refused", "refused:attest-needs-a-server-and-build-id", 2, { "attest" })
step("attest without a source is refused", "refused:attest-needs-the-source-path-the-server-reported", 2, { "attest", "forge-plan=" .. v2 })
attest({ "attest", "forge-plan=unreported", "--source", SRC })
step("a server that reports no build is stale, not unknown", "stale:live-server-build-unreported:forge-plan", 1)

fs.write(W.rel .. "/project-info.sh", "echo pi v1\n")
local p1 = id_of("project-info.sh")
attest({ "attest", "project-info=" .. p1, "--source", PI })
fs.write(W.rel .. "/project-info.sh", "echo pi v2 1388 fix\n")
local p2 = id_of("project-info.sh")
attest({ "attest", "forge-plan=" .. v2, "--source", SRC })
step("a current forge-plan does not hide a stale project-info", "stale:live-server-build:project-info:" .. p1 .. "!=" .. p2, 1)
step("each server is checkable by name", "ok:live-build-current:forge-plan", 0, { "check", "forge-plan" })
attest({ "attest", "project-info=" .. p2, "--source", PI })
step("a relaunched project-info clears and forge-plan survives", "ok:live-build-current:forge-plan", 0, { "check", "forge-plan" })

-- The worst server must win wherever it sits in the stamp: re-attesting
-- forge-plan moves its line LAST, then its file changes under it.
attest({ "attest", "forge-plan=" .. v2, "--source", SRC })
fs.write(W.rel .. "/server.sh", "#!/bin/sh\necho v3\n")
local v3 = id_of("server.sh")
step("the worst server wins even when it is the stamp's LAST line", "stale:live-server-build:forge-plan:" .. v2 .. "!=" .. v3, 1)

n = n + 1
local fp = fs.read("images/default/config-overlay/mcp/forge-plan.sh") or ""
local pi = fs.read("images/default/config-overlay/mcp/project-info.sh") or ""
T:arm(n .. " the real forge-plan server computes and reports its own build",
    text.contains(fp, "server_build: forge-plan=") and text.contains(fp, 'MCP_SERVER_BUILD_ID="$(tillandsias_mcp_build_id'), "forge-plan.sh")
T:arm(n .. " the real project-info server computes and reports its own build",
    text.contains(pi, "server_build: $sb") and text.contains(pi, "project-info=${MCP_SERVER_BUILD_ID")
        and text.contains(pi, 'MCP_SERVER_BUILD_ID="$(tillandsias_mcp_build_id'), "project-info.sh")

local a, b = both({ "bogus" })
n = n + 1
T:arm(n .. " a usage error exits 2 on both (the Lua names it refused:usage)",
    a.code == 2 and b.code == 2 and a.out == "" and b.out == "refused:usage",
    "sh rc=" .. tostring(a.code) .. " [" .. a.out .. "] | lua rc=" .. tostring(b.code) .. " [" .. b.out .. "]")

T:finish()
