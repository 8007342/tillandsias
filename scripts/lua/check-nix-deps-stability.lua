#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME USER LOGNAME TMPDIR XDG_RUNTIME_DIR XDG_CACHE_HOME XDG_CONFIG_HOME NIX_PATH NIX_CONFIG NIX_REMOTE NIX_SSL_CERT_FILE SSL_CERT_FILE CARGO_HOME RUSTUP_HOME TOOLBOX_PATH container
-- @trace order:765-8hc3, order:1993-cver, order:2818-nk9b, spec:ci-release
--
-- check-nix-deps-stability.lua — assert the crane DEPS derivations do not move
-- when only SOURCE changes, and do not move on a release version bump. Ported
-- from scripts/check-nix-deps-stability.sh (2818-nk9b), which is retired.
--
-- THE INVARIANT. `nix build .#tillandsias-*-musl` splits into a deps-only
-- derivation (~1,000 vendored crates, two musl targets) and a thin workspace
-- build on top. If the deps derivation's hash moves on an ordinary commit, every
-- release and every `--ci-full --install` cold-compiles that whole dependency set
-- again: the largest event-scoped compute sink in the loop. crane's
-- buildDepsOnly runs its src through mkDummySrc, so the deps derivations are
-- stable TODAY (measured 2026-08-17, 765-8hc3); nothing else protects that, and a
-- preBuild, an extraDummyScript or "just pass the real src" would silently restore
-- the 10-30 minute cold rebuild.
--
-- A PROPERTY TEST, NOT A BASELINE. Expected .drv hashes drift with nixpkgs, crane,
-- the nix version and the host, so a committed baseline would false-red on healthy
-- hosts. This PERTURBS a tree and asserts the invariant directly.
--
-- THE PERTURBED TREE IS A THROWAWAY WORKTREE (2818-nk9b, coordinator ruling
-- 2026-12-12). The .sh edited the live checkout and restored it from a signal
-- trap; the Lua runner has no script-level exit hook, so a killed port would
-- have left main.rs perturbed or the version bumped in someone's checkout.
-- Instead: `git worktree add --detach` of HEAD under the checkout's gitignored
-- target/plan-scratch/, perturbed there, removed at the end. A run killed
-- mid-arm leaves only that directory, and the NEXT run sweeps it first. What is
-- measured is HEAD's tree (the .sh measured a possibly dirty checkout); the
-- property, deps stability under an edit to main.rs and under a version bump,
-- is the same. ~124 MiB of checkout per run (HEAD at 2026-12-12), transient.
--
-- ARMS
--   1 a source edit (main.rs) moves the top-level drv (non-vacuity) and NOT deps
--   2 a version bump (bump-version.sh --bump-build + cargo update --offline)
--     moves VERSION (non-vacuity) and NOT deps (1993-cver)
--   3 the real checkout's `git status` is byte-identical before and after
--
-- GRAMMAR (exactly one line on stdout)
--   ok:nix-deps-stable:<n> checked (source edit and version bump)
--   violation:nix-deps-churn:<output>[,<output>...]
--   violation:nix-deps-probe-vacuous:<output>|version-bump-did-not-move-VERSION
--   violation:nix-deps-churn-on-version-bump:<output>[,...]
--   violation:nix-deps-checkout-moved
--   skip:nix-deps-stability:<no-nix|nix-unusable|no-perturbable-source|version-bump-unrunnable>
--   could-not-run:nix-deps-stability:<worktree|status>
-- Exit 0 on ok/skip, 1 on violation, 2 on usage error, 3 on could-not-run.
-- The .sh's skip:nix-deps-stability:version-files-dirty is gone: the worktree
-- is clean by construction.
--
-- USAGE
--   tillandsias-plan script run scripts/lua/check-nix-deps-stability.lua            # one output
--   tillandsias-plan script run scripts/lua/check-nix-deps-stability.lua -- --all   # all four musl outputs

local cp = require "common.proc"

local function afford(why, remedy) log.raw("  why: " .. why); log.raw("  remedy: " .. remedy) end

local top_r = cp.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
local ROOT = text.trim(top_r.stdout or "")
if top_r.outcome ~= "ran" or ROOT == "" then
    verdict.emit("could-not-run:nix-deps-stability:no-repo-root", 3, "  why: " .. tostring(top_r.why))
end

-- One representative output by default: each extra output costs two full flake
-- evaluations per arm. --all is the thorough lane for a release gate.
local OUTPUTS = { "tillandsias-headless-x86_64-musl" }
local a = arg or {}
if a[1] == "--all" then
    OUTPUTS = { "tillandsias-x86_64-musl", "tillandsias-headless-x86_64-musl",
        "tillandsias-headless-aarch64-musl", "tillandsias-router-sidecar-x86_64-musl" }
elseif a[1] ~= nil then
    log.raw("usage: check-nix-deps-stability.lua [--all]")
    verdict.emit("refused:nix-deps-stability:usage", 2)
end

