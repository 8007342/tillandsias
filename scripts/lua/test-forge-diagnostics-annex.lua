#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2879-9nhb
-- @env PATH HOME
--
-- test-forge-diagnostics-annex.lua — the annex captures once per prompt per
-- cycle, records every problem as a finding, and never fails its caller. Run in
-- a scratch repo against a stub `tillandsias` (no forge, no network).
--
--   1 CAPTURE   both logs, the marker, the prompt argument, distill called
--   2 ENV       the launch gets TILLANDSIAS_NO_TRAY and the caller's display/XDG/podman
--   3 DEDUP     the same prompt again: no launch, one skip note naming the first log
--   4 CHANGED   an edited prompt re-captures
--   5 RESET     --status and --reset report and clear the marker; the next run captures
--   6 FAILED    a failing launch: finding, output kept, no marker, rc 0
--   7 EMPTY     a silent launch: finding, no marker, rc 0
--   8 ABSENT    no tillandsias on PATH / no prompt / unknown flag: named, rc 0
--   9 ERROR     a Lua error inside the annex is a finding, rc 0
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-diagnostics-annex.lua

local fixture = require "common.fixture"
local T = fixture.new("forge-diagnostics-annex-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end

local ANNEX = "scripts/lua/forge-diagnostics-annex.lua"
local PROMPT = "plan/diagnostics/forge-diagnostics-prompt.txt"
local DIAG = "target/forge-diagnostics"

local function world()
    local d = T:scratch()
    T:must{ "git", "init", "-q", d.abs }
    for _, p in ipairs({ "scripts/lua", "lib/lua", "plan/diagnostics", "bin" }) do fs.mkdir(d.rel .. "/" .. p) end
    T:must{ "cp", "-R", ROOT .. "/lib/lua/common", d.abs .. "/lib/lua/" }
    fs.write(d.rel .. "/" .. ANNEX, fs.read(ANNEX))
    fs.write(d.rel .. "/scripts/lua/distill-forge-diagnostics.lua",
        [[fs.write("distilled", table.concat(arg, " ")) verdict.ok("distill-stub")]])
    fs.write(d.rel .. "/" .. PROMPT, "probe one\nprobe two\n\n")
    -- The stub records its launch, then behaves as ./mode says.
    fs.write(d.rel .. "/bin/tillandsias", "#!/usr/bin/env bash" .. [[

echo launch >> launches
for a in "$@"; do printf '<%s>' "$a"; done > argv
printf '%s|%s|%s|%s' "$TILLANDSIAS_NO_TRAY" "$WAYLAND_DISPLAY" "$XDG_CACHE_HOME" "$CONTAINER_HOST" > childenv
case "$(cat mode 2>/dev/null)" in
    fail) echo partial; echo broke >&2; exit 7 ;;
    empty) exit 0 ;;
esac
echo '{"report":true}'
echo 'event:container_launch stage=run state=running' >&2
]])
    T:must{ "chmod", "+x", d.abs .. "/bin/tillandsias" }
    return d
end

