#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2871-k7rd
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-spec-index-cadence.lua — the spec index rebuilds on commit only where a
-- measured delta-embed fits the host's commit cadence, else on push, and skips
-- a commit the index does not cover. Hermetic: scratch repos with pinned
-- commit times, synthetic timing logs, a stub ensure. No model, network or GPU.
--
--   1  FAST      fast deltas + frequent commits            -> on-commit
--   1n MARGIN    p90 under the interval but not by 2x       -> on-push:slow-delta
--   2  SLOW      slow deltas                                -> on-push:slow-delta
--   2n FULL      slow FULL builds are not deltas            -> on-push:too-little-history
--   3  HISTORY   4 deltas                                   -> on-push:too-little-history:deltas=4/5
--   3n ENOUGH    5 deltas                                   -> on-commit
--   4  SKIP      a plan/index.d-only commit                 -> skip:…:no-indexed-change
--   4n COVERED   a scripts/*.sh commit                      -> decided, not skipped
--   4d DELETED   deleting a covered file counts             -> decided, not skipped
--   5  OPTOUT    TILLANDSIAS_SPEC_INDEX_ON_COMMIT=0         -> on-push:opted-out
--   5n OPTIN     the same host without it                   -> on-commit
--   H1 HOOK-SKIP the post-commit body on a plan-only commit logs the skip and runs no ensure
--   H1n HOOK-RUN on a covered commit of a fast host it runs the ensure
--   H2 HOOK-OPT  the opt-out env stops the hook's ensure
--   H3 PUSH      --on-push runs the ensure without asking the decider
--   H4 RECORD    a built delta appends "<start> <end> <todo> <total>" to .delta-timings
--
-- Verdict: ok:spec-index-cadence:<n> arms | violation:…

local fixture = require "common.fixture"
local T = fixture.new("spec-index-cadence")
local ROOT = fixture.repo_root()
local PLAN = fixture.named_plan_binary() or fixture.plan_binary()
if not PLAN or PLAN == "" then T:refuse("no-plan-binary", "set TILLANDSIAS_PLAN_BIN") end
local DECIDER = ROOT .. "/scripts/lua/spec-index-cadence.lua"
local SCRUB = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" }
local BASE = 1700000000

local function commit(repo, path, body, at, delete)
    if delete then T:must{ "git", "-C", repo.abs, "rm", "-q", path }
    else
        local dir = path:match("^(.*)/[^/]+$")
        if dir then fs.mkdir(repo.rel .. "/" .. dir) end
        fs.write(repo.rel .. "/" .. path, body)
        T:must{ "git", "-C", repo.abs, "add", path }
    end
    local d = "@" .. tostring(at) .. " +0000"
    T:must{ "git", "-C", repo.abs, "commit", "-q", "-m", "c " .. path, env = { GIT_COMMITTER_DATE = d, GIT_AUTHOR_DATE = d,
        PATH = env.get("PATH"), HOME = env.get("HOME") } }
end

-- n commits `gap` seconds apart, each touching a covered shell file; then `last`.
local function history(n, gap, last)
    local repo = T:git_repo()
    local at = BASE
    for k = 1, n do at = at + gap; commit(repo, "scripts/s" .. k .. ".sh", "#!/bin/sh\necho " .. k .. "\n", at) end
    if last then at = at + gap; commit(repo, last.path, last.body or "x: 1\n", at, last.delete) end
    return repo
end

local function timings(dir, durs, full)
    local t = {}
    for k, d in ipairs(durs) do
        local s = BASE + k * 1000
        t[#t + 1] = string.format("%d %d %d %d", s, s + d, full and 500 or 7, 500)
    end
    local p = dir.rel .. "/timings"
    fs.write(p, table.concat(t, "\n") .. "\n")
    return dir.abs .. "/timings"
end

local function decide(repo, tfile, extra)
    local e = { TILLANDSIAS_SCRIPT_RUNNER_BIN = PLAN, PATH = env.get("PATH"), HOME = env.get("HOME") }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = T:run{ PLAN, "script", "run", DECIDER, "--", "--root", repo.abs, "--timings", tfile or "",
        env = e, env_unset = SCRUB, timeout_ms = 60000 }
    return text.trim(((r.stdout or ""):match("([^\n]*)\n?$")) or "")
end

local W = T:scratch("t")
local FAST = { 10, 12, 11, 9, 14, 10, 13 }        -- p90 14
local SLOW = { 300, 280, 320, 310, 290, 305, 315 } -- p90 320

local frequent = history(8, 60)                    -- interval p50 60
local o = decide(frequent, timings(W, FAST))
T:arm("1 FAST fast deltas + frequent commits rebuild on commit", o == "ok:spec-index-cadence:on-commit:p90=14:interval=60", o)

local W2 = T:scratch("t2")
o = decide(frequent, timings(W2, { 40, 38, 35, 39, 40 }))
T:arm("1n MARGIN a p90 under the interval but not by CADENCE_MARGIN waits for the push",
    o == "ok:spec-index-cadence:on-push:slow-delta:p90=40:interval=60", o)

local W3 = T:scratch("t3")
o = decide(frequent, timings(W3, SLOW))
T:arm("2 SLOW slow deltas rebuild on push only", o == "ok:spec-index-cadence:on-push:slow-delta:p90=320:interval=60", o)

local W4 = T:scratch("t4")
o = decide(frequent, timings(W4, SLOW, true))
T:arm("2n FULL full builds are not delta samples", o == "ok:spec-index-cadence:on-push:too-little-history:deltas=0/5:intervals=8/5", o)

local W5 = T:scratch("t5")
o = decide(frequent, timings(W5, { 10, 10, 10, 10 }))
T:arm("3 HISTORY too little history defaults to on-push and says why",
    o == "ok:spec-index-cadence:on-push:too-little-history:deltas=4/5:intervals=8/5", o)
local W6 = T:scratch("t6")
o = decide(frequent, timings(W6, { 10, 10, 10, 10, 10 }))
T:arm("3n ENOUGH five deltas are enough to decide", o == "ok:spec-index-cadence:on-commit:p90=10:interval=60", o)

local tf = timings(T:scratch("t7"), FAST)
local planonly = history(8, 60, { path = "plan/index.d/20261214t000000z-x.yaml" })
o = decide(planonly, tf)
T:arm("4 SKIP a plan/index.d-only commit is skipped", o == "skip:spec-index-cadence:no-indexed-change:1-files", o)
o = decide(history(8, 60, { path = "scripts/extra.sh", body = "#!/bin/sh\necho extra\n" }), tf)
T:arm("4n COVERED a commit to an indexed file is decided, not skipped", o:match("^ok:spec%-index%-cadence:on%-commit:") ~= nil, o)
o = decide(history(8, 60, { path = "scripts/s3.sh", delete = true }), tf)
T:arm("4d DELETED deleting an indexed file is decided, not skipped", o:match("^ok:spec%-index%-cadence:on%-commit:") ~= nil, o)

o = decide(frequent, tf, { TILLANDSIAS_SPEC_INDEX_ON_COMMIT = "0" })
T:arm("5 OPTOUT the opt-out env disables on-commit", o == "ok:spec-index-cadence:on-push:opted-out", o)
o = decide(frequent, tf, { TILLANDSIAS_SPEC_INDEX_ON_COMMIT = "1" })
T:arm("5n OPTIN without the opt-out the same host rebuilds on commit", o:match("^ok:spec%-index%-cadence:on%-commit:") ~= nil, o)

-- ── the hook: a scratch checkout carrying the real hook, probe and decider, and a stub ensure ──
local STUB = [[#!/usr/bin/env bash
D="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" = --where ]; then echo "spec-index:root=$D/.idx"; exit 0; fi
echo ran >> "$D/.ensure-ran"
echo "spec-index:delta reused=493 embed=7 of 500" >&2
echo "ok:spec-index:built:500"
]]
local function hook_repo(fast)
    local repo = history(8, 60)
    for _, f in ipairs({ "scripts/hooks/post-commit-expert-refresh.sh", "scripts/plan-binary-probe.sh", "scripts/lua/spec-index-cadence.lua" }) do
        fs.mkdir(repo.rel .. "/" .. f:match("^(.*)/[^/]+$"))
        fs.write(repo.rel .. "/" .. f, fs.read(f) or "")
    end
    fs.write(repo.rel .. "/scripts/spec-index-ensure.sh", STUB)
    fs.mkdir(repo.rel .. "/plan"); fs.write(repo.rel .. "/plan/index.yaml", "packets: []\n")
    fs.write(repo.rel .. "/.gitignore", ".idx/\n.ensure-ran\n")
    T:must{ "chmod", "+x", repo.abs .. "/scripts/spec-index-ensure.sh" }
    T:must{ "git", "-C", repo.abs, "add", "-A" }
    local d = "@" .. tostring(BASE + 9 * 60) .. " +0000"
    T:must{ "git", "-C", repo.abs, "commit", "-q", "-m", "tooling", env = { GIT_COMMITTER_DATE = d, GIT_AUTHOR_DATE = d,
        PATH = env.get("PATH"), HOME = env.get("HOME") } }
    fs.mkdir(repo.rel .. "/.idx")
    if fast then
        local t = {}
        for k, dur in ipairs(FAST) do t[#t + 1] = string.format("%d %d 7 500", BASE + k * 1000, BASE + k * 1000 + dur) end
        fs.write(repo.rel .. "/.idx/.delta-timings", table.concat(t, "\n") .. "\n")
    end
    return repo
end
local function hook(repo, args, extra)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_PLAN_BIN = PLAN,
        TILLANDSIAS_HOOK_LOG = repo.abs .. "/.idx/hook.log" }
    for k, v in pairs(extra or {}) do e[k] = v end
    -- The body forks and the runner reaps the process group when its child
    -- exits, so the wrapper stays until the fork's verdict reaches the log (or
    -- the ensure ran), then half a second for the timing record.
    fs.write(repo.rel .. "/.idx/wrap.sh", 'bash "$@"; D="$(dirname "$0")"; for _ in $(seq 40); do '
        .. '{ grep -q spec-index-cadence "$D/hook.log" 2>/dev/null || [ -f "$D/../.ensure-ran" ]; } && break; sleep 0.25; done; sleep 0.5\n')
    local argv = { fixture.posix_shell(), repo.abs .. "/.idx/wrap.sh", repo.abs .. "/scripts/hooks/post-commit-expert-refresh.sh" }
    for _, x in ipairs(args or {}) do argv[#argv + 1] = x end
    argv.cwd, argv.env, argv.env_unset, argv.timeout_ms = repo.abs, e, SCRUB, 60000
    T:run(argv)
    local log = fs.exists(repo.rel .. "/.idx/hook.log") and fs.read(repo.rel .. "/.idx/hook.log") or ""
    return log, fs.exists(repo.rel .. "/.ensure-ran")
end

local r1 = hook_repo(true)
commit(r1, "plan/index.d/20261214t000000z-y.yaml", "x: 1\n", BASE + 10 * 60)
local log, ran = hook(r1)
T:arm("H1 HOOK-SKIP a plan-only commit logs the skip and runs no ensure",
    log:find("skip:spec-index-cadence:no-indexed-change:1-files", 1, true) ~= nil and not ran, log)

local r2 = hook_repo(true)
commit(r2, "scripts/new.sh", "#!/bin/sh\necho new\n", BASE + 10 * 60)
log, ran = hook(r2)
T:arm("H1n HOOK-RUN a covered commit on a fast host runs the ensure",
    log:find("ok:spec-index-cadence:on-commit:", 1, true) ~= nil and ran, log)

local r3 = hook_repo(true)
commit(r3, "scripts/new.sh", "#!/bin/sh\necho new\n", BASE + 10 * 60)
log, ran = hook(r3, nil, { TILLANDSIAS_SPEC_INDEX_ON_COMMIT = "0" })
T:arm("H2 HOOK-OPT the opt-out env stops the on-commit ensure",
    log:find("ok:spec-index-cadence:on-push:opted-out", 1, true) ~= nil and not ran, log)

local r4 = hook_repo(false)
log, ran = hook(r4, { "--on-push" })
T:arm("H3 PUSH --on-push runs the ensure without the decider", ran and not log:find("spec-index-cadence", 1, true), log)
local rec = fs.exists(r4.rel .. "/.idx/.delta-timings") and fs.read(r4.rel .. "/.idx/.delta-timings") or ""
T:arm("H4 RECORD a built delta is appended to .delta-timings", rec:match("^%d+ %d+ 7 500\n$") ~= nil, rec)

T:finish()
