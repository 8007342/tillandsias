#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1437-664a, order:1520-zjmk, order:2857-is8s, spec:ci-release
-- @env PATH
--
-- test-relay-preflight.lua — fixture for scripts/relay-preflight.sh, ported
-- from scripts/test-relay-preflight.sh (2857-is8s) with the same fourteen arms,
-- over scratch repos carrying a base branch and work refs. The cargo and
-- litmus phases are stubbed (TILLANDSIAS_RELAY_PREFLIGHT_STUB=1); no arm
-- touches a crates/ or openspec/ path, so those phases select nothing anyway.
--
-- Every scratch repo lives under target/plan-scratch. Every commit carries an
-- explicit identity, and HOME is the scratch dir, so no operator or host git
-- config reaches a scratch repo. The clones also carry the identity in their
-- own .git/config: relay-preflight.sh runs a plain `git merge`.
--
--   1   one ok: line, refs=2, per-item lines on stderr
--   2   a ref that makes check-bash-dialect red: the exact refusal, exit 1,
--       and no later phase's item line
--   3   two --plan runs print byte-identical item lists
--   4   a diff touching scripts/foo-target.sh selects test-mentions-foo,
--       listed before it runs
--   5   a conflicting ref refuses exit 2 and the tree is restored clean
--   6   NEGATIVE CONTROL: a dirty worktree is refused before any fetch
--   7   a fixture that drains stdin does not end the fixture loop (1520-zjmk)
--   8   a ref deleting a decider passes; the merged copy re-executes (1522-ey4h)
--   9   a due, silent ref refuses at check-carried-obligations (1577-568c)
--   10  the same change with a Carried-Waiver trailer passes
--   11  after the re-exec a selected fixture does not inherit the marker
--   12  a green run and a --plan run leave HEAD where it was (2252-2mnf)
--   13  a refused run leaves HEAD on its branch; a detached caller stays detached
--   14  a TERM to the relay's group mid-fixture leaves HEAD on its branch
--
-- USAGE   tillandsias-plan script run scripts/lua/test-relay-preflight.lua
-- GRAMMAR ok:relay-preflight:<n>/14 (exit 0) | fail:relay-preflight:<n>/14 (exit 1)

local fixture = require "common.fixture"
local T = fixture.new("relay-preflight")

local ROOT = fixture.repo_root()
if not fs.exists("scripts/relay-preflight.sh") then
    T:refuse("subject-missing", "scripts/relay-preflight.sh not present")
end
local BASH = fixture.which("bash")
if not BASH or BASH == "" then T:skip("no-bash") end
if not fixture.which("git") then T:skip("no-git") end

-- The scratch repos carry no plan binary, so the deciders that need one are
-- handed this checkout's, absolute.
local PLAN_BIN = fixture.plan_binary() or ""

local W = T:scratch()
local function has(s, sub) return text.contains(s or "", sub) end
local function lines_of(s)
    local t = {}
    for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end

local ENV = {
    PATH = env.get("PATH") or "/usr/bin:/bin",
    HOME = W.abs,
    TMPDIR = W.abs,
    TILLANDSIAS_RELAY_PREFLIGHT_STUB = "1",
    TILLANDSIAS_PLAN_BIN = PLAN_BIN ~= "" and PLAN_BIN or nil,
}
local UNSET = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" }

local ID = { "-c", "user.email=fixture@relay-preflight.invalid", "-c", "user.name=relay-preflight-fixture",
    "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=linux-next" }

