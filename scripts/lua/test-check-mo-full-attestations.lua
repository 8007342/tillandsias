#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2884-shbl, order:2872-ntxp, order:2764-phiz, order:742-ye7w, order:651-2x5s
--
-- test-check-mo-full-attestations.lua — PARITY while both exist (order
-- 2764-phiz, PR 1 of 2). Runs scripts/check-mo-full-attestations.sh and
-- scripts/lua/check-mo-full-attestations.lua on the SAME scratch repo for every
-- scenario and requires the same stdout verdict and exit code, plus the
-- expected outcome. Reads the .sh from the worktree while it exists, else from
-- the parent of the commit that deleted it, so PR 2 keeps the proof.
--
-- Scenarios: the .sh's own eleven `fixture` cases (742-ye7w), plus the
-- OWN-HOST reachability arms its fixture never reached (it always used a
-- non-ledger host): a real reachable commit, a fabricated sha, a branch with
-- no ref, a commit not reachable from the branch it names. And one arm on the
-- REAL tree, where the roster note is exercised too.
--
-- EQUIVALENCE (2872-ntxp): the check is now the plan binary's
-- check-mo-full-attestations subcommand, and LUA a shim that execs it. Every
-- scenario also runs the Lua it replaced, frozen at FROZEN, and one arm per
-- scenario requires identical stdout and exit code. EQUIV-CONTROL shows a
-- planted one-byte difference is caught by the same comparison. LANE-SHAPED
-- EQUIV repeats it in the plan-only lane's stripped scratch repo.
--
-- Verdict: ok:mo-full-attestations-parity:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("mo-full-attestations-parity")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local SH = fixture.which("bash")
if not SH then T:skip("no-bash (the .sh under parity is bash)") end
local LUA = ROOT .. "/scripts/lua/check-mo-full-attestations.lua"
local SH_REL = "scripts/check-mo-full-attestations.sh"
local FROZEN = ROOT .. "/scripts/lua/testdata/frozen-lua/check-mo-full-attestations.lua"
if not fs.exists("scripts/lua/testdata/frozen-lua/check-mo-full-attestations.lua") then T:refuse("no-frozen-lua", FROZEN) end
-- the EQUIV decision, a function so EQUIV-CONTROL can feed it a planted pair
local function same(x, y) return x.code == y.code and x.out == y.out end
local equiv_seen = {}

local old_src, old_from = nil, "worktree"
if fs.exists(SH_REL) then old_src = fs.read(SH_REL) else
    local del = text.trim(T:run{ "git", "log", "-1", "--format=%H", "--diff-filter=D", "--", SH_REL, cwd = ROOT }.stdout or "")
    if del == "" then T:skip("no .sh and no commit deleting it (shallow clone?)") end
    local r = T:run{ "git", "show", del .. "^:" .. SH_REL, cwd = ROOT }
    if r.code ~= 0 then T:skip("cannot read " .. SH_REL .. " at " .. del:sub(1, 9) .. "^") end
    old_src, old_from = r.stdout, del:sub(1, 9) .. "^"
end

local W = T:scratch("mofull")
local REPO = W.abs .. "/repo"
local ENV = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, GIT_CONFIG_NOSYSTEM = "1",
    GIT_AUTHOR_NAME = "fixture", GIT_AUTHOR_EMAIL = "fixture@localhost",
    GIT_COMMITTER_NAME = "fixture", GIT_COMMITTER_EMAIL = "fixture@localhost" }
local function g(...)
    local spec = { "git", ... }
    spec.cwd, spec.env, spec.timeout_ms = REPO, ENV, 60000
    local r = T:run(spec)
    if r.code ~= 0 then T:refuse("setup-failed", "git " .. table.concat({ ... }, " ") .. ": " .. tostring(r.stderr)) end
    return r
end
local function put(rel, body) fs.write(W.rel .. "/repo/" .. rel, body) end

