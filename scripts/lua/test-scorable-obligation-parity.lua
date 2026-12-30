#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2788-ttv7, order:2790-nnae, order:2791-hz3c
-- @env PATH HOME TMPDIR
--
-- test-scorable-obligation-parity.lua — pins scripts/lua/check-scorable-obligation-added.lua
-- to the verdicts the retired .sh gave. Stage 1 (2788-ttv7) ran the .sh and the Lua SIDE BY
-- SIDE over these 17 scenarios and required stdout, stderr and exit code to be byte-identical;
-- doris repeated it on msys. Stage 2 (2790-nnae) retired the .sh, so each scenario now asserts
-- the exact verdict line and exit code both agreed on, plus the number of diagnostic lines.
-- The scenarios walk every branch: skip, ok, each scorable form, a prose closure, block
-- scalars, quoting, unscoreable, the tombstone note, the fold correction, committed/staged/
-- untracked arrivals, channels, ordering, and awk's carried-over parser state. The
-- parse-failure witness is pinned by test-scorable-obligation-splitter.lua's arm 4.
--
-- Usage: tillandsias-plan script run scripts/lua/test-scorable-obligation-parity.lua
-- Verdict: ok:scorable-obligation-parity:<n> arms | violation:... | refused:...:no-plan-binary

local fixture = require "common.fixture"
local T = fixture.new("scorable-obligation-parity")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
-- doris (msys, 2026-12-11): with no plan binary resolved, every arm failed on "spawn failed:
-- program path has no file name", which reads as 17 verdict mismatches when nothing ran.
if PLAN == nil or PLAN == "" then T:refuse("no-plan-binary", "build tillandsias-plan or set TILLANDSIAS_PLAN_BIN") end
local PATH0 = env.get("PATH") or "/usr/bin:/bin"

local R = T:scratch("repo")
local function run(argv, o)
    o = o or {}
    return proc.run({ argv = argv, cwd = o.cwd or R.abs, env = o.env, stdin = o.stdin, timeout_ms = o.timeout_ms or 120000 })
end
local GENV = { PATH = PATH0, HOME = R.abs, TMPDIR = env.get("TMPDIR"), GIT_CONFIG_NOSYSTEM = "1",
    GIT_AUTHOR_NAME = "t", GIT_AUTHOR_EMAIL = "t@t", GIT_COMMITTER_NAME = "t", GIT_COMMITTER_EMAIL = "t@t" }
local function git(...) return run({ "git", ... }, { env = GENV }) end

fs.mkdir(R.rel .. "/scripts/lua"); fs.mkdir(R.rel .. "/lib/lua/common"); fs.mkdir(R.rel .. "/plan/index.d")
fs.write(R.rel .. "/scripts/lua/check-scorable-obligation-added.lua", fs.read("scripts/lua/check-scorable-obligation-added.lua"))
fs.write(R.rel .. "/lib/lua/common/proc.lua", fs.read("lib/lua/common/proc.lua"))
fs.write(R.rel .. "/.gitignore", "")
-- The base ledger: one row that IS scorable, for the fold correction.
fs.write(R.rel .. "/plan/index.d/20200101t000000z-base.yaml", [[
packets:
  - packet_id: base-row-scorable
    order: 1-base
    status: ready
    verifiable_closure: "litmus:base-row-pin"
]])
git("init", "-q", "-b", "main")
git("add", "-A")
git("commit", "-q", "-m", "base")
local BASE = text.trim(git("rev-parse", "HEAD").stdout or "")
if BASE == "" then T:refuse("could not build the scratch repository") end

local function reset()
    git("reset", "-q", "--hard", BASE)
    git("clean", "-q", "-fd", "--", "plan")
end
local function frag(name, body, how)
    local rel = "plan/index.d/" .. name
    fs.write(R.rel .. "/" .. rel, body)
    if how == "staged" or how == "committed" then git("add", "--", rel) end
    if how == "committed" then git("commit", "-q", "-m", name) end
end
local RENV = { PATH = PATH0, HOME = R.abs, TMPDIR = env.get("TMPDIR"), GIT_CONFIG_NOSYSTEM = "1",
    TILLANDSIAS_GATE_DIFF_BASE = BASE }
local function same(name, want, want_rc, want_err_lines, base)
    local argv = { PLAN, "script", "run", "scripts/lua/check-scorable-obligation-added.lua" }
    if base then argv[5] = "--"; argv[6] = base end
    local l = run(argv, { env = RENV })
    local lo = text.trim(l.stdout or "")
    local nerr = #text.lines(l.stderr or "")
    T:arm(name, lo == want and l.code == want_rc and nerr == want_err_lines,
        ("want rc=%d [%s] %d diagnostic line(s); got rc=%s [%s] %d\n%s"):format(
            want_rc, want, want_err_lines, tostring(l.code), lo, nerr, (l.stderr or ""):sub(1, 700)))
    reset()
end

-- 1 nothing added
same("1 SKIP no fragment added", "skip:no-new-packets", 0, 0)

