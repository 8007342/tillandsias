#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1231-cbie, order:1141-vf9w
--
-- test-uninstall-matcher-spares-bystanders.lua — order 1231-cbie, SECOND HALF.
-- Lua port of the .sh fixture.
--
-- The platform guard (gate step 400) proves the tray stop cannot fire OFF
-- Darwin. This proves the matcher cannot kill a BYSTANDER ON Darwin: the target
-- is a .app bundle and `pgrep -x` matches an executable name that may not equal
-- the bundle name. MEASURED 2026-09-17: CFBundleExecutable is `tillandsias-tray`
-- and CFBundleName is `Tillandsias`, so a bundle-name matcher would match nothing.
--
-- USE, NOT MENTION. The real stop blocks are EXTRACTED from uninstall.sh and
-- install-macos.sh and EXECUTED (sourced by a scratch bash driver) with real
-- processes running. Running the whole uninstaller would touch the real machine.
--
-- WHY IT MAY SKIP, AND WHY A SKIP IS NOT A PASS (1141-vf9w). Arm 2 runs the
-- genuine `pkill -x` against the genuine executable name. If a REAL tray is
-- running it would kill the operator's tray, so the fixture refuses and exits
-- 2 (gate step 401 binds STEP_SKIP_EXIT=2). Off Darwin it skips the same way.
--
--   1 BYSTANDER  a `tail -f` whose argv carries the literal SURVIVES the stop
--   2 CONTROL    a process genuinely NAMED tillandsias-tray IS stopped
--                (a symlink to /bin/sleep: a copy loses its signature and is
--                SIGKILLed on Apple Silicon, measured rc=137)
--   3 INSTALLER  install-macos.sh's stop also spares the bystander
--
-- Usage: tillandsias-plan script run scripts/lua/test-uninstall-matcher-spares-bystanders.lua
-- Verdict: ok:uninstall-matcher-spares-bystanders:3/3 | violation:uninstall-matcher-spares-bystanders:<n>-failed

local NAME = "uninstall-matcher-spares-bystanders"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local un = proc.run({ argv = { "uname", "-s" }, timeout_ms = 5000 })
if text.trim(un.stdout or "") ~= "Darwin" then
    out.line("  this fixture exercises pgrep/pkill -x against a real executable name; the matcher's behaviour is a Darwin question.")
    verdict.emit("skip:" .. NAME .. ":not-darwin", 2)
end
-- The refusal that protects a live tray. Deliberately BEFORE any decoy starts.
if proc.run({ argv = { "pgrep", "-x", "tillandsias-tray" }, timeout_ms = 5000 }).code == 0 then
    out.line("  a real tray is running and arm 2 would kill it. This is a SKIP, not a pass: the matcher was not exercised.")
    verdict.emit("skip:" .. NAME .. ":live-tray-present", 2)
end

local function lines(s)
    local t = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end
