#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_LITMUS_BINDINGS
-- @trace order:2793-69kq
--
-- check-litmus-bindings-sorted.lua — every litmus_tests list in
-- openspec/litmus-bindings.yaml is in byte order, with no duplicate and no
-- malformed entry.
--
-- WHY: two PRs that each bound a new litmus both appended it at the same spot (the
-- end of the ci-release list), so every pair conflicted on this file and the land
-- queue evicted the second: three evictions on 2026-12-11 alone (#2313, #2320,
-- #2336). In byte order, two different ids insert at different places, so they
-- merge cleanly unless they are neighbours. A union merge driver was ruled out
-- (coordinator 2026-12-11): it silently keeps both sides of a real conflict.
--
-- A comment line inside a list belongs to the entry after it and moves with it.
-- The check never dedupes or repairs a malformed line: those are refused.
--
--   ok:litmus-bindings-sorted:<lists> lists,<n> bindings                    rc 0
--   ok:litmus-bindings-sorted:fixed:<k> lists                              rc 0  (--fix)
--   violation:litmus-bindings-sorted:<spec>:<what>[ <spec>:<what>...]      rc 1
--     <what> = unsorted | duplicate=<id> | malformed=<line>
--   could-not-run:litmus-bindings-sorted:<why>                              rc 3
--
-- Usage: tillandsias-plan script run scripts/lua/check-litmus-bindings-sorted.lua [-- --fix]
-- Seam (fixtures): TILLANDSIAS_LITMUS_BINDINGS, a repo-relative path (default the registry).

local PATH = env.get("TILLANDSIAS_LITMUS_BINDINGS") or "openspec/litmus-bindings.yaml"
local FIX = false
for _, a in ipairs(arg or {}) do
    if a == "--fix" then FIX = true else verdict.emit("could-not-run:litmus-bindings-sorted:usage:" .. a, 3) end
end
local src = fs.exists(PATH) and fs.read(PATH) or nil
if not src then verdict.emit("could-not-run:litmus-bindings-sorted:cannot read " .. PATH, 3) end

local lines = {}
local body = src:sub(-1) == "\n" and src or (src .. "\n")
for l in body:gmatch("([^\n]*)\n") do lines[#lines + 1] = l end

local out, bad = {}, {}
local lists, bindings, fixed = 0, 0, 0
local spec = "?"
local i = 1
while i <= #lines do
    local l = lines[i]
    out[#out + 1] = l
    local sid = l:match("^%- spec_id: (%S+)$")
    if sid then spec = sid end
    if l == "  litmus_tests:" then
        lists = lists + 1
        -- collect the list: entries, each with the comment lines above it
        local blocks, pending = {}, {}
        local j = i + 1
        while j <= #lines do
            local m = lines[j]
            if m:match("^%s+#") then pending[#pending + 1] = m
            elseif m:match("^  %- ") then
                blocks[#blocks + 1] = { lead = pending, item = m }
                pending = {}
            else break end
            j = j + 1
        end
        local seen, ids, malformed = {}, {}, false
        for _, b in ipairs(blocks) do
            local id = b.item:match("^  %- (litmus:[a-z0-9][a-z0-9-]*)$")
            if not id then
                malformed = true
                bad[#bad + 1] = spec .. ":malformed=" .. b.item:gsub("%s+", " ")
            else
                bindings = bindings + 1
                if seen[id] then bad[#bad + 1] = spec .. ":duplicate=" .. id end
                seen[id] = true
                b.id = id
                ids[#ids + 1] = id
            end
        end
        local sorted = true
        for k = 2, #ids do if ids[k - 1] >= ids[k] then sorted = false; break end end
        if not sorted and not malformed then
            if FIX then
                table.sort(blocks, function(a, b) return a.id < b.id end)
                fixed = fixed + 1
            else
                bad[#bad + 1] = spec .. ":unsorted"
            end
        end
        for _, b in ipairs(blocks) do
            for _, c in ipairs(b.lead) do out[#out + 1] = c end
            out[#out + 1] = b.item
        end
        for _, c in ipairs(pending) do out[#out + 1] = c end
        i = j
    else
        i = i + 1
    end
end

-- a duplicate is also "unsorted" by the strict order; report it once, as the duplicate
local seen_line, uniq = {}, {}
for _, b in ipairs(bad) do
    local s = b:match("^(.-):duplicate=")
    if s then seen_line[s] = true end
end
for _, b in ipairs(bad) do
    local s = b:match("^(.-):unsorted$")
    if not (s and seen_line[s]) then uniq[#uniq + 1] = b end
end

if #uniq > 0 then
    log.raw("  why: an unsorted list makes every pair of PRs that bind a litmus conflict at the same spot, and the land queue evicts one of them")
    log.raw("  remedy: tillandsias-plan script run scripts/lua/check-litmus-bindings-sorted.lua -- --fix (sorts; it never dedupes or repairs a malformed entry: fix those by hand)")
    verdict.emit("violation:litmus-bindings-sorted:" .. table.concat(uniq, " "), 1)
end
if FIX then
    if fixed > 0 then fs.write(PATH, table.concat(out, "\n") .. "\n") end
    verdict.emit("ok:litmus-bindings-sorted:fixed:" .. fixed .. " lists", 0)
end
verdict.emit("ok:litmus-bindings-sorted:" .. lists .. " lists," .. bindings .. " bindings", 0)
