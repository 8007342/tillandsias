#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, order:2815-heta, order:783-jdeh, order:1142-wn2k, order:1415-my8j, order:2710-nyjs, order:2527-pbin
-- @env PATH HOME
-- inputs: scripts/plan-binary-probe.sh lib/lua/common/ build.sh
--
-- test-plan-binary-probe.lua — hermetic fixtures for resolve_plan_binary and
-- resolve_target_binary in scripts/plan-binary-probe.sh (which stays shell: it
-- is sourced by shell callers). Ported from test-plan-binary-probe.sh
-- (2710-nyjs); same cases, each run as the .sh ran it: the probe sourced in a
-- child POSIX shell with PATH=/usr/bin:/bin (tillandsias-plan unreachable
-- through PATH), a chosen CARGO_TARGET_DIR or none, and a stub standing in for
-- the binary. Only the CHILDREN run without a plan binary; this fixture runs on
-- one (coordinator ruling 2026-12-08).
--
-- THE CASE THAT COST A FORGE CYCLE (783-jdeh): every forge exports
-- CARGO_TARGET_DIR, so the mounted checkout has NO ./target; the probe looked
-- only under ./target and PATH and could not see the binary just built.
--
--   1 FORGE      no ./target, binary under CARGO_TARGET_DIR: resolved
--   2 NEGATIVE   the same tree with CARGO_TARGET_DIR unset: nothing resolved
--   3 HOST       ./target/release still resolves
--   4 RELATIVE   a relative CARGO_TARGET_DIR resolves against the checkout
--   5 STALE      a binary failing `capabilities` is refused (704-zcgi)
--   6 LOCUS      resolve_target_binary prefers the ELF over a runnable .exe (1142-wn2k)
--   7-8 DRIVE    a drive-letter CARGO_TARGET_DIR stays absolute (1415-my8j; MSYS
--                only, so elsewhere they skip by name)
--   9 MUTANT     a probe that ignores CARGO_TARGET_DIR fails case 1
--  10 RUNNER     no target/, TILLANDSIAS_SCRIPT_RUNNER_BIN runs: it resolves (2815-heta)
--  11 RUNNER     it wins over a ./target/release candidate
--  12 RUNNER     a runner failing capabilities falls through to ./target
--  13 OVERRIDE   an explicit TILLANDSIAS_PLAN_BIN still wins over the runner
--  14 EMPTY      an empty runner (and plan bin) is unset, not a candidate: ./target answers
--  15 WORKTREE   a linked worktree with no binary of its own: the main checkout's release resolves (2527-pbin)
--  16 WORKTREE   the worktree's own release wins over it
--  17 WORKTREE   a main checkout with no release resolves nothing
--  18 FRESH      ensure_fresh takes the main checkout's binary only when it vouches for this
--                worktree's surface: its mtime says nothing about another tree's source
--  19-21 BORROWED  a borrowed binary is named on stderr with its surface result, once;
--                stdout does not change, and a worktree's own binary is not named (2971-qb88)
--
-- Verdict: ok:plan-binary-probe-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("plan-binary-probe-fixture")
local SH, ROOT = fixture.posix_shell(), fixture.repo_root()
local PROBE = ROOT .. "/scripts/plan-binary-probe.sh"
local ANSWERS = '#!/usr/bin/env bash\n[ "${1:-}" = "capabilities" ] && { echo "answer"; exit 0; }\nexit 1\n'

local function stub(d, rel, body)
    local parent = rel:match("^(.*)/[^/]*$")
    if parent then fs.mkdir(d.rel .. "/" .. parent) end
    fs.write(d.rel .. "/" .. rel, body or ANSWERS)
    proc.run{ argv = { "chmod", "+x", d.abs .. "/" .. rel } }
end
-- The probe, sourced in a child shell at cwd with the given CARGO_TARGET_DIR.
local function probe(cwd, ctd, snippet, probe_path, extra)
    local env = { PATH = "/usr/bin:/bin" }
    for k, v in pairs(extra or {}) do env[k] = v end
    if ctd and ctd ~= "" then env.CARGO_TARGET_DIR = ctd end
    local r = T:run{ SH, "-s", cwd = cwd,
        stdin = ". '" .. (probe_path or PROBE) .. "'\n" .. (snippet or "resolve_plan_binary") .. "\n",
        env_unset = { "CARGO_TARGET_DIR", "TILLANDSIAS_*" }, env = env, timeout_ms = 30000, refusal_ok = true }
    return text.trim(r.stdout or ""), text.trim(r.stderr or "")
end