-- Exactly ONE complete block: from the first opener to the first column-0 `fi`.
-- (The .sh's first draft truncated with `head -6`; eval failed, `|| true`
-- swallowed it and arm 1 passed with nothing executed. Arm 2 caught it.)
local function block(path, is_opener)
    local good, src = pcall(fs.read, path)
    if not good then return nil end
    local out_, on = {}, false
    for _, l in ipairs(lines(src)) do
        if not on and is_opener(l) then on = true end
        if on then out_[#out_ + 1] = l; if l == "fi" then break end end
    end
    if #out_ == 0 then return nil end
    return table.concat(out_, "\n") .. "\n"
end

local REL = "target/plan-scratch/uninstall-matcher-" .. tostring(time.now_ms())
local W = ROOT .. "/" .. REL
fs.mkdir(REL)
local function finish(line, code)
    proc.run({ argv = { "rm", "-rf", W }, timeout_ms = 30000 })
    verdict.emit(line, code)
end
local function parses(rel)
    return proc.run({ argv = { "/bin/bash", "-n", W .. "/" .. rel }, timeout_ms = 10000 }).code == 0
end

local BLOCK = block("scripts/uninstall.sh", function(l) return l == 'if [[ "$IS_MACOS" == true ]]; then' end)
if not BLOCK then finish("violation:" .. NAME .. ":tray-stop-block-not-found", 1) end
fs.write(REL .. "/uninstall-block.sh", BLOCK)
if not parses("uninstall-block.sh") then
    out.line("  the extracted block is not valid shell, so executing it would prove nothing and every arm would pass vacuously.")
    finish("violation:" .. NAME .. ":tray-stop-block-does-not-parse", 1)
end
if not BLOCK:find("tillandsias-tray", 1, true) then
    out.line("  the fixture locates the stop by its IS_MACOS guard; if that was renamed, update this fixture, do not delete the assertion.")
    finish("violation:" .. NAME .. ":tray-stop-block-not-found", 1)
end

-- The driver starts the subject process, SOURCES the block in the same shell
-- (as the .sh's eval did), and reports whether the subject survived.
fs.write(REL .. "/driver.sh", [[
set -u
blk=$1 mode=$2 tmp=$3
IS_MACOS=true
say() { :; }
if [ "$mode" = decoy ]; then
    ln -sf /bin/sleep "$tmp/tillandsias-tray"
    "$tmp/tillandsias-tray" 30 >/dev/null 2>&1 &
else
    : >"$tmp/tillandsias-tray.log"
    tail -f "$tmp/tillandsias-tray.log" >/dev/null 2>&1 &
fi
p=$!
sleep 1
kill -0 "$p" 2>/dev/null || { echo never-ran; exit 0; }
. "$blk" >/dev/null 2>&1 || true
sleep 1
if kill -0 "$p" 2>/dev/null; then echo alive; kill "$p" 2>/dev/null; else echo dead; fi
]])
local function drive(blk, mode)
    local r = proc.run({ argv = { "/usr/bin/env", "-u", "TILLANDSIAS_UNINSTALL_TRAY_PROC", "/bin/bash",
        W .. "/driver.sh", W .. "/" .. blk, mode, W }, timeout_ms = 60000 })
    return text.trim(r.stdout or "")
end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. (got and (" — got: " .. got) or "")); failed[#failed + 1] = name end
end

-- ARM 1: under `-f` the selector matched the whole COMMAND LINE, so an editor,
-- a grep or a tail holding a path with the tray's name was SIGTERMed then SIGKILLed.
local s1 = drive("uninstall-block.sh", "bystander")
arm("ARM 1: a process whose argv merely MENTIONS the tray literal SURVIVED the stop", s1 == "alive", s1)

-- ARM 2: arm 1 alone is satisfied by a stop that does nothing at all.
local s2 = drive("uninstall-block.sh", "decoy")
if s2 == "never-ran" then arm("ARM 2 SETUP: the decoy ran, so the control can prove something", false, s2)
else arm("ARM 2 (negative control): a genuine tray process WAS stopped", s2 == "dead", s2) end

-- ARM 3: criterion 2 says "the uninstall OR INSTALL path".
local IBLOCK = block("scripts/install-macos.sh", function(l)
    return l == "if pgrep -x tillandsias-tray >/dev/null 2>&1; then" or l == "if pgrep -f tillandsias-tray >/dev/null 2>&1; then"
end)
if not IBLOCK then
    arm("ARM 3 SETUP: the installer's stop block was found by its pgrep guard", false, "not found")
else
    fs.write(REL .. "/install-block.sh", IBLOCK)
    if not parses("install-block.sh") then
        arm("ARM 3 SETUP: the installer's block parses", false, "does not parse")
    else
        local s3 = drive("install-block.sh", "bystander")
        arm("ARM 3: the INSTALLER's stop also spared a bystander that merely mentions the literal", s3 == "alive", s3)
    end
end

if #failed > 0 then finish("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
finish("ok:" .. NAME .. ":" .. passed .. "/3", 0)
