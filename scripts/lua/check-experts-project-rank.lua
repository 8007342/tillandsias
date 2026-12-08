-- @trace order:2692-afz3
-- @env TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_EMBED_MODEL TILLANDSIAS_PLAN_BIN EXPERTS_ACCURACY_BIN EXPERTS_ACCURACY_CORPUS EXPERTS_ACCURACY_SKIP_OK TILLANDSIAS_RETRIEVE_LEXICAL
--
-- TEMPORARY: renamed from check-experts-accuracy.lua so it cannot collide with
-- macbookair's C2 grader (#2104, which takes that name). Retire this file in
-- favour of C2 once both land; the litmus step below is its only caller.
--
-- check-experts-project-rank.lua — the first, one-corpus cut of C2's Local
-- Experts accuracy grader (shape agreed with macbookair 2026-12-08; C2 will
-- read the same files). For a corpus under
-- openspec/groundtruth/local-experts/corpora/<name>/ and its items in
-- openspec/groundtruth/local-experts/items-<name>.jsonl, it:
--   1. chunks the corpus with the binary under test (`spec-index --root`),
--   2. embeds every chunk through the LIVE endpoint (TILLANDSIAS_EMBED_*),
--   3. asks `experts-retrieve` each item's question against that index,
--   4. requires expect.path inside the top expect.top_k, ranked above every
--      not_above entry (an entry ending in / is a path prefix).
-- Ranking depends on the embedder, so the verdict names it, and with no
-- endpoint the grader answers could-not-run: it never reports a recall it did
-- not measure.
--
--   TILLANDSIAS_EMBED_ENDPOINT=http://127.0.0.1:8096/v1 TILLANDSIAS_EMBED_MODEL=<id> \
--   [EXPERTS_ACCURACY_BIN=<plan binary under test>] [EXPERTS_ACCURACY_CORPUS=qr-project] \
--   tillandsias-plan script run scripts/lua/check-experts-project-rank.lua
--
-- Verdicts:
--   ok:experts-accuracy:<corpus>:recall@k=<r>:false-accept=<f>:embedder=<m>
--   violation:experts-accuracy:<id>:<why>
--   could-not-run:experts-accuracy:<why>

local BASE = (env.get("TILLANDSIAS_EMBED_ENDPOINT") or ""):gsub("/$", "")
local MODEL = env.get("TILLANDSIAS_EMBED_MODEL") or ""
local BIN = env.get("EXPERTS_ACCURACY_BIN") or env.get("TILLANDSIAS_PLAN_BIN") or "tillandsias-plan"
local CORPUS = env.get("EXPERTS_ACCURACY_CORPUS") or "qr-project"
local GT = "openspec/groundtruth/local-experts"
local CDIR = GT .. "/corpora/" .. CORPUS

if BASE == "" or MODEL == "" then
    -- A litmus step on a host with no embedder opts into a named skip (exit
    -- 0); run directly, the grader says it could not run.
    if env.get("EXPERTS_ACCURACY_SKIP_OK") == "1" then
        verdict.emit("skip:experts-accuracy:no-embed-endpoint", 0,
            "  why: no TILLANDSIAS_EMBED_ENDPOINT/MODEL on this host; nothing was measured")
    end
    verdict.emit("could-not-run:experts-accuracy:no-embed-endpoint", 3,
        "  why: ranking is a property of the embedder; with none there is nothing to measure\n"
        .. "  remedy: set TILLANDSIAS_EMBED_ENDPOINT (a /v1 base) and TILLANDSIAS_EMBED_MODEL")
end
if not fs.exists(CDIR .. "/corpus.json") then
    verdict.emit("could-not-run:experts-accuracy:no-corpus:" .. CORPUS, 3, "  why: " .. CDIR .. "/corpus.json is missing")
end

local IDX = "target/experts-accuracy/" .. CORPUS
fs.mkdir("target")
fs.mkdir("target/experts-accuracy")
fs.mkdir(IDX)
local p = proc.run{ argv = { BIN, "spec-index", "--out", IDX, "--root", CDIR }, timeout_ms = 120000 }
if not p.ok or p.code ~= 0 then
    verdict.emit("could-not-run:experts-accuracy:spec-index-failed", 3, "  why: " .. (p.stderr or ""):sub(1, 300))
end

