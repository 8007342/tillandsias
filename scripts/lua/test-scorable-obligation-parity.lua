-- @trace order:2788-ttv7
-- @env PATH HOME TMPDIR
--
-- test-scorable-obligation-parity.lua — scripts/check-scorable-obligation-added.sh
-- and its Lua port (stage 1) run SIDE BY SIDE over the same scratch repositories:
-- stdout, exit code and stderr must be byte-identical in every scenario. The
-- scenarios walk every branch of the .sh: skip, ok, each scorable form, a prose
-- closure, block scalars, quoting, unscoreable, the tombstone note, the fold
-- correction (another fragment supplies the obligation), committed/staged/
-- untracked arrivals, plan_index, awk's carried-over state on a deep-indented
-- packet_id, and the parse-failure witness.
--
-- Usage: tillandsias-plan script run scripts/lua/test-scorable-obligation-parity.lua
-- Verdict: ok:scorable-obligation-parity:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("scorable-obligation-parity")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
local SH = fixture.posix_shell()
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
fs.write(R.rel .. "/scripts/check-scorable-obligation-added.sh", fs.read("scripts/check-scorable-obligation-added.sh"))
run({ "chmod", "+x", R.abs .. "/scripts/check-scorable-obligation-added.sh" })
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
local function both()
    local s = run({ R.abs .. "/scripts/check-scorable-obligation-added.sh" }, { env = RENV })
    local l = run({ PLAN, "script", "run", "scripts/lua/check-scorable-obligation-added.lua" }, { env = RENV })
    return s, l
end
local function same(name, want_prefix)
    local s, l = both()
    local so, lo = text.trim(s.stdout or ""), text.trim(l.stdout or "")
    local ok = so == lo and s.code == l.code and (s.stderr or "") == (l.stderr or "")
        and (want_prefix == nil or so:sub(1, #want_prefix) == want_prefix)
    T:arm(name, ok, ("sh rc=%s [%s] | lua rc=%s [%s]\n--- sh stderr:\n%s\n--- lua stderr:\n%s"):format(
        tostring(s.code), so, tostring(l.code), lo, (s.stderr or ""):sub(1, 700), (l.stderr or ""):sub(1, 700)))
    reset()
end

-- 1 nothing added
same("1 SKIP no fragment added: skip:no-new-packets", "skip:no-new-packets")

-- 2-6 the scorable forms, committed
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-litmus\n    order: 2-a\n    verifiable_closure: \"litmus:some-pin\"\n", "committed")
same("2 OK a quoted litmus closure", "ok:scorable-obligations:1 checked")
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-script\n    verifiable_closure: scripts/check-x.sh prints ok\n  - packet_id: row-cargo\n    verifiable_closure: 'cargo test -p x --test y passes'\n  - packet_id: row-build\n    verifiable_closure: ./build.sh --check is green\n", "committed")
same("3 OK script, single-quoted cargo test and ./build.sh closures", "ok:scorable-obligations:3 checked")
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-block\n    verifiable_closure: |\n\n      litmus:block-pin\n      and more prose\n    status: ready\n", "committed")
same("4 OK a block-scalar closure whose first non-empty line is the pin", "ok:")
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-uns\n    unscoreable: \"research: a report\"\n", "committed")
same("5 OK an explicit unscoreable", "ok:")
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-folded\n    verifiable_closure: >-\n      bash scripts/run-me.sh says ok\n", "committed")
same("6 OK a folded '>-' closure starting with bash scripts/*.sh", "ok:")

-- 7-8 refusals
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-prose\n    verifiable_closure: the operator looks at it and agrees\n", "committed")
same("7 MISSING a prose closure is not scorable", "violation:scorable-obligation-missing:1")
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-none\n    order: 3-x\n    status: ready\n", "committed")
same("8 MISSING no closure at all", "violation:scorable-obligation-missing:1")

-- 9 tombstone note
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-tomb\n    verifiable_closure: litmus:pin\n    context: this row tombstones the old obligation\n", "committed")
same("9 NOTE a scorable row that tombstones is noted outside the monotone regime", "ok:")

-- 10 fold correction: a new fragment repeats a packet another fragment pins
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: base-row-scorable\n    status: in_progress\n", "committed")
same("10 CORRECTION the obligation comes from another fragment: accepted on the folded packet", "ok:")

-- 11-12 arrival channels
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-staged\n", "staged")
same("11 STAGED an added-and-staged fragment is judged", "violation:scorable-obligation-missing:1")
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-untracked\n    verifiable_closure: litmus:u\n", "untracked")
same("12 UNTRACKED a wholly untracked fragment is judged", "ok:")

-- 13 plan_index channel, and a non-packets channel that must be ignored
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-pi\n    verifiable_closure: litmus:p\nstatus:\n  - packet_id: not-a-row\n    field: status\n", "committed")
same("13 CHANNELS rows under status: are not packets", "ok:scorable-obligations:1 checked")

-- 14 two files, details in file order
frag("20300101t000000z-b.yaml", "packets:\n  - packet_id: row-b\n", "committed")
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-a\n", "committed")
same("14 ORDER two failing files report in sorted order", "violation:scorable-obligation-missing:2")

-- 15 awk's carried state: a deep-indented packet_id after a scorable row
frag("20300101t000000z-a.yaml", "packets:\n  - packet_id: row-first\n    verifiable_closure: litmus:first\n      - packet_id: row-deep\n", "committed")
same("15 STATE a deep-indented packet_id is parsed the way awk does", nil)

-- 16 the parse-failure witness: an obligation the block parser cannot capture
frag("20300101t000000z-a.yaml", "packets:\n- packet_id: row-noindent\n  status: ready\n      verifiable_closure: litmus:hidden\n", "committed")
same("16 WITNESS a closure the parser misses is a parse failure, never 'says nothing'", nil)

-- 17 a fragment without a packets: line is not counted
frag("20300101t000000z-a.yaml", "events:\n  - packet_id: x\n    event: {type: note}\n", "committed")
same("17 SKIP a fragment with no packets: line counts nothing", "skip:no-new-packets")

T:finish()
