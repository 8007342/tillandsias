#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1196-5hva, order:2901-25p5, order:2902-fhfa, spec:observability-metrics
--
-- test-fleet-heartbeat-sees-a-ledger-filed-blocker.lua — fleet-heartbeat.lua sorts hosts into
-- healthy/wedged/blocked/dead, and the names are instructions: WEDGED means "adjudicate its
-- worktree", BLOCKED means "read the record it filed". Since 2902-fhfa a host is judged by the
-- signals it still writes; every repo here carries a 40 h old attestation that must not matter. Arms 1-9 are the .sh fixture's (its
-- subject became Lua in 2901-25p5); 10-25 reach the other buckets and the ledger's corners.
--
-- TWO DEFECTS, both covered (1196-5hva):
--   1. the blocked source was a `- Status: blocked` line in plan/issues markdown, unreachable
--      because hosts record blockers as ledger packets now;
--   2. the (then) WEDGED branch returned before the blocked branch, so a host that keeps COMMITTING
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

-- scaffold(name, blocked): a repo whose host `probe` attested LONG ago and committed JUST NOW.
-- author: who commits just now (probe by default). fail: the stub subcommand that exits 1.
-- claimed: the order the folded ledger says is in progress.
local function scaffold(name, blocked, author, fail, claimed)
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
        [[  *"query --status in_progress"*) printf '%s\n' ']] .. (claimed or "") .. [[' ;;]],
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
if has(OUT, "ago (commit author)  <-- BLOCKED (it said so)") then
    ok("named BLOCKED and still shown as active")
elseif has(OUT, "WEDGED") then
    bad("WEDGED answered before the blocker was consulted (1196-5hva defect 2)")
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
if has(OUT3, "ok:fleet-heartbeat:1/0/0/0/0") then ok("not blocked — the folded set is the authority, the fragment only attributes")
else bad("a lifted block came back from an immutable fragment: " .. probe_lines(OUT3)) end

out.line("arm 4 — NEGATIVE CONTROL: a committing host with no blocker is healthy, and never WEDGED (2902-fhfa)")
D = scaffold("nothing", "")
local OUT4 = run_hb(D)
if has(OUT4, "ok:fleet-heartbeat:1/0/0/0/0") and not has(OUT4, "WEDGED") then ok("active and explained by nothing is healthy, whatever its attestation's age")
else bad("a committing host was reclassified: " .. probe_lines(OUT4)) end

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
elseif CODE6 == 1 and has(OUT6, "degraded:fleet-heartbeat:1/0/0/0/0:ledger-not-read") then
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
elseif has(OUT8, "ok:fleet-heartbeat:1/0/0/0/0") then ok("unmatched capability matches nothing and classification continues normally")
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
local function attest(d, host, hours) fs.write(d.rel .. "/plan/mo-full-attestations.d/" .. host .. ".md", "## " .. iso(hours) .. "\nx\n") end
local function commit(d, subject, hours)
    T:must{ "git", "-C", d.abs, "-c", "commit.gpgsign=false", "commit", "-q", "--amend", "--allow-empty", "-m", subject,
        env = { GIT_COMMITTER_DATE = iso(hours) }, env_unset = GIT_ENV_UNSET }
end
-- A field correction as set-field writes it.
local function correction(pid, field, value, host, hours)
    return "status:\n  - packet_id: " .. pid .. "\n    field: " .. field .. "\n    value: " .. value ..
        "\n    ts: \"" .. iso(hours) .. "\"\n    host: " .. host .. "\n"
end
local function fragment(d, n, body) fs.write(d.rel .. "/plan/index.d/" .. n .. ".yaml", body) end
local function event(id, ts) return "events:\n  - packet_id: p\n    ts: \"" .. ts .. "\"\n    agent_id: " .. id .. "\n" end

