#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2723-zfsa, order:2725-mghs, order:2786-xc26, spec:ci-release
-- inputs: scripts/lua/check-bound-prebuild-litmus.lua scripts/plan-binary-probe.sh scripts/lua/litmus-covering-specs.lua openspec/litmus-tests/ openspec/litmus-bindings.yaml
--
-- test-check-bound-prebuild-litmus.lua — the selection the land queue runs
-- after a green gate (2723-zfsa), in list mode so no litmus runs here.
--
--   1 HISTORY   for #2161's merge (557a44917, pinned) the selection names
--               litmus:plan-only-push-lane-shape, the test that went red at the
--               v56.12.9.1 cut, and only pre-build tests
--   2 EMPTY     base == head selects nothing and answers ok:...:0 ran
--   3 NO BASE   no base ref is could-not-run, never an ok
--   4-7         classification with a stub runner (new red, trunk red, env-fail, budget)
--   8 CACHED    a second run on identical bound inputs runs nothing, names them cached
--   9 RED       a red is never cached: it re-runs and is still a violation
--  10 CHANGED   one changed byte in a test's yaml re-runs that test (negative control)
--  11 UNNAMED   a change only to a file that binds a test without its yaml naming it
--               re-runs that test (stub covering map; macuahuitl's #2183 review)
--  12 SKIPPED   a test that held no property (skipped or could-not-run only) is
--               could-not-run, never green, never cached (2730-zzzk)
--  13-16       the launcher (2786-xc26): a comment-only launcher change drops its
--               command-only matches; launcher plus another input still selects;
--               a behaviour change selects all; a mutant without the proof is caught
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
    '[ -n "$TILLANDSIAS_STUB_COUNT" ] && echo "$3" >> "$TILLANDSIAS_STUB_COUNT"',
    'case "$TILLANDSIAS_STUB_MODE" in',
    '  newred) case "$PWD" in *bound-litmus-base-*) pass ;; *) fail ;; esac ;;',
    '  trunkred) fail ;;',
    '  skiponly) echo "Could-Not-Run: $3 could-not-run:x:no-tool"; echo "Test Verdicts: passed=0 advisory=0 skipped=1 not-run=0 failed=0"; exit 0 ;;',
    '  envfail) echo "  [ENV-FAIL] node is not on PATH"; echo "Test Verdicts: passed=0 advisory=0 skipped=0 not-run=0 failed=1"; exit 1 ;;',
    '  *) pass ;;',
    'esac',
}, "\n") .. "\n")
local function stubbed(mode, budget, cache, head, count)
    local argv = { PLAN, "script", "run", D, "--", MERGE .. "^1", head or MERGE }
    argv.timeout_ms = 300000; argv.refusal_ok = true
    argv.env = { TILLANDSIAS_BOUND_LITMUS_RUNNER = STUB, TILLANDSIAS_STUB_MODE = mode, TILLANDSIAS_BOUND_LITMUS_BUDGET_S = budget or "600",
        TILLANDSIAS_BOUND_LITMUS_CACHE_DIR = S.abs .. "/" .. (cache or ("cache-" .. mode)), TILLANDSIAS_STUB_COUNT = count or (S.abs .. "/count-none") }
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

    -- 8-10: the verdict cache (2725-mghs). The stub appends each test it runs
    -- to a count file, so "ran" is measured, not read back from the decider.
    local function count(p)
        local b = fs.exists(p) and text.trim(fs.read(p) or "") or ""
        return b == "" and 0 or #text.lines(b), b
    end
    local CNT8 = S.rel .. "/count8"
    local c8a, o8a = stubbed("pass", nil, "cache8", nil, S.abs .. "/count8")
    local n8a = count(CNT8)
    local c8b, o8b = stubbed("pass", nil, "cache8", nil, S.abs .. "/count8")
    local n8b = count(CNT8)
    T:arm("8 CACHED a second run on byte-identical inputs runs nothing and names every test cached",
        c8a == 0 and c8b == 0 and n8a > 0 and n8b == n8a
        and o8b:find("skip:bound%-prebuild%-litmus:cached:[^\n]*litmus:plan%-only%-push%-lane%-shape") ~= nil
        and o8b:find("bound-litmus: selected=" .. n8a .. " ran=0 cached=" .. n8a, 1, true) ~= nil,
        "runs " .. n8a .. "->" .. n8b .. " " .. o8b)

    local CNT9 = S.rel .. "/count9"
    stubbed("newred", nil, "cache9", nil, S.abs .. "/count9")
    local n9a = count(CNT9)
    local c9, o9 = stubbed("newred", nil, "cache9", nil, S.abs .. "/count9")
    local n9b = count(CNT9)
    T:arm("9 RED NOT CACHED a red re-runs on identical inputs and is still a violation",
        c9 ~= 0 and n9b > n9a and o9:find("violation:bound-prebuild-litmus:", 1, true) ~= nil
        and not o9:find("skip:bound-prebuild-litmus:cached:", 1, true), "runs " .. n9a .. "->" .. n9b .. " " .. o9)

    -- 10: a commit on MERGE whose only change is one byte in the test's own yaml
    -- (plumbing into a private index; no ref moves).
    local Y = "openspec/litmus-tests/litmus-plan-only-push-lane-shape.yaml"
    local IDX = S.abs .. "/index10"
    -- a fixed identity: a litmus run scrubs HOME, so commit-tree has none
    local genv = { GIT_INDEX_FILE = IDX, GIT_AUTHOR_NAME = "fixture", GIT_AUTHOR_EMAIL = "fixture@invalid",
        GIT_COMMITTER_NAME = "fixture", GIT_COMMITTER_EMAIL = "fixture@invalid" }
    local function g(argv, stdin) return proc.run({ argv = argv, env = genv, stdin = stdin, timeout_ms = 60000 }) end
    local show = g({ "git", "show", MERGE .. ":" .. Y })
    local rt = g({ "git", "read-tree", MERGE })
    local blob = text.trim(g({ "git", "hash-object", "-w", "--stdin" }, (show.stdout or "") .. "# 2725-mghs input change\n").stdout or "")
    local ui = g({ "git", "update-index", "--cacheinfo", "100644," .. blob .. "," .. Y })
    local tree = text.trim(g({ "git", "write-tree" }).stdout or "")
    local NEW = text.trim(g({ "git", "commit-tree", tree, "-p", MERGE, "-m", "2725-mghs fixture: one changed bound input" }).stdout or "")
    if not (show.ok and rt.ok and ui.ok and #NEW == 40) then
        T:arm("10 CHANGED INPUT the fixture commit was built", false, "show/read-tree/update-index/commit-tree failed: " .. NEW .. " " .. text.trim(g({ "git", "commit-tree", tree, "-p", MERGE, "-m", "x" }).stderr or ""))
    else
        local CNT10 = S.rel .. "/count10"
        local c10, o10 = stubbed("pass", nil, "cache8", NEW, S.abs .. "/count10")
        local _, ran10 = count(CNT10)
        T:arm("10 CHANGED INPUT a changed byte in a test's bound input re-runs that test (negative control)",
            c10 == 0 and ran10:find("litmus:plan-only-push-lane-shape", 1, true) ~= nil
            and not (o10:match("skip:bound%-prebuild%-litmus:cached:([^\n]*)") or ""):find("plan-only-push-lane-shape", 1, true),
            "ran=" .. ran10 .. " " .. o10)
    end

    -- 11: a file that BINDS a test without its yaml naming it (macuahuitl's
    -- review of #2183). A stub covering map binds README.md to the test; two
    -- commits on MERGE differ only in README.md. Without the selecting path in
    -- the key the second is a cache hit and a breaking change lands green.
    local COV = S.abs .. "/covering.lua"
    fs.write(S.rel .. "/covering.lua", table.concat({
        'for _, p in ipairs(arg) do out.line(p .. "\\tspec:methodology-accountability\\ttest:litmus:plan-only-push-lane-shape\\tmatch:declared\\tbinding:bound") end',
        'verdict.emit("ok:litmus-coverage:stub", 0)',
    }, "\n") .. "\n")
    local R = "README.md"
    local function readme_commit(tag)
        g({ "git", "read-tree", MERGE })
        local b = text.trim(g({ "git", "hash-object", "-w", "--stdin" }, (g({ "git", "show", MERGE .. ":" .. R }).stdout or "") .. tag .. "\n").stdout or "")
        g({ "git", "update-index", "--cacheinfo", "100644," .. b .. "," .. R })
        local t = text.trim(g({ "git", "write-tree" }).stdout or "")
        return text.trim(g({ "git", "commit-tree", t, "-p", MERGE, "-m", "2725-mghs fixture: " .. tag }).stdout or "")
    end
    local yaml11 = g({ "git", "show", MERGE .. ":" .. Y }).stdout or ""
    local A, B = readme_commit("<!-- 2725-mghs a -->"), readme_commit("<!-- 2725-mghs b -->")
    local function cov_run(head11, cnt)
        local r = T:run({ PLAN, "script", "run", D, "--", MERGE, head11, timeout_ms = 300000, refusal_ok = true,
            env = { TILLANDSIAS_BOUND_LITMUS_RUNNER = STUB, TILLANDSIAS_STUB_MODE = "pass", TILLANDSIAS_BOUND_LITMUS_COVERING = COV,
                TILLANDSIAS_BOUND_LITMUS_CACHE_DIR = S.abs .. "/cache11", TILLANDSIAS_STUB_COUNT = S.abs .. "/" .. cnt } })
        return r.code, r.stdout or ""
    end
    if #A ~= 40 or #B ~= 40 or yaml11:find(R, 1, true) then
        T:arm("11 UNNAMED BINDING the fixture commits were built and the yaml does not name " .. R, false, "A=" .. A .. " B=" .. B)
    else
        cov_run(A, "count11a")
        local c11h, o11h = cov_run(A, "count11h")
        local c11, o11 = cov_run(B, "count11b")
        local nh, nb = count(S.rel .. "/count11h"), count(S.rel .. "/count11b")
        T:arm("11 UNNAMED BINDING a change only to a file that binds the test (its yaml does not name it) re-runs the test",
            c11h == 0 and nh == 0 and o11h:find("cached=1", 1, true) ~= nil
            and c11 == 0 and nb == 1 and o11:find("ran=1 cached=0", 1, true) ~= nil,
            "same-A runs=" .. nh .. " changed-B runs=" .. nb .. " " .. o11)
    end

    -- 12: since 2730-zzzk the runner counts an rc-3 could-not-run step with
    -- skipped, exit 0. A test that held no property is could-not-run, never
    -- green, and never cached: the second run still runs it.
    local CNT12 = S.rel .. "/count12"
    stubbed("skiponly", nil, "cache12", nil, S.abs .. "/count12")
    local n12a = count(CNT12)
    local c12, o12 = stubbed("skiponly", nil, "cache12", nil, S.abs .. "/count12")
    local n12b = count(CNT12)
    T:arm("12 SKIPPED ONLY a test that held no property (all steps skipped or could not run) is could-not-run and never cached",
        c12 == 0 and n12a > 0 and n12b == 2 * n12a
        and o12:find("skip:bound-prebuild-litmus:could-not-run:", 1, true) ~= nil
        and not o12:find("skip:bound-prebuild-litmus:cached:", 1, true) and not o12:find("violation:", 1, true),
        "runs " .. n12a .. "->" .. n12b .. " " .. o12)

    -- 13-16: the launcher (2786-xc26). A stub covering map gives the launcher a
    -- command-only match to SUBJ and a declared match to OWN, and any other path
    -- a declared match to SUBJ. Commits on MERGE (plumbing, no ref moves) change
    -- the launcher by a comment (same behaviour), by a comment plus README.md
    -- (another input of SUBJ), or by making resolve_plan_binary print something
    -- else (behaviour changed). List mode: nothing runs.
    local L = "scripts/plan-binary-probe.sh"
    local SUBJ, OWN = "litmus:plan-only-push-lane-shape", "litmus:litmus-no-plan-binary-refusal"
    local LCOV = S.abs .. "/covering-launcher.lua"
    fs.write(S.rel .. "/covering-launcher.lua", table.concat({
        'for _, p in ipairs(arg) do',
        '  if p == "' .. L .. '" then',
        '    out.line(p .. "\\tspec:methodology-accountability\\ttest:' .. SUBJ .. '\\tmatch:command\\tbinding:bound")',
        '    out.line(p .. "\\tspec:spec-traceability\\ttest:' .. OWN .. '\\tmatch:declared\\tbinding:bound")',
        '  else out.line(p .. "\\tspec:methodology-accountability\\ttest:' .. SUBJ .. '\\tmatch:declared\\tbinding:bound") end',
        'end',
        'verdict.emit("ok:litmus-coverage:stub", 0)',
    }, "\n") .. "\n")
    local lsrc = g({ "git", "show", MERGE .. ":" .. L }).stdout or ""
    local function commit_with(files, tag)
        g({ "git", "read-tree", MERGE })
        for path, body in pairs(files) do
            local b = text.trim(g({ "git", "hash-object", "-w", "--stdin" }, body).stdout or "")
            g({ "git", "update-index", "--cacheinfo", "100644," .. b .. "," .. path })
        end
        local t = text.trim(g({ "git", "write-tree" }).stdout or "")
        return text.trim(g({ "git", "commit-tree", t, "-p", MERGE, "-m", "2786-xc26 fixture: " .. tag }).stdout or "")
    end
    local commented = lsrc .. "# 2786-xc26 comment only\n"
    local P1 = commit_with({ [L] = commented }, "launcher comment")
    local P2 = commit_with({ [L] = commented, [R] = (g({ "git", "show", MERGE .. ":" .. R }).stdout or "") .. "<!-- 2786-xc26 -->\n" }, "launcher + subject input")
    local P3 = commit_with({ [L] = lsrc .. "resolve_plan_binary() { echo /elsewhere/tillandsias-plan; }\n" }, "launcher behaviour changed")
    local function lrun(decider, head13)
        local r = T:run({ PLAN, "script", "run", decider, "--", MERGE, head13, timeout_ms = 180000, refusal_ok = true,
            env = { TILLANDSIAS_BOUND_LITMUS_LIST = "1", TILLANDSIAS_BOUND_LITMUS_COVERING = LCOV } })
        return r.code, (r.stdout or "") .. (r.stderr or "")
    end
    local function has(o, t) return o:find("\t" .. t .. "\n", 1, true) ~= nil end
    if #P1 ~= 40 or #P2 ~= 40 or #P3 ~= 40 or lsrc == "" then
        T:arm("13 LAUNCHER the fixture commits were built", false, "P1=" .. P1 .. " P2=" .. P2 .. " P3=" .. P3)
    else
        local c13, o13 = lrun(D, P1)
        T:arm("13 LAUNCHER ONLY a comment-only launcher change selects its own declared test, not the command-only one",
            c13 == 0 and has(o13, OWN) and not has(o13, SUBJ) and o13:find("resolves the same at base and head", 1, true) ~= nil, o13)
        local c14, o14 = lrun(D, P2)
        T:arm("14 LAUNCHER + SUBJECT the launcher plus another input of the test still selects the test",
            c14 == 0 and has(o14, OWN) and has(o14, SUBJ), o14)
        local c15, o15 = lrun(D, P3)
        T:arm("15 BEHAVIOUR CHANGED a launcher that resolves differently selects every command match",
            c15 == 0 and has(o15, OWN) and has(o15, SUBJ) and o15:find("not proven equivalent", 1, true) ~= nil, o15)
        -- 16 mutant: the decider without the equivalence proof drops SUBJ on P3
        local src = fs.read(D) or ""
        local mutant, n = src:gsub("LAUNCHERS%[path%] and launcher_equivalent%(path%)", "LAUNCHERS[path]")
        local MUT = S.rel .. "/mutant-no-equivalence.lua"
        fs.write(MUT, mutant)
        local c16, o16 = lrun(MUT, P3)
        T:arm("16 MUTANT without the equivalence proof a behaviour change drops the test (arm 15 catches it)",
            n == 1 and c16 == 0 and not has(o16, SUBJ), "replaced=" .. n .. " " .. o16)
    end
end

T:finish()
