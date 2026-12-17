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
-- Knobs: --set-file <path> (verify only; default the frozen set.yaml)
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

if mode == "corpus" then
    local set = load_or_refuse(B.SET_FILE)
    local chunks_path, err = B.build_corpus(set.corpus_commit, plan_bin())
    if not chunks_path then
        cannot("corpus-build:" .. err, "could not rebuild the chunk corpus at " .. set.corpus_commit,
            "fetch the commit (git fetch origin) and check the plan binary runs spec-index")
    end
    local chunks = B.read_chunks(chunks_path, false)
    if set.corpus_chunks and #chunks ~= set.corpus_chunks then
        refuse("corpus-size:" .. #chunks, "the corpus at " .. set.corpus_commit .. " has " .. #chunks
            .. " chunks, the set records " .. tostring(set.corpus_chunks),
            "the chunker changed since the freeze; ids are no longer comparable — re-freeze under a new row")
    end
    local n, bad = B.check_ids(set, chunks)
    if not n then
        refuse("corpus:" .. bad, "a set id does not resolve to its pinned chunk at " .. set.corpus_commit,
            "the chunker or the set drifted; re-freeze under a new row")
    end
    done("ok", string.format("corpus:%d ids resolve at %s (%d chunks)", n, set.corpus_commit:sub(1, 8), #chunks), 0)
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
    "use verify | corpus | tamper-control | overlap-control")
