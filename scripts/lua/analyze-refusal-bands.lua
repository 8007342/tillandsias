#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:821-73es, order:824-6qxh
-- @env PATH
--
-- analyze-refusal-bands.lua — turn a measure-bands TSV into a separability
-- verdict. Ported from scripts/refusal-calibration/analyze-bands.sh.
--
-- The question is never "what is the average score". It is: IS THERE A CUTOFF
-- that admits every in-corpus question and refuses every near-miss? That is a
-- comparison of the in-corpus FLOOR against the near-miss CEILING, answered per
-- corpus as well as globally, because the two can disagree — the global bands
-- overlapped by 0.0072 on 2026-08-22 while every per-corpus pair still
-- separated. Also reports the MARGIN (top1-top2) bands, because "use the margin
-- instead" is the obvious next idea and it needs the same falsification.
--
-- Usage: tillandsias-plan script run scripts/lua/analyze-refusal-bands.lua -- <bands.tsv>
-- TSV columns: band corpus top1 top2 margin ... (header row skipped).
-- The .sh read stdin; the Lua runner has no stdin, so the TSV is a path.
--
-- Prints the report, then one verdict line:
--   ok:refusal-bands:<n>-rows:global=<separable|overlap|n/a>:margin=<...>   0
--   could-not-run:refusal-bands:<why>                                       2
--   refused:refusal-bands:usage                                             3

local path = arg[1]
if not path or path == "" then
    print("  usage: tillandsias-plan script run scripts/lua/analyze-refusal-bands.lua -- <bands.tsv>")
    verdict.emit("refused:refusal-bands:usage", 3)
end
local okr, body = pcall(fs.read, path)
if not okr then body = nil end
if not body then verdict.emit("could-not-run:refusal-bands:unreadable:" .. path, 2) end

local function split_tab(line)
    local out, pos = {}, 1
    while true do
        local s, e = line:find("\t", pos, true)
        if not s then out[#out + 1] = line:sub(pos); break end
        out[#out + 1] = line:sub(pos, s - 1); pos = e + 1
    end
    return out
end
-- awk's `$3 + 0`: a leading numeric prefix, else 0
local function num(s)
    local m = (s or ""):match("^%s*([-+]?%d*%.?%d+[eE][-+]?%d+)") or (s or ""):match("^%s*([-+]?%d*%.?%d+)")
    return tonumber(m or "") or 0
end

local n, lo, hi, sum, mlo, mhi = {}, {}, {}, {}, {}, {}
local cn, clo, chi, corpora, corpus_list = {}, {}, {}, {}, {}
local rows, first = 0, true
for line in (body .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("\r$", "")
    if first then first = false
    else
        local f = split_tab(line)
        if (f[1] or "") ~= "" then
            rows = rows + 1
            local band, corpus, t1, m = f[1], f[2] or "", num(f[3]), num(f[5])
            n[band] = (n[band] or 0) + 1
            if lo[band] == nil or t1 < lo[band] then lo[band] = t1 end
            if hi[band] == nil or t1 > hi[band] then hi[band] = t1 end
            sum[band] = (sum[band] or 0) + t1
            if mlo[band] == nil or m < mlo[band] then mlo[band] = m end
            if mhi[band] == nil or m > mhi[band] then mhi[band] = m end
            local ck = corpus .. "\t" .. band
            cn[ck] = (cn[ck] or 0) + 1
            if clo[ck] == nil or t1 < clo[ck] then clo[ck] = t1 end
            if chi[ck] == nil or t1 > chi[ck] then chi[ck] = t1 end
            if not corpora[corpus] then corpora[corpus] = true; corpus_list[#corpus_list + 1] = corpus end
        end
    end
end
if rows == 0 then verdict.emit("could-not-run:refusal-bands:no-rows:" .. path, 2) end

local F = string.format
print("GLOBAL BANDS (top-1 cosine)")
print(F("  %-6s %5s  %-9s %-9s %-9s", "band", "n", "floor", "mean", "ceiling"))
for _, b in ipairs({ "in", "near", "far" }) do
    if n[b] then print(F("  %-6s %5d  %-9.4f %-9.4f %-9.4f", b, n[b], lo[b], sum[b] / n[b], hi[b])) end
end
print("")
local global = "n/a"
if n["in"] and n["near"] then
    local gap = lo["in"] - hi["near"]
    if gap > 0 then
        global = "separable"
        print(F("  SEPARABLE BY ONE GLOBAL THRESHOLD? YES — gap %.4f (any cutoff in (%.4f, %.4f))", gap, hi["near"], lo["in"]))
    else
        global = "overlap"
        print(F("  SEPARABLE BY ONE GLOBAL THRESHOLD? NO — bands OVERLAP by %.4f (in-floor %.4f < near-ceiling %.4f)", -gap, lo["in"], hi["near"]))
    end
end
print("")

local margin = "n/a"
if mlo["in"] and mhi["near"] then
    print("MARGIN BANDS (top1 - top2)")
    print(F("  in    floor %.4f  ceiling %.4f", mlo["in"], mhi["in"]))
    print(F("  near  floor %.4f  ceiling %.4f", mlo["near"], mhi["near"]))
    local mgap = mlo["in"] - mhi["near"]
    if mgap > 0 then margin = "separable"; print(F("  SEPARABLE BY MARGIN? YES — gap %.4f", mgap))
    else margin = "overlap"; print(F("  SEPARABLE BY MARGIN? NO — overlap %.4f", -mgap)) end
    print("")
end

print("PER-CORPUS (top-1 cosine)")
print(F("  %-12s %5s %-9s | %5s %-9s | %s", "corpus", "n_in", "in-floor", "n_nr", "nr-ceil", "verdict"))
table.sort(corpus_list) -- awk's `for (c in corpora)` was unordered; sorted is reproducible
for _, c in ipairs(corpus_list) do
    local ik, nk = c .. "\tin", c .. "\tnear"
    if cn[ik] and cn[nk] then
        local g = clo[ik] - chi[nk]
        print(F("  %-12s %5d %-9.4f | %5d %-9.4f | %s %.4f", c, cn[ik], clo[ik], cn[nk], chi[nk],
            g > 0 and "SEPARATES by" or "OVERLAPS by", g > 0 and g or -g))
    end
end
verdict.emit(F("ok:refusal-bands:%d-rows:global=%s:margin=%s", rows, global, margin), 0)
