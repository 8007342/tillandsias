#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:874-w2gc, order:1148-3439, order:2789-536n
-- @env PATH HOME TMPDIR HOSTNAME TILLANDSIAS_WORKSTATION
--
-- test-salvage-net.lua — pin the salvage net END TO END: push, round-trip,
-- same-day collision, deletion protection, exemption ordering, the sweep that
-- makes rescued work visible, an unreachable origin, usage refusals, unpushed
-- commits, and an unstageable path. Ported from scripts/test-salvage-net.sh
-- (retired, 2789-536n); every scenario and every assertion is carried over,
-- and the incident history that justifies each one lives beside it below.
--
-- The incident chain this pins: 872-c9nd (four hours of work deleted with a
-- fresh clone while three cycles wrote prose about it), 874-s8vf (the net's
-- first push was refused by a guard that ran before the exemption), 874-w2gc
-- (a rescue nobody consumes is prose-with-extra-steps; a deletion nobody
-- questions is the original incident with extra steps), and 1146-8j7i (a clean
-- tree with an unpushed commit answered ok:salvage-not-needed and preserved
-- nothing; a dangling symlink the substrate could not stage failed the WHOLE
-- salvage instead of just that one path).
--
-- Hermetic: every scenario runs against scratch repos and a local bare
-- "origin"; the real checkout is never touched. Children get an explicit env
-- (PATH, HOME, TMPDIR, the host-identity variables the salvage script reads),
-- never the caller's whole environment.
--
-- Usage: tillandsias-plan script run scripts/lua/test-salvage-net.lua [-- <scenario>]
--   scenario: roundtrip|collision|deletion|ordering|sweep|unreachable-origin|
--             usage|unpushed|symlink|no-prompt   (default: all)
-- Verdict: ok:salvage-net-fixture:all | violation:salvage-net-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("salvage-net-fixture")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local PLAN = fixture.plan_binary()
local PATH0 = env.get("PATH") or "/usr/bin:/bin"

