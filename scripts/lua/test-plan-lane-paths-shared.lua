-- @trace order:2712-eqbm, order:2143-z5uj, spec:ci-release
--
-- test-plan-lane-paths-shared.lua — the land queue's lane=plan-only classifier
-- and the pre-push hook's plan-only lane read ONE path set
-- (scripts/lib-plan-lane-paths.sh), so a candidate whose ledger files sit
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
--                 lib's <dir>?*<suffix> set, in order
--   5 REQUEUE     a push-did-not-land requeue carries the hook's first refusal
--                 line in its say line and in the PR comment
-- FAILS ON THE PRE-FIX TREE: no lib exists, and arm 1 answers plan-only.
--
-- Verdict: ok:plan-lane-paths-shared:<n> arms | violation:plan-lane-paths-shared:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("plan-lane-paths-shared")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
if not fs.exists("scripts/lib-plan-lane-paths.sh") then
    T:refuse("no-lib", "scripts/lib-plan-lane-paths.sh is absent: the queue and the hook keep separate path sets")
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
    '. "$root/scripts/lib-plan-lane-paths.sh"',
    'eval "$(sed -n "/^delta_plan_only() {/,/^}/p" "$root/scripts/land-queue.sh")"',
    'if delta_plan_only "$base" HEAD; then echo lane=plan-only; else echo lane=full; fi',
}, "\n") .. "\n")
fs.write(S.rel .. "/admit.sh", '. "$1/scripts/lib-plan-lane-paths.sh"; shift\n'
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
local lib = fs.read("scripts/lib-plan-lane-paths.sh")
local set = lib:match('PLAN_LANE_PATH_SET="(.-)"') or ""
local want = {}
for dir, suf in set:gmatch("(%S+)%s+(%S+)%s+%d") do want[#want + 1] = dir .. "?*" .. suf end
T:arm("4 SAME SET the hook's plan-only case arms equal the lib's set",
    #arms > 0 and table.concat(arms, " ") == table.concat(want, " "),
    "hook=[" .. table.concat(arms, " ") .. "] lib=[" .. table.concat(want, " ") .. "]")

local q = fs.read("scripts/land-queue.sh")
T:arm("5 REQUEUE push-did-not-land names the hook's first refusal line",
    q:find('first refusal: $_prc_why', 1, true) ~= nil and q:find('First refusal line: \\`$_prc_why\\`', 1, true) ~= nil
    and q:find('. "$_SELF_DIR/lib-plan-lane-paths.sh"', 1, true) ~= nil, "land-queue.sh lost the refusal headline or the lib")

T:finish()
