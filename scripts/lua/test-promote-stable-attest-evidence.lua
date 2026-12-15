#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2802-uqt4, order:2252-ck7h, spec:ci-release
-- inputs: scripts/promote-stable.sh scripts/lua/check-smoke-attested.lua lib/lua/common/ crates/tillandsias-plan/
--
-- test-promote-stable-attest-evidence.lua — promote-stable.sh accepts the smoke
-- attestation refs (refs/attest/smoke/<platform>/<commit>, judged by
-- check-smoke-attested.lua) as per-platform e2e evidence for the TAG'S commit, with the
-- plan/ report files kept as the fallback (coordinator p1, 2026-12-11: v56.12.10.1 had a
-- pass ref on darwin, msys and linux and was refused no-evidence).
--
-- Each arm builds a scratch repository holding the two scripts, a tagged commit and real
-- attest refs, runs `promote-stable.sh <tag> --dry-run` with gh stubbed (reads only) and
-- the record gate stubbed ok, and the REAL decider deciding the refs.
--
--   1 ALL-THREE    pass refs for darwin, msys and linux -> would-promote, the refs named as the evidence
--   2 TWO-OF-THREE pass refs for darwin and linux only -> refused:no-evidence naming windows alone
--   3 COPIED       the linux ref is a copy of darwin's (its Smoke: line names darwin) -> refused naming linux
--   4 PARTIAL      linux's ref says partial:credential-unmeasured -> refused naming linux
--   5 FALLBACK     no refs, a report per platform under plan/issues -> would-promote (the old path still works)
--   6 MIXED        refs for darwin and msys plus a linux report -> would-promote
--   7 OTHER-SHA    pass refs for all three, but on another commit than the tag's -> refused naming all three
--   8 MUTANT       promote-stable without the attestation block refuses arm 1's world
--
-- GRAMMAR ok:promote-stable-attest-evidence:<n> arms | violation:promote-stable-attest-evidence:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("promote-stable-attest-evidence")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local SH = fixture.posix_shell()
local SUBJECT = fs.read("scripts/promote-stable.sh") or T:refuse("subject-absent", "scripts/promote-stable.sh")
local DECIDER = fs.read("scripts/lua/check-smoke-attested.lua") or T:refuse("subject-absent", "check-smoke-attested.lua")

local TAG = "v9.9.20261211.1"
local BINS = T:scratch("bin")
local function exe(name, body) fs.write(BINS.rel .. "/" .. name, body); T:must{ "chmod", "+x", BINS.abs .. "/" .. name } end
-- gh: reads only; any write verb fails the arm through its stdout
exe("gh", [[#!/usr/bin/env bash
case "$1 ${2:-}" in
    "release view") printf '%s\n' "deadbeef"; exit 0 ;;
    "repo view")    printf '%s\n' "8007342/tillandsias"; exit 0 ;;
    "release edit") echo "MUTATION gh $*"; exit 1 ;;
esac
if [ "$1" = "api" ]; then
    case " $* " in *" -X PATCH "*|*" -X POST "*|*" -X DELETE "*) echo "MUTATION gh $*"; exit 1 ;; esac
    case " $* " in *"releases/latest"*) printf '%s\n' "v0.0.0.0"; exit 0 ;; *"releases/tags/"*) printf '%s\n' "12345"; exit 0 ;; esac
fi
exit 0
]])
-- the plan binary: the record gate answers ok (it has its own fixture); everything else is real
exe("plan", "#!/usr/bin/env bash\n"
    .. 'case " $* " in *check-promote-gate.lua*) echo "ok:promote-gate:$5:linux=pass,darwin=pass,windows=pass:queue=idle"; exit 0 ;; esac\n'
    .. 'exec "' .. PLAN .. '" "$@"\n')

local function attest(R, platform, sha, verdict, named_platform, named_sha)
    local msg = "smoke attestation\n\nSmoke: fixture-host " .. (named_platform or platform) .. " " .. (named_sha or sha)
        .. " " .. TAG .. " " .. string.rep("a", 64) .. " " .. verdict .. "\n"
    fs.write(R.rel .. "/.attest-msg", msg)
    local tree = T:must{ "git", "-C", R.abs, "rev-parse", sha .. "^{tree}" }
    local c = T:must{ "git", "-C", R.abs, "commit-tree", text.trim(tree.stdout), "-p", sha, "-F", R.abs .. "/.attest-msg" }
    T:must{ "git", "-C", R.abs, "update-ref", "refs/attest/smoke/" .. platform .. "/" .. sha, text.trim(c.stdout) }
end

local function world(tag, subject)
    local R = T:git_repo(tag)
    fs.mkdir(R.rel .. "/scripts"); fs.mkdir(R.rel .. "/scripts/lua"); fs.mkdir(R.rel .. "/plan"); fs.mkdir(R.rel .. "/plan/issues")
    fs.write(R.rel .. "/scripts/promote-stable.sh", subject or SUBJECT)
    fs.write(R.rel .. "/scripts/lua/check-smoke-attested.lua", DECIDER)
    fs.write(R.rel .. "/plan/issues/.keep", "")
    T:must{ "git", "-C", R.abs, "add", "-A" }
    T:must{ "git", "-C", R.abs, "commit", "-q", "-m", "release candidate" }
    T:must{ "git", "-C", R.abs, "tag", TAG }
    local sha = text.trim(T:must{ "git", "-C", R.abs, "rev-parse", "HEAD" }.stdout)
    return R, sha