-- git(dir, ...) must succeed; gitq(dir, ...) returns the result.
local function gitq(dir, ...)
    local argv = { "git", "-C", dir }
    for _, a in ipairs(ID) do argv[#argv + 1] = a end
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    argv.env = ENV; argv.env_unset = UNSET
    return T:run(argv)
end
local function git(dir, ...)
    local r = gitq(dir, ...)
    if r.code ~= 0 then
        T:refuse("setup-failed", "git -C " .. dir .. " " .. table.concat({ ... }, " ") .. ": " .. tostring(r.stderr))
    end
    return text.trim(r.stdout or "")
end

-- rel/abs pair for a path under W.
local function P(sub) return { rel = W.rel .. "/" .. sub, abs = W.abs .. "/" .. sub } end
local function put(d, path, body)
    local dir = (d.rel .. "/" .. path):match("^(.*)/[^/]*$")
    fs.mkdir(dir)
    fs.write(d.rel .. "/" .. path, body)
end
local function copy(d, path)
    local body = fs.read(path)
    if not body then T:refuse("setup-failed", "cannot read " .. path) end
    put(d, path, body)
end
local function chmod_x(d, paths)
    local argv = { "chmod", "+x" }
    for _, p in ipairs(paths) do argv[#argv + 1] = d.abs .. "/" .. p end
    T:must(argv)
end

-- The deciders relay-preflight.sh calls, by their own relative location, so
-- they judge the SCRATCH tree, never this checkout's.
local DECIDER_SH = { "timing-log.sh", "plan-binary-probe.sh", "preflight-fixtures-default-target.sh",
    -- arm 9 touches this check-*.sh to make a ref DUE; relay-preflight never runs it (2800-fxsm)
    "check-no-competing-gate.sh" }
local DECIDER_LUA = { "check-bash-dialect", "check-script-exec-bits", "check-refusal-affordance-added",
    "check-carried-obligations", "check-gate-step-regimes", "check-no-python-scripts",
    "check-added-fragments-parse", "check-rust-source-pin-added", "check-added-test-is-referenced",
    "check-jq-callsite-ratchet", "check-plan-binary-probe-usage", "check-sigpipe-verdict-pipelines-added",
    "check-litmus-pin-claims", "check-scorable-obligation-added", "trace-coverage",
    "check-issue-citation-convention", "litmus-covering-specs" }

-- seed(d): relay-preflight.sh and every decider it calls, one base commit on linux-next.
local function seed(d)
    fs.mkdir(d.rel .. "/scripts/lib")
    copy(d, "scripts/relay-preflight.sh")
    local exe = { "scripts/relay-preflight.sh" }
    for _, f in ipairs(DECIDER_SH) do
        if fs.exists("scripts/" .. f) then copy(d, "scripts/" .. f); exe[#exe + 1] = "scripts/" .. f end
    end
    for _, f in ipairs(DECIDER_LUA) do copy(d, "scripts/lua/" .. f .. ".lua") end
    -- Modules the Lua deciders require, resolved from the tree's own lib/lua.
    copy(d, "lib/lua/common/proc.lua")
    copy(d, "lib/lua/common/trace_coverage.lua")
    copy(d, "methodology/convergence.yaml")
    if fs.exists("scripts/test-reference-surfaces.manifest") then copy(d, "scripts/test-reference-surfaces.manifest") end
    -- The runner's command-policy audit writes .cache/ under the repo root.
    put(d, ".gitignore", ".cache/\n")
    -- trace-coverage --gate reads every spec: token in the copied deciders'
    -- headers as a ghost unless the spec exists; stub exactly those three.
    for _, s in ipairs({ "ci-release", "meta-orchestration", "methodology-accountability" }) do
        put(d, "openspec/specs/" .. s .. "/spec.md", "# " .. s .. "\n\nStub spec for the relay-preflight fixture.\n")
    end
    put(d, "README.md", "base\n")
    chmod_x(d, exe)
    T:must{ "git", "init", "-q", "-b", "linux-next", d.abs, env = ENV, env_unset = UNSET }
    git(d.abs, "add", "-A")
    git(d.abs, "commit", "-qm", "base")
end

-- origin(seed, bare): push seed's linux-next to a bare origin whose HEAD names it.
local function origin(s, bare)
    T:must{ "git", "init", "-q", "--bare", bare, env = ENV, env_unset = UNSET }
    git(bare, "symbolic-ref", "HEAD", "refs/heads/linux-next")
    git(s.abs, "remote", "add", "origin", bare)
    git(s.abs, "push", "-q", "origin", "linux-next")
end

-- clone(bare, d): a working clone the relay runs FROM, identity in its own config.
local function clone(bare, d)
    T:must{ "git", "clone", "-q", bare, d.abs, env = ENV, env_unset = UNSET }
    git(d.abs, "config", "user.email", "fixture@relay-preflight.invalid")
    git(d.abs, "config", "user.name", "relay-preflight-fixture")
    git(d.abs, "config", "commit.gpgsign", "false")
    git(d.abs, "checkout", "-q", "linux-next")
end

local function commit_all(d, msg)
    git(d.abs, "add", "-A")
    git(d.abs, "commit", "-qm", msg)
end

-- run(d, args...) -> rc, out, err. Captures live outside the clone (the
-- door's pipes), so the run's own apparatus cannot dirty the worktree.
local function run(d, ...)
    local argv = { BASH, "scripts/relay-preflight.sh" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    argv.cwd = d.abs; argv.env = ENV; argv.env_unset = UNSET; argv.timeout_ms = 300000; argv.stdin = ""
    local r = T:run(argv)
    return r.code, text.trim(r.stdout or ""), r.stderr or ""
end

local function show(err, n)
    local t, k = {}, 0
    for _, l in ipairs(lines_of(err)) do
        if not l:match("^item: .* ok ") and l ~= "" then
            k = k + 1; if k > (n or 12) then break end
            t[#t + 1] = "    err: " .. l
        end
    end
    return table.concat(t, "\n")
end

-- ── shared base + two clean work refs ────────────────────────────────────────
local BASE_SEED = P("base-seed")
seed(BASE_SEED)
put(BASE_SEED, "scripts/foo-target.sh", "#!/usr/bin/env bash\necho hi\n")
put(BASE_SEED, "scripts/test-mentions-foo.sh",
    "#!/usr/bin/env bash\n# exercises scripts/foo-target.sh\necho \"ok: mentions-foo 1\"\nexit 0\n")
chmod_x(BASE_SEED, { "scripts/foo-target.sh", "scripts/test-mentions-foo.sh" })
commit_all(BASE_SEED, "add foo-target and its fixture")
local BASE_BARE = W.abs .. "/base-origin.git"
origin(BASE_SEED, BASE_BARE)

local function two_refs(d)
    git(d.abs, "checkout", "-qb", "work/a")
    put(d, "a.txt", "change a\n"); commit_all(d, "work/a: harmless file")
    git(d.abs, "checkout", "-qb", "work/b", "linux-next")
    put(d, "b.txt", "change b\n"); commit_all(d, "work/b: harmless file")
    git(d.abs, "checkout", "-q", "linux-next")
end

-- ── arm 1 ────────────────────────────────────────────────────────────────────
local CLONE_A = P("clone-a")
clone(BASE_BARE, CLONE_A); two_refs(CLONE_A)
do
    local rc, out, err = run(CLONE_A, "work/a", "work/b", "--base", "origin/linux-next")
    local shape = out:match("^ok:relay%-preflight:.*:refs=2 deciders=.* fmt=.* fixtures=.* crates=.* litmus=.*$") ~= nil
    local one = #lines_of(out) == 1 and out ~= ""
    local items = err:match("^item: ") ~= nil or err:match("\nitem: ") ~= nil
    T:arm("arm1: one ok: line, refs=2, per-item lines on stderr", rc == 0 and shape and one and items,
        "rc=" .. tostring(rc) .. " out=[" .. out .. "]\n" .. show(err, 20))
end

-- ── arm 3: --plan determinism ────────────────────────────────────────────────
local CLONE_C = P("clone-c")
clone(BASE_BARE, CLONE_C); two_refs(CLONE_C)
do
    local rc1, p1 = run(CLONE_C, "--plan", "work/a", "work/b", "--base", "origin/linux-next")
    git(CLONE_C.abs, "checkout", "-q", "linux-next")
    local rc2, p2 = run(CLONE_C, "--plan", "work/a", "work/b", "--base", "origin/linux-next")
    T:arm("arm3: two --plan runs print byte-identical item lists", rc1 == 0 and rc2 == 0 and p1 ~= "" and p1 == p2,
        "rc1=" .. tostring(rc1) .. " rc2=" .. tostring(rc2) .. "\n--1\n" .. p1 .. "\n--2\n" .. p2)
end

-- ── arm 4: a touched script selects the fixture naming it, listed before it runs
local CLONE_D = P("clone-d")
clone(BASE_BARE, CLONE_D)
do
    git(CLONE_D.abs, "checkout", "-qb", "work/touch-foo")
    put(CLONE_D, "scripts/foo-target.sh", "#!/usr/bin/env bash\necho hi\necho changed\n")
    commit_all(CLONE_D, "touch foo-target")
    git(CLONE_D.abs, "checkout", "-q", "linux-next")
    local _, out, err = run(CLONE_D, "work/touch-foo", "--base", "origin/linux-next")
    local sel, ran
    for i, l in ipairs(lines_of(out .. "\n" .. err)) do
        if not sel and has(l, "item: fixture:test-mentions-foo selected") then sel = i end
        if not ran and has(l, "item: fixture:test-mentions-foo ") and not has(l, "selected") then ran = i end
    end
    T:arm("arm4: touching scripts/foo-target.sh selects test-mentions-foo.sh, listed before it runs",
        sel ~= nil and ran ~= nil and sel < ran, "sel_line=" .. tostring(sel) .. " run_line=" .. tostring(ran) .. "\n" .. show(err, 30))
end

-- ── arm 2: a ref that makes check-bash-dialect red ───────────────────────────
local CLONE_E = P("clone-e")
clone(BASE_BARE, CLONE_E)
do
    git(CLONE_E.abs, "checkout", "-qb", "work/bad-dialect")
    -- ASSEMBLED, never spelled literally: check-bash-dialect scans this file's bytes too.
    local lower = "$" .. "{x,,}"
    put(CLONE_E, "scripts/bad-dialect.sh", '#!/usr/bin/env bash\nx="A"\ny=' .. lower .. '\necho "$y"\n')
    chmod_x(CLONE_E, { "scripts/bad-dialect.sh" })
    commit_all(CLONE_E, "add an unguarded bash4-ism")
    git(CLONE_E.abs, "checkout", "-q", "linux-next")
    local rc, out, err = run(CLONE_E, "work/bad-dialect", "--base", "origin/linux-next")
    local later = false
    for _, l in ipairs(lines_of(err)) do
        if l:match("^item: fixture:") or l:match("^item: cargo%-test:") or l:match("^item: litmus:") then later = true end
    end
    T:arm("arm2: check-bash-dialect red yields the exact refusal, exit 1, nothing later ran",
        rc == 1 and out == "refused:relay-preflight:deciders:check-bash-dialect" and not later,
        "rc=" .. tostring(rc) .. " out=[" .. out .. "] later_phase=" .. tostring(later) .. "\n" .. show(err, 20))
end

-- ── arm 5: a conflicting ref, tree restored clean ────────────────────────────
local CLONE_F = P("clone-f")
clone(BASE_BARE, CLONE_F)
do
    put(CLONE_F, "conflict.txt", "trunk-version\n"); commit_all(CLONE_F, "trunk: conflict.txt")
    git(CLONE_F.abs, "push", "-q", "origin", "linux-next")
    git(CLONE_F.abs, "checkout", "-qb", "work/conflict", "HEAD~1")
    put(CLONE_F, "conflict.txt", "work-version\n"); commit_all(CLONE_F, "work/conflict: conflict.txt")
    git(CLONE_F.abs, "checkout", "-q", "linux-next")
    local rc, out, err = run(CLONE_F, "work/conflict", "--base", "origin/linux-next")
    local status = git(CLONE_F.abs, "status", "--porcelain")
    local branch = text.trim(gitq(CLONE_F.abs, "symbolic-ref", "--short", "-q", "HEAD").stdout or "")
    T:arm("arm5: merge conflict refuses exit 2, tree restored clean on linux-next",
        rc == 2 and out == "refused:relay-preflight:merge:merge-conflict:work/conflict" and status == "" and branch == "linux-next",
        "rc=" .. tostring(rc) .. " out=[" .. out .. "] status=[" .. status .. "] branch=" .. branch .. "\n" .. show(err, 20))
end

-- The relay/ branches in a clone, one per line.
local function relay_refs(d) return git(d.abs, "for-each-ref", "--format=%(refname:short)", "refs/heads/relay/") end

-- ── arm 6: NEGATIVE CONTROL — dirty worktree refused BEFORE any fetch ────────
local CLONE_G = P("clone-g")
clone(BASE_BARE, CLONE_G)
do
    local before = relay_refs(CLONE_G)
    put(CLONE_G, "README.md", "base\ndirt\n")
    local rc, out, err = run(CLONE_G, "work/a", "--base", "origin/linux-next")
    local after = relay_refs(CLONE_G)
    T:arm("arm6: a dirty worktree is refused before any fetch (no scratch relay/ branch appears)",
        rc == 1 and out == "refused:relay-preflight:dirty-worktree" and before == after,
        "rc=" .. tostring(rc) .. " out=[" .. out .. "] relay_before=[" .. before .. "] relay_after=[" .. after .. "]\n" .. show(err, 20))
end

-- A world with its own subject and fixtures: seed, add files, push, clone,
-- then on work/<name> change the subject (and run extra edits).
local function world(name, files, exe, edit)
    local s = P(name .. "-seed")
    seed(s)
    for path, body in pairs(files) do put(s, path, body) end
    chmod_x(s, exe)
    commit_all(s, name .. " subject and fixtures")
    local bare = W.abs .. "/" .. name .. "-origin.git"
    origin(s, bare)
    local c = P("clone-" .. name)
    clone(bare, c)
    git(c.abs, "checkout", "-qb", "work/" .. name)
    edit(c)
    commit_all(c, "work/" .. name)
    return c
end

-- ── arm 7: a fixture that READS STDIN cannot end the loop early (1520-zjmk) ──
do
    local c = world("zz", {
        ["scripts/zz-subject.sh"] = "#!/usr/bin/env bash\necho v1\n",
        ["scripts/test-zz-a.sh"] = "#!/usr/bin/env bash\n# exercises scripts/zz-subject.sh, and drains whatever stdin it was handed\ncat >/dev/null\necho \"ok: zz-a 1\"\n",
        ["scripts/test-zz-b.sh"] = "#!/usr/bin/env bash\n# exercises scripts/zz-subject.sh, and refuses\necho \"FAIL: zz-b refuses on purpose\"\nexit 1\n",
    }, { "scripts/zz-subject.sh", "scripts/test-zz-a.sh", "scripts/test-zz-b.sh" },
    function(c) put(c, "scripts/zz-subject.sh", "#!/usr/bin/env bash\necho v2\n") end)
    git(c.abs, "checkout", "-q", "linux-next")
    local rc, out, err = run(c, "work/zz", "--base", "origin/linux-next")
    T:arm("arm7: a fixture that drains stdin does not end the loop; the next fixture runs and its refusal is reported",
        rc ~= 0 and out == "refused:relay-preflight:fixtures:test-zz-b",
        "rc=" .. tostring(rc) .. " out=[" .. out .. "] (pre-fix shape: rc=0 and an ok: verdict)\n" .. show(err, 10))
end

-- ── arm 8: a ref that DELETES a decider and repoints the tool (1522-ey4h) ────
-- No .sh decider is left in the check- area since 2800-fxsm, so this deletes
-- preflight-fixtures-default-target.sh: outside the check-/test-/verify-/guard-
-- area it is not DUE, so arms 9-10's switch has no reason to refuse the ref.
local CLONE_H = P("clone-h")
clone(BASE_BARE, CLONE_H)
do
    git(CLONE_H.abs, "checkout", "-qb", "work/port")
    git(CLONE_H.abs, "rm", "-q", "scripts/preflight-fixtures-default-target.sh")
    -- sed -e 's/ preflight-fixtures-default-target / /' -e '/^        preflight-fixtures-default-target) /d', line by line.
    local src = fs.read(CLONE_H.rel .. "/scripts/relay-preflight.sh")
    local kept, n_sub, n_del = {}, 0, 0
    for _, l in ipairs(lines_of(src)) do
        local l2, k = l:gsub(" preflight%-fixtures%-default%-target ", " ", 1)
        n_sub = n_sub + k
        if l2:match("^        preflight%-fixtures%-default%-target%) ") then n_del = n_del + 1
        else kept[#kept + 1] = l2 end
    end
    if kept[#kept] == "" then kept[#kept] = nil end
    fs.write(CLONE_H.rel .. "/scripts/relay-preflight.sh", table.concat(kept, "\n") .. "\n")
    commit_all(CLONE_H, "port: retire preflight-fixtures-default-target and repoint the tool")
    git(CLONE_H.abs, "checkout", "-q", "linux-next")
    local rc, out, err = run(CLONE_H, "work/port", "--base", "origin/linux-next")
    T:arm("arm8: a ref deleting a decider passes; the merged copy of the tool re-executed and ran (1522-ey4h)",
        n_sub > 0 and rc == 0 and out:match("^ok:relay%-preflight:") ~= nil
        and (err:match("^item: reexec:merged%-copy ok") or err:match("\nitem: reexec:merged%-copy ok")) ~= nil
        and not has(err, "No such file"),
        "edits=" .. n_sub .. "/" .. n_del .. " rc=" .. tostring(rc) .. " out=[" .. out .. "]\n" .. show(err, 12))
end

local function err_has_line(err, prefix)
    for _, l in ipairs(lines_of(err)) do if l:sub(1, #prefix) == prefix then return true end end
    return false
end

-- ── arms 9-10: the carried-obligation landing switch (1577-568c) ─────────────
local CLONE_W = P("clone-w")
clone(BASE_BARE, CLONE_W)
do
    git(CLONE_W.abs, "checkout", "-qb", "work/silent")
    local p = CLONE_W.rel .. "/scripts/check-no-competing-gate.sh"
    fs.write(p, fs.read(p) .. "\n# touched\n")
    commit_all(CLONE_W, "touch a decider, pay nothing")
    git(CLONE_W.abs, "checkout", "-qb", "work/waived")
    git(CLONE_W.abs, "commit", "-q", "--allow-empty", "-m", "waive it", "-m", "Carried-Waiver: shell-to-lua no-item-in-reach")
    git(CLONE_W.abs, "checkout", "-q", "linux-next")
    local rc, out, err = run(CLONE_W, "work/silent", "--base", "origin/linux-next")
    T:arm("arm9: a due, silent ref refuses at check-carried-obligations",
        rc == 1 and out == "refused:relay-preflight:deciders:check-carried-obligations"
        and has(err, "violation:carried:shell-to-lua:silent"),
        "rc=" .. tostring(rc) .. " out=[" .. out .. "]\n" .. show(err, 12))
    rc, out, err = run(CLONE_W, "work/waived", "--base", "origin/linux-next")
    T:arm("arm10: the same change with a Carried-Waiver trailer passes the guard",
        rc == 0 and out:match("^ok:relay%-preflight:") ~= nil and err_has_line(err, "item: check-carried-obligations ok"),
        "rc=" .. tostring(rc) .. " out=[" .. out .. "]\n" .. show(err, 12))
end

-- ── arm 11: the re-exec marker is consumed, never inherited (1577-568c) ──────
do
    local c = world("vv", {
        ["scripts/vv-subject.sh"] = "#!/usr/bin/env bash\necho v1\n",
        ["scripts/test-vv-env.sh"] = "#!/usr/bin/env bash\n# exercises scripts/vv-subject.sh; refuses if the relay's re-exec marker leaked\n"
            .. "[ -z \"${TILLANDSIAS_RELAY_PREFLIGHT_REEXEC:-}\" ] || { echo \"FAIL: inherited the re-exec marker\"; exit 1; }\necho \"ok: vv-env 1\"\n",
    }, { "scripts/vv-subject.sh", "scripts/test-vv-env.sh" },
    function(c)
        put(c, "scripts/vv-subject.sh", "#!/usr/bin/env bash\necho v2\n")
        local p = c.rel .. "/scripts/relay-preflight.sh"
        fs.write(p, fs.read(p) .. "# a merged copy that differs, so the relay re-executes it\n")
    end)
    git(c.abs, "checkout", "-q", "linux-next")
    local rc, out, err = run(c, "work/vv", "--base", "origin/linux-next")
    T:arm("arm11: after the re-exec, a selected fixture does not inherit TILLANDSIAS_RELAY_PREFLIGHT_REEXEC",
        rc == 0 and out:match("^ok:relay%-preflight:") ~= nil and err_has_line(err, "item: reexec:merged-copy ok")
        and err_has_line(err, "item: fixture:test-vv-env ok"),
        "rc=" .. tostring(rc) .. " out=[" .. out .. "]\n" .. show(err, 12))
end

-- ── arms 12-14: the caller's checkout is left as it was found (2252-2mnf) ────
local function head_ref(d) return text.trim(gitq(d.abs, "symbolic-ref", "-q", "HEAD").stdout or "") end
local CLONE_R = P("clone-r")
clone(BASE_BARE, CLONE_R)
do
    git(CLONE_R.abs, "checkout", "-qb", "work/r")
    put(CLONE_R, "r.txt", "change r\n"); commit_all(CLONE_R, "work/r: harmless file")
    local h0 = head_ref(CLONE_R)
    local rc1, _, e1 = run(CLONE_R, "work/r", "--base", "origin/linux-next")
    local h1 = head_ref(CLONE_R)
    local relay = relay_refs(CLONE_R)
    local rc2 = run(CLONE_R, "--plan", "work/r", "--base", "origin/linux-next")
    local h2 = head_ref(CLONE_R)
    T:arm("arm12: a green run and a --plan run leave HEAD on " .. h0 .. ", and name the kept relay branch",
        rc1 == 0 and rc2 == 0 and h0 ~= "" and h1 == h0 and h2 == h0 and relay ~= ""
        and err_has_line(e1, "note:relay-preflight:restored:work/r — the merged tree is on " .. relay),
        "rc=" .. tostring(rc1) .. "/" .. tostring(rc2) .. " before=" .. h0 .. " after=" .. h1 .. " plan=" .. h2 .. " relay=[" .. relay .. "]")
end

do
    git(CLONE_E.abs, "checkout", "-q", "work/bad-dialect")
    local rce = run(CLONE_E, "work/bad-dialect", "--base", "origin/linux-next")
    local he = head_ref(CLONE_E)
    git(CLONE_R.abs, "checkout", "-q", "--detach", "work/r")
    local d0 = git(CLONE_R.abs, "rev-parse", "HEAD")
    local rcr = run(CLONE_R, "work/r", "--base", "origin/linux-next")
    local d1 = git(CLONE_R.abs, "rev-parse", "HEAD")
    local still_detached = gitq(CLONE_R.abs, "symbolic-ref", "-q", "HEAD").code ~= 0
    T:arm("arm13: a refused run leaves HEAD on its branch; a detached caller is left detached at its SHA",
        rce == 1 and he == "refs/heads/work/bad-dialect" and rcr == 0 and d1 == d0 and still_detached,
        "refused rc=" .. tostring(rce) .. " head=" .. he .. "; detached rc=" .. tostring(rcr) .. " " .. d0 .. " -> " .. d1)
end

-- A deadline kill: a selected fixture hangs, the relay's group gets TERM.
do
    local marker = P("kk-running")
    local c = world("kk", {
        ["scripts/kk-subject.sh"] = "#!/usr/bin/env bash\necho v1\n",
        -- The marker carries the process group the relay runs in: the door's
        -- handle kill is a SIGKILL, and the subject here is the relay's TERM trap.
        ["scripts/test-kk-hang.sh"] = "#!/usr/bin/env bash\n# exercises scripts/kk-subject.sh\n"
            .. "ps -o pgid= -p $$ | tr -d ' ' > \"" .. marker.abs .. ".tmp\"\nmv \"" .. marker.abs .. ".tmp\" \"" .. marker.abs .. "\"\nsleep 60\n",
    }, { "scripts/kk-subject.sh", "scripts/test-kk-hang.sh" },
    function(c) put(c, "scripts/kk-subject.sh", "#!/usr/bin/env bash\necho v2\n") end)
    -- The caller stays on work/kk, as in the .sh.
    local h = proc.spawn{ argv = { BASH, "scripts/relay-preflight.sh", "work/kk", "--base", "origin/linux-next" },
        cwd = c.abs, env = ENV, env_unset = UNSET, stdin = "", timeout_ms = 120000 }
    local n = 0
    while not fs.exists(marker.rel) and n < 600 do
        proc.run{ argv = { "sleep", "0.1" }, timeout_ms = 5000 }
        n = n + 1
    end
    local mid = text.trim(gitq(c.abs, "symbolic-ref", "--short", "HEAD").stdout or "")
    local pgid = text.trim(fs.read(marker.rel) or "")
    local sent = pgid:match("^%d+$") and pgid ~= "0"
        and proc.run{ argv = { "kill", "-TERM", "-" .. pgid }, timeout_ms = 10000 }.code == 0
    local r = sent and h:wait() or h:kill()
    local h1 = head_ref(c)
    local krc = r and r.code
    T:arm("arm14: a TERM mid-fixture (the deadline kill) leaves HEAD on its branch",
        sent and mid:match("^relay/") ~= nil and krc == 143 and h1 == "refs/heads/work/kk",
        "pgid=[" .. pgid .. "] sent=" .. tostring(sent) .. " mid=" .. mid .. " rc=" .. tostring(krc)
        .. " signal=" .. tostring(r and r.signal) .. " head=" .. h1)
end

T:finish{
    ok = function(n) return "ok:relay-preflight:" .. n .. "/14" end,
    fail = function(n) return "fail:relay-preflight:" .. (14 - n) .. "/14" end,
}
