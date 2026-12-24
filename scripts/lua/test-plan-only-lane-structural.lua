#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1152-y3bv, order:2790-nnae
-- @env PATH HOME TMPDIR
--
-- test-plan-only-lane-structural.lua — fixture for order 1152-y3bv, ported from
-- scripts/test-plan-only-lane-structural.sh (retired, 2790-nnae). Same arms and
-- mutants; the pass line is now the fixture kit's ok: grammar.
--
-- THE PACKET. Three floor hosts were refused the plan-only lane in one night
-- for STRUCTURAL reasons, not tooling gaps: macneo's one-line ledger claim was
-- refused because the mandated origin/linux-next merge pulled a non-plan path
-- into the outgoing diff that trunk had ALREADY gated (668-2xeh's lane judged
-- the whole diff, not what was this push's to vouch for); pirria's plan-only
-- push was refused as "the resolved plan binary is STALE" because the mtime
-- check (1129-4su6, plan_binary_is_stale) compares against the WHOLE crate
-- tree and the WHOLE workspace Cargo.lock — any Cargo.lock change anywhere
-- re-armed it (esme, 2026-09-14: three ~2m22s rebuilds in one cycle).
--
-- THIS FIXTURE PINS BOTH FIXES:
--   (a) a non-plan path whose PUSHED BLOB is byte-identical to origin/linux-next's
--       is dropped, not refused (pre-push-local-gate.sh's catch-all arm);
--   (b) NEGATIVE: a non-plan path that DIFFERS from origin/linux-next still
--       forces the full gate;
--   (c) plan-only staleness is judged against the VALIDATOR SURFACE (a hash of
--       the sources implementing validate-yaml, check --strict-fragments and the
--       fragment checkers, stamped by check-plan-binary-current.sh), so a change
--       elsewhere in the crate or workspace lock does not re-arm it;
--   (d) NEGATIVE: a change to the validator surface's OWN sources still refuses
--       a stale binary, and the remedy names the exact rebuild.
--
-- EACH ARM CARRIES A MUTATION CONTROL, built from a COPY of the hook's CONTENT
-- (never from git history). Each mutant must be non-empty, differ from the
-- hook, carry ITS intended edit, and still parse (1553-x8js: an empty BSD-sed
-- mutant once passed "arm D has teeth" with no mutation at all).
--
-- HERMETIC: two scratch git repos (a bare "remote" plus a working copy each), a
-- stub tillandsias-plan, a stub for check-plan-binary-current.sh's own fixture
-- dependency. Children get an explicit env: no inherited TILLANDSIAS_PLAN_BIN,
-- CARGO_TARGET_DIR or gate diff base (2242-u39b) can reach them.
--
-- Usage: tillandsias-plan script run scripts/lua/test-plan-only-lane-structural.lua
-- Verdict: ok:plan-only-lane-structural:<n> arms | violation:plan-only-lane-structural:<n>-failed

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("plan-only-lane-structural")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local PATH0 = env.get("PATH") or "/usr/bin:/bin"

local GUARD_REL = "scripts/hooks/pre-push-local-gate.sh"
local GUARD = ROOT .. "/" .. GUARD_REL
local CHECKER = ROOT .. "/scripts/check-plan-binary-current.sh"
for _, p in ipairs({ GUARD_REL, "scripts/check-plan-binary-current.sh", "scripts/plan-lane-paths.txt" }) do
    if not fs.exists(p) then T:refuse("required fixture input missing: " .. p) end
end

local UNSET = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" }
local ENV = { PATH = PATH0, HOME = env.get("HOME"), TMPDIR = env.get("TMPDIR"), GIT_TERMINAL_PROMPT = "0" }
local function run(argv, o)
    o = o or {}
    -- env_unset: the runner's allowlist would otherwise pass TILLANDSIAS_PLAN_BIN and
    -- CARGO_TARGET_DIR through, and the probe would resolve the REAL binary (the .sh unset them).
    return proc.run({ argv = argv, cwd = o.cwd, env = ENV, env_unset = UNSET, stdin = o.stdin, timeout_ms = o.timeout_ms or 120000 })
end
local function out_of(r) return (r.stdout or "") .. (r.stderr or "") end
local function bad(name, why) T:arm(name, false, why) end
local function lines_of(s)
    local t = {}
    for l in ((s or ""):gsub("\r", "")):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end
local function plain_gsub(s, from, to)
    local i, out = 1, {}
    while true do
        local a, b = s:find(from, i, true)
        if not a then out[#out + 1] = s:sub(i); break end
        out[#out + 1] = s:sub(i, a - 1) .. to
        i = b + 1
    end
    return table.concat(out)
end
local function has(s, needle) return (s or ""):find(needle, 1, true) ~= nil end

local W = T:scratch("work")
local function cp(src, dst) return run({ "cp", src, dst }) end

-- ── Mutated copies of the hook, one per construct under test ───────────────
local guard_src = fs.read(GUARD_REL)
local guard_lines = lines_of(guard_src)

-- MUTATION A: delete the whole byte-identical-to-trunk carve-out (from its
-- ORDER comment through the next line that is exactly 20 spaces + "fi").
local function mut_a()
    local outl, i, n = {}, 1, #guard_lines
    while i <= n do
        local l = guard_lines[i]
        if l:find("# ORDER 1152-y3bv. A non-plan path is not automatically", 1, true) then
            local j = i + 1
            while j <= n and guard_lines[j] ~= "                    fi" do j = j + 1 end
            i = j + 1
        else
            outl[#outl + 1] = l; i = i + 1
        end
    end
    return table.concat(outl, "\n") .. "\n"
end
-- MUTATION B: keep the carve-out's SHAPE but drop the content-equality test.
local function mut_b()
    return plain_gsub(guard_src, 'if [[ -n "$_1152_push_blob" && "$_1152_trunk_blob" == "$_1152_push_blob" ]]; then',
        'if [[ -n "$_1152_trunk_blob" ]]; then')
end
-- MUTATION C: revert the lane's staleness predicate to the bare mtime check.
local function mut_c()
    return plain_gsub(guard_src, '&& _lane_staleness_check "$plan_bin"; then', '&& plan_binary_is_stale "$plan_bin"; then')
end
-- MUTATION D: the "differs" verdict reports FRESH (return 1) instead of STALE.
local MARK_D = "validate-yaml/check --strict-fragments/the fragment checkers' own sources changed"
local function mut_d()
    local outl, flip = {}, false
    for _, l in ipairs(guard_lines) do
        if flip then l = l:gsub("return 0", "return 1", 1); flip = false end
        outl[#outl + 1] = l
        if l:find(MARK_D, 1, true) then flip = true end
    end
    return table.concat(outl, "\n") .. "\n"
end

local MUT = { MUT_A = mut_a(), MUT_B = mut_b(), MUT_C = mut_c(), MUT_D = mut_d() }
local MUTPATH = {}
for _, k in ipairs({ "MUT_A", "MUT_B", "MUT_C", "MUT_D" }) do
    fs.write(W.rel .. "/" .. k .. ".sh", MUT[k])
    MUTPATH[k] = W.abs .. "/" .. k .. ".sh"
end

local function line_after(src, needle)
    local ls = lines_of(src)
    for i, l in ipairs(ls) do
        if l:find(needle, 1, true) then return ((ls[i + 1] or ""):gsub("^%s+", "")) end
    end
    return nil
end
local function intended(name, m)
    if name == "MUT_A" then
        local mark = "# ORDER 1152-y3bv. A non-plan path is not automatically"
        return has(guard_src, mark) and not has(m, mark) and has(m, "_lane_staleness_check")
    elseif name == "MUT_B" then
        return has(m, 'if [[ -n "$_1152_trunk_blob" ]]; then') and not has(m, '"$_1152_trunk_blob" == "$_1152_push_blob"')
    elseif name == "MUT_C" then
        return has(m, '&& plan_binary_is_stale "$plan_bin"; then') and not has(m, ']] && _lane_staleness_check "$plan_bin"; then')
    elseif name == "MUT_D" then
        local tail_ = "the fragment checkers' own sources changed"
        return line_after(guard_src, tail_) == "return 0" and line_after(m, tail_) == "return 1" and #lines_of(m) == #guard_lines
    end
    return false
end
for _, k in ipairs({ "MUT_A", "MUT_B", "MUT_C", "MUT_D" }) do
    local m = MUT[k]
    if m == "" or m == "\n" then
        bad("MUTATION SETUP " .. k, "EMPTY — this mutation's arm proves nothing")
    elseif m == guard_src then
        bad("MUTATION SETUP " .. k, "a NO-OP strip — the pattern no longer matches " .. GUARD_REL .. "; update it")
    elseif not intended(k, m) then
        bad("MUTATION SETUP " .. k, "differs from the hook but does NOT carry its intended edit — truncated or mis-targeted")
    elseif run({ SH, "-n", MUTPATH[k] }).code ~= 0 then
        bad("MUTATION SETUP " .. k, "produced a syntactically broken script")
    else
        T:arm("MUTATION SETUP " .. k .. ": non-empty, differs, carries its intended edit, and still parses", true)
    end
end

-- A working copy with the hook and its siblings; returns the git helper.
local function make_wc(dir, extra)
    run({ "git", "init", "-q", "--bare", dir .. "/bare.git" })
    run({ "git", "init", "-q", "-b", "linux-next", dir .. "/wc" })
    local wc = dir .. "/wc"
    local function g(...)
        return run({ "git", "-C", wc, "-c", "user.email=t@t", "-c", "user.name=t", ... })
    end
    g("remote", "add", "origin", dir .. "/bare.git")
    g("config", "core.hooksPath", ".git/hooks")
    g("config", "core.autocrlf", "false")
    run({ "mkdir", "-p", wc .. "/scripts/hooks", wc .. "/plan/index.d" })
    cp(GUARD, wc .. "/" .. GUARD_REL)
    cp(ROOT .. "/scripts/plan-lane-paths.txt", wc .. "/scripts/plan-lane-paths.txt")  -- 2716-dqxz
    -- 2800-fxsm: the hook runs the citation check as Lua, from the fake tree's scripts/lua/.
    run({ "mkdir", "-p", wc .. "/scripts/lua" })
    cp(ROOT .. "/scripts/lua/check-issue-citation-convention.lua", wc .. "/scripts/lua/check-issue-citation-convention.lua")
    for _, f in ipairs({ "plan-binary-probe.sh", "gate-stamp.sh", "common.sh" }) do
        if fs.exists("scripts/" .. f) then cp(ROOT .. "/scripts/" .. f, wc .. "/scripts/" .. f) end
    end
    if extra then extra(wc) end
    run({ "chmod", "-R", "u+x", wc .. "/scripts" })
    return wc, g
end
local function guard(wc, refline, hook_file)
    local target = wc .. "/" .. GUARD_REL
    local save = target .. ".swap"
    if hook_file then cp(target, save); cp(hook_file, target); run({ "chmod", "+x", target }) end
    local r = run({ SH, GUARD_REL }, { cwd = wc, stdin = refline .. "\n" })
    if hook_file then cp(save, target); run({ "rm", "-f", save }) end
    return out_of(r), r.code
end
local function sha(g, ref) return text.trim(g("rev-parse", ref).stdout or "") end

-- ════════════════════════════════════════════════════════════════════════
-- ARMS A / B — PATH CLASSIFICATION. Cross-branch on purpose: the push target
-- must be a DIFFERENT ref than origin/linux-next, or a trunk-carried path can
-- never differ from the push's own remote and the defect cannot be built.
-- ════════════════════════════════════════════════════════════════════════
local AB = W.abs .. "/ab"
local ABrel = W.rel .. "/ab"
run({ "mkdir", "-p", AB })
-- 1109-t8kw / 1124-7f3u: the lane needs a runnable plan BINARY (yq validates a
-- blob's shape but cannot fold the ledger), so construct it; with none built
-- here, SKIP arms A/B BY NAME rather than scoring a correct refusal as a fail.
local have_bin = fs.exists("target/release/tillandsias-plan")
local wcA, GA = make_wc(AB, function(wc)
    if have_bin then
        run({ "mkdir", "-p", wc .. "/target/release" })
        cp(ROOT .. "/target/release/tillandsias-plan", wc .. "/target/release/tillandsias-plan")
    end
end)
fs.write(ABrel .. "/wc/plan/index.yaml", "packets: []\n")
fs.write(ABrel .. "/wc/shared.txt", "trunk-version-old\n")
GA("add", "-A"); GA("commit", "-q", "-m", "base")
GA("push", "-q", "-u", "origin", "linux-next")
GA("push", "-q", "origin", "linux-next:windows-next")
-- Trunk moves independently; then board windows-next at its OLD base.
fs.write(ABrel .. "/wc/shared.txt", "trunk-version-new\n")
GA("add", "-A"); GA("commit", "-q", "-m", "trunk moves shared.txt")
GA("push", "-q", "origin", "linux-next")
GA("checkout", "-q", "-B", "windows-next", "origin/windows-next")

local function refline_ab()
    return "refs/heads/windows-next " .. sha(GA, "HEAD") .. " refs/heads/windows-next " .. sha(GA, "origin/windows-next")
end
local function reset_ab()
    GA("reset", "-q", "--hard", "origin/windows-next"); GA("clean", "-qfd")
    run({ "mkdir", "-p", wcA .. "/plan/index.d" })
end

if not have_bin then
    out.line("skip:arms-ab:no-plan-binary (1109-t8kw) — target/release/tillandsias-plan is not built in this checkout, so the lane's fold and status-loss precondition cannot be constructed (yq does not substitute, 1124-7f3u); NOT a verdict about the guard")
else
    -- ── ARM A: a non-plan path byte-identical to origin/linux-next is dropped ──
    fs.write(ABrel .. "/wc/plan/index.d/20260913t000000z-arm-a.yaml", "packets: []\n")
    fs.write(ABrel .. "/wc/shared.txt", "trunk-version-new\n")
    GA("add", "-A"); GA("commit", "-q", "-m", "own commit whose non-plan path happens to match trunk")
    if not has(GA("diff", "--name-only", "origin/windows-next", "HEAD").stdout, "shared.txt") then
        bad("ARM A is VACUOUS", "shared.txt is not in the outgoing diff")
    end
    local o, rc = guard(wcA, refline_ab())
    T:arm("ARM A: a non-plan path byte-identical to origin/linux-next is dropped, not refused (pre-fix: FAILS — macneo 2026-09-13)",
        rc == 0 and has(o, "byte-identical to origin/linux-next"), "rc=" .. tostring(rc) .. "\n" .. o)
    local _, rcm = guard(wcA, refline_ab(), MUTPATH.MUT_A)
    T:arm("MUTATION A: stripping the carve-out makes arm A's own push wrongly refused (arm A has teeth)", rcm ~= 0,
        "arm A's scenario still passes with the carve-out stripped — arm A proves nothing")
    reset_ab()

    -- ── ARM B: NEGATIVE — a non-plan path that DIFFERS from trunk still refuses ─
    fs.write(ABrel .. "/wc/plan/index.d/20260913t000001z-arm-b.yaml", "packets: []\n")
    fs.write(ABrel .. "/wc/shared.txt", "windows-own-version\n")
    GA("add", "-A"); GA("commit", "-q", "-m", "own commit whose non-plan path diverges from trunk")
    if not has(GA("diff", "--name-only", "origin/windows-next", "HEAD").stdout, "shared.txt") then
        bad("ARM B is VACUOUS", "shared.txt is not in the outgoing diff")
    end
    o, rc = guard(wcA, refline_ab())
    T:arm("ARM B (NEGATIVE): a non-plan path differing from origin/linux-next still forces the full gate",
        rc ~= 0 and has(o, "differs from origin/linux-next"),
        (rc == 0 and "BYPASS: not refused" or "refused, but not by the path-scope rule") .. " (rc=" .. tostring(rc) .. ")\n" .. o)
    _, rcm = guard(wcA, refline_ab(), MUTPATH.MUT_B)
    T:arm("MUTATION B: weakening the equality test to existence-on-trunk makes arm B's own push wrongly ACCEPTED (arm B has teeth)",
        rcm == 0, "arm B's scenario still refuses with the equality test weakened — arm B proves nothing")
    reset_ab()
end

-- ════════════════════════════════════════════════════════════════════════
-- ARMS C / D — STALENESS AGAINST THE VALIDATOR SURFACE
-- ════════════════════════════════════════════════════════════════════════
local CD = W.abs .. "/cd"
local CDrel = W.rel .. "/cd"
run({ "mkdir", "-p", CD })
local wcC, GC = make_wc(CD, function(wc)
    run({ "mkdir", "-p", wc .. "/target/release", wc .. "/crates/tillandsias-plan/src", wc .. "/scripts/lua" })
    cp(CHECKER, wc .. "/scripts/check-plan-binary-current.sh")
end)
-- 1570-mxcg: the status-loss guard (Lua) is deliberately NOT provisioned; the
-- stub binary cannot run Lua, so the lane skips it with a note. The stub below
-- stands in for check-plan-binary-current.sh's own fixture dependency.
fs.write(CDrel .. "/wc/scripts/lua/test-expire-claims-write-is-opt-in.lua", "-- stub\n")
-- A REAL validator-surface source: it contains the keywords the fix greps for.
local MAIN_RS = "fn main() {\n    // implements validate-yaml, strict-fragments, declared-closures-check,\n    // and closure-evidence-check for this fixture's grep to find.\n"
fs.write(CDrel .. "/wc/crates/tillandsias-plan/src/main.rs", MAIN_RS .. "}\n")
fs.write(CDrel .. "/wc/crates/tillandsias-plan/Cargo.toml", '[package]\nname = "tillandsias-plan"\nversion = "0.1.0"\n')
fs.write(CDrel .. "/wc/Cargo.lock", "# lock\n")
-- "elsewhere in the crate" for arm C: does NOT match the grep.
fs.write(CDrel .. "/wc/crates/tillandsias-plan/src/other_subcommand.rs", "fn other() {}\n")
fs.write(CDrel .. "/wc/target/release/tillandsias-plan", [[#!/usr/bin/env bash
case "${1:-}" in
    capabilities) echo compact; exit 0 ;;
    build-id) echo "0.1.0+deadbeef"; exit 0 ;;
    check) exit 0 ;;
    validate-yaml) exit 0 ;;
    yaml-type) echo '!!map'; exit 0 ;;
    script) echo "expire-claims-write-is-opt-in: 0 passed, 0 failed"; exit 0 ;;
esac
exit 0
]])
run({ "chmod", "+x", wcC .. "/target/release/tillandsias-plan", wcC .. "/scripts/check-plan-binary-current.sh" })
fs.write(CDrel .. "/wc/.gitignore", "/target/\n")
fs.write(CDrel .. "/wc/plan/index.yaml", "packets: []\n")
GC("add", "-A"); GC("commit", "-q", "-m", "base")
GC("push", "-q", "-u", "origin", "linux-next")

-- Mint the validator-surface stamp with the REAL check-plan-binary-current.sh.
local mint = run({ SH, "scripts/check-plan-binary-current.sh" }, { cwd = wcC })
local STAMP = CDrel .. "/wc/target/release/tillandsias-plan.validator-surface-sha256"
local writer_hash = fs.exists(STAMP) and text.trim(fs.read(STAMP) or "") or ""
T:arm("SETUP: scripts/check-plan-binary-current.sh minted the validator-surface stamp", writer_hash ~= "",
    "no stamp — arms C/D cannot run; checker said: " .. out_of(mint):sub(1, 600))

-- CROSS-CHECK: the hook's (reader's) copy of the hash computation agrees with
-- the checker's (writer's), checked before arms C/D touch any crate file.
-- strict = false: the extracted functions were written for the hook's own -u-free setting.
local xr = shell.run("lane-structural-reader-hash", [==[
eval "$(sed -n '/^_validator_surface_files() {/,/^attempt_plan_only_lane() {/p' "$1" | sed '$d')"
_validator_surface_hash
]==], { args = { GUARD }, cwd = wcC, env = ENV, strict = false, timeout_ms = 60000 })
local reader_hash = text.trim(xr.stdout or "")
T:arm("CROSS-CHECK: the reader's (pre-push-local-gate.sh) and writer's (check-plan-binary-current.sh) validator-surface hashes agree",
    reader_hash ~= "" and reader_hash == writer_hash, "reader='" .. reader_hash .. "' writer='" .. writer_hash .. "'")

