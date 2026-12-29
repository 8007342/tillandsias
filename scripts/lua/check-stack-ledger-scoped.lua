#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2702-id3t, order:1958-yfib, spec:ci-release
-- @env TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_STACK_LEDGER_SCOPED_BASE TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_PLAN_BIN TILLANDSIAS_STACK_LEDGER_CHECKER TILLANDSIAS_CARGO_METADATA
--
-- check-stack-ledger-scoped.lua — the stale stack ledger, as a ratchet scoped
-- to the candidate's own diff.
--
-- WHY: docs/credits/stack.v1.json is refreshed at each stable release
-- (1958-jyfk), so build.sh only WARNS when it is stale. That let #2065
-- (2677-abfu) add crates/tillandsias-lemonade-relay without regenerating it,
-- and every gate after printed violation:stack-ledger:stale for a change none
-- of them made. Coordinator ruling 2026-12-08: the change that adds or removes
-- a node is the one that must regenerate; trunk-wide staleness from a
-- dependency bump still only warns, so nobody else is blocked.
--
-- IN SCOPE: the diff from the gate's base to HEAD ADDS or DELETES
--   crates/<name>/Cargo.toml                    (a crate)
--   images/<name>/Containerfile*                (an image)
--   observatorium/Containerfile
-- Out of scope (edits to those files, everything else) answers ok and never
-- runs the ledger check.
--
-- Usage: tillandsias-plan script run scripts/lua/check-stack-ledger-scoped.lua [-- --base <ref>]
-- Verdicts (one line on stdout):
--   ok:stack-ledger-scoped:not-in-scope                       exit 0
--   ok:stack-ledger-scoped:fresh:<n> node change(s)           exit 0
--   refused:stack-ledger-scoped:stale:<paths>                 exit 1
--   could-not-run:stack-ledger-scoped:<why>                   exit 3

-- 2815-heta: the shared resolver, guarded. A fixture may run this decider
-- against a scratch root with no lib/lua, where require cannot load it.
local function named_plan_bin()
    local ok, fx = pcall(require, "common.fixture")
    if ok then return fx.named_plan_binary() end
    return env.get("TILLANDSIAS_PLAN_BIN") or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") -- plan-bin-env-ok: foreign-root fallback when lib/lua is absent
end
local base = env.get("TILLANDSIAS_STACK_LEDGER_SCOPED_BASE") or ""
if base == "" then base = env.get("TILLANDSIAS_GATE_DIFF_BASE") or "" end
if base == "" then base = "origin/linux-next" end
do
    local i = 1
    while i <= #(arg or {}) do
        if arg[i] == "--base" then base = arg[i + 1] or base; i = i + 1 end
        i = i + 1
    end
end

local function git(...)
    local r = proc.run{ argv = { "git", ... }, timeout_ms = 120000 }
    return r.code == 0, r.stdout or ""
end

if not git("rev-parse", "--verify", "--quiet", base .. "^{commit}") then
    io.stderr:write("  why: the base ref '" .. base .. "' does not resolve, so the candidate's diff is unknown\n"
        .. "  remedy: fetch it, or pass --base <ref>\n")
    verdict.emit("could-not-run:stack-ledger-scoped:no-base:" .. base, 3)
end

local function node_path(p)
    return p:match("^crates/[^/]+/Cargo%.toml$") or p:match("^images/[^/]+/Containerfile[^/]*$")
        or p == "observatorium/Containerfile"
end

local ok, out = git("diff", "--name-status", "--no-renames", "--diff-filter=AD", base, "HEAD")
if not ok then verdict.emit("could-not-run:stack-ledger-scoped:git-diff", 3) end
local hits = {}
for _, l in ipairs(text.lines(out)) do
    local st, p = l:match("^(%u)%s+(.+)$")
    if p and node_path(p) then hits[#hits + 1] = st .. ":" .. p end
end
table.sort(hits)
if #hits == 0 then verdict.emit("ok:stack-ledger-scoped:not-in-scope", 0) end

-- The ledger check is a Lua tool, run by the runner running this decider.
local runner = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or ""
if runner == "" then runner = named_plan_bin() or "" end
if runner == "" then
    io.stderr:write("  why: no plan binary to run build-stack-ledger.lua --check with\n"
        .. "  remedy: run through build.sh, or set TILLANDSIAS_PLAN_BIN\n")
    verdict.emit("could-not-run:stack-ledger-scoped:no-plan-binary", 3)
end
-- A fixture substitutes the checker; the gate never sets this.
local checker = env.get("TILLANDSIAS_STACK_LEDGER_CHECKER") or ""
if checker == "" then checker = "scripts/lua/build-stack-ledger.lua" end
local r = proc.run{ argv = { runner, "script", "run", checker, "--", "--check" }, timeout_ms = 600000 }
local v = text.trim(r.stdout or "")
if r.code == 0 and v:find("^ok:stack%-ledger:fresh") then
    verdict.emit("ok:stack-ledger-scoped:fresh:" .. #hits .. " node change(s)", 0)
end
if r.code == 1 and v:find("violation:stack-ledger:stale", 1, true) then
    io.stderr:write("  why: this diff adds or removes a crate or an image, and docs/credits/stack.v1.json no longer\n"
        .. "       matches its sources (1958-yfib). A node change regenerates the ledger in the same PR (2702-id3t).\n"
        .. "  remedy: tillandsias-plan script run scripts/lua/build-stack-ledger.lua, then commit docs/credits/stack.v1.json\n")
    verdict.emit("refused:stack-ledger-scoped:stale:" .. table.concat(hits, ","), 1)
end
io.stderr:write("  why: build-stack-ledger.lua --check answered rc=" .. tostring(r.code) .. " '" .. v .. "'\n")
verdict.emit("could-not-run:stack-ledger-scoped:checker", 3)
