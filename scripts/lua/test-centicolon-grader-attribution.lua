#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1469-vhuk, order:1395-88tp, order:2860-994d
--
-- test-centicolon-grader-attribution.lua — the CentiColon graders credit only what a green run
-- actually witnessed (1469-vhuk; the four counterexamples of
-- plan/issues/centicolon-transient-work-scope-research-2026-09-27.md, "Measured baseline and
-- evidence counterexamples", built as its recipe describes).
--
-- A scratch root: spec alpha with ONE requirement (aaaa0001) and TWO scenarios, one litmus file
-- bound under alpha whose one enforced step names aaaa0001 and only "Scenario a". The real
-- extractor, static grader and observed grader run as `tillandsias-plan predicate`, rooted there.
--
--   1 SIBLING      a green run of a step naming only scenario a credits a, NOT its sibling b
--   2 PROVENANCE   a pass with no spec / spec digest credits nothing: unmeasured-provenance
--   3 SUBJECT      a pass naming spec beta (and an unrelated implementation) credits nothing: wrong-subject
--   4 REGIME       Linux FAIL at 01:00Z then Windows PASS at 02:00Z: a stays failed, linux named
--   N CONTROL      green with full provenance on both regimes still credits a
--   (2860-994d, the REAL runner writes the records for 5-8)
--   5 SKIPPED      a file passing with one skipped step does not credit the skipped step's scenario
--   6 ADVISORY     an advisory step's scenario is not credited, and the record says advisory, not pass
--   7, 8 CONTROL   the step that passed beside the skip / the advisory still credits its scenario
--   9 LEGACY       a pass record naming no passed steps (an older producer) credits nothing
--
-- PRE-FIX RESULT (trunk 15c6d44e5): arms 1-4 FAIL, satisfied=2/2 R=0 in each, as the research doc
-- measured; setup and N pass.
--
-- Usage: tillandsias-plan script run scripts/lua/test-centicolon-grader-attribution.lua
-- Verdict: ok:centicolon-grader-attribution:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("centicolon-grader-attribution")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:skip("no-plan-binary") end
local caps = T:run{ PLAN, "capabilities" }
if not text.contains("\n" .. (caps.stdout or ""), "\npredicate\n") then T:skip("plan-binary-lacks-predicate-verb") end
local L = "lit" .. "mus:" -- COMPOSED: this name claims no pin (721-77yu)

local D = T:scratch()
fs.mkdir(D.rel .. "/openspec/specs/alpha"); fs.mkdir(D.rel .. "/openspec/litmus-tests"); fs.mkdir(D.rel .. "/out")
fs.mkdir(D.rel .. "/scripts/lua")
for _, s in ipairs{ "centicolon-extract", "centicolon-grade-static", "centicolon-grade-observed" } do
    fs.write(D.rel .. "/scripts/lua/" .. s .. ".lua", fs.read(ROOT .. "/scripts/lua/" .. s .. ".lua"))
end
fs.write(D.rel .. "/openspec/specs/alpha/spec.md", "status: active\n\n### Requirement: Req one\n<!-- req-id: aaaa0001 -->\n\n"
    .. "#### Scenario: Scenario a\n\n#### Scenario: Scenario b\n\n")
fs.write(D.rel .. "/openspec/litmus-bindings.yaml", "version: '1.0'\nspecs:\n- spec_id: alpha\n  status: active\n  litmus_tests:\n  - " .. L .. "one\n")
fs.write(D.rel .. "/openspec/litmus-tests/unbound-grandfathered.txt", "")
local LIT = "openspec/litmus-tests/litmus-one.yaml"
fs.write(D.rel .. "/" .. LIT, "name: " .. L .. "one\nspec: alpha\nphase: pre-build\nsize: instant\ncritical_path:\n"
    .. '  - step: "the step"\n    requirement: aaaa0001\n    scenario: "Scenario a"\n    command: "true"\n    assert_exit: 0\n')

local function pred(name, class, arg)
    local r = proc.run{ argv = { PLAN, "predicate", "scripts/lua/" .. name .. ".lua", "--class", class, "--arg", arg },
        cwd = D.abs, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 120000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_REPO_ROOT = D.abs } }
    local err = ((r.stderr or "") .. "\n" .. (r.stdout or "")):gsub("\r", ""):gsub("%[lua%-predicate%] ", "")
    return err:match(name:gsub("%-", "%%-") .. ":(%b{})"), err
end
local ext, e1 = pred("centicolon-extract", "cacheable", "alpha")
if not ext then T:refuse("extractor-did-not-run", e1:sub(1, 400)) end
fs.write(D.rel .. "/out/obligations.json", ext)
local st, e2 = pred("centicolon-grade-static", "cacheable", "out/obligations.json|" .. LIT)
if not st then T:refuse("static-grader-did-not-run", e2:sub(1, 400)) end
fs.write(D.rel .. "/out/static.json", st)

