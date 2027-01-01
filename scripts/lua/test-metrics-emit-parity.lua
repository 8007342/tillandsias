#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR
-- @trace order:2804-rvnj, order:682-emvg, order:682-epud, order:765-dfry, order:1119-6wn6, order:1299-s2sv
-- inputs: scripts/cycle-metrics.sh scripts/metrics-log-path.sh crates/tillandsias-plan/src/metrics_emit.rs crates/tillandsias-plan/
--
-- test-metrics-emit-parity.lua — `tillandsias-plan metrics-emit <mode>` writes the same
-- record bytes as the cycle-metrics.sh --emit-<mode> it replaced (2804-rvnj), for all five
-- writers, and like it always exits 0. The emit block is deleted from the live script, so the
-- reference side is the PRE-PORT script read from git at PINNED_SH (a trunk commit that still
-- carries it) with the metrics-log-path.sh it sources, as test-portability-idioms pins its .sh.
-- Both sides get PROJECT_ROOT=<this checkout>, so they resolve one root. An unreachable pin (a
-- shallow clone) is a named skip, never a pass. Each side writes its own scratch log from the same
-- arguments; only the clock is masked (`"ts":"..."` and a minted cycle's stamp).
--
--   1 TIMING        every field, reproduced=yes, a run id -> identical
--   2 TIMING-DIRTY  quotes, backslash, a control byte, an empty step, a bad duration -> identical
--   3 CONTEXT       a measured transcript, and an absent one -> identical
--   4 BATCH         rows with every optional column, short and blank rows, a day-bound row -> identical
--   5 TOKENS        caller values written twice for one cycle: the second REPLACES -> identical
--   6 TOKENS-MINT   no cycle: a minted host-stamp cycle, sanitised label -> identical
--   7 FLOW          replace-on-retry, then cycle=- -> identical
--   8 ROOT /tmp     a log in the fallback dir (the /tmp branch of the root fields) -> identical
--   9 BEST-EFFORT   an unwritable log (a directory): both exit 0 and write nothing
--  10 NO-BINARY     timing-log.sh where no plan binary resolves (a host's first build):
--                   the record is skipped BY NAME on stderr, rc 0, nothing written
--                   (lenovinha's ruling 2026-12-11: named, never silent, no .sh fallback)
--
-- GRAMMAR ok:metrics-emit-parity:<n> arms | violation:metrics-emit-parity:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("metrics-emit-parity")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local SH = fixture.posix_shell()
local ROOT = fixture.repo_root()
local W = T:scratch("w")
local PINNED_SH = "86e8096ccb88511dde65c991d37faf0787cc6f76"
fs.mkdir(W.rel .. "/pinned"); fs.mkdir(W.rel .. "/pinned/scripts")
for _, f in ipairs({ "cycle-metrics.sh", "metrics-log-path.sh", "plan-binary-probe.sh" }) do
    local g = T:run{ "git", "-C", ROOT, "show", PINNED_SH .. ":scripts/" .. f, timeout_ms = 30000 }
    if g.code ~= 0 or (g.stdout or "") == "" then T:skip("pinned-sh-unreachable:" .. PINNED_SH .. ":" .. f) end
    fs.write(W.rel .. "/pinned/scripts/" .. f, g.stdout)
end
local PINNED_CM = W.abs .. "/pinned/scripts/cycle-metrics.sh"
local UNSET = { "TILLANDSIAS_*", "GIT_*", "PROJECT_ROOT" }

local function read(rel) local ok, s = pcall(fs.read, rel); return ok and s or "" end
local function mask(s)
    s = s:gsub('"ts":"[^"]*"', '"ts":"T"')
    s = s:gsub('%-(%d%d%d%d%d%d%d%dT%d%d%d%d%d%dZ)', "-STAMP")
    return s
end
local function diff(a, b)
    local la, lb = {}, {}
    for l in (a .. "\n"):gmatch("([^\n]*)\n") do la[#la + 1] = l end
    for l in (b .. "\n"):gmatch("([^\n]*)\n") do lb[#lb + 1] = l end
    for i = 1, math.max(#la, #lb) do
        if la[i] ~= lb[i] then return "sh[" .. tostring(la[i]) .. "] rust[" .. tostring(lb[i]) .. "]" end
    end
    return "same"
end

-- run one emit on both sides; `logvar` names the env the log goes in; `calls` is a
-- list of argument lists (run in order, so replace-on-retry can be exercised)
local function both(tag, mode, logvar, calls, opts)
    opts = opts or {}
    local d = W.rel .. "/" .. tag
    local da = W.abs .. "/" .. tag
    fs.mkdir(d)
    local res = {}
    for _, side in ipairs({ "sh", "rust" }) do
        local log = da .. "/" .. side .. (opts.logname or ".jsonl")
        if opts.prep then opts.prep(d, da, side) end
        local rcs = {}
        for _, args in ipairs(calls) do
            local e = { [logvar] = (opts.logpath and opts.logpath(da, side)) or log, PROJECT_ROOT = ROOT }
            for k, v in pairs(opts.env or {}) do e[k] = (type(v) == "function") and v(da, side) or v end
            local argv
            if side == "sh" then argv = { SH, PINNED_CM, "--emit-" .. mode }
            else argv = { PLAN, "metrics-emit", mode } end
            for _, a in ipairs(args) do argv[#argv + 1] = a end
            argv.env = e; argv.env_unset = UNSET; argv.timeout_ms = 60000; argv.stdin = opts.stdin
            local r = T:run(argv)
            rcs[#rcs + 1] = r.code
        end
        local rel = (opts.logpath and opts.logpath(d, side)) or (d .. "/" .. side .. (opts.logname or ".jsonl"))
        res[side] = { body = mask(read(rel)), rcs = rcs }
    end
    return res.sh, res.rust
end
local function rc0(x) for _, c in ipairs(x.rcs) do if c ~= 0 then return false end end return true end

-- 1
local s, r = both("timing", "timing", "TILLANDSIAS_TIMING_LOG",
    { { "host=h1", "step=step:build", "phase=compile", "duration_ms=1234", "exit=0", "reproduced=yes" } },
    { env = { TILLANDSIAS_TIMING_RUN_ID = "run.42:a-b" } })
T:arm("1 TIMING every field, reproduced, run id -> identical", s.body ~= "" and s.body == r.body and rc0(s) and rc0(r), diff(s.body, r.body))

-- 2
s, r = both("dirty", "timing", "TILLANDSIAS_TIMING_LOG", {
    { 'host=h"x', 'step=a\\b"c\tz', "phase=p", "duration_ms=12x", "exit=-1", "reproduced=maybe" },
    { "host=h", "step=", "duration_ms=5" } })
T:arm("2 TIMING-DIRTY quotes, backslash, control byte, empty step, bad numbers -> identical", s.body ~= "" and s.body == r.body, diff(s.body, r.body))

-- 3
fs.write(W.rel .. "/transcript.txt", "line one\nline two\nthree\n")
s, r = both("context", "context", "TILLANDSIAS_CONTEXT_LOG", {
    { "host=h", "cycle=c1", "transcript=" .. W.abs .. "/transcript.txt", "tools=7", "compactions=1" },
    { "host=h", "cycle=c2", "transcript=" .. W.abs .. "/absent.txt", "tools=x" } })
T:arm("3 CONTEXT a measured and an absent transcript -> identical", s.body:find('"transcript_bytes":24', 1, true) ~= nil and s.body == r.body, diff(s.body, r.body))

-- 4
local H = string.rep("a", 64)
local rows = table.concat({
    "step:a\tp\t100\t0\th\tpass\t3\t" .. H .. "\tdarwin\tspec.v1\t" .. H .. "\t150",
    "step:b\t\t7x\t2\t\tbogus\tx\tnothex\tBAD\tsp ec\t" .. H .. "z\tw",
    "\tp\t1\t0\th",
    "short\tonly",
    "",
    'q"uo\\te\tp\t86400000\t0\th',
    "step:c\tp\t009\t003\th",
}, "\n") .. "\n"
s, r = both("batch", "timing-batch", "TILLANDSIAS_TIMING_LOG", { {} }, { stdin = rows })
T:arm("4 BATCH optional columns, short/blank/day-bound rows -> identical", select(2, s.body:gsub("\n", "")) == 3 and s.body == r.body, diff(s.body, r.body))

-- 5
s, r = both("tokens", "tokens", "TILLANDSIAS_TOKENS_LOG", {
    { "host=h", "cycle=c1", "label=x", "main_ctx=10", "agents=1", "by_model=m" },
    { "host=h", "cycle=c2", "main_ctx=5" },
    { "host=h", "cycle=c1", "label=y", "main_ctx=20", "subagent_tokens=3", "main_ctx_cumulative=40" } })
T:arm("5 TOKENS a second write for one cycle replaces it -> identical", select(2, s.body:gsub("\n", "")) == 2 and s.body:find('"label":"y"', 1, true) ~= nil and s.body == r.body, diff(s.body, r.body))

-- 6
s, r = both("tokmint", "tokens", "TILLANDSIAS_TOKENS_LOG", { { "host=h 1", "label=a b,c", "by_model=x y" } })
T:arm("6 TOKENS-MINT no cycle: minted, sanitised -> identical", s.body:find("STAMP", 1, true) ~= nil and s.body == r.body, diff(s.body, r.body))

-- 7
s, r = both("flow", "flow", "TILLANDSIAS_CYCLE_FLOW_LOG", {
    { "host=h", "cycle=c1", "batch_epic=e", "batch_seed=s", "batch_size=3", "claimed=2", "commits=x" },
    { "host=h", "cycle=c1", "batch_epic=e2", "completed=1" },
    { "host=h", "cycle=-", "filed=4" } })
T:arm("7 FLOW replace-on-retry, then cycle=- -> identical", select(2, s.body:gsub("\n", "")) == 2 and s.body:find('"batch_epic":"e2"', 1, true) ~= nil and s.body == r.body, diff(s.body, r.body))

-- 8
s, r = both("root", "timing", "TILLANDSIAS_TIMING_LOG", { { "host=h", "step=s", "duration_ms=1" } }, {
    logpath = function(dir, side) return dir .. "/fb-" .. side .. "/tillandsias-timing.jsonl" end,
    prep = function(d, _, side) fs.mkdir(d .. "/fb-" .. side) end,
    env = { TILLANDSIAS_METRICS_FALLBACK_DIR = function(da, side) return da .. "/fb-" .. side end } })
T:arm("8 ROOT a fallback-dir log takes the /tmp branch -> identical", s.body:find("fallback_reason", 1, true) ~= nil and s.body == r.body, diff(s.body, r.body))

-- 9
s, r = both("unwritable", "timing", "TILLANDSIAS_TIMING_LOG", { { "host=h", "step=s" } }, {
    logpath = function(dir, side) return dir .. "/dir-" .. side end,
    prep = function(d, _, side) fs.mkdir(d .. "/dir-" .. side) end })
T:arm("9 BEST-EFFORT an unwritable log: both exit 0", rc0(s) and rc0(r), "sh=" .. table.concat(s.rcs, ",") .. " rust=" .. table.concat(r.rcs, ","))

-- 10
local NB = T:scratch("nobin")
fs.mkdir(NB.rel .. "/scripts")
for _, f in ipairs({ "timing-log.sh", "plan-binary-probe.sh" }) do fs.write(NB.rel .. "/scripts/" .. f, fs.read("scripts/" .. f)) end
fs.write(NB.rel .. "/emit.sh", '. "$1/timing-log.sh"\nt=$(timing_now_ms)\ntiming_emit step:first build "$t" 0\necho "rc=$?"\n')
local nb = T:run{ SH, NB.abs .. "/emit.sh", NB.abs .. "/scripts", cwd = NB.abs, timeout_ms = 60000,
    env = { PATH = "/usr/bin:/bin", HOME = env.get("HOME") or "/tmp", TILLANDSIAS_TIMING_LOG = NB.abs .. "/t.jsonl" },
    env_unset = { "TILLANDSIAS_PLAN_BIN", "TILLANDSIAS_SCRIPT_RUNNER_BIN", "CARGO_TARGET_DIR", "GIT_*" } }
T:arm("10 NO-BINARY timing-log.sh names the skip, rc 0, writes nothing",
    nb.code == 0 and (nb.stdout or ""):find("rc=0", 1, true) ~= nil
        and (nb.stderr or ""):find("timing: record skipped: no plan binary yet (step:first)", 1, true) ~= nil
        and read(NB.rel .. "/t.jsonl") == "",
    "rc=" .. tostring(nb.code) .. " out=" .. tostring(nb.stdout) .. " err=" .. tostring(nb.stderr))

T:finish()
