#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2699-7r59, order:821-73es, order:864-p2rk
-- @env PATH HOME TMPDIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_INFERENCE_ENDPOINT TILLANDSIAS_EMBED_QUERY_PREFIX TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- measure-bands.lua — embed a labelled question set, retrieve top-2, emit TSV.
-- Ported from scripts/refusal-calibration/measure-bands.sh.
--
-- One row per question:
--   band  corpus  top1  top2  margin  top1_kind  top1_path  question
--
-- The index and the query MUST be embedded by the SAME model — cosine between
-- vectors from different embedders is meaningless, not merely noisy. The caller
-- passes both and this tool does not guess.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/measure-bands.lua -- \
--       --model M --index-dir DIR --questions Q.jsonl > bands.tsv
-- The TSV goes to stdout; the last stdout line is the verdict, which a caller
-- writing a TSV file drops (scripts/lua/analyze-refusal-bands.lua skips any row
-- whose band column is empty, and the verdict line has no tab).
--
-- Verdict:
--   ok:measure-bands:<measured>:<failed>                       0
--   refused:measure-bands:usage:<why>                          3
--   could-not-run:measure-bands:<no-runnable|stale>-plan-binary 2

local H = require "common.embed_http"

local MODEL, INDEX_DIR, QFILE = "", "", ""
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--model" or a == "--index-dir" or a == "--questions" then
        if arg[i + 1] == nil then verdict.emit("refused:measure-bands:usage:" .. a .. "-needs-a-value", 3) end
        if a == "--model" then MODEL = arg[i + 1] elseif a == "--index-dir" then INDEX_DIR = arg[i + 1] else QFILE = arg[i + 1] end
        i = i + 2
    else verdict.emit("refused:measure-bands:usage:unknown-argument:" .. a, 3) end
end
if MODEL == "" then verdict.emit("refused:measure-bands:usage:--model-required", 3) end
if INDEX_DIR == "" then verdict.emit("refused:measure-bands:usage:--index-dir-required", 3) end
if QFILE == "" then verdict.emit("refused:measure-bands:usage:--questions-required", 3) end
local isdir = proc.run{ argv = { "test", "-d", INDEX_DIR }, timeout_ms = 5000 }
if isdir.code ~= 0 then verdict.emit("refused:measure-bands:usage:no-such-index-dir:" .. INDEX_DIR, 3) end
local qbody = H.read(QFILE)
if not qbody then verdict.emit("refused:measure-bands:usage:no-such-questions:" .. QFILE, 3) end

local PLAN, perr = H.plan("spec-retrieve")
if not PLAN then verdict.emit("could-not-run:measure-bands:" .. perr, 2) end
local ENDPOINT = env.get("TILLANDSIAS_INFERENCE_ENDPOINT") or ""
if ENDPOINT == "" then ENDPOINT = "http://127.0.0.1:11434" end
-- QUERY PREFIX (864-p2rk) — the counterpart to TILLANDSIAS_EMBED_DOC_PREFIX the
-- index was built with. Must match, or query and passage land in different
-- halves of an asymmetric space. Empty by default, reproducing every
-- historical measurement exactly.
local PREFIX = env.get("TILLANDSIAS_EMBED_QUERY_PREFIX") or ""

local TMP = H.mktemp_dir("bands")
if not TMP then verdict.emit("could-not-run:measure-bands:no-tmpdir", 2) end
local QV = TMP .. "/qv.json"

print("band\tcorpus\ttop1\ttop2\tmargin\ttop1_kind\ttop1_path\tquestion")
local n, failed = 0, 0
local function fail(tag, corpus, q)
    io.stderr:write(tag .. "\t" .. corpus .. "\t\t\t\t\t\t" .. q .. "\n")
    failed = failed + 1
end
for _, line in ipairs(H.lines(qbody)) do
    local okp, rec = pcall(json.parse, line)
    if okp and type(rec) == "table" then
        local band, corpus, q = tostring(rec.band), tostring(rec.corpus), tostring(rec.q)
        -- Embed. A failure must NOT silently become a zero score — an
        -- unembeddable question that scores 0.0 would land in the refuse band
        -- and look like a success.
        local vec, _, ok = H.embed(ENDPOINT, MODEL, PREFIX .. q, { fail = true })
        if not ok then fail("EMBED-FAIL", corpus, q)
        elseif not vec then fail("EMBED-EMPTY", corpus, q)
        else
            H.write(QV, vec .. "\n")
            -- spec-retrieve emits a JSON ARRAY. PARSE it — an awk column grab
            -- over pretty-printed JSON silently reads brace lines as data
            -- (752-pst5).
            local r = proc.run{ argv = { PLAN, "spec-retrieve", "--index-dir", INDEX_DIR, "--query-vec", QV, "--k", "2" },
                timeout_ms = 300000 }
            local okr, hits = pcall(json.parse, r.stdout or "")
            local h1 = okr and type(hits) == "table" and hits[1] or nil
            if not h1 or type(h1.score) ~= "number" then fail("RETRIEVE-FAIL", corpus, q)
            else
                local h2 = hits[2]
                local t1 = h1.score
                local t2 = (h2 and type(h2.score) == "number") and h2.score or t1
                print(table.concat({ band, corpus, H.num(t1), H.num(t2), string.format("%.4f", t1 - t2),
                    h1.kind ~= nil and tostring(h1.kind) or "?", h1.path ~= nil and tostring(h1.path) or "?", q }, "\t"))
                n = n + 1
            end
        end
    end
end
H.rmdir(TMP)
io.stderr:write(string.format("measured %d questions with %s\n", n, MODEL))
verdict.emit(string.format("ok:measure-bands:%d:%d", n, failed), 0)