T:run{ "git", "init", "-q", "-b", "linux-next", REPO, env = ENV }
fs.mkdir(W.rel .. "/repo/scripts"); fs.mkdir(W.rel .. "/repo/plan"); fs.mkdir(W.rel .. "/repo/plan/mo-full-attestations.d")
put("scripts/check-mo-full-attestations.sh", old_src)
put("seed.txt", "seed\n")
g("add", "seed.txt"); g("commit", "-qm", "seed")
local REAL = text.trim(g("rev-parse", "HEAD").stdout)
g("switch", "-q", "-c", "side"); put("side.txt", "side\n"); g("add", "side.txt"); g("commit", "-qm", "side")
local SIDE = text.trim(g("rev-parse", "HEAD").stdout)
g("switch", "-q", "linux-next")

-- the label reaches each side its own way: the old .sh asks the stub, the Lua
-- reads MO_FULL_HOST (2779-h9hn: it uses common.mofull_host, not the .sh)
local CUR_HOST
local function host_stub(h) CUR_HOST = h; put("scripts/mo-full-attest.sh", "#!/bin/sh\necho " .. h .. "\n") end
local function only_ledger(name, body)
    for _, f in ipairs(fs.list(W.rel .. "/repo/plan/mo-full-attestations.d") or {}) do
        T:run{ "rm", "-f", REPO .. "/plan/mo-full-attestations.d/" .. f, env = ENV }
    end
    put("plan/mo-full-attestations.d/" .. name, body)
end

-- No host label on the Lua side means no source answers: MO_FULL_HOST unset,
-- bash present (so the shared probe RUNS and finds nothing, rather than not running),
-- no hostname or uname on PATH, an empty hostname file (case 11).
local NOHOST = T:scratch("nohost")
fs.mkdir(NOHOST.rel .. "/bin")
for _, tool in ipairs{ "git", "cat", "test", "bash" } do
    local at = fixture.which(tool)
    if not at then T:refuse("setup:no-" .. tool) end
    T:run{ "ln", "-s", at, NOHOST.abs .. "/bin/" .. tool }
end
fs.write(NOHOST.rel .. "/hostname", "")
local function both()
    local e = {}
    for k, v in pairs(ENV) do e[k] = v end
    e.TILLANDSIAS_REPO_ROOT = REPO
    local le = {}
    for k, v in pairs(e) do le[k] = v end
    if CUR_HOST == "\"\"" then
        le.PATH, le.TILLANDSIAS_ETC_HOSTNAME = NOHOST.abs .. "/bin", NOHOST.abs .. "/hostname"
    else
        le.MO_FULL_HOST = CUR_HOST
    end
    local a = T:run{ SH, REPO .. "/scripts/check-mo-full-attestations.sh", cwd = REPO, env = e, timeout_ms = 60000 }
    local b = T:run{ PLAN, "script", "run", LUA, cwd = REPO, env = le, timeout_ms = 60000 }
    local c = T:run{ PLAN, "script", "run", FROZEN, cwd = REPO, env = le, timeout_ms = 60000 }
    return { code = a.code, out = text.trim(a.stdout or "") }, { code = b.code, out = text.trim(b.stdout or "") },
        { code = c.code, out = text.trim(c.stdout or "") }
