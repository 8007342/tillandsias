#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2712-eqbm, order:2143-z5uj, spec:ci-release
--
-- test-plan-lane-paths-shared.lua — the land queue's lane=plan-only classifier
-- and the pre-push hook's plan-only lane read ONE path set
-- (scripts/plan-lane-paths.txt, data), so a candidate whose ledger files sit
-- outside that set takes the full gate instead of requeueing forever.
--
-- #2062 and #2098 carried plan/benchmarks/*: the queue classified the merge
-- plan-only (every path under plan/ is gate-stamp's plan-ledger), skipped the
-- build-check, and the hook refused the push ("not applicable … full gate
-- required") with no stamp to show; push-did-not-land:rc=1 every run, for days.
--
--   1 BENCHMARKS  delta_plan_only (extracted from land-queue.sh, run in a
--                 scratch repo) answers FULL for a merge adding plan/benchmarks/x.yaml
--   2 FRAGMENT    and PLAN-ONLY for one adding plan/index.d/x.yaml
--   3 NESTED      plan/issues/a/x.md is admitted, plan/issues/a/b/x.md and
--                 plan/index.d/a/x.yaml are not (the hook's nesting rules)
--   4 SAME SET    the hook's attempt_plan_only_lane case arms name exactly the
--                 data file's <dir>?*<suffix> set, in order
--   5 REQUEUE     a push-did-not-land requeue carries the hook's first refusal
--                 line in its say line and in the PR comment
-- FAILS ON THE PRE-FIX TREE: no path set exists, and arm 1 answers plan-only.
--
-- Verdict: ok:plan-lane-paths-shared:<n> arms | violation:plan-lane-paths-shared:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("plan-lane-paths-shared")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
if not fs.exists("scripts/plan-lane-paths.txt") then
    T:refuse("no-set", "scripts/plan-lane-paths.txt is absent: the queue and the hook keep separate path sets")
end
local S = T:scratch("pl")

-- one scratch repo per arm, base commit + one added path; the classifier is the
-- function text extracted from land-queue.sh, so this tests the shipped code
fs.write(S.rel .. "/classify.sh", table.concat({
    'set -u; repo="$1"; add="$2"; root="$3"',
    'for v in $(env | sed -n "s/^\\(GIT_[A-Z_]*\\)=.*/\\1/p"); do unset "$v"; done',
    'mkdir -p "$repo" && cd "$repo" || exit 9',
    'git init -q . && git config user.email t@example.invalid && git config user.name t',
    'mkdir -p plan/index.d && echo base > plan/index.d/base.yaml && git add -A && git commit -qm base',
    'base="$(git rev-parse HEAD)"',
    'mkdir -p "$(dirname "$add")" && echo x > "$add" && git add -A && git commit -qm add',
    '_SELF_DIR="$root/scripts"',
    'PLAN_LANE_PATHS_FILE="$root/scripts/plan-lane-paths.txt"',
    "fn_re='/^plan_lane_path_admitted() {/,/^}/p;/^delta_plan_only() {/,/^}/p'",
    'eval "$(sed -n "$fn_re" "$root/scripts/land-queue.sh")"',
    'if delta_plan_only "$base" HEAD; then echo lane=plan-only; else echo lane=full; fi',
}, "\n") .. "\n")
fs.write(S.rel .. "/admit.sh", 'PLAN_LANE_PATHS_FILE="$1/scripts/plan-lane-paths.txt"\n'
    .. "fn_re='/^plan_lane_path_admitted() {/,/^}/p'\n"
    .. 'eval "$(sed -n "$fn_re" "$1/scripts/land-queue.sh")"; shift\n'
    .. 'for p in "$@"; do if plan_lane_path_admitted "$p"; then echo "IN $p"; else echo "OUT $p"; fi; done\n')

local function classify(n, path)
    local r = T:run{ SH, S.abs .. "/classify.sh", S.abs .. "/repo" .. n, path, ROOT, cwd = ROOT, timeout_ms = 60000 }
    return text.trim(r.stdout or "") .. (r.ok and "" or (" rc-fail " .. text.trim(r.stderr or "")))
end

local c1 = classify(1, "plan/benchmarks/x.yaml")
T:arm("1 BENCHMARKS a merge adding plan/benchmarks/x.yaml takes the full gate", c1 == "lane=full", c1)
local c2 = classify(2, "plan/index.d/x.yaml")
T:arm("2 FRAGMENT a merge adding plan/index.d/x.yaml stays plan-only", c2 == "lane=plan-only", c2)

local a = T:run{ SH, S.abs .. "/admit.sh", ROOT, "plan/issues/a/x.md", "plan/issues/a/b/x.md", "plan/index.d/a/x.yaml", cwd = ROOT }
local ao = a.stdout or ""
T:arm("3 NESTED one level under plan/issues is admitted, two levels or under index.d is not",
    ao:find("IN plan/issues/a/x.md", 1, true) and ao:find("OUT plan/issues/a/b/x.md", 1, true)
    and ao:find("OUT plan/index.d/a/x.yaml", 1, true), ao)

-- 4: the hook's arms, from attempt_plan_only_lane up to its default arm
local hook = fs.read("scripts/hooks/pre-push-local-gate.sh")
local s = hook:find("\nattempt_plan_only_lane() {", 1, true)
local body = s and hook:sub(s) or ""
local stop = body:find("\n                %*%)")
body = stop and body:sub(1, stop) or ""
local arms = {}
for arm in body:gmatch("\n                (plan/[^\n]-)%)\n") do arms[#arms + 1] = arm end
local want = {}
for line in (fs.read("scripts/plan-lane-paths.txt") .. "\n"):gmatch("([^\n]*)\n") do
    local dir, suf = line:match("^(plan/%S*)%s+(%S+)%s+%d+%s*$")
    if dir then want[#want + 1] = dir .. "?*" .. suf end
end
T:arm("4 SAME SET the hook's plan-only case arms equal the data file's set",
    #arms > 0 and table.concat(arms, " ") == table.concat(want, " "),
    "hook=[" .. table.concat(arms, " ") .. "] file=[" .. table.concat(want, " ") .. "]")

local q = fs.read("scripts/land-queue.sh")
T:arm("5 REQUEUE push-did-not-land names the hook's first refusal line",
    q:find('first refusal: $_prc_why', 1, true) ~= nil and q:find('First refusal line: \\`$_prc_why\\`', 1, true) ~= nil
    and q:find('PLAN_LANE_PATHS_FILE="$_SELF_DIR/plan-lane-paths.txt"', 1, true) ~= nil, "land-queue.sh lost the refusal headline or stopped reading the path set")

-- 6 (2715-4i3k): the HOOK reads the same file. Its predicate, extracted from the
-- hook, answers like the queue's over the same cases, and the hook routes a path
-- the file does not admit away from every plan arm.
-- 7 CONTROL (2716-dqxz): with no path-set file the hook admits NOTHING and names
-- the refusal ONCE on stderr (paths-file-absent; the lane takes the full gate).
-- 2731-txde: the sed program sits in a single-quoted variable. Written inline as
-- "$(sed -n "/^…() {/,/^}/p" …)", bash 3.2 (darwin's /bin/sh and /bin/bash)
-- mis-split the nested double quotes, sed got a mangled program, nothing was
-- defined, and every path read OUT. Arm 8 keeps that form as the mutant.
local LOOP = 'for p in "$@"; do if _plan_lane_path_admitted "$p"; then echo "IN $p"; else echo "OUT $p"; fi; done\n'
fs.write(S.rel .. "/hook-admit.sh", 'REPO_ROOT="$1"; PLAN_LANE_PATHS_FILE="$2"; shift 2\n'
    .. "fn_re='/^_plan_lane_path_admitted() {/,/^}/p'\n"
    .. 'eval "$(sed -n "$fn_re" "$REPO_ROOT/scripts/hooks/pre-push-local-gate.sh")"\n'
    .. LOOP)
fs.write(S.rel .. "/hook-admit-inline.sh", 'REPO_ROOT="$1"; PLAN_LANE_PATHS_FILE="$2"; shift 2\n'
    .. 'eval "$(sed -n "/^_plan_lane_path_admitted() {/,/^}/p" "$REPO_ROOT/scripts/hooks/pre-push-local-gate.sh")"\n'
    .. LOOP)
local CASES = { "plan/benchmarks/x.yaml", "plan/index.d/x.yaml", "plan/index.d/a/x.yaml", "plan/issues/a/x.md",
    "plan/issues/a/b/x.md", "plan/inbox/codex.md", "plan/index.yaml" }
local function admit(script, file)
    local argv = { SH, S.abs .. "/" .. script, ROOT }
    if file then argv[#argv + 1] = file end
    for _, c in ipairs(CASES) do argv[#argv + 1] = c end
    argv.cwd = ROOT
    local r = T:run(argv)
    return r.stdout or "", r.stderr or ""
end
local hq = admit("hook-admit.sh", ROOT .. "/scripts/plan-lane-paths.txt")
local qq = admit("admit.sh")
T:arm("6 HOOK the hook's predicate answers like the queue's on every case, and routes an unadmitted path off the plan arms",
    hq ~= "" and hq == qq and hq:find("OUT plan/benchmarks/x.yaml", 1, true) ~= nil
    and hook:find('_plan_lane_path_admitted "$path" || _lane_arm_path="outside-plan-lane:$path"', 1, true) ~= nil
    and hook:find('case "$_lane_arm_path" in', 1, true) ~= nil, "hook=[" .. hq .. "] queue=[" .. qq .. "]")
local none, nerr = admit("hook-admit.sh", S.abs .. "/no-such-file.txt")
local _, nn = nerr:gsub("paths%-file%-absent", "")
T:arm("7 CONTROL with no path-set file the hook admits nothing and names paths-file-absent once",
    none ~= "" and none:find("IN ", 1, true) == nil and nn == 1, none .. " stderr=[" .. nerr .. "]")

-- 8 (2731-txde): the wrapper itself defines the predicate on this shell (no
-- "command not found", plan/index.d/x.yaml IN). The inline-quoted MUTANT is run
-- beside it: under bash 3.2 it defines nothing and admits nothing, which is
-- what redded arms 2, 3 and 7 on darwin; on bash 5 or dash it parses, so its
-- answer is printed, not judged.
local _, herr = admit("hook-admit.sh", ROOT .. "/scripts/plan-lane-paths.txt")
local mq, merr = admit("hook-admit-inline.sh", ROOT .. "/scripts/plan-lane-paths.txt")
out.line("note: 8 mutant (inline-quoted wrapper) on this shell: "
    .. (mq:find("IN plan/index.d/x.yaml", 1, true) and "parses" or "defines nothing")
    .. (merr:find("command not found", 1, true) and " (command not found)" or ""))
T:arm("8 WRAPPER the hook-admit wrapper defines the predicate on this shell",
    hq:find("IN plan/index.d/x.yaml", 1, true) ~= nil and not herr:find("command not found", 1, true),
    "out=[" .. hq .. "] stderr=[" .. herr .. "]")

T:finish()
