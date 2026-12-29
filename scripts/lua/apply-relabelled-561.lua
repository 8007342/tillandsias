#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2700-ph25, order:824-6qxh
-- @env PATH RELABEL_DIR
--
-- apply-relabelled-561.lua — project a wide-579 measurement onto the relabelled
-- 561-question ground truth, so results from different embedders are
-- comparable. Ported from scripts/refusal-calibration/apply-relabelled-561.sh.
--
-- WHY THIS EXISTS, AND WHY IT IS A SCRIPT RATHER THAN A REMEMBERED PROCEDURE.
-- The question set has TWO label generations and they disagree violently:
--     questions-wide-579.jsonl        near=243  far=70  in=266
--     the relabelled ground truth     near=33   far=70  in=458
-- 86% of the original near-miss labels were WRONG (824-6qxh): they assumed a
-- cross-corpus question counted as a near-miss, when retrieval is global and
-- such questions are simply in-corpus. The relabelling was done ONCE, by hand,
-- and recorded only as its OUTPUT (results-relabelled-561-*.tsv). The next
-- person to measure a new embedder reaches for questions-wide-579.jsonl, gets
-- the discredited labels, and compares them against corrected baselines.
--
-- THE MAPPING IS TAKEN FROM THE BASELINE ITSELF: results-relabelled-561-nomic.tsv
-- encodes every surviving question's corrected band. Joining on question text
-- (column 8) guarantees identical labels and an identical question set by
-- construction. A question absent from the baseline was dropped in the
-- relabelling and is dropped here too.
--
-- SELF-CHECK: --verify projects results-wide-579-nomic.tsv and requires the
-- output to reproduce results-relabelled-561-nomic.tsv exactly (as a multiset
-- of non-blank lines).
--
-- Usage:
--   tillandsias-plan script run scripts/lua/apply-relabelled-561.lua -- --in WIDE.tsv --out RELABELLED.tsv
--   tillandsias-plan script run scripts/lua/apply-relabelled-561.lua -- --verify
-- --out must be inside the repository (the runner's fs.write refuses other
-- paths; target/ is ignored by git). RELABEL_DIR overrides the directory holding the baseline and the verify
-- source (default scripts/refusal-calibration; a fixture points it at scratch).
--
-- Verdict (last line):
--   ok:relabelled:<rows-in>:<rows-out>:<dropped>      0
--   ok:relabel-verify:reproduces-baseline             0
--   blocked:relabel:<reason>                          1
--   refused:relabel:usage:<arg>                       3

local DIR = env.get("RELABEL_DIR") or ""
if DIR == "" then DIR = "scripts/refusal-calibration" end
local BASELINE = DIR .. "/results-relabelled-561-nomic.tsv"

local IN, OUT, VERIFY = "", "", false
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--in" or a == "--out" then
        if arg[i + 1] == nil then verdict.emit("refused:relabel:usage:" .. a .. "-needs-a-value", 3) end
        if a == "--in" then IN = arg[i + 1] else OUT = arg[i + 1] end
        i = i + 2
    elseif a == "--verify" then VERIFY = true; i = i + 1
    elseif a == "--help" or a == "-h" then
        print("usage: apply-relabelled-561.lua -- --in WIDE.tsv --out RELABELLED.tsv")
        print("       apply-relabelled-561.lua -- --verify")
        verdict.emit("ok:relabel:help", 0)
    else verdict.emit("refused:relabel:usage:" .. a, 3) end
end

local function read(p)
    local ok, body = pcall(fs.read, p)
    if ok then return body end
    return nil
end
local function lines(body)
    local out = {}
    for l in (body .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = l end
    if out[#out] == "" then out[#out] = nil end -- the trailing newline
    return out
end
local function fields(line)
    local out, pos = {}, 1
    while true do
        local s = line:find("\t", pos, true)
        if not s then out[#out + 1] = line:sub(pos); break end
        out[#out + 1] = line:sub(pos, s - 1); pos = s + 1
    end
    return out
end

local base = read(BASELINE)
if not base then verdict.emit("blocked:relabel:no-baseline", 1) end
local band = {}
for _, l in ipairs(lines(base)) do
    local f = fields(l)
    if f[1] ~= "band" and (f[8] or "") ~= "" then band[f[8]] = f[1] end
end

-- returns the projected lines, kept, dropped
local function project(body)
    local out, kept, dropped = {}, 0, 0
    for n, l in ipairs(lines(body)) do
        if n == 1 then out[#out + 1] = l
        else
            local f = fields(l)
            if (f[8] or "") ~= "" then
                if band[f[8]] == nil then dropped = dropped + 1
                else
                    f[1] = band[f[8]]
                    out[#out + 1] = table.concat(f, "\t")
                    kept = kept + 1
                end
            end
        end
    end
    return out, kept, dropped
end

if VERIFY then
    local src = DIR .. "/results-wide-579-nomic.tsv"
    local body = read(src)
    if not body then verdict.emit("blocked:relabel:no-wide-nomic-to-verify-against", 1) end
    local got, kept, dropped = project(body)
    print("projected " .. src .. " -> kept=" .. kept .. " dropped=" .. dropped)
    local want = {}
    for _, l in ipairs(lines(base)) do if not l:match("^%s*$") then want[#want + 1] = l end end
    table.sort(got); table.sort(want)
    local same = #got == #want
    for k = 1, math.max(#got, #want) do
        if got[k] ~= want[k] then
            if same then print("reconstruction does NOT reproduce the baseline; first difference:") end
            same = false
            print("  got:  " .. tostring(got[k]):sub(1, 160))
            print("  want: " .. tostring(want[k]):sub(1, 160))
            break
        end
    end
    if same then verdict.emit("ok:relabel-verify:reproduces-baseline", 0) end
    verdict.emit("blocked:relabel:verify-mismatch", 1)
end

if IN == "" then verdict.emit("blocked:relabel:no-input", 1) end
local body = read(IN)
if not body then verdict.emit("blocked:relabel:no-input", 1) end
if OUT == "" then verdict.emit("blocked:relabel:no-output", 1) end
local out, kept, dropped = project(body)
local okw = pcall(fs.write, OUT, table.concat(out, "\n") .. "\n")
if not okw then verdict.emit("blocked:relabel:unwritable-output:" .. OUT .. " (the runner writes inside the repository only; use e.g. target/)", 1) end
verdict.emit(string.format("ok:relabelled:%d:%d:%d", #lines(body) - 1, kept, dropped), 0)