local function refline_cd()
    return "refs/heads/linux-next " .. sha(GC, "HEAD") .. " refs/heads/linux-next " .. sha(GC, "origin/linux-next")
end

-- ── ARM C: a change elsewhere in the crate leaves the surface unstaled ─────
-- Touched ON DISK ONLY, never committed: the mtime bump is what re-armed the
-- OLD check; the surface hash must not move for it.
run({ "touch", wcC .. "/crates/tillandsias-plan/src/other_subcommand.rs", wcC .. "/Cargo.lock" })
local mt = shell.run("lane-structural-mtime", [==[
. "$1"
if plan_binary_is_stale ./target/release/tillandsias-plan; then echo stale; else echo fresh; fi
]==], { args = { ROOT .. "/scripts/plan-binary-probe.sh" }, cwd = wcC, env = ENV, strict = false, timeout_ms = 60000 })
local mverdict = text.trim(mt.stdout or "")
if mverdict ~= "stale" then
    bad("ARM C is VACUOUS", "the OLD mtime check does not consider this binary stale (got: " .. mverdict .. "), so the arm cannot show the fix changing anything")
end
fs.write(CDrel .. "/wc/plan/index.d/20260913t000002z-arm-c.yaml", "packets: []\n")
GC("add", "plan/index.d/20260913t000002z-arm-c.yaml")
GC("commit", "-q", "-m", "just a fragment; the crate/lock touch never entered a commit")
local og = GC("diff", "--name-only", "origin/linux-next", "HEAD").stdout or ""
if has(og, "other_subcommand.rs") or has(og, "Cargo.lock") then
    bad("ARM C scaffolding", "leaked the crate/lock touch into the outgoing diff")
