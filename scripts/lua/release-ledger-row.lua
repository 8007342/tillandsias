#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1004-ynn8, order:380
--
-- release-ledger-row.lua: print the README release-ledger row for one tag, for the smoke runbook.
-- It replaces two awk copies in the skill body: the skill runtime rewrote their dollar-digit fields,
-- they compared versions as text (v56.9 after v56.11), and they missed spans spelled "distilled".
--
-- Output: the row. A `first … last` row that covers the tag is printed with a note, only when the tag
-- has no row of its own. With neither, `NO LEDGER ROW for <tag>`: a finding about the release, so exit 0.
-- Verdict: ok:release-ledger-row:exact | ok:release-ledger-row:span | skip:release-ledger-row:no-row:<tag>
--        | refused:release-ledger-row:<bad-tag|usage> | could-not-run:release-ledger-row:no-readme
--
-- Usage: tillandsias-plan script run scripts/lua/release-ledger-row.lua -- <tag> [--readme <path>]

local N = "release-ledger-row"
local args = arg or {}
local tag, readme, i = nil, "README.md", 1
while i <= #args do
    if args[i] == "--readme" and args[i + 1] then readme = args[i + 1]; i = i + 2
    elseif not tag and args[i]:sub(1, 2) ~= "--" then tag = args[i]; i = i + 1
    else
        log.raw("  why: this takes one tag and an optional --readme <path>")
        log.raw("  remedy: pass the tag the runbook resolved, for example -- v56.12.5.1")
        verdict.emit("refused:" .. N .. ":usage", 2)
    end
end
local function parts(v)
    local a, b, c, d = v:match("^v(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    return a and { tonumber(a), tonumber(b), tonumber(c), tonumber(d) }
end
local function le(x, y)
    for k = 1, 4 do if x[k] ~= y[k] then return x[k] < y[k] end end
    return true
end
local want = parts(tag or "")
if not want then
    log.raw("  why: the tag is empty or malformed: '" .. tostring(tag) .. "'")
    log.raw("  remedy: run the runbook's resolve block first, so SMOKE_TAG is set")
    verdict.emit("refused:" .. N .. ":bad-tag", 2)
end
local okr, body = pcall(fs.read, readme)
if not okr or not body then
    log.raw("  why: " .. readme .. " could not be read")
    log.raw("  remedy: run this from the checkout")
    verdict.emit("could-not-run:" .. N .. ":no-readme", 2)
end

local exact, spans = {}, {}
for l in body:gmatch("[^\r\n]+") do
    local first, rest = l:match("^| (v[%d%.]+)(.*)$")
    local lo = first and parts(first)
    if lo then
        local last = rest:match("^ … (v[%d%.]+)")
        local hi = last and parts(last)
        if hi then
            if le(lo, want) and le(want, hi) then spans[#spans + 1] = l end
        elseif first == tag then exact[#exact + 1] = l end
    end
end
if #exact > 0 then
    print(table.concat(exact, "\n"))
    verdict.emit("ok:" .. N .. ":exact", 0)
elseif #spans > 0 then
    print(table.concat(spans, "\n"))
    print("(row is a DISTILLED span, not a per-release row: claims are series-level)")
    verdict.emit("ok:" .. N .. ":span", 0)
end
print("NO LEDGER ROW for " .. tag)
verdict.emit("skip:" .. N .. ":no-row:" .. tag, 0)
