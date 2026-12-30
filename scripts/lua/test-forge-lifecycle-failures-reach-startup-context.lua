#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1747-we43, order:920-tqhs
-- @env PATH
--
-- test-forge-lifecycle-failures-reach-startup-context.lua — the hot-paths
-- cheatsheet copy succeeds into a target root the forge uid does not own, and
-- any launch step that logs FAILED reaches .forge-startup-context.md as a
-- typed token.
--
-- MEASURED 2026-10-16 on yolanda (56.10.16.1): every forge launch logged
-- "hot-paths | FAILED: cp /opt/cheatsheets-image/. -> /opt/cheatsheets/ (cp=1):
-- cp: preserving times for '/opt/cheatsheets/.': Operation not permitted", and
-- the startup context had no line for it.
--
--   1 PREMISE   the pre-fix `cp -a src/. dst/` into a root-owned, writable
--               target logs FAILED (the broken world exists on this host)
--   2 FIXED     the real populate_hot_paths into the same target logs success
--   3 PROJECT   FAILED lines project to launch_failures=<phases> once each, in
--               order; a clean log is `none`; a missing log is `unreadable`
--   4 WIRED     the startup context carries the token, lib-common sources the
--               helper, and the image ships it
--
-- The root-owned target is /var/tmp (root:root 1777 on every Linux host this
-- runs on): writable by us, not ownable, like the forge's tmpfs root. Only a
-- uniquely named directory is copied into it, and it is removed afterwards.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-lifecycle-failures-reach-startup-context.lua

local NAME = "forge-lifecycle-failures-reach-startup-context"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
local SH = require("common.fixture").posix_shell()
if top.status ~= "exited" or top.code ~= 0 or ROOT == "" then
    verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer")
end

local LIB = ROOT .. "/images/default/lib-common.sh"
local FAIL_LIB = ROOT .. "/images/default/lib-launch-failures.sh"
local CONTAINERFILE = ROOT .. "/images/default/Containerfile"
-- 2710-q7tg moved the context body to a template rendered by startup-context.lua.
local TMPL = ROOT .. "/images/default/lua/startup-context.md.tmpl"
local RENDERER = ROOT .. "/images/default/lua/startup-context.lua"
local DEST = "/var/tmp"

-- The target must be writable and NOT ours, or arm 1 cannot go red.
local wr = proc.run({ argv = { "test", "-w", DEST }, timeout_ms = 5000 })
local owner = proc.run({ argv = { "stat", "-c", "%u", DEST }, timeout_ms = 5000 })
local me = proc.run({ argv = { "id", "-u" }, timeout_ms = 5000 })
if wr.status ~= "exited" or wr.code ~= 0 or text.trim(owner.stdout or "") == ""
    or text.trim(owner.stdout or "") == text.trim(me.stdout or "x") then
    verdict.could_not_run(NAME, DEST .. " is not a writable directory owned by another uid on this host")
end

local ex = proc.run({ argv = { "awk", "/^populate_hot_paths\\(\\) \\{/,/^\\}/", LIB }, timeout_ms = 30000 })
local IMPL = ex.stdout or ""
if not text.contains(IMPL, 'trace_lifecycle "hot-paths" "cheatsheets copied to tmpfs') then
    verdict.emit("violation:" .. NAME .. ":premise:no populate_hot_paths with its success line in lib-common.sh", 1)
end

local REL = "target/plan-scratch/we43-" .. time.iso_utc():gsub("[^0-9A-Za-z]", "")
    .. "-" .. tostring(math.random(100000, 999999))
local W = ROOT .. "/" .. REL
local U = "tillandsias-we43-" .. tostring(math.random(100000, 999999))
fs.mkdir(REL .. "/src/" .. U)
fs.write(REL .. "/src/" .. U .. "/INDEX.md", "# index\n")

-- Point the function at the scratch source and at DEST/<U>. Longest path first:
-- "/opt/cheatsheets" is a prefix of the other two.
local function retarget(impl)
    local s = impl:gsub("/opt/cheatsheets%-image", W .. "/src")
    s = s:gsub("/opt/cheatsheets/INDEX%.md", DEST .. "/" .. U .. "/INDEX.md")
    s = s:gsub("/opt/cheatsheets", DEST)
    s = s:gsub("/tmp/tillandsias%-hot%-paths%-cp%.err", W .. "/cp.err")
    return s
end

fs.write(REL .. "/harness.sh", [=[
set -uo pipefail
trace_lifecycle() { local p="$1"; shift; echo "[lifecycle] $p | $*" >> "$LOG"; }
eval "$IMPL"
# The runner refuses paths outside the repository, so the comparison and the
# cleanup of DEST/<U> happen here, in the subject's own shell.
rm -rf "$COPY"
populate_hot_paths
if cmp -s "$ORIG" "$COPY/INDEX.md"; then echo "[lifecycle] check | copy-matches" >> "$LOG"; fi
rm -rf "$COPY"
]=])

