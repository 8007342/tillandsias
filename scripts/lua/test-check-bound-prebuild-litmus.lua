-- @trace order:2723-zfsa, spec:ci-release
-- inputs: scripts/lua/check-bound-prebuild-litmus.lua scripts/litmus-covering-specs.sh openspec/litmus-tests/ openspec/litmus-bindings.yaml
--
-- test-check-bound-prebuild-litmus.lua — the selection the land queue runs
-- after a green gate (2723-zfsa), in list mode so no litmus runs here.
--
--   1 HISTORY   for #2161's merge (557a44917, pinned) the selection names
--               litmus:plan-only-push-lane-shape, the test that went red at the
--               v56.12.9.1 cut, and only pre-build tests
--   2 EMPTY     base == head selects nothing and answers ok:...:0 ran
--   3 NO BASE   no base ref is could-not-run, never an ok
--
-- Verdict: ok:check-bound-prebuild-litmus:<n> arms | violation:check-bound-prebuild-litmus:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("check-bound-prebuild-litmus")
local PLAN = fixture.plan_binary()
local D = "scripts/lua/check-bound-prebuild-litmus.lua"

local function run(args, list)
    local argv = { PLAN, "script", "run", D, "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    argv.timeout_ms = 180000; argv.refusal_ok = true
    if list then argv.env = { TILLANDSIAS_BOUND_LITMUS_LIST = "1" } end
    local r = T:run(argv)
    return r.code, r.stdout or ""
end

local MERGE = "557a4491790cd6292bca44b2e0aa6a9d9a181e05"
local have = proc.run({ argv = { "git", "cat-file", "-e", MERGE .. "^{commit}" } })
if not have.ok then
    T:arm("1 HISTORY the pinned merge is reachable", false, MERGE .. " is not in this clone")
else
    local c1, o1 = run({ MERGE .. "^1", MERGE }, true)
    local nonpre = {}
    for _, l in ipairs(text.lines(o1)) do
        local t = l:match("\t(litmus:%S+)$")
        if t then
            local y = fs.read("openspec/litmus-tests/litmus-" .. t:gsub("^litmus:", "") .. ".yaml") or ""
            if not y:find("\nphase:%s*pre%-build") then nonpre[#nonpre + 1] = t end
        end
    end
    T:arm("1 HISTORY #2161's merge selects litmus:plan-only-push-lane-shape, pre-build tests only",
        c1 == 0 and o1:find("\tlitmus:plan-only-push-lane-shape\n", 1, true) ~= nil and #nonpre == 0,
        "rc=" .. tostring(c1) .. " non-pre-build=" .. table.concat(nonpre, ",") .. " " .. o1)
end

local c2, o2 = run({ "HEAD", "HEAD" }, false)
T:arm("2 EMPTY base == head runs nothing and answers ok:bound-prebuild-litmus:0 ran",
    c2 == 0 and o2:find("ok:bound-prebuild-litmus:0 ran", 1, true) ~= nil, "rc=" .. tostring(c2) .. " " .. o2)

local c3, o3 = run({}, false)
T:arm("3 NO BASE no base ref is could-not-run, never ok",
    c3 ~= 0 and o3:find("could-not-run:bound-prebuild-litmus", 1, true) ~= nil and not o3:find("\nok:", 1, true),
    "rc=" .. tostring(c3) .. " " .. o3)

-- 4-7 judge the CLASSIFICATION with a stub runner (TILLANDSIAS_BOUND_LITMUS_RUNNER)
-- over #2161's real selection. The stub reads TILLANDSIAS_STUB_MODE; a cwd under
-- bound-litmus-base- is the decider's base worktree.
local S = T:scratch("bl")
local STUB = S.abs .. "/runner.sh"
fs.write(S.rel .. "/runner.sh", table.concat({
    'pass() { echo "Test Verdicts: passed=1 advisory=0 skipped=0 not-run=0 failed=0"; exit 0; }',
    'fail() { echo "  [FAIL] expected=ok got=no"; echo "Test Verdicts: passed=0 advisory=0 skipped=0 not-run=0 failed=1"; exit 1; }',
    'case "$TILLANDSIAS_STUB_MODE" in',
    '  newred) case "$PWD" in *bound-litmus-base-*) pass ;; *) fail ;; esac ;;',
    '  trunkred) fail ;;',
    '  envfail) echo "  [ENV-FAIL] node is not on PATH"; echo "Test Verdicts: passed=0 advisory=0 skipped=0 not-run=0 failed=1"; exit 1 ;;',
    '  *) pass ;;',
    'esac',
}, "\n") .. "\n")
local function stubbed(mode, budget)
    local argv = { PLAN, "script", "run", D, "--", MERGE .. "^1", MERGE }
    argv.timeout_ms = 300000; argv.refusal_ok = true
    argv.env = { TILLANDSIAS_BOUND_LITMUS_RUNNER = STUB, TILLANDSIAS_STUB_MODE = mode, TILLANDSIAS_BOUND_LITMUS_BUDGET_S = budget or "600" }
    local r = T:run(argv)
    return r.code, r.stdout or ""
end
if have.ok then
    local c4, o4 = stubbed("newred")
    T:arm("4 NEW RED red here and green at base is a violation naming the tests",
        c4 ~= 0 and o4:find("violation:bound%-prebuild%-litmus:%d+%-red:[^\n]*litmus:plan%-only%-push%-lane%-shape") ~= nil, "rc=" .. tostring(c4) .. " " .. o4)
    local c5, o5 = stubbed("trunkred")
    T:arm("5 TRUNK RED red at base too is skip:...:trunk-red and never a violation",
        c5 == 0 and o5:find("skip:bound-prebuild-litmus:trunk-red:", 1, true) ~= nil and not o5:find("violation:", 1, true), o5)
    local c6, o6 = stubbed("envfail")
    T:arm("6 COULD NOT RUN an [ENV-FAIL] is skip:...:could-not-run and never a violation",
        c6 == 0 and o6:find("skip:bound-prebuild-litmus:could-not-run:", 1, true) ~= nil and not o6:find("violation:", 1, true), o6)
    local c7, o7 = stubbed("pass", "1")
    T:arm("7 BUDGET an exhausted budget is could-not-run:...:litmus-budget with the count line, never a violation",
        c7 ~= 0 and o7:find("could-not-run:bound-prebuild-litmus:litmus-budget:", 1, true) ~= nil
        and o7:find("bound-litmus: selected=", 1, true) ~= nil and not o7:find("violation:", 1, true), o7)
end

T:finish()
