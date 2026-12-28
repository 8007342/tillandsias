#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, order:792-ksr8, order:1070-a4gc, order:1307-ermc, order:1391-8ikx, order:2141-2m3f, order:2632-iu72, order:2713-55iu
-- @env PATH HOME
--
-- test-sigpipe-verdict-pipelines.lua — fixture for the SIGPIPE-under-pipefail
-- verdict defect and the diff-scoped guard that refuses newly added instances
-- of it (scripts/lua/check-sigpipe-verdict-pipelines-added.lua). Port of
-- scripts/test-sigpipe-verdict-pipelines.sh (order 2713-55iu): its 22 arms, its two
-- precondition checks made arms, and a mutant of the guard (25).
--
--   MECHANISM  reproduce the race (a large producer into an EARLY `grep -q`
--              under pipefail) and the three controls that prove it is SIGPIPE:
--              a late match is clean, pipefail off is clean, and the here-string
--              rewrite is immune under the same conditions.
--   GATE       in a scratch repo with a real base ref, the guard refuses added
--              dangerous verdict pipelines (unbounded producer, recursive grep,
--              writer into a reader that may not read, a bounded printf
--              producer since 1307-ermc), passes their rewrites and negative
--              controls, honours `# sigpipe-ok:`, answers could-not-run for an
--              unusable base and a named skip when none exists, and counts and
--              refuses UNTRACKED scripts (1391-8ikx).
--   MUTANT     a copy of the guard that ignores `# sigpipe-ok:` refuses the
--              exempted line arm 4 admits, so arm 4 is what catches it.
--
-- The victim scripts are written by this fixture into the scratch repo; the
-- guard reads only *.sh and build.sh, so the pipelines quoted here as data are
-- never read as this file's code.
--
-- Usage:   tillandsias-plan script run scripts/lua/test-sigpipe-verdict-pipelines.lua
-- Verdict: ok:sigpipe-verdict-pipelines:25 arms | violation:sigpipe-verdict-pipelines:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("sigpipe-verdict-pipelines")
local PLAN = fixture.plan_binary()
if PLAN == "" then verdict.emit("could-not-run:sigpipe-verdict-pipelines-fixture:no-plan-binary", 3) end
local ROOT = fixture.repo_root()
local GATE = ROOT .. "/scripts/lua/check-sigpipe-verdict-pipelines-added.lua"
local SH = fixture.posix_shell()

-- ── MECHANISM ───────────────────────────────────────────────────────────────
-- Each arm runs one shell loop 20 times and prints how many runs reported a miss.
local PIPE = "|"
local early = proc.run{ argv = { SH, "-s" }, timeout_ms = 120000, stdin =
    'set -uo pipefail\nbig=$(seq 1 200000)\nf=0\nfor i in $(seq 1 20); do printf "%s\\n" "$big" ' .. PIPE ..
    ' grep -qx "1"; [ $? -ne 0 ] && f=$((f+1)); done\necho "$f"\n' }
local n_early = tonumber(text.trim(early.stdout or "")) or -1
T:arm("MECHANISM early match under pipefail fails " .. n_early .. "/20 despite matching", n_early >= 15,
    "only " .. n_early .. "/20 — the race may be host-dependent")
local late = proc.run{ argv = { SH, "-s" }, timeout_ms = 120000, stdin =
    'set -uo pipefail\nbig=$(seq 1 200000)\nf=0\nfor i in $(seq 1 20); do printf "%s\\n" "$big" ' .. PIPE ..
    ' grep -qx "200000"; [ $? -ne 0 ] && f=$((f+1)); done\necho "$f"\n' }
local n_late = tonumber(text.trim(late.stdout or "")) or -1
T:arm("CONTROL late match is clean 0/20 (proves it is the early exit, not grep)", n_late == 0, n_late .. "/20")
local nopf = proc.run{ argv = { SH, "-s" }, timeout_ms = 120000, stdin =
    'set -uo pipefail\nbig=$(seq 1 200000)\nset +o pipefail\nf=0\nfor i in $(seq 1 20); do printf "%s\\n" "$big" ' .. PIPE ..
    ' grep -qx "1"; [ $? -ne 0 ] && f=$((f+1)); done\necho "$f"\n' }