end

local function report(R, platform)
    fs.write(R.rel .. "/plan/issues/smoke-e2e-findings-" .. TAG:sub(2) .. "-" .. platform .. ".md",
        "# Smoke e2e " .. platform .. " " .. TAG .. "\n\n## Run — **PASS** (tag " .. TAG .. ")\n")
end

local function promote(R)
    local r = T:run{ SH, R.abs .. "/scripts/promote-stable.sh", TAG, "--dry-run", cwd = R.abs,
        env = { PATH = BINS.abs .. ":" .. (env.get("PATH") or "/usr/bin:/bin"), TILLANDSIAS_PLAN_BIN = BINS.abs .. "/plan" },
        env_unset = { "TILLANDSIAS_*", "GIT_*", "GH_*", "GITHUB_*", "XDG_STATE_HOME" }, timeout_ms = 180000 }
    local last = ""
    for l in ((r.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then last = l end end
    return r.code, last, (r.stdout or "") .. (r.stderr or "")
end
local function clean(all) return not all:find("MUTATION", 1, true) end

-- 1
local R1, s1 = world("all")
for _, p in ipairs{ "darwin", "msys", "linux" } do attest(R1, p, s1, "pass") end
local c1, v1, a1 = promote(R1)
T:arm("1 ALL-THREE pass refs on all three -> would-promote, the refs named as the evidence",
    c1 == 0 and v1 == "would-promote:" .. TAG and a1:find("attestation ref", 1, true) ~= nil and clean(a1), v1)

-- 2
local R2, s2 = world("two")
attest(R2, "darwin", s2, "pass"); attest(R2, "linux", s2, "pass")
local c2, v2, a2 = promote(R2)
T:arm("2 TWO-OF-THREE darwin + linux only -> refused naming windows alone",
    c2 == 1 and v2 == "refused:no-evidence:" .. TAG .. ":missing=windows" and clean(a2), v2)

-- 3
local R3, s3 = world("copied")
attest(R3, "darwin", s3, "pass"); attest(R3, "msys", s3, "pass"); attest(R3, "linux", s3, "pass", "darwin")
local c3, v3, a3 = promote(R3)
T:arm("3 COPIED a linux ref whose Smoke: line names darwin -> refused naming linux",
    c3 == 1 and v3 == "refused:no-evidence:" .. TAG .. ":missing=linux" and clean(a3), v3)

-- 4
local R4, s4 = world("partial")
attest(R4, "darwin", s4, "pass"); attest(R4, "msys", s4, "pass"); attest(R4, "linux", s4, "partial:credential-unmeasured")
local c4, v4, a4 = promote(R4)
T:arm("4 PARTIAL linux partial:credential-unmeasured -> refused naming linux",
    c4 == 1 and v4 == "refused:no-evidence:" .. TAG .. ":missing=linux" and clean(a4), v4)

-- 5
local R5 = world("reports")
for _, p in ipairs{ "linux", "macos", "windows" } do report(R5, p) end
local c5, v5, a5 = promote(R5)
T:arm("5 FALLBACK no refs, a report per platform -> would-promote", c5 == 0 and v5 == "would-promote:" .. TAG and clean(a5), v5)

-- 6
local R6, s6 = world("mixed")
attest(R6, "darwin", s6, "pass"); attest(R6, "msys", s6, "pass"); report(R6, "linux")
local c6, v6, a6 = promote(R6)
T:arm("6 MIXED refs for darwin and msys plus a linux report -> would-promote", c6 == 0 and v6 == "would-promote:" .. TAG and clean(a6), v6)

-- 7
local R7, s7 = world("othersha")
local other = text.trim(T:must{ "git", "-C", R7.abs, "rev-parse", "HEAD~1" }.stdout)
for _, p in ipairs{ "darwin", "msys", "linux" } do attest(R7, p, other, "pass") end
local c7, v7, a7 = promote(R7)
T:arm("7 OTHER-SHA pass refs on another commit than the tag's -> refused naming all three",
    c7 == 1 and v7 == "refused:no-evidence:" .. TAG .. ":missing=linux,macos,windows" and clean(a7), v7)

-- 8
local mutant, n = SUBJECT:gsub("\n_sa_plan=", "\n_sa_plan=/nonexistent; : ", 1)
local R8, s8 = world("mutant", mutant)
for _, p in ipairs{ "darwin", "msys", "linux" } do attest(R8, p, s8, "pass") end
local c8, v8 = promote(R8)
T:arm("8 MUTANT without the attestation lookup arm 1's world is refused", n == 1 and c8 == 1
    and v8 == "refused:no-evidence:" .. TAG .. ":missing=linux,macos,windows", "replaced=" .. n .. " " .. v8)

T:finish()
