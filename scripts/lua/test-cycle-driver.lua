#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:856-s56y, order:2306-y8sg, order:2471-kdkr
--
-- test-cycle-driver.lua — scripts/tillandsias-cycle-driver.sh through its TILLANDSIAS_CYCLE_*
-- seams: no agent, systemd unit or network. Ported from the .sh of the same name (2306-y8sg);
-- same eight arms, each in its own root.
--
--   1 success passes through (rc 0)          2 failure passes through (rc 1, loud)
--   3 a live holder makes the fire a SKIP    4 the lock is free again afterwards
--   5-7 the same with no flock(1) on PATH, as on stock macOS, where an unconditional flock
--       read command-not-found as "held" and skipped every fire: 5 fires and releases its
--       lock directory, 6 skips on a live holder, 7 reclaims a dead one
--   8 MUTATION CONTROL: with the liveness test neutered, 6's scenario FIRES
--   3b (2471-kdkr) a held flock NAMES its holders: skip:overlap-lock-held:holders=<pid>/<comm>
--   9 (2471-kdkr) a child that OUTLIVES its cycle (a backgrounded sleeper; toolbox's p11-kit-server
--       in the field) does not hold the lock: the next fire runs
--  10 CONTROL the same through the driver without `9>&-`: the child holds fd 9, the next fire
--       skips, and the skip names the sleeper
--
-- Usage: tillandsias-plan script run scripts/lua/test-cycle-driver.lua
-- Verdict: ok:cycle-driver:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("cycle-driver")
local SH = fixture.posix_shell()
if not fixture.makes_links() then T:skip("no-symlinks-on-this-host (the PATH without flock is made of links to the tools)") end
local DRIVER = fs.read("scripts/tillandsias-cycle-driver.sh")
local NEUTERED
do
    local i, j = DRIVER:find('kill -0 "$_holder" 2>/dev/null', 1, true)
    if not i then T:refuse("mutation-did-not-apply", "the no-flock liveness test moved") end
    NEUTERED = DRIVER:sub(1, i - 1) .. "false" .. DRIVER:sub(j + 1)
end

-- The caller's shell takes the lock (if asked) and stays alive across the fire, so its pid is
-- a live holder. `farm` hides flock: a PATH of symlinks to the tools the driver needs.
local SCRIPT = [==[
set -u
cmd=$1 farm=$2 hold=$3; W=$PWD; mkdir -p root state
git -C root init -q || exit 90
L="$W/root/.git/tillandsias-cycle.lock"
export TILLANDSIAS_CYCLE_ROOT="$W/root" TILLANDSIAS_CYCLE_STATE_DIR="$W/state" TILLANDSIAS_CYCLE_CMD="$cmd"
dir() { mkdir "$L.d" && printf '%s\n' "$1" >"$L.d/pid" && date +%s >"$L.d/epoch" || exit 91; }
case $hold in
  live) if [ "$farm" = no ] && command -v flock >/dev/null 2>&1; then exec 8>"$L"; flock -n 8 || exit 92; echo $$ >holderpid; else dir $$; echo $$ >holderpid; fi ;;
  dead) dir 99999999 ;;
esac
B="$(command -v bash)" P=$PATH
if [ "$farm" = yes ]; then
  mkdir farm
  for t in bash sh git date mkdir cat rm uname cut tail dirname grep; do p="$(type -P "$t")" && ln -s "$p" "farm/$t"; done
  B="$W/farm/bash" P="$W/farm"
  ( PATH="$P"; hash -r; type -P flock >/dev/null ) && exit 93
fi
rc=0; PATH="$P" "$B" "$W/driver.sh" </dev/null >out 2>/dev/null || rc=$?
if [ -d "$L.d" ]; then echo held >lockdir; else echo free >lockdir; fi
if [ "$hold" = live ] && [ "$farm" = no ]; then
  exec 8>&-; rm -rf "$L.d"; "$B" "$W/driver.sh" </dev/null >again 2>/dev/null
fi
exit $rc
]==]
local function fire(cmd, farm, hold, driver)
    local d = T:scratch()
    fs.write(d.rel .. "/driver.sh", driver or DRIVER)
    local r = proc.run{ argv = { SH, "-s", "--", cmd, farm and "yes" or "no", hold or "no" }, cwd = d.abs, stdin = SCRIPT, timeout_ms = 60000 }
    if r.code and r.code >= 90 then T:refuse("setup-failed", "rc " .. r.code .. " " .. (r.stderr or "")) end
    local function read(f) return fs.exists(d.rel .. "/" .. f) and text.trim(fs.read(d.rel .. "/" .. f)) or "" end
    local f = { rc = r.code, verdict = read("out"):match("([^\n]*)$"), log = read("state/cycle-scheduler.jsonl"):match("([^\n]*)"),
        lock = read("lockdir"), again = read("again"):match("([^\n]*)$"), holder = read("holderpid") }
    f.why = "rc=" .. tostring(f.rc) .. " [" .. f.verdict .. "] " .. f.log .. " lock=" .. f.lock
    return f
end
local FIRED, SKIP = "ok:cycle-fired:rc=0", "skip:overlap-lock-held"

