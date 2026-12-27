#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME PWD TMPDIR
-- @trace spec:meta-orchestration, order:717-3bvv, order:725-bu54, order:771-wwzi, order:1247-b46r, order:2925-winj
--
-- worktree-boundary-guard.lua — a cycle records the tree it started from and proves,
-- before it attests, that it changed nothing it did not commit. Ported from
-- scripts/meta-orchestration-worktree-guard.sh; the recorded files are the same bytes.
--
--   tillandsias-plan script run scripts/lua/worktree-boundary-guard.lua snapshot|re-snapshot|verify STATE_DIR
--
--   snapshot     record the tree of the caller's checkout in STATE_DIR, outside it
--   re-snapshot  re-anchor after landing startup dirt the cycle was licensed to land
--                (check-resumable-claim-dirt.lua said so); never to clear a refusal
--   verify       compare the tree with the record, and stamp the HEAD it was seen at
--
-- Verdicts, each refusal with its why and remedy on stderr:
--   ok:worktree-boundary:snapshot                           0
--   ok: startup boundary re-anchored                        0
--   ok: startup worktree boundary preserved                 0
--   violation:worktree-boundary:differs                     1
--   refused:worktree-boundary:<reason>                      2
--   blocked:no-snapshot-taken                               3  this cycle never snapshotted
--   blocked:boundary-superseded:<current>                   3  a later snapshot here retired it
--   blocked:boundary-state-missing:<current>                3  never a boundary of this worktree
--   could-not-run:worktree-boundary:<what>                  3  no answer, so never ok
--
-- STAMPS live in the git dir, so each linked worktree has its own (771-wwzi):
--   boundary-state     the state dir of this cycle        (finalize-cycle.sh reads it)
--   boundary-verified  the HEAD a verify last saw         (mo-full-attest.lua reads it)
--   boundary-retired   the last 20 boundaries retired here
--   mo-full-recorded   cleared by snapshot: a new cycle has recorded nothing (974-uk95)

local cp = require "common.proc"
local git = require "common.git"
local batch = require "common.argv_batch"
local native = require("common.fixture").native_path
local CMD = "tillandsias-plan script run scripts/lua/worktree-boundary-guard.lua"

local function afford(why, remedy) log.raw("  why: " .. why .. "\n  remedy: " .. remedy) end
local function unable(what, why)
    afford(why, "fix the cause above, then run the guard again; nothing was judged")
    verdict.emit("could-not-run:worktree-boundary:" .. what, 3)
end
local function refuse(reason, line, why, remedy)
    log.raw("error: " .. line)
    afford(why, remedy)
    verdict.emit("refused:worktree-boundary:" .. reason, 2)
end
local function must(argv, dir, stdin)
    local r = cp.run{ argv = argv, cwd = native(dir), stdin = stdin, timeout_ms = 120000 }
    if r.outcome ~= "ran" then unable(argv[1], table.concat(argv, " ") .. ": " .. r.why .. " " .. (r.stderr or "")) end
    return r.stdout or ""
end
local function must_git(dir, ...)
    local r = git.run({ ... }, { cwd = native(dir) })
    if r.outcome ~= "ran" then unable("git", "git " .. table.concat({ ... }, " ") .. ": " .. r.why .. " " .. (r.stderr or "")) end
    return r.stdout or ""
