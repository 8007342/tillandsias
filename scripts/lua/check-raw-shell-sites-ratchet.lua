#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2775-rq38
--
-- check-raw-shell-sites-ratchet.lua — SHRINK-ONLY list of scripts/lua files that
-- hand a shell its script on stdin (`<shell>, "-s"`) or as a string (`<shell>, "-c"`).
--
-- `bash -s` reads the script from the stdin its children inherit, so a child
-- that reads stdin eats the rest of the script and the lines after it never
-- run, silently (1520-zjmk). lib/lua/common/shell.lua runs the body as a FILE
-- with empty stdin and `set -euo pipefail`; new code uses it.
--
-- A scripts/lua/*.lua (tests included: they embed the most shell) is LISTED when
-- a non-comment line has an identifier naming a shell (SH, BASH, sh,
-- posix_shell(), ...) immediately before `"-s"` or `"-c"`. File-level: one site
-- lists the file, so the count is of FILES, not sites.
--
-- Floor: scripts/portability/raw-shell-sites-floor.txt. It may only shrink:
--   a listed file NOT in the floor           -> violation (use common.shell)
--   a floor line whose file no longer lists  -> violation (delete the line)
--
-- Grammar (one line):
--   ok:raw-shell-sites-ratchet:<n> listed                              exit 0
--   violation:raw-shell-sites-ratchet:<new>-new:<stale>-stale          exit 1
--   refused:raw-shell-sites-ratchet:no-floor                           exit 1
local FLOOR = "scripts/portability/raw-shell-sites-floor.txt"
local ok_floor, floor_text = pcall(fs.read, FLOOR)
if not ok_floor or not floor_text then
    log.raw("REFUSED: " .. FLOOR .. " is missing or unreadable\n")
    verdict.emit("refused:raw-shell-sites-ratchet:no-floor", 1)
end

local function lines(s)
    local t = {}
    for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end

local floor = {}
for _, l in ipairs(lines(floor_text)) do
    local v = text.trim((l:gsub("#.*$", "")))
    if v ~= "" then floor[v] = true end
end

local function raw_site(src)
    for l in (src .. "\n"):gmatch("([^\n]*)\n") do
        if not l:match("^%s*%-%-") then
            for id in l:gmatch("([%w_%.%(%)]+),%s*\"%-[sc]\"") do
                local base = id:gsub("%(%)$", ""):match("[%w_]+$") or ""
                local lb = base:lower()
                if lb == "sh" or lb == "bash" or lb:find("^sh[_%w]*$") or lb:find("shell") or lb:find("bash") then return true end
            end
        end
    end
    return false
end
local listed, n = {}, 0
for _, name in ipairs(fs.list("scripts/lua") or {}) do
    if name:match("%.lua$") then
        local p = "scripts/lua/" .. name
        local okr, src = pcall(fs.read, p)
        if okr and src and raw_site(src) then
            listed[p] = true
            n = n + 1
        end
    end
end

local new, stale = {}, {}
for p in pairs(listed) do if not floor[p] then new[#new + 1] = p end end
for p in pairs(floor) do if not listed[p] then stale[#stale + 1] = p end end
table.sort(new); table.sort(stale)
for _, p in ipairs(new) do
    log.raw("  new: " .. p .. " hands a shell its script on stdin (-s) or as a string (-c): use common.shell\n")
end
for _, p in ipairs(stale) do
    log.raw("  stale: " .. p .. " no longer lists (fixed or gone): remove its line from " .. FLOOR .. "\n")
end
if #new > 0 or #stale > 0 then
    verdict.emit("violation:raw-shell-sites-ratchet:" .. #new .. "-new:" .. #stale .. "-stale", 1)
end
verdict.emit("ok:raw-shell-sites-ratchet:" .. n .. " listed", 0)
