#!/usr/bin/env -S tillandsias-plan script run
-- @env PWD GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
-- @trace order:1162-qbrx, order:2416-57a6, order:2923-jmxm
--
-- allocate-gate-step-prefix.lua — move a NEW gate step whose numeric prefix is
-- already taken to a free slot, AFTER the integrate and BEFORE the gate.
-- Called by scripts/land-on-platform-branch.sh and, per merged candidate and
-- train member, by scripts/land-queue.sh; runnable by hand for a hand-rolled push.
--
-- WHY. No two scripts/gate-steps.d/NNN-<order>.step files may share a prefix
-- (test-gate-step-append-no-conflict.lua, arm 7). The prefix is chosen when the
-- step is written, and another host can take it while this one's gate runs, so no
-- choice made earlier closes the race. Each collision cost a full re-gate.
--
-- WHAT IT DOES, in the CALLER's checkout. A step is ADDED when HEAD has it and
-- neither --base (the tip just integrated) nor any --exclude ref does. The file
-- lists are compared directly: `git diff --diff-filter=A` calls a step that
-- resembles one the same push deletes a rename, and never listed it (2923-jmxm).
-- In name order, an added step whose prefix another file holds moves between that
-- prefix and the next one occupied at entry: the midpoint first, then the nearest
-- free integer above it, then below. With nothing above, it starts 10 higher. Of
-- two added steps sharing a prefix the first keeps it. Published steps never move.
-- The whole plan is made before anything is renamed, so a refusal leaves the tree
-- as it was.
--
-- Usage: tillandsias-plan script run scripts/lua/allocate-gate-step-prefix.lua --
--            --base <ref> [--exclude <ref>]... [--commit | --dry-run]
-- Without --commit the renames are left staged.
--
-- Each rename prints `gate-step-prefix: <old> -> <new> (NNN taken by <other>)`.
-- Verdicts (last stdout line):
--   ok:gate-step-prefix:no-collision | reallocated:<n> | dry-run:<n>      0
--   refused:gate-step-prefix:no-gap:<file>     no free integer in between 1
--   refused:gate-step-prefix:overflow:<file>   the number would need another digit,
--                                              and 1000 sorts before 999  1
--   refused:gate-step-prefix:rename-failed | commit-failed                1
--   refused:gate-step-prefix:not-a-git-checkout | usage:<detail>          2
--   could-not-run:gate-step-prefix:git         git gave no answer         3

local G = require "common.git"
local DIR = "scripts/gate-steps.d/"

local function stop(word, code, why, remedy)
    log.raw("  why: " .. why .. "\n  remedy: " .. remedy)
    verdict.emit(word, code)
end
local function refuse(what, code, why, remedy) stop("refused:gate-step-prefix:" .. what, code, why, remedy) end
local function no_answer(why)
    stop("could-not-run:gate-step-prefix:git", 3, "git gave no answer (" .. tostring(why) .. "), so no step was judged", "fix what git reports, then re-run")
end

