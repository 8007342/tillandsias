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
-- retrieval set B before any scored run" (order 2808-zm4k); re-frozen by
-- order 2970-ekcw after the chunker moved 4 decoy ids (refreeze mode).
M.FROZEN_SHA256 = "3ff5c1872244e52481dfd2e45f4a5d03e512a1c28a513f4a59b453921181a4c6"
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

-- ORDER 2973-xneg. The corpus cache is keyed on more than the commit: a
-- chunks.jsonl built by an older chunker at the same commit has the old chunk
-- count (run 388: 32826 where the refrozen set needs 33401) and must never be
-- trusted. The key hashes the corpus commit, the chunker source, the embedder
-- config (none: CPU chunker only) and the plan binary's version + build id.
-- A cache whose key file is absent or differs is a miss and is rebuilt.
M.CHUNKER_SOURCES = {
    "crates/tillandsias-plan/src/spec.rs",
    "crates/tillandsias-plan/src/spec_index.rs",
}
M.EMBEDDER = "none"
M.CACHE_KEY_FILE = "cache-key"

-- sha256 over the chunker sources in the working tree (sorted, path-tagged).
function M.chunker_hash()
    local srcs = {}
    for _, f in ipairs(M.CHUNKER_SOURCES) do srcs[#srcs + 1] = f end
    table.sort(srcs)
    local parts = {}
    for _, f in ipairs(srcs) do
        local ok, body = pcall(fs.read, f)
        parts[#parts + 1] = f .. "=" .. (ok and body and hash.sha256(body) or "absent")
    end
    return hash.sha256(table.concat(parts, "\n"))
end

-- The plan binary's `--version` line (version + build id), or nil, "<reason>".
function M.plan_version(plan_bin)
    local r = proc.run({ argv = { plan_bin, "--version" }, timeout_ms = 30000 })
    if r.status ~= "exited" or r.code ~= 0 then return nil, "plan-version-unreadable" end
    local line = ((r.stdout or ""):match("[^\n]+") or ""):gsub("%s+$", "")
    if line == "" then return nil, "plan-version-empty" end
    return line, nil
end

-- The cache key text (deterministic, one field per line).
function M.cache_key(commit, chunker, embedder, plan_version)
    return table.concat({ "corpus_commit=" .. commit, "chunker=" .. chunker, "embedder=" .. embedder,
        "plan=" .. plan_version }, "\n") .. "\n"
end

-- "hit" when <base>/cache-key equals key and chunks.jsonl is non-empty, else
-- "miss:<reason>".
function M.cache_state(base, key)
    local ok, have = pcall(fs.read, base .. "/" .. M.CACHE_KEY_FILE)
    if not ok or not have then return "miss:no-key" end
    if have ~= key then return "miss:key-mismatch" end
    local okc, body = pcall(fs.read, base .. "/index/chunks.jsonl")
    if not okc or not body or #body == 0 then return "miss:no-chunks" end
    return "hit"
end

local function spec_index_builder(commit, plan_bin, root, base)
    local _, err = must_run({ argv = { "git", "cat-file", "-e", commit .. "^{commit}" }, cwd = root, timeout_ms = 30000 },
        "corpus-commit-missing")
    if err then return err end
    local tree = base .. "/tree"
    fs.mkdir(tree)
    local tar = base .. "/tree.tar"
    _, err = must_run({ argv = { "git", "archive", "--format=tar", "-o", root .. "/" .. tar, commit }, cwd = root,
        timeout_ms = 300000 }, "git-archive")
    if err then return err end
    _, err = must_run({ argv = { "tar", "-xf", tar, "-C", tree }, cwd = root, -- relative: Git's tar reads C:/ as a host
        timeout_ms = 300000 }, "tar-extract")
    if err then return err end
    _, err = must_run({ argv = { plan_bin, "spec-index", "--root", root .. "/" .. tree, "--out", root .. "/" .. base .. "/index" },
        cwd = root, timeout_ms = 600000 }, "spec-index")
    if err then return err end
    must_run({ argv = { "rm", "-rf", root .. "/" .. tree, root .. "/" .. tar }, cwd = root, timeout_ms = 120000 }, "cleanup")
    return nil
end

-- Build (or reuse) chunks.jsonl for `commit` with the CPU chunker only.
-- Returns the repo-relative path to chunks.jsonl, nil, state ("hit" or
-- "rebuilt:<miss reason>") or nil, "<reason>". `t` (controls only) may set
-- base, chunker, plan_version and builder(commit, plan_bin, root, base) -> err.
function M.build_corpus(commit, plan_bin, fresh, t)
    t = t or {}
    local root = fixture.repo_root()
    local base = t.base or (M.SCRATCH .. "/corpus-" .. commit)
    local chunks = base .. "/index/chunks.jsonl"
    local pv = t.plan_version
    if not pv then
        local err
        pv, err = M.plan_version(plan_bin)
        if not pv then return nil, err end
    end
    local key = M.cache_key(commit, t.chunker or M.chunker_hash(), M.EMBEDDER, pv)
    local state = fresh and "miss:fresh" or M.cache_state(base, key)
    if state == "hit" then return chunks, nil, "hit" end
    -- A miss is never trusted: wipe the old cache (key file first) and rebuild.
    must_run({ argv = { "rm", "-rf", root .. "/" .. base }, cwd = root, timeout_ms = 120000 }, "wipe")
    fs.mkdir(base .. "/index")
    local err = (t.builder or spec_index_builder)(commit, plan_bin, root, base)
    if err then return nil, err end
    local ok, body = pcall(fs.read, chunks)
    if not ok or not body or #body == 0 then return nil, "corpus-empty" end
    fs.write(base .. "/" .. M.CACHE_KEY_FILE, key) -- written last: a half build stays a miss
    return chunks, nil, "rebuilt:" .. state:gsub("^miss:", "")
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

-- ---------------------------------------------------------------------------
-- Drift (order 2970-ekcw). The set's ids are POSITIONS in chunks.jsonl, so a
-- chunker that walks more files at the same corpus_commit shifts them. drift()
-- classifies every answer/decoy against a rebuilt corpus:
--   ok       the id still names the pinned path + content_hash
--   moved    the pinned (path, content_hash) exists, at another id — the
--            `refreeze` mode can remap it mechanically
--   missing  no chunk carries the pinned (path, content_hash) — a human must
--            pick a replacement target; refreeze refuses
-- Verdict: red when any target is moved or missing (the scorer labels by id,
-- so a moved id scores the wrong chunk); a pure count change with every id in
-- place is a WARNING that keeps the arm green (the labels are unchanged; the
-- haystack grew, and every scored line records its own docs=).

-- No inner double quotes, so it sits whole inside refreeze="...".
M.REFREEZE_CMD = "P=$(. scripts/plan-binary-probe.sh && resolve_plan_binary) && $P script run "
    .. "scripts/lua/experts-retrieval-b-set.lua -- refreeze --plan-bin $P"

function M.drift(set, chunks)
    local where = {}
    for _, c in ipairs(chunks) do
        local k = c.path .. "\0" .. c.content_hash
        if where[k] == nil then where[k] = c.id else where[k] = false end -- false: ambiguous
    end
    local r = { corpus = #chunks, frozen = set.corpus_chunks, ok = 0, moved = {}, missing = {} }
    local function one(qid, role, ref)
        local c = chunks[ref.id + 1]
        if c and c.id == ref.id and c.path == ref.path and c.content_hash == ref.content_hash then
            r.ok = r.ok + 1; return
        end
        local to = where[ref.path .. "\0" .. ref.content_hash]
        local tag = qid .. ":" .. role .. ":" .. tostring(ref.id) .. ":" .. ref.path
        if to then r.moved[#r.moved + 1] = { tag = tag, from = ref.id, to = to, ref = ref }
        else r.missing[#r.missing + 1] = { tag = tag, ref = ref } end
    end
    for _, q in ipairs(set.questions) do
        one(q.id, "answer", q.answer)
        for _, d in ipairs(q.decoys) do one(q.id, "decoy", d) end
    end
    r.count_drift = (set.corpus_chunks ~= nil and #chunks ~= set.corpus_chunks)
    r.red = #r.moved > 0 or #r.missing > 0
    r.any = r.red or r.count_drift
    return r
end

-- The ONE named drift line.
function M.drift_line(set, r)
    return string.format('drift:experts-frozen-set:corpus=%d:frozen=%s:frozen_at=%s:refreeze="%s"',
        r.corpus, tostring(r.frozen), tostring(set.corpus_commit):sub(1, 12), M.REFREEZE_CMD)
end

-- Rewrite set text: each moved id (matched with its pinned path and hash on
-- the same line) and corpus_chunks. Returns new text, rewrites or nil, why.
function M.refreeze_text(text, set, r)
    local n = 0
    local function esc(s) return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")) end
    for _, m in ipairs(r.moved) do
        local pat = "(id: )" .. m.from .. "(,[^\n]-path: \"" .. esc(m.ref.path) .. "\", content_hash: \""
            .. esc(m.ref.content_hash) .. "\")"
        local out, k = text:gsub(pat, "%1" .. m.to .. "%2")
        if k ~= 1 then return nil, "id-not-unique-in-text:" .. m.tag end
        text = out; n = n + 1
    end
    local out, k = text:gsub("\ncorpus_chunks: %d+\n", "\ncorpus_chunks: " .. r.corpus .. "\n")
    if k ~= 1 then return nil, "no-corpus_chunks-line" end
    return out, n
end

return M