-- 1, 2
local F = T:scratch("forge")
fs.mkdir(F.rel .. "/checkout")
stub(F, "cache/target/release/tillandsias-plan")
local got = probe(F.abs .. "/checkout", F.abs .. "/cache/target")
T:arm("1 FORGE no ./target, the binary under CARGO_TARGET_DIR resolves (783-jdeh)", got ~= "", got)
got = probe(F.abs .. "/checkout", nil)
T:arm("2 NEGATIVE the same tree with CARGO_TARGET_DIR unset resolves nothing", got == "", got)

-- 3
local H = T:scratch("host")
stub(H, "target/release/tillandsias-plan")
got = probe(H.abs, nil)
T:arm("3 HOST ./target/release still resolves", got ~= "", got)

-- 4
local R = T:scratch("rel")
stub(R, "build/release/tillandsias-plan")
got = probe(R.abs, "build")
T:arm("4 RELATIVE a relative CARGO_TARGET_DIR resolves against the checkout", got ~= "", got)

-- 5
local S = T:scratch("stale")
stub(S, "target/release/tillandsias-plan", "#!/usr/bin/env bash\nexit 1\n")
got = probe(S.abs, nil)
T:arm("5 STALE a binary failing capabilities is refused (704-zcgi)", got == "", got)

-- 6: both stubs RUN, so only candidate order decides; a non-runnable .exe would
-- make the ELF win by default and pass the pre-fix order too (1041-up99).
local L = T:scratch("locus")
stub(L, "target/debug/tillandsias-policy", "#!/usr/bin/env bash\nexit 0\n")
stub(L, "target/debug/tillandsias-policy.exe", "#!/usr/bin/env bash\nexit 0\n")
got = probe(ROOT, nil, "resolve_target_binary tillandsias-policy debug '" .. L.abs .. "'")
T:arm("6 LOCUS the ELF wins over a runnable .exe in the same dir (1142-wn2k)",
    got:sub(-19) == "/tillandsias-policy", got)

-- 7, 8: only MSYS can spell a drive-letter path
local cyg = proc.run{ argv = { "cygpath", "--version" }, timeout_ms = 5000 }
if cyg.status ~= "exited" or cyg.code ~= 0 then
    out.line("skip: 7-8 DRIVE no cygpath, so no drive-letter spelling to test (1415-my8j is MSYS-only)")
else
    local D = T:scratch("drive")
    stub(D, "target/release/tillandsias-plan")
    stub(D, "target/debug/tillandsias-tray")
    local dl = text.trim(proc.run{ argv = { "cygpath", "-m", D.abs .. "/target" } }.stdout or "")
    local E = T:scratch("elsewhere") -- "/" is no absolute path to a native runner
    got = probe(E.abs, dl)
    T:arm("7 DRIVE a drive-letter CARGO_TARGET_DIR resolves from another directory (1415-my8j)",
        got:find("drive/target/release/tillandsias%-plan$") ~= nil, got)
    got = probe(E.abs, dl, "resolve_target_binary tillandsias-tray debug /nonexistent-root")
    T:arm("8 DRIVE resolve_target_binary keeps a drive-letter CARGO_TARGET_DIR absolute (1415-my8j)",
        got:find("drive/target/debug/tillandsias%-tray$") ~= nil, got)
end

