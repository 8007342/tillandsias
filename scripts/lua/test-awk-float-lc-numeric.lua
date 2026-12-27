#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1254-fdsu, order:2278-x4tw, order:1587-qqzs, order:2899-pgj3
-- @env PATH TILLANDSIAS_AWKLC_PIDFILE
--
-- test-awk-float-lc-numeric.lua — the measurement producers must emit a DOT
-- decimal separator even when the host's numeric locale uses a comma.
-- (Port of scripts/test-awk-float-lc-numeric.sh, order 2710-nyjs.)
--
-- WHY THIS EXISTS. awk's "%.2f" honours LC_NUMERIC: on a comma-decimal host it
-- prints 100,00, and every consumer in this tree parses with a [0-9.] class, so
-- the comma TRUNCATES the number instead of failing to match (100,00 reads as
-- 100). Every CI lane runs LC_NUMERIC=C or en_US, where the defect cannot show,
-- so merely RUNNING the producers proves nothing. This fixture INJECTS a comma
-- locale around each producer and asserts ^[0-9]+\.[0-9]+$ on its fields.
--
-- INJECTION. BSD/one-true awk (macOS) honours LC_NUMERIC on output always. GNU
-- awk honours it only with --use-lc-numeric, so on a GNU awk host an `awk` shim
-- that adds the flag is put first on PATH. NEVER export POSIXLY_CORRECT to reach
-- gawk: bash 3.2 in POSIX mode rejects `done < <(...)`.
-- The locale is chosen by MEASUREMENT (it must make awk print 1,00), never by name.
--
-- THE PRODUCERS are the awk ratios of scripts/hooks/pre-commit-openspec.sh, the
-- shell awk floats left in a path every host runs. Their commands are read out of
-- the hook and run as they stand there, since running the hook itself means making
-- a commit. freshness-inventory.sh was the producer until it became Lua (2899-pgj3).
--
-- MUTATION ARM. The same commands, written into a SCRATCH TREE (the
-- fixture kit's, under the gitignored target/plan-scratch) with their LC_ALL=C
-- pins stripped and run the same way; the assertion MUST go red. No mutant is
-- ever in a tracked path (2278-x4tw). A TERM ends the runner at once (its
-- signal handler, 2020-ffzn) and a KILL runs nothing, so either can leave the
-- tree behind in scratch, never in git's view of the checkout
-- (scripts/lua/test-awk-float-lc-numeric-signal.lua).
--
-- A static arm then asks that every awk float in the hook carries the pin, which
-- also covers one the extraction below would not recognise.
--
-- TILLANDSIAS_AWKLC_PIDFILE (signal fixture only): <pidfile>.ready is written
-- once the mutants exist, holding the scratch dir's absolute path.
--
-- Usage: tillandsias-plan script run scripts/lua/test-awk-float-lc-numeric.lua

local F = require("common.fixture")
local ROOT = F.repo_root()
local SH = F.direct_shell()
local PATH = env.get("PATH") or "/usr/bin:/bin"
local PIDFILE = env.get("TILLANDSIAS_AWKLC_PIDFILE") or ""

local pass, fail, skipped = 0, 0, 0
local function ok(m) out.line("  ok: " .. m); pass = pass + 1 end
local function bad(m) out.line("  FAIL: " .. m); fail = fail + 1 end
local function is_dot(v) return v:match("^%d+%.%d+$") ~= nil end
local function write(p, s) proc.run({ argv = { "tee", p }, stdin = s, timeout_ms = 10000 }) end

-- The kit's scratch (target/plan-scratch, gitignored): the runner's rm policy
-- deletes there without consent, which it does not grant under $TMPDIR.
local K = F.new("awklc")
local TMP = K:scratch().abs
local function cleanup() K:cleanup() end

local AWK = F.which("awk", PATH)
if not AWK then cleanup(); verdict.emit("could-not-run:awk-float-lc-numeric:no-awk-on-path", 3) end
local SHIM_PATH = PATH
local ver = proc.run({ argv = { AWK, "--version" }, timeout_ms = 10000 })
if (ver.stdout or ""):find("GNU Awk", 1, true) then
    proc.run({ argv = { "mkdir", "-p", TMP .. "/awkshim" }, timeout_ms = 10000 })
    write(TMP .. "/awkshim/awk", '#!/bin/sh\nexec "' .. AWK .. '" --use-lc-numeric "$@"\n')
    proc.run({ argv = { "chmod", "+x", TMP .. "/awkshim/awk" }, timeout_ms = 10000 })
    SHIM_PATH = TMP .. "/awkshim:" .. PATH
    AWK = TMP .. "/awkshim/awk"
end

-- ── find a comma locale by measurement ──────────────────────────────────────
local cands = { "fr_CH.UTF-8", "de_DE.UTF-8", "fr_FR.UTF-8", "en_DK.UTF-8", "en_DK.utf8", "de_DE.utf8" }
local la = proc.run({ argv = { "locale", "-a" }, timeout_ms = 10000 })
for l in (la.stdout or ""):gmatch("[^\n]+") do
    local low = l:lower()
    for _, pre in ipairs({ "de", "fr", "es", "it", "nl", "pt", "da", "sv", "en_dk" }) do
        if low:sub(1, #pre) == pre then cands[#cands + 1] = l; break end
    end
end
local COMMA
for _, l in ipairs(cands) do
    local r = proc.run({ argv = { AWK, 'BEGIN{printf "%.2f", 1}' }, env = { PATH = SHIM_PATH, LC_ALL = l }, timeout_ms = 10000 })
    if r.code == 0 and r.stdout == "1,00" then COMMA = l; break end
end
if not COMMA then
    -- Loud, not green: the host cannot score this, and saying ok would be a lie.
    cleanup()
    out.line("unscoreable:awk-float-lc-numeric:no-comma-locale-on-host")
    verdict.skip("awk-float-lc-numeric", "no-comma-locale-on-host")
end
out.line("# injected comma locale: " .. COMMA .. " (awk prints 1,00 under it)")

-- inject: run argv under the comma locale with the shimmed PATH.
local function inject(argv, extra)
    local e = { PATH = SHIM_PATH, LC_ALL = COMMA }
    for k, v in pairs(extra or {}) do e[k] = v end
    return proc.run({ argv = argv, cwd = ROOT, env = e, timeout_ms = 300000 }).stdout or ""
end

-- ── the scratch tree: the hook's awk commands, as they stand and unpinned ───
local HOOK = "scripts/hooks/pre-commit-openspec.sh"
local TREE = TMP .. "/tree/scripts"
proc.run({ argv = { "mkdir", "-p", TREE }, timeout_ms = 10000 })
local cmds = {}
for c in fs.read(HOOK):gmatch("LC_ALL=C awk [^\n]-'BEGIN{[^\n']*}'") do cmds[#cmds + 1] = c .. "; echo" end
if #cmds == 0 then bad(HOOK .. " has no LC_ALL=C-pinned awk float to run") end
local PINNED, UNPINNED = TREE .. "/hook-ratio-pinned.sh", TREE .. "/hook-ratio-unpinned.sh"
local body = "elapsed=3\nbudget=2\n" .. table.concat(cmds, "\n") .. "\n"
write(PINNED, body)
write(UNPINNED, (body:gsub("LC_ALL=C ", "")))
-- The signal fixture sends TERM once <pidfile>.ready exists: the mutants exist from here on.
if PIDFILE ~= "" then write(PIDFILE .. ".ready", TMP .. "\n") end

-- every_dot: true, or false and the first offending value ("none" for no values).
local function every_dot(vals)
    if #vals == 0 then return false, "none" end
    for _, v in ipairs(vals) do if not is_dot(v) then return false, v end end
    return true
end

-- ── 1. the hook's ratios: 3/2 in each command's own format ──────────────────
local function ratios(script)
    local vals = {}
    for line in inject({ SH, script }):gmatch("[^\n]+") do vals[#vals + 1] = line end
    return vals
end
local v = ratios(PINNED)
local good, bv = every_dot(v)
if good and #v == #cmds then ok("pre-commit-openspec: " .. #v .. " ratio(s)=" .. table.concat(v, " ") .. " under " .. COMMA)
else bad("pre-commit-openspec emitted '" .. bv .. "' (" .. #v .. " of " .. #cmds .. " values) under " .. COMMA .. " (want dot decimals)") end
v = ratios(UNPINNED)
local commas = 0
for _, x in ipairs(v) do if x:find("^%d+,%d+$") then commas = commas + 1 end end
if #cmds == 0 or commas < #cmds then bad("mutation arm vacuous: " .. commas .. " of " .. #cmds .. " unpinned ratios show a comma: '" .. table.concat(v, " ") .. "'")
else ok("mutation arm: the unpinned ratios are '" .. table.concat(v, " ") .. "' (red as they must be)") end

-- (retired) freshness-inventory is scripts/lua/freshness-inventory.lua (2899-pgj3):
-- string.format, no awk, and no caller locale reaches the script runner.

-- ── 2. (retired) measure-bands is scripts/lua/measure-bands.lua (2699-7r59);
-- scripts/lua/test-refusal-calibration-network.lua arm B4 covers it.

-- ── 3. (retired) select-work-batch is scripts/lua/select-work-batch.lua (2792-7j8a):
-- it formats with string.format and runs no awk, and the script runner does not
-- forward LC_ALL, so no caller locale can reach its numbers.

-- ── 4. pre-commit-openspec.sh: static — every %.Nf awk carries the pin ──────
local unpinned = {}
local n = 0
for line in fs.read("scripts/hooks/pre-commit-openspec.sh"):gmatch("[^\n]*") do
    n = n + 1
    if line:find("awk .*%%%.%df") and not line:find("LC_ALL=C awk", 1, true) then
        unpinned[#unpinned + 1] = n .. ":" .. line
    end
end
if #unpinned == 0 then ok("pre-commit-openspec: every %.Nf awk is LC_ALL=C-pinned (static)")
else bad("pre-commit-openspec has an unpinned %.Nf awk: " .. table.concat(unpinned, " | ")) end

cleanup()
if fail > 0 then
    verdict.emit("violation:awk-float-lc-numeric:" .. fail .. " failed, " .. pass .. " passed", 1)
end
verdict.ok("awk-float-lc-numeric", tostring(pass) .. (skipped > 0 and (" (skipped=" .. skipped .. ")") or ""))