local runs = 0
local function run(impl)
    runs = runs + 1
    local log = W .. "/life-" .. runs .. ".log"
    local r = proc.run({ argv = { SH, W .. "/harness.sh" }, timeout_ms = 60000, env = {
        PATH = env.get("PATH") or "/usr/bin:/bin", IMPL = impl, LOG = log,
        PROJECT_ROOT = W .. "/no-project",
        COPY = DEST .. "/" .. U, ORIG = W .. "/src/" .. U .. "/INDEX.md",
    } })
    if r.status ~= "exited" then
        verdict.could_not_run(NAME, "harness did not run: " .. tostring(r.status))
    end
    return (fs.read(log) or "") .. (r.stderr or "")
end

local failed = {}
local function arm(name, cond, got)
    if cond then out.line("ok:   " .. name) else
        out.line("FAIL: " .. name .. " — " .. (got or ""):gsub("\n", " | "))
        failed[#failed + 1] = name
    end
end

-- 1 PREMISE: the copy as it was before the fix.
local FIND_AT = "        if find /opt/cheatsheets-image -mindepth 1 -maxdepth 1 \\\n            -exec cp -a -t /opt/cheatsheets/ {} + 2>/tmp/tillandsias-hot-paths-cp.err; then"
local OLD = "        if cp -a /opt/cheatsheets-image/. /opt/cheatsheets/ 2>/tmp/tillandsias-hot-paths-cp.err; then"
local s = IMPL:find(FIND_AT, 1, true)
if s then
    local o = run(retarget(IMPL:sub(1, s - 1) .. OLD .. IMPL:sub(s + #FIND_AT)))
    arm("1 PREMISE: `cp -a src/. dst/` into a root-owned target logs FAILED", text.contains(o, "hot-paths | FAILED: cp"), o)
else
    arm("1 PREMISE: `cp -a src/. dst/` into a root-owned target logs FAILED [fixed copy anchor not found]", false, "")
end

-- 2 FIXED
local o = run(retarget(IMPL))
arm("2 FIXED: populate_hot_paths into a root-owned target copies and logs success",
    text.contains(o, "hot-paths | cheatsheets copied to tmpfs") and not text.contains(o, "FAILED")
    and text.contains(o, "check | copy-matches"), o)

-- 3 PROJECT
fs.write(REL .. "/p.sh", [=[
source "$FAIL_LIB"
for f in "$@"; do tillandsias_launch_failures "$f"; echo "$TILLANDSIAS_LAUNCH_FAILURES"; done
]=])
fs.write(REL .. "/failed.log", table.concat({
    "[lifecycle] entrypoint | starting",
    "[lifecycle] hot-paths | FAILED: cp x (cp=1): EPERM",
    "[lifecycle] experts | FAILED: build-failed",
    "[lifecycle] hot-paths | FAILED: again",
    "[lifecycle] notes | a line that mentions FAILED: in prose",
    "plain cargo output | FAILED: not a lifecycle line",
}, "\n") .. "\n")
fs.write(REL .. "/clean.log", "[lifecycle] hot-paths | cheatsheets copied to tmpfs (/opt/cheatsheets)\n")
local p = proc.run({ argv = { SH, W .. "/p.sh", W .. "/failed.log", W .. "/clean.log", W .. "/absent.log" },
    timeout_ms = 30000, env = { PATH = env.get("PATH") or "/usr/bin:/bin", FAIL_LIB = FAIL_LIB } })
local want = "launch_failures=hot-paths,experts\nlaunch_failures=none\nlaunch_failures=unreadable\n"
arm("3 PROJECT: phases once each in order; clean is none; missing is unreadable", (p.stdout or "") == want,
    (p.stdout or "") .. (p.stderr or ""))

-- 4 WIRED
local whole = fs.read(LIB) or ""
local cf = fs.read(CONTAINERFILE) or ""
local tmpl = fs.read(TMPL) or ""
local renderer = fs.read(RENDERER) or ""
arm("4 WIRED: the context template prints the token, the renderer admits it, lib-common passes and sources the helper, the image ships it",
    text.contains(tmpl, "`${_launch_failures}`")
    and text.contains(renderer, " _launch_failures ")
    and text.contains(whole, "_launch_failures=\"${_launch_failures:-}\"")
    and text.contains(whole, 'source "$_launch_failures_lib"')
    and text.contains(cf, "COPY lib-launch-failures.sh /usr/local/lib/tillandsias/lib-launch-failures.sh"), "")

proc.run({ argv = { "rm", "-rf", W }, timeout_ms = 30000 })

if #failed > 0 then
    verdict.emit("violation:" .. NAME .. ":" .. #failed .. ":of:4", 1, table.concat(failed, "; "))
end
verdict.emit("ok:" .. NAME .. ":4:of:4", 0)
