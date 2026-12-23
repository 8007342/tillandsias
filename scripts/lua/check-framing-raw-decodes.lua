#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1527-v7cy, order:795-5itp, spec:vsock-transport
--
-- check-framing-raw-decodes.lua — PORTED from check-framing-raw-decodes.sh,
-- byte for byte. A ratchet, not an end-state assertion: the scan over
-- crates/ counting RAW frame-length decodes (`u32::from_be_bytes` outside a
-- comment) is refused the moment a NEW hand-rolled copy appears, and equally
-- refused when scripts/framing-raw-decode-baseline.tsv is left stale after a
-- slice lands — see the .sh's header for why "at most one" would fail on day
-- one and protect nothing.
--
-- WHAT THE PORT DROPS AS UNREACHABLE: the .sh's `blocked:framing-ratchet-not-
-- a-git-repo` branch guarded a `cd` to a BASH_SOURCE-derived repo root, which
-- cannot fail under this runner (always invoked repo-rooted by
-- `tillandsias-plan script run`); no fixture or litmus arm exercises it
-- (openspec/litmus-tests/litmus-one-length-delimited-framing-impl.yaml has
-- five arms: ok, new-site, regressed, stale, no-baseline). Dropped rather
-- than faked.
--
-- A decode is a LINE matching `u32::from_be_bytes` whose trimmed text does
-- not start with "//" or "*" (the .sh's `grep -c` line-count, not an
-- occurrence count, filtered the same way as check-state-root-literals.lua).
--
-- 795-5itp: a site is a FUNCTION, not a file. Counting per file let a new
-- decode in when an old one left the same file. The function is the nearest
-- `fn` line above the decode.
--
-- Verdict grammar:
--   ok:framing-ratchet:sites=<n>:files=<n>
--   blocked:framing-ratchet-new-site:<path>:<function>
--   blocked:framing-ratchet-regressed:<path>:<function>:<actual>><listed>
--   blocked:framing-ratchet-stale:<path>:<function>:<actual><<listed>
--   blocked:framing-ratchet-no-reason:<path>:<function>
--   blocked:framing-ratchet-no-baseline
local BASELINE_FILE = "scripts/framing-raw-decode-baseline.tsv"

local ok_base, baseline_src = pcall(fs.read, BASELINE_FILE)
if not ok_base then
    verdict.emit("blocked:framing-ratchet-no-baseline", 1)
end

-- Parse the TSV: comment/blank lines (leading "#" or empty) are skipped, kept
-- both as a lookup by "<path>:<function>" and in FILE ORDER for the second
-- (stale-entry) pass.
local baseline_lookup = {}
local baseline_rows = {}
for _, l in ipairs(text.lines(baseline_src)) do
    local lead = l:match("^(%S*)")
    if lead ~= "" and lead:sub(1, 1) ~= "#" then
        local bcount, bpath, keep, symbol, reason = l:match("^(%d+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t(.*%S)%s*$")
        if not bcount or keep ~= "keep" then
            local path, name = l:match("^[^\t]*\t([^\t]*)\t?[^\t]*\t?([^\t]*)")
            verdict.emit("blocked:framing-ratchet-no-reason:" .. (path or l) .. ":" .. (name or ""), 1)
        end
        local site = bpath .. ":" .. symbol
        if baseline_lookup[site] == nil then baseline_lookup[site] = bcount end
        baseline_rows[#baseline_rows + 1] = { count = bcount, site = site }
    end
end

local DECODE = "u32::from_be_bytes"

local actual = {}       -- "<path>:<function>" -> count, when above 0
local actual_order = {} -- in file order (fs.walk is already lexical)
local total_sites = 0
local total_files = 0

local ok_walk, files = pcall(fs.walk, "crates", { suffix = ".rs" })
if ok_walk then
    local SRC = require("common.listed_read").read_all("framing-ratchet", files)
    for _, f in ipairs(files) do
        local content = SRC[f]
        if content then
            local fn, found = "-", text.contains(content, DECODE)
            if found then total_files = total_files + 1 end
            local before = total_sites
            for _, line in ipairs(found and text.lines(content) or {}) do
                local trimmed = line:match("^%s*(.*)$")
                if not (trimmed:sub(1, 2) == "//" or trimmed:sub(1, 1) == "*") then
                    fn = (" " .. trimmed):match("%sfn%s+([%w_]+)") or fn
                    if text.contains(line, DECODE) then
                        local site = f .. ":" .. fn
                        if not actual[site] then actual_order[#actual_order + 1] = site end
                        actual[site] = (actual[site] or 0) + 1
                        total_sites = total_sites + 1
                    end
                end
            end
            if found and total_sites == before then total_files = total_files - 1 end
        end
    end
end

-- (1) every site must be listed, with the exact count.
for _, f in ipairs(actual_order) do
    local count = actual[f]
    local base = baseline_lookup[f]
    if base == nil then
        verdict.emit("blocked:framing-ratchet-new-site:" .. f, 1)
    end
    local base_n = tonumber(base) or 0
    if count > base_n then
        verdict.emit("blocked:framing-ratchet-regressed:" .. f .. ":" .. count .. ">" .. base, 1)
    end
    if count < base_n then
        verdict.emit("blocked:framing-ratchet-stale:" .. f .. ":" .. count .. "<" .. base, 1)
    end
end

-- (2) a listed function that no longer has a decode is also stale.
for _, row in ipairs(baseline_rows) do
    if actual[row.site] == nil then
        verdict.emit("blocked:framing-ratchet-stale:" .. row.site .. ":0<" .. row.count, 1)
    end
end

verdict.emit("ok:framing-ratchet:sites=" .. total_sites .. ":files=" .. total_files, 0)
