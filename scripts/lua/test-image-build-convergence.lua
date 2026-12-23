#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN LITMUS_PODMAN_MODE TILLANDSIAS_TIMING_LOG LITMUS_FAKE_PODMAN_FAIL_ON
-- @trace spec:init-incremental-builds, spec:forge-staleness, spec:litmus-framework
-- @trace order:677-33be, order:921-vtf4, order:776-cm74, order:2733-qi9z, order:611-kqpf, order:2765-38p7
--
-- test-image-build-convergence.lua — the Lua port of
-- scripts/test-image-build-convergence.sh (order 2765-38p7; the .sh was deleted by
-- 2766-sk43, and test-image-build-convergence-parity.lua still runs BOTH, the .sh
-- read from the deleting commit's parent, so the two cannot have drifted).
--
-- Verifies the canonical shell image engine (scripts/build-image.sh) rebuilds
-- only when the source digest or an explicit --force requires it, against a
-- fake, STATEFUL podman. No containers. The sequence, unchanged from the .sh:
--   1 first source digest builds once          (and the squash-new policy holds)
--   2 a second invocation skips
--   3 a VERSION-only change retags without building
--   4 a STAGED context change builds once      (776-cm74: the cache key hashes
--                                               tracked blobs, so it must be staged)
--   5 a missing :latest alias retags
--   6 a missing canonical image retags from the alias
--   7 --force rebuilds, explicitly              (and the squash-new policy holds)
-- and finally: the LIVE checkout is byte-identical (2733-qi9z) — every write
-- above lands in a throwaway worktree of HEAD plus the checkout's diff.
--
-- WHAT IT KEEPS FROM THE .sh, DELIBERATELY:
--   * the fake podman is installed by SOURCING the real guard
--     (scripts/test-support/litmus-fake-podman-guard.sh) through `bash -s`,
--     so the guard stays the one owner of the shim (611-kqpf);
--   * the VERSION sentinel repair (677-33be): a killed run of the OLD .sh could
--     leave `0.0.0-test-retag` in the live VERSION; it is still repaired.
-- WHAT DIFFERS: Lua cannot trap a signal, so cleanup runs after a pcall'd
-- body rather than from a trap. The live checkout is never written, so a kill
-- can leave only a stale worktree under the scratch dir, which `git worktree
-- prune` clears; it cannot poison a tracked file.
--
-- Usage: tillandsias-plan script run scripts/lua/test-image-build-convergence.lua -- [image]
-- Verdict: ok: image build convergence sequence                 exit 0
--          violation:image-build-convergence:<what>              exit 1 (detail on stderr)

local fixture = require "common.fixture"
local args = arg or {}
local IMAGE = args[1] or "proxy"
local LIVE = fixture.repo_root()
local SH = fixture.posix_shell()
local SHL = require "common.shell"
local SENTINEL = "0.0.0-test-retag"

local function fail(what, ...)
    for _, d in ipairs({ ... }) do log.raw(d) end
    verdict.emit("violation:image-build-convergence:" .. what, 1)
end

local CF_REL = "images/" .. IMAGE .. "/Containerfile"
if IMAGE == "forge" then CF_REL = "images/default/Containerfile" end
if not fs.exists(CF_REL) then fail("unsupported-image", "FAIL: unsupported convergence image: " .. IMAGE) end

local function run(argv, opts)
    local spec = { argv = argv, timeout_ms = 300000 }
    for k, v in pairs(opts or {}) do spec[k] = v end
    return proc.run(spec)
end
local function git(...) return run({ "git", "-C", LIVE, ... }) end

-- 677-33be layer 2: repair a previous (killed) run's damage on the LIVE tree.
local ver = fs.exists("VERSION") and fs.read("VERSION") or ""
if text.trim(ver) == SENTINEL then
    log.raw("notice: VERSION holds this test's sentinel from a killed run; restoring from git")
    if git("checkout", "--", "VERSION").code ~= 0 then
        fail("version-poisoned", "FAIL: VERSION is poisoned with " .. SENTINEL .. " and git could not restore it",
            "      restore it by hand before pushing; see order 677-33be")
    end
end

-- a fresh checkout has no target/ yet, and scratch.declare refuses a root that
-- does not exist
if not scratch.root() then fs.mkdir("target"); fs.mkdir("target/plan-scratch"); scratch.declare("target/plan-scratch") end
local LEAF = "image-build-convergence-" .. tostring(time.now_ms())
local TMP = fixture.plain_path(scratch.mkdir(LEAF))
local REL = "target/plan-scratch/" .. LEAF
-- fs.* takes repo-relative paths; every file this writes lives under TMP
local function rel(p) return REL .. p:sub(#TMP + 1) end
local WT = TMP .. "/wt"

local function fingerprint()
    local parts = {}
    for _, a in ipairs({ { "rev-parse", "HEAD" }, { "diff", "HEAD", "--binary" }, { "ls-files", "--others", "--exclude-standard" } }) do
        local r = git(table.unpack(a))
        parts[#parts + 1] = (r.stdout or "") .. (r.stderr or "")
    end
    return hash.sha256(table.concat(parts, "\0"))
end
local FP_BEFORE = fingerprint()

if git("worktree", "add", "-q", "--detach", WT, "HEAD").code ~= 0 then
    run({ "rm", "-rf", TMP })
    fail("no-worktree", "FAIL: could not create the throwaway worktree; refusing to mutate the live checkout")
end

local function cleanup()
    git("worktree", "remove", "--force", WT)
    git("worktree", "prune")
    run({ "rm", "-rf", TMP })
end

local ok, err = pcall(function()
    local diff = git("diff", "HEAD", "--binary").stdout or ""
    if diff ~= "" then
        local r = run({ "git", "-C", WT, "apply", "--whitespace=nowarn" }, { stdin = diff })
        if r.code ~= 0 then error({ "no-diff-carry", "FAIL: could not carry the checkout's uncommitted diff into the worktree" }) end
    end

    -- the live checkout's plan binary, absolute (the worktree has no target/)
    local plan = fixture.named_plan_binary() or ""
    if plan == "" then
        for _, p in ipairs({ "target/release/tillandsias-plan", "target/debug/tillandsias-plan" }) do
            if plan == "" and fs.exists(p) then plan = LIVE .. "/" .. p end
        end
    end

    local HOMEDIR = TMP .. "/home"
    local CALLS = TMP .. "/podman-calls.log"
    run({ "mkdir", "-p", HOMEDIR })
    fs.write(rel(CALLS), "")

    local E = {
        PATH = env.get("PATH") or "/usr/bin:/bin",
        HOME = HOMEDIR,
        TMPDIR = env.get("TMPDIR"),
        LITMUS_PODMAN_MODE = "fake",
        LITMUS_PODMAN_STATEFUL_IMAGES = "1",
        LITMUS_PODMAN_STATE_DIR = TMP .. "/podman-state",
        LITMUS_PODMAN_CALLS_FILE = CALLS,
        LITMUS_FAKE_PODMAN_BIN_DIR = TMP .. "/fake-podman",
        LITMUS_FAKE_PODMAN_FAIL_ON = env.get("LITMUS_FAKE_PODMAN_FAIL_ON"),
        TILLANDSIAS_BUILD_VERBOSE = "0",
        TILLANDSIAS_TIMING_LOG = env.get("TILLANDSIAS_TIMING_LOG"),
        TILLANDSIAS_PLAN_BIN = plan ~= "" and plan or nil,
    }
    -- 611-kqpf: the guard installs the fixture-owned shim; take the PATH it sets.
    -- 2776-hxry: through common.shell, a FILE with empty stdin (it was bash -s).
    local g = SHL.run("fake-podman-guard", '. "$PWD/scripts/test-support/litmus-fake-podman-guard.sh"\nprintf "%s" "$PATH"\n',
        { cwd = WT, env = E, strict = true })
    if g.code ~= 0 or (g.stdout or "") == "" then error({ "guard-failed", "FAIL: the fake-podman guard did not run: " .. (g.stderr or "") }) end
    E.PATH = g.stdout

    local CF = WT .. "/" .. CF_REL
    local orig_cf = fs.read(rel(CF)) or ""

    local function build(...)
        local r = run({ SH, WT .. "/scripts/build-image.sh", IMAGE, ... }, { cwd = WT, env = E })
        if r.code ~= 0 then error({ "build-image-failed", "FAIL: build-image.sh " .. IMAGE .. " exited " .. tostring(r.code), r.stderr or "" }) end
    end
    local function calls() return fs.read(rel(CALLS)) or "" end
    local function build_lines()
        local out = {}
        for l in (calls() .. "\n"):gmatch("([^\n]*)\n") do
            if l:find("podman build --format", 1, true) then out[#out + 1] = l end
        end
        return out
    end
    local function assert_count(n, label)
        local got = #build_lines()
        if got ~= n then
            error({ label:gsub("%s", "-"), "FAIL: " .. label .. " expected " .. n .. " podman builds, saw " .. got, calls() })
        end
    end
    local function assert_squash()
        for _, l in ipairs(build_lines()) do
            local squash = 0
            for tok in l:gmatch("%S+") do
                if tok == "--squash" then squash = squash + 1 end
                if tok == "--squash-all" or tok:sub(1, 13) == "--squash-all=" then
                    error({ "squash-all", "FAIL: Containerfile build flattened an inherited shared base", l })
                end
            end
            if squash ~= 1 then
                error({ "squash-count", "FAIL: Containerfile build expected exactly one standalone --squash token, saw " .. squash, l })
            end
            if not (" " .. l .. " "):find(" --label io.tillandsias.image.layer-policy=squash-new ", 1, true) then
                error({ "squash-label", "FAIL: Containerfile build omitted the squash-new OCI label", l })
            end
        end
    end
    local function podman(...)
        local r = run({ "podman", ... }, { cwd = WT, env = E })
        if r.code ~= 0 then error({ "podman-failed", "FAIL: fake podman " .. table.concat({ ... }, " ") .. " exited " .. tostring(r.code) }) end
    end
    local function latest_hash()
        local r = run({ "find", HOMEDIR, "-path", "*/build-hashes/.last-build-" .. IMAGE .. ".sha256", "-print", "-quit" })
        local p = text.trim(r.stdout or "")
        if p == "" then error({ "no-build-hash", "FAIL: no build hash recorded for " .. IMAGE }) end
        return text.trim(run({ "cat", p }).stdout or "")
    end

    build(); assert_count(1, "first source digest builds once"); assert_squash()
    build(); assert_count(1, "second invocation skips")
    fs.write(rel(WT .. "/VERSION"), SENTINEL .. "\n")
    build(); assert_count(1, "VERSION-only change retags without build")
    -- 776-cm74: a source change is a STAGED change (the key hashes tracked blobs)
    fs.write(rel(CF), orig_cf .. "\n# litmus-context-change\n")
    if run({ "git", "-C", WT, "add", "--", CF_REL }).code ~= 0 then error({ "stage-failed", "FAIL: could not stage the context change" }) end
    build(); assert_count(2, "context change builds once")
    local changed = latest_hash()
    podman("rmi", "tillandsias-" .. IMAGE .. ":latest")
    build(); assert_count(2, "missing latest alias retags")
    podman("rmi", "tillandsias-" .. IMAGE .. ":" .. changed)
    build(); assert_count(2, "missing canonical image retags from alias")
    build("--force"); assert_count(3, "force rebuild is explicit"); assert_squash()
end)

cleanup()
if not ok then
    if type(err) == "table" then
        local what = table.remove(err, 1)
        fail(what, table.unpack(err))
    end
    fail("script-error", "FAIL: " .. tostring(err))
end
-- 2733-qi9z: every write above landed in the throwaway worktree.
if fingerprint() ~= FP_BEFORE then
    fail("live-checkout-changed", "FAIL: the live checkout changed during the fixture")
end
log.raw("ok: live checkout byte-identical (the fixture ran in a throwaway worktree)")
verdict.emit("ok: image build convergence sequence", 0)
