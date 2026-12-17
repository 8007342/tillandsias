#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1437-yfuh, order:2325-qmsb, order:748-tkjx, order:2908-tjnj
--
-- test-litmus-covering-relay-scope.lua — `litmus-covering-specs.lua --relay-scope` partitions
-- the covering set into run and deferred (T4). Ported from the .sh of the same name
-- (2325-qmsb). Six arms over a synthetic corpus pin the rules; two over the REAL corpus pin
-- that the relay catches of 2026-09-27 are still selected (paths copied from the commits, so a
-- shallow clone runs).
--
--   1 a declared match runs whatever its size; an unbound test never appears
--   2 a command match: instant runs, long defers by size
--   3 a non-pre-build test defers by phase, even when declared
--   4 an edited litmus file selects its own spec
--   5 an untouched path: empty set, exit 0, nothing on stderr
--   6 cap 15, declared first then by name; --all-covering lifts it; reruns are byte-identical
--   7 f18dc0d74 (1428-v4tt): the PATH query answers 0 specs, relay-scope runs meta-orchestration
--   8 562e6281a (1432-x3ug): both the full run and relay-scope run the harness's spec
--   9-13 a file with no phase or size line (2326-b52d)   14 the reader and the runner agree on it
--   15-30 the path query, --run and --changed (the .sh's own `fixture` mode, 2908-tjnj)
--
-- Usage: tillandsias-plan script run scripts/lua/test-litmus-covering-relay-scope.lua
-- Verdict: ok:litmus-covering-relay-scope:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("litmus-covering-relay-scope")
local ROOT, PB = fixture.repo_root(), fixture.plan_binary()
if PB == "" then verdict.emit("could-not-run:litmus-covering-relay-scope:no-plan-binary", 3) end
-- COMPOSED, never a literal name (721-77yu).
local L = "lit" .. "mus:"
local d

local function corpus(bound)
    d = T:scratch()
    fs.mkdir(d.rel .. "/tests")
    local y = "version: '1.0'\nspecs:\n"
    for _, n in ipairs(bound) do y = y .. "- spec_id: x\n  litmus_tests:\n  - " .. L .. n .. "\n" end
    fs.write(d.rel .. "/bind.yaml", y)
end
-- declared / command: a path, or nil. A nil phase or size writes no line.
local function mk(file, name, spec, phase, size, declared, command)
    fs.write(d.rel .. "/tests/" .. file .. ".yaml", "name: " .. L .. name .. "\nspec: " .. spec .. (phase and "\nphase: " .. phase or "") .. (size and "\nsize: " .. size or "") .. "\npreconditions:\n"
        .. (declared and "  - workspace contains " .. declared .. "\n" or "") .. 'critical_path:\n  - step: "s"\n    command: "test -f ' .. (command or "-") .. '"\n')
end
local function map(real, ...)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME") }
    if not real then e.TILLANDSIAS_LITMUS_TESTS_DIR = d.abs .. "/tests"; e.TILLANDSIAS_LITMUS_BINDINGS = d.abs .. "/bind.yaml" end
    local r = proc.run{ argv = { PB, "script", "run", ROOT .. "/scripts/lua/litmus-covering-specs.lua", "--", ... }, cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }
    local o = (r.stdout or ""):gsub("\r", "")
    return { rc = r.code, out = o, err = r.stderr or "", why = "rc=" .. tostring(r.code) .. " " .. o:sub(1, 900) .. (r.stderr or "") }
end
local function scope(...) return map(false, "--relay-scope", ...) end
local function has(x, line) return text.contains("\n" .. x.out, "\n" .. line .. "\n") end

corpus{ "decl-long", "cmd-instant", "cmd-long", "post", "selfish" }
mk("a", "decl-long", "s-decl", "pre-build", "long", "lib/d.sh")
mk("b", "cmd-instant", "s-cmdi", "pre-build", "instant", nil, "lib/c.sh")
mk("c", "cmd-long", "s-cmdl", "pre-build", "long", nil, "lib/c.sh")
mk("d", "post", "s-post", "post-build", "instant", "lib/d.sh")
mk("e", "orphan", "s-orph", "pre-build", "instant", "lib/d.sh")
mk("f", "selfish", "s-self", "pre-build", "quick", nil, "none/at/all")
local x = scope("--paths", "lib/d.sh", "lib/c.sh")
T:arm("1 a declared match runs at any size and an unbound test never appears",
    has(x, "run:declared:s-decl\tlib/d.sh\tlong") and not text.contains(x.out, "s-orph"), x.why)
T:arm("2 a command match runs when instant and defers by size when long",
    has(x, "run:command:s-cmdi\tlib/c.sh\tinstant") and has(x, "deferred:size:s-cmdl\tlib/c.sh\tlong"), x.why)
T:arm("3 a non-pre-build test defers by phase even when declared",
    has(x, "deferred:phase:s-post\tlib/d.sh\tinstant") and has(x, "ok:litmus-relay-scope:run=2 deferred=2"), x.why)
x = scope("--paths", "openspec/litmus-tests/f.yaml")
T:arm("4 an edited litmus file selects its own spec", has(x, "run:declared:s-self\topenspec/litmus-tests/f.yaml\tquick"), x.why)
x = scope("--paths", "nothing/covers/this")
T:arm("5 an untouched path is empty, rc 0 and silent", x.out == "ok:litmus-relay-scope:run=0 deferred=0\n" and x.rc == 0 and x.err == "", x.why)

local names = { "kd" }
for i = 1, 17 do names[#names + 1] = string.format("k%02d", i) end
corpus(names)
mk("kd", "kd", "cap-zz", "pre-build", "instant", "lib/k.sh")
for i = 1, 17 do mk(string.format("k%02d", i), string.format("k%02d", i), string.format("cap-%02d", i), "pre-build", "instant", nil, "lib/k.sh") end
x = scope("--paths", "lib/k.sh")
local again, all = scope("--paths", "lib/k.sh"), scope("--all-covering", "--paths", "lib/k.sh")
T:arm("6 cap 15 declared first, --all-covering lifts it, byte-identical reruns", x.out:match("^[^\n]*") == "run:declared:cap-zz\tlib/k.sh\tinstant"
    and has(x, "deferred:cap:cap-16\tlib/k.sh\tinstant") and has(x, "deferred:cap:cap-17\tlib/k.sh\tinstant") and has(x, "ok:litmus-relay-scope:run=15 deferred=3")
    and again.out == x.out and has(all, "ok:litmus-relay-scope:run=18 deferred=0"), x.why .. all.why)

-- 9-14 (2326-b52d): an empty phase field used to vanish in the tab-split, so the SIZE was read
-- as the phase. A missing phase is `runtime`, as the runner reads it.
corpus{ "nophase-long", "nosize", "post" }
mk("a", "nophase-long", "s-npl", nil, "long", nil, "lib/n.sh")
mk("b", "nosize", "s-ns", "pre-build", nil, nil, "lib/n.sh")
mk("c", "post", "s-post", "post-build", "quick", nil, "lib/n.sh")
x = scope("--paths", "lib/n.sh")
T:arm("9 a file with no phase line defers by phase and prints its real size", has(x, "deferred:phase:s-npl\tlib/n.sh\tlong"), x.why)
T:arm("10 CONTROL an explicit other phase defers with its own size", has(x, "deferred:phase:s-post\tlib/n.sh\tquick"), x.why)
T:arm("11 CONTROL a pre-build file with no size line runs as instant", has(x, "run:command:s-ns\tlib/n.sh\tinstant") and has(x, "ok:litmus-relay-scope:run=1 deferred=2"), x.why)
x = scope("--paths", "openspec/litmus-tests/a.yaml")
T:arm("12 an edited file with no phase line defers too, with its real size", has(x, "deferred:phase:s-npl\topenspec/litmus-tests/a.yaml\tlong"), x.why)
x = map(false, "--run", "lib/n.sh")
T:arm("13 the --run query names its real phase and size", has(x, "scripts/run-litmus-test.sh s-npl --phase runtime --size long --compact"), x.why)
-- Both defaults are READ from the code, so a drift of either is red here.
local function defaults(src, pattern)
    local seen, list = {}, {}
    for v in src:gmatch(pattern) do
        if not seen[v] then seen[v] = true; list[#list + 1] = v end
    end
    return table.concat(list, ",")
end
local getter = ("\n" .. fs.read("scripts/run-litmus-test.sh")):match("\nget_test_phase%(%) {\n(.-)\n}\n") or ""
local runner = defaults(getter, '%.phase // "([%w-]+)"') .. "/" .. defaults(getter, 'print "([%w-]+)"') .. "/" .. defaults(getter, "%${v:%-([%w-]+)}")
local reader = defaults(fs.read("scripts/lua/litmus-covering-specs.lua"), 'local DEFAULT_PHASE[^\n]- = "([%w-]+)"')
T:arm("14 the reader's default phase is the runner's, in every tier of the runner", reader ~= "" and runner == reader .. "/" .. reader .. "/" .. reader,
    "reader=" .. reader .. " runner=" .. runner)

local P1 = { "openspec/litmus-tests/litmus-build-cache-sweep-trigger.yaml", "openspec/litmus-tests/litmus-committable-branch-guard-shape.yaml",
    "openspec/litmus-tests/litmus-plan-only-push-lane-shape.yaml" }
local full = map(true, P1[1], P1[2], P1[3])
x = map(true, "--relay-scope", "--paths", P1[1], P1[2], P1[3])
T:arm("7 CATCH f18dc0d74: the path query answers 0 specs and relay-scope runs meta-orchestration", full.out == "ok:litmus-coverage:0-spec(s)\n"
    and text.contains("\n" .. x.out, "\nrun:declared:meta-orchestration\t") and text.contains(fs.read(P1[1]), L .. "build-cache-sweep-trigger"), full.why .. x.why)
local P2 = "openspec/litmus-tests/groundtruth/expert-groundtruth-rung1.yaml"
full, x = map(true, "--run", P2), map(true, "--relay-scope", "--paths", P2)
T:arm("8 CATCH 562e6281a: the full run and relay-scope both run forge-environment-discoverability",
    text.contains("\n" .. full.out, "\nscripts/run-litmus-test.sh forge-environment-discoverability ")
    and ("\n" .. x.out):find("\nrun:[a-z]*:forge%-environment%-discoverability\t") ~= nil, full.why .. x.why)
-- 15-26: the path query. gamma is bound by nothing; alpha carries a nested size in a step.
corpus{ "alpha", "beta" }
mk("a", "alpha", "s-a", "pre-build", "instant", "images/thing.sh", "images/thing.sh")
fs.write(d.rel .. "/tests/a.yaml", fs.read(d.rel .. "/tests/a.yaml") .. "    size: 2\n    phase: later\nsize: long\n")
mk("b", "beta", "s-b", "post-build", "quick", nil, "images/thing.sh")
mk("c", "gamma", "s-c", "pre-build", "instant", "images/thing.sh", nil)
mk("d", "delta", "s-a", "pre-build", "instant", "images/other.sh.bak", "images/thing.sh.bak/x")
local TP = "images/thing.sh"
x = map(false, TP)
T:arm("15 a declared path names its spec", has(x, TP .. "\tspec:s-a\ttest:" .. L .. "alpha\tmatch:declared\tbinding:bound"), x.why)
T:arm("16 a path only a command names is found, and labelled", has(x, TP .. "\tspec:s-b\ttest:" .. L .. "beta\tmatch:command\tbinding:bound"), x.why)
T:arm("17 a test no spec binds is printed as unbound and not counted", has(x, TP .. "\tspec:s-c\ttest:" .. L .. "gamma\tmatch:declared\tbinding:unbound") and has(x, "ok:litmus-coverage:2-spec(s)"), x.why)
T:arm("18 a longer declared path is no claim on this one", has(x, TP .. "\tspec:s-a\ttest:" .. L .. "delta\tmatch:command\tbinding:unbound"), x.why)
x = map(false, "docs/never-referenced.md")
T:arm("19 CONTROL an uncovered path is the bare verdict, rc 0, silent", x.out == "ok:litmus-coverage:0-spec(s)\n" and x.rc == 0 and x.err == "", x.why)
x = map(false, "--run", TP)
T:arm("20 --run gives the commands of the bound specs, with the document's own phase and size", x.out == "scripts/run-litmus-test.sh s-a --phase pre-build --size instant --compact\n"
    .. "scripts/run-litmus-test.sh s-b --phase post-build --size quick --compact\nok:litmus-coverage:2-spec(s)\n", x.why)
T:arm("21 several paths at once, one of them uncovered (923-mp4w)", has(map(false, "docs/never-referenced.md", TP, TP), "ok:litmus-coverage:2-spec(s)"), "lost")
local function without(name)

    local r = proc.run{ argv = { PB, "script", "run", ROOT .. "/scripts/lua/litmus-covering-specs.lua", "--", TP }, cwd = ROOT, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_LITMUS_TESTS_DIR = d.abs .. (name == "tests" and "/nope" or "/tests"), TILLANDSIAS_LITMUS_BINDINGS = d.abs .. (name == "bind" and "/nope" or "/bind.yaml") } }
    return r.code, r.stdout or ""
end
local rc, o = without("tests")
T:arm("22 an unreadable corpus is no answer, never an empty one", rc == 3 and o == "could-not-run:litmus-coverage:corpus-unreadable\n", o)
rc, o = without("bind")
T:arm("23 nor is an unreadable registry", rc == 3 and o == "could-not-run:litmus-coverage:bindings-unreadable\n", o)
local bad = { map(false, "--changed", "no-such-ref"), scope("no-such-ref"), map(false), scope() }
T:arm("24 a base git cannot resolve is no answer, and no arguments are refused", bad[1].rc == 3 and bad[2].rc == 3 and text.contains(bad[1].out .. bad[2].out, "could-not-run:litmus-coverage:diff-failed")
    and not text.contains(bad[1].out .. bad[2].out, "ok:") and bad[3].rc == 2 and bad[4].rc == 2, bad[1].why .. bad[2].why .. bad[3].why .. bad[4].why)

-- --changed in a checkout of its own: a committed, a staged and an unstaged file, each covered once.
local repo = T:git_repo("changed")
local function put(p, body) fs.write(repo.rel .. "/" .. p, body) end
for _, f in ipairs{ "c.txt", "s.txt", "u.txt", "same.txt" } do put(f, "1\n") end
T:must{ "git", "-C", repo.abs, "add", "." }; T:must{ "git", "-C", repo.abs, "commit", "-qm", "base" }
T:must{ "git", "-C", repo.abs, "branch", "base" }
put("c.txt", "2\n"); T:must{ "git", "-C", repo.abs, "commit", "-qam", "work" }
put("s.txt", "2\n"); T:must{ "git", "-C", repo.abs, "add", "s.txt" }
put("u.txt", "2\n")
corpus{ "c", "s", "u", "same" }
for _, n in ipairs{ "c", "s", "u", "same" } do mk(n, n, "s-" .. n, "pre-build", "instant", n .. ".txt") end
local function ch(...)
    local r = proc.run{ argv = { PB, "script", "run", ROOT .. "/scripts/lua/litmus-covering-specs.lua", "--", ... }, cwd = repo.abs, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_GATE_DIFF_BASE = "base", TILLANDSIAS_LITMUS_TESTS_DIR = d.abs .. "/tests", TILLANDSIAS_LITMUS_BINDINGS = d.abs .. "/bind.yaml" } }
    return (r.stdout or ""):gsub("[^\n]-spec:(s%-%w+)[^\n]*", "%1"), r.stderr or ""
end
local all, why = ch("--changed")
T:arm("25 --changed is the branch, the index and the working tree", all == "s-c\ns-s\ns-u\nok:litmus-coverage:3-spec(s)\n", all .. why)
local since, scoped = ch("--changed", "HEAD"), ch("--relay-scope", "base")
T:arm("26 --changed <ref> and --relay-scope <base> diff against what they are given", since == "s-s\ns-u\nok:litmus-coverage:2-spec(s)\n"
    and scoped == "run:declared:s-c\tc.txt\tinstant\nok:litmus-relay-scope:run=1 deferred=0\n", since .. scoped)

-- 28-30: one spec with three tests, the first (by name) deferred and the widest running one last.
corpus{ "m1", "m2", "m3" }
mk("a", "m1", "s-m", "pre-build", "long", nil, "lib/m.sh")
mk("b", "m2", "s-m", "pre-build", "instant", nil, "lib/m.sh")
mk("c", "m3", "s-m", "pre-build", "quick", nil, "lib/m.sh")
fs.write(d.rel .. "/tests/b.yaml", fs.read(d.rel .. "/tests/b.yaml") .. "    note: workspace contains lib/m.sh\n")
T:arm("28 a spec runs if any of its tests runs, at the largest size among those", scope("--paths", "lib/m.sh").out
    == "run:command:s-m\tlib/m.sh\tquick\nok:litmus-relay-scope:run=1 deferred=0\n", scope("--paths", "lib/m.sh").why)
local once, twice = map(false, "lib/m.sh"), map(false, "lib/m.sh", "lib/m.sh")
T:arm("29 a spec with three tests counts once, and a path given twice is asked once", has(once, "ok:litmus-coverage:1-spec(s)") and once.out == twice.out
    and has(once, "lib/m.sh\tspec:s-m\ttest:" .. L .. "m3\tmatch:command\tbinding:bound"), twice.why)
T:arm("30 a claim outside the preconditions is not a declaration", has(once, "lib/m.sh\tspec:s-m\ttest:" .. L .. "m2\tmatch:command\tbinding:bound"), once.why)

-- 27: the real case (748-tkjx): lib-common.sh is pinned by a meta-orchestration test.
x = map(true, "--run", "images/default/lib-common.sh")
T:arm("27 images/default/lib-common.sh names meta-orchestration, on the real corpus", text.contains("\n" .. x.out, "\nscripts/run-litmus-test.sh meta-orchestration "), x.why)
T:finish()
