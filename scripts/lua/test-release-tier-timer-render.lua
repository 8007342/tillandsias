#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:890-27mv, order:1174-6r4k, order:2303-rttr, order:2881-aa6r
-- @env PATH
--
-- test-release-tier-timer-render.lua — does the release-tier installer render a
-- unit that answers the question the release actually gates on?
--
-- REGIME: HERMETIC, and it ARMS NOTHING. XDG_CONFIG_HOME is a scratch dir, and
-- a STUB systemctl leads PATH: it answers show-environment and daemon-reload,
-- logs every call, and REFUSES `enable` (arms 1-9), so the installer stops
-- before arming a timer. Arms 10-12 let it through to a STUB loginctl. The .sh relied on the real systemctl
-- failing to find the sandboxed unit; on a host with no systemd (darwin) the
-- installer refused with no-systemctl before rendering, and 6 of 8 arms read
-- red on trunk (2303-rttr). The stub makes the render reachable on every host
-- and the "armed nothing" claim hold by construction, not by luck.
--
--   1 both units render into the sandbox
--   2 THE LOAD-BEARING ONE: ExecStart runs local-ci.sh with NO --phase (1174-6r4k)
--   3 the timer carries a schedule directive
--   4 --interval reaches the rendered unit
--   5 negative control: no @PLACEHOLDER@ survives (premise first: units exist)
--   6 negative control: a template with an unknown placeholder is refused
--   7 a refused render leaves no unit behind
--   8 the installer reached the STUB's enable (so no real systemctl was asked)
--   9 this host's real systemd, if any, knows no tillandsias-release-tier unit
--
--  10 a full install: enable, then linger yes | already | failed, exit 0
--  11 --uninstall disables the timer and removes both units
--  12 an option without a value, and an unknown one, are refused with 2
--
-- GRAMMAR ok:release-tier-timer-render:14 arms | violation:release-tier-timer-render:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("release-tier-timer-render")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end
local INSTALLER = "scripts/lua/install-release-tier-timer.lua"

-- The stubs find their log beside themselves: the runner scrubs a child's
-- environment, so a variable set here would not reach them.
local function stub(dir, name, rest)
    fs.write(dir.rel .. "/bin/" .. name,
        "#!/usr/bin/env bash\nD=\"${0%/*}\"\nprintf '%s\\n' \"$*\" >> \"$D/../" .. name .. ".log\"\n" .. rest)
    T:must{ "chmod", "+x", dir.abs .. "/bin/" .. name }
end
-- linger: nil refuses `enable`; "yes" is already lingering; "no" lets
-- enable-linger succeed; "denied" fails it.
local function stub_env(dir, root, linger)
    stub(dir, "systemctl", linger and "exit 0\n" or "case \" $* \" in *' enable '*) exit 1 ;; esac\nexit 0\n")
    stub(dir, "loginctl", "case \"$1\" in show-user) echo " .. (linger or "no") .. " ;; enable-linger) "
        .. (linger == "no" and "exit 0" or "exit 1") .. " ;; esac\n")
    local path = env.get("PATH") or "/usr/bin:/bin"
    return { XDG_CONFIG_HOME = dir.abs .. "/cfg", PATH = dir.abs .. "/bin:" .. path, USER = "fixture-user",
             TILLANDSIAS_REPO_ROOT = root }
end
local function read(p)
    local r = proc.run{ argv = { "cat", p } }
    if r.code ~= 0 then return nil end
    return r.stdout or ""
