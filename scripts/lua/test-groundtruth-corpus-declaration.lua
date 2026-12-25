#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME XDG_CACHE_HOME FORGE_SPEC_INDEX_DIR FORGE_SPEC_INDEX_ROOT PROJECT_ROOT TILLANDSIAS_SPEC_INDEX_DIR TILLANDSIAS_INFERENCE_ENDPOINT TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_SPEC_EXPERT_ENDPOINT
-- @trace spec:spec-traceability, order:786-kjke, order:888-miiy, order:1229-2862
--
-- test-groundtruth-corpus-declaration.lua — hermetic fixtures for the query set's
-- `corpus:` declaration (786-kjke). PORTED from
-- scripts/test-groundtruth-corpus-declaration.sh, same nine scenarios and the
-- same twelve arm-selection pins; the full measured history (a glob that graded
-- fixture-backed sets against the live ledger and reported six false reds; a
-- release cut blocked by a HARNESS ERROR on a host with no embedding endpoint; a
-- real red misread as bad skip accounting on macuahuitl 2026-09-16) is in
-- `git log -p -- scripts/test-groundtruth-corpus-declaration.sh`.
--
--   1 an undeclared set graded against the wrong ledger FAILS (the original symptom)
--   2 a declared corpus is honoured: the same case passes
--   3 NEGATIVE CONTROL: a wrong expectation still fails under a declared corpus, rc 1
--   4 a declared corpus that does not exist is a HARNESS ERROR, rc 2
--   5 the override is announced on stderr
--   6 the REAL committed glob grades fail=0, and every skip or stale case is named
--   7 spec-rung1 on this host: an absent index SKIPS loudly; a graded red is named
--     as a red, never as bad accounting (classify, below)
--   7b classify is pinned over twelve synthetic result lines, no index needed
--   8 NEGATIVE CONTROL: a STALE index is a harness error (rc 2), never a skip
--   9 NEGATIVE CONTROL: a wrong answer stays RED alongside skipped cases
--
-- Verdict: ok:groundtruth-corpus-declaration-fixture:9 (the litmus reads it) |
-- violation:groundtruth-corpus-declaration-fixture:<n>-failed | refused: with no plan binary.

local fixture = require "common.fixture"
local T = fixture.new("groundtruth-corpus-declaration-fixture")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "cargo build --release -p tillandsias-plan") end

-- The grade's own environment: the endpoints are TILLANDSIAS_* and the index
-- names are forwarded, so the live regime is the caller's (2168-634p).
local BASE = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") }
for _, k in ipairs({ "XDG_CACHE_HOME", "FORGE_SPEC_INDEX_DIR", "FORGE_SPEC_INDEX_ROOT", "PROJECT_ROOT",
    "TILLANDSIAS_SPEC_INDEX_DIR", "TILLANDSIAS_INFERENCE_ENDPOINT", "TILLANDSIAS_EMBED_ENDPOINT",
    "TILLANDSIAS_SPEC_EXPERT_ENDPOINT" }) do
    local v = env.get(k)
    if v then BASE[k] = v end
