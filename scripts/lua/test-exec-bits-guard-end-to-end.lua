#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_EXEC_BITS_RUNNER
-- @trace order:731-d89b, order:1116-vps5, order:2754-yygq
--
-- test-exec-bits-guard-end-to-end.lua — drive the WHOLE scripts/lua/check-script-exec-bits.lua
-- guard (ported from the .sh by 2754-yygq) against a real non-executable script
-- in a scratch repo, not its regex in isolation. Lua port of the .sh fixture.
--
-- WHY. Closing 1116-vps5 widened the guard's grep SWEEP and left its awk FILTER
-- narrow, so the new hits were discarded and nothing changed; three arms that
-- compared REGEXES passed over it. The guard is COPIED into the scratch repo
-- and run there with the scratch repo as cwd: running it against the checkout
-- would scan the REAL tree, and the positive
-- control then passes when it has to fail.
--   0 HARNESS   victim.sh is tracked 100644
--   1 REFUSE    a non-executable script invoked by path is refused
--   2 CONTROL   bit restored (index AND disk), the guard passes
--   3 CONTRACT  a backticked mention is not a caller (documented non-goal)
--
-- Usage: tillandsias-plan script run scripts/lua/test-exec-bits-guard-end-to-end.lua
-- Verdict: ok:exec-bits-guard-end-to-end:<n> arms | violation:exec-bits-guard-end-to-end:<n>-failed

local NAME = "exec-bits-guard-end-to-end"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local LUA_PATH = "scripts/lua/check-script-exec-bits.lua"
local ok_g, GUARD = pcall(fs.read, LUA_PATH)
local PB = env.get("TILLANDSIAS_EXEC_BITS_RUNNER")
if PB == nil or PB == "" then PB = fixture.plan_binary() end
if not PB or PB == "" then verdict.could_not_run(NAME, "no plan binary resolves to run " .. LUA_PATH) end
if not ok_g or not GUARD then
    verdict.could_not_run(NAME, "missing " .. LUA_PATH)
end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local REL = "target/plan-scratch/exec-bits-e2e-" .. tostring(time.now_ms())
local W = ROOT .. "/" .. REL
fs.mkdir(REL .. "/scripts/lua")
fs.write(REL .. "/" .. LUA_PATH, GUARD)

local function git(...)
    local r = proc.run({ argv = { "git", "-C", W, ... }, timeout_ms = 30000 })
    return r.code, text.trim(r.stdout or "")
end
local function sh(...) proc.run({ argv = { ... }, timeout_ms = 30000 }) end
local function cleanup() sh("rm", "-rf", W) end

if git("init", "-q") ~= 0 then cleanup(); verdict.could_not_run(NAME, "git init failed") end
git("config", "user.email", "t@e"); git("config", "user.name", "t")

-- A script invoked in a form the guard SEES (bare, at line start), left NON-EXECUTABLE.
fs.write(REL .. "/scripts/victim.sh", "#!/usr/bin/env bash\necho hi\n")
fs.write(REL .. "/scripts/caller.sh", "#!/usr/bin/env bash\nscripts/victim.sh\n")
sh("chmod", "+x", W .. "/scripts/caller.sh")
sh("chmod", "-x", W .. "/scripts/victim.sh")
git("add", "-A")
git("update-index", "--chmod=-x", "scripts/victim.sh")
git("commit", "-qm", "init")

local _, ls = git("ls-files", "-s", "scripts/victim.sh")
local mode = ls:match("^(%d+)")
if mode ~= "100644" then
    cleanup()
    verdict.emit("violation:" .. NAME .. ":harness-invalid:victim.sh is " .. tostring(mode) .. ", not 100644", 1)
end
arm("0 harness: victim.sh is tracked NON-executable (100644)", true, "")

local function guard()
    local r = proc.run({ argv = { PB, "script", "run", W .. "/" .. LUA_PATH }, cwd = W, timeout_ms = 60000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") } })
    local o = text.trim((r.stdout or "") .. "\n" .. (r.stderr or ""))
    local ls2 = text.lines(o)
    return r.code, ls2[#ls2] or ""
end

-- 1: the guard must REFUSE (the live breach before 731-d89b).
local c1, l1 = guard()
arm("1 the guard refuses a non-executable script invoked by path", c1 ~= 0, "rc=" .. tostring(c1) .. " " .. l1)

-- 2: positive control. Index AND disk bit: update-index moves only the index,
-- and the guard also tests the working file.
git("update-index", "--chmod=+x", "scripts/victim.sh")
sh("chmod", "+x", W .. "/scripts/victim.sh")
local c2, l2 = guard()
arm("2 (control) the guard passes once the bit is restored", c2 == 0, "rc=" .. tostring(c2) .. " " .. l2)

-- 3: a backticked mention is prose, deliberately unprotected (measured +25 paths, zero live exposure).
git("update-index", "--chmod=-x", "scripts/victim.sh")
sh("chmod", "-x", W .. "/scripts/victim.sh")
fs.write(REL .. "/scripts/doc-caller.sh", "# see `scripts/victim.sh` for details\n")
sh("rm", "-f", W .. "/scripts/caller.sh")
git("add", "-A"); git("commit", "-qm", "doc")
local c3, l3 = guard()
arm("3 (contract) a backticked mention does not make a script a caller", c3 == 0, "rc=" .. tostring(c3) .. " " .. l3)

cleanup()
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
