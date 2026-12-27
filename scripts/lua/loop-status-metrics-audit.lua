#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_LOOP_STATUS_DIR
-- @trace order:1001-q3zf, order:1243-yiyq
--
-- loop-status-metrics-audit.lua — the cross-host cycle-metrics audit, as a
-- COMMAND rather than prose in a skill. Ported from
-- scripts/loop-status-metrics-audit.sh (deleted with this port); every rule
-- below is the .sh's, kept.
--
-- WHY A FILE: on 2026-09-05 the coordinator retyped this loop from memory and
-- dropped two fixes; a corrected instrument that lives in prose gets
-- paraphrased.
--
-- THE DEFECTS THIS FILE EXISTS TO NOT HAVE:
--  1 SORT BY NAME, NEVER BY MTIME. Entry names begin with a UTC stamp, so a
--    reverse lexical sort IS newest-first; mtimes are checkout times.
--  2 MATCH THE WHOLE MACHINE SHAPE, NOT AN ANCHOR TOKEN: candidates=,
--    floor_ms=, min_runs= and top3= in order. Prose quoting the anchor cannot
--    satisfy it. No line anchor: two hosts indent their pasted block.
--  3 A HOST THAT WRITES TWO ENTRIES PER CYCLE IS NOT A HOST THAT STOPPED
--    PASTING: a NOT-PASTING row names the last entry that did paste.
--  4 (1243-yiyq) THE ANCHOR TOLERATES INTERPOSED key=value FIELDS between
--    `skippable:` and `candidates=` — one added field (window=7d) once broke
--    every match for twelve days while the audit printed a healthy count.
--    Deliberately not "anything": that would let prose satisfy it.
--
-- A stem that is a PLATFORM LABEL is a shared bucket, not a host (1012-hu7d);
-- buckets are reported by COUNT. The stem is everything after the
-- `<timestamp>z-[<8hex>-]` prefix, never the text after the last dash.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/loop-status-metrics-audit.lua
--   tillandsias-plan script run scripts/lua/loop-status-metrics-audit.lua -- --match <line>
--     (--match answers whether <line> carries the machine shape; the fixture's
--      tie to the real emitter uses it, so the shape lives in one place)
--
-- Output: one row per stem, then the verdict (grammar changed from the .sh's
-- bare rows=/stderr lines by coordinator ruling 2026-12-07; exit codes kept):
--   <host> skippable: ...candidates=... top3=...       a host pasting its metrics
--   <host> NOT-PASTING (newest: <f>) last-paste=<ts>   newest entry has no machine line
--   <host> NOT-PASTING (<f>) last-paste=never
--   unattributed-bucket <name> entries=<n>
--   ok:loop-status-metrics-audit:rows=<n> stems=<n>                         exit 0
--   violation:loop-status-metrics-audit:dropped-stem:rows=<n> stems=<n>     exit 1
--   blocked:loop-status-metrics-audit:no-loop-status-dir:<dir>              exit 2
--   blocked:loop-status-metrics-audit:no-prefixed-entries:<dir>             exit 2
--   refused:loop-status-metrics-audit:usage                                 exit 2
--   violation:loop-status-metrics-audit:anchor-matches-nothing:<n> stem(s)  exit 3
--     (FORMAT DRIFT in scripts/cycle-metrics.sh is far likelier than every
--      host stopping at once: compare SHAPE before concluding about hosts)
--   ok:loop-status-metrics-audit:match / violation:loop-status-metrics-audit:no-match  (--match; 0/1)

local P = "loop-status-metrics-audit"
local BUCKETS = { linux = 1, macos = 1, windows = 1, forge = 1, ["linux-immutable"] = 1, ["linux-mutable"] = 1 }

