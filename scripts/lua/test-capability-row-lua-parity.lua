-- @env PATH HOME TMPDIR CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN
-- @trace order:2790-6788, order:850-bif2, order:889-ewvt, order:1159-g96c, order:1165-xkjh, spec:accel-capability-probe
--
-- test-capability-row-lua-parity.lua — stage 1 of the check-capability-row port (2790-6788).
-- Every scenario of the .sh's own `fixture` mode runs through BOTH the .sh and
-- scripts/lua/check-capability-row.lua with the same matrices and environment. Each arm
-- asserts the verdict the .sh fixture pins (so a shared regression is still red) AND that
-- the two agree on stdout, exit code and stderr. When stage 2 retires the .sh, this file
-- keeps the pinned verdicts and drops the comparison.
--
-- Usage: tillandsias-plan script run scripts/lua/test-capability-row-lua-parity.lua
-- Verdict: ok:capability-row-lua-parity:<n> arms | violation:capability-row-lua-parity:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("capability-row-lua-parity")
local ROOT, SH = fixture.repo_root(), fixture.posix_shell()
local PLAN = fixture.plan_binary()
if not PLAN or PLAN == "" then T:refuse("no-plan-binary: set TILLANDSIAS_PLAN_BIN or build target/release/tillandsias-plan") end
local d = T:scratch()
local C, L = d.rel .. "/committed", d.rel .. "/live"
local CA, LA = d.abs .. "/committed", d.abs .. "/live"
local FRESH, OLD = "2027-01-15T07:00:00Z", "2027-01-07T07:00:00Z"

-- <host> <locus> <ts> <triples...>, as the .sh's _row.
local function row(h, l, t, ...)
    local k = l == "windows-host" and "windows" or "linux"
    local s = ("host:%s\tlocus:%s\tkind:%s\tid_source:node-name\tderived_tier:cpu\tts:%s\twriter:windows\tfrom:x\n"):format(h, l, k, t)
    local tr = { ... }
    if #tr == 0 then return s .. "  schedulable: none\n" end
    for _, x in ipairs(tr) do s = s .. "  schedulable: " .. x .. "\n" end
    return s
end
-- The .sh's _mk: one bare-metal row with writer linux_immutable.
local function mk(path, h, t, ...)
    local s = ("capability-matrix: 1 row(s)\nhost:%s\tlocus:bare-metal\tkind:linux\tid_source:node-name\tderived_tier:cpu\tts:%s\twriter:linux_immutable\tfrom:x\n"):format(h, t)
    local tr = { ... }
    if #tr == 0 then s = s .. "  schedulable: none\n" end
    for _, x in ipairs(tr) do s = s .. "  schedulable: " .. x .. "\n" end
    fs.write(path, s)
end
local function rows(path, ...) fs.write(path, "capability-matrix: rows\n" .. table.concat({ ... })) end

local function run(argv, extra)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"), TMPDIR = env.get("TMPDIR") or "/tmp",
                TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_WORKSTATION = "fixturehost", TILLANDSIAS_HOST_KIND = "",
                TILLANDSIAS_CAPABILITY_COMMITTED_MATRIX = CA, TILLANDSIAS_CAPABILITY_ROW_NOW = "1800000000" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = proc.run{ argv = argv, cwd = ROOT, env = e, timeout_ms = 120000 }
    return (r.stdout or ""):gsub("\n+$", ""), r.code, r.stderr or ""
end
-- want: exact verdict, or a Lua pattern when `pat` is true.
local function both(name, want, rc, extra, pat)
    local so, sc, se = run({ SH, "scripts/check-capability-row.sh", "check" }, extra)
    local lo, lc, le = run({ PLAN, "script", "run", "scripts/lua/check-capability-row.lua" }, extra)
    local okw = pat and so:match(want) ~= nil or so == want
    T:arm(name, okw and sc == rc and lo == so and lc == sc and le == se,
        ("sh=%q rc=%s | lua=%q rc=%s | want=%q rc=%s | stderr-equal=%s"):format(so, sc, lo, lc, want, rc, tostring(le == se)))
    return se
