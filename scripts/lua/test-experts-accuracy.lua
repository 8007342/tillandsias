#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2685-8mn5
-- @env PATH HOME
-- inputs: scripts/lua/check-experts-accuracy.lua lib/lua/common/
--
-- test-experts-accuracy.lua — hermetic fixture for scripts/lua/check-experts-accuracy.lua,
-- graded from RECORDED experts-retrieve objects (no endpoint).
--
--   1 a hit at rank 1 and a declined absent item pass, naming the embedder
--   2 NEGATIVE the expected file ranked below a not_above path is a miss -> red
--   3 NEGATIVE the expected file past top_k is a miss -> red
--   4 NEGATIVE an absent item above the refusal floor is a false-accept -> red
--   5 a min_recall baseline below 1 tolerates one miss
--   6 NEGATIVE no embedder, and no endpoint with no recording, are typed refusals
--   7 MUTANT a grader that ignores not_above passes arm 2
--   8 CORPUS EXPERTS_ACCURACY_CORPUS grades one corpus; an unknown one could-not-run
--   9 SKIP with no endpoint and no recording, EXPERTS_ACCURACY_SKIP_OK=1 is a
--       named skip (exit 0); without it, arm 6's could-not-run stands
--  10 RECALL the per-corpus recall@1/@3 line is printed on every graded run
--  11 MUTANT a grader whose skip ignores the opt-in skips arm 6's case
--
-- Verdict: ok:experts-accuracy-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("experts-accuracy-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local SUBJECT = "scripts/lua/check-experts-accuracy.lua"
local PROV = { author = "fx", date = "2026-12-08T00:00:00Z", why = "fixture" }

local QR = { id = "qr", band = "present", corpus = "qr-project", question = "What does the QR dialog encode?",
    expect = { top_k = 1, path = "about-qr.txt", not_above = { "sheets/" } }, provenance = PROV }
local GONE = { id = "gone", band = "absent", corpus = "qr-project", question = "What is the capital of Peru?", provenance = PROV }

local function hits(...) local r = {} for i, p in ipairs({ ... }) do r[i] = { path = p, score = 0.9 - i / 10 } end return r end
local function case(items, recorded, conf)
    local d = T:scratch()
    fs.mkdir(d.rel .. "/gt/corpora/qr-project"); fs.mkdir(d.rel .. "/rec")
    fs.write(d.rel .. "/gt/corpora/qr-project/corpus.json", json.encode(conf or { embedder = "fx-embed" }))
    local lines = {}
    for _, it in ipairs(items) do lines[#lines + 1] = json.encode(it) end
    fs.write(d.rel .. "/gt/items-qr-project.jsonl", table.concat(lines, "\n") .. "\n")
    for id, obj in pairs(recorded) do fs.write(d.rel .. "/rec/" .. id .. ".json", json.encode(obj)) end
    return d
end
local function run(d, opts)
    opts = opts or {}
    local e = { EXPERTS_ACCURACY_DIR = d.abs .. "/gt" }
    for k, v in pairs(opts.env or {}) do e[k] = v end
    if not opts.live then e.EXPERTS_ACCURACY_RESULTS = d.abs .. "/rec" end
    local r = T:run{ PLAN, "script", "run", opts.subject or SUBJECT, env_unset = { "TILLANDSIAS_*", "EXPERTS_*" },
        env = e, timeout_ms = 30000 }
    local ls = text.lines(text.trim(r.stdout or ""))
    return ls[#ls] or "", r.code, r.stdout or ""
end
local DECLINED = { confidence = "supported", results = hits("sheets/peru.md"), coverage = { above_refusal_floor = false } }
local ACCEPTED = { confidence = "supported", results = hits("sheets/peru.md"), coverage = { above_refusal_floor = true } }

-- 1
local v, c, out = run(case({ QR, GONE }, { qr = { results = hits("about-qr.txt", "sheets/qr.md") }, gone = DECLINED }))
T:arm("1 a hit and a declined absent item pass, naming the embedder",
    c == 0 and v == "ok:experts-accuracy:qr-project@fx-embed:recall@k=1.00:false-accept=0.00"
        and text.contains(out, "hit: qr rank=1") and text.contains(out, "declined: gone"), v)

-- 2
local qr2 = { id = "qr", band = "present", corpus = "qr-project", question = QR.question,
    expect = { top_k = 2, path = "about-qr.txt", not_above = { "sheets/" } }, provenance = PROV }
local BELOW = case({ qr2 }, { qr = { results = hits("sheets/qr.md", "about-qr.txt") } })
v, c, out = run(BELOW)
T:arm("2 NEGATIVE the project doc ranked below a cheatsheet is a miss and red",
    c == 1 and v == "violation:experts-accuracy:qr-project@fx-embed:recall@k=0.00<min=1.00"
        and text.contains(out, "miss: qr ranked-below:sheets/qr.md"), v)

-- 3
v, c, out = run(case({ QR }, { qr = { results = hits("docs/x.md", "about-qr.txt") } }))
T:arm("3 NEGATIVE past top_k is a miss", c == 1 and text.contains(out, "miss: qr rank=2>top_k=1"), v)

-- 4
v, c, out = run(case({ QR, GONE }, { qr = { results = hits("about-qr.txt") }, gone = ACCEPTED }))
T:arm("4 NEGATIVE an absent item above the floor is a false-accept and red",
    c == 1 and v == "violation:experts-accuracy:qr-project@fx-embed:false-accept=1.00>max=0.00"
        and text.contains(out, "false-accept: gone"), v)

-- 5
local other = { id = "two", band = "present", corpus = "qr-project", question = "q2",
    expect = { top_k = 1, path = "a.md" }, provenance = PROV }
v, c = run(case({ QR, other }, { qr = { results = hits("about-qr.txt") }, two = { results = hits("b.md") } },
    { embedder = "fx-embed", min_recall = 0.5 }))
T:arm("5 a min_recall baseline of 0.5 tolerates one miss in two",
    c == 0 and v == "ok:experts-accuracy:qr-project@fx-embed:recall@k=0.50:false-accept=0.00", v)

-- 6
local v1, c1 = run(case({ QR }, { qr = { results = hits("about-qr.txt") } }, { min_recall = 1 }))
local v2, c2 = run(case({ QR }, {}), { live = true })
T:arm("6 NEGATIVE no embedder refuses; no endpoint and no recording could-not-run",
    c1 == 3 and v1 == "refused:experts-accuracy:no-embedder:qr-project"
        and c2 == 2 and v2 == "could-not-run:experts-accuracy:no-embed-endpoint", v1 .. " | " .. v2)

-- 7
local src = fs.read(SUBJECT) or ""
local mut = src:gsub('for _, na in ipairs%(it%.expect%.not_above or {}%) do', "for _, na in ipairs({}) do", 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/check.lua", mut)
v, c = run(BELOW, { subject = M.rel .. "/check.lua" })
T:arm("7 MUTANT a grader ignoring not_above passes arm 2's case",
    mut ~= src and c == 0 and v:find("^ok:experts%-accuracy:qr%-project@fx%-embed:recall@k=1%.00") ~= nil, v)

-- 8
local d8 = case({ QR }, { qr = { results = hits("about-qr.txt") } })
fs.mkdir(d8.rel .. "/gt/corpora/other")
fs.write(d8.rel .. "/gt/corpora/other/corpus.json", json.encode({ embedder = "fx-embed" }))
fs.write(d8.rel .. "/gt/items-other.jsonl", json.encode({ id = "o1", band = "present", corpus = "other", question = "q",
    expect = { top_k = 1, path = "nowhere.md" }, provenance = PROV }) .. "\n")
fs.write(d8.rel .. "/rec/o1.json", json.encode({ results = hits("elsewhere.md") }))
local va, ca = run(d8)
local vb, cb = run(d8, { env = { EXPERTS_ACCURACY_CORPUS = "qr-project" } })
local vc, cc = run(d8, { env = { EXPERTS_ACCURACY_CORPUS = "no-such" } })
T:arm("8 CORPUS one corpus is graded alone; an unknown one could-not-run",
    ca == 1 and cb == 0 and vb == "ok:experts-accuracy:qr-project@fx-embed:recall@k=1.00:false-accept=0.00"
        and cc == 2 and vc == "could-not-run:experts-accuracy:no-corpus:no-such", va .. " | " .. vb .. " | " .. vc)

-- 9
v, c = run(case({ QR }, {}), { live = true, env = { EXPERTS_ACCURACY_SKIP_OK = "1" } })
T:arm("9 SKIP the opt-in turns no-endpoint into a named skip", c == 0 and v == "skip:experts-accuracy:no-embed-endpoint", v)

-- 10
v, c, out = run(case({ QR }, { qr = { results = hits("about-qr.txt") } }))
T:arm("10 RECALL the recall@1/@3 line is printed",
    c == 0 and text.contains(out, "recall: corpus=qr-project embedder=fx-embed lexical=on n=1 at1=1/1 at3=1/1"), out)

-- 11
local mut2 = src:gsub('if env%.get%("EXPERTS_ACCURACY_SKIP_OK"%) == "1" then', "if true then", 1)
local M2 = T:scratch("mutant-skip")
fs.write(M2.rel .. "/check.lua", mut2)
v, c = run(case({ QR }, {}), { live = true, subject = M2.rel .. "/check.lua" })
T:arm("11 MUTANT a skip that ignores the opt-in fails arm 6's could-not-run", mut2 ~= src and c == 0, v)

T:finish()
