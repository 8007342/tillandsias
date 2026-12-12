-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:2837-5rte
--
-- test-credential-secret-service-parity.lua — slice 2 of the check-credential-channel
-- port answers as the .sh does. On each recorded world it runs
--   (a) the .sh's OWN _ccc_secret_service_state, with the helper it calls (_ccc_timeout),
--       EXTRACTED from scripts/check-credential-channel.sh at test time, never copied;
--   (b) scripts/lua/check-credential-channel.lua -- secret-service, the module;
-- and requires the same answer (the .sh's bare word is the suffix of the driver's
-- ok:credential-secret-service:<word>, D2), the same exit code and the same (empty) stderr.
--
-- Worlds: a fake busctl reads its listing and exit code from files (the runner scrubs a
-- child's env, 2029-39bt); a PATH without busctl is the not-applicable world.
--
-- Output: ok:/FAIL: per world, then ok:credential-secret-service-parity:<n> |
-- violation:credential-secret-service-parity:<n>-failed (the litmus reads it).

local fixture = require "common.fixture"
local T = fixture.new("credential-secret-service-parity")
local ROOT = fixture.repo_root()
local RUNNER = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or env.get("TILLANDSIAS_PLAN_BIN") or ""
if RUNNER == "" then RUNNER = fixture.plan_binary() end
if RUNNER == "" then T:skip("no-plan-binary") end
local BASH = fixture.which("bash")
if not BASH then T:skip("no-bash") end
if not fixture.which("timeout") then T:skip("no-timeout") end -- the .sh's D1 world, see the module header
local SH_SRC = "scripts/check-credential-channel.sh"
local DRIVER = ROOT .. "/scripts/lua/check-credential-channel.lua"
local MODULE = "lib/lua/common/credential_secret_service.lua"
local W = T:scratch()
local D = W.abs

-- ── (a) the .sh's own function text ───────────────────────────────────────
local function extract(src, name)
    local out, on = {}, false
    for _, l in ipairs(text.lines(src)) do
        if not on and l:match("^" .. name .. "%(%) *{") then on = true end
        if on then
            out[#out + 1] = l
            if l == "}" then break end
        end
    end
    return on and table.concat(out, "\n") .. "\n" or nil
end
local sh_text = fs.read(SH_SRC)
local parts = {}
for _, f in ipairs{ "_ccc_timeout", "_ccc_secret_service_state" } do
    local body = extract(sh_text, f)
    if not body then T:refuse("setup-failed", "could not extract " .. f .. " from " .. SH_SRC) end
    parts[#parts + 1] = body
end
fs.write(W.rel .. "/harness.sh", "set -uo pipefail\n" .. table.concat(parts, "\n")
    .. '_ccc_secret_service_state\nexit $?\n')

-- ── the world: a fake busctl, and a PATH without one ──────────────────────
fs.mkdir(W.rel .. "/bin"); fs.mkdir(W.rel .. "/scen")
fs.write(W.rel .. "/bin/busctl", [[#!/bin/sh
S="$(dirname "$0")/../scen"
[ -f "$S/sleep" ] && sleep "$(cat "$S/sleep")"
[ -f "$S/kill" ] && kill -9 $$
[ -f "$S/out" ] && cat "$S/out"
[ -f "$S/err" ] && cat "$S/err" >&2
exit "$(cat "$S/rc" 2>/dev/null || echo 0)"
]])
T:must{ "chmod", "+x", D .. "/bin/busctl" }
fs.mkdir(W.rel .. "/nobus")
for _, t in ipairs{ "timeout", "cat", "dirname", "sh", "sleep", "kill" } do
    local p = fixture.which(t)
    if p then T:must{ "ln", "-sf", p, D .. "/nobus/" .. t } end
end
local BUS = D .. "/bin:" .. D .. "/nobus"

local function world(scen)
    T:must{ "rm", "-rf", D .. "/scen" }; fs.mkdir(W.rel .. "/scen")
    for k, v in pairs(scen or {}) do fs.write(W.rel .. "/scen/" .. k, v .. "\n") end
end
local function run(argv, path)
    local e = { PATH = path, HOME = env.get("HOME") }
    argv.cwd, argv.env, argv.env_unset = ROOT, e, { "TILLANDSIAS_*" }
    return T:run(argv)
end
local function same(name, path, want, driver)
    local s = run({ BASH, D .. "/harness.sh" }, path) -- native-argv: the .sh's own function is the reference
    local l = run({ RUNNER, "script", "run", driver or DRIVER, "--", "secret-service" }, path)
    local sv = text.trim(s.stdout or "")
    local lv = (text.trim(l.stdout or "")):match("^ok:credential%-secret%-service:(.*)$") or ("<no ok line> " .. text.trim(l.stdout or ""))
    local ok = sv == lv and s.code == l.code and (s.stderr or "") == (l.stderr or "") and sv == want
    T:arm(name .. " (" .. sv .. ")", ok, ("sh=%s rc=%s err=[%s] | lua=%s rc=%s err=[%s] want=%s"):format(
        sv, tostring(s.code), s.stderr or "", lv, tostring(l.code), l.stderr or "", want))
end

local LIST = "NAME PID PROCESS\n:1.1 900 gnome-shell\norg.freedesktop.Notifications 901 gnome-shell\n"
world({}); same("busctl absent from PATH", D .. "/nobus", "not-applicable")
world({ out = LIST .. "org.freedesktop.secrets 902 gnome-keyring-d" }); same("the listing names org.freedesktop.secrets", BUS, "serving")
world({ out = LIST }); same("the listing does not name it", BUS, "not-serving")
world({ err = "Failed to list names: no such service", rc = "1" }); same("busctl RAN and answered no (rc 1)", BUS, "not-serving")
world({ out = LIST .. "org.freedesktop.secrets 902 x", rc = "1" }); same("a non-zero exit below 124 still reads the listing", BUS, "serving")
world({ rc = "124" }); same("rc 124: the bound killed it", BUS, "unknown")
world({ out = "org.freedesktop.secrets", rc = "134" }); same("rc 134: aborted (1265-8qr6), even with the name printed", BUS, "unknown")
world({ kill = "1" }); same("killed by a signal", BUS, "unknown")
world({ sleep = "8" }); same("never answers within the 5 s bound", BUS, "unknown")

-- ── teeth: a mutant module that drops the rc >= 128 rule must redden parity ──
local src = fs.read(MODULE)
local mutated, n = src:gsub("code == 124 or code >= 128", "code == 124", 1)
if n ~= 1 then
    T:arm("MUTANT setup: the rc >= 128 rule is present to remove", false, "pattern not found")
else
    local drv = "-- @env PATH HOME\nlocal M = (function()\n" .. mutated .. "\nend)()\n"
        .. "verdict.emit(\"ok:credential-secret-service:\" .. M.state(), 0)\n"
    fs.write(W.rel .. "/mutant.lua", drv)
    world({ out = "org.freedesktop.secrets", rc = "134" })
    local s = run({ BASH, D .. "/harness.sh" }, BUS) -- native-argv: the reference
    local m = run({ RUNNER, "script", "run", D .. "/mutant.lua", "--", "secret-service" }, BUS)
    T:arm("MUTANT without the rc >= 128 rule diverges from the .sh (parity has teeth)",
        text.trim(s.stdout or "") == "unknown" and text.trim(m.stdout or "") == "ok:credential-secret-service:serving",
        "sh=" .. text.trim(s.stdout or "") .. " mutant=" .. text.trim(m.stdout or ""))
end

T:finish({ ok = function(k) return "ok:credential-secret-service-parity:" .. k end })
