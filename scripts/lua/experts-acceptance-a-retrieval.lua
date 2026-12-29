#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2772-mp9f, order:2778-2fby, order:2808-zm4k, spec:expert-serve-grounded-pipeline
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN EXPERTS_EMBED_ENDPOINT EXPERTS_EMBED_MODEL
--
-- experts-acceptance-a-retrieval.lua — the RETRIEVAL scorer for the frozen
-- Experts acceptance set A (benchmarks/experts-acceptance-a/). It asks: given
-- a task's prompt, does an embedder rank that task's own convention first?
--
--   queries = tasks/<id>/prompt.txt for the 8 kind=convention tasks
--   corpus  = the 9 distinct task.yaml `convention` strings (the 8 conventions,
--             plus the one shared by the 4 controls, as a distractor)
--   gold    = the query task's own convention
--
-- Every text is embedded through an OpenAI-compatible POST <endpoint>/embeddings
-- (two batched requests: queries, corpus); documents are ranked by cosine.
-- Ties rank PESSIMISTICALLY (a gold doc tied with k others ranks k+1), so a
-- collapsed embedder cannot score well. Reports recall@1, recall@3, MRR.
--
-- It never downloads or loads a model: the ONLY path it ever requests is
-- <endpoint>/embeddings — never /load, /unload or /api/pull. The model must
-- already be served. reference/ and tests/ are never read.
--
-- It refuses to score unless the set on disk hashes to the FROZEN set sha256
-- (same algorithm as experts-acceptance-a.lua verify-hashes).
--
-- MODES (argv[1]):
--   score            score the set against a live endpoint
--   fake-oracle      score against fake-endpoint.lua in oracle mode: must be
--                    recall@1 = recall@3 = MRR = 1.000 and only /embeddings asked
--   fake-collapsed   NEGATIVE CONTROL: the fake returns one vector for every
--                    text; must be recall@1 = 0.000, MRR = 0.111 (rank 9 of 9)
--   tamper-control   NEGATIVE CONTROL: a one-byte tamper of a copy of the set
--                    must be refused by `score` before any request is sent
--   name-control     NEGATIVE CONTROL: a numeric endpoint must be refused
--   dry              parse and freeze-check the chosen set and report its
--                    shape; no corpus build, no endpoint, no request
--
-- SETS (--set, default A; order 2808-zm4k):
--   A       the 8 convention prompts against 9 conventions (above)
--   B       benchmarks/experts-retrieval-b/set.yaml: 49 questions, each ranked
--           against EVERY chunk of the spec-index corpus at the set's
--           corpus_commit (rebuilt with the CPU chunker); gold = its answer
--           chunk. Documents are embedded in batches of --batch (default 32)
--           and only the per-query cosines are kept. Refused unless the file
--           hashes to the frozen set-B sha (common/retrieval_set_b.lua).
--   <path>  a set-B-format file elsewhere; held to the same frozen sha
--   The fake-* and control modes cover set A only.
-- CONFIGS (--config <name>; order 2808-zm4k slice 2): a named embedder setup
--   from benchmarks/experts-retrieval-b/configs.yaml (--configs <path>): model,
--   endpoint (by name), query_prefix, doc_prefix. The query prefix is put on
--   queries only and the doc prefix on documents only. A config sets the model
--   and endpoint; --model/--endpoint beside --config are refused. The result
--   line and record carry config=<name> and the sha256 of each prefix, so
--   readings under different prefixes cannot be mixed. An unknown name is
--   refused (violation ...:unknown-config:<name>) before anything else runs.
--   config-control   NEGATIVE CONTROL: an unknown config is refused by name,
--                    and qwen3-embed-instruct's prefix is byte-equal to
--                    QWEN3_EMBED_QUERY_PREFIX in crates/tillandsias-plan/src/spec_index.rs
-- Knobs (flag, else env, else default):
--   --endpoint  $EXPERTS_EMBED_ENDPOINT  http://localhost:13306/v1 (by NAME, never numeric)
--   --model     $EXPERTS_EMBED_MODEL     qwen3-embedding-0.6b
--   --tasks-root <dir>  --plan-bin <path> (else $TILLANDSIAS_PLAN_BIN; fake modes and set B)
--   --set A|B|<path>  (default A)   --batch <n> (set B documents per request)
--
-- Result: one line on stdout,
--   ok:experts-acceptance-a-retrieval:<mode>:recall@1=R1 recall@3=R3 mrr=M n=8 docs=9 model=<m> set=<sha>
-- and the full record (per-query ranks, ms) as JSON in
--   target/plan-scratch/experts-acceptance-a-retrieval/<label>.json
--   violation:experts-acceptance-a-retrieval:<detail>        exit 1
--   could-not-run:experts-acceptance-a-retrieval:<reason>    exit 3

