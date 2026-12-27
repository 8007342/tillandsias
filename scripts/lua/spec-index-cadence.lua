#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2871-k7rd
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_SPEC_INDEX_ON_COMMIT
--
-- spec-index-cadence.lua — should THIS commit rebuild the spec index now, or
-- should the rebuild wait for the push? Decided per host from a measurement.
--
--   tillandsias-plan script run scripts/lua/spec-index-cadence.lua -- \
--       --root <checkout> [--timings <file>]
--
-- Run by scripts/hooks/post-commit-expert-refresh.sh, inside its forked
-- background subshell (never on the commit's latency path). The push side
-- (scripts/hooks/pre-push-local-gate.sh, on an allowed push) does not ask this:
-- a push always runs the ensure, whose own fingerprint decides if anything
-- changed.
--
-- THE RULE, in order:
--   1 OPT-OUT  TILLANDSIAS_SPEC_INDEX_ON_COMMIT=0 disables the on-commit path
--              entirely: on-push only, nothing measured, nothing chunked.
--   2 SKIP     a commit none of whose files the index covers triggers nothing.
--              Coverage is the index's OWN rule, never a copy of it: the
--              commit's files (both sides: HEAD for added/modified, HEAD^ for
--              modified/deleted) are extracted to a scratch tree and chunked by
--              `tillandsias-plan spec-index`, i.e. chunk_corpus with its
--              CORPUS_ROOTS, extensions and prune list. A file that yields no
--              chunk is not covered. plan/index.d fragments are never covered.
--   3 HISTORY  fewer than MIN_SAMPLES delta-embed timings, or fewer than
--              MIN_SAMPLES commit intervals: on-push, the safe default, and the
--              token says which history is short.
--   4 MEASURE  delta p90 (seconds, from the timing log the hook keeps beside
--              the index: one "<start> <end> <todo> <total>" line per build,
--              start being .build.progress's 4th field; only deltas, 0<todo<total,
--              count) against the commit-interval p50 (the last HISTORY+1
--              first-parent committer timestamps from git log):
--              on-commit iff p90 * CADENCE_MARGIN <= p50, else on-push.
--
-- CADENCE_MARGIN = 2: "comfortably under" means the delta finishes within HALF
-- the typical gap between commits, so a p90 delta still lands before the next
-- commit's with room for jitter, and two builders do not overlap on a host
-- whose cadence is near the delta time (the ensure's lock would serialize them,
-- and the second would trail HEAD by a whole delta).
--
-- Verdict (one line, stdout, exit 0):
--   ok:spec-index-cadence:on-commit:p90=<s>:interval=<s>
--   ok:spec-index-cadence:on-push:slow-delta:p90=<s>:interval=<s>
--   ok:spec-index-cadence:on-push:too-little-history:deltas=<n>/<min>:intervals=<n>/<min>
--   ok:spec-index-cadence:on-push:opted-out
--   skip:spec-index-cadence:no-indexed-change:<n>-files
--   could-not-run:spec-index-cadence:<reason>     (exit 3; the hook treats it as on-push)

local CADENCE_MARGIN = 2
local MIN_SAMPLES = 5
local HISTORY = 20
local TOKEN = "spec-index-cadence"

-- 2815-heta: the shared resolver, guarded.
local function named_plan_bin()
    local ok, fx = pcall(require, "common.fixture")
    if ok then return fx.named_plan_binary() end
    return env.get("TILLANDSIAS_PLAN_BIN") or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") -- plan-bin-env-ok: foreign-root fallback when lib/lua is absent
end

local ENV = { PATH = env.get("PATH"), HOME = env.get("HOME") }
local function run(argv, cwd)
    -- A run the door refused or that timed out is a failure, never a code-0 answer.
    local r = proc.run({ argv = argv, cwd = cwd, env = ENV, timeout_ms = 120000 })
    if r.status ~= "exited" then r.code = -1 end
    return r
