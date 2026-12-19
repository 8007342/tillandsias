-- @trace order:2808-zm4k, spec:expert-serve-grounded-pipeline
--
-- common.retrieval_set_b — the FROZEN retrieval set B
-- (benchmarks/experts-retrieval-b/set.yaml) and the chunk corpus it is drawn
-- from. Shared by scripts/lua/experts-retrieval-b-set.lua (the freeze and
-- corpus checks) and scripts/lua/experts-acceptance-a-retrieval.lua (--set B).
--
-- The set's chunk ids are positions in `tillandsias-plan spec-index` chunks.jsonl
-- for the tree at the set's corpus_commit, so the corpus is rebuilt from that
-- commit (git archive, CPU chunker only — never an embedding) rather than from
-- the working tree, whose ids move whenever a corpus file is added.

local fixture = require("common.fixture")

local M = {}

-- sha256 of set.yaml's bytes, frozen by commit "bench(experts): freeze
-- retrieval set B before any scored run" (order 2808-zm4k).
M.FROZEN_SHA256 = "86cbd712b679f110f897076414a5483956040984e10b5ed32da1b8f5cd2995b9"
M.SET_FILE = "benchmarks/experts-retrieval-b/set.yaml"
M.MANIFEST = "benchmarks/experts-retrieval-b/manifest.yaml"
M.SCRATCH = "target/plan-scratch/experts-retrieval-b"
M.MIN_DECOYS = 2

function M.sha(path) return hash.sha256(fs.read(path)) end

-- Parse a set file. Returns set, nil or nil, "<reason>".
function M.load(path)
    local ok, body = pcall(fs.read, path)
    if not ok then return nil, "unreadable:" .. tostring(path) end
    local pok, set = pcall(yaml.parse, body)
    if not pok or type(set) ~= "table" then return nil, "not-yaml" end
    if type(set.questions) ~= "table" or #set.questions == 0 then return nil, "no-questions" end
    if type(set.corpus_commit) ~= "string" or not set.corpus_commit:match("^%x+$") then
        return nil, "no-corpus-commit"
    end
    return set, nil
end

-- Structural rules every question obeys. Returns nil, or "<rule>:<qid>".
function M.check_structure(set)
    local seen = {}
    for i, q in ipairs(set.questions) do
        local qid = tostring(q.id or ("#" .. i))
        if seen[qid] then return "duplicate-id:" .. qid end
        seen[qid] = true
        if type(q.question) ~= "string" or #q.question < 20 then return "no-question-text:" .. qid end
        if q.style ~= "paraphrase" and q.style ~= "multi-hop" then return "bad-style:" .. qid end
        local a = q.answer
        if type(a) ~= "table" or type(a.id) ~= "number" or type(a.path) ~= "string" or type(a.content_hash) ~= "string" then
            return "bad-answer:" .. qid
        end
        if type(q.decoys) ~= "table" or #q.decoys < M.MIN_DECOYS then return "too-few-decoys:" .. qid end
        local dseen = {}
        for _, d in ipairs(q.decoys) do
            if type(d) ~= "table" or type(d.id) ~= "number" or type(d.path) ~= "string"
                or type(d.content_hash) ~= "string" or type(d.kind) ~= "string" then
                return "bad-decoy:" .. qid
            end
            if d.id == a.id then return "answer-is-a-decoy:" .. qid end
            if dseen[d.id] then return "duplicate-decoy:" .. qid end
            dseen[d.id] = true
        end
    end
    return nil
end

function M.counts(set)
    local decoys, kinds = 0, {}
    for _, q in ipairs(set.questions) do
        for _, d in ipairs(q.decoys) do
            decoys = decoys + 1
            kinds[d.kind] = (kinds[d.kind] or 0) + 1
        end
    end
    return decoys, kinds
end

local function must_run(spec, what)
    local r = proc.run(spec)
    if r.status ~= "exited" then return nil, what .. "-" .. tostring(r.status) end
    if r.code ~= 0 then return nil, what .. "-exit-" .. tostring(r.code) .. ":" .. tostring(r.stderr):sub(1, 200) end
    return r, nil
end

-- Build (or reuse) chunks.jsonl for `commit` with the CPU chunker only.
-- Returns the repo-relative path to chunks.jsonl, or nil, "<reason>".
function M.build_corpus(commit, plan_bin)
    local root = fixture.repo_root()
    local base = M.SCRATCH .. "/corpus-" .. commit
    local chunks = base .. "/index/chunks.jsonl"
    local ok, body = pcall(fs.read, chunks)
    if ok and body and #body > 0 then return chunks, nil end
    local _, err = must_run({ argv = { "git", "cat-file", "-e", commit .. "^{commit}" }, cwd = root, timeout_ms = 30000 },
        "corpus-commit-missing")
    if err then return nil, err end
    local tree = base .. "/tree"
    fs.mkdir(tree)
    fs.mkdir(base .. "/index")
    local tar = base .. "/tree.tar"
    _, err = must_run({ argv = { "git", "archive", "--format=tar", "-o", root .. "/" .. tar, commit }, cwd = root,
        timeout_ms = 300000 }, "git-archive")
    if err then return nil, err end
    _, err = must_run({ argv = { "tar", "-xf", tar, "-C", tree }, cwd = root, -- relative: Git's tar reads C:/ as a host
        timeout_ms = 300000 }, "tar-extract")
    if err then return nil, err end
    _, err = must_run({ argv = { plan_bin, "spec-index", "--root", root .. "/" .. tree, "--out", root .. "/" .. base .. "/index" },
        cwd = root, timeout_ms = 600000 }, "spec-index")
    if err then return nil, err end
    must_run({ argv = { "rm", "-rf", root .. "/" .. tree, root .. "/" .. tar }, cwd = root, timeout_ms = 120000 }, "cleanup")
    return chunks, nil
end

-- Read chunks.jsonl. With want_text, returns the full chunk records; without,
-- only {id, path, content_hash} (cheap: no text kept). Records are 0-based ids,
-- stored at [id + 1].
function M.read_chunks(chunks_path, want_text)
    local out = {}
    for line in (fs.read(chunks_path) .. ""):gmatch("[^\n]+") do
        local c = json.parse(line)
        if want_text then
            out[#out + 1] = c
        else
            out[#out + 1] = { id = c.id, path = c.path, content_hash = c.content_hash }
        end
    end
    return out
end

-- Every answer and decoy id resolves, at its pinned path and content_hash.
-- Returns checked_count, nil or nil, "<detail>".
function M.check_ids(set, chunks)
    local n = 0
    local function one(qid, role, ref)
        local c = chunks[ref.id + 1]
        if not c or c.id ~= ref.id then return "missing-id:" .. qid .. ":" .. role .. ":" .. tostring(ref.id) end
        if c.path ~= ref.path then return "path-drift:" .. qid .. ":" .. role .. ":" .. tostring(ref.id) end
        if c.content_hash ~= ref.content_hash then return "hash-drift:" .. qid .. ":" .. role .. ":" .. tostring(ref.id) end
        n = n + 1
        return nil
    end
    for _, q in ipairs(set.questions) do
        local e = one(q.id, "answer", q.answer)
        if e then return nil, e end
        for _, d in ipairs(q.decoys) do
            e = one(q.id, "decoy", d)
            if e then return nil, e end
        end
    end
    return n, nil
end

return M