local fixture = require("common.fixture")

local FROZEN_SET_SHA256 = "260a7e8e76b309a9dafcc4bc670aeedf2e4061cc0b9cf29879c1f4d675b762dd"
local SET = "benchmarks/experts-acceptance-a"
local SCRATCH = "target/plan-scratch/experts-acceptance-a-retrieval"
local NAME = "experts-acceptance-a-retrieval"
local DEFAULT_ENDPOINT = "http://localhost:13306/v1"
local DEFAULT_MODEL = "qwen3-embedding-0.6b"
local REQUEST_TIMEOUT_S = 300

local args = arg or {}
local mode = args[1]
local opt = {}
do
    local i = 2
    while i <= #args do
        local k = args[i]:match("^%-%-(.+)$")
        if k then opt[k] = args[i + 1]; i = i + 2 else i = i + 1 end
    end
end
local function knob(flag, envname, default)
    local v = opt[flag]
    if v == nil or v == "" then v = env.get(envname) end
    if v == nil or v == "" then v = default end
    return v
end
local TASKS = opt["tasks-root"] or (SET .. "/tasks")
local SET_NAME = opt["set"] or "A"
local SET_B = require("common.retrieval_set_b")
local BATCH = tonumber(opt["batch"] or "32") or 32
local ENDPOINT = (knob("endpoint", "EXPERTS_EMBED_ENDPOINT", DEFAULT_ENDPOINT)):gsub("/+$", "")
local MODEL = knob("model", "EXPERTS_EMBED_MODEL", DEFAULT_MODEL)

-- ── named configs (order 2808-zm4k slice 2) ───────────────────────────────
local CONFIGS = opt["configs"] or "benchmarks/experts-retrieval-b/configs.yaml"
local CONFIG = nil              -- the chosen config's name, or nil
local QUERY_PREFIX, DOC_PREFIX = "", ""
local DEVICE = nil
local function load_configs(path)
    local ok, doc = pcall(function() return yaml.parse(fs.read(path)) end)
    if not ok or type(doc) ~= "table" or type(doc.configs) ~= "table" then return nil end
    return doc.configs
end

local function say(line) io.stderr:write(line .. "\n") end
local function done(kind, detail, code) verdict.emit(kind .. ":" .. NAME .. ":" .. detail, code) end
local function refuse(detail, why, remedy)
    say("  why: " .. why); say("  remedy: " .. remedy); done("violation", detail, 1)
end
local function cannot(reason, why, remedy)
    say("  why: " .. why); say("  remedy: " .. remedy); done("could-not-run", reason, 3)
end