local n_nopf = tonumber(text.trim(nopf.stdout or "")) or -1
T:arm("CONTROL early match without pipefail is clean 0/20 (proves pipefail promotes it)", n_nopf == 0, n_nopf .. "/20")
local fix = proc.run{ argv = { SH, "-s" }, timeout_ms = 120000, stdin =
    'set -uo pipefail\nbig=$(seq 1 200000)\nf=0\nfor i in $(seq 1 20); do grep -qx "1" <<<"$big"; [ $? -ne 0 ] && f=$((f+1)); done\necho "$f"\n' }
local n_fix = tonumber(text.trim(fix.stdout or "")) or -1
T:arm("FIX here-string is clean 0/20 under the conditions that break the pipe", n_fix == 0, n_fix .. "/20")

-- ── GATE ────────────────────────────────────────────────────────────────────
local repo = T:git_repo("repo")
fs.mkdir(repo.rel .. "/scripts")
local VICTIM = repo.rel .. "/scripts/victim.sh"
local function victim(body) fs.write(VICTIM, "#!/usr/bin/env bash\n" .. body) end
victim("set -uo pipefail\necho base\n")
T:must{ "git", "-C", repo.abs, "add", "-A" }
T:must{ "git", "-C", repo.abs, "commit", "-qm", "base" }
T:must{ "git", "-C", repo.abs, "branch", "-f", "testbase", "HEAD" }

local function gate(e, script)
    local en = { TILLANDSIAS_SIGPIPE_ROOT = repo.abs }
    for k, v in pairs(e or { TILLANDSIAS_SIGPIPE_BASE = "testbase" }) do en[k] = v end
    local r = proc.run{ argv = { PLAN, "script", "run", script or GATE }, cwd = ROOT, env = en,
        env_unset = { "TILLANDSIAS_SIGPIPE_BASE", "TILLANDSIAS_GATE_DIFF_BASE" }, timeout_ms = 120000 }
    return r.code, text.trim(r.stdout or ""), (r.stdout or "") .. (r.stderr or "")
end
local function want(rc, label)
    local got, _, all = gate()
    T:arm(label, got == rc, "want rc=" .. rc .. " got rc=" .. tostring(got) .. " [" .. all:sub(1, 400) .. "]")
end

want(0, "GATE no change passes")
victim("set -uo pipefail\nif cat /etc/hosts " .. PIPE .. " grep -q root; then :; fi\n")
want(1, "GATE MUTATION added unbounded-producer verdict pipeline is refused")
victim("set -uo pipefail\nif grep -rl needle . " .. PIPE .. " grep -q .; then :; fi\n")
want(1, "GATE MUTATION added recursive-grep verdict pipeline is refused (1070-a4gc)")
victim('set -uo pipefail\nhits="$(grep -rl needle .)"\ncase "$hits" in *needle*) :;; esac\n')
want(0, "GATE recursive grep captured into a variable stays clean (1070-a4gc)")
-- 2d: the #1187 bytes, a writer into a helper that may not read stdin.
local b1187 = "printf 'protocol=https\\n\\n' " .. PIPE .. ' "$HELPER" erase'
victim("set -uo pipefail\n" .. b1187 .. ' >/dev/null 2>&1 || fail "case3: erase must be a no-op"\n')
T:arm("GATE 2d the victim carries the #1187 bytes (else the mutation changed nothing)",
    fs.read(VICTIM):find(b1187, 1, true) ~= nil, fs.read(VICTIM))
want(1, "GATE MUTATION writer into a reader that may not read is refused (2141-2m3f)")
victim("set -uo pipefail\n\"$HELPER\" erase >/dev/null 2>&1 <<<$'protocol=https\\n' || fail \"case3: erase must be a no-op\"\n")
want(0, "GATE the here-string into the helper stays clean (2141-2m3f)")
victim("set -uo pipefail\nprintf 'b\\na\\n' " .. PIPE .. ' sort >/dev/null || fail "sort failed"\n')
want(0, "GATE a writer into a full reader stays clean (2141-2m3f)")
victim("set -uo pipefail\nprintf 'protocol=https\\n\\n' " .. PIPE .. ' "$HELPER" store >/dev/null 2>&1\n')
want(0, "GATE an undecided writer into the helper stays clean (2141-2m3f)")

local rc, out = gate({ TILLANDSIAS_SIGPIPE_BASE = "0000000000000000000000000000000000000bad" })
T:arm("GATE an unusable base is could-not-run, not ok (2632-iu72) [" .. out .. "]",
    rc == 3 and out:find("could-not-run:sigpipe-verdict-added:base-unavailable:", 1, true) == 1, "rc=" .. tostring(rc) .. " [" .. out .. "]")