-- The two obligations, by scenario title, so no arm depends on the id hash.
local ids = {}
for _, o in ipairs(json.parse(ext).obligations or {}) do
    if o.req_id == "aaaa0001" then ids[o.title] = o.id end
end
local A_ID, B_ID = ids["Scenario a"], ids["Scenario b"]
T:arm("setup: the extractor emits both scenarios of aaaa0001", A_ID ~= nil and B_ID ~= nil and A_ID ~= B_ID, ext:sub(1, 300))

local DL = hash.sha256(fs.read(D.rel .. "/" .. LIT))
local DS = json.parse(ext).obligations[1].spec_digest
local T1, T2 = "2026-09-27T01:00:00Z", "2026-09-27T02:00:00Z"
local function rec(f)
    local r = { ts = f.ts or T1, host = f.regime or "linux", step = L .. "one", phase = "pre-build", status = f.status or "pass",
        digest = DL, regime = f.regime or "linux" }
    if not f.bare then r.spec = f.spec or "alpha"; r.spec_digest = f.spec_digest or DS end
    if f.impl then r.impl = f.impl end
    if not f.legacy then r.passed_steps = f.passed or { "the step" } end
    return json.encode(r) .. "\n"
end
local function observe(log)
    fs.write(D.rel .. "/out/results.jsonl", log)
    local g, err = pred("centicolon-grade-observed", "observing", "out/static.json|out/results.jsonl")
    local by = {}
    if g then for _, o in ipairs(json.parse(g).obligations or {}) do by[o.id] = o end end
    return by, (g and json.parse(g) or {}), err:sub(1, 600)
end
local function sr(o) return o and (o.state .. "/" .. tostring(o.reason)) or "absent" end

local by, g, why = observe(rec{})
T:arm("1 SIBLING: a step naming only scenario a credits a and NOT b",
    sr(by[A_ID]) == "positively_tested/green" and by[B_ID] ~= nil and by[B_ID].state ~= "positively_tested",
    "a=" .. sr(by[A_ID]) .. " b=" .. sr(by[B_ID]) .. " " .. why)

by, g, why = observe(rec{ bare = true })
T:arm("2 PROVENANCE: a pass with no spec or spec digest credits nothing and says unmeasured-provenance",
    (g.satisfied == 0) and sr(by[A_ID]) == "traced/unmeasured-provenance",
    "satisfied=" .. tostring(g.satisfied) .. " a=" .. sr(by[A_ID]) .. " " .. why)

by, g, why = observe(rec{ spec = "beta", spec_digest = ("b"):rep(64), impl = "unrelated-0000" })
T:arm("3 SUBJECT: a pass naming spec beta and an unrelated implementation credits nothing: wrong-subject",
    (g.satisfied == 0) and sr(by[A_ID]) == "traced/wrong-subject",
    "satisfied=" .. tostring(g.satisfied) .. " a=" .. sr(by[A_ID]) .. " " .. why)

by, g, why = observe(rec{ status = "fail", regime = "linux", ts = T1 } .. rec{ status = "pass", regime = "windows", ts = T2 })
T:arm("4 REGIME: a later Windows pass does not mask a Linux fail; a stays failed and names linux",
    (g.satisfied == 0) and sr(by[A_ID]) == "traced/failed" and by[A_ID].regime == "linux",
    "satisfied=" .. tostring(g.satisfied) .. " a=" .. sr(by[A_ID]) .. " regime=" .. tostring(by[A_ID] and by[A_ID].regime) .. " " .. why)

by, g, why = observe(rec{ regime = "linux", ts = T1 } .. rec{ regime = "windows", ts = T2 })
T:arm("N CONTROL: full provenance, green on every regime, still credits scenario a",
    sr(by[A_ID]) == "positively_tested/green",
    "satisfied=" .. tostring(g.satisfied) .. "/" .. tostring(g.denominator) .. " a=" .. sr(by[A_ID]) .. " " .. why)

-- 5-8 (2860-994d): the REAL runner writes the record, then the grader reads it. Two more litmus
-- files bound under alpha, each with one asserting step naming scenario a and one step naming
-- scenario b that does not assert: in `two` it prints a named skip, in `three` a declared
-- advisory. The runner runs from a copy of scripts/ rooted in the scratch, so the spec digest it
-- records is the scratch spec's own and no provenance is grafted.
-- PRE-FIX RESULT (trunk 368607ea8): arms 5 and 6 FAIL, b credited by its file's pass (two) and
-- by its file's advisory-mapped-to-pass (three); 7 and 8 pass.
local SH = fixture.posix_shell()
T:must{ "cp", "-R", ROOT .. "/scripts/.", D.abs .. "/scripts/" }
local function litfile(name, b_cmd)
    return "name: " .. L .. name .. "\nspec: alpha\nphase: pre-build\nsize: instant\ncritical_path:\n"
        .. '  - step: "asserts a"\n    requirement: aaaa0001\n    scenario: "Scenario a"\n    command: "echo held"\n    assert_exit: 0\n'
        .. '  - step: "does not assert b"\n    requirement: aaaa0001\n    scenario: "Scenario b"\n    command: ' .. json.encode(b_cmd) .. "\n    assert_exit: 0\n"
