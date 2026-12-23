#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2808-zm4k, spec:expert-serve-grounded-pipeline
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- experts-retrieval-b-set.lua — the freeze and corpus checks for retrieval set
-- B (benchmarks/experts-retrieval-b/). It never embeds, never loads a model and
-- never contacts an endpoint: it reads the set file, hashes it, and rebuilds the
-- chunk corpus at the set's corpus_commit with the CPU chunker.
--
-- MODES (argv[1]):
--   verify           the set parses, obeys the structural rules (>= 2 decoys
--                    per question, no answer listed as its own decoy, unique
--                    ids) and hashes to the FROZEN sha256, which manifest.yaml
--                    also records
--   corpus           every answer and decoy id exists in chunks.jsonl at
--                    corpus_commit, at its pinned path and content_hash
--   tamper-control   NEGATIVE CONTROL: a one-byte tamper of a copy of the set
--                    is refused by `verify` (set-not-frozen)
--   overlap-control  NEGATIVE CONTROL: a planted question whose answer is also
--                    one of its decoys is refused by the structural rules
--   refreeze         rebuild the corpus fresh, remap moved ids, re-pin the sha
--                    (2970-ekcw); refuses when a target vanished
--   drift-line-control / exact-control / missing-control
--                    the drift report's arms (synthetic corpus, no spec-index)
--   cache-miss-control / cache-hit-control
--                    the corpus cache key (2973-xneg): a warm cache keyed by
--                    another chunker is rebuilt; an unchanged key is a hit
-- Drift: on any corpus mismatch stderr carries ONE line
--   drift:experts-frozen-set:corpus=<N>:frozen=<M>:frozen_at=<commit>:refreeze="<cmd>"
-- then one `moved:` / `missing:` line per target. A pure count change with
-- every id in place WARNS and stays green; moved or missing targets are red.
-- Knobs: --set-file <path> (verify only; default the frozen set.yaml)
--        --fresh yes (corpus only; rebuild instead of reusing the cached corpus;
--                     the cache is keyed on commit + chunker + embedder + plan version)
--        --plan-bin <path> (else $TILLANDSIAS_PLAN_BIN, else the probe)
--
-- Result: one line on stdout,
--   ok:experts-retrieval-b-set:<mode>:<detail>                 exit 0
--   violation:experts-retrieval-b-set:<detail>                 exit 1
--   could-not-run:experts-retrieval-b-set:<reason>             exit 3

local fixture = require("common.fixture")
local B = require("common.retrieval_set_b")

local NAME = "experts-retrieval-b-set"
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

local function say(line) io.stderr:write(line .. "\n") end
local function done(kind, detail, code) verdict.emit(kind .. ":" .. NAME .. ":" .. detail, code) end
local function refuse(detail, why, remedy)
    say("  why: " .. why); say("  remedy: " .. remedy); done("violation", detail, 1)
end
local function cannot(reason, why, remedy)
    say("  why: " .. why); say("  remedy: " .. remedy); done("could-not-run", reason, 3)
end

local function plan_bin()
    local b = opt["plan-bin"] or fixture.plan_binary()
    if not b or b == "" then
        cannot("no-plan-binary", "the corpus is rebuilt with `<plan-bin> spec-index`",
            "pass --plan-bin <path> or set TILLANDSIAS_PLAN_BIN")
    end
    return b
end

local function load_or_refuse(path)
    local set, err = B.load(path)
    if not set then
        refuse("set-unparseable:" .. err, "the set file " .. path .. " does not parse as a retrieval set",
            "restore " .. B.SET_FILE .. " from the freeze commit")
    end
    return set
end