end
local o, rc = guard(wcC, refline_cd())
T:arm("ARM C: a change elsewhere in the crate (surface hash unchanged) does not stale the lane (pre-fix: FAILS — mtime says stale)",
    rc == 0 and not has(o, "is STALE"), "rc=" .. tostring(rc) .. "\n" .. o)
local _, rcm = guard(wcC, refline_cd(), MUTPATH.MUT_C)
T:arm("MUTATION C: reverting to the bare mtime predicate makes arm C's own push wrongly refused (arm C has teeth)", rcm ~= 0,
    "arm C's scenario still passes with the surface check reverted to mtime — arm C proves nothing")

-- ── ARM D: NEGATIVE — a validator-surface source change still refuses ──────
fs.write(CDrel .. "/wc/crates/tillandsias-plan/src/main.rs", MAIN_RS .. "    // CHANGED for arm D — the validator's own sources moved.\n}\n")
fs.write(CDrel .. "/wc/plan/index.d/20260913t000003z-arm-d.yaml", "packets: []\n")
GC("add", "plan/index.d/20260913t000003z-arm-d.yaml")
GC("commit", "-q", "-m", "just a fragment; main.rs changed on disk, never committed")
if has(GC("diff", "--name-only", "origin/linux-next", "HEAD").stdout, "main.rs") then
    bad("ARM D scaffolding", "leaked the main.rs edit into the outgoing diff")