end
local function install(dir, root, linger, ...)
    local r = T:run{ PLAN, "script", "run", INSTALLER, "--", cwd = root, env = stub_env(dir, root, linger), timeout_ms = 60000, ... }
    local lines = text.lines(text.trim(r.stdout or ""))
    return lines[#lines] or "", r.code
end

-- 1-5, 8: the real installer, rendered into a sandbox.
local S = T:scratch("render")
fs.mkdir(S.rel .. "/bin")
local v = install(S, ROOT, nil, "--interval", "24h", "--boot-delay", "45min", "--timeout", "180m")
local units = S.abs .. "/cfg/systemd/user"
local svc = read(units .. "/tillandsias-release-tier.service")
local tmr = read(units .. "/tillandsias-release-tier.timer")
T:arm("1 both units render", svc ~= nil and tmr ~= nil, "missing under " .. units .. " (installer said " .. v .. ")")

local exec_line = (svc or ""):match("\nExecStart=[^\n]*") or ((svc or ""):match("^ExecStart=[^\n]*"))
exec_line = exec_line and text.trim(exec_line) or ""
T:arm("2 the service runs local-ci.sh with no --phase (a full-tier answer)",
    exec_line:find("local-ci.sh", 1, true) ~= nil and exec_line:find("--phase", 1, true) == nil,
    "ExecStart: " .. (exec_line ~= "" and exec_line or "<absent>"))

local sched = 0
for _, l in ipairs(text.lines(tmr or "")) do
    for _, d in ipairs({ "OnCalendar", "OnUnitInactiveSec", "OnUnitActiveSec", "OnBootSec", "OnActiveSec" }) do
        if l:sub(1, #d + 1) == d .. "=" then sched = sched + 1 end
    end
end
T:arm("3 the timer carries at least one schedule directive", sched >= 1, "no recognised schedule directive")

local has_interval = false
for _, l in ipairs(text.lines(tmr or "")) do if l == "OnUnitInactiveSec=24h" then has_interval = true end end
T:arm("4 --interval reaches the unit", has_interval, "OnUnitInactiveSec=24h not found in the rendered timer")

local left = (svc or ""):match("@[A-Z]*@") or (tmr or ""):match("@[A-Z]*@")
T:arm("5 no placeholder survives the render", svc ~= nil and tmr ~= nil and left == nil,
    (svc == nil or tmr == nil) and "cannot tell: the units were never rendered" or ("placeholder left: " .. tostring(left)))

local log = read(S.abs .. "/systemctl.log") or ""
T:arm("8 the installer reached the stub's enable, so no real systemctl was asked",
    v == "fail:install:enable-timer" and log:find("enable", 1, true) ~= nil,
    "verdict=" .. v .. " stub log=[" .. log:gsub("\n", " | ") .. "]")

-- 6-7: a drifted template copy.
local D = T:scratch("drift")
fs.mkdir(D.rel .. "/bin")
T:must{ "cp", "-R", ROOT .. "/packaging", D.abs .. "/packaging" }
T:must{ "git", "init", "-q", D.abs }
fs.mkdir(D.rel .. "/scripts/lua")
fs.mkdir(D.rel .. "/lib/lua")
T:must{ "cp", "-R", ROOT .. "/lib/lua/common", D.abs .. "/lib/lua/" }
T:must{ "cp", ROOT .. "/" .. INSTALLER, D.abs .. "/scripts/lua/" }
local tin = D.rel .. "/packaging/systemd/user/tillandsias-release-tier.timer.in"
fs.write(tin, fs.read(tin) .. "\n# @NOSUCHTOKEN@\n")
local dv = install(D, D.abs)
T:arm("6 an unsubstituted placeholder is refused", dv == "fail:install:unsubstituted-placeholder", "got: " .. dv)
T:arm("7 a refused render leaves no unit behind",
    proc.run{ argv = { "test", "-e", D.abs .. "/cfg/systemd/user/tillandsias-release-tier.timer" } }.code ~= 0,
    "the timer file survived the refusal")

-- 10: past enable, with both commands stubbed.
for _, c in ipairs({ { "yes", "already", false }, { "no", "yes", true }, { "denied", "failed", true } }) do
    local I = T:scratch("linger-" .. c[1])
    fs.mkdir(I.rel .. "/bin")
    local iv, code = install(I, ROOT, c[1], "--interval", "12h")
    local ctl, login = read(I.abs .. "/systemctl.log") or "", read(I.abs .. "/loginctl.log") or ""
    T:arm("10 a full install reports linger=" .. c[2],
        code == 0 and iv == "ok:release-tier-timer-installed:interval=12h:linger=" .. c[2]
            and ctl:find("--user daemon-reload\n--user enable --now tillandsias-release-tier.timer\n", 1, true) ~= nil
            and (login:find("enable-linger fixture-user", 1, true) ~= nil) == c[3],
        "rc=" .. tostring(code) .. " " .. iv .. " [" .. ctl .. login .. "]")
end

-- 11: S still holds arm 1's units.
local uv, ucode = install(S, ROOT, "yes", "--uninstall")
local ulog = read(S.abs .. "/systemctl.log") or ""
T:arm("11 --uninstall disables the timer and removes both units",
    ucode == 0 and uv == "ok:release-tier-timer-uninstalled"
        and ulog:find("--user disable --now tillandsias-release-tier.timer", 1, true) ~= nil
        and read(units .. "/tillandsias-release-tier.service") == nil and read(units .. "/tillandsias-release-tier.timer") == nil,
    "rc=" .. tostring(ucode) .. " " .. uv)

local mv, mcode = install(S, ROOT, nil, "--interval")
local xv, xcode = install(S, ROOT, nil, "--bogus")
T:arm("12 an option without a value and an unknown option are refused with 2",
    mcode == 2 and mv == "fail:install:empty-argument" and xcode == 2 and xv == "fail:install:usage",
    tostring(mcode) .. " " .. mv .. " / " .. tostring(xcode) .. " " .. xv)

-- 9: the real user session, when this host has one.
local real = fixture.which("systemctl")
if not real or real == "" then
    T:arm("9 no systemd on this host: nothing could be armed", true)
else
    local r = proc.run{ argv = { real, "--user", "list-unit-files" }, timeout_ms = 30000 }
    T:arm("9 the fixture armed nothing on this host",
        not (r.stdout or ""):find("tillandsias-release-tier", 1, true),
        "tillandsias-release-tier is known to the real user session")
end

T:finish()