end
local function say(line, code) verdict.emit(line, code or 0) end
local function lines(s)
    local t = {}
    for l in (s or ""):gmatch("[^\n]+") do t[#t + 1] = l end
    return t
end

local root, timings = "", ""
local a = arg or {}
local i = 1
while a[i] ~= nil do
    if a[i] == "--root" then root = a[i + 1] or ""; i = i + 2
    elseif a[i] == "--timings" then timings = a[i + 1] or ""; i = i + 2
    else i = i + 1 end
end
if root == "" then say("could-not-run:" .. TOKEN .. ":no-root", 3) end

-- 1 OPT-OUT
if (env.get("TILLANDSIAS_SPEC_INDEX_ON_COMMIT") or "") == "0" then
    say("ok:" .. TOKEN .. ":on-push:opted-out")
end

-- 2 SKIP: does the index cover anything this commit touched?
local function covered_change()
    -- Against the FIRST parent, so a merge (a landing) counts what it brought in.
    local has_parent = run({ "git", "rev-parse", "-q", "--verify", "HEAD^" }, root).code == 0
    local r = has_parent and run({ "git", "diff", "--name-status", "--no-renames", "HEAD^", "HEAD" }, root)
        or run({ "git", "diff-tree", "--no-commit-id", "--name-status", "--no-renames", "-r", "--root", "HEAD" }, root)
    if r.code ~= 0 then return nil, "no-head" end
    local new_side, old_side, n = {}, {}, 0
    for _, l in ipairs(lines(r.stdout)) do
        local st, p = l:match("^(%S+)\t(.+)$")
        if st then
            n = n + 1
            if st ~= "D" then new_side[#new_side + 1] = p end
            if st ~= "A" then old_side[#old_side + 1] = p end
        end
    end
    if n == 0 then return false, 0 end
    local plan = named_plan_bin()
    if not plan or plan == "" then return nil, "no-plan-binary" end
    local t = run({ "mktemp", "-d" })
    local tmp = text.trim(t.stdout or "")
    if t.code ~= 0 or tmp == "" then return nil, "no-tmpdir" end
    -- 2973-mdzj: on Windows this is an msys /tmp/x, which the native git and plan
    -- binary cannot open. No cygpath elsewhere, so the path stays as it is.
    local w = run({ "cygpath", "-m", tmp })
    if w.code == 0 and text.trim(w.stdout or "") ~= "" then tmp = text.trim(w.stdout) end
    local hit, why = false, nil
    for _, side in ipairs({ { "HEAD", new_side }, { "HEAD^", old_side } }) do
        local rev, paths = side[1], side[2]
        if #paths > 0 and not hit and (rev == "HEAD" or has_parent) then
            local tree, out, tar = tmp .. "/" .. (rev == "HEAD" and "new" or "old"), tmp .. "/out", tmp .. "/t.tar"
            run({ "mkdir", "-p", tree, out })
            local argv = { "git", "archive", "-o", tar, rev, "--" }
            for _, p in ipairs(paths) do argv[#argv + 1] = p end
            if run(argv, root).code ~= 0 or run({ "tar", "-xf", "../t.tar" }, tree).code ~= 0 then
                why = "archive-failed"; break
            end
            if run({ plan, "spec-index", "--root", tree, "--out", out }).code ~= 0 then why = "chunker-failed"; break end
            local c = run({ "wc", "-l", out .. "/chunks.jsonl" })
            if (tonumber((c.stdout or ""):match("^%s*(%d+)")) or 0) > 0 then hit = true end
        end
    end
    run({ "find", tmp, "-delete" })
    if why then return nil, why end
    return hit, n
end

local hit, info = covered_change()
if hit == nil then say("could-not-run:" .. TOKEN .. ":" .. tostring(info), 3) end
if not hit then say("skip:" .. TOKEN .. ":no-indexed-change:" .. tostring(info) .. "-files") end

-- 3/4 MEASURE
local function pct(xs, p)
    table.sort(xs)
    local k = math.ceil(p / 100 * #xs)
    if k < 1 then k = 1 end
    return xs[k]
end

local deltas = {}
if timings ~= "" then
    local r = run({ "tail", "-n", tostring(HISTORY), timings })
    if r.code == 0 then
        for _, l in ipairs(lines(r.stdout)) do
            local s, e, todo, total = l:match("^(%d+) (%d+) (%d+) (%d+)$")
            s, e, todo, total = tonumber(s), tonumber(e), tonumber(todo), tonumber(total)
            if s and e >= s and todo > 0 and todo < total then deltas[#deltas + 1] = e - s end
        end
    end
end

local intervals = {}
local g = run({ "git", "log", "--first-parent", "-n", tostring(HISTORY + 1), "--format=%ct", "HEAD" }, root)
local ts = {}
for _, l in ipairs(lines(g.stdout)) do ts[#ts + 1] = tonumber(l) end
table.sort(ts)
for k = 2, #ts do intervals[#intervals + 1] = ts[k] - ts[k - 1] end

if #deltas < MIN_SAMPLES or #intervals < MIN_SAMPLES then
    say(string.format("ok:%s:on-push:too-little-history:deltas=%d/%d:intervals=%d/%d",
        TOKEN, #deltas, MIN_SAMPLES, #intervals, MIN_SAMPLES))
end

local p90, p50 = pct(deltas, 90), pct(intervals, 50)
if p90 * CADENCE_MARGIN <= p50 then
    say(string.format("ok:%s:on-commit:p90=%d:interval=%d", TOKEN, p90, p50))
end
say(string.format("ok:%s:on-push:slow-delta:p90=%d:interval=%d", TOKEN, p90, p50))
