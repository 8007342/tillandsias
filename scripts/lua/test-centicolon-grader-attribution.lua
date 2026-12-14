-- @env PATH HOME
-- @trace order:1469-vhuk, order:1395-88tp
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
T:finish()
