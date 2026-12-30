#!/usr/bin/env -S tillandsias-plan script run
-- @env XDG_CONFIG_HOME HOME USER TILLANDSIAS_REPO_ROOT
-- @trace order:890-27mv, order:856-s56y, order:1174-6r4k, order:2881-aa6r
--
-- install-release-tier-timer.lua — arm a durable cadence for the tier the
-- RELEASE gates on, so it is answered on a clock instead of when somebody tries
-- to ship. Ported from install-release-tier-timer.sh; sibling of
-- install-cycle-timer.lua.
--
-- WHY. The recurring loop gates on `./build.sh --check`, the release on
-- `--ci-full`, and nothing in between runs the quick litmus tier. Measured on
-- yoga 2026-09-15, months into daily attested cycles, check-release-tier-
-- freshness.lua answered never:release-tier with 35 phase-only records.
--
-- WHY A TIMER AND NOT A CYCLE STEP. The full tier in every cycle would make the
-- cheap loop expensive and the answer no fresher than the slowest host.
--
-- It does NOT run the tier now: an installer that takes a measurement becomes
-- one nobody dares run. Use scripts/local-ci.sh for that.
--
-- Idempotent: re-running re-renders and reloads.
--
-- Usage: tillandsias-plan script run scripts/lua/install-release-tier-timer.lua --
--          [--interval 24h] [--boot-delay 45min] [--timeout 180m] [--uninstall]
--
-- Verdict (one line on stdout, last):
--   ok:release-tier-timer-installed:interval=<i>:linger=(yes|already|failed)   0
--   ok:release-tier-timer-uninstalled                                          0
--   fail:install:(usage|empty-argument)                                        2
--   fail:install:<reason>                                                      1
-- A verdict call ends the script.

local UNIT = "tillandsias-release-tier"
local opt = { ["--interval"] = "24h", ["--boot-delay"] = "45min", ["--timeout"] = "180m" }
local uninstall = false
local i = 1
while arg[i] do
    if arg[i] == "--uninstall" then
        uninstall, i = true, i + 1
    elseif opt[arg[i]] then
        opt[arg[i]], i = arg[i + 1] or "", i + 2
    else
        verdict.emit("fail:install:usage", 2, "usage: install-release-tier-timer.lua "
            .. "[--interval 24h] [--boot-delay 45min] [--timeout 180m] [--uninstall]")
    end
end
for _, v in pairs(opt) do
    if v == "" then verdict.emit("fail:install:empty-argument", 2) end
end

local function fail(why) verdict.emit("fail:install:" .. why, 1) end
local function run(argv, stdin)
    local r = proc.run{ argv = argv, stdin = stdin, timeout_ms = 30000 }
    return r.status == "exited" and r.code == 0, text.trim(r.stdout or "")
end
local function userctl(...) return run{ "systemctl", "--user", ... } end

local checkout = env.get("TILLANDSIAS_REPO_ROOT") or ""
if checkout == "" then checkout = require("common.fixture").repo_root() end
local config = env.get("XDG_CONFIG_HOME") or ""
if config == "" then config = (env.get("HOME") or "") .. "/.config" end
local unit_dir = config .. "/systemd/user"
local function installed(kind) return unit_dir .. "/" .. UNIT .. "." .. kind end

if not run{ "systemctl", "--version" } then fail("no-systemctl") end
if not userctl("show-environment") then fail("no-user-session") end

if uninstall then
    userctl("disable", "--now", UNIT .. ".timer")
    run{ "rm", "-f", installed("service"), installed("timer") }
    userctl("daemon-reload")
    verdict.emit("ok:release-tier-timer-uninstalled", 0)
end

-- Both units are rendered and checked before either is written.
local value = { CHECKOUT = checkout, INTERVAL = opt["--interval"], BOOTDELAY = opt["--boot-delay"], TIMEOUT = opt["--timeout"] }
local unit = {}
for _, kind in ipairs({ "service", "timer" }) do
    local src = checkout .. "/packaging/systemd/user/" .. UNIT .. "." .. kind .. ".in"
    if not fs.exists(src) then fail("template-missing") end
    unit[kind] = fs.read(src):gsub("@([A-Z]+)@", value)
    -- systemd accepts a unit that still carries a placeholder and then behaves
    -- strangely: the template gained one this script does not know about.
    if unit[kind]:find("@[A-Z]*@") then fail("unsubstituted-placeholder") end
end
-- fs.* is confined to the repository, and the unit directory is outside it.
if not run{ "mkdir", "-p", unit_dir } then fail("unit-dir") end
for kind, body in pairs(unit) do
    if not run({ "tee", installed(kind) }, body) then fail("write-unit") end
end

if not userctl("daemon-reload") then fail("daemon-reload") end
if not userctl("enable", "--now", UNIT .. ".timer") then fail("enable-timer") end

-- Without lingering every user unit dies at logout. Enabling it for one's own
-- user needs no privilege on stock Fedora; report it when policy differs.
local user = env.get("USER") or ""
local _, linger = run{ "loginctl", "show-user", user, "--property=Linger", "--value" }
local state = linger == "yes" and "already" or run{ "loginctl", "enable-linger", user } and "yes" or "failed"
verdict.emit("ok:release-tier-timer-installed:interval=" .. opt["--interval"] .. ":linger=" .. state, 0)