local base, mode, refs, i = nil, "stage", {}, 1
local USAGE = "use --base <ref> [--exclude <ref>]... [--commit | --dry-run]"
while arg[i] do
    local a = arg[i]
    if a == "--base" or a == "--exclude" then
        i = i + 1
        local v = arg[i] or ""
        if v == "" then refuse("usage:" .. a .. " <ref> is required", 2, a .. " was given no ref", USAGE) end
        if a == "--base" then base = v else refs[#refs + 1] = v end
    elseif a == "--commit" then mode = "commit"
    elseif a == "--dry-run" then mode = "dry"
    else refuse("usage:" .. a, 2, a .. " is not a flag this script takes", USAGE) end
    i = i + 1
end
if not base then
    refuse("usage:--base <ref> is required", 2, "without --base the script cannot tell which .step files this branch added",
        "pass --base <the remote tip you just integrated>, e.g. --base origin/linux-next")
end
table.insert(refs, 1, base)

local here = env.get("PWD") or ""
here = here ~= "" and require("common.fixture").native_path(here) or nil
local gd, gwhy = G.git_dir(here)
if gd == nil then no_answer(gwhy) end
if not gd then
    refuse("not-a-git-checkout", 2, "the working directory is not inside a git checkout, so there is no tree to read", "cd into the tillandsias checkout and re-run")
end
local function must(args, dir)
    local r = G.run(args, { cwd = dir })
    if r.outcome ~= "ran" then no_answer("git " .. table.concat(args, " ") .. ": " .. tostring(r.why)) end
    return r.stdout or ""
end
local TOP = text.trim(must({ "rev-parse", "--show-toplevel" }, here))

for _, r in ipairs(refs) do
    local sha, why = G.rev(r, TOP)
    if sha == nil then no_answer(why) end
    if not sha then refuse("usage:" .. r .. " does not resolve", 2, r .. " names no commit in this repository", "git fetch origin, or pass a ref that git rev-parse resolves") end
    local anc, awhy = G.is_ancestor(r, "HEAD", TOP)
    if anc == nil then no_answer(awhy) end
    if not anc then
        refuse("usage:" .. r .. " is not an ancestor of HEAD (integrate first)", 2,
            "HEAD does not contain " .. r .. ", so it cannot see the steps that ref added", "merge " .. r .. " into this branch, then re-run")
    end
end

-- The .step files of a ref: a name-sorted list and a set.
local function steps(ref)
    local list, set = {}, {}
    for _, p in ipairs(text.lines(must({ "ls-tree", "--name-only", ref, DIR }, TOP))) do
        local b = p:match("([^/]+%.step)$")
        if b then list[#list + 1] = b; set[b] = true end
    end
    table.sort(list)
    return list, set
end
local files = steps("HEAD")
local added = {}
for _, b in ipairs(files) do added[b] = true end
for _, r in ipairs(refs) do
    local _, published = steps(r)
    for b in pairs(published) do added[b] = nil end
end

-- The prefix is the digits before the first "-", zero padding included; a file
-- without one is not ordered by this scheme.
local function prefix(b) return b:match("^(%d+)%-") end
local live, entry = {}, {}   -- prefix string by name now; occupied numbers at entry
for _, b in ipairs(files) do
    local p = prefix(b)
    if p then live[b] = p; entry[#entry + 1] = tonumber(p) end
end
table.sort(entry)
local function free(n)
    for _, p in pairs(live) do if tonumber(p) == n then return false end end
    return true
end
local function first_free(from, to, by) for c = from, to, by do if free(c) then return c end end end

local moves = {}
for _, b in ipairs(files) do
    local p, other = live[b], nil
    for _, c in ipairs(added[b] and p and files or {}) do
        -- a later added step that shares the prefix moves on its own turn
        if c ~= b and live[c] == p and not (added[c] and c > b) then other = c; break end
    end
    if other then
        local n, limit, nxt, new = tonumber(p), 10 ^ #p // 1, nil, nil
        for _, e in ipairs(entry) do if e > n then nxt = e; break end end
        if nxt then
            local mid = n + (nxt - n) // 2
            new = first_free(math.max(mid, n + 1), nxt - 1, 1) or first_free(mid - 1, n + 1, -1)
            if not new then
                refuse("no-gap:" .. DIR .. b, 1, b .. " shares prefix " .. p .. " with " .. other .. " and no integer between " .. n .. " and the next occupied prefix " .. nxt .. " is free",
                    "renumber it by hand, above " .. nxt .. " if the step's place allows")
            end
        else
            new = first_free(n + 10, limit - 1, 1)
            if not new then
                refuse("overflow:" .. DIR .. b, 1, b .. " shares prefix " .. p .. " with " .. other .. " and the next slot would not fit " .. #p .. " digits (a wider prefix sorts first)",
                    "renumber it by hand")
            end
        end
        local np = ("%0" .. #p .. "d"):format(new)
        local nb = np .. b:sub(#p + 1)
        live[b] = nil; live[nb] = np
        moves[#moves + 1] = { from = DIR .. b, to = DIR .. nb, line = ("gate-step-prefix: %s -> %s (%s taken by %s)"):format(b, nb, p, other) }
    end
end

if #moves == 0 then verdict.emit("ok:gate-step-prefix:no-collision", 0) end
if mode == "dry" then
    for _, m in ipairs(moves) do out.line(m.line) end
    verdict.emit("ok:gate-step-prefix:dry-run:" .. #moves, 0)
end

local function undo(n) for k = n, 1, -1 do G.run({ "mv", "--", moves[k].to, moves[k].from }, { cwd = TOP }) end end
local function said(r) return text.trim(r.stderr ~= "" and r.stderr or r.stdout or tostring(r.why)) end
for k, m in ipairs(moves) do
    local r = G.run({ "mv", "--", m.from, m.to }, { cwd = TOP })
    if r.outcome ~= "ran" then
        undo(k - 1)
        refuse("rename-failed", 1, "git mv " .. m.from .. " " .. m.to .. ": " .. said(r), "fix what git reports, then re-run; the earlier renames were undone")
    end
end
if mode == "commit" then
    -- A child does not inherit an identity given only in the environment.
    local e, body = {}, {}
    for _, k in ipairs{ "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL" } do
        local v = env.get(k) or ""
        if v ~= "" then e[k] = v end
    end
    if G.run({ "var", "GIT_COMMITTER_IDENT" }, { cwd = TOP, env = e }).outcome ~= "ran" then
        e = { GIT_AUTHOR_NAME = "tillandsias", GIT_AUTHOR_EMAIL = "land@localhost", GIT_COMMITTER_NAME = "tillandsias", GIT_COMMITTER_EMAIL = "land@localhost" }
    end
    for _, m in ipairs(moves) do body[#body + 1] = "  " .. m.from .. " -> " .. m.to end
    local r = G.run({ "commit", "-q", "-F", "-" }, { cwd = TOP, env = e, timeout_ms = 600000, stdin = [[
land: gate-step prefix reallocated after the integrate (1162-qbrx)

The integrate brought in a step with the same numeric prefix as one this push
adds; the added step moved to a free slot between its prefix and the next
occupied one so it keeps the place its author chose. Existing steps untouched.

]] .. table.concat(body, "\n") .. "\n" })
    if r.outcome ~= "ran" then
        undo(#moves)
        refuse("commit-failed", 1, "git commit of the renames: " .. said(r), "fix what git reports, then re-run; the renames were undone")
    end
end
for _, m in ipairs(moves) do out.line(m.line) end
verdict.emit("ok:gate-step-prefix:reallocated:" .. #moves, 0)