local function run(d, flag, path)
    local argv = { PLAN, "script", "run", ANNEX }
    if flag then argv[#argv + 1] = "--"; argv[#argv + 1] = flag end
    argv.cwd = d.abs
    argv.env = { PATH = path or (d.abs .. "/bin:" .. env.get("PATH")), TILLANDSIAS_REPO_ROOT = d.abs, TILLANDSIAS_PLAN_BIN = PLAN,
        WAYLAND_DISPLAY = "wl-fixture", XDG_CACHE_HOME = "/cache-fixture", CONTAINER_HOST = "unix:///fixture.sock" }
    local r = T:run(argv)
    return r.code, r.stdout or "", r.stderr or ""
end
local function get(d, p) return fs.exists(d.rel .. "/" .. p) and fs.read(d.rel .. "/" .. p) or "" end
local function launches(d) return select(2, get(d, "launches"):gsub("launch", "")) end
local function marker(d) return get(d, DIAG .. "/current-prompt.sha256") end
local function has(s, p) return s:find(p, 1, true) ~= nil end

local W = world()
local rc, o, e = run(W)
local sha, raw = marker(W):match("^(%x+) (%S+)\n$")
T:arm("1 CAPTURE: both logs, the marker, the prompt argument, and distill --latest <raw>",
    rc == 0 and sha == hash.sha256("probe one\nprobe two\n\n") and raw ~= nil
        and raw:match("^target/forge%-diagnostics/diagnostics_%d+T%d+Z%.log$") ~= nil
        and get(W, raw or "?") == '{"report":true}\n' and has(get(W, (raw or "?"):gsub("%.log$", ".stderr.log")), "state=running")
        and get(W, "argv") == "<.><--opencode><--diagnostics><--port><19080><--prompt><probe one\nprobe two>"
        and get(W, "distilled") == "--latest " .. (raw or "?") and not has(o, "FINDING"),
    "rc=" .. tostring(rc) .. " marker=[" .. marker(W) .. "] argv=[" .. get(W, "argv") .. "] " .. o .. e)
T:arm("2 ENV: the launch gets TILLANDSIAS_NO_TRAY and the caller's display, XDG and podman settings",
    get(W, "childenv") == "1|wl-fixture|/cache-fixture|unix:///fixture.sock", get(W, "childenv"))

rc, o = run(W)
local skips = get(W, DIAG .. "/cycle-skips.log")
T:arm("3 DEDUP: the same prompt launches nothing and notes the first raw log",
    rc == 0 and launches(W) == 1 and has(o, "dedup skip — first raw log this cycle: " .. (raw or "?"))
        and skips:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ skip: prompt " .. (sha or "?"):sub(1, 12) .. " already captured this cycle %-> ") ~= nil
        and select(2, skips:gsub("\n", "")) == 1,
    "launches=" .. launches(W) .. " skips=[" .. skips .. "] " .. o)

fs.write(W.rel .. "/" .. PROMPT, "probe three\n")
rc, o = run(W)
T:arm("4 CHANGED: an edited prompt re-captures", rc == 0 and launches(W) == 2
    and has(o, "prompt changed since last capture") and marker(W):sub(1, 64) == hash.sha256("probe three\n"), o)

local _, s1 = run(W, "--status")
local rrc, r1 = run(W, "--reset")
local _, s2 = run(W, "--status")
rc = run(W)
T:arm("5 RESET: --status shows the marker, --reset clears it, and the next run captures",
    has(s1, "marker present: " .. hash.sha256("probe three\n")) and rrc == 0 and has(r1, "cycle marker cleared")
        and has(s2, "no marker") and rc == 0 and launches(W) == 3, s1 .. r1 .. s2 .. launches(W))

local F = world()
fs.write(F.rel .. "/mode", "fail")
rc, o = run(F)
local kept = o:match("%-> (%S+%.log) ")
T:arm("6 FAILED: a failing launch is a finding, its output is kept, nothing is marked",
    rc == 0 and has(o, "FINDING: forge diagnostics prompt did not complete") and marker(F) == ""
        and get(F, kept or "?") == "partial\n" and get(F, "distilled") == "", "rc=" .. tostring(rc) .. " " .. o)

fs.write(F.rel .. "/mode", "empty")
rc, o = run(F)
T:arm("7 EMPTY: a silent launch is a finding and is not marked",
    rc == 0 and has(o, "FINDING: diagnostics capture produced empty output") and marker(F) == "", o)

-- git and the shell tools stay reachable; only the stub's directory is gone.
local bare = T:scratch()
for _, t in ipairs({ "git", "bash" }) do
    T:must{ "ln", "-s", fixture.which(t), bare.abs .. "/" .. t }
end
local before = launches(F)
local a_rc, a_o = run(F, nil, bare.abs)
local u_rc, u_o = run(F, "--bogus")
fs.write(F.rel .. "/" .. PROMPT, "")
local p_rc, p_o = run(F)
T:arm("8 ABSENT: no tillandsias, an unknown flag and an empty prompt are each named, and launch nothing",
    a_rc == 0 and has(a_o, "FINDING: tillandsias not on PATH") and u_rc == 0 and has(u_o, "unknown flag: --bogus")
        and p_rc == 0 and has(p_o, "FINDING: prompt file missing/empty") and launches(F) == before,
    a_o .. u_o .. p_o)

local X = world()
fs.write(X.rel .. "/target", "a file where the output directory must go\n")
rc, o, e = run(X)
T:arm("9 ERROR: an error inside the annex is a finding, not a failure",
    rc == 0 and has(o, "FINDING: the annex itself failed"), "rc=" .. tostring(rc) .. " " .. o .. e)
T:finish()