-- ── the frozen set (hash algorithm mirrors experts-acceptance-a.lua) ──────
local function task_ids(root)
    local ids, seen = {}, {}
    for _, p in ipairs(fs.walk(root)) do
        local id = p:sub(#root + 2):match("^([^/]+)/task%.yaml$")
        if id and not seen[id] then seen[id] = true; ids[#ids + 1] = id end
    end
    table.sort(ids)
    return ids
end
local function files_under(dir)
    local ok, walked = pcall(fs.walk, dir)
    local out = {}
    if not ok then return out end
    for _, p in ipairs(walked) do out[#out + 1] = p:sub(#dir + 2) end
    table.sort(out)
    return out
end
local function set_hash(root)
    local lines = {}
    for _, id in ipairs(task_ids(root)) do
        local dir, tl = root .. "/" .. id, {}
        for _, rel in ipairs(files_under(dir)) do
            tl[#tl + 1] = rel .. "\0" .. hash.sha256(fs.read(dir .. "/" .. rel)) .. "\n"
        end
        lines[#lines + 1] = id .. " " .. hash.sha256(table.concat(tl)) .. "\n"
    end
    return hash.sha256(table.concat(lines))
end

-- An endpoint is named, never a numeric address (memory: pretty addresses).
local function endpoint_by_name(url)
    local host = (url or ""):match("^https?://%[?([^/%]:]+)")
    if not host then return false end
    if host:match("^[%d%.]+$") or host:find(":") then return false end
    return true
end

local function prefix_sha(p) return hash.sha256(p or "") end
local function query_text(q) return QUERY_PREFIX .. q end
local function doc_text(d) return DOC_PREFIX .. d end

if opt["config"] and opt["config"] ~= "" then
    local name = opt["config"]
    local cfgs = load_configs(CONFIGS)
    if not cfgs then
        cannot("configs-unreadable", "could not read a `configs:` map from " .. CONFIGS, "restore the configs file or pass --configs <path>")
    end
    local c = cfgs[name]
    if type(c) ~= "table" then
        local names = {}
        for k in pairs(cfgs) do names[#names + 1] = k end
        table.sort(names)
        refuse("unknown-config:" .. name, "no config named " .. name .. " in " .. CONFIGS,
            "use one of: " .. table.concat(names, ", "))
    end
    if (opt["model"] and opt["model"] ~= "") or (opt["endpoint"] and opt["endpoint"] ~= "") then
        refuse("config-and-override:" .. name, "--config sets the model and endpoint; --model/--endpoint beside it would make the record lie",
            "drop --model/--endpoint, or add a new named config")
    end
    if type(c.model) ~= "string" or c.model == "" or type(c.endpoint) ~= "string" or c.endpoint == "" then
        refuse("config-incomplete:" .. name, "config " .. name .. " needs a model and an endpoint", "fix " .. CONFIGS)
    end
    CONFIG, MODEL, ENDPOINT = name, c.model, c.endpoint:gsub("/+$", "")
    QUERY_PREFIX, DOC_PREFIX = tostring(c.query_prefix or ""), tostring(c.doc_prefix or "")
    DEVICE = c.device
    if not endpoint_by_name(ENDPOINT) then
        refuse("endpoint-not-a-name", "config " .. name .. " names a numeric endpoint (" .. ENDPOINT .. ")",
            "name the router (e.g. " .. DEFAULT_ENDPOINT .. ") in " .. CONFIGS)
    end
end
local function config_tag()
    if not CONFIG then return "" end
    return string.format(" config=%s query_prefix_sha=%s doc_prefix_sha=%s",
        CONFIG, prefix_sha(QUERY_PREFIX):sub(1, 12), prefix_sha(DOC_PREFIX):sub(1, 12))
end
local function config_record(rec)
    rec.config = CONFIG
    rec.device = DEVICE
    rec.query_prefix = QUERY_PREFIX
    rec.doc_prefix = DOC_PREFIX
    rec.query_prefix_sha256 = prefix_sha(QUERY_PREFIX)
    rec.doc_prefix_sha256 = prefix_sha(DOC_PREFIX)
    return rec
end

local function plan_bin()
    local b = opt["plan-bin"] or require("common.fixture").named_plan_binary()
    if not b or b == "" then
        cannot("no-plan-binary", "the fake endpoint runs through `<plan-bin> script run`",
            "pass --plan-bin <path> or set TILLANDSIAS_PLAN_BIN")
    end
    return b
end

-- ── transport: POST <endpoint>/embeddings, or the fake ────────────────────
local requested = {}
local function embed(inputs, label, fake)
    fs.mkdir(SCRATCH)
    local stem = SCRATCH .. "/" .. label .. "-" .. tostring(time.now_ms()) .. "-" .. tostring(math.random(100000, 999999))
    local reqfile, respfile = stem .. ".request.json", stem .. ".response.json"
    fs.write(reqfile, json.encode({ model = MODEL, input = inputs }))
    fs.write(respfile, "")
    local root = fixture.repo_root()
    local url = ENDPOINT .. "/embeddings"
    requested[#requested + 1] = fake and ("fake:" .. fake .. "/embeddings") or url
    local t0 = time.now_ms()
    local r
    if fake then
        r = proc.run {
            argv = { plan_bin(), "script", "run", SET .. "/fake-endpoint.lua", "--",
                reqfile, TASKS, respfile, "embed-" .. fake },
            cwd = root,
            timeout_ms = REQUEST_TIMEOUT_S * 1000,
        }
    else
        r = proc.run {
            argv = { "curl", "-sS", "--fail", "--max-time", tostring(REQUEST_TIMEOUT_S),
                "-H", "Content-Type: application/json",
                "--data-binary", "@" .. root .. "/" .. reqfile, "-o", root .. "/" .. respfile, url },
            timeout_ms = (REQUEST_TIMEOUT_S + 10) * 1000,
        }
    end
    local ms = time.now_ms() - t0
    if r.status ~= "exited" then
        cannot("request-" .. tostring(r.status), "the embeddings request to " .. url .. " did not finish (" .. tostring(r.status) .. ")",
            "check the endpoint is up and serving " .. MODEL)
    end
    if r.code ~= 0 then
        cannot("transport-exit-" .. tostring(r.code), "POST " .. url .. " failed: " .. tostring(r.stderr),
            "serve " .. MODEL .. " behind " .. ENDPOINT .. " first; this scorer never loads or pulls a model")
    end
    local ok, resp = pcall(json.parse, fs.read(respfile))
    if not ok or type(resp) ~= "table" or type(resp.data) ~= "table" or #resp.data ~= #inputs then
        cannot("bad-embeddings-response", "expected data[] with " .. #inputs .. " embeddings from " .. url,
            "check the endpoint is OpenAI-compatible /v1/embeddings")
    end
    local out = {}
    for i, d in ipairs(resp.data) do
        local idx = (type(d.index) == "number") and (d.index + 1) or i
        if type(d.embedding) ~= "table" or #d.embedding == 0 then
            cannot("bad-embeddings-response", "data[" .. i .. "] has no embedding", "check the endpoint")
        end
        out[idx] = d.embedding
    end
    return out, ms
end

local function cosine(a, b)
    local dot, na, nb = 0, 0, 0
    for i = 1, math.min(#a, #b) do
        dot = dot + a[i] * b[i]; na = na + a[i] * a[i]; nb = nb + b[i] * b[i]
    end
    if na == 0 or nb == 0 then return 0 end
    return dot / math.sqrt(na * nb)
end

-- ── score ─────────────────────────────────────────────────────────────────
local function score(label, fake)
    if not fake and not endpoint_by_name(ENDPOINT) then
        refuse("endpoint-not-a-name", "the endpoint must be named (e.g. " .. DEFAULT_ENDPOINT .. "), never a numeric address (" .. ENDPOINT .. ")",
            "pass --endpoint " .. DEFAULT_ENDPOINT .. " or the router's enclave name")
    end
    local sha = set_hash(TASKS)
    if sha ~= FROZEN_SET_SHA256 then
        refuse("set-not-frozen:" .. sha,
            "the task set under " .. TASKS .. " hashes to " .. sha .. ", not the frozen " .. FROZEN_SET_SHA256 .. " (2778-2fby); no request was sent",
            "restore the set; a changed set needs a new freeze row before anything is scored")
    end
    local ids, queries, gold_of, docs, doc_index = {}, {}, {}, {}, {}
    for _, id in ipairs(task_ids(TASKS)) do
        local t = yaml.parse(fs.read(TASKS .. "/" .. id .. "/task.yaml"))
        local c = tostring(t.convention or "")
        if not doc_index[c] then docs[#docs + 1] = c; doc_index[c] = #docs end
        if t.kind == "convention" then
            ids[#ids + 1] = id
            queries[#ids] = query_text(fs.read(TASKS .. "/" .. id .. "/prompt.txt"))
            gold_of[#ids] = doc_index[c]
        end
    end
    local qv, qms = embed(queries, label .. "-queries", fake)
    local dtexts = {}
    for j, d in ipairs(docs) do dtexts[j] = doc_text(d) end
    local dv, dms = embed(dtexts, label .. "-corpus", fake)
    local n, hit1, hit3, rr, per = #ids, 0, 0, 0, {}
    for i, id in ipairs(ids) do
        local g = gold_of[i]
        local gold = cosine(qv[i], dv[g])
        local rank = 1
        for j = 1, #docs do
            if j ~= g and cosine(qv[i], dv[j]) >= gold then rank = rank + 1 end
        end
        if rank <= 1 then hit1 = hit1 + 1 end
        if rank <= 3 then hit3 = hit3 + 1 end
        rr = rr + 1 / rank
        per[#per + 1] = { id = id, rank = rank, gold_cosine = gold }
    end
    local m = { recall_at_1 = hit1 / n, recall_at_3 = hit3 / n, mrr = rr / n }
    local out = SCRATCH .. "/" .. label .. ".json"
    fs.write(out, json.encode(config_record({
        set_sha256 = sha, endpoint = fake and ("fake:" .. fake) or ENDPOINT, model = MODEL, n = n, docs = #docs,
        recall_at_1 = m.recall_at_1, recall_at_3 = m.recall_at_3, mrr = m.mrr,
        ms_per_embedding = (qms + dms) / (n + #docs), requested = requested, records = per,
    })) .. "\n")
    m.line = string.format("recall@1=%.3f recall@3=%.3f mrr=%.3f n=%d docs=%d model=%s set=%s",
        m.recall_at_1, m.recall_at_3, m.mrr, n, #docs, MODEL, sha) .. config_tag()
    m.out = out
    return m
end

-- ── set B: questions against the full chunk corpus (order 2808-zm4k) ──────
local function set_b_path()
    if SET_NAME == "B" then return SET_B.SET_FILE end
    return SET_NAME
end

local function load_set_b()
    local path = set_b_path()
    local set, err = SET_B.load(path)
    if not set then
        refuse("set-unparseable:" .. err, "the set file " .. path .. " does not parse as a retrieval set",
            "pass --set A, --set B, or a set-B-format file")
    end
    local bad = SET_B.check_structure(set)
    if bad then
        refuse("set-structure:" .. bad, "the set breaks a structural rule (" .. bad .. ")",
            "run scripts/lua/experts-retrieval-b-set.lua verify")
    end
    local sha = SET_B.sha(path)
    if sha ~= SET_B.FROZEN_SHA256 then
        refuse("set-not-frozen:" .. sha,
            "the set " .. path .. " hashes to " .. sha .. ", not the frozen " .. SET_B.FROZEN_SHA256 .. " (2808-zm4k); no request was sent",
            "restore the set; a changed set needs a new freeze row before anything is scored")
    end
    return set, sha
end

local function score_b(label)
    if not endpoint_by_name(ENDPOINT) then
        refuse("endpoint-not-a-name", "the endpoint must be named (e.g. " .. DEFAULT_ENDPOINT .. "), never a numeric address (" .. ENDPOINT .. ")",
            "pass --endpoint " .. DEFAULT_ENDPOINT .. " or the router's enclave name")
    end
    local set, sha = load_set_b()
    local chunks_path, err = SET_B.build_corpus(set.corpus_commit, plan_bin())
    if not chunks_path then
        cannot("corpus-build:" .. err, "could not rebuild the chunk corpus at " .. set.corpus_commit,
            "fetch the commit and check the plan binary runs spec-index")
    end
    local chunks = SET_B.read_chunks(chunks_path, true)
    local _, idbad = SET_B.check_ids(set, chunks)
    if idbad then
        refuse("set-corpus:" .. idbad, "a set id does not resolve to its pinned chunk", "run experts-retrieval-b-set.lua corpus")
    end
    local queries = {}
    for i, q in ipairs(set.questions) do queries[i] = query_text(q.question) end
    local qv, qms = embed(queries, label .. "-queries", nil)
    local nq, nd = #queries, #chunks
    local sims = {}
    for i = 1, nq do sims[i] = {} end
    local dms = 0
    local first = 1
    while first <= nd do
        local last = math.min(first + BATCH - 1, nd)
        local texts = {}
        for j = first, last do texts[#texts + 1] = doc_text(chunks[j].text) end
        local dv, ms = embed(texts, label .. "-corpus-" .. first, nil)
        dms = dms + ms
        for k = 1, #texts do
            for i = 1, nq do sims[i][first + k - 1] = cosine(qv[i], dv[k]) end
        end
        first = last + 1
    end
    local hit1, hit3, rr, per = 0, 0, 0, {}
    for i, q in ipairs(set.questions) do
        local g = q.answer.id + 1
        local gold = sims[i][g]
        local rank = 1
        for j = 1, nd do
            if j ~= g and sims[i][j] >= gold then rank = rank + 1 end
        end
        local above = 0
        for _, d in ipairs(q.decoys) do
            if sims[i][d.id + 1] >= gold then above = above + 1 end
        end
        if rank <= 1 then hit1 = hit1 + 1 end
        if rank <= 3 then hit3 = hit3 + 1 end
        rr = rr + 1 / rank
        per[#per + 1] = { id = q.id, rank = rank, gold_cosine = gold, decoys_at_or_above_gold = above }
    end
    local m = { recall_at_1 = hit1 / nq, recall_at_3 = hit3 / nq, mrr = rr / nq }
    local out = SCRATCH .. "/" .. label .. "-B" .. (CONFIG and ("-" .. CONFIG) or "") .. ".json"
    fs.write(out, json.encode(config_record({
        set = "B", set_sha256 = sha, corpus_commit = set.corpus_commit, endpoint = ENDPOINT, model = MODEL,
        n = nq, docs = nd, recall_at_1 = m.recall_at_1, recall_at_3 = m.recall_at_3, mrr = m.mrr,
        ms_per_embedding = (qms + dms) / (nq + nd), batch = BATCH, requested = #requested, records = per,
    })) .. "\n")
    m.line = string.format("recall@1=%.3f recall@3=%.3f mrr=%.3f n=%d docs=%d model=%s set=%s",
        m.recall_at_1, m.recall_at_3, m.mrr, nq, nd, MODEL, sha) .. config_tag()
    m.out = out
    return m
end

if mode == "dry" then
    if SET_NAME == "A" then
        local sha = set_hash(TASKS)
        if sha ~= FROZEN_SET_SHA256 then
            refuse("set-not-frozen:" .. sha, "the task set under " .. TASKS .. " is not the frozen set A",
                "restore the set")
        end
        local n, docs, seen = 0, 0, {}
        for _, id in ipairs(task_ids(TASKS)) do
            local t = yaml.parse(fs.read(TASKS .. "/" .. id .. "/task.yaml"))
            local c = tostring(t.convention or "")
            if not seen[c] then seen[c] = true; docs = docs + 1 end
            if t.kind == "convention" then n = n + 1 end
        end
        done("ok", string.format("dry:set=A n=%d docs=%d requests=0 set=%s", n, docs, sha), 0)
    end
    local set, sha = load_set_b()
    local decoys = SET_B.counts(set)
    local probe = ""
    if CONFIG then
        -- The same query_text/doc_text that score_b uses, applied to the set's
        -- first question and a sentinel document: which side got a prefix.
        local q0, d0 = set.questions[1].question, "sentinel document"
        local qp = query_text(q0) ~= q0 and query_text(q0):sub(-#q0) == q0
        local dp = doc_text(d0) ~= d0
        probe = string.format(" model=%s endpoint=%s query_prefixed=%s doc_prefixed=%s",
            MODEL, ENDPOINT, qp and "yes" or "no", dp and "yes" or "no") .. config_tag()
    end
    done("ok", string.format("dry:set=B n=%d docs=%s decoys=%d requests=0 set=%s",
        #set.questions, tostring(set.corpus_chunks), decoys, sha) .. probe, 0)
end

if mode == "config-control" then
    local root = fixture.repo_root()
    local r = proc.run {
        argv = { plan_bin(), "script", "run", "scripts/lua/" .. NAME .. ".lua", "--", "dry", "--set", "B",
            "--config", "no-such-config", "--configs", CONFIGS },
        cwd = root, timeout_ms = 60000,
    }
    local first = (r.stdout or ""):match("^([^\n]*)") or ""
    if not (r.status == "exited" and r.code == 1 and first == "violation:" .. NAME .. ":unknown-config:no-such-config") then
        refuse("config-control:unknown-not-refused", "an unknown config was not refused by name (" .. first .. ", exit " .. tostring(r.code) .. ")",
            "the --config lookup must refuse a missing name before anything runs")
    end
    local cfgs = load_configs(CONFIGS)
    local src = fs.read("crates/tillandsias-plan/src/spec_index.rs")
    local const = src:match('pub const QWEN3_EMBED_QUERY_PREFIX: &str = "(.-)";')
    if not cfgs or not const then
        cannot("config-control:no-source", "could not read " .. CONFIGS .. " or QWEN3_EMBED_QUERY_PREFIX", "restore both")
    end
    const = const:gsub("\\n", "\n")
    local ins, raw = cfgs["qwen3-embed-instruct"], cfgs["qwen3-embed-raw"]
    if not ins or ins.query_prefix ~= const or (ins.doc_prefix or "") ~= "" then
        refuse("config-control:instruct-prefix-drift", "qwen3-embed-instruct's query_prefix is not QWEN3_EMBED_QUERY_PREFIX (or it has a doc prefix)",
            "copy the prefix from crates/tillandsias-plan/src/spec_index.rs; documents stay bare")
    end
    if not raw or (raw.query_prefix or "") ~= "" or (raw.doc_prefix or "") ~= "" then
        refuse("config-control:raw-has-prefix", "qwen3-embed-raw must carry no prefix on either side", "empty both prefixes")
    end
    done("ok", "config-control:unknown config refused by name; instruct prefix = QWEN3_EMBED_QUERY_PREFIX sha "
        .. prefix_sha(const):sub(1, 12) .. "; raw carries none", 0)
end

if SET_NAME ~= "A" then
    if mode ~= "score" then
        cannot("set-" .. SET_NAME .. "-mode-" .. tostring(mode), "the fake and control modes cover set A only",
            "use score or dry with --set B")
    end
    local m = score_b("score")
    say("  results: " .. m.out)
    done("ok", "score:" .. m.line, 0)
end

local function only_embeddings()
    for _, u in ipairs(requested) do
        if not u:match("/embeddings$") or u:find("/load", 1, true) or u:find("/api/pull", 1, true) then return false, u end
    end
    return #requested == 2, tostring(#requested) .. " requests"
end

if mode == "score" then
    local m = score("score", nil)
    say("  results: " .. m.out)
    done("ok", "score:" .. m.line, 0)
end

if mode == "fake-oracle" then
    local m = score("fake-oracle", "oracle")
    local ok, what = only_embeddings()
    if not ok then
        refuse("fake-oracle:requested-" .. tostring(what), "the scorer may only POST /embeddings (never /load or /api/pull), twice",
            "remove the extra request from embed()")
    end
    if m.recall_at_1 ~= 1 or m.recall_at_3 ~= 1 or m.mrr ~= 1 then
        refuse("fake-oracle:" .. m.line, "an oracle embedder must rank every gold convention first",
            "fix the ranking or cosine in score(); results in " .. m.out)
    end
    done("ok", "fake-oracle:" .. m.line, 0)
end

if mode == "fake-collapsed" then
    local m = score("fake-collapsed", "collapsed")
    if m.recall_at_1 ~= 0 or m.recall_at_3 ~= 0 or string.format("%.3f", m.mrr) ~= "0.111" then
        refuse("fake-collapsed:" .. m.line, "an embedder that returns one vector for every text must rank gold last (pessimistic ties)",
            "ties must count against the gold doc; results in " .. m.out)
    end
    done("ok", "fake-collapsed:collapsed embedder scores " .. m.line, 0)
end

if mode == "tamper-control" then
    local root = fixture.repo_root()
    local copy = SCRATCH .. "/tamper-" .. tostring(time.now_ms()) .. "-" .. tostring(math.random(100000, 999999))
    for _, rel in ipairs(files_under(TASKS)) do
        fs.mkdir((copy .. "/" .. rel):match("^(.*)/[^/]+$"))
        fs.write(copy .. "/" .. rel, fs.read(TASKS .. "/" .. rel))
    end
    local victim = copy .. "/ctl-rle/prompt.txt"
    fs.write(victim, fs.read(victim) .. " ")
    local r = proc.run {
        argv = { plan_bin(), "script", "run", "scripts/lua/" .. NAME .. ".lua", "--", "score",
            "--tasks-root", copy, "--endpoint", "http://tamper-control.invalid/v1" },
        cwd = root,
        timeout_ms = 120000,
    }
    if r.status ~= "exited" then
        cannot("tamper-control-" .. tostring(r.status), "the tampered score run did not finish", "rerun")
    end
    local first = (r.stdout or ""):match("^([^\n]*)") or ""
    if r.code == 1 and first:find("^violation:experts%-acceptance%-a%-retrieval:set%-not%-frozen:") then
        done("ok", "tamper-control:a one-byte change to ctl-rle is refused before any request (" .. first:sub(1, 90) .. ")", 0)
    end
    refuse("tamper-control:not-refused", "a tampered set was scored or refused for the wrong reason (" .. first .. ", exit " .. tostring(r.code) .. ")",
        "score() must check the set sha256 before embedding")
end

if mode == "name-control" then
    local r = proc.run {
        argv = { plan_bin(), "script", "run", "scripts/lua/" .. NAME .. ".lua", "--", "score",
            "--endpoint", "http://" .. table.concat({ "127", "0", "0", "1" }, ".") .. ":13306/v1" },
        cwd = fixture.repo_root(),
        timeout_ms = 60000,
    }
    if r.status ~= "exited" then
        cannot("name-control-" .. tostring(r.status), "the numeric-endpoint score run did not finish", "rerun")
    end
    local first = (r.stdout or ""):match("^([^\n]*)") or ""
    if r.code == 1 and first == "violation:experts-acceptance-a-retrieval:endpoint-not-a-name" then
        done("ok", "name-control:a numeric endpoint is refused", 0)
    end
    refuse("name-control:not-refused", "a numeric endpoint was accepted (" .. first .. ", exit " .. tostring(r.code) .. ")",
        "endpoint_by_name must reject numeric hosts")
end

cannot("unknown-mode:" .. tostring(mode), "the first argument names the mode",
    "use score | dry | fake-oracle | fake-collapsed | tamper-control | name-control | config-control")
