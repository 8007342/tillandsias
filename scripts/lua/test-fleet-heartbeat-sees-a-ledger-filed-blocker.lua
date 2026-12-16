-- @env PATH HOME
-- @trace order:1196-5hva, order:2901-25p5, spec:observability-metrics
--
-- test-fleet-heartbeat-sees-a-ledger-filed-blocker.lua — fleet-heartbeat.lua sorts hosts into
-- healthy/wedged/blocked/dead, and the names are instructions: WEDGED means "adjudicate its
-- worktree", BLOCKED means "read the record it filed". Arms 1-9 are the .sh fixture's (its
-- subject became Lua in 2901-25p5); 10-21 reach the other buckets and the ledger's corners.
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
local SCRIPT = "scripts/lua/fleet-heartbeat.lua"
if not fs.exists(SCRIPT) then verdict.emit("skip:fleet-heartbeat:script absent", 3) end
local PB = fixture.plan_binary()
if PB == "" then verdict.emit("could-not-run:fleet-heartbeat:no-plan-binary", 3) end

local pass, fail = 0, 0
local function ok(s) pass = pass + 1; out.line("  PASS  " .. s) end
local function bad(s) fail = fail + 1; out.line("  FAIL  " .. s) end
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end
local function probe_lines(s)
    local t = {}
    for _, l in ipairs(text.lines(s or "")) do if has(l, "probe") then t[#t + 1] = l end end
    return table.concat(t, "\n")
end

local function iso(hours) return os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - math.floor(hours * 3600)) end
local OLD_ISO = iso(40)
local GIT_ENV_UNSET = { "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL" }

-- scaffold(name, blocked): a repo whose host `probe` attested LONG ago and committed JUST NOW,
-- the alive-and-failing shape that lands in the wedged branch.
-- author: who commits just now (probe by default). fail: the stub subcommand that exits 1.
local function scaffold(name, blocked, author, fail)
    local d = T:scratch(name)
    for _, p in ipairs{ "plan/index.d", "plan/issues", "plan/mo-full-attestations.d" } do fs.mkdir(d.rel .. "/" .. p) end
    fs.write(d.rel .. "/plan/mo-full-attestations.d/probe.md", "## " .. OLD_ISO .. "\nattested\n")
    -- A stub plan binary: the roster, the capability matrix, and the folded blocked set.
    fs.write(d.rel .. "/plan-stub", table.concat({
        "#!/usr/bin/env bash",
        'case "$*" in',
        "  " .. (fail or "never-a-subcommand") .. "*) exit 1 ;;",
        [[  *"capability-matrix --hosts"*) printf 'probe\tcpu\tnone\n' ;;]],
        [[  *"capability-matrix"*)         printf 'host:probe\tlocus:bare-metal\tkind:linux\tderived_tier:cpu\n  schedulable: cpu/container/ollama\n' ;;]],
        [[  *"query --status blocked"*)    printf '%s\n' ']] .. (blocked or "") .. [[' ;;]],
        "esac",
        "exit 0",
    }, "\n") .. "\n")
    T:must{ "chmod", "+x", d.abs .. "/plan-stub" }
    T:must{ "git", "init", "-q", d.abs }
    T:must{ "git", "-C", d.abs, "config", "user.email", (author or "probe") .. "@fixture" }
    T:must{ "git", "-C", d.abs, "config", "user.name", author or "probe" }
    T:must{ "git", "-C", d.abs, "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty",
        "-m", "recent activity", env_unset = GIT_ENV_UNSET }
    return d
end

-- A ledger packet carrying a blocked_by token: a colon-bearing token is a CAPABILITY, a bare
-- token is a HOST identity; both are accepted (operator, 2026-09-15, "use both: CRDT style").
local function add_ledger_block(d, packet_id, order, token)
    fs.write(d.rel .. "/plan/index.d/20260915t000000z-block-" .. order .. ".yaml",
        "packets:\n  - packet_id: " .. packet_id .. "\n    order: " .. order ..
        "\n    status: blocked\n    blocked_by: " .. token .. '\n    ts: "2026-09-15T00:00:00Z"\n')
end