-- 9 MUTANT
local src = fs.read("scripts/plan-binary-probe.sh") or ""
local mut = src:gsub('local ctd="%${CARGO_TARGET_DIR:%-}"', 'local ctd=""', 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/plan-binary-probe.sh", mut)
got = probe(F.abs .. "/checkout", F.abs .. "/cache/target", nil, M.abs .. "/plan-binary-probe.sh")
T:arm("9 MUTANT a probe ignoring CARGO_TARGET_DIR fails case 1",
    mut ~= src and got == "", "applied=" .. tostring(mut ~= src) .. " got=" .. got)

-- 15-17 WORKTREE (2527-pbin): a linked worktree's .git is a file naming <main>/.git/worktrees/<name>
local W = T:scratch("worktrees")
local function link(name, main)
    fs.mkdir(W.rel .. "/" .. name)
    fs.write(W.rel .. "/" .. name .. "/.git", "gitdir: " .. W.abs .. "/" .. main .. "/.git/worktrees/" .. name .. "\n")
end
stub(W, "main/target/release/tillandsias-plan")
link("wt", "main")
got = probe(W.abs .. "/wt", nil)
T:arm("15 WORKTREE with no binary of its own, the main checkout's release resolves (2527-pbin)",
    got:find("/main/target/release/tillandsias%-plan$") ~= nil, got)
stub(W, "wt/target/release/tillandsias-plan")
got = probe(W.abs .. "/wt", nil)
T:arm("16 WORKTREE its own release wins", got:find("/wt/target/release/tillandsias%-plan$") ~= nil, got)
link("wt2", "bare")
got = probe(W.abs .. "/wt2", nil)
T:arm("17 WORKTREE a main checkout with no release resolves nothing", got == "", got)

-- 18: `cargo` is a function that fails, so a stale verdict ends in rc 2, never a build
stub(W, "main3/target/release/tillandsias-plan", '#!/usr/bin/env bash\n[ "${1:-}" = capabilities ] && exit 0\n'
    .. '[ "${1:-} ${2:-}" = "validator-surface-hash --check" ] && exit "$(cat vouches)"\nexit 1\n')
link("wt3", "main3")
local ENSURE = 'cargo() { return 1; }\nensure_fresh_plan_binary; echo "rc=$?"'
fs.write(W.rel .. "/wt3/vouches", "0\n")
got = probe(W.abs .. "/wt3", nil, ENSURE)
T:arm("18 FRESH a main checkout's binary that vouches for this surface is used",
    got:find("/main3/target/release/tillandsias%-plan\r?\nrc=0$") ~= nil, got)
fs.write(W.rel .. "/wt3/vouches", "1\n")
got = probe(W.abs .. "/wt3", nil, ENSURE)
T:arm("18 FRESH one built from other source is stale, whatever its mtime", got == "rc=2", got)

-- 19-21 BORROWED (2971-qb88): a log shows whose binary answered, and whether it fits this surface
local said
for _, c in ipairs({ { "0", "current" }, { "1", "stale" } }) do
    fs.write(W.rel .. "/wt3/vouches", c[1] .. "\n")
    got, said = probe(W.abs .. "/wt3", nil)
    T:arm("19 BORROWED a " .. c[2] .. " one is named on stderr, and stdout is the path alone",
        got:find("^[^\n]*/main3/target/release/tillandsias%-plan$") ~= nil and said == "note:plan-binary-borrowed:" .. c[2] .. ":" .. got, said)
end
got, said = probe(W.abs .. "/wt", nil)
T:arm("20 BORROWED its own binary is not called borrowed", got ~= "" and said == "", said)
fs.write(W.rel .. "/wt3/vouches", "0\n")
got, said = probe(W.abs .. "/wt3", nil, ENSURE)
T:arm("21 BORROWED ensure_fresh says it once", select(2, said:gsub("plan%-binary%-borrowed", "")) == 1, said)

-- 10-13 RUNNER (2815-heta)
local W = T:scratch("runner")
fs.mkdir(W.rel .. "/checkout")
stub(W, "lane/tillandsias-plan")
local RUN = W.abs .. "/lane/tillandsias-plan"
got = probe(W.abs .. "/checkout", nil, nil, nil, { TILLANDSIAS_SCRIPT_RUNNER_BIN = RUN })
T:arm("10 RUNNER no target/, the runner build.sh handed down resolves (2815-heta)", got == RUN, got)
stub(W, "checkout/target/release/tillandsias-plan")
got = probe(W.abs .. "/checkout", nil, nil, nil, { TILLANDSIAS_SCRIPT_RUNNER_BIN = RUN })
T:arm("11 RUNNER the runner wins over ./target/release", got == RUN, got)
stub(W, "lane/stale-plan", "#!/usr/bin/env bash\nexit 1\n")
got = probe(W.abs .. "/checkout", nil, nil, nil, { TILLANDSIAS_SCRIPT_RUNNER_BIN = W.abs .. "/lane/stale-plan" })
T:arm("12 RUNNER a runner failing capabilities falls through to ./target", got:find("/checkout/target/release/tillandsias%-plan$") ~= nil, got)
stub(W, "named/tillandsias-plan")
got = probe(W.abs .. "/checkout", nil, nil, nil, { TILLANDSIAS_SCRIPT_RUNNER_BIN = RUN, TILLANDSIAS_PLAN_BIN = W.abs .. "/named/tillandsias-plan" })
T:arm("13 OVERRIDE an explicit TILLANDSIAS_PLAN_BIN still wins over the runner", got == W.abs .. "/named/tillandsias-plan", got)

got = probe(W.abs .. "/checkout", nil, nil, nil, { TILLANDSIAS_SCRIPT_RUNNER_BIN = "", TILLANDSIAS_PLAN_BIN = "" })
T:arm("14 EMPTY an empty runner and plan bin read as unset; ./target answers",
    got:find("/checkout/target/release/tillandsias%-plan$") ~= nil, got)

T:finish()
