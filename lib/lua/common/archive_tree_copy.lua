-- @trace order:2861-4m38, order:2187-9cws, order:1392-6tbs, order:2390-kivc, order:964-js34
--
-- common/archive_tree_copy.lua — the full-tree copy check-archive-answerability
-- runs its sweep and the plan crate's suite inside. Ported from the
-- BEGIN-TREE-COPY..END-TREE-COPY block of the retired .sh; every rule below
-- keeps the reason it was added.
--
--   local C = require "common.archive_tree_copy"
--   local ok, why = C.copy{ root = R, tree = T, log = L }      -- ok=true, or false + "fail detail"
--
-- Options a fixture drives: budget_kb (default 1 GiB), force_tar (skip the cp
-- fast path, as a host whose cp lacks --reflink would). M.dangling_ignored is a
-- field so a mutant can replace it.

local fixture = require "common.fixture"
local cp = require "common.proc"
local shell = require "common.shell"
local M = {}

M.BUDGET_KB = 1024 * 1024 -- 1 GiB

-- Top-level names never copied. .cache holds the local spec index (772 MB on
-- macuahuitl 2026-09-25) and metrics logs; the check reads neither, and the
-- index alone put the copy at 1107952 KB against the budget.
M.PRUNE = { "target", "target-musl", "target-guest", ".claude", ".opencode",
    "plan_tmp", "plan_tmp_bak", "node_modules", ".cache" }

local function run(argv, o)
    o = o or {}
    o.argv = argv
    o.timeout_ms = o.timeout_ms or 600000
    return cp.run(o)
end
local function is_link(p) return run{ "test", "-L", p }.outcome == "ran" end
local function exists(p) return run{ "test", "-e", p }.outcome == "ran" end