-- The machine shape, ERE equivalent:
--   skippable: ([a-z_]+=[^ ]+ )*candidates=[0-9]+ floor_ms=[0-9]+ min_runs=[0-9]+ top3=[^`|·]*
-- Returns the first match in s, or nil.
local function shape(s)
    local init = 1
    while true do
        local a, b = s:find("skippable: ", init, true)
        if not a then return nil end
        local p = b + 1
        while true do
            local _, e = s:find("^candidates=%d+ floor_ms=%d+ min_runs=%d+ top3=", p)
            if e then
                local q = e + 1
                while q <= #s do
                    local c = s:sub(q, q)
                    if c == "`" or c == "|" or c == "\n" or s:sub(q, q + 1) == "\194\183" then break end
                    q = q + 1
                end
                return s:sub(a, q - 1)
            end
            local _, f = s:find("^[a-z_]+=[^ \n]+ ", p)
            if not f then break end
            p = f + 1
        end
        init = a + 1
    end
end

if arg[1] == "--match" then
    if not arg[2] then verdict.emit("refused:" .. P .. ":usage", 2) end
    if shape(arg[2]) then verdict.emit("ok:" .. P .. ":match", 0) end
    verdict.emit("violation:" .. P .. ":no-match", 1)
elseif arg[1] then
    print("  usage: loop-status-metrics-audit.lua [--match <line>]")
    verdict.emit("refused:" .. P .. ":usage", 2)
end

local DIR = env.get("TILLANDSIAS_LOOP_STATUS_DIR")
if not DIR or DIR == "" then DIR = "plan/loop_status.d" end

local ls = proc.run{ argv = { "ls", "-1", DIR }, timeout_ms = 30000 }
if ls.status ~= "exited" or ls.code ~= 0 then verdict.emit("blocked:" .. P .. ":no-loop-status-dir:" .. DIR, 2) end

local function cat(f)
    local r = proc.run{ argv = { "cat", f }, timeout_ms = 30000 }
    return (r.status == "exited" and r.code == 0) and (r.stdout or "") or ""
end

-- stem -> list of entry paths
local by_stem, stems = {}, {}
local n_entries = 0
for _, name in ipairs(text.lines(ls.stdout or "")) do
    local rest = name:match("^%d%d%d%d%d%d%d%dt%d%d%d%d%d%dz%-(.+)%.md$")
    if rest and not rest:find("/", 1, true) then
        local s = rest:match("^[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]%-(.+)$") or rest
        if not by_stem[s] then by_stem[s] = {}; stems[#stems + 1] = s end
        table.insert(by_stem[s], DIR .. "/" .. name)
        n_entries = n_entries + 1
    end
end
if n_entries == 0 then verdict.emit("blocked:" .. P .. ":no-prefixed-entries:" .. DIR, 2) end
table.sort(stems)

local rows, matched = 0, 0
for _, h in ipairs(stems) do
    rows = rows + 1
    local files = by_stem[h]
    if BUCKETS[h] then
        print("unattributed-bucket " .. h .. " entries=" .. #files)
    else
        -- Reverse LEXICAL sort on a UTC-stamped name: newest first, no clock.
        table.sort(files, function(x, y) return x > y end)
        local f = files[1]
        local line = shape(cat(f))
        if line then
            matched = matched + 1
            print(h .. " " .. line)
        else
            local prev
            for i = 2, #files do
                if shape(cat(files[i])) then prev = files[i]; break end
            end
            if prev then
                local ts = prev:match("([0-9]+t[0-9]+z)[^/]*$") or "?"
                print(h .. " NOT-PASTING (newest: " .. f .. ") last-paste=" .. ts)
            else
                print(h .. " NOT-PASTING (" .. f .. ") last-paste=never")
            end
        end
    end
end

if matched == 0 and rows > 0 then
    print("  The anchor matched NOTHING across the whole corpus. Far more likely FORMAT")
    print("  DRIFT in scripts/cycle-metrics.sh than every host stopping at once. Compare a")
    print("  recent entry's skippable: line against the shape in this file before")
    print("  concluding anything about hosts, and do NOT route plain asks on this run.")
    verdict.emit("violation:" .. P .. ":anchor-matches-nothing:" .. rows .. " stem(s) enumerated, 0 readable metrics lines", 3)
end
if rows ~= #stems then
    verdict.emit("violation:" .. P .. ":dropped-stem:rows=" .. rows .. " stems=" .. #stems, 1)
end
verdict.emit("ok:" .. P .. ":rows=" .. rows .. " stems=" .. #stems, 0)
