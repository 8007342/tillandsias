-- @env PATH EXPERTS_FIXTURE_EMBED_ENDPOINT EXPERTS_FIXTURE_EMBED_MODEL EXPERTS_PANEL_STRICT TILLANDSIAS_RETRIEVE_LEXICAL TILLANDSIAS_RETRIEVE_ORDER
-- @trace order:2964-b9pq, order:2964-vjgc, order:2960-yzyf, spec:forge-environment-discoverability
--
-- test-experts-config-data-panel.lua — an UNBOUND retrieval BENCHMARK behind
-- the one-question experts-config-data-ranks fixture, so a ranking change is
-- judged on many questions instead of tuned to one (2960-yzyf showed a fix
-- that cleared the fixture by moving other questions the wrong way). A
-- scratch corpus (the role map and the code and prose that read or describe
-- it) is chunked by THIS binary, embedded by a real local embedder and asked
-- 15 questions:
--
--   DATA  (Q1-Q8)  config data should win: a data chunk of a .json/.tsv,
--                  i.e. a key path with no `_` note segment;
--   PROSE (Q9-Q12) code or prose should win (anything but a data chunk; a
--                  `_why` note chunk counts as prose);
--   SPAN  (Q13)    recall of canonical methodology data: "Which branch do
--                  Linux hosts checkpoint to?" must put the
--                  methodology/multi-host-development.yaml chunk holding
--                  platform_branches (lines 75-79, `linux: linux-next`) in
--                  the TOP 3;
--   SPAN  (Q14)    the same question: the AGENTS.md span stating the answer
--                  verbatim (lines 122-134, "Linux checkpoints to
--                  `linux-next`") must appear in the results (top 8);
--   ROLES (Q15)    the experts-config-data-ranks fixture's question: the
--                  roles file (images/default/local-models-roles.json) should
--                  be first. Asked over THIS corpus, which holds two more
--                  competitors than the fixture's own.
--
-- Per question it prints the WINNER CLASS (the class of the first result) and
-- the MARGIN in ordering terms: rank_score (score x #2551 authority) of the
-- best hit of the expected class minus the best hit of any other class
-- (positive = right), then one summary line. A SPAN question prints the
-- target span's RANK (or `absent`) and its margin is the target's rank_score
-- minus the best other hit's (it passes on rank alone):
--
--   panel: summary pass=<p>/15 fail=<f> min_margin=<m> failing=<Q,..>
--
-- A class question PASSES when the expected class is first and its margin is
-- at least MIN_MARGIN (0.03); a span question when the span is within its
-- top N. The recorded trunk baseline and how to run it are
-- in cheatsheets/test/experts-retrieval-benchmark.md.
--
-- NOT A LITMUS BINDING. By default it is a measurement: every question is
-- printed and the verdict is ok:experts-config-data-panel:<n> arms with one
-- arm per question that RAN (a failing question is in the table and the
-- summary, not in the verdict), so a red ranking never turns trunk red.
-- EXPERTS_PANEL_STRICT=1 makes each question an arm that must pass (what a
-- future binding would run). TILLANDSIAS_RETRIEVE_LEXICAL=0 is passed through
-- to experts-retrieve, so the lexical channel can be A/B'd from here, and so
-- is TILLANDSIAS_RETRIEVE_ORDER=rrf (2964-vjgc's opt-in fused ordering).
--
-- Needs an OpenAI-style embeddings endpoint (default host Lemonade,
-- http://localhost:13305/api/v1, Qwen3-Embedding-0.6B-GGUF; override with
-- EXPERTS_FIXTURE_EMBED_ENDPOINT / EXPERTS_FIXTURE_EMBED_MODEL). On a Linux
-- host whose Lemonade lives only in the tillandsias-dev-inference container
-- (13305 unpublished), forward a host port into it for the run, e.g. a
-- throwaway HTTP shim that relays each request with
-- `podman exec -i tillandsias-dev-inference curl ... http://localhost:13305<path>`,
-- set EXPERTS_FIXTURE_EMBED_ENDPOINT=http://localhost:<port>/api/v1, and stop
-- the shim afterwards. Without an endpoint it SKIPS by name.
--
-- Verdict: ok:experts-config-data-panel:<n> arms | violation:... (strict) | skip:...

local fixture = require "common.fixture"
local T = fixture.new("experts-config-data-panel")
local ROOT = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then T:skip("no-plan-binary") end

local EP = env.get("EXPERTS_FIXTURE_EMBED_ENDPOINT") or ""
if EP == "" then EP = "http://localhost:13305/api/v1" end
local MODEL = env.get("EXPERTS_FIXTURE_EMBED_MODEL") or ""
if MODEL == "" then MODEL = "Qwen3-Embedding-0.6B-GGUF" end
local STRICT = (env.get("EXPERTS_PANEL_STRICT") or "") == "1"
local LEXICAL = env.get("TILLANDSIAS_RETRIEVE_LEXICAL") or ""
local ORDER = env.get("TILLANDSIAS_RETRIEVE_ORDER") or ""
local MIN_MARGIN = 0.03

local DATA, PROSE, ROLES = "data", "prose", "roles"
local ROLES_FILE = "images/default/local-models-roles.json"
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
    -- recall of canonical methodology data, and of the verbatim pointer span
    { "span", "Which branch do Linux hosts checkpoint to?",
      span = { path = "methodology/multi-host-development.yaml", from = 75, to = 79, top = 3 } },
    { "span", "Which branch do Linux hosts checkpoint to?",
      span = { path = "AGENTS.md", from = 122, to = 134, top = 8 } },
    -- the experts-config-data-ranks fixture's question (2889-w34i)
    { ROLES, "which file sets opencode limit.context per local model and the first_turn_tokens floor" },
}

local probe = T:run{ "curl", "-s", "-m", "20", "-H", "Content-Type: application/json",
    "--data-binary", "@-", EP .. "/embeddings", stdin = json.encode({ model = MODEL, input = { "probe" } }) }
local okp, pj = pcall(json.parse, probe.stdout or "")
if not (okp and type(pj) == "table" and type(pj.data) == "table" and pj.data[1]) then
    T:skip("no-embedder(" .. EP .. " " .. MODEL .. ")")
end

local src = T:scratch("corpus")
local FILES = {
    ROLES_FILE,
    "images/default/lib-local-models.sh",
    "images/default/opencode-router.mjs",
    "images/inference/lemonade-lane.sh",
    "openspec/specs/default-image/spec.md",
    "images/default/config-overlay/opencode/config.json",
    "images/models/lemonade-catalog.tsv",
    "methodology/multi-host-development.yaml",
    "AGENTS.md",
}
for _, f in ipairs(FILES) do
    local dir = f:match("^(.*)/[^/]*$")
    if dir then fs.mkdir(src.rel .. "/" .. dir) end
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

-- The class a hit counts for under the question's expectation.
local function class_of(h, want, span)
    local p = h.path or ""
    if span then
        local a, b = tonumber(h.line_start) or 0, tonumber(h.line_end) or 0
        return (p == span.path and a <= span.to and b >= span.from) and "span" or "other"
    end
    if want == ROLES then return p == ROLES_FILE and ROLES or "other" end
    if not (p:match("%.json$") or p:match("%.tsv$")) then return PROSE end
    local k = "." .. (h.key or "")
    if k:find("%._") then return PROSE end
    return DATA
end

local renv = { TILLANDSIAS_EMBED_ENDPOINT = EP, TILLANDSIAS_EMBED_MODEL = MODEL }
if LEXICAL ~= "" then renv.TILLANDSIAS_RETRIEVE_LEXICAL = LEXICAL end
if ORDER ~= "" then renv.TILLANDSIAS_RETRIEVE_ORDER = ORDER end
local pass, failing, min_margin, total_ms = 0, {}, nil, 0
print(string.format("panel: %-2s %-5s %-5s %7s  %s", "Q", "want", "won", "margin", "first (rank_score) | question"))
for n, q in ipairs(QS) do
    local want, Q, span = q[1], q[2], q.span
    local t0 = time.now_ms()
    local r = T:run{ PB, "experts-retrieve", "--root", src.abs, "--index-dir", idx.abs, "--max-results", "8",
        "--", Q, cwd = ROOT, timeout_ms = 120000, env = renv }
    total_ms = total_ms + (time.now_ms() - t0)
    local ok, v = pcall(json.parse, r.stdout or "")
    local res = ok and type(v) == "table" and type(v.results) == "table" and v.results or {}
    local first = res[1] or {}
    local best_mine, best_other, rank
    for i, h in ipairs(res) do
        local s = tonumber(h.rank_score or h.score) or 0
        if class_of(h, want, span) == want then
            rank = rank or i
            if not best_mine or s > best_mine then best_mine = s end
        elseif not best_other or s > best_other then
            best_other = s
        end
    end
    local margin = (best_mine or 0) - (best_other or 0)
    local won = res[1] and class_of(first, want, span) or "none"
    local good = won == want and margin >= MIN_MARGIN
    if span then
        won = rank and ("#" .. rank) or "absent"
        good = rank ~= nil and rank <= span.top
    end
    if good then pass = pass + 1 else failing[#failing + 1] = "Q" .. n end
    if not span and (not min_margin or margin < min_margin) then min_margin = margin end
    -- `*`: no hit of another class reached the top 8, so the margin is the
    -- expected class's own rank_score (an upper bound, not a contest).
    local line = string.format("%2d %-5s %-5s %+7.3f%s %s#%s (%.3f) | %s", n, want, won, margin,
        best_other and " " or "*",
        tostring(first.path), tostring(first.key), tonumber(first.rank_score or first.score) or 0, Q)
    print("panel: " .. line)
    if STRICT then
        T:arm(span and string.format("%d %s:%d-%d in the top %d", n, span.path, span.from, span.to, span.top)
            or string.format("%d %s wins by >= %.2f", n, want, MIN_MARGIN), good, line)
    else
        T:arm(string.format("%d ran (%s)", n, good and "pass" or "FAIL"), res[1] ~= nil, line)
    end
end
print(string.format("panel: summary pass=%d/%d fail=%d min_margin=%+.3f failing=%s retrieve_ms_total=%d lexical=%s order=%s",
    pass, #QS, #QS - pass, min_margin or 0, #failing > 0 and table.concat(failing, ",") or "none", total_ms,
    LEXICAL == "0" and "off" or "default", ORDER == "rrf" and "rrf" or "default"))

T:finish()