-- CAPABILITY, NOT `command -v nix` (799-tb7q): scripts/nix-toolbox.sh answers
-- across all three rungs, and `capability` (not `ensure`) never provisions.
-- native-argv: nix-toolbox.sh is a bash script on every host this runs on
local cap = cp.run{ argv = { "bash", ROOT .. "/scripts/nix-toolbox.sh", "capability" }, cwd = ROOT, timeout_ms = 120000 }
if cap.outcome ~= "ran" or not (cap.stdout or ""):find("^ok:nix%-capability:") then
    verdict.emit("skip:nix-deps-stability:no-nix", 0)
end
local RUNG = text.trim(cap.stdout):gsub("^ok:nix%-capability:", "")
local NIX_ARGS = {}
if RUNG ~= "toolbox" then
    -- native-argv: nix-toolbox.sh is a bash script on every host this runs on
    local na = cp.run{ argv = { "bash", ROOT .. "/scripts/nix-toolbox.sh", "nix-args" }, cwd = ROOT, timeout_ms = 60000 }
    for _, l in ipairs(text.lines(na.stdout or "")) do if l ~= "" then NIX_ARGS[#NIX_ARGS + 1] = l end end
end

-- On daemon/chroot the host nix is called with the rung's flags; on the toolbox
-- rung there is no host nix and every call goes through nix-toolbox.sh run.
local function nix(cwd, args, timeout_ms)
    local argv
    if RUNG == "toolbox" then
        -- native-argv: nix-toolbox.sh is a bash script; nix runs on Linux and macOS only
        argv = { "bash", ROOT .. "/scripts/nix-toolbox.sh", "run", "--", "nix", "--extra-experimental-features", "nix-command flakes" }
    else
        argv = { "nix", "--extra-experimental-features", "nix-command flakes" }
        for _, x in ipairs(NIX_ARGS) do argv[#argv + 1] = x end
    end
    for _, x in ipairs(args) do argv[#argv + 1] = x end
    return cp.run{ argv = argv, cwd = cwd, timeout_ms = timeout_ms or 1800000 }
end
if not nix(ROOT, { "store", "ping" }, 120000).ok then verdict.emit("skip:nix-deps-stability:nix-unusable", 0) end

-- The real checkout's status, to prove arm 3. Untracked files included: a
-- worktree leak into the tree would show here; target/ is gitignored.
local function checkout_status()
    local r = cp.run{ argv = { "git", "-C", ROOT, "status", "--porcelain=v1", "--untracked-files=all" }, timeout_ms = 300000 }
    if r.outcome ~= "ran" or not r.ok then
        verdict.emit("could-not-run:nix-deps-stability:status", 3, "  why: git status: " .. tostring(r.why or r.stderr))
    end
    return r.stdout or ""
end

-- ── the throwaway worktree ────────────────────────────────────────────────
local SCR_REL = "target/plan-scratch/nix-deps-stability"
local SCR = ROOT .. "/" .. SCR_REL
local function sweep()
    -- A killed run leaves its worktree here: remove every one, then the dir.
    local wl = cp.run{ argv = { "git", "-C", ROOT, "worktree", "list", "--porcelain" }, timeout_ms = 60000 }
    for _, l in ipairs(text.lines(wl.stdout or "")) do
        local p = l:match("^worktree (.+)$")
        if p and p:sub(1, #SCR + 1) == SCR .. "/" then
            cp.run{ argv = { "git", "-C", ROOT, "worktree", "remove", "--force", p }, timeout_ms = 300000 }
        end
    end
    cp.run{ argv = { "git", "-C", ROOT, "worktree", "prune" }, timeout_ms = 60000 }
    if fs.exists(SCR_REL) then cp.run{ argv = { "rm", "-rf", "--", SCR }, timeout_ms = 300000 } end
end
sweep()

local status_before = checkout_status()
local WT = SCR .. "/wt-" .. tostring(time.now_ms())
cp.run{ argv = { "mkdir", "-p", SCR }, timeout_ms = 10000 }
local add = cp.run{ argv = { "git", "-C", ROOT, "worktree", "add", "--detach", "--quiet", WT, "HEAD" }, timeout_ms = 600000 }
if not add.ok then
    sweep()
    verdict.emit("could-not-run:nix-deps-stability:worktree", 3, "  why: git worktree add: " .. tostring(add.stderr or add.why))
end
local WT_REL = WT:sub(#ROOT + 2)

-- every exit after this point goes through finish(): remove the worktree, then
-- prove the real checkout did not move (arm 3), then the verdict
local function finish(line, code, ...)
    sweep()
    if checkout_status() ~= status_before then
        afford("the real checkout's git status changed during the run; this check must never touch it (2818-nk9b)",
            "compare `git status` against the run; the perturbations belong under " .. SCR_REL .. " only")
        verdict.emit("violation:nix-deps-checkout-moved", 1)
    end
    for _, l in ipairs({ ... }) do log.raw(l) end
    verdict.emit(line, code)
end

-- `derivation show` for one output, reduced to (top-level drv, deps drv). Both
-- schema shapes: newer nix nests under .derivations/.inputs.drvs, older is a
-- top-level map with .inputDrvs.
local function probe(out)
    local r = nix(WT, { "derivation", "show", ".#" .. out })
    if not r.ok then return nil end
    local ok, doc = pcall(json.parse, r.stdout or "")
    if not ok or type(doc) ~= "table" then return nil end
    local drvs = doc.derivations or doc
    local keys = {}
    for k in pairs(drvs) do keys[#keys + 1] = k end
    table.sort(keys)
    local top = keys[1]
    if not top then return nil end
    local v = drvs[top]
    local inputs = {}
    for k in pairs((v.inputs and v.inputs.drvs) or {}) do inputs[#inputs + 1] = k end
    for k in pairs(v.inputDrvs or {}) do inputs[#inputs + 1] = k end
    table.sort(inputs)
    for _, k in ipairs(inputs) do
        if k:find("-deps-", 1, true) then return top, k end
    end
    return nil
end
local function probe_all(into_top, into_deps)
    for i, out in ipairs(OUTPUTS) do
        local t, d = probe(out)
        if not t then finish("skip:nix-deps-stability:nix-unusable", 0) end
        if into_top then into_top[i] = t end
        into_deps[i] = d
    end
end

-- ── ARM 1: a source-only edit ──────────────────────────────────────────────
local PERTURB = WT_REL .. "/crates/tillandsias-headless/src/main.rs"
local body = fs.read(PERTURB)
if not body then finish("skip:nix-deps-stability:no-perturbable-source", 0) end
local bt, bd = {}, {}
probe_all(bt, bd)
fs.write(PERTURB, body .. "\n// check-nix-deps-stability transient perturbation (order 765-8hc3)\n")
local at, ad = {}, {}
probe_all(at, ad)
local vacuous, churned = {}, {}
for i, out in ipairs(OUTPUTS) do
    if at[i] == bt[i] then vacuous[#vacuous + 1] = out
    elseif ad[i] ~= bd[i] then churned[#churned + 1] = out end
end
fs.write(PERTURB, body)
if #vacuous > 0 then
    finish("violation:nix-deps-probe-vacuous:" .. table.concat(vacuous, ","), 1,
        "  the perturbation did not move the top-level derivation, so this check",
        "  cannot observe source changes and its ok verdict would be meaningless.",
        "  Look at craneSrc's filter, dirty-tree handling, or an eval cache.")
end
if #churned > 0 then
    finish("violation:nix-deps-churn:" .. table.concat(churned, ","), 1,
        "  A SOURCE-ONLY change moved the crane deps derivation for the outputs",
        "  above. Every release and --ci-full --install will now cold-compile",
        "  ~1,000 dependency crates per target (10-30 min) instead of reusing",
        "  them. Usual cause: buildDepsOnly stopped going through crane's",
        "  mkDummySrc, e.g. an added preBuild/extraDummyScript, or src being",
        "  passed straight through. See order 765-8hc3.")
end

-- ── ARM 2, ORDER 1993-cver: a release version bump ─────────────────────────
-- A release runs bump-version.sh, and every crate version it rewrote landed in
-- Cargo.lock: once per release, ~15 of a 29-minute build on deps (run 41788810048).
local bump_deps = {}
probe_all(nil, bump_deps)
local version_before = fs.read(WT_REL .. "/VERSION")
-- native-argv: bump-version.sh is a bash script
local bump = cp.run{ argv = { "bash", "scripts/bump-version.sh", "--bump-build" }, cwd = WT, timeout_ms = 300000 }
local upd = bump.ok and cp.run{ argv = { "cargo", "update", "--workspace", "--offline" }, cwd = WT, timeout_ms = 600000 }
if not bump.ok or not (upd and upd.ok) then finish("skip:nix-deps-stability:version-bump-unrunnable", 0) end
if fs.read(WT_REL .. "/VERSION") == version_before then
    finish("violation:nix-deps-probe-vacuous:version-bump-did-not-move-VERSION", 1,
        "  why: the version-bump arm ran bump-version.sh but VERSION did not change, so it observed no bump",
        "  remedy: run scripts/bump-version.sh --bump-build by hand and fix why it leaves VERSION as it is")
end
local after_bump = {}
probe_all(nil, after_bump)
local bump_churn = {}
for i, out in ipairs(OUTPUTS) do
    if after_bump[i] ~= bump_deps[i] then bump_churn[#bump_churn + 1] = out end
end
if #bump_churn > 0 then
    finish("violation:nix-deps-churn-on-version-bump:" .. table.concat(bump_churn, ","), 1,
        "  why: a release version bump moved the crane deps derivation, so every release recompiles every dependency crate (1993-cver)",
        "  remedy: keep the workspace crate versions fixed and read the release version from VERSION; bump-version.sh must not write Cargo.toml")
end

finish("ok:nix-deps-stable:" .. #OUTPUTS .. " checked (source edit and version bump)", 0)