local function run_hb(d, extra)
    local e = { TILLANDSIAS_PLAN_BIN = d.abs .. "/plan-stub" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = T:run{ PB, "script", "run", ROOT .. "/" .. SCRIPT, cwd = d.abs, env = e, timeout_ms = 120000 }
    return r.stdout or "", r.code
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

out.line("arm 6 — NEGATIVE CONTROL: when the ledger cannot be folded, the ledger source is OFF and says so")
D = scaffold("nofold", "42-abcd", nil, "query")
add_ledger_block(D, "some-packet", "42-abcd", "kind:linux")
local OUT6, CODE6 = run_hb(D)
if has(OUT6, "BLOCKED") then bad("invented a blocker with no way to fold the ledger — unverifiable fragments must not be believed")
elseif CODE6 == 1 and has(OUT6, "degraded:fleet-heartbeat:0/1/0/0/0:ledger-not-read") then
    ok("ledger source disabled, and the verdict names it; markdown source stands alone")
else bad("an unread ledger was not named: " .. OUT6) end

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

local function expect(label, o, ...)
    for _, want in ipairs({ ... }) do
        if not has(o, want) then bad(label .. ": no '" .. want .. "' in " .. o); return end
    end
    ok(label)
end
local function attest(d, host, hours) fs.write(d.rel .. "/plan/mo-full-attestations.d/" .. host .. ".md", "## " .. iso(90) .. "\nx\n## " .. iso(hours) .. "\nx\n") end
local function fragment(d, n, body) fs.write(d.rel .. "/plan/index.d/" .. n .. ".yaml", body) end
local function event(id, ts) return "events:\n  - packet_id: p\n    ts: \"" .. ts .. "\"\n    agent_id: " .. id .. "\n" end

out.line("arm 10 — the healthy bucket, from the NEWEST attestation in the file")
D = scaffold("healthy", "")
attest(D, "probe", 5.5)
expect("attested 5h30m ago is healthy", run_hb(D), "probe                    5h30m\n", "ok:fleet-heartbeat:1/0/0/0/0")
expect("the window is configurable", run_hb(D, { TILLANDSIAS_HEARTBEAT_SILENT_MINS = "60" }), "WEDGED, alive and failing", ":0/1/0/0/0")

out.line("arm 11 — attesting with its own record still open stays healthy and names the record (872-c9nd)")
fs.write(D.rel .. "/plan/issues/probe-wedge.md", "- Status: blocked\n")
expect("open record beside a healthy host", run_hb(D), "still OPEN: plan/issues/probe-wedge.md", "ok:fleet-heartbeat:1/0/0/0/0")

out.line("arm 12 — no attestation and no activity is dead, or BLOCKED when it filed why")
D = scaffold("dead", "", "somebody")
expect("silent with no record is dead", run_hb(D), "40h00m  <-- SILENT", ":0/0/0/1/0")
fs.write(D.rel .. "/plan/issues/probe-wedge.md", "- Status: done\n")
expect("a closed record explains nothing", run_hb(D), ":0/0/0/1/0")
fs.write(D.rel .. "/plan/issues/probe-wedge.md", "- status: Blocked on x\n")
expect("silent with an open record is blocked", run_hb(D), "40h00m  <-- BLOCKED (it said so): plan/issues/probe-wedge.md", ":0/0/1/0/0")

out.line("arm 13 — a declared ledger event is activity when git authorship names nobody (872-k4pv)")
D = scaffold("declared", "", "somebody")
fragment(D, "a", event("linux-probe-claude-20261216t000000z", iso(2)))
expect("declared two hours ago is WEDGED", run_hb(D), "BUT ACTIVE 2h00m ago  <-- WEDGED", ":0/1/0/0/0")
fragment(D, "a", event("linux-probex-claude-20261216t000000z", iso(2)) .. "    note: agent_id of linux-probe-claude-1\n")
expect("a longer name and a prose mention declare nothing", run_hb(D), ":0/0/0/1/0")

out.line("arm 14 — a host that never attested is never, active or not")
D = scaffold("never", "")
T:must{ "rm", "-f", D.abs .. "/plan/mo-full-attestations.d/probe.md" }
expect("active", run_hb(D), "ALIVE, NOT ATTESTING", ":0/0/0/0/1")

out.line("arm 15 — a host in the attestations but not in the matrix is still reported")
D = scaffold("offmatrix", "")
attest(D, "stranger", 1)
fs.write(D.rel .. "/plan/mo-full-attestations.d/README.md", "about\n")
local OUT15 = run_hb(D)
expect("stranger is listed", OUT15, "stranger                 1h00m\n", "ok:fleet-heartbeat:1/1/0/0/0")
if has(OUT15, "README") then bad("README.md was read as a host") else ok("README.md is not a host") end

out.line("arm 16 — a later correction of blocked_by wins, whichever file it is in")
D = scaffold("lww", "42-abcd")
add_ledger_block(D, "some-packet", "42-abcd", "probe")
fragment(D, "00-correction", 'events:\n  - packet_id: some-packet\n    field: blocked_by\n    value: other-box\n    ts: "2026-09-16T00:00:00Z"\n')
expect("the newer value names another host", run_hb(D), "WEDGED", ":0/1/0/0/0")
fragment(D, "00-correction", 'events:\n  - packet_id: some-packet\n    field: blocked_by\n    value: "other-box, kind:linux"\n    ts: "2026-09-16T00:00:00Z"\n')
expect("one of several tokens is enough", run_hb(D), "ledger packet 42-abcd (blocked_by: kind:linux)")

out.line("arm 17 — the base ledger and a [list] are read too")
D = scaffold("base", "42-abcd")
fs.write(D.rel .. "/plan/index.yaml", "packets:\n  - packet_id: some-packet\n    order: 42-abcd\n    blocked_by: [9999-zzzz, tier:cpu]\n")
expect("named from plan/index.yaml", run_hb(D), "ledger packet 42-abcd (blocked_by: tier:cpu)", ":0/0/1/0/0")

out.line("arm 18 — no host at all is could-not-run, not 0/0/0/0/0")
D = scaffold("nohosts", "", nil, "capability-matrix")
T:must{ "rm", "-f", D.abs .. "/plan/mo-full-attestations.d/probe.md" }
local OUT18, CODE18 = run_hb(D)
if CODE18 == 3 and has(OUT18, "could-not-run:fleet-heartbeat:no-hosts") and not has(OUT18, "0/0/0/0/0") then ok("refused to count nobody")
else bad("an empty roster was counted: " .. OUT18) end

out.line("arm 19 — ages are right across a year start and a leap day")
D = scaffold("dates", "", "somebody")
for stamp, at in pairs({ ["2026-01-15T00:00:00Z"] = 1768435200, ["2024-02-29T12:00:00Z"] = 1709208000, ["2024-03-01T00:00:00Z"] = 1709251200 }) do
    fs.write(D.rel .. "/plan/mo-full-attestations.d/probe.md", "## " .. stamp .. "\n")
    local before = (os.time() - at) // 3600
    local o = run_hb(D)
    local after = (os.time() - at) // 3600
    if has(o, " " .. before .. "h") or has(o, " " .. after .. "h") then ok(stamp) else bad(stamp .. " wanted " .. before .. "h: " .. o) end
end

out.line("arm 20 — the later of commit and event is the activity")
D = scaffold("both", "")
T:must{ "git", "-C", D.abs, "-c", "commit.gpgsign=false", "commit", "-q", "--amend", "--allow-empty", "-m", "old",
    env = { GIT_COMMITTER_DATE = iso(30) }, env_unset = GIT_ENV_UNSET }
expect("an old commit alone is dead", run_hb(D), ":0/0/0/1/0")
fragment(D, "a", event("linux-probe-claude-20261216t000000z", iso(3)))
expect("a newer event counts", run_hb(D), "BUT ACTIVE 3h00m ago", ":0/1/0/0/0")

out.line("arm 21 — another host's issue record explains nothing here")
D = scaffold("otherrecord", "")
fs.write(D.rel .. "/plan/issues/stranger-wedge.md", "- Status: blocked\n")
expect("still WEDGED", run_hb(D), "WEDGED", ":0/1/0/0/0")

out.line("")
out.line("fleet-heartbeat ledger blocker: " .. pass .. " passed, " .. fail .. " failed")
T:cleanup()
if fail > 0 then verdict.emit("violation:fleet-heartbeat-ledger-blocker:" .. fail, 1) end
verdict.emit("ok:fleet-heartbeat-ledger-blocker:" .. pass, 0)
