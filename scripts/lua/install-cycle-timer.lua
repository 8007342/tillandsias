#!/usr/bin/env -S tillandsias-plan script run
-- @env XDG_CONFIG_HOME XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS HOME USER PATH TILLANDSIAS_REPO_ROOT
-- @trace order:856-s56y, order:2743-hqkg
-- freshness: ported 2026-12-09 lenovinha (order 2743-hqkg) from scripts/install-cycle-timer.sh
--
-- install-cycle-timer.lua — arm the durable Linux scheduler for unattended
-- Tillandsias cycles: render packaging/systemd/user/tillandsias-cycle.{service,
-- timer}.in for THIS checkout, install them as systemd USER units, enable the
-- timer now and at boot, and enable lingering so the whole thing survives
-- logout — the property ./repeat lacks and the attestation gaps are made of.
--
-- Idempotent: re-running re-renders and reloads. Per-host interval (856-s56y
-- exit criterion 3): pass --interval; operator mandate is 4h for roughly-4-core
-- hosts, 1h-2h for fast hosts.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/install-cycle-timer.lua -- --interval 2h [--boot-delay 10min] [--uninstall]
--
-- Verdict grammar (exactly one line on stdout, last):
--   ^(ok:cycle-timer-installed:interval=[^:]+:linger=(yes|already|failed)|ok:cycle-timer-uninstalled|fail:install:[a-z-]+)$
-- Exit: 0 installed/uninstalled; 1 a fail:install verdict or linger=failed; 2 usage.
--
-- proc.run children start from a scrubbed environment and `systemctl --user`
-- needs the session bus, so the variables it reads are forwarded explicitly
-- (as check-cycle-scheduler.lua does).

local interval, bootdelay, uninstall = "1h", "10min", false
local i = 1
local function usage()
    verdict.emit("fail:install:usage", 2, "usage: install-cycle-timer.lua [--interval 2h] [--boot-delay 10min] [--uninstall]")
end
while arg[i] do
    local a = arg[i]
    if a == "--interval" then interval = arg[i + 1] or usage(); i = i + 2
    elseif a == "--boot-delay" then bootdelay = arg[i + 1] or usage(); i = i + 2
    elseif a == "--uninstall" then uninstall = true; i = i + 1
    else usage() end
end

local function fwd(names)
    local e = {}
    for _, n in ipairs(names) do
        local v = env.get(n)
        if v and v ~= "" then e[n] = v end
    end
    return e
end
local ENV = fwd({ "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "HOME", "USER", "PATH" })
local function sh(argv)
    local r = proc.run({ argv = argv, env = ENV, timeout_ms = 30000 })
    return r.status == "exited" and r.code == 0, text.trim(r.stdout or "")
end
local function fail(why) verdict.emit("fail:install:" .. why, 1) end

local checkout = env.get("TILLANDSIAS_REPO_ROOT")
if checkout == nil or checkout == "" then
    local ok, top = sh({ "git", "rev-parse", "--show-toplevel" })
    if not ok or top == "" then fail("not-a-checkout") end
    checkout = top
end
local cfg = env.get("XDG_CONFIG_HOME")
if cfg == nil or cfg == "" then cfg = (env.get("HOME") or "") .. "/.config" end
local unit_dir = cfg .. "/systemd/user"

if not sh({ "systemctl", "--version" }) then fail("no-systemctl") end
if not sh({ "systemctl", "--user", "show-environment" }) then fail("no-user-session") end

if uninstall then
    sh({ "systemctl", "--user", "disable", "--now", "tillandsias-cycle.timer" })
    sh({ "rm", "-f", unit_dir .. "/tillandsias-cycle.service", unit_dir .. "/tillandsias-cycle.timer" })
    sh({ "systemctl", "--user", "daemon-reload" })
    verdict.emit("ok:cycle-timer-uninstalled", 0)
end

-- fs.* is confined to the repository root; the unit dir is under
-- $XDG_CONFIG_HOME, so directory and files are written through proc.run.
if not sh({ "mkdir", "-p", unit_dir }) then fail("unit-dir") end
for _, unit in ipairs({ "service", "timer" }) do
    local src = checkout .. "/packaging/systemd/user/tillandsias-cycle." .. unit .. ".in"
    local body = fs.exists(src) and fs.read(src) or nil
    if body == nil then fail("template-missing") end
    -- Plain (non-pattern) replacement: a path or interval with % or - must
    -- land verbatim, as sed's literal s||| did.
    local function sub(s, k, v)
        local out, from = {}, 1
        while true do
            local a, b = s:find(k, from, true)
            if not a then out[#out + 1] = s:sub(from); break end
            out[#out + 1] = s:sub(from, a - 1); out[#out + 1] = v; from = b + 1
        end
        return table.concat(out)
    end
    body = sub(sub(sub(body, "@CHECKOUT@", checkout), "@INTERVAL@", interval), "@BOOTDELAY@", bootdelay)
    local w = proc.run({ argv = { "tee", unit_dir .. "/tillandsias-cycle." .. unit }, env = ENV, stdin = body, timeout_ms = 15000 })
    if not (w.status == "exited" and w.code == 0) then fail("write-unit") end
end

if not sh({ "systemctl", "--user", "daemon-reload" }) then fail("daemon-reload") end
if not sh({ "systemctl", "--user", "enable", "--now", "tillandsias-cycle.timer" }) then fail("enable-timer") end

-- Lingering: without it every user unit dies at logout, exactly like the
-- foreground loop this replaces. `loginctl enable-linger` for one's own user
-- needs no privilege on stock Fedora; report rather than die if policy differs.
local user = env.get("USER") or ""
local _, linger = sh({ "loginctl", "show-user", user, "--property=Linger", "--value" })
local state
if linger == "yes" then state = "already"
elseif sh({ "loginctl", "enable-linger", user }) then state = "yes"
else state = "failed" end

verdict.emit("ok:cycle-timer-installed:interval=" .. interval .. ":linger=" .. state, state == "failed" and 1 or 0)
