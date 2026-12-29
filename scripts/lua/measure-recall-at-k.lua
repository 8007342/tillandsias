#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2699-7r59, order:849-tz8g, order:1822-dmwz
-- @env PATH HOME TMPDIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_INFERENCE_ENDPOINT TILLANDSIAS_EMBED_MODEL TILLANDSIAS_JUDGE_MODEL TILLANDSIAS_RECALL_K TILLANDSIAS_RECALL_UNLOAD_SETTLE_S TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- measure-recall-at-k.lua — separate RETRIEVAL RECALL from JUDGE QUALITY.
-- Ported from scripts/refusal-calibration/measure-recall-at-k.sh.
--
-- WHY THIS EXISTS. Tier B measured at k=1 reported in-corpus SUPPORTED at 20%
-- and that number meant nothing, because it multiplied two things together: the
-- label says SOME FILE in the repo answers the question, while the judge is
-- asked whether THIS RETRIEVED PASSAGE does. Those differ every time top-1 is
-- wrong-but-plausible. Re-judging the refusals against the recorded source file
-- flipped 6 of 10 to YES — the judge had been right and top-1 had simply missed.
-- So this measures the two separately:
--   recall@k     did ANY of the top-k passages get judged SUPPORTED?
--   judge@source did the judge say YES about a passage KNOWN to answer?
--
-- TWO PHASES, AND THE SPLIT IS NOT COSMETIC. Retrieval needs the embedder and
-- judging needs the generative model; holding both resident is the condition
-- that aborts a load on this host (849-tz8g: 7,910 MiB resident across two
-- models, a third load dies with GGML_ASSERT while 16 GiB are free). Phase 1
-- embeds and unloads; phase 2 judges.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/measure-recall-at-k.lua -- \
--       --index-dir DIR --questions Q.tsv [--k N] [--hybrid] > recall.tsv
-- Q.tsv rows are band<TAB>question. --hybrid (1822-dmwz) retrieves with dense
-- + BM25 fused by RRF instead of dense-only.
-- TILLANDSIAS_RECALL_UNLOAD_SETTLE_S (default 3) is the pause after unloading
-- models; a fixture with a stub endpoint sets 0.
--
-- Verdict (last stdout line; drop it when writing the TSV):
--   ok:recall-at-k:<questions-retrieved>:<rows>               0
--   refused:recall-at-k:usage:<why>                           3
--   could-not-run:recall-at-k:<no-runnable|stale>-plan-binary 2

local H = require "common.embed_http"

local INDEX_DIR, QUESTIONS, HYBRID = "", "", false
local K = env.get("TILLANDSIAS_RECALL_K") or ""
if K == "" then K = "5" end
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--index-dir" or a == "--questions" or a == "--k" then
        if arg[i + 1] == nil then verdict.emit("refused:recall-at-k:usage:" .. a .. "-needs-a-value", 3) end
        if a == "--index-dir" then INDEX_DIR = arg[i + 1] elseif a == "--questions" then QUESTIONS = arg[i + 1] else K = arg[i + 1] end
        i = i + 2
    elseif a == "--hybrid" then HYBRID = true; i = i + 1
    elseif a == "--help" or a == "-h" then
        print("usage: measure-recall-at-k.lua -- --index-dir <dir> --questions <tsv: band<TAB>question> [--k N] [--hybrid]")
        verdict.emit("ok:recall-at-k:help", 0)
    else verdict.emit("refused:recall-at-k:usage:unknown-argument:" .. a, 3) end
end
if INDEX_DIR == "" then verdict.emit("refused:recall-at-k:usage:--index-dir-required", 3) end
if QUESTIONS == "" then verdict.emit("refused:recall-at-k:usage:--questions-required", 3) end
local qbody = H.read(QUESTIONS)
if not qbody then verdict.emit("refused:recall-at-k:usage:no-such-questions:" .. QUESTIONS, 3) end

local PLAN, perr = H.plan("spec-retrieve")
if not PLAN then verdict.emit("could-not-run:recall-at-k:" .. perr, 2) end
local function getenv(k, d) local v = env.get(k) or ""; if v == "" then return d end; return v end
local ENDPOINT = getenv("TILLANDSIAS_INFERENCE_ENDPOINT", "http://127.0.0.1:11434")
local EMBED_MODEL = getenv("TILLANDSIAS_EMBED_MODEL", "nomic-embed-text")
local JUDGE_MODEL = getenv("TILLANDSIAS_JUDGE_MODEL", "qwen2.5:7b")
local SETTLE = getenv("TILLANDSIAS_RECALL_UNLOAD_SETTLE_S", "3")

