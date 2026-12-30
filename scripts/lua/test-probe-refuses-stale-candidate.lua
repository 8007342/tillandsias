#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1172-dyvd, order:1546-b8ba, spec:accel-capability-probe, order:2385-psbb
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-probe-refuses-stale-candidate.lua — fixture for scripts/lua/host-capability-probe.lua's
-- resolver (order 1172-dyvd). A helper always fails with exit 1, so "the resolver refused"
-- is read from its message (2898-habu); rc below is 2 for that, as the .sh's exit was.
--
-- A candidate whose --inference-tier exits 0 only proves it RUNS; this script WRITES THE
-- LEDGER, so a stale-but-runnable binary published a confident wrong capability row (yolanda
-- 2026-09-13: no GPU/NPU reported on a host with both). The resolver must refuse a candidate
-- whose --capabilities omits accel_side, by name. Fakes differ by what they PRINT, never by
-- mtime. Hermetic once the host's own candidates are shadowed: a failing `tillandsias` is
-- prefixed on PATH and the scratch dir is a repository of its own, since the runner starts the
-- probe's children at the root of the checkout it is run in. As a plain directory, the
-- ./target/release candidate was this checkout's real build wherever one existed (2898-habu).
-- TILLANDSIAS_* and LOCALAPPDATA never reach the child unless an arm sets them.
--
--   1a a stale candidate is refused (rc=2)          1b ... by name      1c ... naming accel_side
--   2a a current candidate is admitted (rc != 2)    2b ... and not reported stale
--   3  identical-age candidates get opposite resolver verdicts (reads output, not mtime)
--   4  a non-running candidate is not misreported as stale
--   5a a current long-output producer is admitted (1546-b8ba SIGPIPE)  5b ... not reported stale
--   6a a failing producer with partial accel_side output is refused   6b ... by name
--   7a (1171-ccf2) a current binary in the LOCALAPPDATA install dir is consulted
--   7b a stale installed binary is refused by name   7c LOCALAPPDATA unset: no install candidate
--   8  the fragment (2898-habu): the document as the probe printed it, and the locus and
--      writer taken from the flags, the forge marker or the document, in that order
--
-- GRAMMAR ok:probe-refuses-stale-candidate:<n> arms | violation:probe-refuses-stale-candidate:<n>-failed
--       | refused:probe-refuses-stale-candidate:<reason>

local fixture = require "common.fixture"
local T = fixture.new("probe-refuses-stale-candidate")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local PROBE = ROOT .. "/scripts/lua/host-capability-probe.lua"
if not fs.exists("scripts/lua/host-capability-probe.lua") then T:refuse("subject-missing", PROBE) end

local D = T:scratch()
T:must{ "git", "init", "-q", D.abs }
local function fake(name, body, rel)
    local p = (rel or D.rel) .. "/" .. name
    fs.write(p, "#!/usr/bin/env bash\n" .. body)
    T:must{ "chmod", "+x", ROOT .. "/" .. p }
    return D.abs .. "/" .. name
end

local STALE = [[
case "${1:-}" in
  --inference-tier) echo "cpu"; exit 0 ;;
  --capabilities)   echo "accel_class=cpu-only accel_gpu=none accel_npu=none accel_cpu_cores=16"; exit 0 ;;
esac
exit 0
]]
local CURRENT = [[
case "${1:-}" in
  --inference-tier) echo "cpu"; exit 0 ;;
  --capabilities)
      echo "accel_class=cpu-only accel_gpu=none accel_npu=none accel_side=windows-host"
      exit 0 ;;
esac
exit 0
]]
local stale = fake("stale", STALE)
local current = fake("current", CURRENT)
-- The real Darwin binary's shape: envelope first, then enough JSON to outlive a close-early matcher.
local current_long = fake("current-long", [[
case "${1:-}" in
  --inference-tier) echo "cpu"; exit 0 ;;
  --capabilities)
      printf '%s\n' 'accel_class=cpu-only accel_gpu=none accel_npu=none accel_side=macos-host'
      printf '%s' '{"schema_version":2,"host":{"host_id":"fixture-current-long","host_kind":"macos"},"padding":"'
      i=0
      while [ "$i" -lt 20000 ]; do printf x; i=$((i + 1)); done
      printf '%s\n' '"}'
      exit 0 ;;
esac
exit 0
]])
-- Prints the vocabulary, then fails: partial output is not a usable document.
local failing = fake("failing-partial", [[
case "${1:-}" in
  --inference-tier) echo "cpu"; exit 0 ;;
  --capabilities)
      echo 'accel_class=cpu-only accel_gpu=none accel_npu=none accel_side=macos-host'
      exit 73 ;;
esac
exit 0
]])
fs.mkdir(D.rel .. "/shadow")
fake("shadow/tillandsias", "exit 1\n")
local PATHV = D.abs .. "/shadow:" .. (env.get("PATH") or "")