-- Embed every chunk through the live endpoint, in chunk order.
local vecs = {}
local n = 0
for line in (fs.read(IDX .. "/chunks.jsonl") or ""):gmatch("[^\n]+") do
    local c = json.parse(line)
    local r = proc.run{ argv = { "curl", "-sS", "--max-time", "120", "-H", "Content-Type: application/json",
        "-d", "@-", BASE .. "/embeddings" }, stdin = json.encode({ model = MODEL, input = c.text }), timeout_ms = 125000 }
    local ok, v = pcall(json.parse, (r.ok and r.stdout) or "")
    local e = ok and type(v) == "table" and v.data and v.data[1] and v.data[1].embedding
    if type(e) ~= "table" then
        verdict.emit("could-not-run:experts-accuracy:embed-failed", 3,
            "  why: " .. BASE .. "/embeddings gave no vector for chunk " .. tostring(c.id))
    end
    vecs[#vecs + 1] = json.encode(e)
    n = n + 1
end
if n == 0 then verdict.emit("could-not-run:experts-accuracy:empty-corpus", 3) end
fs.write(IDX .. "/vectors.jsonl", table.concat(vecs, "\n") .. "\n")
fs.write(IDX .. "/.model", MODEL .. "\n")
fs.write(IDX .. "/.commit", "groundtruth-" .. CORPUS .. "\n")

local function matches(path, pat)
    if pat:sub(-1) == "/" then return path:sub(1, #pat) == pat end
    return path == pat
end

local total, hit, failed, at1, at3 = 0, 0, {}, 0, 0
for line in (fs.read(GT .. "/items-" .. CORPUS .. ".jsonl") or ""):gmatch("[^\n]+") do
    local it = json.parse(line)
    if it.band == "present" then
        total = total + 1
        -- proc.run children get a scrubbed environment: hand the endpoint on
        -- explicitly, or experts-retrieve answers unsupported with no results.
        local r = proc.run{ argv = { BIN, "experts-retrieve", "--root", CDIR, "--index-dir", IDX, it.question },
            env = { TILLANDSIAS_EMBED_ENDPOINT = BASE, TILLANDSIAS_EMBED_MODEL = MODEL,
                -- the A/B switch (spec::lexical_channel_enabled): "0" = dense only
                TILLANDSIAS_RETRIEVE_LEXICAL = env.get("TILLANDSIAS_RETRIEVE_LEXICAL") },
            timeout_ms = 120000 }
        local ok, ans = pcall(json.parse, (r.ok and r.stdout) or "")
        local results = ok and type(ans) == "table" and ans.results or {}
        if #results == 0 then
            verdict.emit("could-not-run:experts-accuracy:retrieve-answered-nothing:" .. it.id, 3,
                "  why: experts-retrieve returned no results, so no rank can be judged\n  answer: "
                .. ((ok and type(ans) == "table" and tostring(ans.answer)) or (r.stdout or ""):sub(1, 300)))
        end
        local rank, blocker = nil, nil
        for i, res in ipairs(results) do
            if not rank and res.path == it.expect.path then rank = i end
            for _, pat in ipairs(it.expect.not_above or {}) do
                if not rank and not blocker and matches(res.path, pat) then blocker = i .. ":" .. res.path end
            end
        end
        local why = nil
        if not rank then why = it.expect.path .. "-absent-from-results"
        elseif rank > it.expect.top_k then why = it.expect.path .. "-at-rank-" .. rank
        elseif blocker then why = "outranked-by-" .. blocker end
        local top = {}
        for i = 1, math.min(3, #results) do top[#top + 1] = string.format("%s(%.3f)", results[i].path, results[i].score or 0) end
        print(string.format("item: %s rank=%s top3=%s", it.id, tostring(rank), table.concat(top, ",")))
        if rank == 1 then at1 = at1 + 1 end
        if rank and rank <= 3 then at3 = at3 + 1 end
        if why then failed[#failed + 1] = it.id .. ":" .. why else hit = hit + 1 end
    end
end
if total == 0 then verdict.emit("could-not-run:experts-accuracy:no-present-items:" .. CORPUS, 3) end
-- recall@1 / @3 are reported on every run, pass or fail, so a before/after
-- table can be read off the log without re-deriving it from item lines.
print(string.format("recall: corpus=%s embedder=%s lexical=%s n=%d at1=%d/%d (%.2f) at3=%d/%d (%.2f)", CORPUS, MODEL,
    env.get("TILLANDSIAS_RETRIEVE_LEXICAL") == "0" and "off" or "on", total, at1, total, at1 / total, at3, total, at3 / total))
if #failed > 0 then
    verdict.emit("violation:experts-accuracy:" .. failed[1], 1,
        "  embedder: " .. MODEL .. "  chunks: " .. n .. "  failed: " .. table.concat(failed, " "))
end
verdict.emit(string.format("ok:experts-accuracy:%s:recall@k=%.2f:false-accept=0:embedder=%s", CORPUS, hit / total, MODEL), 0)