end
local LIT2, LIT3 = "openspec/litmus-tests/litmus-two.yaml", "openspec/litmus-tests/litmus-three.yaml"
fs.write(D.rel .. "/" .. LIT2, litfile("two", "echo skip:fixture-question-not-asked"))
fs.write(D.rel .. "/" .. LIT3, litfile("three", "echo advisory:fixture-note"))
fs.write(D.rel .. "/openspec/litmus-bindings.yaml", "version: '1.0'\nspecs:\n- spec_id: alpha\n  status: active\n  litmus_tests:\n  - "
    .. L .. "one\n  - " .. L .. "two\n  - " .. L .. "three\n")
st, e2 = pred("centicolon-grade-static", "cacheable", "out/obligations.json|" .. LIT .. "," .. LIT2 .. "," .. LIT3)
if not st then T:refuse("static-grader-did-not-run-over-three-files", e2:sub(1, 400)) end
fs.write(D.rel .. "/out/static.json", st)

local function runner(only)
    fs.write(D.rel .. "/openspec/litmus-bindings.yaml", "version: '1.0'\nspecs:\n- spec_id: alpha\n  status: active\n  litmus_tests:\n  - " .. L .. only .. "\n")
    local r = T:run{ SH, D.abs .. "/scripts/run-litmus-test.sh", "alpha", "--phase", "pre-build", "--size", "instant", "--compact",
        cwd = D.abs, timeout_ms = 120000, env_unset = { "TILLANDSIAS_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_TIMING_LOG = D.abs .. "/out/timing-" .. only .. ".jsonl" } }
    local o = (((r.stdout or "") .. (r.stderr or "")):gsub("\27%[[0-9;]*m", ""))
    local lp = D.rel .. "/out/timing-" .. only .. ".jsonl"
    local log = fs.exists(lp) and fs.read(lp) or ""
    local recj
    for line in (log .. "\n"):gmatch("([^\n]*)\n") do
        local ok, j = pcall(json.parse, line)
        if ok and type(j) == "table" and j.step == L .. only then recj = j end
    end
    return recj, log, o
end
local r2, log2, o2 = runner("two")
local r3, log3, o3 = runner("three")
T:arm("premise: the real runner wrote one record per file, naming the scratch spec with its digest and its passed_steps (a runner that fell back to a plan binary older than 2860-994d drops the field)",
    r2 ~= nil and r3 ~= nil and r2.spec == "alpha" and r2.spec_digest == DS and r3.spec_digest == DS
        and type(r2.passed_steps) == "table" and type(r3.passed_steps) == "table",
    "two=" .. tostring(log2):sub(1, 300) .. " three=" .. tostring(log3):sub(1, 300) .. " runner=" .. o3:sub(-600))

by, g, why = observe(log2)
T:arm("5 SKIPPED STEP: the file's other step passed, and the skipped step's scenario b is NOT positively_tested",
    by[B_ID] ~= nil and by[B_ID].state ~= "positively_tested",
    "b=" .. sr(by[B_ID]) .. " status=" .. tostring(r2 and r2.status) .. " " .. why)
T:arm("7 CONTROL: the step that passed beside the skip still credits scenario a",
    sr(by[A_ID]) == "positively_tested/green", "a=" .. sr(by[A_ID]) .. " " .. why)

by, g, why = observe(log3)
T:arm("6 ADVISORY STEP: an advisory step's scenario b is NOT positively_tested",
    by[B_ID] ~= nil and by[B_ID].state ~= "positively_tested" and r3 and r3.status == "advisory",
    "b=" .. sr(by[B_ID]) .. " status=" .. tostring(r3 and r3.status) .. " " .. why)
T:arm("8 CONTROL: the step that passed beside the advisory still credits scenario a",
    sr(by[A_ID]) == "positively_tested/green", "a=" .. sr(by[A_ID]) .. " " .. why)

by, g, why = observe(rec{ legacy = true })
T:arm("9 LEGACY: a pass record from a producer that names no passed steps credits nothing: unmeasured-steps",
    (g.satisfied == 0) and sr(by[A_ID]) == "traced/unmeasured-steps",
    "satisfied=" .. tostring(g.satisfied) .. " a=" .. sr(by[A_ID]) .. " " .. why)
T:finish()