end
local LIVE = { TILLANDSIAS_CAPABILITY_LIVE_MATRIX = LA }
local UNRUN = { TILLANDSIAS_CAPABILITY_LIVE_UNRUNNABLE = "1" }

mk(C, "otherhost", FRESH, "cpu/container/ollama"); mk(L, "fixturehost", FRESH, "cpu/container/ollama")
both("1 no-row-is-due-not-drifted", "due:no-capability-row:fixturehost", 1, LIVE)
mk(C, "fixturehost", FRESH, "cpu/container/ollama")
both("2 row-matching-the-probe-is-current", "ok:capability-row-current:fixturehost", 0, LIVE)
mk(C, "fixturehost", FRESH, "cpu/container/ollama", "gpu/container/ollama"); mk(L, "fixturehost", FRESH, "cpu/container/ollama")
both("3 row-claiming-an-absent-engine-is-drifted-and-names-it", "stale:capability-row-drifted:fixturehost:row-only=gpu/container/ollama,probe-only=-", 1, LIVE)
mk(C, "fixturehost", FRESH); mk(L, "fixturehost", FRESH, "cpu/container/ollama")
both("4 row-missing-a-live-engine-is-drifted-too", "stale:capability-row-drifted:fixturehost:row-only=-,probe-only=cpu/container/ollama", 1, LIVE)
mk(C, "fixturehost", FRESH, "gpu/container/ollama")
both("5 an-unrunnable-probe-never-manufactures-drift", "ok:capability-row-reported:fixturehost", 0, UNRUN)
mk(C, "fixturehost", OLD, "cpu/container/ollama"); mk(L, "fixturehost", FRESH, "cpu/container/ollama")
both("6 an-agreeing-but-week-old-row-is-expired", "^stale:capability%-row%-expired:fixturehost:age=%d+s$", 1, LIVE, true)
mk(C, "fixturehost", OLD, "gpu/container/ollama")
both("7 drift-outranks-age", "stale:capability-row-drifted:fixturehost:row-only=gpu/container/ollama,probe-only=cpu/container/ollama", 1, LIVE)
both("8 unreadable-matrix-is-unavailable", "unavailable:capability-matrix-failed", 2,
    { TILLANDSIAS_CAPABILITY_COMMITTED_MATRIX = d.abs .. "/nonexistent", TILLANDSIAS_CAPABILITY_LIVE_MATRIX = LA })

rows(L, row("fixturehost", "windows-host", FRESH, "cpu/container/ollama"))
rows(C, row("fixturehost", "in-guest", OLD, "cpu/container/ollama"), row("fixturehost", "windows-host", FRESH, "cpu/container/ollama"))
both("9 a-fresh-own-locus-row-outranks-an-older-foreign-locus-row", "ok:capability-row-current:fixturehost", 0, LIVE)
rows(C, row("fixturehost", "in-guest", FRESH, "cpu/container/ollama"), row("fixturehost", "windows-host", OLD, "cpu/container/ollama"))
both("10 a-genuinely-expired-own-locus-row-still-expires-and-reports-its-own-age", "stale:capability-row-expired:fixturehost:age=694800s", 1, LIVE)
rows(C, row("fixturehost", "in-guest", FRESH, "cpu/container/ollama"))
both("11 a-foreign-locus-row-does-not-satisfy-a-missing-own-locus-row", "due:no-capability-row:fixturehost", 1, LIVE)
rows(C, row("fixturehost", "in-guest", FRESH, "gpu/container/ollama"), row("fixturehost", "windows-host", FRESH, "cpu/container/ollama"))
both("12 a-foreign-locus-engine-is-not-this-locus-drifting", "ok:capability-row-current:fixturehost", 0, LIVE)
rows(L, row("fixturehost", "windows-host", FRESH))
rows(C, row("fixturehost", "in-guest", FRESH, "cpu/container/ollama", "cpu/host-native/ollama"), row("fixturehost", "windows-host", FRESH))
both("13 a-foreign-locus-that-schedules-two-engines-is-not-this-empty-locus-drifting", "ok:capability-row-current:fixturehost", 0, LIVE)
rows(C, row("fixturehost", "in-guest", FRESH, "cpu/container/ollama", "cpu/host-native/ollama"), row("fixturehost", "windows-host", OLD))
both("14 one-wrong-locus-read-corrupts-the-age-and-the-engine-set-together", "stale:capability-row-expired:fixturehost:age=694800s", 1, LIVE)