if mode == "verify" then
    local path = opt["set-file"] or B.SET_FILE
    local set = load_or_refuse(path)
    local bad = B.check_structure(set)
    if bad then
        refuse("structure:" .. bad, "a question breaks a structural rule of set B (" .. bad .. ")",
            "fix the question and re-freeze under a new row; never edit a frozen set in place")
    end
    local sha = B.sha(path)
    if sha ~= B.FROZEN_SHA256 then
        refuse("set-not-frozen:" .. sha,
            path .. " hashes to " .. sha .. ", not the frozen " .. B.FROZEN_SHA256 .. " (2808-zm4k)",
            "restore the set; a changed set needs a new freeze row before anything is scored")
    end
    local man = yaml.parse(fs.read(B.MANIFEST))
    if man.set_sha256 ~= B.FROZEN_SHA256 or man.corpus_commit ~= set.corpus_commit then
        refuse("manifest-disagrees", "manifest.yaml records " .. tostring(man.set_sha256) .. " / "
            .. tostring(man.corpus_commit) .. ", the pinned constant is " .. B.FROZEN_SHA256,
            "the manifest, common/retrieval_set_b.lua and set.yaml must agree")
    end
    local decoys = B.counts(set)
    done("ok", string.format("verify:%d questions, %d decoys, set %s", #set.questions, decoys, sha), 0)
end

-- Print the named drift report on stderr: one drift line, then one line per
-- moved / missing target (order 2970-ekcw).
local function report(set, r)
    say(B.drift_line(set, r))
    for _, m in ipairs(r.moved) do say("  moved:" .. m.tag .. "->" .. m.to) end
    for _, m in ipairs(r.missing) do say("  missing:" .. m.tag .. ":" .. m.ref.content_hash) end
end

-- Judge a drift result: red on any moved/missing target, warn-green on a pure
-- count change, plain ok on an exact match. `label` prefixes the ok detail.
local function judge(set, r, label)
    if r.any then report(set, r) end
    if #r.missing > 0 then
        refuse(label .. ":missing-target:" .. #r.missing .. ":" .. r.missing[1].tag,
            #r.missing .. " set target(s) no longer exist in the corpus at " .. set.corpus_commit
                .. " (no chunk carries the pinned path + content_hash)",
            "pick a replacement target for each missing line deliberately, then re-freeze under a new row: " .. B.REFREEZE_CMD)
    end
    if #r.moved > 0 then
        refuse(label .. ":moved-target:" .. #r.moved .. ":corpus=" .. r.corpus .. ":frozen=" .. tostring(r.frozen),
            #r.moved .. " set id(s) now name another chunk; their pinned chunk moved (the chunker changed)",
            "re-freeze under a new row: " .. B.REFREEZE_CMD)
    end
    if r.count_drift then
        done("ok", string.format("%s:%d ids resolve at %s (%d chunks frozen; warn count-drift corpus=%d)",
            label, r.ok, set.corpus_commit:sub(1, 8), r.frozen, r.corpus), 0)
    end
    done("ok", string.format("%s:%d ids resolve at %s (%d chunks)", label, r.ok, set.corpus_commit:sub(1, 8), r.corpus), 0)
end

local function corpus_chunks(set, fresh)
    local chunks_path, err = B.build_corpus(set.corpus_commit, plan_bin(), fresh)
    if not chunks_path then
        cannot("corpus-build:" .. err, "could not rebuild the chunk corpus at " .. set.corpus_commit,
            "fetch the commit (git fetch origin) and check the plan binary runs spec-index")
    end
    return B.read_chunks(chunks_path, false)
end

if mode == "corpus" then
    local set = load_or_refuse(B.SET_FILE)
    judge(set, B.drift(set, corpus_chunks(set, opt.fresh == "yes")), "corpus")
end

-- refreeze: rebuild the corpus FRESH with the current chunker, remap every
-- moved id, record the new corpus_chunks, and re-pin the new sha in set.yaml's
-- three pin sites (manifest, common.retrieval_set_b, the litmus file). Refuses
-- when any target is missing: that needs a human choice, never a silent drop.
if mode == "refreeze" then
    local set = load_or_refuse(B.SET_FILE)
    local r = B.drift(set, corpus_chunks(set, true))
    if not r.any then done("ok", "refreeze:nothing to do (" .. r.corpus .. " chunks, every id in place)", 0) end
    report(set, r)
    if #r.missing > 0 then
        refuse("refreeze:missing-target:" .. #r.missing, "a target vanished from the corpus; refreeze only remaps moved ids",
            "replace each missing target in set.yaml by hand, then rerun refreeze")
    end
    local old_sha = B.sha(B.SET_FILE)
    local text, n = B.refreeze_text(fs.read(B.SET_FILE), set, r)
    if not text then refuse("refreeze:" .. n, "could not rewrite set.yaml", "edit the moved ids by hand") end
    fs.write(B.SET_FILE, text)
    local new_sha = B.sha(B.SET_FILE)
    local litmus = "openspec/litmus-tests/litmus-experts-retrieval-b-frozen-set.yaml"
    for _, f in ipairs({ B.MANIFEST, "lib/lua/common/retrieval_set_b.lua", litmus }) do
        local body = fs.read(f):gsub(old_sha, new_sha)
        if f ~= "lib/lua/common/retrieval_set_b.lua" then
            body = body:gsub("corpus_chunks: " .. r.frozen, "corpus_chunks: " .. r.corpus)
                :gsub("%(" .. r.frozen .. " chunks%)", "(" .. r.corpus .. " chunks)")
                :gsub("docs=" .. r.frozen, "docs=" .. r.corpus)
        end
        fs.write(f, body)
    end
    done("ok", string.format("refreeze:%d moved id(s) remapped, corpus %s -> %d, set %s -> %s; record it under a new row",
        n, tostring(r.frozen), r.corpus, old_sha:sub(1, 12), new_sha:sub(1, 12)), 0)
end

-- Synthetic corpus for the drift controls: every set id in place, padded to
-- corpus_chunks (+ extra), no spec-index run.
local function synthetic(set, extra)
    local chunks = {}
    for i = 1, set.corpus_chunks + (extra or 0) do chunks[i] = { id = i - 1, path = "pad", content_hash = "pad" .. i } end
    for _, q in ipairs(set.questions) do
        for _, ref in ipairs({ q.answer, table.unpack(q.decoys) }) do
            chunks[ref.id + 1] = { id = ref.id, path = ref.path, content_hash = ref.content_hash }
        end
    end
    return chunks
end

-- drift-line-control: a pure count change (+7 chunks) warns with the named
-- drift line shape and stays green; exact-control: an exact corpus reports no
-- drift; missing-control: one vanished answer is red and named.
if mode == "drift-line-control" or mode == "exact-control" or mode == "missing-control" then
    local set = load_or_refuse(B.SET_FILE)
    if mode == "exact-control" then
        local r = B.drift(set, synthetic(set, 0))
        if r.any then refuse("exact-control:drift-reported", "an exact corpus reported drift", "check B.drift") end
        done("ok", "exact-control:an exact corpus reports no drift (" .. r.ok .. " ids, " .. r.corpus .. " chunks)", 0)
    end
    if mode == "drift-line-control" then
        local r = B.drift(set, synthetic(set, 7))
        local line = B.drift_line(set, r)
        local want = "^drift:experts%-frozen%-set:corpus=" .. (set.corpus_chunks + 7) .. ":frozen=" .. set.corpus_chunks
            .. ':frozen_at=%x+:refreeze="[^"]+ refreeze %-%-plan%-bin %$P"$'
        if r.red or not r.count_drift or not line:find(want) then
            refuse("drift-line-control:bad-shape", "count drift gave red=" .. tostring(r.red) .. " line " .. line, "check B.drift_line")
        end
        done("ok", "drift-line-control:count-only drift warns green with " .. line:match("^[^:]+:[^:]+:[^:]+:[^:]+") , 0)
    end
    local chunks = synthetic(set, 0)
    local q = set.questions[1]
    chunks[q.answer.id + 1] = { id = q.answer.id, path = q.answer.path, content_hash = "0000000000000000" }
    local r = B.drift(set, chunks)
    if not r.red or #r.missing ~= 1 or not r.missing[1].tag:find("^" .. q.id .. ":answer:") then
        refuse("missing-control:not-red", "a vanished answer was not reported missing", "check B.drift")
    end
    done("ok", "missing-control:a vanished target is red and named (" .. r.missing[1].tag .. ")", 0)
end

-- cache-miss-control / cache-hit-control (2973-xneg): a warm cache at a
-- throwaway base, keyed with a DIFFERENT chunker hash and holding the stale
-- pre-refreeze count, is a miss and is rebuilt (the stub builder writes an
-- exact corpus, so the rebuilt corpus shows no drift); an unchanged key is a
-- hit and the builder is never called. No spec-index run, no git archive.
if mode == "cache-miss-control" or mode == "cache-hit-control" then
    local set = load_or_refuse(B.SET_FILE)
    local base = B.SCRATCH .. "/cache-control-" .. tostring(time.now_ms()) .. "-" .. tostring(math.random(100000, 999999))
    local chunker, pv = "new-chunker-hash", "tillandsias-plan 0.0.0+control"
    local function write_chunks(path, recs)
        local lines = {}
        for _, c in ipairs(recs) do lines[#lines + 1] = json.encode(c) end
        fs.write(path, table.concat(lines, "\n") .. "\n")
    end
    fs.mkdir(base .. "/index")
    local old_chunker = mode == "cache-miss-control" and "old-chunker-hash" or chunker
    -- the warm cache: 32826 chunks (the pre-refreeze count), keyed by old_chunker
    local warm = {}
    for i = 1, 32826 do warm[i] = { id = i - 1, path = "stale", content_hash = "stale" .. i } end
    write_chunks(base .. "/index/chunks.jsonl", warm)
    fs.write(base .. "/" .. B.CACHE_KEY_FILE, B.cache_key(set.corpus_commit, old_chunker, B.EMBEDDER, pv))
    local calls = 0
    local function builder(_, _, _, b)
        calls = calls + 1
        write_chunks(b .. "/index/chunks.jsonl", synthetic(set, 0))
        return nil
    end
    local path, err, state = B.build_corpus(set.corpus_commit, "unused", false,
        { base = base, chunker = chunker, plan_version = pv, builder = builder })
    if not path then cannot("cache-control:" .. tostring(err), "the controlled build failed", "check B.build_corpus") end
    local r = B.drift(set, B.read_chunks(path))
    proc.run({ argv = { "rm", "-rf", base }, cwd = fixture.repo_root(), timeout_ms = 60000 })
    if mode == "cache-miss-control" then
        if state ~= "rebuilt:key-mismatch" or calls ~= 1 or r.any then
            refuse("cache-miss-control:stale-cache-trusted", "a cache keyed by another chunker gave state=" .. tostring(state)
                .. " builds=" .. calls .. " corpus=" .. r.corpus, "B.build_corpus must treat a key mismatch as a miss and rebuild")
        end
        done("ok", "cache-miss-control:a cache keyed by another chunker is rebuilt (32826 -> " .. r.corpus
            .. " chunks, no drift)", 0)
    end
    if state ~= "hit" or calls ~= 0 then
        refuse("cache-hit-control:unchanged-key-rebuilt", "an unchanged key gave state=" .. tostring(state) .. " builds=" .. calls,
            "B.cache_state must hit when the key file matches")
    end
    done("ok", "cache-hit-control:an unchanged key reuses the cache (" .. r.corpus .. " chunks, 0 builds)", 0)
end

if mode == "tamper-control" then
    local root = fixture.repo_root()
    fs.mkdir(B.SCRATCH)
    local copy = B.SCRATCH .. "/tamper-" .. tostring(time.now_ms()) .. "-" .. tostring(math.random(100000, 999999)) .. ".yaml"
    fs.write(copy, fs.read(B.SET_FILE) .. " ")
    local r = proc.run {
        argv = { plan_bin(), "script", "run", "scripts/lua/" .. NAME .. ".lua", "--", "verify", "--set-file", copy },
        cwd = root,
        timeout_ms = 120000,
    }
    if r.status ~= "exited" then
        cannot("tamper-control-" .. tostring(r.status), "the tampered verify run did not finish", "rerun")
    end
    local first = (r.stdout or ""):match("^([^\n]*)") or ""
    if r.code == 1 and first:find("^violation:experts%-retrieval%-b%-set:set%-not%-frozen:") then
        done("ok", "tamper-control:a one-byte change to set B is refused (" .. first:sub(1, 80) .. ")", 0)
    end
    refuse("tamper-control:not-refused", "a tampered set was accepted or refused for the wrong reason ("
        .. first .. ", exit " .. tostring(r.code) .. ")", "verify must hash every byte of the set file")
end

if mode == "overlap-control" then
    local set = load_or_refuse(B.SET_FILE)
    if B.check_structure(set) then
        refuse("overlap-control:frozen-set-broken", "the frozen set itself breaks a structural rule", "run verify")
    end
    local q = set.questions[1]
    q.decoys[#q.decoys + 1] = { id = q.answer.id, kind = "planted", path = q.answer.path, content_hash = q.answer.content_hash }
    local bad = B.check_structure(set)
    if bad == "answer-is-a-decoy:" .. tostring(q.id) then
        done("ok", "overlap-control:a planted answer-as-decoy is refused (" .. bad .. ")", 0)
    end
    refuse("overlap-control:not-refused", "a question listing its own answer as a decoy passed (" .. tostring(bad) .. ")",
        "check_structure must reject an answer id among the decoys")
end

cannot("unknown-mode:" .. tostring(mode), "the first argument names the mode",
    "use verify | corpus | refreeze | tamper-control | overlap-control | drift-line-control | exact-control | missing-control")
