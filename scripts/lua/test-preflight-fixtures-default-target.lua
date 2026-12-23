#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1401-x76w, order:2206-js5t, order:2262-5kk6, order:2297-vrsa, order:2305-zm8j, order:2715-v3ka
-- @env PATH HOME
--
-- test-preflight-fixtures-default-target.lua — 1401-x76w's verifiable closure.
-- Port of scripts/test-preflight-fixtures-default-target.sh (2715-v3ka): its
-- arms, plus a mutant of the decider. The decider,
-- scripts/preflight-fixtures-default-target.sh, stays shell (bootstrap
-- allowlist); every arm runs a COPY of it in a scratch repo whose plan binary is
-- a stub at the default target (./target/release).
--
--   PRECONDITION  the cd-first fixture passes under both masks
--   ARM 1  an absolute CARGO_TARGET_DIR does not hide the cd-first fixture
--   ARM 2  a plan binary on PATH does not hide it (the decider strips that entry)
--   ARM 3  NEGATIVE CONTROL: the absolutising fixture is admitted under both masks
--   ARM 4  a fixture that SKIPS without the mask is refused (a skip is as blind)
--   ARM 5  a red fixture is not this class (2262-5kk6): a ungated-red; d a
--          mention, comment or advisory call is not a gate; c build.sh inline
--          gate is a note; b a .step gate is a note; e could-not-run is a note;
--          f red only from the scratch cwd is a note
--   ARM 7  no timeout command: a NAMED skip, never an unbounded run
--   ARM 8  a Lua fixture masked by a plan binary on PATH is refused (2206-js5t)
--   ARM 9  NEGATIVE CONTROL: the absolutising Lua fixture is admitted and counted
--   ARM 11 a Lua fixture red only under a gate's variables is refused (2305-zm8j)
--   ARM 12 NEGATIVE CONTROL: the same subject with env_unset is admitted
--   ARM 6  a bare run counts the one added fixture (untracked vs the base)
--   ARM 10 a helper under scripts/test-support/ is not a fixture (2297-vrsa)
--   MUTANT a decider copy that keeps plan-binary entries on PATH admits ARM 2's
--          fixture, so ARM 2 is what catches it
-- Arms 8-12 need a real Lua runner (a stub cannot run Lua) and skip by name
-- without one.
--
-- Usage:   tillandsias-plan script run scripts/lua/test-preflight-fixtures-default-target.lua
-- Verdict: ok:fixture-default-target-fixture:<n> arms | violation:fixture-default-target-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("fixture-default-target-fixture")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local DEC_REL = "scripts/preflight-fixtures-default-target.sh"
if not fs.exists(DEC_REL) then T:skip("decider-absent") end

local Wd = T:scratch("w")
local W, Wr = Wd.abs, Wd.rel
local R, Rr = W .. "/repo", Wr .. "/repo"
local function sh(script, cwd) -- run a shell snippet, for setup only
    return T:must{ SH, "-s", cwd = cwd or W, stdin = script }
end
sh('set -e\nmkdir -p repo/scripts repo/target/release pathbin ctd/release\n'
    .. 'cp "' .. ROOT .. '/' .. DEC_REL .. '" "' .. ROOT .. '/scripts/plan-binary-probe.sh" repo/scripts/\n'
    .. 'for p in repo/target/release pathbin ctd/release; do printf \'#!/bin/sh\\nexit 0\\n\' > "$p/tillandsias-plan"; chmod +x "$p/tillandsias-plan"; done\n')

local HEAD = '#!/usr/bin/env bash\nROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"\n. "$ROOT/scripts/plan-binary-probe.sh"\n'
fs.write(Rr .. "/scripts/test-cd-first.sh", HEAD
    .. 'cd / || exit 1\nP="$(resolve_plan_binary)" || { echo "no plan binary from /"; exit 2; }\n"$P" capabilities && echo "ok:cd-first"\n')
fs.write(Rr .. "/scripts/test-absolute.sh", HEAD
    .. 'P="$(cd "$ROOT" && resolve_plan_binary)" || { echo "no plan binary"; exit 2; }\ncase "$P" in /*) ;; *) P="$ROOT/${P#./}" ;; esac\ncd / || exit 1\n"$P" capabilities && echo "ok:absolute"\n')