-- stderr only (the .sh's 2>&1 >/dev/null), and rc.
local function probe(e)
    e.PATH = PATHV; e.HOME = env.get("HOME")
    local r = T:run{ PLAN, "script", "run", "--helper", PROBE, "--", "--fragment", cwd = D.abs, env = e,
        env_unset = { "TILLANDSIAS_*", "LOCALAPPDATA", "CARGO_TARGET_DIR" }, timeout_ms = 60000 }
    local err = r.stderr or ""
    local unresolved = r.code == 1 and text.contains(err, "no CURRENT tillandsias binary")
    return err, unresolved and 2 or r.code, r.stdout or ""
end
local function refused(o, path) return o:find("refused:probe:stale-candidate:" .. path, 1, true) ~= nil end
local function any_stale(o) return o:find("refused:probe:stale-candidate:", 1, true) ~= nil end

-- 1: the defect.
local o1, rc1 = probe{ TILLANDSIAS_HEADLESS_BIN = stale }
T:arm("1a a stale candidate is refused (rc=2) rather than published", rc1 == 2, "rc=" .. tostring(rc1))
T:arm("1b the refusal NAMES the candidate it refused", refused(o1, stale), o1)
T:arm("1c the refusal says WHICH contract the candidate predates", o1:find("accel_side", 1, true) ~= nil, o1)

local _, _, printed = probe{ TILLANDSIAS_HEADLESS_BIN = stale }
T:arm("1d and nothing is printed for a redirect to file", printed == "", printed)

-- 2: positive control. The fake has no capability DOCUMENT, so the probe fails later (rc=1);
-- the row owns RESOLUTION, i.e. rc != 2 and no stale line.
local o2, rc2 = probe{ TILLANDSIAS_HEADLESS_BIN = current }
T:arm("2a a current candidate is still ADMITTED by the resolver (rc != 2)", rc2 ~= 2, "rc=" .. tostring(rc2) .. " " .. o2)
T:arm("2b and is not reported as stale", not any_stale(o2), o2)

-- 3: same second, same script: any mtime rule ranks them identically.
T:arm("3 two candidates of identical age get opposite RESOLVER verdicts", rc1 == 2 and rc2 ~= 2,
    "rc1=" .. tostring(rc1) .. " rc2=" .. tostring(rc2))

-- 4: not running is absent, not stale (different remedies).
local broken = fake("broken", "exit 127\n")
local o3 = probe{ TILLANDSIAS_HEADLESS_BIN = broken }
T:arm("4 a non-running candidate is not misreported as stale", not refused(o3, broken), o3)

-- 5: 1546-b8ba: grep -q closed its pipe and pipefail turned SIGPIPE into a false stale refusal.
local o4, rc4 = probe{ TILLANDSIAS_HEADLESS_BIN = current_long }
T:arm("5a a current long-output producer is admitted without a broken-pipe stale refusal", rc4 == 0,
    "rc=" .. tostring(rc4) .. " " .. o4)
T:arm("5b the long-output producer is not reported as stale", not any_stale(o4), o4)

-- 6: partial current-looking output does not override producer failure.
local o5, rc5 = probe{ TILLANDSIAS_HEADLESS_BIN = failing }
T:arm("6a a failing producer with partial accel_side output is not admitted", rc5 == 2, "rc=" .. tostring(rc5) .. " " .. o5)
T:arm("6b the failing partial-output producer is refused by name", refused(o5, failing), o5)

-- 7: ORDER 1171-ccf2. No TILLANDSIAS_HEADLESS_BIN (it pre-empts every later candidate);
-- LOCALAPPDATA is fixture-supplied, and must vanish when unset.
local LOCAL = D.abs .. "/fakelocal"
local IREL = D.rel .. "/fakelocal/Programs/Tillandsias"
T:must{ "mkdir", "-p", ROOT .. "/" .. IREL }
local INST = LOCAL .. "/Programs/Tillandsias/tillandsias.exe"
fake("tillandsias.exe", CURRENT, IREL)
local o6, rc6 = probe{ LOCALAPPDATA = LOCAL }
T:arm("7a a current binary in the install dir is CONSULTED (rc != 2)", rc6 ~= 2, "rc=" .. tostring(rc6) .. " " .. o6)
fake("tillandsias.exe", STALE, IREL)
local o7 = probe{ LOCALAPPDATA = LOCAL }
T:arm("7b a STALE binary in the install dir is refused by name", refused(o7, INST), o7)
fake("tillandsias.exe", CURRENT, IREL)
local o8, rc8 = probe{}
T:arm("7c with LOCALAPPDATA unset the install candidate does not exist (rc 1 or 2)", rc8 == 1 or rc8 == 2,
    "rc=" .. tostring(rc8) .. " " .. o8)


-- 7d: the ./target candidates are the scratch repository's, or every arm above could be
-- answered by a binary this checkout happens to have built.
fs.mkdir(D.rel .. "/target/release")
local built = fake("target/release/tillandsias", STALE)
local o9, rc9 = probe{}
T:arm("7d ./target/release is the scratch repository's own", rc9 == 2 and refused(o9, "./target/release/tillandsias"), "rc=" .. tostring(rc9) .. " " .. o9)
T:must{ "rm", "-f", built }

-- 8: the row itself. The document keeps the probe's own bytes, indented.
local function doc_bin(name, host, extra)
    return fake(name, "case \"${1:-}\" in\n--inference-tier) echo cpu ;;\n--capabilities) [ \"${2:-}\" = --fresh ] && f=true || f=false\n"
        .. "  printf '%s\\n' 'accel_class=cpu-only accel_side=x' '{' '  \"schema_version\": 3," .. (extra or "") .. "' \"  \\\"fresh\\\": $f,\" '  \"host\": " .. host .. "' '}' ;;\nesac\n")
end
local function row(bin, flags, e)
    e = e or {}
    e.PATH = PATHV; e.HOME = env.get("HOME"); e.TILLANDSIAS_HEADLESS_BIN = bin
    local argv = { PLAN, "script", "run", "--helper", PROBE, "--" }
    for _, f in ipairs(flags) do argv[#argv + 1] = f end
    local r = T:run{ cwd = D.abs, env = e, env_unset = { "TILLANDSIAS_*", "LOCALAPPDATA" }, timeout_ms = 60000, table.unpack(argv) }
    return r.stdout or "", r.code, (r.stdout or "") .. (r.stderr or "")
end
local lin, win = doc_bin("lin", '{"host_id": "h1", "host_kind": "linux"}'), doc_bin("win", '{"host_id": "h2", "host_kind": "windows"}')
local DOC = '{\n  "schema_version": 3,\n  "fresh": true,\n  "host": {"host_id": "h1", "host_kind": "linux"}\n}\n'
local got, rc = row(lin, {})
T:arm("8a without flags the document alone, from a fresh probe", rc == 0 and got == DOC, got)
got, rc = row(lin, { "--fragment", "--locus", "L", "--writer", "W", "--ts", "T" })
T:arm("8b the flags fill the row and the document is indented under it", rc == 0 and got:sub(1, 1) == "#"
    and text.contains(got, "for host_id 'h1' (locus L)") and text.contains(got, '\ncapabilities:\n  - ts: "T"\n    host: W\n    locus: L\n    document:\n      '
    .. DOC:gsub("\n", "\n      "):gsub("%s+$", "") .. "\n"), got)
fs.write(D.rel .. "/row.yaml", got)
local y = T:run{ PLAN, "validate-yaml", D.abs .. "/row.yaml", cwd = ROOT }
T:arm("8c and is YAML", y.code == 0, (y.stdout or "") .. (y.stderr or ""))
got = row(win, { "--fragment" })
T:arm("8d a windows document is a windows row at windows-host", text.contains(got, "\n    host: windows\n    locus: windows-host\n"), got)
T:arm("8e and the time stamp is UTC", got:find('\n  %- ts: "%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ"\n') ~= nil, got)
got = row(win, { "--fragment" }, { TILLANDSIAS_HOST_KIND = "forge" })
T:arm("8f a forge is a forge row in-guest whatever the document says", text.contains(got, "\n    host: forge\n    locus: in-guest\n"), got)
local function kernel(name, ostree)
    fake("shadow/uname", "echo " .. name .. "\n")
    fake("shadow/test", "exit " .. (ostree and 0 or 1) .. "\n")
    return (row(lin, { "--fragment" }))
end
T:arm("8g a Darwin kernel is a macos row", text.contains(kernel("Darwin", true), "\n    host: macos\n    locus: bare-metal\n"), "see 8h")
got = kernel("Linux", true)
T:arm("8h an ostree host is linux_immutable", text.contains(got, "\n    host: linux_immutable\n    locus: bare-metal\n"), got)
fake("shadow/rpm-ostree", "exit 0\n")
got = kernel("Linux", false)
T:arm("8i so is one with rpm-ostree", text.contains(got, "\n    host: linux_immutable\n"), got)
local why
for name, bad in pairs{ ["no host_id"] = doc_bin("noid", '{"host_kind": "linux"}'), ["an empty host_id"] = doc_bin("empty", '{"host_id": ""}'),
    ["broken JSON"] = doc_bin("broken-json", '{"host_id": "h1"') } do
    got, rc, why = row(bad, { "--fragment" })
    T:arm("8j a document with " .. name .. " prints nothing", rc == 1 and got == "" and text.contains(why, "schema-2-or-later"), why)
end
for _, f in ipairs{ { "--nope" }, { "--locus" }, { "--ts", "" } } do
    got, rc, why = row(lin, f)
    T:arm("8k usage: " .. table.concat(f, " "), rc == 1 and got == "" and text.contains(why, "usage:"), why)
end

T:finish()
