-- @trace order:917-6iwv, order:1257-jxu9, order:1229-2862, order:2888-8r8n
-- @env TILLANDSIAS_EXPERT_ACCURACY_LOG TILLANDSIAS_EXPERT_ACCURACY_GRADE_LINE TILLANDSIAS_EXPERT_ACCURACY_INDEX_MODEL
-- @env TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_OLLAMA_BASE TILLANDSIAS_EXPERT_LANE
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @env-profile podman net-egress
--
-- record-expert-accuracy.lua — append the groundtruth grade to this host's
-- series, with the model that produced it. Ported from record-expert-accuracy.sh.
-- It runs the existing grader (`tillandsias-plan grade`); it does not grade.
--
-- Usage: tillandsias-plan script run scripts/lua/record-expert-accuracy.lua -- [--dry-run | --path]
--   (no flag)  append one JSONL record to the log
--   --dry-run  print the record, append nothing
--   --path     print the log path
--
-- PROVENANCE. A rate without its model, host and index generation looks
-- comparable across hosts and is not. A field that cannot be established is
-- written `unknown`, never omitted: absent reads as "not applicable".
--
-- THE NEGATIVE CONTROL (911-m7js shipped rate=100% beside "expert answered
-- nothing"; a repeat is a regression):
--   never-called  nothing was graded; the rate is null, not 0 and not 100
--   partial       some engines did not run; skipped_engines names them
--   graded        every declared case ran
-- `graded` is always written, so no rate is read without its denominator.
-- estimated_rate_pct is null: nothing here produces an estimate yet.
--
-- THE LOG is tracked and per host (1257-jxu9), so two hosts never append to one
-- file and the fleet's series is a concatenation:
--   plan/metrics/expert-accuracy.d/<host>.jsonl
--
-- FIXTURE SEAMS: _GRADE_LINE replaces the grader's result line only, and stamps
-- the record source=fixture; _INDEX_MODEL names the served model.
--
-- Verdict (last line):
--   ok:expert-accuracy-recorded:<status> ...            0
--   ok:expert-accuracy:(dry-run|path|usage)             0
--   blocked:expert-accuracy:<reason>                    1
--   refused:unknown-argument:<arg>                      2

local kit = require("common.fixture")
local ROOT, SH = kit.repo_root(), kit.posix_shell()
local SETS = "openspec/litmus-tests/groundtruth"

local function setting(name, default)
    local v = env.get(name) or ""
    return v ~= "" and v or default
end
-- A child's stdout whatever its exit status: the grader exits non-zero on a
-- failed case, and that is a result here.
local function capture(argv, timeout_s)
    return proc.run{ argv = argv, cwd = ROOT, timeout_ms = (timeout_s or 60) * 1000 }.stdout or ""
end
local function word(s) return s and s:match("%S+") or nil end

local mode = (arg or {})[1] or ""
if mode == "-h" or mode == "--help" then
    out.line("usage: record-expert-accuracy.lua [--dry-run | --path]")
    verdict.emit("ok:expert-accuracy:usage", 0)
elseif mode ~= "" and mode ~= "--dry-run" and mode ~= "--path" then
    verdict.emit("refused:unknown-argument:" .. mode, 2)
end

local host = text.lines(capture{ SH, "scripts/derive-host-identity.sh" })[1] or ""
if host == "" then host = "unknown" end
local log_path = setting("TILLANDSIAS_EXPERT_ACCURACY_LOG",
    ROOT .. "/plan/metrics/expert-accuracy.d/" .. host:gsub("[^%w._+-]", "_") .. ".jsonl")
if mode == "--path" then
    out.line(log_path)
    verdict.emit("ok:expert-accuracy:path", 0)
end

-- ---- the grade ------------------------------------------------------------
local source, line = "fixture", setting("TILLANDSIAS_EXPERT_ACCURACY_GRADE_LINE")
if not line then
    local plan = kit.plan_binary()
    if plan == "" then verdict.emit("blocked:expert-accuracy:no-plan-binary", 1) end
    local function grade(timeout_s, sets)
        local argv = { plan, "grade", "--root", "." }
        for _, f in ipairs(sets) do argv[#argv + 1] = f end
        local last
        for _, l in ipairs(text.lines(capture(argv, timeout_s))) do
            if l:find("^groundtruth%-result:") then last = l end
        end
        return last
    end
    local sets = {}
    local ok, found = pcall(fs.walk, SETS, { suffix = ".yaml" })
    for _, f in ipairs(ok and found or {}) do
        -- Top level only: fixtures/ and pending/ below it are not question sets,
        -- and the grader refuses the whole run on one of them.
        if f:match("([^/]+)/[^/]+$") == "groundtruth" then sets[#sets + 1] = f end
    end
    if #sets > 0 then
        table.sort(sets)
        source, line = "groundtruth-all-sets", grade(300, sets)
        if not line then log.raw("note: no result over all " .. #sets .. " sets; grading the built-in rung-1 set only") end
    end
    if not line then source, line = "groundtruth-rung1", grade(120, {}) end
    if not line then verdict.emit("blocked:expert-accuracy:grader-produced-no-result-line", 1) end
end
local function field(name) return (" " .. line):match("%s" .. name .. "=(%S+)") end
local function number(name) return math.tointeger(tonumber(field(name))) or 0 end
local function names(name)
    local list, v = {}, field(name)
    if not v then return "null" end
    for n in v:gmatch("[^,]+") do list[#list + 1] = json.encode(n) end
    return "[" .. table.concat(list, ",") .. "]"
end

local total, pass, skipped = number("total"), number("pass"), number("skipped")
-- A stale case is sound at the index's commit and not in this checkout, so it
-- was not certified: counting it would hold the rate steady while the
-- population behind it shrank (1229-2862).
local stale = number("stale")
local graded = math.max(total - skipped - stale, 0)
local status = graded == 0 and "never-called" or skipped > 0 and "partial" or "graded"
local rate = graded > 0 and tostring(pass * 100 // graded) or "null"

-- ---- provenance -----------------------------------------------------------
local commit = word(capture{ "git", "rev-parse", "HEAD" }) or "unknown"
local index_root = capture{ SH, "scripts/spec-index-ensure.sh", "--where" }:match("spec%-index:root=([^\n]+)")
-- The index lives outside the repository, where fs.read does not reach.
local function index_file(p) return index_root and word(capture{ "cat", "--", index_root .. "/" .. p }) end
local generation = index_file("current") or "unknown"
local model = setting("TILLANDSIAS_EXPERT_ACCURACY_INDEX_MODEL", index_file(generation .. "/.model") or "unknown")
local corpus = index_file(generation .. "/.commit") or "unknown"

-- Quantisation is the served model's, so the endpoint is asked, never the tag.
-- /api/show is ollama-native and lives on the base WITHOUT the /v1 that the
-- OpenAI-compatible TILLANDSIAS_EMBED_ENDPOINT carries (1257-jxu9).
local base = setting("TILLANDSIAS_EMBED_ENDPOINT", "http://127.0.0.1:11434"):gsub("/$", ""):gsub("/v1$", "")
base = setting("TILLANDSIAS_OLLAMA_BASE", base):gsub("/$", "")
local details = {}
if model ~= "unknown" then
    local ok, show = pcall(json.parse, capture({ "curl", "-sS", "-m", "10", base .. "/api/show",
        "-H", "Content-Type: application/json", "-d", '{"name":' .. json.encode(model) .. "}" }, 20))
    if ok and type(show) == "table" and type(show.details) == "table" then details = show.details end
end
local function detail(k) return type(details[k]) == "string" and details[k] ~= "" and details[k] or "unknown" end
local lane = setting("TILLANDSIAS_EXPERT_LANE", "cpu")

-- ---- the record -----------------------------------------------------------
-- Keys in the published order, values already encoded.
local function object(pairs_)
    local t = {}
    for i = 1, #pairs_, 2 do t[#t + 1] = json.encode(pairs_[i]) .. ":" .. tostring(pairs_[i + 1]) end
    return "{" .. table.concat(t, ",") .. "}"
end
local q = json.encode
-- The runner's clock answers 20261216t055000z; the series is 2026-12-16T05:50:00Z.
local ts = time.iso_utc():gsub("^(%d%d%d%d)(%d%d)(%d%d)t(%d%d)(%d%d)(%d%d)z$", "%1-%2-%3T%4:%5:%6Z")
local record = object{
    "ts", q(ts), "host", q(host), "commit", q(commit), "status", q(status), "source", q(source),
    "validated_pass", pass, "validated_fail", number("fail"),
    "graded", graded, "total", total, "skipped", skipped, "stale", stale,
    "skipped_engines", names("skipped_engines"), "stale_engines", names("stale_engines"),
    "validated_rate_pct", rate, "estimated_rate_pct", "null",
    "sets", number("sets"), "elapsed_ms", number("elapsed_ms"),
    "model", object{ "id", q(model), "quantisation", q(detail("quantization_level")), "engine", q(detail("family")), "lane", q(lane) },
    "index", object{ "generation", q(generation), "corpus_commit", q(corpus) },
}
if mode == "--dry-run" then
    out.line(record)
    log.raw("dry-run:not-appended:" .. log_path)
    verdict.emit("ok:expert-accuracy:dry-run", 0)
end

-- tee appends in one write, and the log may be outside the repository.
local made = proc.run{ argv = { "mkdir", "-p", (log_path:gsub("/[^/]*$", "")) } }
if not made.ok or not proc.run{ argv = { "tee", "-a", log_path }, stdin = record .. "\n" }.ok then
    verdict.emit("blocked:expert-accuracy:append-failed:" .. log_path, 1)
end
if graded == 0 then
    verdict.emit(("ok:expert-accuracy-recorded:never-called graded=0 total=%d host=%s"):format(total, host), 0)
end
verdict.emit(("ok:expert-accuracy-recorded:%s rate=%s%% pass=%d graded=%d total=%d skipped=%d stale=%d model=%s lane=%s host=%s")
    :format(status, rate, pass, graded, total, skipped, stale, model, lane, host), 0)