-- 2-6 the scorable forms, committed
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-litmus\n    order: 2-a\n    verifiable_closure: \"litmus:some-pin\"\n", "committed")
same("2 OK a quoted litmus closure", "ok:scorable-obligations:1 checked", 0, 0)
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-script\n    verifiable_closure: scripts/check-x.sh prints ok\n  - packet_id: row-cargo\n    verifiable_closure: 'cargo test -p x --test y passes'\n  - packet_id: row-build\n    verifiable_closure: ./build.sh --check is green\n", "committed")
same("3 OK script, single-quoted cargo test and ./build.sh closures", "ok:scorable-obligations:3 checked", 0, 0)
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-block\n    verifiable_closure: |\n\n      litmus:block-pin\n      and more prose\n    status: ready\n", "committed")
same("4 OK a block-scalar closure whose first non-empty line is the pin", "ok:scorable-obligations:1 checked", 0, 0)
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-uns\n    unscoreable: \"research: a report\"\n", "committed")
same("5 OK an explicit unscoreable", "ok:scorable-obligations:1 checked", 0, 0)
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-folded\n    verifiable_closure: >-\n      bash scripts/run-me.sh says ok\n", "committed")
same("6 OK a folded '>-' closure starting with bash scripts/*.sh", "ok:scorable-obligations:1 checked", 0, 0)

-- 7-8 refusals
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-prose\n    verifiable_closure: the operator looks at it and agrees\n", "committed")
same("7 MISSING a prose closure is not scorable", "violation:scorable-obligation-missing:1", 1, 5)
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-none\n    order: 3-x\n    status: ready\n", "committed")
same("8 MISSING no closure at all", "violation:scorable-obligation-missing:1", 1, 5)

-- 9 tombstone note
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-tomb\n    verifiable_closure: litmus:pin\n    context: this row tombstones the old obligation\n", "committed")
same("9 NOTE a scorable row that tombstones is noted outside the monotone regime", "ok:scorable-obligations:1 checked", 0, 2)

-- 10 fold correction: a new fragment repeats a packet another fragment pins
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: base-row-scorable\n    status: in_progress\n", "committed")
same("10 CORRECTION the obligation comes from another fragment: accepted on the folded packet", "ok:scorable-obligations:1 checked", 0, 2)

-- 11-12 arrival channels
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-staged\n", "staged")
same("11 STAGED an added-and-staged fragment is judged", "violation:scorable-obligation-missing:1", 1, 5)
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-untracked\n    verifiable_closure: litmus:u\n", "untracked")
same("12 UNTRACKED a wholly untracked fragment is judged", "ok:scorable-obligations:1 checked", 0, 0)

-- 13 plan_index channel, and a non-packets channel that must be ignored
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-pi\n    verifiable_closure: litmus:p\nstatus:\n  - packet_id: not-a-row\n    field: status\n", "committed")
same("13 CHANNELS rows under status: are not packets", "ok:scorable-obligations:1 checked", 0, 0)

-- 14 two files, details in file order
frag("20300101t000000z-b.yaml", "packets:\n  - packet_id: row-b\n", "committed")
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-a\n", "committed")
same("14 ORDER two failing files report in sorted order", "violation:scorable-obligation-missing:2", 1, 6)

-- 15 awk's carried state: a deep-indented packet_id after a scorable row
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-first\n    verifiable_closure: litmus:first\n      - packet_id: row-deep\n", "committed")
same("15 STATE a deep-indented packet_id after a scorable row is read the way awk read it: one row, scorable", "ok:scorable-obligations:1 checked", 0, 0)

-- 16 an unindented packet list whose closure sits deeper than its keys (the witness is pinned by the splitter test)
frag("20300101t000000z-a.yaml", "packets:\n- packet_id: row-noindent\n  status: ready\n      verifiable_closure: litmus:hidden\n", "committed")
same("16 UNINDENTED a column-0 packet list with a deeper closure line is read as one scorable row", "ok:scorable-obligations:1 checked", 0, 0)

-- 17 a fragment without a packets: line is not counted
frag("20300101t000000z-a.yaml", "events:\n  - packet_id: x\n    event: {type: note}\n", "committed")
same("17 SKIP a fragment with no packets: line counts nothing", "skip:no-new-packets", 0, 0)

-- 18-19 a base nothing can be compared with is not "nothing new" (2791-hz3c)
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-none\n", "committed")
same("18 NO BASE a base ref that does not exist is refused by name", "refused:scorable-obligation:base-unresolvable:origin/no-such-branch", 1, 3, "origin/no-such-branch")
local tree = text.trim(git("rev-parse", BASE .. "^{tree}").stdout or "")
local orphan = text.trim(git("commit-tree", tree, "-m", "unrelated").stdout or "")
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-none\n", "committed")
same("19 NO HISTORY a base that shares no commit with HEAD is refused too", "refused:scorable-obligation:base-unresolvable:" .. orphan, 1, 3, orphan)

T:finish()
