#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH EXPERTS_FIXTURE_EMBED_ENDPOINT EXPERTS_FIXTURE_EMBED_MODEL
-- @trace order:2889-w34i, spec:forge-environment-discoverability
--
-- test-experts-config-data-ranks.lua — macuahuitl's 2026-12-16 Local Experts
-- trial asked "which file sets opencode limit.context per local model and the
-- first_turn_tokens floor" and never saw images/default/local-models-roles.json,
-- where first_turn_tokens lives: the corpus indexed no json. LIVE fixture: a
-- scratch corpus holding that file and the trial's competitors (the shell lib
-- that reads it, the stale default-image spec, the opencode config, the
-- lemonade catalog) is chunked by THIS binary, embedded by a real local
-- embedder, and asked the trial's question.
--
--   1 CHUNKED  the roles file yields a `first_turn_tokens` chunk
--   2 RANKS    experts-retrieve's FIRST result is local-models-roles.json and
--              it clears the floor
--
-- Needs an OpenAI-style embeddings endpoint (default: host Lemonade,
-- http://localhost:13305/api/v1, model Qwen3-Embedding-0.6B-GGUF; override
-- with EXPERTS_FIXTURE_EMBED_ENDPOINT / EXPERTS_FIXTURE_EMBED_MODEL). Without
-- one it SKIPS by name (skip:...:no-embedder), never ok; RUNTIME-phase litmus.
--
-- Verdict: ok:experts-config-data-ranks:<n> arms | violation:... | skip:... | could-not-run:...

local fixture = require "common.fixture"
local T = fixture.new("experts-config-data-ranks")
local ROOT = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then T:skip("no-plan-binary") end

local EP = env.get("EXPERTS_FIXTURE_EMBED_ENDPOINT") or ""
if EP == "" then EP = "http://localhost:13305/api/v1" end
local MODEL = env.get("EXPERTS_FIXTURE_EMBED_MODEL") or ""
if MODEL == "" then MODEL = "Qwen3-Embedding-0.6B-GGUF" end
local Q = "which file sets opencode limit.context per local model and the first_turn_tokens floor"

local probe = T:run{ "curl", "-s", "-m", "20", "-H", "Content-Type: application/json",
    "--data-binary", "@-", EP .. "/embeddings", stdin = json.encode({ model = MODEL, input = { "probe" } }) }
local okp, pj = pcall(json.parse, probe.stdout or "")
if not (okp and type(pj) == "table" and type(pj.data) == "table" and pj.data[1]) then
    T:skip("no-embedder(" .. EP .. " " .. MODEL .. ")")
end

-- the scratch corpus
local src = T:scratch("corpus")
local FILES = {
    "images/default/local-models-roles.json",
    "images/default/lib-local-models.sh",
    "openspec/specs/default-image/spec.md",
    "images/default/config-overlay/opencode/config.json",
    "images/models/lemonade-catalog.tsv",
}
for _, f in ipairs(FILES) do
    local dir = f:match("^(.*)/[^/]*$")
    fs.mkdir(src.rel .. "/" .. dir)
    fs.write(src.rel .. "/" .. f, fs.read(f))
end
local idx = T:scratch("index")
T:must{ PB, "spec-index", "--root", src.abs, "--out", idx.abs, cwd = ROOT }
local chunks = {}
for _, l in ipairs(text.lines(fs.read(idx.rel .. "/chunks.jsonl"))) do
    if l ~= "" then chunks[#chunks + 1] = json.parse(l) end
end

-- 1
local has = false
for _, c in ipairs(chunks) do
    if c.path == "images/default/local-models-roles.json" and c.key == "first_turn_tokens" then has = true end
end
T:arm("1 CHUNKED the roles file has a first_turn_tokens chunk (" .. #chunks .. " chunks)", has, "chunks=" .. #chunks)

-- embed, line-aligned
local vecs = {}
local B = 16
for i = 1, #chunks, B do
    local batch = {}
    for j = i, math.min(i + B - 1, #chunks) do batch[#batch + 1] = (chunks[j].text or ""):sub(1, 6000) end
    local r = T:run{ "curl", "-s", "-m", "120", "-H", "Content-Type: application/json", "--data-binary", "@-",
        EP .. "/embeddings", stdin = json.encode({ model = MODEL, input = batch }) }
    local ok, d = pcall(json.parse, r.stdout or "")
    if not (ok and type(d) == "table" and type(d.data) == "table" and #d.data == #batch) then
        verdict.emit("could-not-run:experts-config-data-ranks:embed-batch-failed-at-" .. i, 3)
    end
    table.sort(d.data, function(a, b) return (a.index or 0) < (b.index or 0) end)
    for _, e in ipairs(d.data) do vecs[#vecs + 1] = json.encode(e.embedding) end
end
fs.write(idx.rel .. "/vectors.jsonl", table.concat(vecs, "\n") .. "\n")
fs.write(idx.rel .. "/.model", MODEL .. "\n")
fs.write(idx.rel .. "/.commit", "fixture\n")

-- 2
local r = T:run{ PB, "experts-retrieve", "--root", src.abs, "--index-dir", idx.abs, "--", Q, cwd = ROOT, timeout_ms = 120000,
    env = { TILLANDSIAS_EMBED_ENDPOINT = EP, TILLANDSIAS_EMBED_MODEL = MODEL } }
local ok, v = pcall(json.parse, r.stdout or "")
local first = ok and type(v) == "table" and type(v.results) == "table" and v.results[1] or {}
T:arm("2 RANKS the roles file is the first result and clears the floor",
    first.path == "images/default/local-models-roles.json" and first.above_floor == true,
    "first=" .. tostring(first.path) .. "#" .. tostring(first.key) .. " score=" .. tostring(first.score)
        .. " above_floor=" .. tostring(first.above_floor) .. " confidence=" .. tostring(ok and v.confidence))

T:finish()