end
local function split0(s)
    local t = {}
    for x in s:gmatch("([^%z]+)%z") do t[#t + 1] = x end
    return t
end

local here = env.get("PWD") or ""
if here == "" then unable("cwd", "PWD is not set, so the checkout to guard is unknown") end
local function abs(p) return (p:match("^/") or p:match("^%a:[/\\]")) and p or here .. "/" .. p end

-- kinds(paths, dir): path -> "link" | "file" | "dir" | "special"; nil = missing.
local function kinds(paths, dir)
    local got, seen = {}, 0
    local arg_of, args = {}, {}
    for _, p in ipairs(paths) do
        local a = native(p)
        if not (a:match("^/") or a:match("^%a:[/\\]")) then a = "./" .. a end
        if not arg_of[a] then arg_of[a] = p; args[#args + 1] = a end
    end
    if #args == 0 then return got end
    local FIND = require("common.fixture").which("find")
    if not FIND then unable("find", "no find on PATH") end
    local failed
    for _, k in ipairs{ { "link", "-type", "l" }, { "file", "-type", "f" }, { "dir", "-type", "d" },
        { "special", "!", "-type", "l", "!", "-type", "f", "!", "-type", "d" } } do
        -- one batch at a time: the paths come before the test
        local i = 1
        while i <= #args do
            local argv, size = { FIND }, 0
            while i <= #args and size < batch.BUDGET do argv[#argv + 1] = args[i]; size = size + #args[i] + 3; i = i + 1 end
            for _, w in ipairs{ "-maxdepth", "0", table.unpack(k, 2) } do argv[#argv + 1] = w end
            argv[#argv + 1] = "-print0"
            local r = cp.run{ argv = argv, cwd = native(dir or here), timeout_ms = 60000 }
            if r.outcome == "could-not-run" then unable("find", r.why) end
            if r.outcome == "failed" then failed = r.stderr or r.why end
            for _, f in ipairs(split0(r.stdout or "")) do
                if arg_of[f] and not got[arg_of[f]] then got[arg_of[f]] = k[1]; seen = seen + 1 end
            end
        end
    end
    -- find exits 1 for a path that is not there; with nothing missing it is a fault
    if failed and seen == #args then unable("find", failed) end
    return got
end
local function kind(p) return kinds({ p })[p] end
local function read(p) return must({ "cat", native(p) }, here) end
local function read_or(p) return kind(p) == "file" and read(p) or nil end
local function line_of(p) local s = read_or(p); return s and (s:gsub("\r?\n+$", "")) end
local function write(p, body) must({ "dd", "of=" .. native(p), "status=none" }, here, body) end
local function mkdir(...)
    local argv = { "mkdir", "-p" }
    for _, d in ipairs{ ... } do argv[#argv + 1] = native(d) end
    must(argv, here)
end
-- native-argv: the stamps hold the form bash prints (finalize-cycle.sh and boundaries the
-- .sh recorded compare with it); every spawn converts it with native().
local function canon(dir) return (must({ "pwd", "-P" }, dir):gsub("\r?\n$", "")) end
local function basename(p) return p:match("([^/]+)/*$") or p end

local HASH_FIX = "then snapshot into a new directory"
-- The bytes of every dirty path, one line each, in the order of paths.z.
local function hashes(paths, dir)
    local is, files = kinds(paths, dir), {}
    for _, p in ipairs(paths) do
        if is[p] == "dir" then
            refuse("nested-repository", "dirty directory/submodule is unsupported: " .. p,
                "the guard records file bytes, and " .. p .. " is a nested repository or submodule whose state it cannot capture",
                "commit it, or move it out of the worktree, " .. HASH_FIX)
        elseif is[p] == "special" then
            refuse("special-file", "dirty special file is unsupported: " .. p,
                p .. " is a socket, fifo or device, and the guard can only record file bytes",
                "remove it or move it out of the worktree, " .. HASH_FIX)
        elseif is[p] == "file" then files[#files + 1] = p end
    end
    local r = batch.run({ "git", "hash-object", "--no-filters", "--" }, files, { cwd = native(dir), timeout_ms = 120000 })
    local oids = {}
    for o in (r.stdout or ""):gmatch("[^\n]+") do oids[#oids + 1] = o end
    if r.code ~= 0 or #oids ~= #files then
        unable("git", "git hash-object named " .. #oids .. " of " .. #files .. " files: " .. (r.stderr or ""))
    end
    local out, n = {}, 0
    for _, p in ipairs(paths) do
        if is[p] == "file" then
            n = n + 1
            out[#out + 1] = "file:" .. oids[n] .. "\n"
        elseif is[p] == "link" then
            local target = must({ "readlink", "./" .. p }, dir)
            out[#out + 1] = "symlink:" .. must({ "git", "hash-object", "--stdin" }, dir, target)
        else
            out[#out + 1] = "missing\n"
        end
    end
    return table.concat(out)
end

local PARTS = { "status.z", "paths.z", "hashes", "worktree.diff", "index.diff" }
local function capture(repo, dest)
    write(dest .. "/status.z", must_git(repo, "status", "--porcelain=v1", "-z", "--untracked-files=all"))
    -- git writes the diffs itself: they may be larger than a captured stdout can be
    must_git(repo, "diff", "--binary", "--output=" .. native(dest .. "/worktree.diff"))
    must_git(repo, "diff", "--cached", "--binary", "--output=" .. native(dest .. "/index.diff"))
    local paths = must_git(repo, "diff", "--name-only", "-z") .. must_git(repo, "diff", "--cached", "--name-only", "-z")
        .. must_git(repo, "ls-files", "--others", "--exclude-standard", "-z")
    write(dest .. "/paths.z", paths)
    write(dest .. "/hashes", hashes(split0(paths), repo))
end

-- Which paths differ, so "worktree differs" can say where. Never the verdict.
local function differing(a, b)
    local function listing(d)
        local set, hs, i = {}, {}, 0
        for l in read(d .. "/hashes"):gmatch("[^\n]+") do hs[#hs + 1] = l end
        for _, s in ipairs(split0(read(d .. "/status.z"))) do set[s] = s:match("^[ MADRCUT?!][ MADRCUT?!] (.*)$") or s end
        for _, p in ipairs(split0(read(d .. "/paths.z"))) do i = i + 1; set[p .. "\t" .. (hs[i] or "")] = p end
        return set
    end
    local x, y, names, seen = listing(a), listing(b), {}, {}
    local function add(p) if not seen[p] then seen[p] = true; names[#names + 1] = p end end
    for k, p in pairs(x) do if not y[k] then add(p) end end
    for k, p in pairs(y) do if not x[k] then add(p) end end
    table.sort(names)
    return table.concat(names, " ")
end

local function is_boundary(d)
    local k = kinds({ d .. "/repo-root", d .. "/startup/status.z" })
    return k[d .. "/repo-root"] == "file" and k[d .. "/startup/status.z"] == "file"
end
local function stamp_dir(dir)
    local gd, why = git.git_dir(native(dir))
    if gd == nil then unable("git", why) end
    return gd
end

local function load_state(asked)
    local gd = stamp_dir(here)
    local dir = abs(asked)
    local present = kind(dir .. "/.") == "dir"
    if present then
        dir = canon(dir)
        if is_boundary(dir) then return dir, (read(dir .. "/repo-root"):gsub("\r?\n$", "")) end
    end
    local current = gd and line_of(gd .. "/boundary-state")
    if not present and not current then
        -- NAME THE PROCESS FAULT (717-3bvv): a cycle that never snapshotted must not
        -- read as a stale temp path. The remedy is honest only before the work.
        if not gd then
            afford(here .. " is not inside a git checkout, so no boundary can have been recorded here",
                "run the guard from the worktree it guards")
        else
            afford("no snapshot was taken in this checkout (" .. gd .. "/boundary-state does not exist), so " .. asked
                .. " is not a boundary this cycle recorded and there is nothing to compare the tree against",
                "before the cycle changes anything, run " .. CMD .. " snapshot <a new directory outside this worktree>, then verify against that directory. If the cycle has already done work, report the skipped snapshot instead: a snapshot now would baseline the cycle's own edits")
        end
        verdict.emit("blocked:no-snapshot-taken", 3)
    end
    -- SUPERSEDED IS NOT MISSING (771-wwzi): a second snapshot in this worktree retired
    -- it. The stamp holds canonical paths, so resolve the parent of the one asked for
    -- (macOS: /var is /private/var).
    local retired = current and read_or(gd .. "/boundary-retired")
    if retired then
        local parent = dir:match("^(.*)/[^/]+/*$")
        local whole = parent and parent ~= "" and kind(parent .. "/.") == "dir" and canon(parent) .. "/" .. basename(dir)
        for l in retired:gmatch("[^\r\n]+") do
            if l == asked or l == dir or l == whole then
                log.raw("  why: a LATER snapshot in this same worktree retired the boundary you asked about, not another agent; a concurrent worktree cannot reach this stamp\n"
                    .. "    requested: " .. asked .. "\n    current:   " .. current .. "\n"
                    .. "  remedy: verify against the current boundary: " .. CMD .. " verify " .. current)
                verdict.emit("blocked:boundary-superseded:" .. current, 3)
            end
        end
    end
    if present then
        local line = "invalid boundary state: " .. dir
        local why = dir .. " has no repo-root or startup/status.z, so snapshot did not write it"
        if current and current ~= dir then
            refuse("invalid-state", line, why, "verify against the boundary this cycle recorded: " .. CMD .. " verify " .. current)
        end
        refuse("invalid-state", line, why .. ", or did not finish (a refused capture leaves it half-written)",
            "pass the directory this cycle's snapshot was given; if the snapshot was refused, clear its cause and snapshot into a new directory")
    end
    if is_boundary(current) then
        afford(asked .. " is not a boundary this worktree recorded or retired; this cycle's boundary is " .. current,
            "verify against it: " .. CMD .. " verify " .. current)
    else
        afford(asked .. " is not a boundary this worktree recorded, and this cycle's boundary " .. current .. " is gone too: something outside this guard removed it",
            "this cycle has nothing left to verify against, so report it as unverified, and snapshot into a new directory at the start of the next cycle")
    end
    verdict.emit("blocked:boundary-state-missing:" .. current, 3)
end

-- RETIRE THE PREVIOUS CYCLE'S BOUNDARY AT THE NEXT SNAPSHOT (725-bu54), not at the end
-- of its own cycle: a cycle the operator continues must be able to verify again. Only a
-- path this guard recorded, that still is a boundary, outside the worktree; and only the
-- entries a boundary is made of, so a file anyone else put there stays.
local function retire(gd, repo, keep)
    local prev = line_of(gd .. "/boundary-state")
    if not prev or prev == "" or prev == keep or not is_boundary(prev) then return end
    if (prev .. "/"):sub(1, #repo + 1) == repo .. "/" then return end
    local argv, at = { require("common.fixture").which("find") }, {}
    for _, e in ipairs{ "repo-root", "startup", "current", "tmp" } do at[#at + 1] = prev .. "/" .. e end
    local k = kinds(at)
    for _, p in ipairs(at) do if k[p] then argv[#argv + 1] = native(p) end end
    argv[#argv + 1] = "-delete"
    must(argv, here)
    cp.run{ argv = { "rmdir", native(prev) }, cwd = native(here), timeout_ms = 30000 } -- stays if it holds anything else
    local list = {}
    for l in ((read_or(gd .. "/boundary-retired") or "") .. prev):gmatch("[^\r\n]+") do list[#list + 1] = l end
    write(gd .. "/boundary-retired", table.concat(list, "\n", math.max(1, #list - 19)) .. "\n")
end

local mode, asked = arg[1], arg[2]
if not asked or asked == "" or arg[3] or not (mode == "snapshot" or mode == "re-snapshot" or mode == "verify") then
    refuse("usage", "usage: " .. CMD .. " snapshot|re-snapshot|verify STATE_DIR", "a mode and one directory are needed",
        "pass both, e.g. verify \"$boundary_dir\"")
end

if mode == "snapshot" then
    local gd = stamp_dir(here)
    if not gd then
        refuse("not-a-checkout", "not inside a git checkout: " .. here, "there is no worktree here to record", "run the guard from the worktree it guards")
    end
    local repo = canon((must_git(here, "rev-parse", "--show-toplevel"):gsub("\r?\n$", "")))
    mkdir(abs(asked))
    local state = canon(abs(asked))
    if (state .. "/"):sub(1, #repo + 1) == repo .. "/" then
        refuse("inside-worktree", "boundary state must live outside the worktree",
            state .. " is inside the worktree " .. repo .. ", so the snapshot would capture its own files as the cycle's dirt",
            "snapshot into a new directory outside this worktree, e.g. ${TMPDIR:-/tmp}/meta-orchestration-boundary.<cycle>")
    end
    if not table.is_empty(kinds({ state .. "/startup", state .. "/repo-root" })) then
        refuse("already-initialized", "boundary state already initialized: " .. state,
            state .. " already holds a boundary, and writing over it would erase the startup state it recorded",
            "snapshot into a new, empty directory. To re-anchor this one after landing startup dirt you were licensed to land, use " .. CMD .. " re-snapshot " .. state)
    end
    mkdir(state .. "/startup", state .. "/tmp")
    write(state .. "/repo-root", repo .. "\n")
    capture(repo, state .. "/startup")
    retire(gd, repo, state)
    write(gd .. "/boundary-state", state .. "\n")
    must({ "rm", "-f", gd .. "/mo-full-recorded", gd .. "/boundary-verified" }, here)
    verdict.emit("ok:worktree-boundary:snapshot", 0)
end

local state, repo = load_state(asked)
if mode == "re-snapshot" then
    mkdir(state .. "/tmp")
    capture(repo, state .. "/startup")
    verdict.emit("ok: startup boundary re-anchored", 0)
end

mkdir(state .. "/current")
capture(repo, state .. "/current")
for _, part in ipairs(PARTS) do
    local r = cp.run{ argv = { "cmp", native(state .. "/startup/" .. part), native(state .. "/current/" .. part) },
        cwd = native(here), timeout_ms = 60000 }
    if r.outcome == "could-not-run" or (r.code or 0) > 1 then unable("cmp", part .. ": " .. r.why .. " " .. (r.stderr or "")) end
    if r.code == 1 then
        log.raw("error: worktree differs from startup boundary")
        local paths = differing(state .. "/startup", state .. "/current")
        -- Never prescribe a restore command or a re-snapshot: either would hide the change.
        afford("these paths differ from the startup boundary in " .. state .. ": "
            .. (paths ~= "" and paths or "<none by path; the staged or unstaged diff differs>"),
            "if they are this cycle's own edits, commit them and verify again. If they were startup dirt, the cycle changed bytes it was not licensed to touch: put the startup bytes back (the boundary's startup/worktree.diff and index.diff hold them) or report it. Do not re-snapshot to clear this; that would baseline the change")
        verdict.emit("violation:worktree-boundary:differs", 1)
    end
end
-- WHICH head this verify saw: mo-full-attest.lua refuses a marker unless it names the
-- HEAD being attested. With no commit yet there is none, and the stamp is left empty.
local head, why = git.rev("HEAD", native(repo))
if head == nil then unable("git", why) end
write(stamp_dir(repo) .. "/boundary-verified", (head or "") .. "\n")
verdict.emit("ok: startup worktree boundary preserved", 0)