local f = fire("true")
T:arm("1 success passes through", f.rc == 0 and f.verdict == FIRED and text.contains(f.log, '"rc":0,"skipped":false'), f.why)
f = fire("false")
T:arm("2 failure passes through, loud", f.rc == 1 and f.verdict == "fail:cycle-driver:rc=1" and text.contains(f.log, '"rc":1,"skipped":false'), f.why)
f = fire("true", false, "live")
T:arm("3 a live holder makes the fire a skip", f.rc == 0 and text.starts_with(f.verdict, SKIP .. ":") and text.contains(f.log, '"skipped":true'), f.why)
-- 2471-kdkr: a held flock NAMES its holder, so a leaked child is not read as a busy cycle.
T:arm("3b the skip names the live holder's pid (holders=<pid>/<comm>)",
    f.holder ~= "" and text.contains(f.verdict, "holders=") and text.contains(f.verdict, f.holder .. "/"), "holder=" .. f.holder .. " " .. f.why)
T:arm("4 the lock is free again once the holder lets go", f.again == FIRED, f.again)
f = fire("true", true)
T:arm("5 no flock: fires and releases its lock directory", f.rc == 0 and f.verdict == FIRED and f.lock == "free", f.why)
f = fire("true", true, "live")
T:arm("6 no flock: a live holder skips, NAMED (2603-cdfl), and keeps its lock", f.rc == 0 and text.starts_with(f.verdict, SKIP .. ":holders=") and f.lock == "held", f.why)
f = fire("true", true, "dead")
T:arm("7 no flock: a dead holder is reclaimed and released", f.rc == 0 and f.verdict == FIRED and f.lock == "free", f.why)
f = fire("true", true, "live", NEUTERED)
T:arm("8 CONTROL with the liveness test neutered a live holder no longer skips", f.verdict == FIRED, f.why)

-- ── 9-10 (2471-kdkr): a child that OUTLIVES its cycle must not hold the lock ──────────────
-- The cycle command backgrounds a sleeper (toolbox's p11-kit-server, in the field) that is still
-- alive when the driver exits; the very next fire must still run. 10 runs the same scenario
-- through the driver WITHOUT `9>&-` (trunk's): the sleeper inherited fd 9, so the fire skips.
-- The sleeper's pid is written by the command and killed by PID afterwards, never by pattern.
local LEAK = [==[
set -u
W=$PWD; mkdir -p root state; git -C root init -q || exit 90
export TILLANDSIAS_CYCLE_ROOT="$W/root" TILLANDSIAS_CYCLE_STATE_DIR="$W/state"
B="$(command -v bash)"
TILLANDSIAS_CYCLE_CMD="sleep 30 </dev/null >/dev/null 2>&1 & echo \$! >\"$W/sleeper\"" \
    "$B" "$W/driver.sh" </dev/null >first 2>/dev/null
s="$(cat "$W/sleeper" 2>/dev/null)"
if [ -n "$s" ] && kill -0 "$s" 2>/dev/null; then echo alive >sleeper-state; else echo gone >sleeper-state; fi
TILLANDSIAS_CYCLE_CMD=true "$B" "$W/driver.sh" </dev/null >second 2>/dev/null
[ -n "$s" ] && kill "$s" 2>/dev/null
exit 0
]==]
local function leak(driver)
    local d = T:scratch()
    fs.write(d.rel .. "/driver.sh", driver)
    local r = proc.run{ argv = { SH, "-s" }, cwd = d.abs, stdin = LEAK, timeout_ms = 60000 }
    if r.code and r.code >= 90 then T:refuse("setup-failed", "rc " .. r.code .. " " .. (r.stderr or "")) end
    local function read(f) return fs.exists(d.rel .. "/" .. f) and text.trim(fs.read(d.rel .. "/" .. f)) or "" end
    return { first = read("first"):match("([^\n]*)$"), second = read("second"):match("([^\n]*)$"), sleeper = read("sleeper-state") }
end
local INHERITS
do
    local i, j = DRIVER:find('"$@" 9>&-', 1, true)
    if not i then T:refuse("mutation-did-not-apply", "the driver no longer launches the cycle with `9>&-`") end
    INHERITS = DRIVER:sub(1, i - 1) .. '"$@"' .. DRIVER:sub(j + 1)
end
local g = leak(DRIVER)
T:arm("9 PREMISE the first cycle fired and its backgrounded child was still alive after the driver exited",
    g.first == FIRED and g.sleeper == "alive", "first=[" .. g.first .. "] sleeper=" .. g.sleeper)
T:arm("9 a child outliving its cycle does not hold the lock: the next fire runs", g.second == FIRED, "second=[" .. g.second .. "]")
-- 2603-cdfl: arm 10 is FLOCK-ONLY by construction. Without flock(1) (stock macOS) the driver holds
-- the lock DIRECTORY, which no child can inherit and the driver's trap removes on exit, so the
-- control's premise (an inherited fd 9) does not exist there. A NAMED skip, never a silent pass.
local HAS_FLOCK = fixture.which("flock") ~= nil
if not HAS_FLOCK then
    out.line("skip: 10 CONTROL is flock-only (no flock(1) on PATH): the lock directory has no fd for a child to inherit — NOT a pass")
    T:finish()
end
g = leak(INHERITS)
T:arm("10 CONTROL without `9>&-` the outliving child holds the lock: the next fire skips, naming it",
    g.sleeper == "alive" and text.starts_with(g.second, SKIP .. ":holders=") and text.contains(g.second, "/sleep"),
    "second=[" .. g.second .. "] sleeper=" .. g.sleeper)
T:finish()