fs.write(Rr .. "/scripts/test-skips.sh", HEAD
    .. 'cd / || exit 1\nP="$(resolve_plan_binary)" || { echo "skip:skips-fixture:no-plan-binary"; exit 0; }\n"$P" capabilities && echo "ok:skips"\n')
fs.write(Rr .. "/scripts/test-red.sh", '#!/usr/bin/env bash\necho "broken regardless"; exit 1\n')
sh("chmod +x repo/scripts/*.sh\n")

-- A clean base PATH: the host's own plan binary, if any, must not decide an arm.
local parts = {}
for d in (env.get("PATH") or "/usr/bin:/bin"):gmatch("[^:]+") do
    local has = proc.run{ argv = { "test", "-e", d .. "/tillandsias-plan" }, timeout_ms = 5000 }.code == 0
        or proc.run{ argv = { "test", "-e", d .. "/tillandsias-plan.exe" }, timeout_ms = 5000 }.code == 0
    if not has then parts[#parts + 1] = d end
end
local BASEPATH = table.concat(parts, ":")

-- run(script, args, opts) -> rc, all output, last stdout line
local function run(argv, opts)
    local r = proc.run{ argv = argv, cwd = opts.cwd or ROOT, env = opts.env, env_unset = opts.unset, timeout_ms = 300000 }
    local out = r.stdout or ""
    local last = ""
    for l in out:gmatch("[^\n]+") do last = l end
    return r.code, out .. (r.stderr or ""), last
end
local function by_ctd(args, extra, cwd, dec)
    local e = { CARGO_TARGET_DIR = W .. "/ctd", PATH = BASEPATH }
    for k, v in pairs(extra or {}) do e[k] = v end
    local argv = { SH, dec or (R .. "/" .. DEC_REL) }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return run(argv, { cwd = cwd, env = e, unset = { "TILLANDSIAS_PLAN_BIN" } })
end
local function by_path(args, dec)
    local argv = { SH, dec or (R .. "/" .. DEC_REL) }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return run(argv, { env = { PATH = W .. "/pathbin:" .. BASEPATH }, unset = { "TILLANDSIAS_PLAN_BIN", "CARGO_TARGET_DIR" } })
end
local function has(s, p) return s:find(p, 1, true) ~= nil end
local function tail2(s) local t = {} for l in s:gmatch("[^\n]+") do t[#t + 1] = l end return (t[#t - 1] or "") .. ";" .. (t[#t] or "") end

-- PRECONDITION: the masks really mask.
local rc_pc, o_pc = run({ SH, R .. "/scripts/test-cd-first.sh" }, { cwd = W, env = { CARGO_TARGET_DIR = W .. "/ctd", PATH = BASEPATH }, unset = { "TILLANDSIAS_PLAN_BIN" } })
local rc_pp, o_pp = run({ SH, R .. "/scripts/test-cd-first.sh" }, { cwd = W, env = { PATH = W .. "/pathbin:" .. BASEPATH }, unset = { "TILLANDSIAS_PLAN_BIN", "CARGO_TARGET_DIR" } })
T:arm("PRECONDITION the cd-first fixture passes under both masks", rc_pc == 0 and rc_pp == 0,
    "ctd rc=" .. tostring(rc_pc) .. ", path rc=" .. tostring(rc_pp) .. ": " .. o_pc .. o_pp)

local rc, o, last = by_ctd({ "scripts/test-cd-first.sh" })
T:arm("ARM 1 an absolute CARGO_TARGET_DIR does not hide the cd-first fixture",
    rc ~= 0 and has(o, "refused:fixture-default-target:scripts/test-cd-first.sh"), "rc=" .. tostring(rc) .. " " .. tail2(o))
rc, o = by_path({ "scripts/test-cd-first.sh" })
T:arm("ARM 2 a plan binary on PATH does not hide the cd-first fixture",
    rc ~= 0 and has(o, "refused:fixture-default-target:scripts/test-cd-first.sh"), "rc=" .. tostring(rc) .. " " .. tail2(o))
local rc3c, o3c, last3c = by_ctd({ "scripts/test-absolute.sh" })
local rc3p, o3p = by_path({ "scripts/test-absolute.sh" })
T:arm("ARM 3 the absolutising fixture is admitted under both masks",
    rc3c == 0 and rc3p == 0 and last3c == "ok:fixture-default-target:1 checked", "ctd rc=" .. tostring(rc3c) .. " path rc=" .. tostring(rc3p) .. " " .. tail2(o3c .. o3p))
rc, o = by_ctd({ "scripts/test-skips.sh" })
T:arm("ARM 4 a fixture that skips without the mask is refused",
    rc ~= 0 and has(o, "refused:fixture-default-target:scripts/test-skips.sh"), "rc=" .. tostring(rc) .. " " .. tail2(o))

rc, o = by_ctd({ "scripts/test-red.sh" })
T:arm("ARM 5a a red fixture no gate runs is refused, in its own words",
    rc == 1 and has(o, "refused:fixture-default-target:ungated-red:scripts/test-red.sh") and has(o, "broken regardless") and has(o, "why:"),
    "rc=" .. tostring(rc) .. " " .. tail2(o))
sh("mkdir -p repo/scripts/gate-steps.d\n")
fs.write(Rr .. "/scripts/gate-steps.d/010-mention.step", 'STEP_SCRIPT="scripts/test-other.sh"\nSTEP_READS="scripts/test-red.sh"\n# STEP_SCRIPT="scripts/test-red.sh"\n')
fs.write(Rr .. "/build.sh", '    # _run bash "$SCRIPT_DIR/scripts/test-red.sh" 2>&1\n    _run bash "$SCRIPT_DIR/scripts/test-red.sh" 2>&1 || true\n')
rc, o = by_ctd({ "scripts/test-red.sh" })
T:arm("ARM 5d a mention, a comment and an advisory call are not gates",
    rc == 1 and has(o, "ungated-red:scripts/test-red.sh"), "rc=" .. tostring(rc) .. " " .. tail2(o))
fs.write(Rr .. "/build.sh", '    if ! _run bash "$SCRIPT_DIR/scripts/test-red.sh" 2>&1; then\n')
rc, o = by_ctd({ "scripts/test-red.sh" })
T:arm("ARM 5c one build.sh runs inline is a note that says so",
    rc == 0 and has(o, "scripts/test-red.sh:rc=1 gated-by: build.sh inline step — broken regardless") and not has(o, "refused:"),
    "rc=" .. tostring(rc) .. " " .. tail2(o))
T:must{ "rm", "-f", R .. "/build.sh" }
fs.write(Rr .. "/scripts/gate-steps.d/020-red.step", 'STEP_SCRIPT="scripts/test-red.sh"\n')
rc, o = by_ctd({ "scripts/test-red.sh" })
T:arm("ARM 5b one a step runs is a note naming the step",
    rc == 0 and has(o, "scripts/test-red.sh:rc=1 gated-by: step 020-red.step — broken regardless") and not has(o, "refused:"),
    "rc=" .. tostring(rc) .. " " .. tail2(o))
T:must{ "rm", "-rf", R .. "/scripts/gate-steps.d" }
fs.write(Rr .. "/scripts/test-cnr.sh", '#!/usr/bin/env bash\necho "could-not-run:x:no-tool"; exit 3\n')
sh("chmod +x repo/scripts/test-cnr.sh\n")
rc, o = by_ctd({ "scripts/test-cnr.sh" })
T:arm("ARM 5e could-not-run is a note, not a red",
    rc == 0 and has(o, "note:fixture-default-target:could-not-run:scripts/test-cnr.sh — could-not-run:x:no-tool"), "rc=" .. tostring(rc) .. " " .. tail2(o))
fs.write(Rr .. "/scripts/test-cnr.sh", '#!/usr/bin/env bash\n[ -d scripts ] || { echo "not in the checkout"; exit 1; }\necho ok:cwd\n')
rc, o = by_ctd({ "scripts/test-cnr.sh" })
T:arm("ARM 5f one red only from the scratch cwd is a note that says so",
    rc == 0 and has(o, "note:fixture-default-target:red-only-from-scratch-cwd:scripts/test-cnr.sh:rc=1 — not in the checkout"), "rc=" .. tostring(rc) .. " " .. tail2(o))
T:must{ "rm", "-f", R .. "/scripts/test-cnr.sh" }

rc, o, last = by_ctd({ "scripts/test-cd-first.sh" }, { TILLANDSIAS_DEFAULT_TARGET_TIMEOUT_CMD = "none" })
T:arm("ARM 7 with no timeout command the decider skips by name instead of running unbounded",
    rc == 0 and last == "skip:fixture-default-target:no-timeout-command", "rc=" .. tostring(rc) .. " " .. tail2(o))

-- ARMS 8-12: Lua fixtures run by a real runner copied to the default target of a
-- second scratch repo and to a PATH directory (the mask).
local REALP = fixture.plan_binary()
local caps = REALP ~= "" and (proc.run{ argv = { REALP, "capabilities" }, timeout_ms = 30000 }.stdout or "") or ""
local has_script = false
for l in caps:gmatch("[^\n]+") do if l == "script" then has_script = true end end
if not has_script then
    out.line("skip: arms 8-12: no real Lua runner")
else
    local L, Lr = W .. "/lrepo", Wr .. "/lrepo"
    sh('set -e\nmkdir -p lrepo/scripts/lua lrepo/target/release lpath\ngit init -q lrepo\n'
        .. 'cp "' .. ROOT .. '/' .. DEC_REL .. '" "' .. ROOT .. '/scripts/plan-binary-probe.sh" lrepo/scripts/\n'
        .. 'cp "' .. REALP .. '" lrepo/target/release/tillandsias-plan\ncp "' .. REALP .. '" lpath/tillandsias-plan\n')
    fs.write(Lr .. "/scripts/res-cd-first.sh", '. scripts/plan-binary-probe.sh\ncd / || exit 1\nP="$(resolve_plan_binary)" || exit 2\n"$P" capabilities >/dev/null\n')
    fs.write(Lr .. "/scripts/res-absolute.sh", '. scripts/plan-binary-probe.sh\nP="$(resolve_plan_binary)" || exit 2\ncase "$P" in /*) ;; *) P="$PWD/${P#./}" ;; esac\ncd / || exit 1\n"$P" capabilities >/dev/null\n')
    local function lua_fixture(name, script, extra)
        fs.write(Lr .. "/scripts/lua/test-" .. name .. ".lua", 'local r = proc.run{ argv = { "' .. SH .. '", "scripts/' .. script .. '" }' .. (extra or "")
            .. ', timeout_ms = 60000 }\nif r.ok then verdict.ok("lua-' .. name .. '") end\nverdict.refused("lua-' .. name .. '")\n')
    end
    lua_fixture("cd-first", "res-cd-first.sh"); lua_fixture("absolute", "res-absolute.sh")
    local function by_lpath(f)
        return run({ SH, L .. "/" .. DEC_REL, f }, { cwd = L, env = { PATH = W .. "/lpath:" .. BASEPATH },
            unset = { "TILLANDSIAS_PLAN_BIN", "TILLANDSIAS_SCRIPT_RUNNER_BIN", "CARGO_TARGET_DIR" } })
    end
    rc, o = by_lpath("scripts/lua/test-cd-first.lua")
    T:arm("ARM 8 a Lua fixture masked by a plan binary on PATH is refused",
        rc ~= 0 and has(o, "refused:fixture-default-target:scripts/lua/test-cd-first.lua"), "rc=" .. tostring(rc) .. " " .. tail2(o))
    rc, o, last = by_lpath("scripts/lua/test-absolute.lua")
    T:arm("ARM 9 the absolutising Lua fixture is admitted and counted",
        rc == 0 and last == "ok:fixture-default-target:1 checked" and not has(o, "red-in-both-or-normal-regime"), "rc=" .. tostring(rc) .. " " .. tail2(o))
    fs.write(Lr .. "/scripts/reads-gate.sh", '[ -z "${TILLANDSIAS_FORGE_SEED_BRANCH:-}" ] && [ -z "${CARGO_TARGET_DIR:-}" ]\n')
    lua_fixture("leaks", "reads-gate.sh")
    lua_fixture("drops", "reads-gate.sh", ', env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" }')
    rc, o = by_lpath("scripts/lua/test-leaks.lua")
    T:arm("ARM 11 a Lua fixture red only under a gate's variables is refused",
        rc ~= 0 and has(o, "refused:fixture-default-target:gate-env:scripts/lua/test-leaks.lua"), "rc=" .. tostring(rc) .. " " .. tail2(o))
    rc, o, last = by_lpath("scripts/lua/test-drops.lua")
    if has(o, "unknown field 'env_unset'") then
        out.line("skip: arm 12: plan binary without env_unset")
    else
        T:arm("ARM 12 the same subject with env_unset is admitted",
            rc == 0 and last == "ok:fixture-default-target:1 checked" and not has(o, "note:fixture-default-target"), "rc=" .. tostring(rc) .. " " .. tail2(o))
    end
end

-- ARM 6: population mode. The base holds only the decider and the resolver; the
-- absolutising fixture is added (untracked), the rest removed.
T:must{ "rm", "-f", R .. "/scripts/test-cd-first.sh", R .. "/scripts/test-skips.sh", R .. "/scripts/test-red.sh" }
sh('set -e\ngit init -q .\ngit config user.email f@x.invalid\ngit config user.name f\ngit config commit.gpgsign false\n'
    .. 'git add scripts/preflight-fixtures-default-target.sh scripts/plan-binary-probe.sh\ngit commit -qm base\ngit update-ref refs/remotes/origin/linux-next HEAD\n', R)
local BASE = { TILLANDSIAS_DEFAULT_TARGET_BASE = "", TILLANDSIAS_GATE_DIFF_BASE = "refs/remotes/origin/linux-next" }
rc, o, last = by_ctd({}, BASE, R)
T:arm("ARM 6 a bare run finds the one added fixture and counts it",
    rc == 0 and last == "ok:fixture-default-target:1 checked", "rc=" .. tostring(rc) .. " " .. tail2(o))
sh('mkdir -p scripts/test-support\nprintf \'#!/usr/bin/env bash\\necho "helper, not a fixture"; exit 97\\n\' > scripts/test-support/mock.sh\n', R)
rc, o, last = by_ctd({}, BASE, R)
T:arm("ARM 10 a helper in a test-* directory is not counted as a fixture",
    rc == 0 and last == "ok:fixture-default-target:1 checked", "rc=" .. tostring(rc) .. " " .. tail2(o))

-- MUTANT: the decider with plan-binary PATH entries left in place.
local src = fs.read(DEC_REL)
local site = 'if [ -e "$d/tillandsias-plan" ] || [ -e "$d/tillandsias-plan.exe" ]; then continue; fi'
local s1, e1 = src:find(site, 1, true)
if not s1 then
    T:arm("MUTANT the mutation site exists in the decider (else the mutant never applies)", false, "no '" .. site .. "'")
else
    fs.write(Rr .. "/scripts/mutant-decider.sh", src:sub(1, s1 - 1) .. ":" .. src:sub(e1 + 1))
    fs.write(Rr .. "/scripts/test-cd-first.sh", HEAD
        .. 'cd / || exit 1\nP="$(resolve_plan_binary)" || { echo "no plan binary from /"; exit 2; }\n"$P" capabilities && echo "ok:cd-first"\n')
    sh("chmod +x repo/scripts/test-cd-first.sh repo/scripts/mutant-decider.sh\n")
    rc, o = by_path({ "scripts/test-cd-first.sh" }, R .. "/scripts/mutant-decider.sh")
    T:arm("MUTANT a decider that keeps plan binaries on PATH admits ARM 2's fixture, so ARM 2 catches it",
        not has(o, "refused:fixture-default-target:scripts/test-cd-first.sh"), "rc=" .. tostring(rc) .. " " .. tail2(o))
end

T:finish()
