#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1196-5hva, spec:observability-metrics
--
-- test-fleet-heartbeat-sees-a-ledger-filed-blocker.lua — fleet-heartbeat.sh sorts hosts into
-- healthy/wedged/blocked/dead, and the names are instructions: WEDGED means "adjudicate its
-- worktree", BLOCKED means "read the record it filed". Ported from the .sh of the same name; same
-- arms, same lines, same verdict line.
--
-- TWO DEFECTS, both covered (1196-5hva):
--   1. the blocked source was a `- Status: blocked` line in plan/issues markdown, unreachable
--      because hosts record blockers as ledger packets now;
--   2. the WEDGED branch returned before the blocked branch, so a host that keeps COMMITTING
--      (filing what blocked you is a commit) never reached the blocker lookup.
--
-- Hermetic: every arm builds a throwaway repo in the fixture kit's scratch dir with its own plan/
-- tree, its own git history, and a STUB plan binary injected through TILLANDSIAS_PLAN_BIN.
-- THE ARMS THAT MATTER ARE THE NEGATIVE CONTROLS (3, 4, 6, 7b, 8): a detector that resurrects
-- stale blocks, or invents them when it cannot fold the ledger, is worse than silence.
--
-- Usage: tillandsias-plan script run scripts/lua/test-fleet-heartbeat-sees-a-ledger-filed-blocker.lua
-- Verdict: ok:fleet-heartbeat-ledger-blocker:<n> | violation:fleet-heartbeat-ledger-blocker:<f>
--          | skip:fleet-heartbeat:<reason>

local fixture = require "common.fixture"
local T = fixture.new("fleet-heartbeat-ledger-blocker")
local ROOT = fixture.repo_root()
local SCRIPT = "scripts/fleet-heartbeat.sh"
if not fs.exists(SCRIPT) then verdict.emit("skip:fleet-heartbeat:script absent", 3) end
local BASH = fixture.which("bash")
if not BASH or BASH == "" then verdict.emit("skip:fleet-heartbeat:no bash", 3) end
local SUBJECT, PROBE = fs.read(SCRIPT), fs.read("scripts/plan-binary-probe.sh")

local pass, fail = 0, 0
local function ok(s) pass = pass + 1; out.line("  PASS  " .. s) end
local function bad(s) fail = fail + 1; out.line("  FAIL  " .. s) end
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end
local function probe_lines(s)
    local t = {}
    for _, l in ipairs(text.lines(s or "")) do if has(l, "probe") then t[#t + 1] = l end end
    return table.concat(t, "\n")
end

local OLD_ISO = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 40 * 3600)
local GIT_ENV_UNSET = { "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL" }

-- scaffold(name, blocked): a repo whose host `probe` attested LONG ago and committed JUST NOW,
-- the alive-and-failing shape that lands in the wedged branch.
local function scaffold(name, blocked)
    local d = T:scratch(name)
    for _, p in ipairs{ "scripts", "plan/index.d", "plan/issues", "plan/mo-full-attestations.d" } do fs.mkdir(d.rel .. "/" .. p) end
    fs.write(d.rel .. "/scripts/fleet-heartbeat.sh", SUBJECT)
    fs.write(d.rel .. "/scripts/plan-binary-probe.sh", PROBE)
    fs.write(d.rel .. "/plan/mo-full-attestations.d/probe.md", "## " .. OLD_ISO .. "\nattested\n")
    -- A stub plan binary: the roster, the capability matrix, and the folded blocked set.
    fs.write(d.rel .. "/plan-stub", table.concat({
        "#!/usr/bin/env bash",
        'case "$*" in',
        [[  *"capability-matrix --hosts"*) printf 'probe\tcpu\tnone\n' ;;]],
        [[  *"capability-matrix"*)         printf 'host:probe\tlocus:bare-metal\tkind:linux\tderived_tier:cpu\n  schedulable: cpu/container/ollama\n' ;;]],
        [[  *"query --status blocked"*)    printf '%s\n' ']] .. (blocked or "") .. [[' ;;]],
        "esac",
        "exit 0",
    }, "\n") .. "\n")
    T:must{ "chmod", "+x", d.abs .. "/plan-stub" }
    T:must{ "git", "init", "-q", d.abs }
    T:must{ "git", "-C", d.abs, "config", "user.email", "probe@probe" }
    T:must{ "git", "-C", d.abs, "config", "user.name", "probe" }
    T:must{ "git", "-C", d.abs, "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty",
        "-m", "recent activity by probe", env_unset = GIT_ENV_UNSET }
    return d
end

-- A ledger packet carrying a blocked_by token: a colon-bearing token is a CAPABILITY, a bare
-- token is a HOST identity; both are accepted (operator, 2026-09-15, "use both: CRDT style").
local function add_ledger_block(d, packet_id, order, token)
    fs.write(d.rel .. "/plan/index.d/20260915t000000z-block-" .. order .. ".yaml",
        "packets:\n  - packet_id: " .. packet_id .. "\n    order: " .. order ..
        "\n    status: blocked\n    blocked_by: " .. token .. '\n    ts: "2026-09-15T00:00:00Z"\n')
end

local function run_hb(d, stub)
    local spec = { BASH, "scripts/fleet-heartbeat.sh", cwd = d.abs, timeout_ms = 120000 }
    if stub == false then
        spec.env, spec.env_unset = { PATH = "/usr/bin:/bin" }, { "TILLANDSIAS_PLAN_BIN" }
    else
        spec.env = { TILLANDSIAS_PLAN_BIN = d.abs .. "/plan-stub" }
    end
    return T:run(spec).stdout or ""