local TMP = H.mktemp_dir("recall-at-k")
if not TMP then verdict.emit("could-not-run:recall-at-k:no-tmpdir", 2) end
local QV = TMP .. "/qv.json"

local function unload_all()
    local ps = H.get(ENDPOINT .. "/api/ps")
    local ok, v = pcall(json.parse, ps)
    if ok and type(v) == "table" and type(v.models) == "table" then
        for _, m in ipairs(v.models) do
            if m.name ~= nil then
                H.post(ENDPOINT .. "/api/generate", { model = tostring(m.name), keep_alive = 0, prompt = "" })
            end
        end
    end
    if SETTLE ~= "0" then proc.run{ argv = { "sleep", SETTLE }, timeout_ms = 120000 } end
end

-- The first 1200 CODEPOINTS, as jq's .text[0:1200] slices.
local function head_codepoints(s, n)
    local ok, len = pcall(utf8.len, s)
    if not ok or not len or len <= n then return s end
    return s:sub(1, utf8.offset(s, n + 1) - 1)
end

-- ── PHASE 1: retrieve, embedder only ─────────────────────────────────────────
unload_all()
local retrieved = {}
for line in (qbody .. "\n"):gmatch("([^\n]*)\n") do
    local band, question = line:match("^([^\t]*)\t?(.*)$")
    question = question or ""
    if question ~= "" then
        local vec = H.embed(ENDPOINT, EMBED_MODEL, question, { max_time = 120 })
        if vec then
            H.write(QV, vec .. "\n")
            local argv = { PLAN, "spec-retrieve", "--index-dir", INDEX_DIR, "--query-vec", QV, "--k", K }
            if HYBRID then argv[#argv + 1] = "--query-text"; argv[#argv + 1] = question end
            local r = proc.run{ argv = argv, timeout_ms = 300000 }
            local ok, hits = pcall(json.parse, r.stdout or "")
            if r.status == "exited" and r.code == 0 and ok and type(hits) == "table" then
                local hs = {}
                for _, h in ipairs(hits) do
                    hs[#hs + 1] = { path = h.path, text = head_codepoints(tostring(h.text or ""), 1200) }
                end
                retrieved[#retrieved + 1] = { band = band, q = question, hits = hs }
            end
        end
    end
end
io.stderr:write(string.format("phase1: retrieved top-%s for %d questions with %s\n", K, #retrieved, EMBED_MODEL))

-- ── PHASE 2: judge, generative model only ────────────────────────────────────
unload_all()

local function ask(prompt) -- YES|NO|EMPTY|UNPARSED
    local resp = H.post(ENDPOINT .. "/api/generate", { model = JUDGE_MODEL, prompt = prompt, stream = false,
        options = { temperature = 0, num_predict = 4 } }, { max_time = 180 })
    local ok, v = pcall(json.parse, resp)
    local raw = (ok and type(v) == "table" and v.response ~= nil) and tostring(v.response) or ""
    raw = raw:gsub("%s", ""):upper()
    if raw:sub(1, 3) == "YES" then return "YES" end
    if raw:sub(1, 2) == "NO" then return "NO" end
    if raw == "" then return "EMPTY" end
    return "UNPARSED"
end

print("band\thit_rank\tverdict\tpair\tpath\tquestion")
local rows = 0
for _, rec in ipairs(retrieved) do
    for rank, hit in ipairs(rec.hits) do
        local aff = ask("QUESTION: " .. rec.q .. "\n\nPASSAGE:\n" .. hit.text
            .. "\n\nDoes the passage contain information that answers the question? Reply YES or NO.")
        local neg = ask("QUESTION: " .. rec.q .. "\n\nPASSAGE:\n" .. hit.text
            .. "\n\nIs the passage MISSING the information needed to answer the question? Reply YES or NO.")
        local pair, v = aff .. "/" .. neg
        if pair == "YES/NO" then v = "SUPPORTED"
        elseif pair == "NO/YES" then v = "UNSUPPORTED"
        elseif pair == "YES/YES" or pair == "NO/NO" then v = "CONTRADICTION"
        elseif pair:find("EMPTY", 1, true) then v = "JUDGE-EMPTY"
        else v = "JUDGE-UNPARSED" end
        print(table.concat({ rec.band, tostring(rank), v, pair, hit.path ~= nil and tostring(hit.path) or "null", rec.q }, "\t"))
        rows = rows + 1
        -- An answered question needs no further ranks; a refused one does.
        if v == "SUPPORTED" then break end
    end
end
H.rmdir(TMP)
verdict.emit(string.format("ok:recall-at-k:%d:%d", #retrieved, rows), 0)
