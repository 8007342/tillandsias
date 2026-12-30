#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1820-m2kq, order:2699-7r59
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_EMBED_QUERY_PREFIX TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR TILLANDSIAS_RETRIEVE_MARGIN_FLOOR TILLANDSIAS_RETRIEVE_LEXICAL_FLOOR TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- measure-margin-bands.lua — the margin + lexical-overlap refusal instrument.
-- Ported from scripts/refusal-calibration/measure-margin-bands.sh.
--
-- Embeds a labelled question set against ONE index generation through
-- `tillandsias-plan spec-refusal-calibrate` (one index load, the same
-- spec::apply_refusal_rule the pipeline and spec-floor run), then reduces the
-- rows to the confusion that decides adoption:
--
--   in   answered      (1 - in-corpus false-refusal rate)
--   near refused       (plausible-but-unanswerable, correctly refused)
--   far  refused       (off-topic, correctly refused)
--
-- for the FLOOR-ONLY rule (best < TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR) and for
-- the CURRENT rule (the floor, then TILLANDSIAS_RETRIEVE_MARGIN_FLOOR on
-- best - median(top-k), then TILLANDSIAS_RETRIEVE_LEXICAL_FLOOR on query-term
-- overlap with the best chunk). --grid also sweeps margin x lexical floors on
-- top of the floor-only verdict, so a new (embedder, corpus) regime re-picks
-- them from data rather than inheriting these.
--
-- The default question set is the RELABELLED-561 ground truth (in=458 near=33
-- far=70), read straight from the baseline TSV — see
-- scripts/lua/apply-relabelled-561.lua for why questions-wide-579.jsonl's
-- labels must not be scored as truth.
--
--   tillandsias-plan script run scripts/lua/measure-margin-bands.lua -- \
--       --index-dir "$IDX" [--questions F.tsv|F.jsonl] [--k 8] [--grid] [--raw OUT.tsv]
--   tillandsias-plan script run scripts/lua/measure-margin-bands.lua -- --from-raw OUT.tsv [--grid]
--
-- --raw must be inside the repository (the runner writes nowhere else; target/
-- is ignored by git). The plan binary is TILLANDSIAS_PLAN_BIN, else
-- target/release/tillandsias-plan — never PATH.
--
-- Last line: ok:margin-bands:<rows> | blocked:margin-bands:<reason>
-- The "CURRENT RULE" rows come out sorted (awk's `for (k in why)` was not).

local function block(reason, why, remedy, code)
    print("  why: " .. why)
    print("  remedy: " .. remedy)
    verdict.emit("blocked:margin-bands:" .. reason, code or 2)
end

local HERE = "scripts/refusal-calibration"
local INDEX_DIR, QFILE, K, GRID, RAW, FROM_RAW = "", HERE .. "/results-relabelled-561-nomic-20260829-macuahuitl.tsv", "8", false, "", ""
local i = 1
while arg[i] do
    local a = arg[i]
    local function val()
        if arg[i + 1] == nil then
            block("missing-value:" .. a, a .. " takes a value", "see the usage block at the top of measure-margin-bands.lua")
        end
        i = i + 2
        return arg[i - 1]
    end
    if a == "--index-dir" then INDEX_DIR = val()
    elseif a == "--questions" then QFILE = val()
    elseif a == "--k" then K = val()
    elseif a == "--raw" then RAW = val()
    elseif a == "--from-raw" then FROM_RAW = val()
    elseif a == "--grid" then GRID = true; i = i + 1
    else block("unknown-argument:" .. a, "only the flags in this script's header are accepted",
        "see the usage block at the top of measure-margin-bands.lua") end
end

local function read(p)
    local ok, body = pcall(fs.read, p)
    if ok and body and body ~= "" then return body end
    return nil
end
local function isdir(p)
    local r = proc.run{ argv = { "test", "-d", p }, timeout_ms = 5000 }
    return r.status == "exited" and r.code == 0
end

local rows
if FROM_RAW ~= "" then
    rows = read(FROM_RAW)
    if not rows then
        block("no-such-raw:" .. FROM_RAW, "--from-raw re-reduces an existing spec-refusal-calibrate TSV and that file is missing or empty",
            "pass the --raw file a previous measurement wrote")
    end
else
    if INDEX_DIR == "" then
        block("index-dir-required", "a measurement needs ONE index generation to embed against",
            "pass --index-dir <generation dir holding chunks.jsonl + vectors.jsonl>")
    end
    if not isdir(INDEX_DIR) then
        block("no-such-index:" .. INDEX_DIR, "the index generation directory does not exist (generations are garbage-collected on rebuild)",
            "copy the current generation somewhere stable and pass that path")
    end
    if not read(QFILE) then
        block("no-such-questions:" .. QFILE, "the labelled question set is missing or empty",
            "pass --questions <JSONL {band,corpus,q} or a measure-bands TSV>")
    end
    local PLAN = require("common.fixture").named_plan_binary() or ""
    if PLAN == "" then PLAN = "target/release/tillandsias-plan" end
    local caps = proc.run{ argv = { PLAN, "capabilities" }, timeout_ms = 30000 }
    if caps.status ~= "exited" or caps.code ~= 0 then
        block("no-runnable-plan-binary", "no tillandsias-plan binary runs at " .. PLAN,
            "cargo build --release -p tillandsias-plan, or set TILLANDSIAS_PLAN_BIN")
    end
    if not ("\n" .. (caps.stdout or "") .. "\n"):find("\nspec%-refusal%-calibrate\n") then
        block("stale-plan-binary:" .. PLAN, "the resolved binary predates the spec-refusal-calibrate arm (order 1820-m2kq)",
            "cargo build --release -p tillandsias-plan, or set TILLANDSIAS_PLAN_BIN to a fresh build")
    end
    -- A question that fails to embed is reported on stderr and NOT scored — an
    -- unembedded question scoring 0.0 would land in the refuse band and read
    -- as a success.
    local r = proc.run{ argv = { PLAN, "spec-refusal-calibrate", "--index-dir", INDEX_DIR, "--questions", QFILE, "--k", K },
        timeout_ms = 3600000 }
    io.stderr:write(r.stderr or "")
    if r.status ~= "exited" or r.code ~= 0 then
        block("calibrate-failed", "spec-refusal-calibrate exited non-zero (its own error is on stderr above)",
            "fix what it names: usually an inconsistent index or an unreachable TILLANDSIAS_EMBED_ENDPOINT", 1)
    end
    rows = r.stdout or ""
    if RAW ~= "" then
        if not pcall(fs.write, RAW, rows) then
            block("unwritable-raw:" .. RAW, "the runner writes inside the repository only", "pass a --raw path under target/")
        end
    end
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
-- awk's `$n + 0`: a leading numeric prefix, else 0
local function num(s)
    local m = s:match("^%s*([-+]?%d*%.?%d+[eE][-+]?%d+)") or s:match("^%s*([-+]?%d*%.?%d+)")
    return tonumber(m or "") or 0
end

local n, band, floor_ref, mar, lex = 0, {}, {}, {}, {}
local N, fa, na, why = {}, {}, {}, {}
local first = true
for line in (rows .. "\n"):gmatch("([^\n]*)\n") do
    if first then first = false
    else
        local f = fields(line)
        if (f[1] or "") ~= "" then
            n = n + 1
            local b = f[1]
            band[n] = b
            floor_ref[n] = (f[10] or "") ~= "answer"
            -- An absent signal (top-k too short / no content terms) abstains:
            -- it can never refuse, so it reads as +inf here.
            mar[n] = ((f[5] or "") == "") and 9 or num(f[5])
            lex[n] = ((f[6] or "") == "") and 9 or num(f[6])
            N[b] = (N[b] or 0) + 1
            if f[10] == "answer" then fa[b] = (fa[b] or 0) + 1 end
            if f[11] == "answer" then na[b] = (na[b] or 0) + 1
            else
                local k = b .. "\t" .. (f[11] or "")
                why[k] = (why[k] or 0) + 1
            end
        end
    end
end

local F = string.format
local function g(t, k) return t[k] or 0 end
local function row(label, a)
    print(F("  %-10s in answered %3d/%-3d  near refused %2d/%-2d  far refused %2d/%-2d  out-of-corpus answered %d",
        label, g(a, "in"), g(N, "in"), g(N, "near") - g(a, "near"), g(N, "near"), g(N, "far") - g(a, "far"), g(N, "far"),
        g(a, "near") + g(a, "far")))
end
print("CONFUSION (refuse = Unsupported)")
row("floor-only", fa)
row("current", na)
print("CURRENT RULE — which signal refused, per band")
local keys = {}
for k in pairs(why) do keys[#keys + 1] = k end
table.sort(keys)
for _, k in ipairs(keys) do
    local b, w = k:match("^([^\t]*)\t(.*)$")
    print(F("  %-5s %-28s %d", b, w, why[k]))
end
if GRID then
    print("GRID (refuse if floor-only refused OR margin<M OR lexical<L)")
    for mi = 0, 10 do
        local M = mi * 0.005
        for li = 0, 8 do
            local L = li * 0.05
            local ai, rn, rf = 0, 0, 0
            for j = 1, n do
                local r = floor_ref[j] or mar[j] < M or lex[j] < L
                if band[j] == "in" and not r then ai = ai + 1 end
                if band[j] == "near" and r then rn = rn + 1 end
                if band[j] == "far" and r then rf = rf + 1 end
            end
            print(F("  M=%.3f L=%.2f  in_ans=%d near_ref=%d far_ref=%d out_answered=%d",
                M, L, ai, rn, rf, (g(N, "near") - rn) + (g(N, "far") - rf)))
        end
    end
end
verdict.emit(F("ok:margin-bands:%d", n), 0)