end

out.line("arm 1 — a LEDGER-filed blocker, on a host that is alive and committing, reads BLOCKED")
local D = scaffold("ledger", "42-abcd")
add_ledger_block(D, "some-packet", "42-abcd", "kind:linux")
local OUT = run_hb(D)
if has(OUT, "BLOCKED, alive and failing") then
    ok("named BLOCKED and still shown as alive and failing")
elseif has(OUT, "WEDGED") then
    bad("still WEDGED — the wedged branch is answering before the blocker is consulted (1196-5hva defect 2)")
else
    bad("unexpected classification: " .. probe_lines(OUT))
end
if has(OUT, "42-abcd") then ok("the line names the packet, so the reader gets the blocker instead of a hunt")
else bad("the blocker is not named in the host's line") end

out.line("arm 2 — the verdict line counts it in the blocked bucket, not wedged")
local counted, okline = false, {}
for _, l in ipairs(text.lines(OUT)) do
    if l:find("^ok:fleet%-heartbeat:%d+/0/1/") then counted = true end
    if l:find("^ok:fleet%-heartbeat:") then okline[#okline + 1] = l end
end
if counted then ok("ok:fleet-heartbeat:*/0/1/* — zero wedged, one blocked")
else bad("bucket counts wrong: " .. table.concat(okline, "\n")) end

out.line("arm 3 — NEGATIVE CONTROL: a block the fold has since lifted must NOT resurrect")
D = scaffold("stale", "")
add_ledger_block(D, "some-packet", "42-abcd", "kind:linux")
local OUT3 = run_hb(D)
if has(OUT3, "WEDGED") then ok("not blocked — the folded set is the authority, the fragment only attributes")
else bad("a lifted block came back from an immutable fragment: " .. probe_lines(OUT3)) end

out.line("arm 4 — NEGATIVE CONTROL: a host with NO blocker anywhere still reads WEDGED")
D = scaffold("nothing", "")
local OUT4 = run_hb(D)
if has(OUT4, "WEDGED, alive and failing") then ok("silence is still an unexplained wedge — the fix did not turn every host blocked")
else bad("a host with no blocker was reclassified: " .. probe_lines(OUT4)) end

out.line("arm 5 — the plan/issues markdown source still works (864-w7rc is not removed)")
D = scaffold("markdown", "")
fs.write(D.rel .. "/plan/issues/probe-wedge.md", "- Status: blocked\n")
local OUT5 = run_hb(D)
if has(OUT5, "BLOCKED") then ok("the markdown record is still honoured beside the ledger")
else bad("the original blocked source regressed: " .. probe_lines(OUT5)) end

out.line("arm 6 — NEGATIVE CONTROL: with NO plan binary, the ledger source is OFF")
D = scaffold("nobinary", "")
add_ledger_block(D, "some-packet", "42-abcd", "kind:linux")
local OUT6 = run_hb(D, false)
if has(OUT6, "BLOCKED") then bad("invented a blocker with no way to fold the ledger — unverifiable fragments must not be believed")
else ok("ledger source disabled without a plan binary; markdown source stands alone") end

out.line("arm 7 — a HOST NAME in blocked_by also matches (operator: use both, CRDT style)")
D = scaffold("hostname_tok", "42-abcd")
add_ledger_block(D, "some-packet", "42-abcd", "probe")
local OUT7 = run_hb(D)
if has(OUT7, "BLOCKED") then ok("a bare host token matched, beside the capability tokens")
else bad("a host-identity token did not match: " .. probe_lines(OUT7)) end

out.line("arm 7b — NEGATIVE CONTROL: ANOTHER host's name still matches nothing here")
D = scaffold("otherhost", "42-abcd")
add_ledger_block(D, "some-packet", "42-abcd", "some-other-box")
local OUT7B = run_hb(D)
if has(OUT7B, "BLOCKED") then bad("another machine's name explained this host's silence")
else ok("a different host's token does not match this host") end

out.line("arm 8 — a capability NO host answers yet matches nothing, and is not an error")
D = scaffold("future", "42-abcd")
add_ledger_block(D, "some-packet", "42-abcd", "schedulable:qpu")
local OUT8 = run_hb(D)
if has(OUT8, "BLOCKED") then bad("an unmatched capability was attributed to a host that does not answer it")
elseif has(OUT8, "WEDGED") then ok("unmatched capability matches nothing and classification continues normally")
else bad("unexpected: " .. probe_lines(OUT8)) end

out.line("arm 9 — a capability token OTHER than kind: also matches (vocabulary is not hardcoded)")
D = scaffold("sched", "42-abcd")
add_ledger_block(D, "some-packet", "42-abcd", "schedulable:cpu")
local OUT9 = run_hb(D)
if has(OUT9, "BLOCKED") then ok("schedulable: matched — the matcher reads whatever vocabulary the matrix publishes")
else bad("only kind: matched, so the vocabulary is effectively hardcoded: " .. probe_lines(OUT9)) end

out.line("")
out.line("fleet-heartbeat ledger blocker: " .. pass .. " passed, " .. fail .. " failed")
T:cleanup()
if fail > 0 then verdict.emit("violation:fleet-heartbeat-ledger-blocker:" .. fail, 1) end
verdict.emit("ok:fleet-heartbeat-ledger-blocker:" .. pass, 0)