out.line("arm 10 — the window, from the commit")
D = scaffold("window", "")
commit(D, "x", 5.5)
expect("active 5h30m ago is healthy", run_hb(D), "probe                    5h30m ago (commit author)\n", "ok:fleet-heartbeat:1/0/0/0/0")
expect("the window is configurable", run_hb(D, { TILLANDSIAS_HEARTBEAT_SILENT_MINS = "60" }), "<-- SILENT", ":0/0/0/1/0")
commit(D, "x", 23)
expect("23 h is inside the default window", run_hb(D), ":1/0/0/0/0")
commit(D, "x", 25)
expect("25 h is outside it", run_hb(D), ":0/0/0/1/0")

out.line("arm 11 — an attestation's age means nothing (2902-fhfa)")
attest(D, "probe", 1)
expect("attested an hour ago, quiet for 25: not healthy", run_hb(D), "25h00m ago (commit author)  <-- SILENT", ":0/0/0/1/0")

out.line("arm 12 — quiet is dead, or BLOCKED when it filed why")
fs.write(D.rel .. "/plan/issues/probe-wedge.md", "- Status: done\n")
expect("a closed record explains nothing", run_hb(D), ":0/0/0/1/0")
fs.write(D.rel .. "/plan/issues/probe-wedge.md", "- status: Blocked on x\n")
expect("quiet with an open record is blocked", run_hb(D), "25h00m ago (commit author)  <-- BLOCKED (it said so): plan/issues/probe-wedge.md", ":0/0/1/0/0")

out.line("arm 13 — a declared ledger event is activity when git authorship names nobody (872-k4pv)")
D = scaffold("declared", "", "somebody")
fragment(D, "a", event("linux-probe-claude-20261216t000000z", iso(2)))
expect("declared two hours ago is healthy", run_hb(D), "2h00m ago (ledger event)", ":1/0/0/0/0")
fragment(D, "a", event("linux-probex-claude-20261216t000000z", iso(2)) .. "    note: agent_id of linux-probe-claude-1\n")
expect("a longer name and a prose mention declare nothing", run_hb(D), ":0/0/0/0/1")

out.line("arm 14 — a host with no signal at all is never, and a record still names it BLOCKED")
D = scaffold("never", "", "somebody")
expect("no signal", run_hb(D), "probe                    no signal in 180 days\n", ":0/0/0/0/1")
fs.write(D.rel .. "/plan/issues/probe-wedge.md", "- Status: blocked\n")
expect("no signal but a record", run_hb(D), "BLOCKED (it said so)", ":0/0/1/0/0")

out.line("arm 15 — a host that only ever attested is still listed")
D = scaffold("offmatrix", "")
attest(D, "stranger", 1)
fs.write(D.rel .. "/plan/mo-full-attestations.d/README.md", "about\n")
local OUT15 = run_hb(D)
expect("stranger is listed", OUT15, "stranger                 no signal in 180 days\n", "ok:fleet-heartbeat:1/0/0/0/1")
if has(OUT15, "README") then bad("README.md was read as a host") else ok("README.md is not a host") end

out.line("arm 16 — a later correction of blocked_by wins, whichever file it is in")
D = scaffold("lww", "42-abcd")
add_ledger_block(D, "some-packet", "42-abcd", "probe")
fragment(D, "00-correction", 'events:\n  - packet_id: some-packet\n    field: blocked_by\n    value: other-box\n    ts: "2026-09-16T00:00:00Z"\n')
expect("the newer value names another host", run_hb(D), ":1/0/0/0/0")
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
    fragment(D, "a", event("linux-probe-claude-20261216t000000z", stamp))
    local before = (os.time() - at) // 3600
    local o = run_hb(D)
    local after = (os.time() - at) // 3600
    if has(o, " " .. before .. "h") or has(o, " " .. after .. "h") then ok(stamp) else bad(stamp .. " wanted " .. before .. "h: " .. o) end
end

out.line("arm 20 — the newest signal is the activity, and is named")
D = scaffold("both", "")
commit(D, "old", 30)
fragment(D, "a", event("linux-probe-claude-20261216t000000z", iso(3)))
expect("a newer event counts", run_hb(D), "3h00m ago (ledger event)", ":1/0/0/0/0")
fragment(D, "a", event("linux-probe-claude-20261216t000000z", iso(50)))
expect("an older one does not", run_hb(D), "30h00m ago (commit author)", ":0/0/0/1/0")