mk(C, "fixturehost", OLD, "cpu/container/ollama")
local e15 = both("15 an-expired-row-is-still-expired-when-the-probe-cannot-run", "stale:capability-row-expired:fixturehost:age=694800s", 1, UNRUN)
T:arm("16 an-unreachable-remedy-is-named-as-unreachable", e15:find("could not run at this locus", 1, true) and e15:find("1165-xkjh", 1, true), e15)
mk(C, "fixturehost", FRESH, "cpu/container/ollama")
both("17 a-fresh-row-with-no-probe-still-reports-rather-than-verifies", "ok:capability-row-reported:fixturehost", 0, UNRUN)
mk(C, "fixturehost", FRESH, "gpu/container/ollama")
both("18 an-age-answer-did-not-become-a-truth-answer", "ok:capability-row-reported:fixturehost", 0, UNRUN)
rows(C, row("fixturehost", "in-guest", OLD, "cpu/container/ollama"), row("fixturehost", "windows-host", FRESH, "cpu/container/ollama"))
both("19 the-newest-row-decides-on-the-unrunnable-path", "ok:capability-row-reported:fixturehost", 0, UNRUN)
mk(C, "fixturehost", OLD, "cpu/container/ollama"); mk(L, "fixturehost", FRESH, "cpu/container/ollama")
local e20 = both("20 a-runnable-probe-expires-quietly", "^stale:capability%-row%-expired:fixturehost:age=%d+s$", 1, LIVE, true)
T:arm("21 a-reachable-remedy-is-not-announced-as-unreachable", not e20:find("1165-xkjh", 1, true), e20)

rows(L, row("fixturehost", "bare-metal", FRESH, "cpu/container/ollama"))
rows(C, row("fixturehost", "in-guest", FRESH, "cpu/container/ollama"), row("fixturehost", "windows-host", FRESH))
local e22 = both("22 a-fallback-locus-on-a-host-that-publishes-elsewhere-asks-for-nothing", "unavailable:locus-not-published", 2, LIVE)
T:arm("23 the-fallback-locus-diagnostic-names-1159-g96c", e22:find("1159-g96c", 1, true) ~= nil, e22)
rows(L, row("fixturehost", "in-guest", FRESH, "cpu/container/ollama"))
rows(C, row("fixturehost", "bare-metal", FRESH, "cpu/container/ollama"))
both("24 a-forge-declaring-in-guest-is-still-asked-to-publish", "due:no-capability-row:fixturehost", 1,
    { TILLANDSIAS_CAPABILITY_LIVE_MATRIX = LA, TILLANDSIAS_HOST_KIND = "forge" })
rows(L, row("fixturehost", "windows-host", FRESH, "cpu/container/ollama"))
rows(C, row("fixturehost", "in-guest", FRESH, "cpu/container/ollama"))
both("25 a-windows-kind-probe-declaring-windows-host-is-still-asked-to-publish", "due:no-capability-row:fixturehost", 1, LIVE)
-- Forge identity: no workstation, a forge context file present. Both must refuse the ephemeral id.
fs.write(d.rel .. "/forge-ctx", "fixture forge marker\n")
both("26 a-forge-with-no-stable-identity-refuses", "unavailable:forge-identity-ephemeral", 2,
    { TILLANDSIAS_CAPABILITY_LIVE_MATRIX = LA, TILLANDSIAS_WORKSTATION = "", TILLANDSIAS_FORGE_CONTEXT = d.abs .. "/forge-ctx" })

T:finish()
