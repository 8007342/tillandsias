-- @env PATH HOME
-- @trace order:2863-wyby
--
-- test-forge-host-identity.lua — a forge can ask which host it runs on, in one call.
--
-- Runs scripts/lua/probe-forge-host.lua with the environment a forge would have,
-- built here and nothing inherited (every TILLANDSIAS_* is unset first, so the
-- host running this fixture cannot lend its own variables):
--
--   1 UNSET     a forge env without the variables (yoga's live forges, 2026-12-14)
--               fails the probe and names BOTH missing variables
--   2 SET       with them, one call prints host=<name> os=<os>
--   3 HALF      a name without an OS still fails, naming only the OS
--   4 UNKNOWN   the launcher's honest `unknown` is unmeasured, with its reason, never ok
--   6 CONTEXT   the startup context says "you are in a Tillandsias forge on host <name> (<os>), project
--               <p>, lane <lane>; you push with git, not gh" (operator widening 2026-12-14)
--   7 UNSET     without the variables it says host unknown (unknown), never a guess
--   5 PIN       the launcher pin and the decision rules this probe relies on exist in the
--               launcher source (a probe of a variable nobody sets protects nothing)
--
-- The decision rules (inputs first; WSL2 is windows; a toolbox node name is never the
-- host) are pinned by crates/tillandsias-headless/src/host_identity.rs tests, which arm 5
-- checks are present.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-host-identity.lua
-- Verdict: ok:forge-host-identity:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("forge-host-identity")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:skip("no-plan-binary") end

local function probe(vars)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME") }
    for k, v in pairs(vars) do e[k] = v end
    local r = proc.run{ argv = { PLAN, "script", "run", "scripts/lua/probe-forge-host.lua" }, cwd = ROOT,
        env_unset = { "TILLANDSIAS_*" }, env = e, timeout_ms = 60000 }
    local out = ((r.stdout or "") .. "\n" .. (r.stderr or "")):gsub("\r", "")
    local v = out:match("([%a_]+:forge%-host:[^\n]*)") or ""
    return v, r.code, out:sub(1, 400)
end

local v, rc, why = probe({})
T:arm("1 UNSET: a forge env without the variables fails the probe and names both",
    rc ~= 0 and v == "refused:forge-host:unset:TILLANDSIAS_HOST_NAME,TILLANDSIAS_HOST_OS",
    "rc=" .. tostring(rc) .. " " .. why)

v, rc, why = probe({ TILLANDSIAS_HOST_NAME = "yoga", TILLANDSIAS_HOST_OS = "linux",
    TILLANDSIAS_HOST_SOURCE = "name=node-name os=compile-target" })
T:arm("2 SET: one call returns host=<name> os=<os>",
    rc == 0 and v == "ok:forge-host:host=yoga os=linux source=name=node-name os=compile-target",
    "rc=" .. tostring(rc) .. " " .. why)

v, rc, why = probe({ TILLANDSIAS_HOST_NAME = "yoga" })
T:arm("3 HALF: a name without an OS still fails, naming only the OS",
    rc ~= 0 and v == "refused:forge-host:unset:TILLANDSIAS_HOST_OS",
    "rc=" .. tostring(rc) .. " " .. why)

v, rc, why = probe({ TILLANDSIAS_HOST_NAME = "unknown", TILLANDSIAS_HOST_OS = "unknown",
    TILLANDSIAS_HOST_SOURCE = "name=unknown:tray-guest-without-input os=unknown:tray-guest-without-input" })
T:arm("4 UNKNOWN: the launcher's unknown is unmeasured with its reason, never ok",
    v:sub(1, 30) == "unmeasured:forge-host:host=unk" and v:find("tray-guest-without-input", 1, true) ~= nil,
    "rc=" .. tostring(rc) .. " " .. why)

local main = fs.read("crates/tillandsias-headless/src/main.rs")
local hid = fs.exists("crates/tillandsias-headless/src/host_identity.rs") and fs.read("crates/tillandsias-headless/src/host_identity.rs") or ""
local calls = 0
for _ in main:gmatch("args%.extend%(host_identity::forge_env_args%(%)%)") do calls = calls + 1 end
T:arm("5 PIN: both forge builders call the helper, and its rule tests exist",
    calls == 2 and main:find("fn every_forge_builder_carries_the_host_identity_env", 1, true) ~= nil
        and hid:find("fn a_wsl2_guest_is_windows_and_never_linux", 1, true) ~= nil
        and hid:find("fn a_toolbox_node_name_is_never_the_host_name", 1, true) ~= nil,
    "builder calls=" .. calls)

-- 6-7 (operator widening, 2026-12-14): the startup context every in-forge agent reads first says
-- plainly that this IS a forge, on which host, for which project and lane, and that it pushes with
-- git, not gh. Rendered by the real renderer from the real template.
local function render(vars)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"),
        STARTUP_CTX_TEMPLATE = ROOT .. "/images/default/lua/startup-context.md.tmpl",
        project_name = "tillandsias", agent_name = "local-models" }
    for k, x in pairs(vars) do e[k] = x end
    local r = proc.run{ argv = { PLAN, "script", "run", "--helper", "images/default/lua/startup-context.lua", "--", "render" },
        cwd = ROOT, env_unset = { "TILLANDSIAS_*" }, env = e, timeout_ms = 60000 }
    local out = (r.stdout or ""):gsub("\r", "")
    return out:match("%*%*Where you are%*%*: ([^\n]*)") or "", (r.stderr or ""):sub(1, 300)
end
local where, err = render({ TILLANDSIAS_HOST_NAME = "macuahuitl", TILLANDSIAS_HOST_OS = "macos" })
T:arm("6 CONTEXT: the startup context says it is a Tillandsias forge on host <name> (<os>), project, lane, git not gh",
    where == "you are in a Tillandsias forge on host macuahuitl (macos), project tillandsias, lane local-models; you push with git, not gh.",
    "got: " .. where .. " " .. err)
where, err = render({})
T:arm("7 CONTEXT UNSET: an older launcher's forge reads host unknown (unknown), never a guess",
    where:find("on host unknown (unknown)", 1, true) ~= nil, "got: " .. where .. " " .. err)
T:finish()