local SALVAGE = ROOT .. "/scripts/salvage-dirty-worktree.sh"
local SWEEP = ROOT .. "/scripts/lua/sweep-salvage-refs.lua"
local CHECKER = ROOT .. "/scripts/lua/check-salvage-refs-ledger.lua"
local HOOK = ROOT .. "/scripts/hooks/pre-push-local-gate.sh"
for _, p in ipairs({ SALVAGE, SWEEP, CHECKER, HOOK }) do
    if not fs.exists(p:sub(#ROOT + 2)) then T:refuse("required fixture input missing: " .. p) end
end

local ONLY = (arg or {})[1]
if ONLY == nil or ONLY == "" then ONLY = "all" end
local function want(s) return ONLY == "all" or ONLY == s end

local ZEROS = string.rep("0", 40)
local FAKESHA = string.rep("1", 40)
local IDENT = { "-c", "user.email=t@t", "-c", "user.name=t" }

local function base_env(extra)
    local e = { PATH = PATH0, HOME = env.get("HOME"), TMPDIR = env.get("TMPDIR"),
        HOSTNAME = env.get("HOSTNAME"), TILLANDSIAS_WORKSTATION = env.get("TILLANDSIAS_WORKSTATION") }
    for k, v in pairs(extra or {}) do e[k] = v end
    return e
end
local function run(argv, o)
    o = o or {}
    return proc.run({ argv = argv, cwd = o.cwd, env = o.env or base_env(), stdin = o.stdin,
        timeout_ms = o.timeout_ms or 120000 })
end
local function out_of(r) return r.stdout or "" end
local function last_line(s)
    local last = ""
    for l in (s or ""):gmatch("[^\n]+") do last = l end
    return last
end
local function lines(s)
    local t = {}
    for l in (s or ""):gmatch("[^\n]+") do t[#t + 1] = l end
    return t
end
local function has_line(s, want_line)
    for _, l in ipairs(lines(s)) do if l == want_line then return true end end
    return false
end
local function git(dir, ...) return run({ "git", "-C", dir, ... }) end
local function trim(s) return text.trim(s or "") end

-- A scratch work repo whose `origin` is a local bare — the salvage script's
-- whole remote surface.
local function mk_fixture(tag)
    local D = T:scratch(tag)
    git(D.abs, "init", "-q", "--bare", D.abs .. "/origin.git")
    run({ "git", "init", "-q", "-b", "main", D.abs .. "/work" })
    local W = D.abs .. "/work"
    git(W, "remote", "add", "origin", D.abs .. "/origin.git")
    fs.write(D.rel .. "/work/tracked.txt", "base\n")
    git(W, "add", "tracked.txt")
    run({ "git", "-C", W, IDENT[1], IDENT[2], IDENT[3], IDENT[4], "commit", "-q", "-m", "seed" })
    git(W, "push", "-q", "origin", "main")
    return D
end
local function salvage(D, slug, extra)
    local argv = { SH, SALVAGE }
    if slug ~= nil then argv[3] = slug end
    return run(argv, { env = base_env(extra and extra or { TILLANDSIAS_SALVAGE_ROOT = D.abs .. "/work" }) })
end
local function salvage_at(D, slug)
    return salvage(D, slug, { TILLANDSIAS_SALVAGE_ROOT = D.abs .. "/work" })
end
-- "<prefix><ref>:<sha>" -> ref, sha
local function ref_sha(verdict, prefix)
    local rest = verdict:sub(#prefix + 1)
    local ref, sha = rest:match("^(.*):([^:]*)$")
    return ref or "", sha or ""
end
local function hook(dir, refline, extra)
    return run({ SH, HOOK, "origin", "file:///dev/null" }, { cwd = dir, stdin = refline .. "\n", env = base_env(extra) })
end
local function count_salvage_refs(D)
    return #lines(out_of(git(D.abs .. "/origin.git", "for-each-ref", "--format=%(refname)", "refs/heads/salvage/")))
end
local function porcelain(dir)
    return out_of(git(dir, "status", "--porcelain=v1", "--untracked-files=all"))
end

-- ── 1. round-trip: dirty content survives push and comes back intact ─────────
if want("roundtrip") then
    local D = mk_fixture("roundtrip")
    fs.write(D.rel .. "/work/tracked.txt", "edited\n")
    fs.write(D.rel .. "/work/untracked.txt", "brand-new\n")
    local v = last_line(out_of(salvage_at(D, "fixture-slug")))
    T:arm("salvage push lands with the documented grammar",
        v:match("^ok:salvaged:refs/heads/salvage/[^/]+/.*%-fixture%-slug:") ~= nil, v)
    local _, sha = ref_sha(v, "ok:salvaged:")
    -- The worktree and the REAL index must be untouched by the salvage.
    local dirt = lines(porcelain(D.abs .. "/work")); table.sort(dirt)
    local joined = table.concat(dirt, "|") .. "|"
    T:arm("salvage mutated neither worktree nor index", joined == " M tracked.txt|?? untracked.txt|", joined)
    -- Round-trip: a third party fetches the ref and reads the exact dirt back.
    local R = D.abs .. "/reader"
    run({ "git", "init", "-q", "-b", "main", R })
    git(R, "remote", "add", "origin", D.abs .. "/origin.git")
    git(R, "fetch", "-q", "origin", "+refs/heads/salvage/*:refs/salvage/*")
    local gt = trim(out_of(git(R, "show", sha .. ":tracked.txt")))
    local gu = trim(out_of(git(R, "show", sha .. ":untracked.txt")))
    T:arm("round-trip: modified AND untracked content both recovered byte-exact",
        gt == "edited" and gu == "brand-new", "tracked=" .. gt .. " untracked=" .. gu)
end

-- ── 2. same-day collision: two salvages, same host, same day, BOTH land ──────
if want("collision") then
    local D = mk_fixture("collision")
    fs.write(D.rel .. "/work/tracked.txt", "first\n")
    local o1 = last_line(out_of(salvage_at(D, "twice")))
    fs.write(D.rel .. "/work/tracked.txt", "second\n")
    local o2 = last_line(out_of(salvage_at(D, "twice")))
    T:arm("second same-day salvage lands instead of dying non-fast-forward", o2:match("^ok:salvaged:") ~= nil, o2)
    local n = count_salvage_refs(D)
    T:arm("both same-day refs exist on the remote (exit criterion 2)", n == 2, "found " .. n)
    local r1 = ref_sha(o1, "ok:salvaged:")
    local r2 = ref_sha(o2, "ok:salvaged:")
    T:arm("collision resolved by name, not by overwrite", r1 ~= r2, "both used " .. r1)
end

-- ── 3. deletion protection: the exemption no longer waves deletions through ──
if want("deletion") then
    local D = T:scratch("deletion")
    run({ "git", "init", "-q", "-b", "main", D.abs .. "/repo" })
    local REPO = D.abs .. "/repo"
    local REFLINE = "(delete) " .. ZEROS .. " refs/heads/salvage/host/20260101-x " .. FAKESHA
    local r = hook(REPO, REFLINE)
    T:arm("deleting a salvage ref is refused, naming the decision",
        r.code ~= 0 and (r.stderr or ""):find("874-w2gc", 1, true) ~= nil,
        "rc=" .. tostring(r.code) .. " err=" .. (lines(r.stderr)[1] or ""))
    r = hook(REPO, REFLINE, { TILLANDSIAS_SALVAGE_DELETE_OK = "1" })
    T:arm("the explicit override still permits a conscious deletion", r.code == 0, "rc=" .. tostring(r.code))
    -- NEGATIVE CONTROL: a normal salvage UPDATE (non-zero local sha) must stay
    -- exempt — protection that also blocks rescues would resurrect 874-s8vf.
    r = hook(REPO, "refs/heads/x " .. FAKESHA .. " refs/heads/salvage/host/20260101-x " .. ZEROS)
    T:arm("a rescue push is still exempt (protection blocks only deletion)", r.code == 0, "rc=" .. tostring(r.code))
end

-- ── 4. exemption ordering: salvage escapes a worktree-state guard that would
--       refuse it (exit criterion 4 — goes red if the exemption is reordered) ─
if want("ordering") then
    local D = T:scratch("ordering")
    fs.mkdir(D.rel .. "/repo/scripts"); fs.mkdir(D.rel .. "/repo/cheatsheets")
    local REPO = D.abs .. "/repo"
    run({ "git", "init", "-q", "-b", "main", REPO })
    fs.write(D.rel .. "/repo/scripts/stage-image-cheatsheets.sh", fs.read("scripts/stage-image-cheatsheets.sh"))
    run({ "chmod", "+x", REPO .. "/scripts/stage-image-cheatsheets.sh" })
    fs.write(D.rel .. "/repo/cheatsheets/fixture.md", "stray\n")
    -- COUNTERFACTUAL FIRST: prove this fixture's tree DOES make the cheatsheet
    -- guard refuse a normal push — otherwise a pass below proves nothing.
    local r = hook(REPO, "refs/heads/main " .. FAKESHA .. " refs/heads/main " .. ZEROS)
    T:arm("counterfactual: the cheatsheet guard refuses a NORMAL push from this tree",
        r.code ~= 0 and (r.stderr or ""):lower():find("cheatsheet", 1, true) ~= nil,
        "rc=" .. tostring(r.code) .. " — ordering test has no teeth")
    -- THE PIN: the same tree, salvage-only refs — must exit 0, which is only
    -- possible if the exemption runs BEFORE the guard that just refused.
    r = hook(REPO, "refs/heads/x " .. FAKESHA .. " refs/heads/salvage/host/20260101-x " .. ZEROS)
    T:arm("salvage-only push exits 0 from the same tree — exemption is the first decision", r.code == 0,
        "rc=" .. tostring(r.code) .. ": the exemption is no longer the hook's first decision")
end

-- ── 5. sweep: unseen refs become standing per-host ledger lines exactly once
--       (874-w2gc's consumer contract); 1148-3439 re-pointed it at
--       plan/salvage-refs.d/<host>.md (never archived, no plan binary needed),
--       because --apply used to file through tillandsias-plan onto packet
--       874-s8vf, which the ledger refuses events on once archived — apply
--       filed NOTHING from that point on while report mode kept counting fine.
if want("sweep") then
    local D = mk_fixture("sweep")
    -- Two salvages from the SAME work tree: an ancestry "on:" case and a "none" case.
    fs.write(D.rel .. "/work/tracked.txt", "merged-dirt\n")
    local om = last_line(out_of(salvage_at(D, "ledger-merged")))
    local ref_merged, sha_merged = ref_sha(om, "ok:salvaged:")
    fs.write(D.rel .. "/work/tracked.txt", "orphan-dirt\n")
    local oo = last_line(out_of(salvage_at(D, "ledger-orphan")))
    local ref_orphan, sha_orphan = ref_sha(oo, "ok:salvaged:")
    -- The fixture's OWN origin gets a linux-next containing sha_merged; sha_orphan
    -- is on no branch, so it must read "none".
    git(D.abs .. "/origin.git", "branch", "linux-next", sha_merged)

    -- Sweep root: its own throwaway repo whose "origin" IS the bare remote above.
    local RT = D.abs .. "/root"
    run({ "git", "init", "-q", "-b", "main", RT })
    git(RT, "remote", "add", "origin", D.abs .. "/origin.git")
    git(RT, "fetch", "-q", "origin")
    fs.mkdir(D.rel .. "/state")
    fs.write(D.rel .. "/state/overlap-refusals.jsonl", '{"r":1}\n{"r":2}\n{"r":3}\n')
    local function sweep(script, ...)
        local argv = { PLAN, "script", "run", script, "--" }
        for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
        return run(argv, { cwd = ROOT, env = base_env({ TILLANDSIAS_SALVAGE_ROOT = RT,
            TILLANDSIAS_CYCLE_STATE_DIR = D.abs .. "/state" }) })
    end
    local function checker()
        return run({ PLAN, "script", "run", CHECKER }, { cwd = ROOT, env = base_env({ TILLANDSIAS_SALVAGE_ROOT = RT }) })
    end

    local v = last_line(out_of(sweep(SWEEP)))
    T:arm("report mode counts without writing", v == "ok:salvage-sweep:refs=2:new=2:filed=0:refusals-new=3", v)
    local LD = D.rel .. "/root/plan/salvage-refs.d"
    local listed = fs.exists(LD) and (fs.list(LD) or {}) or {}
    T:arm("report mode never touched the salvage-refs ledger", #listed == 0, "wrote " .. #listed .. " file(s)")

    v = last_line(out_of(sweep(SWEEP, "--apply")))
    T:arm("apply mode files both unseen refs (exit criterion 1)", v == "ok:salvage-sweep:refs=2:new=2:filed=2:refusals-new=3", v)

    local ledger = nil
    listed = fs.exists(LD) and (fs.list(LD) or {}) or {}
    table.sort(listed)
    for _, n in ipairs(listed) do if n:match("%.md$") then ledger = LD .. "/" .. n; break end end
    T:arm("apply mode created a per-host plan/salvage-refs.d/<host>.md file", ledger ~= nil, "none created")
    local body = ledger and fs.read(ledger) or ""
    local function line_with(needle)
        for _, l in ipairs(lines(body)) do if needle ~= "" and l:find(needle, 1, true) then return l end end
        return ""
    end
    local lm, lo = line_with(ref_merged), line_with(ref_orphan)
    T:arm("the ref merged into linux-next gets ancestry verdict on:linux-next", lm:find("| on:linux-next |", 1, true) ~= nil, lm)
    T:arm("the ref on no branch gets ancestry verdict none", lo:find("| none |", 1, true) ~= nil, lo)
    local GRAMMAR = "^| %d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ | [^|]+ | " .. string.rep("[0-9a-f]", 40)
        .. " | on:linux%-next | [0-9%-]+ |$"
    T:arm("the ledger line matches the five-field grammar", lm:match(GRAMMAR) ~= nil, lm)

    v = last_line(out_of(sweep(SWEEP, "--apply")))
    T:arm("second sweep is idempotent; refusal cursor advanced", v == "ok:salvage-sweep:refs=2:new=0:filed=0:refusals-new=0", v)

    -- MUTANT: a sweep that never consults the ledger (every ref "unseen") must
    -- fail the idempotence check above, or that check has no teeth.
    local src = fs.read("scripts/lua/sweep-salvage-refs.lua")
    local needle = 'if not ok(run{ "grep", "-rqF", "--", ref, LEDGER_DIR }) then'
    local s, e = src:find(needle, 1, true)
    if not s then
        T:arm("MUTANT applies", false, "the seen-check line moved; update the needle")
    else
        local mpath = D.rel .. "/sweep-mutant.lua"
        fs.write(mpath, src:sub(1, s - 1) .. "if true then" .. src:sub(e + 1))
        local mv = last_line(out_of(sweep(D.abs .. "/sweep-mutant.lua")))
        T:arm("MUTANT: a sweep ignoring the ledger fails the idempotence check",
            mv:match("^ok:salvage%-sweep:refs=2:new=0:") == nil, mv)
    end

    local g = checker()
    local go = trim(out_of(g))
    T:arm("check-salvage-refs-ledger.lua passes on the produced file",
        go:match("^ok:salvage%-refs%-ledger:") ~= nil and g.code == 0, "rc=" .. tostring(g.code) .. " " .. go)
    -- NEGATIVE CONTROL: a line missing its ancestry field (four, not five) is refused.
    if ledger then
        fs.write(ledger, body .. "| 2026-01-01T00:00:00Z | refs/heads/salvage/x/y | " .. sha_orphan .. " | 0 |\n")
    end
    g = checker()
    go = trim(out_of(g))
    T:arm("check-salvage-refs-ledger.lua refuses a four-field line",
        go:match("^violation:salvage%-refs%-ledger:") ~= nil and g.code ~= 0, "rc=" .. tostring(g.code) .. " " .. go)
end

-- ── 6. UNREACHABLE ORIGIN: the copy must still exist locally (1103-i7xq) ────
-- Every arm above gives the script a working bare origin, so the push always
-- succeeds and the push-failure path was never executed: a failed push left NO
-- COPY. The hosts most likely to strand work are the ones that cannot push
-- (macbookneo credential-blocked a full day, 1025-a896; esmeraldinha 401).
if want("unreachable-origin") then
    local D = mk_fixture("unreachable")
    local W = D.abs .. "/work"
    git(W, "remote", "set-url", "origin", D.abs .. "/does-not-exist.git")
    fs.write(D.rel .. "/work/tracked.txt", "edited\n")
    fs.write(D.rel .. "/work/untracked.txt", "precious\n")
    local function snapshot()
        local names = {}
        for _, n in ipairs(lines(out_of(run({ "find", ".", "-path", "./.git", "-prune", "-o", "-type", "f", "-print" }, { cwd = W })))) do
            names[#names + 1] = n
        end
        table.sort(names)
        local parts = {}
        for _, n in ipairs(names) do parts[#parts + 1] = n .. "\0" .. (fs.read(D.rel .. "/work/" .. n:gsub("^%./", "")) or "<unreadable>") end
        return table.concat(parts, "\0\0")
    end
    local before = snapshot()
    local r = salvage_at(D, "unreachable")
    local v = last_line(out_of(r))
    local after = snapshot()
    T:arm("an unreachable origin still salvages, with a distinct verdict",
        v:match("^ok:salvaged%-local:refs/heads/salvage/[^/]+/.*%-unreachable:") ~= nil, v)
    -- EXIT 0 IS PART OF THE FIX: a local copy is a real copy.
    T:arm("a local-only salvage exits 0", r.code == 0, "exited " .. tostring(r.code))
    -- THE CONTENT IS THE POINT, not the ref.
    local ref = ref_sha(v, "ok:salvaged-local:")
    T:arm("the untracked file is inside the local salvage commit",
        has_line(out_of(git(W, "ls-tree", "-r", "--name-only", ref)), "untracked.txt"), "absent from " .. ref)
    -- NEGATIVE CONTROL: recovering from a push failure must not touch the worktree.
    T:arm("the worktree is byte-identical after a failed-push salvage", before == after, "the failed-push path MUTATED the worktree")
end

-- ── 7a. usage: a probe for usage must never mint a ref ──────────────────────
-- 2026-09-14: sixteen salvage/<host>/<date>---help refs in a day. Leading-dash
-- and bad slugs refuse with exit 2 and the origin's ref count is unchanged; an
-- empty argument keeps the documented default and still salvages. Stderr is
-- CAPTURED and reported on failure (1354-dw8x): an arm that discards it cannot
-- see a corrected diagnosis, which makes every later fix unfalsifiable.
if want("usage") then
    local D = mk_fixture("usage")
    fs.write(D.rel .. "/work/tracked.txt", "edited\n")
    local before = count_salvage_refs(D)
    for _, a in ipairs({ "--help", "-h", "-x", "--anything" }) do
        local r = salvage_at(D, a)
        local v = last_line(out_of(r))
        T:arm("'" .. a .. "' is refused as usage (exit 2), not taken as a slug",
            v:match("^refused:salvage:usage:") ~= nil and r.code == 2, "rc=" .. tostring(r.code) .. " " .. v)
    end
    local vb = last_line(out_of(salvage_at(D, "bad slug!")))
    T:arm("a slug with illegal characters is refused", vb:match("^refused:salvage:bad%-slug:") ~= nil, vb)
    local after = count_salvage_refs(D)
    T:arm("no salvage ref was minted by any refused argument", before == after, "before=" .. before .. " after=" .. after)
    local r = salvage(D, nil)
    local v = last_line(out_of(r))
    T:arm("an empty argument keeps the documented default slug and salvages",
        v:match("^ok:salvaged:refs/heads/salvage/[^/]+/.*%-dirty%-start:") ~= nil,
        "'" .. v .. "' (rc=" .. tostring(r.code) .. "); stderr: " .. (r.stderr or ""):gsub("\n", " "):sub(1, 300))
end

-- ── 7b. unpushed: a clean tree is not a SAFE tree (1146-8j7i) ───────────────
-- MEASURED (yolanda, 2026-09-13): a finished commit sat only on the host on a
-- tree with nothing dirty; pre-fix the script answered ok:salvage-not-needed.
if want("unpushed") then
    local D = mk_fixture("unpushed")
    local W = D.abs .. "/work"
    -- NEGATIVE CONTROL FIRST: clean AND on origin is still not-needed.
    local o0 = last_line(out_of(salvage_at(D, "negctrl")))
    T:arm("NEGATIVE CONTROL: clean tree, HEAD on origin, still ok:salvage-not-needed", o0 == "ok:salvage-not-needed", o0)
    -- THE PIN: one more commit, made locally, never pushed.
    fs.write(D.rel .. "/work/tracked.txt", "base\nmore\n")
    git(W, "add", "tracked.txt")
    run({ "git", "-C", W, IDENT[1], IDENT[2], IDENT[3], IDENT[4], "commit", "-q", "-m", "finished, unpushed" })
    local head = trim(out_of(git(W, "rev-parse", "HEAD")))
    local v = last_line(out_of(salvage_at(D, "unpushed-slug")))
    T:arm("unpushed HEAD is pushed to the salvage ref with the documented grammar",
        v:match("^ok:salvaged%-commits:refs/heads/salvage/[^/]+/.*%-unpushed%-slug:") ~= nil, v)
    local ref, sha = ref_sha(v, "ok:salvaged-commits:")
    T:arm("the salvaged sha IS the unpushed HEAD, not some other commit", sha == head, sha .. " vs " .. head)
    -- Asked of the bare origin directly: is-ancestor of itself is true iff
    -- the object and the ref both landed there.
    local O = D.abs .. "/origin.git"
    T:arm("the unpushed commit reached the bare origin at its salvage ref",
        git(O, "cat-file", "-e", sha).code == 0 and git(O, "merge-base", "--is-ancestor", sha, ref).code == 0, ref)
    local dirt = porcelain(W)
    T:arm("commits-only salvage left the worktree clean", trim(dirt) == "", dirt)
end

-- ── 8. symlink: one unstageable path is SKIPPED, never fatal (1146-8j7i) ────
-- MEASURED (yolanda, 2026-09-13, Git for Windows): a dangling symlink made
-- `git add -A` fail for the WHOLE tree. Linux CAN stage one (the counterfactual
-- below), so the fixture drives the real skip branch through
-- TILLANDSIAS_SALVAGE_UNSTAGEABLE_GLOB, a seam the script consults only when a
-- caller sets it. A substrate that cannot even CREATE a dangling symlink (Git
-- for Windows copies the target) is a loud skip, never four misattributed reds
-- (1186-w3ph).
if want("symlink") then
    local D = mk_fixture("symlink")
    local W = D.abs .. "/work"
    fs.write(D.rel .. "/work/tracked.txt", "edited\n")
    run({ "ln", "-s", "/nonexistent/target", "dangling" }, { cwd = W })
    if run({ "test", "-L", W .. "/dangling" }).code ~= 0 then
        out.line("skip:salvage-net:symlink:substrate-cannot-create-a-dangling-symlink")
        out.line("  `ln -s /nonexistent/target` failed here, so the unstageable-path scenario has no")
        out.line("  subject. This is the substrate refusing to pose the question, not salvage")
        out.line("  answering it wrongly (1186-w3ph).")
    else
        -- COUNTERFACTUAL FIRST: this filesystem stages the dangling symlink unaided.
        local rc = git(W, "add", "-A", "--", "dangling").code
        git(W, "reset", "-q", "--", "dangling")
        T:arm("counterfactual: this filesystem CAN stage the dangling symlink unaided", rc == 0,
            "not stageable here — the skip test has no teeth")
        local r = salvage(D, "symlink-slug", { TILLANDSIAS_SALVAGE_ROOT = W, TILLANDSIAS_SALVAGE_UNSTAGEABLE_GLOB = "dangling" })
        local o = out_of(r)
        local v = last_line(o)
        T:arm("salvage still lands with one path skipped",
            v:match("^ok:salvaged:refs/heads/salvage/[^/]+/.*%-symlink%-slug:") ~= nil, v)
        T:arm("the unstageable path is named on stdout", has_line(o, "skip:salvage:unstageable:dangling"), o)
        local _, sha = ref_sha(v, "ok:salvaged:")
        local gt = trim(out_of(git(W, "show", sha .. ":tracked.txt")))
        T:arm("the ordinary modified file IS on the salvage ref despite the skip", gt == "edited", "got=" .. gt)
        T:arm("the skipped path is absent from the salvage tree",
            not has_line(out_of(git(W, "ls-tree", "-r", "--name-only", sha)), "dangling"), "staged anyway")
        -- By membership, not a sorted join (glibc collation is locale-fragile here).
        local dirt = porcelain(W)
        local dl = lines(dirt)
        T:arm("the skip path left the worktree and real index untouched",
            #dl == 2 and has_line(dirt, " M tracked.txt") and has_line(dirt, "?? dangling"), dirt)
    end
end

-- ── 10. no prompt: a host whose git cannot sign in gets an answer, not a hang ──
-- 1184-jqqg. The hook stands where git would ask for a user name: it records what the
-- push was told about asking, and refuses the way GitHub's refusal reads.
if want("no-prompt") then
    local D = mk_fixture("no-prompt")
    local W, hook_file = D.abs .. "/work", D.rel .. "/work/.git/hooks/pre-push"
    fs.mkdir(D.rel .. "/work/.git/hooks")
    fs.write(hook_file, "#!/bin/sh\nprintf '%s %s\\n' \"$GIT_TERMINAL_PROMPT\" \"$GCM_INTERACTIVE\" > .git/asked\n"
        .. "echo 'fatal: could not read Username' >&2\nexit 1\n")
    T:must{ "chmod", "+x", W .. "/.git/hooks/pre-push" }
    -- proc.run sets GIT_TERMINAL_PROMPT=0 itself; an operator's shell does not.
    local shell = { TILLANDSIAS_SALVAGE_ROOT = W, GIT_TERMINAL_PROMPT = "1", GCM_INTERACTIVE = "auto" }
    local function check(name, slug)
        local r = salvage(D, slug, shell)
        local v, asked = last_line(out_of(r)), trim(fs.read(D.rel .. "/work/.git/asked") or "")
        T:arm("no-prompt: " .. name .. " is pushed with every prompt off", asked == "0 never", asked)
        T:arm("no-prompt: " .. name .. " is saved locally and the cause is named",
            r.code == 0 and v:match("^ok:salvaged%-local:") ~= nil and text.contains(r.stderr or "", "could not read Username"),
            v .. " " .. (r.stderr or ""))
    end
    fs.write(D.rel .. "/work/tracked.txt", "edited\n")
    check("a dirty tree", "dirt")
    run({ "git", "-C", W, IDENT[1], IDENT[2], IDENT[3], IDENT[4], "commit", "-q", "-am", "unpushed" })
    check("an unpushed commit", "commit")
end

T:finish({ ok = function() return "ok:salvage-net-fixture:all" end })
