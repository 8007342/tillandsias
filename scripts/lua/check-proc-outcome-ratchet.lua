#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2768-ys8s
--
-- check-proc-outcome-ratchet.lua — SHRINK-ONLY list of deciders that call
-- proc.run and never read how it ended.
--
-- proc.run does not raise for a program that cannot start, times out or is
-- killed: it returns a table whose `code` is absent. A decider that reads
-- only `r.code == 0` (or only stdout) turns "could not run" into an answer.
-- lib/lua/common/proc.lua types the outcome once (ran / failed /
-- could-not-run); its pilot was check-added-test-is-referenced.lua, which
-- printed ok when git could not spawn.
--
-- A non-test scripts/lua/*.lua is LISTED when it contains `proc.run` and
-- none of `.ok`, `.status` or `common.proc`. That is a FILE-level, lenient
-- test: one read anywhere clears the whole file, so the list is a lower bound
-- on unread CALL SITES, not a census of them.
--
-- The floor is scripts/portability/proc-outcome-unread-floor.txt, one repo
-- path per line (# comments allowed). It may only shrink:
--   a listed file NOT in the floor     -> violation (new code must use common.proc)
--   a floor line whose file no longer lists (fixed, or deleted) -> violation
--                                         (remove the line: the floor shrinks)
--
-- Grammar (one line):
--   ok:proc-outcome-ratchet:<n> listed                                 exit 0
--   violation:proc-outcome-ratchet:<new>-new:<stale>-stale             exit 1
--   refused:proc-outcome-ratchet:no-floor                              exit 1
local FLOOR = "scripts/portability/proc-outcome-unread-floor.txt"
local ok_floor, floor_text = pcall(fs.read, FLOOR)
if not ok_floor or not floor_text then
    log.raw("REFUSED: " .. FLOOR .. " is missing or unreadable\n")
    verdict.emit("refused:proc-outcome-ratchet:no-floor", 1)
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

local listed, n = {}, 0
for _, name in ipairs(fs.list("scripts/lua") or {}) do
    if name:match("%.lua$") and not name:match("^test%-") then
        local p = "scripts/lua/" .. name
        local okr, src = pcall(fs.read, p)
        if okr and src and src:find("proc.run", 1, true)
            and not src:find("%.ok%f[^%w_]") and not src:find("%.status%f[^%w_]")
            and not src:find("common.proc", 1, true) then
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
    log.raw("  new: " .. p .. " calls proc.run and never reads .ok/.status: use common.proc (r.outcome)\n")
end
for _, p in ipairs(stale) do
    log.raw("  stale: " .. p .. " no longer lists (fixed or gone): remove its line from " .. FLOOR .. "\n")
end
if #new > 0 or #stale > 0 then
    verdict.emit("violation:proc-outcome-ratchet:" .. #new .. "-new:" .. #stale .. "-stale", 1)
end
verdict.emit("ok:proc-outcome-ratchet:" .. n .. " listed", 0)
