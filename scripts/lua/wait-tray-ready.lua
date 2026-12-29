#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2641-zbcu, order:1751-ipuw, order:2641-m7qf
--
-- wait-tray-ready.lua — wait for the macOS tray's OWN bring-up to finish, by reading its
-- log, before a smoke touches the VM (2641-zbcu).
--
-- WHY. install-macos.sh reopens the app. On an unclean previous stop that tray starts a
-- REBUILD in ~/Library/Application Support/tillandsias, and a `--provision` started beside
-- it races it for the same image (v56.12.6.1, 2026-12-06: rootfs.qcow2 ENOENT). So the
-- in-place lane waits for the running tray first.
--
-- WHAT ENDS THE WAIT. `event=Routing Proxy` on a line at or after --since. NOT the first
-- `phase=Ready`: a Ready whose event is "Securing Vault" comes before the vault is safe, and
-- quitting there left a disk that could not unseal (1751-ipuw). A failure line ends it red,
-- and so do four "no longer live" polls (the VM stopped; 2641-m7qf: the tray itself never
-- says so). Silence ends in a named timeout, never a pass.
--
-- --since is compared as text against the log's leading timestamp, so pass it WITHOUT a
-- trailing Z (a "…:26Z" mark sorts after "…:26.293Z" and drops that second).
--
-- Usage: tillandsias-plan script run scripts/lua/wait-tray-ready.lua -- \
--          --log <tray.log> --since <YYYY-MM-DDTHH:MM:SS> [--timeout-s 2400] [--poll-ms 20000]
-- Verdicts (one line on stdout):
--   ok:tray-ready:routing-proxy:<log ts>                       exit 0
--   blocked:tray-ready:failed:<first failure line, trimmed>    exit 1
--   blocked:tray-ready:vm-not-live:<n> polls                   exit 1
--   blocked:tray-ready:timeout:<s>s                            exit 1
--   refused:tray-ready:usage:<why>                             exit 2

local args = arg or {}
local opt = { ["timeout-s"] = "2400", ["poll-ms"] = "20000" }
local i = 1
while i <= #args do
    local k = args[i]:match("^%-%-(.+)$")
    if not k or args[i + 1] == nil then verdict.emit("refused:tray-ready:usage:bad argument " .. tostring(args[i]), 2) end
    opt[k] = args[i + 1]; i = i + 2
end
local LOG, SINCE = opt.log, opt.since
local TIMEOUT, POLL = tonumber(opt["timeout-s"]), tonumber(opt["poll-ms"])
if not LOG or not SINCE or not TIMEOUT or not POLL then
    verdict.emit("refused:tray-ready:usage:need --log and --since (and numeric --timeout-s/--poll-ms)", 2)
end
if not SINCE:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d$") then
    verdict.emit("refused:tray-ready:usage:--since must be YYYY-MM-DDTHH:MM:SS with no trailing Z", 2)
end

-- The log lives outside the repository, so it is read through cat, not fs.
local function lines_since()
    local r = proc.run{ argv = { "cat", LOG }, timeout_ms = 30000 }
    local t = {}
    if r.code ~= 0 then return t end
    for _, l in ipairs(text.lines(r.stdout or "")) do
        local ts = l:match("^(%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d)")
        if ts and ts >= SINCE then t[#t + 1] = l end
    end
    return t
end
local function sleep_ms(ms)
    proc.run{ argv = { "/bin/sleep", string.format("%.3f", ms / 1000) }, timeout_ms = ms + 5000 }
end

local start = time.now_ms()
while true do
    local dead = 0
    for _, l in ipairs(lines_since()) do
        if l:find("event=Routing Proxy", 1, true) then
            verdict.emit("ok:tray-ready:routing-proxy:" .. l:match("^(%S+)"), 0)
        end
        if l:find("Provisioning failed", 1, true) or l:find("Provisioning: FAILED", 1, true) or l:find("panicked", 1, true) then
            verdict.emit("blocked:tray-ready:failed:" .. l:sub(1, 200), 1)
        end
        if l:find("no longer live", 1, true) then dead = dead + 1 end
    end
    if dead >= 4 then verdict.emit("blocked:tray-ready:vm-not-live:" .. dead .. " polls", 1) end
    if time.now_ms() - start >= TIMEOUT * 1000 then
        verdict.emit("blocked:tray-ready:timeout:" .. TIMEOUT .. "s", 1)
    end
    sleep_ms(POLL)
end