end
local function grade(args, extra_env, cwd)
    local spec = { PLAN }
    for _, a in ipairs(args) do spec[#spec + 1] = a end
    local e = {}
    for k, v in pairs(BASE) do e[k] = v end
    for k, v in pairs(extra_env or {}) do e[k] = v end
    spec.env = e; spec.cwd = cwd; spec.timeout_ms = 600000
    local r = T:run(spec)
    return r.code, r.stdout or "", r.stderr or ""
end
local function lines(s) local t = {}; for l in (s .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end; return t end
local function last_nonempty(s) local x = ""; for _, l in ipairs(lines(s)) do if l ~= "" then x = l end end; return x end
local function result_line(s)
    local x = ""
    for _, l in ipairs(lines(s)) do if l:sub(1, 19) == "groundtruth-result:" then x = l end end
    return x
end
local function has(s, n) return s:find(n, 1, true) ~= nil end
local function any_line(s, pat) for _, l in ipairs(lines(s)) do if l:find(pat) then return true end end return false end

-- A throwaway checkout-shaped tree: a "live" ledger and a fixture corpus that
-- disagree, so grading the wrong one is detectable.
local W = T:scratch("tree")
local TD = W.abs
for _, d in ipairs({ "/plan", "/fixtures", "/fixtures/mycorpus", "/fixtures/mycorpus/plan", "/sets" }) do fs.mkdir(W.rel .. d) end
fs.write(W.rel .. "/plan/index.yaml", "plan_index:\n  packets:\n    - packet_id: live-only-packet\n      order: 800-live\n"
    .. "      status: ready\n      title: Only in the live ledger\n")
fs.write(W.rel .. "/fixtures/mycorpus/plan/index.yaml", "plan_index:\n  packets:\n    - packet_id: fixture-only-packet\n"
    .. "      order: 800-fix\n      status: ready\n      title: Only in the fixture corpus\n")
local function write_set(name, corpus_line, min_citations, set_name, id, why)
    fs.write(W.rel .. "/sets/" .. name, "version: 1\nname: " .. (set_name or "corpus-declaration-fixture") .. "\n"
        .. (corpus_line and (corpus_line .. "\n") or "") .. "cases:\n"
        .. "  - id: " .. (id or "corpus-fixture-only-packet") .. "\n    engine: plan.answer\n"
        .. "    query: \"status of fixture-only-packet\"\n"
        .. "    why: " .. (why or "pins that the declared corpus is the one graded") .. "\n"
        .. "    expect:\n      confidence: exact\n      min_citations: " .. (min_citations or 1) .. "\n")
end
local IDX = TD .. "/plan/index.yaml"

-- 1
write_set("undeclared.yaml", nil)
local _, o = grade({ "--index", IDX, "grade", TD .. "/sets/undeclared.yaml" })
T:arm("1 an undeclared set graded against the wrong ledger FAILS (the original symptom)", has(last_nonempty(o), "pass=0 fail=1"), last_nonempty(o))

-- 2
write_set("declared.yaml", "corpus: fixtures/mycorpus/plan/index.yaml")
local rc2, o2, e2 = grade({ "grade", "--root", TD, "--index", IDX, TD .. "/sets/declared.yaml" }, nil, TD)
T:arm("2 a declared corpus is honoured: the same case now passes", has(last_nonempty(o2), "pass=1 fail=0"), last_nonempty(o2))

-- 3 NEGATIVE CONTROL: a harness that makes everything green is not a harness.
write_set("negative.yaml", "corpus: fixtures/mycorpus/plan/index.yaml", 99, "corpus-declaration-negative",
    "corpus-negative-control", "a real regression must still be caught")
local rc3, o3 = grade({ "grade", "--root", TD, "--index", IDX, TD .. "/sets/negative.yaml" }, nil, TD)
T:arm("3 NEGATIVE CONTROL a wrong expectation still FAILS under a declared corpus (rc=1)",
    has(last_nonempty(o3), "pass=0 fail=1") and rc3 == 1, "rc=" .. tostring(rc3) .. " " .. last_nonempty(o3))

-- 4: "the corpus moved" must never read as "the expert is wrong".
write_set("missing.yaml", "corpus: fixtures/nope/plan/index.yaml")
local rc4, _, e4 = grade({ "grade", "--root", TD, "--index", IDX, TD .. "/sets/missing.yaml" }, nil, TD)
T:arm("4 a declared corpus that is missing is a HARNESS ERROR (rc=2), not a red case",
    rc4 == 2 and has(e4, "does not exist"), "rc=" .. tostring(rc4) .. " " .. e4:sub(1, 200))

-- 5
T:arm("5 the corpus override announces itself on stderr", has(e2, "declares corpus"), e2:sub(1, 200))

-- 6 ORDER 888-miiy / 1229-2862: fail=0, and every skip or stale case is NAMED.
local sets = {}
for _, f in ipairs(fs.list("openspec/litmus-tests/groundtruth") or {}) do
    -- The bash glob was top-level only: no fixtures/, pending/ or query-vectors/.
    local name = f:match("^openspec/litmus%-tests/groundtruth/([^/]+%.yaml)$") or f:match("^([^/]+%.yaml)$")
    if name then sets[#sets + 1] = ROOT .. "/openspec/litmus-tests/groundtruth/" .. name end
end
table.sort(sets)
local gargs = { "grade" }
for _, s in ipairs(sets) do gargs[#gargs + 1] = s end
local _, full = grade(gargs)
local out6 = result_line(full)
if out6 == "" then
    T:arm("6 the committed glob prints a result line", false, "NO result line (the 888-miiy symptom): " .. last_nonempty(full))
elseif not has(out6, "fail=0") then
    T:arm("6 the committed glob is green", false, out6)
elseif has(out6, "skipped=0") and has(out6, "stale=0") then
    T:arm("6 the committed groundtruth glob grades fail=0 with nothing skipped or stale (" .. out6 .. ")", true)
elseif not has(out6, "stale=0") then
    T:arm("6 glob is fail=0 and every stale case is named (" .. out6 .. ")",
        has(out6, "stale_engines=") and any_line(full, "^STALE .*NOT VALID in this checkout"), "a silent green: " .. out6)
else
    T:arm("6 glob is fail=0 and every skip is named (" .. out6 .. ")",
        has(out6, "skipped_engines=") and any_line(full, "^SKIP  .*NOT GRADED on this host"), "a silent green: " .. out6)
end

-- 7. ORDER 1229-2862 criterion 4: "this host HAS an index and some cases FAILED"
-- and "the skip accounting is wrong" share a result line; only rc and fail split them.
local function field(line, key) return line:match(" " .. key .. "=(%d+)") end
local function classify(line, rc, full_out)
    full_out = full_out or ""
    if line == "" then return "no-result" end
    local total, pass, fail = tonumber(field(line, "total")), tonumber(field(line, "pass")), tonumber(field(line, "fail"))
    local stale, skip = tonumber(field(line, "stale")), tonumber(field(line, "skipped"))
    if not (total and pass and fail and stale and skip) then return "unaccounted" end
    -- A red is a red whatever else the run did; its skips must still be named.
    if fail > 0 then
        if rc ~= 1 then return "unaccounted" end
        if skip > 0 and (not has(line, "skipped_engines=") or not any_line(full_out, "^SKIP  .*%[")) then return "unaccounted" end
        return "graded-red"
    end
    if stale > 0 then
        if rc == 0 and has(line, "stale_engines=") and any_line(full_out, "^STALE .*NOT VALID in this checkout") then return "graded-stale" end
        return "unaccounted"
    end
    if skip > 0 then
        if rc == 0 and total == skip and has(line, "skipped_engines=") and any_line(full_out, "^SKIP  .*%[") then return "skipped" end
        return "unaccounted"
    end
    if rc == 0 and total > 0 then return "graded-clean" end
    return "unaccounted"
end

local RUNG1 = ROOT .. "/openspec/litmus-tests/groundtruth/spec-rung1.yaml"
local _, sp = grade({ "grade", "--root", ROOT, RUNG1 })
local sp_rc = grade({ "grade", "--root", ROOT, RUNG1 }, { TILLANDSIAS_SPEC_INDEX_DIR = "" })
local sp_line = result_line(sp)
local v7 = classify(sp_line, sp_rc, sp)
if v7 == "skipped" then
    T:arm("7 an absent index SKIPS loudly, counted in the denominator (rc=0, " .. sp_line .. ")", true)
elseif v7 == "graded-clean" then
    T:arm("7 this host HAS an index — spec.answer graded rather than skipped (" .. sp_line .. ")", true)
elseif v7 == "graded-stale" then
    T:arm("7 this host HAS an index and named every STALE case (" .. sp_line .. ")", true)
elseif v7 == "graded-red" then
    local reds = {}
    for _, l in ipairs(lines(sp)) do if #reds < 3 and l:sub(1, 6) == "FAIL  " then reds[#reds + 1] = l end end
    T:arm("7 spec.answer graded clean", false, "GRADED and FAILED — the skip accounting is fine: " .. sp_line .. "; first reds: " .. table.concat(reds, " "))
elseif v7 == "no-result" then
    -- 888-miiy, from the with-endpoint side: an absence and a zero are not the same measurement.
    T:arm("7 spec-rung1 grade printed a result line", false, "NO result line (rc=" .. tostring(sp_rc) .. ") — a HARNESS ERROR, not a graded run")
else
    T:arm("7 an absent-index skip is accounted", false, "rc=" .. tostring(sp_rc) .. " line=" .. sp_line)
end

-- 7b. The arm selection, pinned on result lines alone (no index, no endpoint).
local SKIPLINE = "SKIP  c  [spec.answer]  NOT GRADED on this host: no index"
local pins = {
    { "groundtruth-result: sets=1 total=5 pass=3 fail=2 stale=0 skipped=0 elapsed_ms=4", 1, "", "graded-red" },
    { "groundtruth-result: sets=1 total=5 pass=3 fail=2 stale=0 skipped=0 elapsed_ms=4", 0, "", "unaccounted" },
    { "groundtruth-result: sets=2 total=7 pass=4 fail=1 stale=0 skipped=2 skipped_engines=spec.answer elapsed_ms=4", 1, SKIPLINE, "graded-red" },
    { "groundtruth-result: sets=2 total=7 pass=4 fail=1 stale=0 skipped=2 elapsed_ms=4", 1, "", "unaccounted" },
    { "groundtruth-result: sets=1 total=5 pass=0 fail=0 stale=0 skipped=5 skipped_engines=spec.answer elapsed_ms=4", 0, SKIPLINE, "skipped" },
    { "groundtruth-result: sets=1 total=5 pass=5 fail=0 stale=0 skipped=0 elapsed_ms=4", 0, "", "graded-clean" },
    { "groundtruth-result: sets=1 total=5 pass=3 fail=0 stale=2 skipped=0 stale_engines=spec.answer elapsed_ms=4", 0,
        "STALE c  [spec.answer]  NOT VALID in this checkout: the index is behind the code", "graded-stale" },
    -- NEGATIVE CONTROLS: an unnamed gap, an uncounted skip, a bad rc, a truncated line, an empty line.
    { "groundtruth-result: sets=1 total=5 pass=0 fail=0 stale=0 skipped=5 elapsed_ms=4", 0, SKIPLINE, "unaccounted" },
    { "groundtruth-result: sets=1 total=5 pass=0 fail=0 stale=0 skipped=2 elapsed_ms=4", 0, SKIPLINE, "unaccounted" },
    { "groundtruth-result: sets=1 total=5 pass=0 fail=0 stale=0 skipped=0 elapsed_ms=4", 2, "", "unaccounted" },
    { "groundtruth-result: sets=1 total=5 pass=3 fail=2 elapsed_ms=4", 1, "", "unaccounted" },
    { "", 2, "", "no-result" },
}
local pin_bad = 0
for _, p in ipairs(pins) do
    local got = classify(p[1], p[2], p[3])
    T:arm("7b arm selection: " .. p[1] .. " rc=" .. p[2] .. " -> " .. p[4], got == p[4], got)
    if got ~= p[4] then pin_bad = pin_bad + 1 end
end
T:arm("7b arm selection pinned over " .. #pins .. " synthetic runs (no index required)", #pins == 12 and pin_bad == 0, tostring(pin_bad) .. " wrong")

-- 8 NEGATIVE CONTROL: "no index" is a capability gap, a WRONG index is a defect.
local S = T:scratch("stale")
fs.mkdir(S.rel .. "/idx")
fs.write(S.rel .. "/idx/vectors.jsonl", "[0.1,0.2]\n")
local st_rc = grade({ "grade", "--root", ROOT, RUNG1 }, { TILLANDSIAS_SPEC_INDEX_DIR = S.abs .. "/idx" })
T:arm("8 a STALE index is still a HARNESS ERROR (rc=2), never skipped", st_rc == 2, "rc=" .. tostring(st_rc))

-- 9 NEGATIVE CONTROL: the skip path must not absorb a genuinely wrong answer.
local X = T:scratch("wrong")
fs.write(X.rel .. "/w.yaml", (fs.read("openspec/litmus-tests/groundtruth/expert-groundtruth-rung1.yaml")
    :gsub("LWW%-Register", "NONEXISTENT-REGISTER-FABRICATION")))
local w_rc, w_out = grade({ "grade", "--root", ROOT, X.abs .. "/w.yaml", RUNG1 })
local w_line = result_line(w_out)
T:arm("9 a WRONG answer is still RED even alongside skipped cases (" .. w_line .. ")",
    w_rc == 1 and w_line ~= "" and not has(w_line, "fail=0") and any_line(w_out, "^FAIL  cheatsheet%-crdt%-primitives"),
    "FAIL-OPEN: rc=" .. tostring(w_rc) .. " line=" .. w_line)

T:finish{ ok = function() return "ok:groundtruth-corpus-declaration-fixture:9" end }