end
local n = 0
local function case(name, want_ok)
    n = n + 1
    local a, b, c = both()
    equiv_seen[#equiv_seen + 1] = { b = b, c = c }
    local got_ok = b.code == 0 and b.out:sub(1, 23) == "ok:mo-full-attestations"
    T:arm(n .. " " .. name .. ": " .. (want_ok and "passes" or "refused"), got_ok == want_ok, "lua rc=" .. tostring(b.code) .. " out=" .. b.out)
    T:arm(n .. " " .. name .. " (parity with the .sh at " .. old_from .. ")", a.out == b.out and a.code == b.code,
        "sh rc=" .. tostring(a.code) .. " [" .. a.out .. "] | lua rc=" .. tostring(b.code) .. " [" .. b.out .. "]")
    T:arm(n .. " " .. name .. " (EQUIV: the subcommand matches the frozen Lua)", same(b, c),
        "subcommand rc=" .. tostring(b.code) .. " [" .. b.out .. "] | frozen Lua rc=" .. tostring(c.code) .. " [" .. c.out .. "]")
end

local A, B = string.rep("0", 39) .. "1", string.rep("0", 39) .. "2"
local HDR = "# MO-FULL attestation ledger\n"
local H1, H2, H3 = "## 2026-08-20T10:00:00Z fixturehost\n", "## 2026-08-21T10:00:00Z fixturehost\n", "## 2026-08-22T10:00:00Z fixturehost\n"
local function m(d, l, b, r) return "MO-FULL: " .. d .. " " .. l .. " " .. b .. " " .. r .. "\n" end

-- the .sh's own eleven scenarios, a non-ledger host so the PARSER is exercised
host_stub("fixture-nonledger-host")
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A))
case("single-entry-passes", true)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A) .. H2 .. m("COMPLETE", B, "linux-next", B))
case("REGRESSION multi-entry-ledger-passes", true)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A) .. H2 .. m("COMPLETE", B, "linux-next", B) .. H3 .. m("BLOCKED", A, "linux-next", A))
case("three-entry-ledger-passes", true)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A) .. H2)
case("NEGATIVE unpaired-trailing-heading-refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. H2 .. m("COMPLETE", A, "linux-next", A))
case("NEGATIVE heading-followed-by-heading-refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A) .. m("COMPLETE", B, "linux-next", B))
case("NEGATIVE two-markers-under-one-heading-refused", false)
only_ledger("fixturehost.md", HDR .. m("COMPLETE", A, "linux-next", A) .. H1 .. m("COMPLETE", B, "linux-next", B))
case("NEGATIVE marker-before-any-heading-refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", B))
case("NEGATIVE unpushed-claim-local-ne-remote-refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A))
put("plan/mo-full-attestations.d/README.md", "# prose\n  MO-FULL: <COMPLETE|BLOCKED> <LOCAL_SHA> <BRANCH> <REMOTE_SHA>\n")
case("indented-grammar-example-in-readme-is-fine", true)
put("plan/mo-full-attestations.d/README.md", "# prose\n" .. m("COMPLETE", A, "linux-next", A))
case("NEGATIVE fabricated-marker-in-exempt-readme-refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A))
host_stub('""')
case("NEGATIVE unresolvable-host-label-fails-closed", false)

-- grammar edges the scenarios above leave implicit
host_stub("fixture-nonledger-host")
only_ledger("fixturehost.md", HDR .. H1 .. m("DONE", A, "linux-next", A))
case("NEGATIVE unknown-disposition-refused", false)
only_ledger("fixturehost.md", HDR .. "## yesterday fixturehost\n" .. m("COMPLETE", A, "linux-next", A))
case("NEGATIVE malformed-heading-timestamp-refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "-bad", A))
case("NEGATIVE malformed-branch-refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. "stray prose\n" .. m("COMPLETE", A, "linux-next", A))
case("NEGATIVE unexpected-line-refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A .. " trailing"))
case("NEGATIVE extra-field-after-remote-sha-refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A):sub(1, -2))
case("a last line with no newline is still read", true)

-- OWN-HOST reachability (the .sh fixture never reached this branch)
host_stub("fixturehost")
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", REAL, "linux-next", REAL))
case("own-host real reachable commit passes", true)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", A, "linux-next", A))
case("NEGATIVE own-host fabricated sha refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", REAL, "no-such-branch", REAL))
case("NEGATIVE own-host branch with no ref refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", SIDE, "linux-next", SIDE))
case("NEGATIVE own-host commit unreachable from its branch refused", false)
only_ledger("fixturehost.md", HDR .. H1 .. m("COMPLETE", SIDE, "side", SIDE))
case("own-host commit reachable from the branch it names passes", true)

-- the REAL tree, roster note included
local ra = T:run{ SH, ROOT .. "/" .. SH_REL, cwd = ROOT, env = ENV, timeout_ms = 120000 }
local rb = T:run{ PLAN, "script", "run", LUA, cwd = ROOT, env = ENV, timeout_ms = 120000 }
if fs.exists(SH_REL) then
    T:arm("real tree: parity", text.trim(ra.stdout or "") == text.trim(rb.stdout or "") and ra.code == rb.code,
        "sh [" .. text.trim(ra.stdout or "") .. "] | lua [" .. text.trim(rb.stdout or "") .. "]")
end
T:arm("real tree: the Lua passes the committed ledgers", rb.code == 0, text.trim(rb.stdout or ""))
local rc_ = T:run{ PLAN, "script", "run", FROZEN, cwd = ROOT, env = ENV, timeout_ms = 120000 }
T:arm("real tree: EQUIV, the subcommand matches the frozen Lua (roster note included)",
    same({ code = rb.code, out = text.trim(rb.stdout or "") }, { code = rc_.code, out = text.trim(rc_.stdout or "") }),
    "subcommand [" .. text.trim(rb.stdout or "") .. "] | frozen [" .. text.trim(rc_.stdout or "") .. "]")
-- LANE-SHAPED EQUIV (2872-ntxp, PR #2447 eviction): the plan-only push lane
-- runs the shim from a scratch repo that copies ONLY the shim and the
-- mofull_host/git/proc/shell common modules — no common.fixture, no target/ —
-- with TILLANDSIAS_PLAN_BIN as the sole name for the binary, and a RELATIVE
-- script path. The shim once ignored TILLANDSIAS_PLAN_BIN there and refused
-- could-not-run:mo-full-attestations:no-plan-binary on an append-only extension.
local LN = T:scratch("lane")
local LREPO = LN.abs .. "/repo"
T:run{ "git", "init", "-q", "-b", "main", LREPO, env = ENV }
for _, d in ipairs{ "scripts", "scripts/lua", "scripts/lua/testdata", "scripts/lua/testdata/frozen-lua", "lib", "lib/lua", "lib/lua/common", "plan", "plan/mo-full-attestations.d" } do
    fs.mkdir(LN.rel .. "/repo/" .. d)
end
fs.write(LN.rel .. "/repo/scripts/lua/check-mo-full-attestations.lua", fs.read("scripts/lua/check-mo-full-attestations.lua"))
fs.write(LN.rel .. "/repo/scripts/lua/testdata/frozen-lua/check-mo-full-attestations.lua", fs.read("scripts/lua/testdata/frozen-lua/check-mo-full-attestations.lua"))
for _, mod in ipairs{ "mofull_host", "git", "proc", "shell" } do
    fs.write(LN.rel .. "/repo/lib/lua/common/" .. mod .. ".lua", fs.read("lib/lua/common/" .. mod .. ".lua"))
end
local LE = { PATH = ENV.PATH, HOME = ENV.HOME, GIT_CONFIG_NOSYSTEM = "1", MO_FULL_HOST = "fixture-nonledger-host",
    TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_SCRIPT_RUNNER_BIN = "" }
local LEDGER_REL = LN.rel .. "/repo/plan/mo-full-attestations.d/fixturehost.md"
local function lane(name, body, want_ok)
    fs.write(LEDGER_REL, body)
    local b = T:run{ PLAN, "script", "run", "scripts/lua/check-mo-full-attestations.lua", cwd = LREPO, env = LE, timeout_ms = 60000 }
    local c = T:run{ PLAN, "script", "run", "scripts/lua/testdata/frozen-lua/check-mo-full-attestations.lua", cwd = LREPO, env = LE, timeout_ms = 60000 }
    local bo, co = { code = b.code, out = text.trim(b.stdout or "") }, { code = c.code, out = text.trim(c.stdout or "") }
    local ok = bo.code == 0 and bo.out:sub(1, 23) == "ok:mo-full-attestations"
    T:arm("lane " .. name .. ": " .. (want_ok and "accepted" or "refused") .. " by the shim (no common.fixture, TILLANDSIAS_PLAN_BIN only)",
        ok == want_ok and not bo.out:find("could-not-run", 1, true),
        "shim rc=" .. tostring(bo.code) .. " [" .. bo.out .. "] " .. text.trim(b.stderr or ""))
    T:arm("lane " .. name .. " (EQUIV: the shim's subcommand matches the frozen Lua, stdout and rc)", same(bo, co),
        "shim rc=" .. tostring(bo.code) .. " [" .. bo.out .. "] | frozen rc=" .. tostring(co.code) .. " [" .. co.out .. "]")
end
local LBASE = H1 .. m("COMPLETE", A, "main", A)
lane("base-ledger", LBASE, true)
lane("append-only-extension", LBASE .. "\n" .. H2 .. m("COMPLETE", B, "main", B), true)
lane("NEGATIVE modified-existing-marker", H1 .. m("COMPLETE", A, "main", B) .. "\n" .. H2 .. m("COMPLETE", B, "main", B), false)
lane("NEGATIVE deleted-existing-marker", H1 .. "\n" .. H2 .. m("COMPLETE", B, "main", B), false)

-- STRIPPED (2884-shbl): the lane's scratch repo (no common.fixture, no
-- target/) with NOTHING named: every TILLANDSIAS_* unset. The shim runs the
-- runner itself (arg[-1]) and gives the same verdict as the named lane run.
-- STRIPPED-SELF-CONTROL: that self-path hidden, then bogus, planted after the
-- shim copy's header, is could-not-run:mo-full-attestations:no-plan-binary.
do
    local SE = { PATH = ENV.PATH, HOME = ENV.HOME, GIT_CONFIG_NOSYSTEM = "1", MO_FULL_HOST = "fixture-nonledger-host" }
    local SHIM_REL = LN.rel .. "/repo/scripts/lua/check-mo-full-attestations.lua"
    local function srun()
        local r = T:run{ PLAN, "script", "run", "scripts/lua/check-mo-full-attestations.lua", cwd = LREPO, env = SE,
            env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }
        return { code = r.code, out = text.trim(r.stdout or "") }, text.trim(r.stderr or "")
    end
    fs.write(LEDGER_REL, LBASE)
    local named = T:run{ PLAN, "script", "run", "scripts/lua/check-mo-full-attestations.lua", cwd = LREPO, env = LE, timeout_ms = 60000 }
    local want = { code = named.code, out = text.trim(named.stdout or "") }
    local got, gerr = srun()
    T:arm("STRIPPED: with every TILLANDSIAS_* unset, no common.fixture and no target/, the shim runs the runner itself (arg[-1]) and gives the named lane's verdict",
        same(got, want) and want.code == 0 and not got.out:find("could-not-run", 1, true),
        "stripped rc=" .. tostring(got.code) .. " [" .. got.out .. "] " .. gerr .. " | named rc=" .. tostring(want.code) .. " [" .. want.out .. "]")
    local src = fs.read(SHIM_REL)
    local function plant(v) return (src:gsub("\nlocal ", "\narg[-1] = " .. v .. "\nlocal ", 1)) end
    fs.write(SHIM_REL, plant("nil"))
    local hid = srun()
    fs.write(SHIM_REL, plant('"/nonexistent/tillandsias-plan"'))
    local bog = srun()
    fs.write(SHIM_REL, src)
    local NO_BIN = "could-not-run:mo-full-attestations:no-plan-binary"
    T:arm("STRIPPED-SELF-CONTROL: with the runner's self-path hidden or bogus, the stripped shim is could-not-run:mo-full-attestations:no-plan-binary",
        plant("nil") ~= src and hid.code == 3 and hid.out == NO_BIN and bog.code == 3 and bog.out == NO_BIN,
        "hidden rc=" .. tostring(hid.code) .. " [" .. hid.out .. "]; bogus rc=" .. tostring(bog.code) .. " [" .. bog.out .. "]")
end

-- EQUIV-CONTROL: one byte of one recorded subcommand verdict changed must fail same()
local p1 = equiv_seen[1]
local planted = { code = p1.b.code, out = (p1.b.out:sub(1, 1) == "o" and "O" or "o") .. p1.b.out:sub(2) }
T:arm("EQUIV-CONTROL: a planted one-byte change to the subcommand's verdict is caught", #equiv_seen >= 20 and not same(planted, p1.c),
    #equiv_seen .. " scenarios recorded")
T:finish()
