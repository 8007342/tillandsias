#!/usr/bin/env -S tillandsias-plan script run
-- inputs: build.sh Cargo.toml scripts/build-macos-tray.sh scripts/check-no-competing-gate.sh scripts/lua/check-test-baseline.lua scripts/gate-changed.sh scripts/gate-stamp.sh scripts/lib-dispatch-reap.sh scripts/lib-env-forward.sh scripts/local-ci.sh scripts/lua/check-cross-target-build.lua scripts/lua/check-portability-idioms.lua scripts/lua/nextest-to-libtest.lua scripts/lua/replay-intake-on-evictions.lua scripts/lua/test-archiver-ruby-could-not-run.lua scripts/lua/test-gate-changed-parallel-fixtures.lua scripts/lua/test-toolbox-refusal-wsl-exception.lua scripts/plan-binary-probe.sh scripts/podman-neutralize-proxy.sh scripts/timing-log.sh scripts/with-tillandsias-builder.sh scripts/with-wsl2-builder.sh VERSION lib/lua/common/ crates/tillandsias-plan/
-- @trace order:1141-vf9w, spec:ci-release, order:2031-z4rm, order:2260-qw67, order:1247-amcu
--
-- test-no-competing-gate.lua — fixture for scripts/check-no-competing-gate.sh
-- (1141-vf9w). PORTED from the .sh of the same name: same arms, same trees,
-- same expected rc and token per arm (28 assertions).
--
-- REGIME: hermetic and deterministic. Every arm builds a procfs-SHAPED tree of
-- plain files and points the check at it through TILLANDSIAS_PROC_ROOT. No
-- process is spawned beyond the check itself, no signal is sent, nothing is
-- timed, nothing about THIS host is asserted. No absolute moment is encoded
-- (1130-i6xj).
--
-- WHY NOT REAL PROCESSES: the state to classify is "the host-side wrapper has
-- just died while its container-side child has not"; holding that still with
-- real sleeps tests the scheduler as much as the classifier.
--
-- CONTAINER MARKERS: the door hands a child only its allowlisted environment,
-- so TOOLBOX_PATH and friends never reach the check; every arm also drops
-- TILLANDSIAS_* (a gate's own variables, 2305-zm8j) and sets only what it
-- means. Arms assert --host-side, because an unflagged caller is silent by
-- design (the inversion, arm 8).
--
-- UNREADABLE BY STRUCTURE, NOT PERMISSION (arms 8c, 9, 10, 12): a dangling
-- symlink has nothing to read, so `test -r` is false for uid 0 and uid 1000
-- alike (chmod 000 is readable to root, which RED yolanda's WSL gate). Each
-- such arm first PROVES the read is denied, or fails saying it asserted
-- nothing.
--
-- Usage: tillandsias-plan script run scripts/lua/test-no-competing-gate.lua
-- Verdict: ok:no-competing-gate-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("no-competing-gate-fixture")
local ROOT = fixture.repo_root()
local CHECK = ROOT .. "/scripts/check-no-competing-gate.sh"
local SH = fixture.posix_shell()
local base = T:scratch()
local NUL = "\0"

local function newroot(name)
    local r = base.rel .. "/" .. name
    fs.mkdir(r .. "/1"); fs.mkdir(r .. "/self")
    fs.write(r .. "/1/cmdline", "x" .. NUL); fs.write(r .. "/1/environ", "PATH=/x" .. NUL)
    fs.write(r .. "/self/cmdline", "x" .. NUL)
    fs.write(r .. "/self/environ", "PATH=/x" .. NUL .. "TILLANDSIAS_WRAPPER_MARK=self-tok" .. NUL)
    return { rel = r, abs = base.abs .. "/" .. name }
end
-- mkproc(root, pid, token|"-", cmdline[, marker-name]) (2031-z4rm: default TILLANDSIAS_WRAPPER_MARK)
local function mkproc(r, pid, tok, cmd, name)
    local d = r.rel .. "/" .. pid
    fs.mkdir(d)
    if tok == "-" then
        fs.write(d .. "/environ", "PATH=/usr/bin" .. NUL)
    else
        fs.write(d .. "/environ", "PATH=/usr/bin" .. NUL .. (name or "TILLANDSIAS_WRAPPER_MARK") .. "=" .. tok .. NUL)
    end
    fs.write(d .. "/cmdline", cmd .. NUL)
end
-- Replace <pid>/environ with a dangling symlink, then report whether it is still readable.
local function make_unreadable(r, pid)
    local p = r.abs .. "/" .. pid .. "/environ"
    proc.run{ argv = { "rm", "-f", p }, timeout_ms = 5000 }
    proc.run{ argv = { "ln", "-s", "/nonexistent-so-there-is-nothing-to-read", p }, timeout_ms = 5000 }
    return proc.run{ argv = { "test", "-r", p }, timeout_ms = 5000 }.code == 0
end

-- run(root, args, extra_env): the check against a tree; rc and combined output.
local function run(r, args, extra)
    local e = { TILLANDSIAS_PROC_ROOT = r }
    for k, v in pairs(extra or {}) do e[k] = v end
    local argv = { SH, CHECK }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local x = proc.run{ argv = argv, env = e, env_unset = { "TILLANDSIAS_*", "TOOLBOX_PATH", "container" },
        timeout_ms = 60000 }
    return x.code, (x.stdout or "") .. (x.stderr or "")
end
local HOST = { "--host-side", "999" }
local function got(rc, out) return "rc=" .. tostring(rc) .. " [" .. out:sub(1, 400) .. "]" end
-- check: rc matches AND the output holds the token (a Lua pattern; "^" anchors a line).
local function has(out, pat)
    if pat:sub(1, 1) == "^" then return ("\n" .. out):find("\n" .. pat:sub(2)) ~= nil end
    return out:find(pat) ~= nil
end
local function check(label, want_rc, pat, rc, out) T:arm(label, rc == want_rc and has(out, pat), got(rc, out)) end

local r, rc, out

-- 1. A HEALTHY GATE: build.sh plus a live host-side wrapper in the same group.
r = newroot("healthy")
mkproc(r, 100, "tok-a", "toolbox run --container tillandsias-builder bash -l -c x")
mkproc(r, 101, "tok-a", "/usr/bin/conmon --api-version 1 -c abc")
mkproc(r, 102, "tok-a", "bash /repo/./build.sh --check")
rc, out = run(r.abs, HOST)
check("1 a live wrapper means a healthy gate, not a competitor", 0, "ok:no%-competing%-gate", rc, out)

-- 2. THE DEFECT: same group, wrapper gone.
r = newroot("stray")
mkproc(r, 101, "tok-a", "/usr/bin/conmon --api-version 1 -c abc")
mkproc(r, 102, "tok-a", "bash /repo/./build.sh --check")
rc, out = run(r.abs, HOST)
check("2 a build.sh with no live wrapper is reported", 0, "competing%-gate:", rc, out)

-- 2b. 2031-z4rm: the retired TILLANDSIAS_WRAPPER_TOKEN name is still read.
r = newroot("stray-retired-name")
mkproc(r, 101, "tok-r", "/usr/bin/conmon --api-version 1 -c abc", "TILLANDSIAS_WRAPPER_TOKEN")
mkproc(r, 102, "tok-r", "bash /repo/./build.sh --check", "TILLANDSIAS_WRAPPER_TOKEN")
rc, out = run(r.abs, HOST)
check("2b a stray gate carrying only the retired marker name is reported", 0, "competing%-gate:", rc, out)
r = newroot("healthy-retired-name")
mkproc(r, 100, "tok-r", "toolbox run --container tillandsias-builder bash -l -c x", "TILLANDSIAS_WRAPPER_TOKEN")
mkproc(r, 102, "tok-r", "bash /repo/./build.sh --check", "TILLANDSIAS_WRAPPER_TOKEN")
rc, out = run(r.abs, HOST)
check("2b a healthy gate carrying only the retired marker name is not a competitor", 0, "ok:no%-competing%-gate", rc, out)

-- 2c. 2260-qw67: a gate-changed measurement harness is not a gate; with a build.sh it is.
r = newroot("harness")
mkproc(r, 102, "tok-a", "bash /repo/scripts/gate-changed.sh --run --intake")
mkproc(r, 103, "tok-a", "tillandsias-plan script run scripts/lua/replay-intake-on-evictions.lua")
rc, out = run(r.abs, HOST)
check("2c a gate-changed measurement harness is not a competing gate", 0, "^ok:no%-competing%-gate", rc, out)
mkproc(r, 104, "tok-a", "bash /repo/./build.sh --check")
rc, out = run(r.abs, HOST)
check("2c a harness group that holds a build.sh is still reported", 0, "competing%-gate: a build%.sh", rc, out)

-- 3. conmon-only groups are idle residue (seven of them on an idle yoga).
r = newroot("idle")
for _, p in ipairs{ 201, 202, 203, 204, 205, 206, 207 } do mkproc(r, p, "tok-" .. p, "/usr/bin/conmon --api-version 1 -c abc") end
rc, out = run(r.abs, HOST)
check("3 conmon-only groups are residue, not competitors", 0, "ok:no%-competing%-gate", rc, out)

-- 4. DEBRIS IS NOT CONTENTION: leaked `sleep 600` children of a finished gate.
r = newroot("debris")
mkproc(r, 301, "tok-d", "/usr/bin/conmon --api-version 1 -c abc")
mkproc(r, 302, "tok-d", "sleep 600")
mkproc(r, 303, "tok-d", "sleep 600")
rc, out = run(r.abs, HOST)
check("4 leaked non-build.sh children are not a competing gate", 0, "ok:no%-competing%-gate", rc, out)

-- 5. NO PROCFS IS COULD-NOT-RUN, never "none found" (965-sxec).
rc, out = run(base.abs .. "/absent-root", HOST)
check("5 an unreadable procfs is could-not-run, not a clean answer", 3, "could%-not%-run:competing%-gate:no%-procfs", rc, out)

-- 6. ADVISORY vs REFUSING: one detection, two exit codes.
r = newroot("refusing")
mkproc(r, 101, "tok-a", "/usr/bin/conmon --api-version 1 -c abc")
mkproc(r, 102, "tok-a", "bash /repo/./build.sh --check")
rc, out = run(r.abs, HOST, { TILLANDSIAS_COMPETING_GATE_ADVISORY = "0" })
check("6 refusing mode exits non-zero on the same detection", 1, "competing%-gate:", rc, out)
rc, out = run(r.abs, HOST)
check("6 advisory mode says so and does not block", 0, "advisory:competing%-gate:1", rc, out)

-- 7. An untokened build.sh elsewhere is invisible.
r = newroot("untokened")
mkproc(r, 401, "-", "bash /other-repo/./build.sh --check")
rc, out = run(r.abs, HOST)
check("7 an untokened build.sh elsewhere is not this checkout's competitor", 0, "ok:no%-competing%-gate", rc, out)

-- 8. AN UNFLAGGED CALLER IS SILENT — the inversion itself.
r = newroot("unflagged")
mkproc(r, 101, "tok-a", "/usr/bin/conmon --api-version 1 -c abc")
mkproc(r, 102, "tok-a", "bash /repo/./build.sh --check")
rc, out = run(r.abs, {})
check("8 an unflagged caller is silent, not accusing", 3, "could%-not%-run:competing%-gate:no%-host%-side%-assertion", rc, out)

-- 8b. THE CALLER CONTRACT: host-side asserted, no token exported.
r = newroot("tokenless")
fs.write(r.rel .. "/self/environ", "PATH=/x" .. NUL)
rc, out = run(r.abs, HOST)
check("8b host-side asserted but no token exported is a caller bug (2)", 2, "refused:competing%-gate:caller%-contract", rc, out)

-- 8c. BLIND: our own environ unreadable.
r = newroot("blindself")
if make_unreadable(r, "self") then
    T:arm("8c premise: an unreadable self environ", false, "test -r succeeded on a dangling symlink — this arm would have asserted nothing")
else
    rc, out = run(r.abs, HOST)
    check("8c an unreadable own-environ is blind (3), never a clean tree", 3, "could%-not%-run:competing%-gate:blind", rc, out)
end

-- 9. AN UNREADABLE WRAPPER-SHAPED PROCESS SUSPENDS THE ACCUSATION.
r = newroot("opaque")
mkproc(r, 101, "tok-a", "/usr/bin/conmon --api-version 1 -c abc")
mkproc(r, 102, "tok-a", "bash /repo/./build.sh --check")
mkproc(r, 103, "tok-b", "toolbox run --container tillandsias-builder bash -l -c x")
if make_unreadable(r, 103) then
    T:arm("9 premise: an unreadable environ", false, "neither a dangling symlink nor an absent file denied the read")
else
    rc, out = run(r.abs, HOST)
    check("9 an unreadable process suspends the accusation", 3, "could%-not%-run:competing%-gate:unreadable%-processes", rc, out)
end

-- 10. AN UNREADABLE NON-WRAPPER DOES NOT SUSPEND (the 286-of-486 floor).
r = newroot("floor")
mkproc(r, 101, "tok-a", "/usr/bin/conmon --api-version 1 -c abc")
mkproc(r, 102, "tok-a", "bash /repo/./build.sh --check")
mkproc(r, 103, "tok-c", "/usr/lib/systemd/systemd --user")
if make_unreadable(r, 103) then
    T:arm("10 premise: an unreadable non-wrapper", false, "could not construct an unreadable non-wrapper")
else
    rc, out = run(r.abs, HOST)
    check("10 an unreadable NON-wrapper does not suspend the accusation", 0, "competing%-gate:", rc, out)
end

-- 11. BOTH OPAQUE INCREMENTS SHARE ONE RULE (structural pin; "passes -r, fails
--     open" cannot be built in a fake tree without root).
do
    local src = fs.read("scripts/check-no-competing-gate.sh") or ""
    local function count(needle)
        local n, i = 0, 1
        while true do
            local s, e = src:find(needle, i, true)
            if not s then return n end
            n, i = n + 1, e + 1
        end
    end
    local calls = count('_opaque_candidate "$d" && opaque=$((opaque + 1))')
    local bare = count("opaque=$((opaque + 1))")
    T:arm("11 both opaque increments go through _opaque_candidate", calls == 2 and bare == 2,
        bare .. " total, " .. calls .. " through _opaque_candidate (want 2 and 2)")
end

-- 12. A wrapper-shaped ZOMBIE is nobody's live wrapper.
r = newroot("zombie")
mkproc(r, 101, "tok-a", "/usr/bin/conmon --api-version 1 -c abc")
mkproc(r, 102, "tok-a", "bash /repo/./build.sh --check")
mkproc(r, 103, "tok-d", "toolbox run --container tillandsias-builder bash -l -c x")
local zombie_readable = make_unreadable(r, 103)
fs.write(r.rel .. "/103/status", "Name:\tbash\nState:\tZ (zombie)\n")
if zombie_readable then
    T:arm("12 premise: the zombie's environ is unreadable", false, "this arm would have asserted nothing")
else
    rc, out = run(r.abs, HOST)
    check("12 a wrapper-shaped ZOMBIE does not suspend the accusation", 0, "competing%-gate:", rc, out)
end

-- 13. 1247-amcu: every caller-contract refusal says why and what clears it,
--     and its remedy, executed, clears it.
local function afford(label, o, remedy)
    T:arm(label, has(o, "^  why: ") and o:find("  remedy: " .. remedy, 1, true) ~= nil, o:sub(1, 400))
end
local function clears(label, o) T:arm(label, not o:find("caller-contract", 1, true), o:sub(1, 400)) end

r = newroot("contract")
rc, out = run(r.abs, { "--caller-context", "sideways" })
check("13 an unknown caller context is a caller bug (2)", 2, "refused:competing%-gate:caller%-contract", rc, out)
afford("13 unknown caller context names why and remedy", out, "pass --caller-context dispatched or --caller-context undispatched")
rc, out = run(r.abs, { "--caller-context", "undispatched" })
clears("13 a known caller context clears the refusal", out)

rc, out = run(r.abs, { "--host-side", "999", "--caller-context", "dispatched" })
check("13 --host-side with --caller-context is a caller bug (2)", 2, "refused:competing%-gate:caller%-contract", rc, out)
afford("13 both assertions names why and remedy", out, "drop --caller-context")
rc, out = run(r.abs, HOST)
clears("13 dropping --caller-context clears the refusal", out)

r = newroot("tokenless-remedy")
fs.write(r.rel .. "/self/environ", "PATH=/x" .. NUL)
rc, out = run(r.abs, HOST)
check("13 a tokenless host-side caller is refused (2)", 2, "refused:competing%-gate:caller%-contract", rc, out)
afford("13 no token exported names why and remedy", out, "export TILLANDSIAS_WRAPPER_MARK")
fs.write(r.rel .. "/self/environ", "PATH=/x" .. NUL .. "TILLANDSIAS_WRAPPER_MARK=self-tok" .. NUL)
rc, out = run(r.abs, HOST)
clears("13 exporting the token clears the refusal", out)

T:finish()