-- ORDER 2187-9cws (regressed 1392-6tbs). An IGNORED symlink whose target does
-- not exist here (a nix `result` left by another host or a WSL build) made MSYS
-- tar fail to recreate it, and the check judged nothing. Ignored files are never
-- inputs to this check, so a dangling ignored symlink is pruned on every host.
-- git lists the ignored set collapsed to directories (--directory), ~50 ms even
-- with a 60 GB .claude. Tracked symlinks are copied as before.
function M.dangling_ignored(root)
    local r = run{ "git", "-C", root, "ls-files", "-z", "-o", "-i", "--exclude-standard", "--directory" }
    local out = {}
    for p in (r.stdout or ""):gmatch("([^%z]+)") do
        p = p:gsub("/$", "")
        if is_link(root .. "/" .. p) and not exists(root .. "/" .. p) then out[#out + 1] = p end
    end
    return out
end

local function in_list(t, v)
    for _, x in ipairs(t) do if x == v then return true end end
    return false
end

-- Returns true, or false and the detail that follows "fail:<name>:".
function M.copy(o)
    local root, tree, logd = o.root, o.tree, o.log
    local budget = o.budget_kb or M.BUDGET_KB
    local prune = {}
    for _, p in ipairs(M.PRUNE) do prune[#prune + 1] = p end
    for _, p in ipairs(M.dangling_ignored(root)) do prune[#prune + 1] = p end

    -- ORDER 2390-kivc. .git/objects is NOT copied: the copy reads the live
    -- object store through objects/info/alternates. The budget counted it,
    -- loose objects and all, so whether a host had last run `git gc` decided
    -- the verdict: #1599 was evicted at 1049356 KB against 1048576 KB on a host
    -- whose .git was 851 MB, 532 MB of it loose. git only READS an alternate.
    -- A .git that is a FILE (a linked worktree) is copied as before.
    local alt = ""
    if run{ "test", "-d", root .. "/.git/objects" }.outcome == "ran" then
        -- The physical path (symlinks resolved), in the spelling a native git
        -- reads: MSYS answers /c/..., which native_path turns into C:/...
        -- native-argv: pwd -P is the only symlink-resolving probe here; native_path() fixes the MSYS spelling
        alt = fixture.native_path(text.trim(run({ "pwd", "-P" }, { cwd = root .. "/.git/objects" }).stdout or ""))
        prune[#prune + 1] = ".git/objects"
    end

    -- du is asked from INSIDE the root with `.` as the operand, exactly as tar
    -- is: the patterns are ./name-shaped and match only member names under `.`;
    -- handed an absolute path every pattern silently misses (this guard once
    -- reported 187 GB for a 188 MB copy). The two must agree on what is copied.
    local excl = {}
    for _, p in ipairs(prune) do excl[#excl + 1] = "--exclude=./" .. p end
    local du = { "du", "-sk" }
    for _, e in ipairs(excl) do du[#du + 1] = e end
    du[#du + 1] = "."
    local kb = tonumber((run(du, { cwd = root }).stdout or ""):match("^(%d+)")) or 0
    if kb > budget then
        return false, "copy-would-be-" .. kb .. "KB-over-budget-" .. budget .. "KB — refusing to fill " ..
            (o.work or tree) .. "; widen the prune list"
    end

    -- ORDER 964-js34: COPY-ON-WRITE FIRST, tar as the fallback. The tar pipe
    -- was 74% of a 40.6 s harness in a forge; `cp -a --reflink=auto` does the
    -- same job ~38x faster and is a REAL copy (extent references, not links),
    -- so the live ledger is never touched. --reflink=auto already degrades to a
    -- byte copy where extents cannot be shared; only a cp that does not know the
    -- flag at all (BSD userland) needs tar. Probed once, never assumed.
    local errs = {}
    local copied = false
    local probe = run{ "cp", "--reflink=auto", "--help" }
    if not o.force_tar and (probe.outcome == "ran" or text.contains(probe.stdout or "", "--reflink")) then
        copied = true
        local ls = run{ "ls", "-A", root }
        for entry in (ls.stdout or ""):gmatch("[^\n]+") do
            if not in_list(prune, entry) then
                if entry == ".git" and alt ~= "" then
                    -- The prune list matches top-level names; .git/objects is one level down.
                    run{ "mkdir", "-p", tree .. "/.git" }
                    for g in (run{ "ls", "-A", root .. "/.git" }.stdout or ""):gmatch("[^\n]+") do
                        if g ~= "objects" then
                            local r = run{ "cp", "-a", "--reflink=auto", root .. "/.git/" .. g, tree .. "/.git/" }
                            if r.outcome ~= "ran" then copied = false; errs[#errs + 1] = r.stderr or "" end
                        end
                    end
                else
                    local r = run{ "cp", "-a", "--reflink=auto", root .. "/" .. entry, tree .. "/" }
                    if r.outcome ~= "ran" then copied = false; errs[#errs + 1] = r.stderr or "" end
                end
            end
            if not copied then break end
        end
    end
    if not copied then
        -- Fallback: the original tar pipe. A nested entry the cp path could not
        -- copy fails over to here, where the prune list applies at every depth.
        run{ "find", tree, "-mindepth", "1", "-delete" }
        local args = { root, tree }
        for _, e in ipairs(excl) do args[#args + 1] = e end
        local r = shell.run("archive-tree-copy-tar",
            'r=$1; t=$2; shift 2\ntar -C "$r" "$@" -cf - . | tar -C "$t" -xf -\n',
            { args = args, timeout_ms = 600000 })
        errs[#errs + 1] = r.stderr or ""
        if r.outcome ~= "ran" then
            run({ "tee", logd .. "/copy.err" }, { stdin = table.concat(errs, "") })
            return false, "tree-copy-failed:see-" .. logd .. "/copy.err"
        end
    end
    run({ "tee", logd .. "/copy.err" }, { stdin = table.concat(errs, "") })

    -- The copy's object store: empty, with the live one as its alternate (2390-kivc).
    if alt ~= "" then
        local mk = run{ "mkdir", "-p", tree .. "/.git/objects/info", tree .. "/.git/objects/pack" }
        local wr = run({ "tee", tree .. "/.git/objects/info/alternates" }, { stdin = alt .. "\n" })
        if mk.outcome ~= "ran" or wr.outcome ~= "ran" then return false, "tree-copy-failed:cannot-write-the-object-alternate" end
    end
    return true
end

return M