out.line("arm 21 — another host's issue record explains nothing here")
D = scaffold("otherrecord", "")
fs.write(D.rel .. "/plan/issues/stranger-wedge.md", "- Status: blocked\n")
expect("still healthy", run_hb(D), ":1/0/0/0/0")

out.line("arm 22 — a plan(HOST) subject names the host when the author does not")
D = scaffold("subject", "", "somebody")
commit(D, "plan(probe): 1 fragment(s)", 4)
expect("plan(probe) is probe", run_hb(D), "4h00m ago (plan commit)", ":1/0/0/0/0")
for _, subject in ipairs{ "plan(probe-two): x", "plan(prob): x", "fix(probe): x", "see plan(probe): x" } do
    commit(D, subject, 4)
    expect("not probe: " .. subject, run_hb(D), ":0/0/0/0/1")
end

out.line("arm 23 — a field correction names the host that wrote it")
D = scaffold("write", "", "somebody")
fragment(D, "a", correction("p", "priority", "p1", "probe", 6))
expect("host: beside a field", run_hb(D), "6h00m ago (ledger write)", ":1/0/0/0/0")
fragment(D, "a", correction("p", "priority", "p1", "linux", 6))
expect("a platform is not a host", run_hb(D), ":0/0/0/0/1")

out.line("arm 24 — WEDGED is a quiet host whose claimed row is still open")
D = scaffold("claim", "", "somebody", nil, "77-wxyz")
fs.write(D.rel .. "/plan/index.yaml", "packets:\n  - packet_id: row\n    order: 77-wxyz\n")
fragment(D, "a", correction("row", "status", "in_progress", "probe", 50))
expect("quiet with a claim", run_hb(D), "50h00m ago (ledger write)  <-- WEDGED, quiet with 1 claimed row(s) still open: 77-wxyz", ":0/1/0/0/0")
fragment(D, "b", event("linux-probe-claude-20261216t000000z", iso(2)))
expect("an active host holding a claim is healthy", run_hb(D), ":1/0/0/0/0")
fragment(D, "b", correction("row", "status", "in_progress", "other-box", 40))
expect("a claim another host took over is not this one's", run_hb(D), ":0/0/0/1/0")
fragment(D, "b", correction("row", "priority", "p1", "other-box", 40))
expect("a later correction of another field takes over nothing", run_hb(D), ":0/1/0/0/0")
fs.write(D.rel .. "/plan/issues/probe-wedge.md", "- Status: blocked\n")
expect("a record outranks the claim", run_hb(D), "BLOCKED", ":0/0/1/0/0")
D = scaffold("closedclaim", "", "somebody")
fs.write(D.rel .. "/plan/index.yaml", "packets:\n  - packet_id: row\n    order: 77-wxyz\n")
fragment(D, "a", correction("row", "status", "in_progress", "probe", 50))
expect("a claim the fold has closed is not open", run_hb(D), ":0/0/0/1/0")

out.line("arm 25 — a git log that fails is named, not read as silence")
D = scaffold("nogit", "")
T:must{ "rm", "-rf", D.abs .. "/.git/objects" }
fs.mkdir(D.rel .. "/.git/objects")
local OUT25, CODE25 = run_hb(D)
if CODE25 == 1 and has(OUT25, "degraded:fleet-heartbeat:") then ok("degraded") else bad("an unread history was not named: " .. OUT25) end

out.line("")
out.line("fleet-heartbeat ledger blocker: " .. pass .. " passed, " .. fail .. " failed")
T:cleanup()
if fail > 0 then verdict.emit("violation:fleet-heartbeat-ledger-blocker:" .. fail, 1) end
verdict.emit("ok:fleet-heartbeat-ledger-blocker:" .. pass, 0)
