#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN KEEP
-- @trace order:1153-j2nm, order:1261-bn7v, order:1354-dw8x, order:2824-9nm4, order:2525-prow
--
-- test-claims-fleet-visible.lua — 1153-j2nm: a claim written on a platform
-- branch reaches origin/linux-next through scripts/push-plan-fragments-to-trunk.sh,
-- accepted by the REAL pre-push hook's plan-only lane with no build stamp, and
-- nothing else moves. Ported from scripts/test-claims-fleet-visible.sh (2824-9nm4),
-- which is retired; every arm and every assertion is the .sh's.
--
-- Harness: a bare remote and a working copy with the hook installed as a real
-- .git/hooks/pre-push, so each push drives the lane the way git does. The
-- lane's own checkers are copied in beside the hook, so "the hook took the
-- lane" is measured with them RUNNING, not skipped as absent (1261-bn7v).
--
-- WHERE THE SCRATCH LIVES IS PART OF THE SUBJECT. Like the .sh, the scratch is
-- $CARGO_TARGET_DIR/plan-scratch when CARGO_TARGET_DIR is set (else $TMPDIR or
-- /tmp), NOT the kit's <checkout>/target/plan-scratch. With a shared target the
-- scratch repos sit inside ANOTHER checkout, the plan binary's cwd walk takes
-- that checkout as its surface, and only the gate's TILLANDSIAS_SURFACE_ROOT pin
-- keeps the hook from refusing STALE. test-gate-pins-surface-root.lua reproduces
-- exactly that against this fixture; a kit scratch would quietly remove the
-- condition it reproduces. The runner's fs.* cannot reach outside the checkout,
-- so files there are written through `tee` and removed by the kit's cleanup.
--
-- Arms (a bare remote holds linux-next and osx-next; the working copy is on
-- osx-next with a CODE commit ahead of trunk, the fleet's normal shape):
--   1. the claim fragment reaches trunk: one commit on the old tip, its diff the
--      fragment alone, the code commit not carried, the lane taken with no checker
--      absent, no gate stamp, local state byte-identical, trunk folds in_progress.
--   2. the later relay merges clean, one copy of the fragment, the pusher's blob.
--   3. NEGATIVE CONTROL: an explicit non-plan path is refused (scope).
--   4. NEGATIVE CONTROL: an event on a packet trunk never saw is refused
--      (trunk-fold); the default selection carries the filing too; a MUTANT
--      without the trunk-fold check lands the dangling event and trunk goes red.
--   5. default selection skips a dotfile, a nested path and a wrong extension;
--      an explicit dotfile is refused; nothing-new is a skip.
--   6. a changed copy of a fragment already on trunk is refused (exists).
--   7. --dry-run validates an UNTRACKED fragment and pushes nothing; STAGED it
--      rides the default selection and stays staged.
--   8. a good loop-status fragment rides and is validated; a bad one is refused
--      explicitly and skipped by default.
--   P. (2509-qibr) a new host's capability row, pending until the base carries it, reaches
--      trunk, and the next unrelated fragment still does.
--   9. NEGATIVE CONTROL: the platform branch carrying ungated code is refused.
--  I1-I4 (2536-fgis) ISSUE FILES. I1 a fragment carries the new plan/issues file it names,
--      through the real hook, in one commit. I2 CONTROL: a file no carried fragment names is
--      refused. I3 CONTROL: an edit to a file trunk has is refused by name, and a fragment
--      naming it goes alone. I4 CONTROL: README and a directory outside the classes are refused.
--  10. a completion EVENT without its status fragment is status-loss; paired, it lands.
--  11. RACE: trunk moves after the helper's fetch; attempt 1 refused, rebuilt, lands.
--  11b. the REAL ledger: the trunk fold the helper builds (index + index.d +
--      archive) passes check; without the archive it fails (load-bearing).
--  12. usage: an unknown flag is refused with exit 2 and pushes nothing.
--  13. push-row (2525-prow): a row the lane refuses is still here afterwards, rc 1.
--  14. push-row: a row that lands is on trunk and its untracked copy is gone.
--
-- Output: one `ok:` / `FAIL:` line per assertion, then
--   PASS: claims-fleet-visible <n>/<n> (1153-j2nm) | FAIL: claims-fleet-visible <p>/<n> (1153-j2nm)
-- (the litmus and test-gate-pins-surface-root.lua read that line), then the verdict
--   ok:claims-fleet-visible:<n> | violation:claims-fleet-visible:<n> | skip:claims-fleet-visible:no-validator

local fixture = require "common.fixture"
local T = fixture.new("claims-fleet-visible")
local ROOT = fixture.repo_root()
local HELPER_SRC = "scripts/push-plan-fragments-to-trunk.sh"
local GUARD_SRC = "scripts/hooks/pre-push-local-gate.sh"
for _, f in ipairs{ HELPER_SRC, GUARD_SRC } do
    if not fs.exists(f) then out.line("FAIL: missing " .. f); T:arm("setup: " .. f .. " present", false, "absent"); T:finish() end
end

local PLAN = fixture.plan_binary()
if PLAN ~= "" and not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end
if PLAN == "" then
    out.line("skip:claims-fleet-visible:no-validator — no runnable tillandsias-plan on this host, so neither the helper's trunk-fold check nor the lane can validate")
    T:skip("no-validator")
end

-- ── scratch, where the .sh put it ──────────────────────────────────────────
local base
local ctd = env.get("CARGO_TARGET_DIR") or ""
if ctd ~= "" then
    ctd = ctd:gsub("/+$", "")
    base = (ctd:match("^/") or ctd:match("^%a:[/\\]")) and (ctd .. "/plan-scratch") or (ROOT .. "/" .. ctd .. "/plan-scratch")
else
    base = ((env.get("TMPDIR") or "") ~= "" and env.get("TMPDIR") or "/tmp") .. "/plan-scratch"
end
-- 2969-76pb: native Windows cannot resolve an MSYS mount such as /tmp as a cwd.
if fixture.posix_shell() ~= "bash" then
    local m = T:run{ "cygpath", "-m", base }
    if m.ok then base = text.trim(m.stdout) end
end
if not T:run{ "mkdir", "-p", base }.ok then base = (env.get("TMPDIR") or "") ~= "" and env.get("TMPDIR") or "/tmp" end
local mk = T:run{ "mktemp", "-d", base .. "/claims-fleet-visible.XXXXXX" }
local W = text.trim(mk.stdout or "")
if mk.code ~= 0 or W == "" then T:refuse("setup-failed", "mktemp -d under " .. base) end
if (env.get("KEEP") or "") == "" then T.tmps = { W } else out.line("note: KEEP set, scratch kept at " .. W) end

local WC, BARE = W .. "/wc", W .. "/bare.git"
local AGENT = "macos-fixture-osx-fixture-20200101t000000z"
local E = { PATH = env.get("PATH"), HOME = env.get("HOME"), GIT_TERMINAL_PROMPT = "0",
    TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_AGENT_ID = AGENT }

local function run(spec) spec.cwd = spec.cwd or WC; spec.env = E; spec.stdin = spec.stdin or ""; spec.timeout_ms = spec.timeout_ms or 180000; return T:run(spec) end
local function must(spec) spec.cwd = spec.cwd or WC; spec.env = E; spec.stdin = spec.stdin or ""; return T:must(spec) end
local function G(...) local a = { "git", "-c", "user.email=t@t", "-c", "user.name=t" }; for _, x in ipairs{ ... } do a[#a + 1] = x end; return run(a) end
local function git(...) local a = { "git" }; for _, x in ipairs{ ... } do a[#a + 1] = x end; return run(a) end
local function o(r) return text.trim(r.stdout or "") end
local function last(s) local l = ""; for _, x in ipairs(text.lines(s or "")) do if x ~= "" then l = x end end; return l end
local function first(s) return (text.lines(s or "")[1]) or "" end
local function has(s, p) return (s or ""):find(p, 1, true) ~= nil end
local function write(path, body) must{ "tee", path, stdin = body } end   -- absolute paths: outside fs.*'s reach
local function remote_tip() return (o(git("ls-remote", BARE, "refs/heads/linux-next")):match("^(%S+)")) or "" end
local function osx_tip() return (o(git("ls-remote", BARE, "refs/heads/osx-next")):match("^(%S+)")) or "" end
local function tail(s, n) local ls = text.lines(s or ""); local k = {}; for i = math.max(1, #ls - n + 1), #ls do k[#k + 1] = "      " .. ls[i] end; return table.concat(k, "\n") end
-- the helper is the shell subject itself, run as git would run it
local function helper(...)
    local a = { "bash", "scripts/push-plan-fragments-to-trunk.sh" } -- native-argv: the subject is a bash script
    for _, x in ipairs{ ... } do a[#a + 1] = x end
    local r = run(a)
    return last(r.stdout), r.stderr or "", r.code
end
local function plan(...) local a = { PLAN, "--index", WC .. "/plan/index.yaml" }; for _, x in ipairs{ ... } do a[#a + 1] = x end; return run(a) end
local function fold(dir, id) return (first(o(run{ PLAN, "--index", dir .. "/plan/index.yaml", "status", id })):match("^[^\t]*\t([^\t]*)")) or "" end
-- `check --strict-fragments 2>&1 | grep -v OpenSpec | tail -1`
local function check_line(argv, cwd)
    -- copy, never `{ table.unpack(argv), cwd = … }`: an unpack that is not the last field yields ONE value
    local spec = { cwd = cwd }
    for i, a in ipairs(argv) do spec[i] = a end
    local r = run(spec)
    local keep = ""
    for _, src in ipairs{ r.stderr or "", r.stdout or "" } do
        for _, l in ipairs(text.lines(src)) do if l ~= "" and not has(l, "OpenSpec") then keep = l end end
    end
    -- the verdict is check's stdout; stderr only when stdout said nothing
    local so = ""
    for _, l in ipairs(text.lines(r.stdout or "")) do if l ~= "" and not has(l, "OpenSpec") then so = l end end
    return so ~= "" and so or keep
end
-- the door refuses a recursive rm outside the checkout; find -delete is what the kit uses there
local function rmtree(p) if run{ "test", "-e", p }.ok then must{ "find", p, "-delete" } end end
local function reader() rmtree(W .. "/reader"); run{ "git", "clone", "-q", "-b", "linux-next", BARE, W .. "/reader" } end
local function newest_fragment()
    local names = text.lines(o(run{ "ls", "-t", WC .. "/plan/index.d" }))
    for _, n in ipairs(names) do if n:match("%.yaml$") and not n:match("^%.") then return "plan/index.d/" .. n end end
    return ""
end
local function untracked_fragment() return first(o(git("ls-files", "--others", "--exclude-standard", "--", "plan/index.d"))) end

-- ── the scratch checkout ───────────────────────────────────────────────────
must{ "git", "init", "-q", "--bare", BARE, cwd = W }
must{ "git", "init", "-q", "-b", "linux-next", WC, cwd = W }
must{ "git", "remote", "add", "origin", BARE }
must{ "git", "config", "core.hooksPath", ".git/hooks" }
must{ "git", "config", "core.autocrlf", "false" }
must{ "mkdir", "-p", "scripts/hooks", "scripts/lua", "plan/index.d", "plan/loop_status.d", "lib/lua/common" }
-- EVERY script the lane RESOLVES must be here (1261-bn7v, 1354-dw8x), and each
-- copy is asserted to have landed: a missing source must not model a checkout
-- that does not exist.
local COPY = { GUARD_SRC, "scripts/plan-lane-paths.txt", HELPER_SRC,
    "scripts/plan-binary-probe.sh", "scripts/gate-stamp.sh", "scripts/common.sh",
    "scripts/agent-identity.sh",
    -- PORTED to Lua (1525-c6jm, 1570-mxcg, 2223-afpl, 2710-dr38, 2790-nnae, 2800-fxsm): the lane runs them through the runner
    "scripts/lua/check-no-base64-script-injection.lua", "scripts/lua/check-fragment-status-loss.lua",
    "scripts/lua/check-added-fragments-parse.lua", "scripts/lua/check-fragment-ts-skew.lua",
    "scripts/lua/check-append-vs-origin-fold.lua", "scripts/lua/check-scorable-obligation-added.lua",
    "scripts/lua/check-issue-citation-convention.lua",
    -- 2417-jzhh: a checkout carries the library its checkers require
    "lib/lua/common/listed_read.lua", "lib/lua/common/proc.lua" }
for _, f in ipairs(COPY) do
    run{ "cp", ROOT .. "/" .. f, WC .. "/" .. f }
    if not run{ "test", "-f", WC .. "/" .. f }.ok then
        out.line("FAIL: fixture scratch is missing " .. f .. " (source: " .. ROOT .. "/" .. f .. ")")
        T:refuse("setup-failed", "scratch missing " .. f)
    end
end
for _, f in ipairs(COPY) do if f:match("%.sh$") then run{ "chmod", "+x", WC .. "/" .. f } end end
write(WC .. "/plan/index.yaml", [[
packets:
  - packet_id: fixture-packet-one
    order: 1-aaaa
    status: ready
    kind: enhancement
    priority: p2
    desired_release: v0.5
    pickup_role: linux
    title: fixture packet one
    unscoreable: "fixture packet; not scored"
]])
write(WC .. "/README.md", "base\n")
write(WC .. "/src_placeholder.rs", "fn main() {}\n")
write(WC .. "/plan/loop_status.d/README.md", "# loop status\n")
-- proc.run's policy gate appends .cache/metrics/command-policy-audit.jsonl on every
-- decision (1443-w9hf); gitignored in a real checkout, so ignore it here too or
-- ARM 1's byte-identical-worktree check reads it as local state moving.
write(WC .. "/.gitignore", ".cache/\n")
G("add", "-A"); G("commit", "-q", "-m", "base")
-- seeding pushes happen BEFORE the hook exists
must{ "git", "push", "-q", "-u", "origin", "linux-next" }
must{ "git", "push", "-q", "origin", "linux-next:osx-next" }
local HOOK = '#!/bin/sh\nexec bash scripts/hooks/pre-push-local-gate.sh "$@"\n'
write(WC .. "/.git/hooks/pre-push", HOOK); must{ "chmod", "+x", WC .. "/.git/hooks/pre-push" }

-- the platform host: on osx-next, a code commit ahead of trunk, then a claim
G("checkout", "-q", "-B", "osx-next", "origin/osx-next")
write(WC .. "/src_placeholder.rs", "fn main() { /* macOS work */ }\n")
G("add", "-A"); G("commit", "-q", "-m", "feat: platform code, ungated")
plan("set-field", "1-aaaa", "status", "in_progress", "--host", "fixture-osx", "--reason", "claimed on osx-next")
local frag = ""
for _, n in ipairs(text.lines(o(run{ "ls", WC .. "/plan/index.d" }))) do if n:match("%.yaml$") then frag = "plan/index.d/" .. n; break end end
if frag == "" then out.line("FAIL: set-field wrote no fragment"); T:arm("setup: set-field wrote a fragment", false, "none"); T:finish() end
G("add", "plan/index.d"); G("commit", "-q", "-m", "claim(1-aaaa): fixture-osx")

-- ── ARM 1 ──────────────────────────────────────────────────────────────────
local function local_state()
    return { head = o(git("rev-parse", "HEAD")), branch = o(git("symbolic-ref", "--short", "HEAD")),
        status = o(git("status", "--porcelain", "--untracked-files=all")), index = o(git("write-tree")) }
end
local old_tip = remote_tip()
local before = local_state()
local sv = run{ "bash", "scripts/gate-stamp.sh", "verify" } -- native-argv: the stamp reader is a bash script
local stamp_before = last((sv.stdout or "") .. "\n" .. (sv.stderr or ""))
local verdict, err1 = helper()
local sha = verdict:match("^ok:fragments%-on%-trunk:(.*):1$")
if sha then
    local parent = o(git("rev-parse", sha .. "^"))
    T:arm("ARM 1: origin/linux-next advanced by exactly one commit parented on the old tip",
        remote_tip() == sha and parent == old_tip, "tip=" .. remote_tip() .. " sha=" .. sha .. " parent=" .. parent .. " old=" .. old_tip)
    local ns = o(git("diff", "--name-status", old_tip, sha))
    T:arm("ARM 1: the pushed commit's whole diff is the one claim fragment", ns == "A\t" .. frag, "pushed diff is not the fragment alone: " .. ns:gsub("\n", " "))
    T:arm("ARM 1: the ungated platform code commit was NOT carried to trunk",
        git("diff", "--quiet", old_tip, sha, "--", "src_placeholder.rs").code == 0, "platform code rode to trunk")
    T:arm("ARM 1: the real hook took the plan-only lane for the fragment", has(err1, "plan-only lane: validated " .. frag),
        "no 'plan-only lane: validated' line from the hook")
    T:arm("ARM 1: none of the lane's checkers was skipped as absent (status-loss, added-fragments-parse, scorable-obligation, base64 all ran)",
        not has(err1, "absent — skipped"), "the lane skipped a checker as absent, so the lane was measured short")
    T:arm("ARM 1: no gate stamp existed (verify: " .. (stamp_before ~= "" and stamp_before or "<empty>") .. ") and the push was still accepted",
        not stamp_before:match("^ok:"), "a gate stamp existed (" .. stamp_before .. "), so the arm did not prove the no-stamp case")
else
    T:arm("ARM 1: helper verdict", false, "'" .. verdict .. "'\n" .. tail(err1, 12))
end
local after = local_state()
T:arm("ARM 1: HEAD, the branch, the index and the worktree are byte-identical before and after",
    after.head == before.head and after.branch == before.branch and after.status == before.status and after.index == before.index,
    ("local state moved (head %s->%s branch %s->%s index %s->%s)"):format(before.head, after.head, before.branch, after.branch, before.index, after.index))
reader()
local f1 = fold(W .. "/reader", "1-aaaa")
T:arm("ARM 1: a trunk reader's fold now shows 1-aaaa in_progress — the claim separates", f1 == "in_progress", "trunk's fold reads '" .. f1 .. "' for 1-aaaa")

-- ── ARM 2: the relay merges clean ──────────────────────────────────────────
local R = W .. "/reader"
local rc2 = run{ "git", "fetch", "-q", "origin", "osx-next", cwd = R }.code
if rc2 == 0 then rc2 = run{ "git", "-c", "user.email=t@t", "-c", "user.name=t", "merge", "-q", "--no-edit", "origin/osx-next", cwd = R }.code end
local pusher_blob = o(git("hash-object", "--", frag))
local merged_blob = o(run{ "git", "rev-parse", "HEAD:" .. frag, cwd = R })
local nfrag = #text.lines(o(run{ "git", "ls-files", "plan/index.d", cwd = R }))
T:arm("ARM 2: relaying osx-next into linux-next after the push merges clean with one copy of the fragment, the pusher's blob",
    rc2 == 0 and nfrag == 1 and merged_blob == pusher_blob, ("relay merge rc=%s, fragments on trunk: %d, blob %s vs %s"):format(rc2, nfrag, merged_blob, pusher_blob))

-- ── ARM 3: NEGATIVE CONTROL — an explicit non-plan path ────────────────────
local tip3 = remote_tip()
local out3 = helper("README.md")
T:arm("ARM 3 (negative control): an explicit non-plan path is refused by scope and trunk does not move",
    out3 == "refused:fragments-to-trunk:scope:README.md" and remote_tip() == tip3, "'" .. out3 .. "'")

-- ── ARM 4: NEGATIVE CONTROL — an event on a packet trunk has never seen ────
-- filings are dated in the past so they fold BEFORE the clock-stamped set-field fragments
local function filing(path, id, order)
    write(WC .. "/" .. path, ([[
packets:
  - packet_id: fixture-packet-%s
    order: %s
    status: ready
    kind: enhancement
    priority: p2
    desired_release: v0.5
    pickup_role: macos
    title: fixture packet %s, filed on osx-next only
    unscoreable: "fixture packet; not scored"
]]):format(id, order, id))
    G("add", "plan/index.d"); G("commit", "-q", "-m", "file(" .. order .. "): on osx-next")
    plan("set-field", order, "status", "in_progress", "--host", "fixture-osx", "--reason", "claimed on osx-next")
    local f = newest_fragment()
    G("add", "plan/index.d"); G("commit", "-q", "-m", "claim(" .. order .. "): fixture-osx")
    return f
end
local frag2 = filing("plan/index.d/20200101t000100z-filing-fixture-osx.yaml", "two", "2-bbbb")
local tip4 = remote_tip()
local out4, err4 = helper(frag2)
if out4:match("^refused:fragments%-to%-trunk:trunk%-fold:") then
    T:arm("ARM 4 (negative control): the claim alone is refused — trunk's fold cannot use an event on a packet it has never seen — and trunk does not move",
        remote_tip() == tip4, "refused but trunk moved")
else
    T:arm("ARM 4 (negative control): the claim alone is refused by trunk-fold", false, "'" .. out4 .. "'\n" .. tail(err4, 6))
end
local out4b, err4b = helper()
if out4b:match("^ok:fragments%-on%-trunk:.*:2$") then
    reader()
    local f2 = fold(R, "2-bbbb")
    local chk = check_line({ PLAN, "check", "--strict-fragments" }, R)
    T:arm("ARM 4: the default selection carries the filing with the claim; trunk reads 2-bbbb in_progress and its own check is green",
        f2 == "in_progress" and chk:match("^ok:") ~= nil, "after the default push fold='" .. f2 .. "' check='" .. chk .. "'")
else
    T:arm("ARM 4: the default selection carries the filing with the claim", false, "default push '" .. out4b .. "'\n" .. tail(err4b, 6))
end
-- TEETH: a mutant without the trunk-fold check pushes a dangling event; built from
-- CONTENT (the strip is proven to change the file), never from provenance.
local frag4 = filing("plan/index.d/20200101t000200z-filing3-fixture-osx.yaml", "three", "3-cccc")
local src = fs.read(HELPER_SRC)
local kept, stripped = {}, 0
for _, l in ipairs(text.lines(src)) do
    if l == '    _trunk_fold_check "$base"' then stripped = stripped + 1 else kept[#kept + 1] = l end
end
if stripped == 0 then
    T:arm("ARM 4 MUTANT SETUP: the strip changes the helper", false, "the strip is a no-op — the trunk-fold call line no longer matches")
else
    local helper_path = WC .. "/" .. HELPER_SRC
    write(helper_path, table.concat(kept, "\n") .. "\n")
    local outm, errm = helper(frag4)
    must{ "cp", ROOT .. "/" .. HELPER_SRC, helper_path }
    if outm:match("^ok:fragments%-on%-trunk:") then
        reader()
        local chk = check_line({ PLAN, "check", "--strict-fragments" }, R)
        T:arm("ARM 4 MUTANT: without the trunk-fold check the dangling claim lands and trunk's own check goes red ('" .. (chk:match("^%S+") or "") .. "…') — the check has teeth",
            chk:match("^refusing") ~= nil or has(chk, "incomplete"), "dangling claim landed but trunk's check reads '" .. chk .. "'")
        helper()   -- repair trunk for the arms below: push the filing the mutant left behind
    elseif outm:match("^refused:fragments%-to%-trunk:trunk%-fold:") then
        T:arm("ARM 4 MUTANT: the mutant lands the dangling claim", false, "still refused by trunk-fold with the check stripped — the mutant did not take")
    else
        T:arm("ARM 4 MUTANT: the mutant lands the dangling claim", false, "'" .. outm .. "'\n" .. tail(errm, 6))
    end
end

-- ── ARM 5: default selection skips what cannot ride; nothing-new is a skip ─
must{ "mkdir", "-p", "plan/index.d/sub" }
write(WC .. "/plan/index.d/.DS_Store", "junk\n")
write(WC .. "/plan/index.d/sub/nested.yaml", "packets: []\n")
write(WC .. "/plan/index.d/wrong-extension.txt", "packets: []\n")
local tip5 = remote_tip()
local out5, err5 = helper()
local notes = 0
for _, l in ipairs(text.lines(err5)) do if l:match("note: .* skipped") then notes = notes + 1 end end
T:arm("ARM 5: a dotfile, a nested path and a wrong extension are skipped with notes by the default selection; nothing new -> skip; trunk does not move",
    out5 == "skip:fragments-to-trunk:nothing-new" and remote_tip() == tip5 and notes >= 3, "'" .. out5 .. "' notes=" .. notes)
local out5b = helper("plan/index.d/.DS_Store")
T:arm("ARM 5: the same dotfile named EXPLICITLY is refused by scope",
    out5b == "refused:fragments-to-trunk:scope:plan/index.d/.DS_Store" and remote_tip() == tip5, "explicit dotfile '" .. out5b .. "'")
rmtree(WC .. "/plan/index.d/sub"); must{ "rm", "-f", "plan/index.d/.DS_Store", "plan/index.d/wrong-extension.txt" }

-- ── ARM 6: a changed copy of a fragment already on trunk ───────────────────
local function append(path, line) write(path, (must{ "cat", path }.stdout or "") .. line) end
append(WC .. "/" .. frag, "# edited after landing\n")
local tip6 = remote_tip()
local out6 = helper(frag)
G("checkout", "-q", "--", frag)
T:arm("ARM 6: a changed copy of a landed fragment is refused (immutable) and trunk does not move",
    out6 == "refused:fragments-to-trunk:exists:" .. frag and remote_tip() == tip6, "'" .. out6 .. "'")

-- ── ARM 7: --dry-run on an UNTRACKED fragment; STAGED it rides the default ─
plan("set-field", "1-aaaa", "status", "implemented", "--host", "fixture-osx", "--reason", "implemented on osx-next, fragment not yet committed")
local frag7 = untracked_fragment()
local tip7 = remote_tip()
local out7 = helper("--dry-run")
if out7:match("^ok:fragments%-to%-trunk:dry%-run:.*:1$") then
    T:arm("ARM 7: --dry-run builds and validates the untracked fragment and pushes nothing", remote_tip() == tip7, "dry-run moved trunk")
else
    T:arm("ARM 7: --dry-run builds and validates the untracked fragment and pushes nothing", false, "dry-run '" .. out7 .. "'")
end
G("add", "--", frag7)   -- staged, NOT committed: the third state (1101-b5rc's lesson)
local out7b = helper()
local sha7 = out7b:match("^ok:fragments%-on%-trunk:(.*):1$")
if sha7 then
    local st = (git("status", "--porcelain", "--", frag7).stdout or ""):sub(1, 2)
    T:arm("ARM 7: the STAGED, uncommitted fragment reached trunk and is still staged and uncommitted here",
        o(git("diff", "--name-status", tip7, sha7)) == "A\t" .. frag7 and st == "A ", "pushed diff or local status wrong (" .. st .. ")")
else
    T:arm("ARM 7: the STAGED, uncommitted fragment reached trunk", false, "staged push '" .. out7b .. "'")
end
G("commit", "-q", "-m", "record(1-aaaa): implemented")

-- ── ARM 8: loop-status fragments ───────────────────────────────────────────
write(WC .. "/plan/loop_status.d/20200101t000000z-fixture-osx.md", "## Cycle 2020-01-01T00:00:00Z — fixture-osx\n\nfixture cycle\n")
local out8, err8 = helper()
if out8:match("^ok:fragments%-on%-trunk:.*:1$") then
    T:arm("ARM 8: a loop-status fragment rides the default selection and the hook validates it",
        has(err8, "plan-only lane: validated plan/loop_status.d/20200101t000000z-fixture-osx.md"), "loop-status fragment pushed but the hook did not name it")
else
    T:arm("ARM 8: a loop-status fragment rides the default selection", false, "'" .. out8 .. "'\n" .. tail(err8, 6))
end
local BAD = "plan/loop_status.d/20200101t000100z-bad-fixture-osx.md"
write(WC .. "/" .. BAD, "## Cycle 2020-01-01T00:01:00Z — fixture-osx\n\n## Notes\n\nnot allowed\n")
local tip8b = remote_tip()
local out8b = helper(BAD)
local out8c, err8c = helper()
T:arm("ARM 8: a loop-status fragment with a second '## ' section is refused explicitly and skipped with a note by default; trunk does not move",
    out8b == "refused:fragments-to-trunk:loop-status:" .. BAD and out8c == "skip:fragments-to-trunk:nothing-new"
        and has(err8c, "loop-status grammar") and remote_tip() == tip8b, "bad loop-status explicit='" .. out8b .. "' default='" .. out8c .. "'")
must{ "rm", "-f", BAD }
G("add", "plan/loop_status.d"); G("commit", "-q", "-m", "loop-status: fixture cycle")

-- ── ARM 9: NEGATIVE CONTROL — the platform branch's own gate still refuses ─
local otip = osx_tip()
local p9 = G("push", "-q", "origin", "osx-next")
local o9 = (p9.stdout or "") .. (p9.stderr or "")
T:arm("ARM 9 (negative control): pushing osx-next itself, which carries the ungated code, is refused by the hook and origin/osx-next does not move",
    p9.code ~= 0 and osx_tip() == otip and has(o9, "refused"), "rc=" .. tostring(p9.code) .. " osx tip moved: " .. (osx_tip() == otip and "no" or "yes"))

-- ── ARM 10: a completion EVENT without its status fragment ─────────────────
write(W .. "/summary.txt", "closed on osx-next\n")
plan("append-event", "1-aaaa", "completed", "--summary-file", W .. "/summary.txt", "--host", "fixture-osx", "--agent", AGENT)
local frag10 = untracked_fragment()
local tip10 = remote_tip()
local out10, err10 = helper(frag10)
T:arm("ARM 10: a completion event without the status fragment is refused as status-loss — trunk would offer a closed row as ready — and trunk does not move",
    out10 == "refused:fragments-to-trunk:trunk-fold:status-loss:fixture-packet-one" and remote_tip() == tip10, "'" .. out10 .. "'\n" .. tail(err10, 6))
plan("set-field", "1-aaaa", "status", "completed", "--host", "fixture-osx", "--evidence", "fixture: 0000000 PASS: fixture", "--reason", "completed on osx-next")
local out10b, err10b = helper()
if out10b:match("^ok:fragments%-on%-trunk:.*:2$") then
    reader()
    local f10 = fold(R, "1-aaaa")
    T:arm("ARM 10: with the status fragment the default push lands both and trunk folds 1-aaaa completed", f10 == "completed", "trunk folds '" .. f10 .. "' after the paired push")
else
    T:arm("ARM 10: with the status fragment the default push lands both", false, "paired push '" .. out10b .. "'\n" .. tail(err10b, 6))
end
G("add", "plan/index.d"); G("commit", "-q", "-m", "close(1-aaaa): fixture-osx")

-- ── ARM 11: the race is detected by STATE and the commit is rebuilt ────────
-- The fetch URL points at a stale MIRROR and the push URL at the real bare: the
-- first attempt's hook refuses on the moved base ("remote base … not present
-- locally", no "[rejected]" line), a wrapper syncs the mirror, the helper's
-- refetch sees the moved tip and rebuilds on it, the second attempt lands.
local MIRROR = W .. "/mirror.git"
must{ "git", "clone", "-q", "--bare", BARE, MIRROR, cwd = W }
must{ "git", "remote", "set-url", "origin", MIRROR }
must{ "git", "remote", "set-url", "--push", "origin", BARE }
local pre_move_tip = remote_tip()
-- a FRESH reader: an older clone's push would be non-fast-forward and the move would silently not happen
reader()
run{ "git", "config", "core.hooksPath", ".git/hooks", cwd = R }
append(R .. "/README.md", "moved by another host\n")
run{ "git", "-c", "user.email=t@t", "-c", "user.name=t", "add", "README.md", cwd = R }
run{ "git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "another host lands on trunk", cwd = R }
run{ "git", "push", "-q", "origin", "linux-next", cwd = R }
local moved_tip = remote_tip()
if moved_tip == pre_move_tip then T:arm("ARM 11 SETUP: trunk moved", false, "trunk did not move — the race cannot be constructed") end
run{ "rm", "-f", W .. "/synced" }
write(WC .. "/.git/hooks/pre-push", ([[
#!/bin/sh
if [ ! -f "%s/synced" ]; then
    touch "%s/synced"
    git -C "%s" fetch -q "%s" '+refs/heads/*:refs/heads/*'
fi
exec bash scripts/hooks/pre-push-local-gate.sh "$@"
]]):format(W, W, MIRROR, BARE))
must{ "chmod", "+x", WC .. "/.git/hooks/pre-push" }
plan("set-field", "2-bbbb", "status", "implemented", "--host", "fixture-osx", "--reason", "implemented on osx-next")
local out11, err11 = helper()
local sha11 = out11:match("^ok:fragments%-on%-trunk:(.*):1$")
if sha11 then
    local parent = o(git("rev-parse", sha11 .. "^"))
    T:arm("ARM 11: the first attempt was refused by the hook on the moved base, the refetch saw the move, and the rebuilt commit landed on the new tip",
        has(err11, "moved during attempt 1; rebuilding") and parent == moved_tip and remote_tip() == sha11,
        "landed but not through the race path (parent " .. parent .. " vs moved " .. moved_tip .. ")")
else
    T:arm("ARM 11: the race path lands", false, "'" .. out11 .. "'\n" .. tail(err11, 8))
end
must{ "git", "remote", "set-url", "origin", BARE }
if not run{ "git", "remote", "set-url", "--delete", "--push", "origin", BARE }.ok then run{ "git", "remote", "set-url", "--push", "origin", BARE } end
write(WC .. "/.git/hooks/pre-push", HOOK)
G("add", "plan/index.d"); G("commit", "-q", "-m", "record(2-bbbb): implemented")

-- ── ARM P: a pending capability row (2509-qibr) ───────────────────────────
local cap = "plan/index.d/20260101t000000z-capabilities-newhost.yaml"
write(WC .. "/" .. cap, "capabilities:\n  - ts: \"2026-01-01T00:00:00Z\"\n    host: newhost\n    locus: bare-metal\n"
    .. "    document:\n      host: {host_id: newhost, host_kind: linux}\n")
local op1, ep1 = helper(cap)
T:arm("ARM P: a new host's capability row reaches trunk", op1:match("^ok:fragments%-on%-trunk:.*:1$") ~= nil, "'" .. op1 .. "'\n" .. tail(ep1, 8))
G("add", cap); G("commit", "-q", "-m", "capabilities: newhost")
plan("set-field", "1-aaaa", "progress_summary", "after the pending row", "--host", "fixture-osx", "--reason", "pending fixture")
local fp2 = untracked_fragment()
local op2, ep2 = helper(fp2)
T:arm("ARM P: an unrelated fragment is pushed while that row is pending", fp2 ~= "" and op2:match("^ok:fragments%-on%-trunk:.*:1$") ~= nil, "'" .. op2 .. "'\n" .. tail(ep2, 8))
must{ "rm", "-f", WC .. "/" .. fp2 } -- pushed; a later arm looks for the untracked one it wrote

-- ── ARM 11b: THE REAL LEDGER'S REGIME ─────────────────────────────────────
-- The scratch ledgers have no plan/archive; the real one resolves live rows'
-- depends_on edges INTO archived packets, and a fold built without the archive
-- refused every relay from every host (macbookair, 2026-09-14). Materialise
-- trunk's fold the way the helper does and require check to pass.
local base_ref = o(run{ "git", "rev-parse", "--verify", "--quiet", "refs/remotes/origin/linux-next", cwd = ROOT })
if base_ref == "" then base_ref = o(run{ "git", "rev-parse", "HEAD", cwd = ROOT }) end
local RF = W .. "/realfold"
rmtree(RF); must{ "mkdir", "-p", RF .. "/plan" }
write(RF .. "/plan/index.yaml", run{ "git", "show", base_ref .. ":plan/index.yaml", cwd = ROOT }.stdout or "")
for _, d in ipairs{ "plan/index.d", "plan/archive" } do
    if o(run{ "git", "ls-tree", "-d", base_ref, d, cwd = ROOT }) ~= "" then
        run{ "git", "archive", "-o", W .. "/fold.tar", base_ref, d, cwd = ROOT }
        must{ "tar", "-x", "-f", "fold.tar", "-C", "realfold", cwd = W } -- relative: GNU tar reads C:/x as a host
    end
end
if run{ "git", "cat-file", "-e", base_ref .. ":plan/schema.yaml", cwd = ROOT }.ok then
    write(RF .. "/plan/schema.yaml", run{ "git", "show", base_ref .. ":plan/schema.yaml", cwd = ROOT }.stdout or "")
end
local short = o(run{ "git", "rev-parse", "--short", base_ref, cwd = ROOT })
local chk = check_line({ PLAN, "--index", RF .. "/plan/index.yaml", "check", "--strict-fragments" }, ROOT)
T:arm("ARM 11b (real ledger): the trunk fold the helper builds from " .. short .. " — index.yaml + index.d + archive — passes check ('" .. (chk:match("^%S+") or "") .. "…')",
    chk:match("^ok:") ~= nil, "the trunk fold the helper builds fails check — every relay would be refused: " .. chk)
-- control: without the archive it must fail, or the arm proves nothing about the archive
if run{ "test", "-d", RF .. "/plan/archive" }.ok then
    rmtree(RF .. "/plan/archive")
    local chk2 = check_line({ PLAN, "--index", RF .. "/plan/index.yaml", "check", "--strict-fragments" }, ROOT)
    if chk2:match("^ok:") then
        out.line("note: ARM 11b control: this ledger has no live edge into its archive, so the archive is not load-bearing here (the arm above still holds)")
    else
        T:arm("ARM 11b control: the same fold without the archive fails check ('" .. chk2:sub(1, 60) .. "…') — the archive is load-bearing and the helper must carry it", true, "")
    end
end

-- ── ARMS I1-I4: issue files (2536-fgis) ────────────────────────────────────
must{ "mkdir", "-p", "plan/issues/research", "plan/issues/other" }
local function naming(field, value)
    plan("set-field", "1-aaaa", field, value, "--host", "fixture-osx", "--reason", "issue fixture")
    return untracked_fragment()
end
local function files_of(sha) return o(git("diff", "--name-status", sha .. "^", sha)):gsub("\t", " "):gsub("\r?\n", "; ") end
local NEW, SUB = "plan/issues/finding-2026-01-01.md", "plan/issues/research/why-2026-01-01.md"
write(WC .. "/" .. NEW, "# A finding\n\nWhat was seen.\n")
write(WC .. "/" .. SUB, "# Why\n\nThe cause.\n")
write(WC .. "/plan/issues/unnamed-2026-01-01.md", "# Unnamed\n")
local fi1 = naming("next_action", "Read " .. NEW .. ", then " .. SUB .. ".")
local oi1, ei1 = helper(fi1)
local si1 = oi1:match("^ok:fragments%-on%-trunk:(.*):3$") or ""
T:arm("ARM I1: a fragment and the new issue files it names reach trunk in one commit",
    si1 ~= "" and remote_tip() == si1 and files_of(si1) == "A " .. fi1 .. "; A " .. NEW .. "; A " .. SUB,
    "'" .. oi1 .. "' files=[" .. (si1 ~= "" and files_of(si1) or "") .. "]\n" .. tail(ei1, 8))
must{ "rm", "-f", WC .. "/" .. fi1 }

local tipi = remote_tip()
local oi2 = helper("plan/issues/unnamed-2026-01-01.md")
T:arm("ARM I2: an issue file no carried fragment names is refused and nothing is pushed",
    oi2 == "refused:fragments-to-trunk:unnamed-issue:plan/issues/unnamed-2026-01-01.md" and remote_tip() == tipi, "'" .. oi2 .. "'")

write(WC .. "/" .. NEW, "# A finding\n\nRewritten.\n")
local fi3 = naming("context", "See " .. NEW .. " again.")
local oi3 = helper(fi3, NEW)
T:arm("ARM I3: an edit to an issue file trunk has is refused", oi3 == "refused:fragments-to-trunk:exists:" .. NEW and remote_tip() == tipi, "'" .. oi3 .. "'")
local oi3b, ei3b = helper(fi3)
local si3 = oi3b:match("^ok:fragments%-on%-trunk:(.*):1$") or ""
T:arm("ARM I3: a fragment naming it goes alone, and the run says the edit stayed behind",
    si3 ~= "" and files_of(si3) == "A " .. fi3 and has(ei3b, "'" .. NEW .. "' differs from"), "'" .. oi3b .. "'\n" .. tail(ei3b, 8))
must{ "rm", "-f", WC .. "/" .. fi3 }

tipi = remote_tip()
local bad4 = ""
for _, f in ipairs{ "plan/issues/README.md", "plan/issues/other/x.md", "plan/issues/research/a/b.md" } do
    local oi4 = helper(f)
    if oi4 ~= "refused:fragments-to-trunk:scope:" .. f then bad4 = bad4 .. " " .. oi4 end
end
T:arm("ARM I4: README, an unknown directory and a nested path are refused", bad4 == "" and remote_tip() == tipi, bad4)
must{ "find", WC .. "/plan/issues", "-delete" }

-- ── ARM 12: usage ──────────────────────────────────────────────────────────
local tip12 = remote_tip()
local out12, _, rc12 = helper("--bogus")
T:arm("ARM 12: an unknown flag is refused with exit 2 and pushes nothing",
    rc12 == 2 and out12 == "refused:fragments-to-trunk:usage:--bogus" and remote_tip() == tip12, "rc=" .. tostring(rc12) .. " '" .. out12 .. "'")

-- ── ARMS 13-14: push-row over the real lane and hook ───────────────────────
if not has("\n" .. (run{ PLAN, "capabilities" }.stdout or ""), "\npush-row") then
    out.line("skip: ARMS 13-14: this tillandsias-plan has no push-row (built before 2525-prow)")
else
    local orphan = "plan/index.d/20260101t000000z-9-zzzz-orphan-fixture.yaml"
    write(WC .. "/" .. orphan, "events:\n  - packet_id: no-such-packet\n    event:\n      type: note\n"
        .. "      ts: \"2026-01-01T00:00:00Z\"\n      host: fixture-osx\n      summary: an event on a row trunk never saw\n")
    local tip13 = remote_tip()
    local r13 = run{ PLAN, "push-row", orphan }
    T:arm("ARM 13: a row the lane refuses is kept, rc 1, and nothing is pushed",
        r13.code == 1 and has(last(r13.stdout), "refused:push-row:refused:fragments-to-trunk:trunk-fold")
            and run{ "test", "-f", WC .. "/" .. orphan }.ok and remote_tip() == tip13,
        "rc=" .. tostring(r13.code) .. " " .. (r13.stdout or ""))
    must{ "rm", "-f", WC .. "/" .. orphan }
    plan("set-field", "1-aaaa", "priority", "p1", "--host", "fixture-osx", "--reason", "push-row fixture")
    local row = untracked_fragment()
    local r14 = run{ PLAN, "push-row", row }
    git("fetch", "-q", "origin")
    local blob14 = o(git("rev-parse", "origin/linux-next:" .. row))
    T:arm("ARM 14: a row that lands is on trunk and its untracked copy is gone",
        row ~= "" and r14.code == 0 and last(r14.stdout) == "ok:push-row:" .. blob14 and not run{ "test", "-e", WC .. "/" .. row }.ok,
        "row=" .. row .. " rc=" .. tostring(r14.code) .. " " .. (r14.stdout or "") .. "\n" .. tail(r14.stderr, 8))
end

local total = T.passed + #T.failed
if #T.failed == 0 then
    out.line(("PASS: claims-fleet-visible %d/%d (1153-j2nm)"):format(T.passed, total))
else
    out.line(("FAIL: claims-fleet-visible %d/%d (1153-j2nm)"):format(T.passed, total))
end
T:finish()
