#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1251-54p3, order:1384-ddua, order:2599-kjdi
--
-- test-seam-writers-canonical.lua — fixture for
-- scripts/lua/check-seam-writers-canonical.lua. Ported from
-- scripts/test-seam-writers-canonical.sh (2599-kjdi); keeps the verdict line the
-- litmus pins: ok:seam-writers-canonical-fixture:7.
--
-- Seven arms, all hermetic: each builds a small tree under fixture scratch
-- (inside the checkout, because the runner's fs is repo-rooted) instead of
-- asserting anything about the live crate, so this stays green as real writers
-- come and go.
--
-- ARM 2 is the one that justifies the guard: it rebuilds the PRE-FIX shape (a
-- module writing the seam var under a mutex of its own) and asserts the check
-- NAMES that module.
--
-- ARM 3b is the blindness probe. The guard strips `//` before matching; the
-- probe LEAVES the comment in place, so the arm exercises the stripping rather
-- than asserting it. A guard that merely claimed to ignore comments would pass
-- a test that never fed it one.
--
-- ARM 5 — CARDINALITY. THE COUNT IS THE ASSERTION; do not trim it to a
-- non-emptiness check. ARM 4 catches only TOTAL blindness. Under PARTIAL
-- blindness one writer survives, the list is non-empty, and the guard prints a
-- clean ok: while blind to the rest. Measured 2026-09-17: the old shell form
-- reported ok:seam-writers-canonical:1 on a tree with THREE writers. One writer
-- is deliberately large (40,000 real source lines): the .sh-era defect was a
-- pipe race decided by file size and filesystem speed. The Lua checker has no
-- pipe, so the arm is now a cheap invariant that a large file is still counted.
--
-- ARM 6 — SHAPE. The checker must not contain a `| grep -q` pipeline (795-imz3,
-- 792-ksr8): under pipefail that construct can report failure on a match. It
-- cannot occur in a Lua file today, which is why it is cheap to keep: it pins
-- that the checker never regresses into a shell-out pipeline.
--
-- Usage: tillandsias-plan script run scripts/lua/test-seam-writers-canonical.lua

local fixture = require "common.fixture"
local T = fixture.new("seam-writers-canonical-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-script-runner", "build it: cargo build --release -p tillandsias-plan") end
local CHECK_REL = "scripts/lua/check-seam-writers-canonical.lua"
local CHECK = fixture.repo_root() .. "/" .. CHECK_REL
local VAR, CANON = "TILLANDSIAS_PODMAN_BIN", "podman_seam_lock"
local LOCKED = "fn l() { let _g = crate::runtime_assets::" .. CANON .. "(); }"

local function writer(dir, name, extra)
    fs.mkdir(dir)
    fs.write(dir .. "/" .. name, 'fn seam() {\n    unsafe { std::env::set_var("' .. VAR
        .. '", "/bin/false") };\n}\n' .. (extra ~= "" and (extra .. "\n") or ""))
end

-- Run the checker over one scratch crate; returns rc and all output.
local function check(dir)
    local r = T:run{ PLAN, "script", "run", CHECK, "--", dir, VAR, CANON }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local function has_line(out, pat)
    for _, l in ipairs(text.lines(out)) do
        if text.is_match(l, pat) then return true end
    end
    return false
end

-- ARM 1: a writer with NO canonical reference is refused and NAMED.
local W = T:scratch()
local a1 = W.rel .. "/a1/src"
writer(a1, "lonely.rs", "")
local rc, out = check(a1)
T:arm("ARM 1: an uncanonical writer is refused and named",
    rc ~= 0 and has_line(out, [[refused:seam-writer-uncanonical:.*lonely\.rs]]), "rc=" .. rc .. ": " .. out)

-- ARM 2: THE PRE-FIX SHAPE. Two modules write the var; one uses the canonical
-- lock, the other a private mutex. The private one must be named, main.rs not.
local a2 = W.rel .. "/a2/src"
writer(a2, "main.rs", LOCKED)
writer(a2, "accel_probe.rs", "fn l() { static SEAM_LOCK: Mutex<()> = Mutex::new(()); let _g = SEAM_LOCK.lock(); }")
rc, out = check(a2)
T:arm("ARM 2: the private-mutex module is named, the canonical one is not",
    rc ~= 0 and text.contains(out, "accel_probe.rs")
        and not has_line(out, [[refused:seam-writer-uncanonical:.*main\.rs]]), "rc=" .. rc .. ": " .. out)

-- ARM 3a: a real CODE reference satisfies the check.
local a3 = W.rel .. "/a3/src"
writer(a3, "ok.rs", LOCKED)
rc, out = check(a3)
T:arm("ARM 3a: a real code reference passes",
    rc == 0 and has_line(out, [[^ok:seam-writers-canonical:1$]]), "rc=" .. rc .. ": " .. out)

-- ARM 3b: the SAME symbol, present only inside a comment, must NOT satisfy it.
local a3b = W.rel .. "/a3b/src"
writer(a3b, "commented.rs", "// serialised by " .. CANON .. ", honest")
rc, out = check(a3b)
T:arm("ARM 3b: a comment-only reference does NOT satisfy the check",
    rc ~= 0 and has_line(out, [[refused:seam-writer-uncanonical:.*commented\.rs]]), "rc=" .. rc .. ": " .. out)

-- ARM 4: POSITIVE CONTROL. No writers at all must refuse, never report ok:0.
local a4 = W.rel .. "/a4/src"
fs.mkdir(a4)
fs.write(a4 .. "/empty.rs", "fn nothing() {}\n")
rc, out = check(a4)
T:arm("ARM 4: a vanished target refuses rather than passing vacuously",
    rc ~= 0 and text.contains(out, "refused:seam-var-has-no-writers:" .. VAR), "rc=" .. rc .. ": " .. out)

-- ARM 5: CARDINALITY, with one large writer (see header).
local a5 = W.rel .. "/a5/src"
writer(a5, "small_a.rs", LOCKED)
writer(a5, "small_b.rs", LOCKED)
local pad = {}
for i = 0, 39999 do
    pad[#pad + 1] = "    let _padding_" .. i .. ' = "a moderately long source line, as real code is";'
end
writer(a5, "large.rs", LOCKED .. "\n" .. table.concat(pad, "\n"))
rc, out = check(a5)
T:arm("ARM 5: all three writers counted, the large one included",
    rc == 0 and has_line(out, [[^ok:seam-writers-canonical:3$]]), "rc=" .. rc .. ": " .. out)

-- ARM 6: SHAPE. No SIGPIPE-prone `| grep -q` in the checker. Whole comment
-- lines (`--`) are dropped first, so the checker's own prose about the old
-- pipeline does not match; only whole lines, so a real pipeline after code on
-- the same line is never hidden.
local hits = 0
for _, l in ipairs(text.lines(fs.read(CHECK_REL) or "")) do
    if not l:find("^%s*%-%-") and text.is_match(l, [[\|\s*grep\s+-[A-Za-z]*q]]) then hits = hits + 1 end
end
T:arm("ARM 6: the checker contains no SIGPIPE-prone | grep -q pipeline", hits == 0,
    hits .. " pipeline(s) pipe into grep -q; capture then match instead")

T:finish{
    ok = function(p) return "ok:seam-writers-canonical-fixture:" .. p end,
    fail = function(n) return "refused:seam-writers-canonical-fixture:" .. n .. "-arm(s)-failed" end,
}
