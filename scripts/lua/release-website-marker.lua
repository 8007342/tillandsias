#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1846-dykd
--
-- release-website-marker.lua — ported from scripts/release-website-marker.sh,
-- same output and exit codes.
--
-- Usage: tillandsias-plan script run scripts/lua/release-website-marker.lua -- <previous-stable-commit|''> <release-commit>
--
-- Prints, one per line, the reason of every `Website-Update: <reason>` commit
-- trailer in <previous-stable>..<release>, oldest first, de-duplicated. Prints
-- nothing else when no commit in the range carries one. The LAST stdout line is the
-- runner's verdict, `ok:website-marker:<n>-reasons` (exit 0); a caller drops it.
-- An unresolvable commit is `refused:website-marker:...` (exit 2, why/remedy on
-- stderr). The .sh had no verdict line; the Lua runner requires one (1384-bqhy).
--
-- Operator request 2026-10-24: some releases need a website update. The trailer
-- travels with the change that causes it, so the author states it once, and the
-- marker is recomputable from git at any time. With no previous stable (the
-- first promotion) the range is the release's whole history.

local prev, release = arg[1] or "", arg[2] or ""

local function refuse(v, why, remedy)
    io.stderr:write("  why: " .. why .. "\n  remedy: " .. remedy .. "\n")
    verdict.emit(v, 2)
end

if release == "" then
    refuse("refused:website-marker:usage",
        "no release commit was given",
        "run with -- <previous-stable-commit|''> <release-commit>")
end

local function resolves(rev)
    local r = proc.run{ argv = { "git", "rev-parse", "--verify", "-q", rev .. "^{commit}" }, timeout_ms = 30000 }
    return r.status == "exited" and r.code == 0
end

if not resolves(release) then
    refuse("refused:website-marker:unresolvable:" .. release,
        "the release commit is not in this repository, so its range cannot be read",
        "fetch the release tag (git fetch origin tag <tag>) and run again")
end
local range = release
if prev ~= "" then
    if not resolves(prev) then
        refuse("refused:website-marker:unresolvable:" .. prev,
            "the previous stable commit is not in this repository",
            "fetch the stable tag (git fetch origin tag stable) or pass '' for a first promotion")
    end
    range = prev .. ".." .. release
end

local r = proc.run{ argv = { "git", "log", "--reverse",
    "--format=%(trailers:key=Website-Update,valueonly)", range }, timeout_ms = 60000 }
if r.status ~= "exited" or r.code ~= 0 then
    refuse("refused:website-marker:git-log-failed:" .. range,
        "git log over the range did not run to completion",
        "run git log " .. range .. " by hand to see why")
end

local seen, n = {}, 0
for line in (r.stdout or ""):gmatch("([^\n]*)\n?") do
    local v = line:match("^%s*(.-)%s*$")
    if v ~= "" and not seen[v] then
        seen[v] = true
        n = n + 1
        print(v)
    end
end
verdict.emit("ok:website-marker:" .. n .. "-reasons", 0)
