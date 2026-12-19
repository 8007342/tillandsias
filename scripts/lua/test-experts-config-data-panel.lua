-- @env PATH EXPERTS_FIXTURE_EMBED_ENDPOINT EXPERTS_FIXTURE_EMBED_MODEL
-- @trace order:2960-yzyf, spec:forge-environment-discoverability
--
-- test-experts-config-data-panel.lua — a PANEL behind the one-question
-- experts-config-data-ranks fixture, so a ranking change is judged on many
-- questions instead of tuned to one. A scratch corpus (the role map and the
-- code and prose that read or describe it) is chunked by THIS binary,
-- embedded by a real local embedder and asked:
--
--   DATA questions: config data should win (a data chunk of a .json/.tsv,
--     i.e. a key path with no `_` note segment);
--   PROSE questions: code or prose should win (anything but a data chunk;
--     a `_why` note chunk counts as prose).
--
-- For each question the margin is the rank_score of the best hit of the
-- expected class minus the best hit of the other class (positive = right).
-- One arm per question: the expected class is FIRST and its margin is at
-- least MIN_MARGIN. A table line per question is printed either way.
--
-- Needs an OpenAI-style embeddings endpoint (default host Lemonade,
-- http://localhost:13305/api/v1, Qwen3-Embedding-0.6B-GGUF; override with
-- EXPERTS_FIXTURE_EMBED_ENDPOINT / EXPERTS_FIXTURE_EMBED_MODEL). On a Linux
-- host whose Lemonade lives only in the tillandsias-dev-inference container
-- (13305 unpublished), forward a host port into it for the run, e.g. a
-- throwaway HTTP shim that relays each request with
-- `podman exec -i tillandsias-dev-inference curl ... http://localhost:13305<path>`,
-- set EXPERTS_FIXTURE_EMBED_ENDPOINT=http://localhost:<port>/api/v1, and stop
-- the shim afterwards. Without an endpoint it SKIPS by name; RUNTIME phase.
--
-- Not a litmus binding yet: at 2960-yzyf it is a measurement panel (the
-- first run's table is in PR #2573); bind it once the coordinator rules on
-- the failing questions.
--
-- Verdict: ok:experts-config-data-panel:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("experts-config-data-panel")
local ROOT = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then T:skip("no-plan-binary") end

local EP = env.get("EXPERTS_FIXTURE_EMBED_ENDPOINT") or ""
if EP == "" then EP = "http://localhost:13305/api/v1" end
local MODEL = env.get("EXPERTS_FIXTURE_EMBED_MODEL") or ""
if MODEL == "" then MODEL = "Qwen3-Embedding-0.6B-GGUF" end
local MIN_MARGIN = 0.03

local DATA, PROSE = "data", "prose"
local QS = {
    { DATA, "what is the chat_ctx_size for Qwen4 on the linux-cuda profile" },
    { DATA, "which model has the DELEGATE role on windows-small" },
    { DATA, "how many MiB of KV cache per 1k tokens does Qwen4-35B-A3B-GGUF take (kv_mib_per_1k_f16)" },
    { DATA, "what is the first_turn_tokens floor that applies on linux-cuda" },
    { DATA, "what ngl does the Qwen3-4B classifier load with on linux-cuda" },
    { DATA, "which EMBED model does the linux-cuda profile use" },
    { DATA, "which slim first_turn_prompt does windows-small use" },
    { DATA, "what ctx_size, np and ngl are in the param_set for Qwen3-4B-Instruct-2507-GGUF" },
    { PROSE, "how does the lemonade lane apply the profile's param sets when it loads models" },
    { PROSE, "how does the router pick a model when the classifier is absent" },
    { PROSE, "why does the classifier run on the CPU on linux-cuda" },
    { PROSE, "how is the lane's profile re-apply throttled after a failure" },
}

local probe = T:run{ "curl", "-s", "-m", "20", "-H", "Content-Type: application/json",
    "--data-binary", "@-", EP .. "/embeddings", stdin = json.encode({ model = MODEL, input = { "probe" } }) }
local okp, pj = pcall(json.parse, probe.stdout or "")
if not (okp and type(pj) == "table" and type(pj.data) == "table" and pj.data[1]) then
    T:skip("no-embedder(" .. EP .. " " .. MODEL .. ")")
end

local src = T:scratch("corpus")
local FILES = {
    "images/default/local-models-roles.json",
    "images/default/lib-local-models.sh",
    "images/default/opencode-router.mjs",
    "images/inference/lemonade-lane.sh",
    "openspec/specs/default-image/spec.md",
    "images/default/config-overlay/opencode/config.json",
    "images/models/lemonade-catalog.tsv",
}
for _, f in ipairs(FILES) do
    fs.mkdir(src.rel .. "/" .. f:match("^(.*)/[^/]*$"))
    fs.write(src.rel .. "/" .. f, fs.read(f))
end
local idx = T:scratch("index")
T:must{ PB, "spec-index", "--root", src.abs, "--out", idx.abs, cwd = ROOT }
local chunks = {}
for _, l in ipairs(text.lines(fs.read(idx.rel .. "/chunks.jsonl"))) do
    if l ~= "" then chunks[#chunks + 1] = json.parse(l) end
end
local vecs = {}
for i = 1, #chunks, 16 do
    local batch = {}
    for j = i, math.min(i + 15, #chunks) do batch[#batch + 1] = (chunks[j].text or ""):sub(1, 6000) end
    local r = T:run{ "curl", "-s", "-m", "120", "-H", "Content-Type: application/json", "--data-binary", "@-",
        EP .. "/embeddings", stdin = json.encode({ model = MODEL, input = batch }) }
    local ok, d = pcall(json.parse, r.stdout or "")
    if not (ok and type(d) == "table" and type(d.data) == "table" and #d.data == #batch) then
        verdict.emit("could-not-run:experts-config-data-panel:embed-batch-failed-at-" .. i, 3)
    end
    table.sort(d.data, function(a, b) return (a.index or 0) < (b.index or 0) end)
    for _, e in ipairs(d.data) do vecs[#vecs + 1] = json.encode(e.embedding) end
end
fs.write(idx.rel .. "/vectors.jsonl", table.concat(vecs, "\n") .. "\n")
fs.write(idx.rel .. "/.model", MODEL .. "\n")
fs.write(idx.rel .. "/.commit", "fixture\n")

-- a data chunk: structured data whose key path has no `_` note segment
local function class_of(h)
    local p = h.path or ""
    if not (p:match("%.json$") or p:match("%.tsv$")) then return PROSE end
    local k = "." .. (h.key or "")
    if k:find("%._") then return PROSE end
    return DATA
end

for n, q in ipairs(QS) do
    local want, Q = q[1], q[2]
    local r = T:run{ PB, "experts-retrieve", "--root", src.abs, "--index-dir", idx.abs, "--max-results", "8",
        "--", Q, cwd = ROOT, timeout_ms = 120000,
        env = { TILLANDSIAS_EMBED_ENDPOINT = EP, TILLANDSIAS_EMBED_MODEL = MODEL } }
    local ok, v = pcall(json.parse, r.stdout or "")
    local res = ok and type(v) == "table" and type(v.results) == "table" and v.results or {}
    local first = res[1] or {}
    local best = { [DATA] = nil, [PROSE] = nil }
    for _, h in ipairs(res) do
        local c = class_of(h)
        local s = tonumber(h.rank_score or h.score) or 0
        if not best[c] or s > best[c].s then best[c] = { s = s, h = h } end
    end
    local other = want == DATA and PROSE or DATA
    local mine = best[want] and best[want].s or 0
    local theirs = best[other] and best[other].s or 0
    local margin = mine - theirs
    local line = string.format("%2d %-5s margin=%+.3f first=%s#%s rank=%.3f | %s", n, want, margin,
        tostring(first.path), tostring(first.key), tonumber(first.rank_score or first.score) or 0, Q)
    print("panel: " .. line)
    T:arm(string.format("%d %s wins by >= %.2f", n, want, MIN_MARGIN),
        class_of(first) == want and margin >= MIN_MARGIN, line)
end

T:finish()
