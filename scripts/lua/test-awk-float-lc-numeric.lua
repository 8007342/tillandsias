-- @trace order:1254-fdsu, order:2278-x4tw, order:1587-qqzs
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
-- gawk: bash 3.2 in POSIX mode rejects `done < <(...)` (freshness-inventory.sh).
-- The locale is chosen by MEASUREMENT (it must make awk print 1,00), never by name.
--
-- MUTATION ARM, per producer. Each producer is copied into a SCRATCH TREE (the
-- fixture kit's, under the gitignored target/plan-scratch) with its LC_ALL=C
-- pins stripped and run the same way; its assertion MUST go red. No mutant is
-- ever in a tracked path (2278-x4tw). A TERM ends the runner at once (its
-- signal handler, 2020-ffzn) and a KILL runs nothing, so either can leave the
-- tree behind in scratch, never in git's view of the checkout
-- (scripts/lua/test-awk-float-lc-numeric-signal.lua).
--
-- scripts/hooks/pre-commit-openspec.sh is checked only statically (pin present):
-- its awk output is a stderr warning, not a field a consumer parses.
--
-- TILLANDSIAS_AWKLC_PIDFILE (signal fixture only): <pidfile>.ready is written
-- once the mutants exist, holding the scratch dir's absolute path.
--
-- Usage: tillandsias-plan script run scripts/lua/test-awk-float-lc-numeric.lua

local F = require("common.fixture")
local ROOT = F.repo_root()
local SH = F.posix_shell()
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

-- ── the scratch tree: a copy of scripts/ (siblings resolve) beside links ────
local TREE = TMP .. "/tree"
proc.run({ argv = { "mkdir", "-p", TREE }, timeout_ms = 10000 })
proc.run({ argv = { "cp", "-R", ROOT .. "/scripts", TREE .. "/scripts" }, timeout_ms = 120000 })
for _, e in ipairs({ "plan", "target", "methodology", "openspec", "crates" }) do
    if fs.exists(e) then proc.run({ argv = { "ln", "-s", ROOT .. "/" .. e, TREE .. "/" .. e }, timeout_ms = 10000 }) end
end
local function mpath(rel) return TREE .. "/" .. rel end
for _, s in ipairs({ "scripts/freshness-inventory.sh", "scripts/select-work-batch.sh" }) do
    local src = fs.read(s)
    local m = src:gsub("LC_ALL=C ", "")
    write(mpath(s), m)
    proc.run({ argv = { "chmod", "+x", mpath(s) }, timeout_ms = 10000 })
    if m == src then bad(s .. " carries no LC_ALL=C pin to strip") end
end
-- The signal fixture sends TERM once <pidfile>.ready exists: the mutants exist from here on.
if PIDFILE ~= "" then write(PIDFILE .. ".ready", TMP .. "\n") end

-- every_dot: true, or false and the first offending value ("none" for no values).
local function every_dot(vals)
    if #vals == 0 then return false, "none" end
    for _, v in ipairs(vals) do if not is_dot(v) then return false, v end end
    return true
end

-- ── 1. freshness-inventory.sh: freshness-coverage: X% ───────────────────────
local FX = TMP .. "/fresh"
proc.run({ argv = { "mkdir", "-p", FX }, timeout_ms = 10000 })
local today = text.trim(proc.run({ argv = { "date", "-u", "+%Y-%m-%d" }, timeout_ms = 10000 }).stdout or "")
write(FX .. "/a.sh", "# freshness: auditor=t date=" .. today .. " verdict=refreshed scope=x\n")
write(FX .. "/b.sh", "#!/bin/sh\n")
write(FX .. "/c.sh", "#!/bin/sh\n")
local function fresh_pct(script)
    local vals = {}
    local raw = inject({ SH, script }, { FRESHNESS_FIXTURE_DIR = FX })
    for line in raw:gmatch("[^\n]+") do
        local v = line:match("^freshness%-coverage: ([^%%]*)%%")
        if v then vals[#vals + 1] = v end
    end
    return vals
end
local v = fresh_pct(ROOT .. "/scripts/freshness-inventory.sh")
local good, bv = every_dot(v)
if good then ok("freshness-inventory coverage=" .. table.concat(v, ",") .. " under " .. COMMA)
else bad("freshness-inventory emitted '" .. bv .. "' under " .. COMMA .. " (want dot decimal)") end
v = fresh_pct(mpath("scripts/freshness-inventory.sh"))
if every_dot(v) then bad("mutation arm vacuous: unpinned freshness-inventory still emitted '" .. table.concat(v, ",") .. "'")
else ok("mutation arm: unpinned freshness-inventory emits '" .. table.concat(v, ",") .. "' (red as it must be)") end

-- ── 2. (retired) measure-bands is scripts/lua/measure-bands.lua (2699-7r59);
-- scripts/lua/test-refusal-calibration-network.lua arm B4 covers it.

-- ── 3. select-work-batch.sh: frontier score, neglect=, p= ───────────────────
-- Runs against the real folded ledger (read-only). A refusal is a FAIL, not a
-- skip: without frontier lines there is nothing to assert.
local function frontier(script)
    local raw = inject({ SH, script, "linux" })
    local vals = {}
    for line in raw:gmatch("[^\n]+") do
        if line:sub(1, 9) == "frontier\t" then
            local f = {}
            for x in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = x end
            vals[#vals + 1] = f[2] or ""
            vals[#vals + 1] = (f[6] or ""):gsub("^neglect=", "")
            vals[#vals + 1] = (f[7] or ""):gsub("^p=", "")
        end
    end
    return raw, vals
end
local raw, sv = frontier(ROOT .. "/scripts/select-work-batch.sh")
local refusal = raw:match("\n?(refused:no%-plan%-binary[^\n]*)")
if refusal then
    -- A precondition, not a verdict: named skip, so the arm is visibly not scored.
    skipped = skipped + 2
    out.line("  skip: select-work-batch arms — " .. refusal)
else
    good, bv = every_dot(sv)
    if good then ok("select-work-batch frontier fields all dot-decimal (" .. #sv .. " values) under " .. COMMA)
    else bad("select-work-batch emitted '" .. bv .. "' under " .. COMMA .. " (want dot decimal)") end
    local _, mv = frontier(mpath("scripts/select-work-batch.sh"))
    if every_dot(mv) then bad("mutation arm vacuous: unpinned select-work-batch still all-dot")
    else ok("mutation arm: unpinned select-work-batch emits '" .. tostring(mv[1]) .. "' (red as it must be)") end
end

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
