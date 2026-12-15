#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2685-8mn5, order:2677-iicq
-- @env PATH HOME TMPDIR EXPERTS_ACCURACY_DIR EXPERTS_ACCURACY_RESULTS EXPERTS_ACCURACY_CORPUS EXPERTS_ACCURACY_SKIP_OK TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_PLAN_BIN TILLANDSIAS_RETRIEVE_LEXICAL TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- check-experts-accuracy.lua — C2 of the context-metering lane: does Local
-- Experts retrieval surface the RIGHT file, and does it decline what nothing
-- in the corpus answers?
--
-- GROUNDTRUTH LAYOUT (openspec/groundtruth/local-experts/, or EXPERTS_ACCURACY_DIR):
--   items-<corpus>.jsonl       one item per line
--   corpora/<corpus>/          the tree retrieval runs over (corpus "repo" = this repo)
--   corpora/<corpus>/corpus.json  {"embedder":"<model id>", "min_recall":<0..1>,
--                                  "max_false_accept":<0..1>}
--     (corpus "repo" keeps its corpus.json at corpora/repo.json)
-- ITEM:
--   {"id":"<kebab>", "band":"present|absent", "corpus":"<name>", "question":"...",
--    "expect":{"top_k":<k>, "path":"<path>", "not_above":["<path or dir/>"]},
--    "embedder":"<optional override>",
--    "provenance":{"author":"<host>", "date":"<utc>", "why":"<order>"}}
--   present: expect.path must rank within top_k, and no result matching a
--            not_above entry (a trailing / is a prefix) may rank above it.
--   absent:  no expect; a pass is coverage.above_refusal_floor == false
--            (retrieve never refuses outright, 2685-ggf3; the floor verdict is
--            what a synthesis would refuse on). Accepting one is a false-accept.
--
-- RETRIEVAL: live, each corpus is indexed (`spec-index --root`) and each
-- question asked (`experts-retrieve --root --index-dir`) against
-- TILLANDSIAS_EMBED_ENDPOINT with the corpus embedder. RECORDED,
-- EXPERTS_ACCURACY_RESULTS=<dir> holds <id>.json, a saved experts-retrieve
-- object per item, graded with no endpoint (a run on one host, graded on
-- another; and the fixture).
--
-- Verdicts (last line):
--   ok:experts-accuracy:<corpus>@<embedder>:recall@k=<r>:false-accept=<f>[;...]   0
--   violation:experts-accuracy:<corpus>@<embedder>:recall@k=<r><min=<m>|false-accept=<f>>max=<m>  1
--   refused:experts-accuracy:<why>   3    malformed groundtruth
--   could-not-run:experts-accuracy:<why>   2    no-embed-endpoint, index or retrieve failure
-- Per item: `hit: <id> rank=<n>` / `miss: <id> <why>` / `declined: <id>` / `false-accept: <id>`.
-- Per corpus: `recall: corpus=<c> embedder=<m> lexical=<on|off> n=<n> at1=<a>/<n> at3=<b>/<n>`
-- (diagnostics, never a verdict: how #2116's before/after was read).
--
-- OPTIONS (2701-gr4c, taking over scripts/lua/check-experts-project-rank.lua):
--   EXPERTS_ACCURACY_CORPUS=<c>   grade that corpus only (default: every items-*.jsonl)
--   EXPERTS_ACCURACY_SKIP_OK=1    with no endpoint and no recording, a named
--                                 skip:experts-accuracy:no-embed-endpoint (exit 0)
--                                 instead of could-not-run: a litmus step on a host
--                                 with no embedder opts into it; run directly, it
--                                 still says it could not run.
--   TILLANDSIAS_RETRIEVE_LEXICAL  handed to experts-retrieve (the dense/lexical A/B
--                                 switch, spec::lexical_channel_enabled; "0" = dense)
-- LIVE INDEXING: `spec-index` only CHUNKS; this grader embeds every chunk
-- through ENDPOINT/embeddings itself (as check-experts-project-rank did) and
-- writes vectors.jsonl, keeping each vector as the server's raw array text.
-- proc.run children get a scrubbed environment, so the endpoint, model and
-- lexical switch are handed to experts-retrieve explicitly.

-- 2815-heta: the shared resolver, guarded. A fixture may run this decider
-- against a scratch root with no lib/lua, where require cannot load it.
local function named_plan_bin()
    local ok, fx = pcall(require, "common.fixture")
    if ok then return fx.named_plan_binary() end
    return env.get("TILLANDSIAS_PLAN_BIN") or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") -- plan-bin-env-ok: foreign-root fallback when lib/lua is absent
end
local DIR = env.get("EXPERTS_ACCURACY_DIR") or ""
if DIR == "" then DIR = "openspec/groundtruth/local-experts" end
local RESULTS = env.get("EXPERTS_ACCURACY_RESULTS") or ""
local ENDPOINT = env.get("TILLANDSIAS_EMBED_ENDPOINT") or ""
local PLAN = named_plan_bin() or ""
if PLAN == "" then PLAN = "target/release/tillandsias-plan" end

local function cat(p)
    local r = proc.run{ argv = { "cat", p }, timeout_ms = 10000 }
    if r.status ~= "exited" or r.code ~= 0 then return nil end
    return r.stdout or ""
end
local function jparse(s)
    local ok, v = pcall(json.parse, s or "")
    if ok and type(v) == "table" then return v end
end
local function refuse(why) verdict.emit("refused:experts-accuracy:" .. why, 3) end
local function cnr(why) verdict.emit("could-not-run:experts-accuracy:" .. why, 2) end

local ls = proc.run{ argv = { "ls", DIR }, timeout_ms = 10000 }
if ls.status ~= "exited" or ls.code ~= 0 then cnr("no-dir") end
local corpora = {}
for _, f in ipairs(text.lines(ls.stdout or "")) do
    local c = f:match("^items%-([%w%-]+)%.jsonl$")
    if c then corpora[#corpora + 1] = c end
end
table.sort(corpora)
if #corpora == 0 then refuse("no-items") end

local ONLY = env.get("EXPERTS_ACCURACY_CORPUS") or ""
if ONLY ~= "" then
    local keep = {}
    for _, c in ipairs(corpora) do if c == ONLY then keep[1] = c end end
    if #keep == 0 then cnr("no-corpus:" .. ONLY) end
    corpora = keep
end
local LEXICAL = env.get("TILLANDSIAS_RETRIEVE_LEXICAL") or ""

if RESULTS == "" and ENDPOINT == "" then
    if env.get("EXPERTS_ACCURACY_SKIP_OK") == "1" then
        print("  why: no TILLANDSIAS_EMBED_ENDPOINT on this host and no recorded results; nothing was measured")
        verdict.emit("skip:experts-accuracy:no-embed-endpoint", 0)
    end
    cnr("no-embed-endpoint")
end
ENDPOINT = ENDPOINT:gsub("/$", "")

-- The raw text of the first "embedding": [...] array, whitespace removed, or nil.
local function raw_embedding(resp)
    local s = resp:find('"embedding"%s*:%s*%[')
    if not s then return nil end
    local open = resp:find("[", s, true)
    local depth = 0
    for i = open, #resp do
        local ch = resp:sub(i, i)
        if ch == "[" then depth = depth + 1 elseif ch == "]" then
            depth = depth - 1
            if depth == 0 then
                local raw = resp:sub(open, i):gsub("%s", "")
                local v = jparse(raw)
                if v and #v > 0 then return raw end
                return nil
            end
        end
    end
end
-- Write anywhere (the index lives under a mktemp dir; fs.write is repository-only).
local function write(path, body)
    local w = proc.run{ argv = { "tee", path }, stdin = body, timeout_ms = 60000 }
    return w.status == "exited" and w.code == 0
end

local function root_of(c) return c == "repo" and "." or (DIR .. "/corpora/" .. c) end
local function conf_of(c)
    local p = c == "repo" and (DIR .. "/corpora/repo.json") or (DIR .. "/corpora/" .. c .. "/corpus.json")
    local v = jparse(cat(p))
    if not v or type(v.embedder) ~= "string" or v.embedder == "" then refuse("no-embedder:" .. c) end
    return v
end
local function matches(path, want)
    if want:sub(-1) == "/" then return path:sub(1, #want) == want end
    return path == want
end

local summary, red = {}, nil
for _, c in ipairs(corpora) do
    local conf = conf_of(c)
    local items = {}
    for i, l in ipairs(text.lines(cat(DIR .. "/items-" .. c .. ".jsonl") or "")) do
        if l:find("%S") then
            local it = jparse(l)
            if not it or type(it.id) ~= "string" or type(it.question) ~= "string" then refuse("bad-item:" .. c .. ":" .. i) end
            if it.corpus ~= c then refuse("corpus-mismatch:" .. it.id) end
            if type(it.provenance) ~= "table" then refuse("no-provenance:" .. it.id) end
            if it.band == "present" then
                local e = it.expect
                if type(e) ~= "table" or type(e.path) ~= "string" or not tonumber(e.top_k) then refuse("bad-expect:" .. it.id) end
            elseif it.band ~= "absent" then
                refuse("bad-band:" .. it.id)
            end
            items[#items + 1] = it
        end
    end

    local index
    if RESULTS == "" then
        local t = proc.run{ argv = { "mktemp", "-d" }, timeout_ms = 10000 }
        index = text.trim(t.stdout or "")
        local b = proc.run{ argv = { PLAN, "spec-index", "--out", index, "--root", root_of(c) },
            env = { TILLANDSIAS_EMBED_MODEL = conf.embedder }, timeout_ms = 1800000 }
        if b.status ~= "exited" or b.code ~= 0 then cnr("index:" .. c) end
        -- spec-index only chunks: embed every chunk, in chunk order.
        local vecs = {}
        for _, line in ipairs(text.lines(cat(index .. "/chunks.jsonl") or "")) do
            if line:find("%S") then
                local ch = jparse(line)
                if not ch then cnr("bad-chunk:" .. c) end
                local e = proc.run{ argv = { "curl", "-sS", "--max-time", "120", "-H", "Content-Type: application/json",
                    "-d", "@-", ENDPOINT .. "/embeddings" }, stdin = json.encode({ model = conf.embedder, input = ch.text }),
                    timeout_ms = 125000 }
                local raw = e.status == "exited" and e.code == 0 and raw_embedding(e.stdout or "") or nil
                if not raw then cnr("embed-failed:" .. c .. ":chunk-" .. tostring(ch.id)) end
                vecs[#vecs + 1] = raw
            end
        end
        if #vecs == 0 then cnr("empty-corpus:" .. c) end
        if not (write(index .. "/vectors.jsonl", table.concat(vecs, "\n") .. "\n") and write(index .. "/.model", conf.embedder .. "\n")
            and write(index .. "/.commit", "groundtruth-" .. c .. "\n")) then
            cnr("index-unwritable:" .. c)
        end
    end

    local present, hits, absent, accepted, at1, at3 = 0, 0, 0, 0, 0, 0
    for _, it in ipairs(items) do
        local r
        if RESULTS ~= "" then
            r = jparse(cat(RESULTS .. "/" .. it.id .. ".json"))
            if not r then cnr("no-recorded-result:" .. it.id) end
        else
            local q = proc.run{ argv = { PLAN, "experts-retrieve", "--root", root_of(c), "--index-dir", index, it.question },
                env = { TILLANDSIAS_EMBED_ENDPOINT = ENDPOINT, TILLANDSIAS_EMBED_MODEL = it.embedder or conf.embedder,
                    TILLANDSIAS_RETRIEVE_LEXICAL = LEXICAL ~= "" and LEXICAL or nil }, timeout_ms = 120000 }
            r = jparse(q.stdout)
            if not r then cnr("retrieve:" .. it.id) end
            -- A retrieve that never embedded (no endpoint, no model, a stale binary)
            -- judged nothing; read as a decline it would pass every absent item.
            if r.confidence == "unsupported" and type(r.results) == "table" and #r.results == 0 then
                cnr("retrieve-judged-nothing:" .. it.id .. ":" .. tostring(r.answer):sub(1, 80))
            end
        end
        local results = type(r.results) == "table" and r.results or {}
        if it.band == "present" then
            present = present + 1
            local rank
            for i, h in ipairs(results) do
                if type(h.path) == "string" and matches(h.path, it.expect.path) then rank = i; break end
            end
            local why
            if not rank then why = "absent-from-results"
            elseif rank > tonumber(it.expect.top_k) then why = "rank=" .. rank .. ">top_k=" .. it.expect.top_k
            else
                for i = 1, rank - 1 do
                    for _, na in ipairs(it.expect.not_above or {}) do
                        if matches(results[i].path or "", na) then why = "ranked-below:" .. results[i].path end
                    end
                end
            end
            if rank == 1 then at1 = at1 + 1 end
            if rank and rank <= 3 then at3 = at3 + 1 end
            if why then print("miss: " .. it.id .. " " .. why) else hits = hits + 1; print("hit: " .. it.id .. " rank=" .. rank) end
        else
            absent = absent + 1
            local cov = type(r.coverage) == "table" and r.coverage or nil
            if cov and cov.above_refusal_floor == false then
                print("declined: " .. it.id)
            else
                accepted = accepted + 1; print("false-accept: " .. it.id)
            end
        end
    end
    if present > 0 then
        print(string.format("recall: corpus=%s embedder=%s lexical=%s n=%d at1=%d/%d at3=%d/%d", c, conf.embedder,
            LEXICAL == "0" and "off" or "on", present, at1, present, at3, present))
    end
    local recall = present > 0 and hits / present or 1
    local fa = absent > 0 and accepted / absent or 0
    local tag = string.format("%s@%s:recall@k=%.2f:false-accept=%.2f", c, conf.embedder, recall, fa)
    summary[#summary + 1] = tag
    local minr, maxf = tonumber(conf.min_recall) or 1, tonumber(conf.max_false_accept) or 0
    if not red and recall < minr then red = string.format("%s@%s:recall@k=%.2f<min=%.2f", c, conf.embedder, recall, minr) end
    if not red and fa > maxf then red = string.format("%s@%s:false-accept=%.2f>max=%.2f", c, conf.embedder, fa, maxf) end
end

if red then verdict.emit("violation:experts-accuracy:" .. red, 1) end
verdict.emit("ok:experts-accuracy:" .. table.concat(summary, ";"), 0)