rc, out = gate({})
T:arm("GATE no base named and none in the checkout is a named skip rc 0, not ok and not a fail (2632-iu72)",
    rc == 0 and out == "skip:sigpipe-verdict-added:base-unavailable:no-base-in-checkout:origin/linux-next", "rc=" .. tostring(rc) .. " [" .. out .. "]")

victim('set -uo pipefail\nout="$(cat /etc/hosts)"\nif grep -q root <<<"$out"; then :; fi\n')
want(0, "GATE the here-string rewrite of the same check passes")
local EXEMPT = "set -uo pipefail\nif cat /etc/hosts " .. PIPE .. " grep -q root; then :; fi # sigpipe-ok: bounded\n"
victim(EXEMPT)
want(0, "GATE a recorded sigpipe-ok exemption is honoured")
-- 5/6 (1307-ermc): a bounded printf producer IS refused, and clears with one sigpipe-ok.
victim('set -uo pipefail\nif printf %s "$PWD" ' .. PIPE .. " grep -q x; then :; fi\n")
want(1, "GATE a bounded printf producer IS now refused — the breadth is chosen (1307-ermc), and this arm is its record")
victim('set -uo pipefail\nif printf %s "$PWD" ' .. PIPE .. " grep -q x; then :; fi # sigpipe-ok: $PWD is one path\n")
want(0, "GATE the same bounded line clears with one sigpipe-ok — the breadth costs a line, not a rewrite")
victim("set -u\nif cat /etc/hosts " .. PIPE .. " grep -q root; then :; fi\n")
want(0, "GATE NEGATIVE no pipefail means no defect, not refused")
victim("set -uo pipefail\nif cat /etc/hosts " .. PIPE .. " grep -q root; then :; fi\n")
rc, out = gate({ TILLANDSIAS_SIGPIPE_BASE = "no-such-ref" })
T:arm("GATE unavailable base ref is could-not-run, not violation and not ok (634-39ik, 2632-iu72)",
    rc == 3 and out == "could-not-run:sigpipe-verdict-added:base-unavailable:no-such-ref", "rc=" .. tostring(rc) .. " [" .. out .. "]")

-- ── 1391-8ikx: untracked files are in scope, and the count is honest ────────
T:must{ "git", "-C", repo.abs, "checkout", "-q", "--", "." }
T:run{ "git", "-C", repo.abs, "clean", "-qfd", "--", "scripts" }
local NEW = repo.rel .. "/scripts/brand-new.sh"
fs.write(NEW, "#!/usr/bin/env bash\nset -uo pipefail\nif cat /etc/hosts " .. PIPE .. " grep -q root; then :; fi\n")
local tracked = proc.run{ argv = { "git", "-C", repo.abs, "ls-files", "--error-unmatch", "scripts/brand-new.sh" }, timeout_ms = 30000 }
T:arm("GATE U1 precondition: brand-new.sh is UNTRACKED", tracked.code ~= 0, "it is tracked")
want(1, "GATE U1 an untracked new script's verdict pipeline is refused")
fs.write(NEW, '#!/usr/bin/env bash\nset -uo pipefail\nv="$(cat /etc/hosts)"\ngrep -q root <<<"$v" && :\n')
rc, out = gate()
T:arm("GATE U2 a clean untracked script is examined and counted [" .. out .. "]",
    out:match("^ok:sigpipe%-verdict%-added:[1-9]%d* checked$") ~= nil, "[" .. out .. "]")
T:must{ "rm", "-f", repo.abs .. "/scripts/brand-new.sh" }

-- ── MUTANT: the guard without its sigpipe-ok exemption ──────────────────────
local src = fs.read("scripts/lua/check-sigpipe-verdict-pipelines-added.lua")
local site = 'and not a:find("sigpipe-ok:", 1, true) then'
local s1, e1 = src:find(site, 1, true)
if not s1 then
    T:arm("MUTANT the mutation site exists in the guard (else the mutant never applies)", false, "no '" .. site .. "'")
else
    local m = T:scratch("mutant")
    fs.write(m.rel .. "/check-sigpipe-mutant.lua", src:sub(1, s1 - 1) .. "then" .. src:sub(e1 + 1))
    victim(EXEMPT)
    local mrc = gate(nil, m.abs .. "/check-sigpipe-mutant.lua")
    T:arm("MUTANT a guard that ignores `# sigpipe-ok:` refuses the line arm 4 admits", mrc == 1, "mutant rc=" .. tostring(mrc))
end

T:finish()