end
o, rc = guard(wcC, refline_cd())
T:arm("ARM D (NEGATIVE): a validator-surface source change still refuses a stale binary, and the remedy names the exact rebuild command",
    rc ~= 0 and has(o, "validator-surface hash")
        and has(o, "cargo build --release -p tillandsias-plan && bash scripts/check-plan-binary-current.sh"),
    (rc == 0 and "BYPASS: not refused" or "refused without the exact remedy") .. " (rc=" .. tostring(rc) .. ")\n" .. o)
-- CONTROL D (1553-x8js): the swap harness with the UNMUTATED hook must refuse.
local _, rcc = guard(wcC, refline_cd(), GUARD)
T:arm("CONTROL D: the swap harness with the UNMUTATED hook refuses arm D's push, so an acceptance under MUT_D is the mutation's doing",
    rcc ~= 0, "the swap harness ACCEPTED with the unmutated hook — mutation D's verdict proves nothing")
_, rcm = guard(wcC, refline_cd(), MUTPATH.MUT_D)
T:arm("MUTATION D: making the surface-differs verdict report fresh makes arm D's own push wrongly ACCEPTED (arm D has teeth)",
    rcm == 0, "arm D's scenario still refuses with the surface-differs verdict inverted — arm D proves nothing")

T:finish()
