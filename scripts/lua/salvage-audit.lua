#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_GATE_DIFF_BASE
-- @trace spec:ci-release, order:1226-jb8y, order:1227-fegu
--
-- salvage-audit.lua — which salvage/work refs on origin hold content that is
-- NOT on the target branch, and for each differing file, WHICH SIDE IS AHEAD.
-- Ported from scripts/salvage-audit.sh (deleted with this port).
--
-- Order 1226-jb8y. RUN THIS. DO NOT RETYPE THE QUERY.
--
-- WHY THIS IS A SCRIPT. 872-c9nd's salvage net saved macbookair's finished
-- work on 2026-09-16, and it sat there for hours because NOBODY QUERIED THE
-- REFS. The next attempt at a routine query got the answer wrong twice, in
-- opposite directions; every single-command shortcut answers a different
-- question:
--   ANCESTRY IS NOT INTEGRATION: a ref relayed by cherry-pick is never an
--     ancestor, yet its work is fully present.
--   THREE-DOT OVERCOUNTS: `git diff A...B` includes files A added
--     independently (six "differing" fragments were byte-identical).
--   TWO-DOT OVERCOUNTS FAR WORSE: 526, 2009 and 2061 files against a truth of
--     3, 0 and 0.
--   "DIFFERS" IS NOT "OUTSTANDING": a file the branch touched after the
--     snapshot is the branch moving on.
-- So: three-dot for the CANDIDATE set, per-file blob comparison for the REAL
-- differing set, and last-touch dates for DIRECTION.
--
-- BOTH STRANDING SURFACES BY DEFAULT (1227-fegu): salvage/* AND work/*. work/
-- is where the land tool tells a blocked host to put a gated tree.
--
-- Usage: tillandsias-plan script run scripts/lua/salvage-audit.lua -- [--branch <ref>] [--pattern <globs>] [--remote <name>]
--
-- Output: per-ref detail lines, then the verdict (grammar changed from the
-- .sh's skipped:/fail: words by coordinator ruling 2026-12-07; exit 0 on every
-- answer, as before):
--   ok:salvage-audit:<refs>r:<with>w:<files>f:branch=<b>   audited; <with> refs hold something
--   skip:salvage-audit:no-refs:<patterns>                  nothing matched
--   refused:salvage-audit:unknown-argument:<arg>           nothing was examined
--   refused:salvage-audit:missing-value:<flag>             nothing was examined
--   could-not-run:salvage-audit:bad-branch:<ref>           nothing was examined
-- Detail lines (the .sh wrote them on stderr; they are stdout now, all before
-- the verdict): a ref is indented two spaces, each differing file four, with
-- one of `ABSENT-from-<b> (ref holds it)`, `<b>-is-AHEAD (stale snapshot)`,
-- `ref-may-be-AHEAD (predates no branch edit)`.

local P = "salvage-audit"
-- The default target is the base the gate froze at its start (1592-idmu), when
-- there is one: a fetch mid-gate moves origin/linux-next under every worktree,
-- and an audit against the moved ref answers about a tree nobody is gating.
-- Outside a gate it is the live trunk. Its label stays `linux-next` either way.
local FROZEN = env.get("TILLANDSIAS_GATE_DIFF_BASE") or ""
local BRANCH, REMOTE = (FROZEN ~= "" and FROZEN or "origin/linux-next"), "origin"
local LABEL = FROZEN ~= "" and "linux-next" or nil
local PATTERNS = "refs/heads/salvage/* refs/heads/work/*"

local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--branch" or a == "--pattern" or a == "--remote" then
        if not arg[i + 1] then
            print("  " .. a .. " needs a value; nothing was examined")
            verdict.emit("refused:" .. P .. ":missing-value:" .. a, 0)
        end
        if a == "--branch" then BRANCH = arg[i + 1]
        elseif a == "--pattern" then PATTERNS = arg[i + 1]
        else REMOTE = arg[i + 1] end
        i = i + 2
    elseif a == "-h" or a == "--help" then
        print("  usage: salvage-audit.lua [--branch <ref>] [--pattern <globs>] [--remote <name>]")
        verdict.emit("skip:" .. P .. ":help", 0)
    else
        print("  nothing was examined. usage: salvage-audit.lua [--branch <ref>] [--pattern <glob>] [--remote <name>]")
        verdict.emit("refused:" .. P .. ":unknown-argument:" .. a, 0)
    end
end

-- Every git call: core.quotePath off, so a non-ASCII path compares as itself.
local function git(args, timeout)
    local argv = { "git", "-c", "core.quotePath=false" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run{ argv = argv, timeout_ms = timeout or 300000 }
    return r, (r.status == "exited" and r.code == 0)
end

local _, ok = git{ "rev-parse", "--verify", "-q", BRANCH .. "^{commit}" }
if not ok then
    print("  '" .. BRANCH .. "' does not resolve; NOTHING was compared. An empty result here would")
    print("  mean 'could not look', not 'nothing is stranded'.")
    verdict.emit("could-not-run:" .. P .. ":bad-branch:" .. BRANCH, 0)
end

-- Fetch into remote-tracking names so blob lookups work offline. A fetch
-- failure is NOT fatal: locally-known refs are still auditable.
local refs = {}
for pat in PATTERNS:gmatch("%S+") do
    local tail = pat:gsub("^refs/heads/", "")
    local _, fok = git{ "fetch", "-q", REMOTE, "+" .. pat .. ":refs/remotes/" .. REMOTE .. "/" .. tail }
    if not fok then print("  note: could not fetch " .. pat .. " from " .. REMOTE .. "; auditing locally-known refs only") end
    -- for-each-ref takes a PREFIX, not a shell glob: a trailing `/*` matches
    -- nothing and would read as "nothing is stranded" (fixture arm 1).
    local prefix = ("refs/remotes/" .. REMOTE .. "/" .. tail):gsub("/%*$", "")
    local r = git{ "for-each-ref", "--format=%(refname)", prefix }
    for _, l in ipairs(text.lines(r.stdout or "")) do
        if l ~= "" then refs[#refs + 1] = l end
    end
end
if #refs == 0 then
    print("  no refs matched: " .. PATTERNS .. ". That is a fact about the PATTERNS, not a claim")
    print("  that nothing is stranded.")
    verdict.emit("skip:" .. P .. ":no-refs:" .. PATTERNS, 0)
end

-- The branch's blobs, read once: path -> blob id.
local branch_blob = {}
do
    local r = git{ "ls-tree", "-r", "--full-tree", BRANCH }
    for _, l in ipairs(text.lines(r.stdout or "")) do
        local id, path = l:match("^%S+ %S+ (%x+)\t(.+)$")
        if id then branch_blob[path] = id end
    end
end

local branch_short = (BRANCH == FROZEN and LABEL) or BRANCH:match("([^/]+)$") or BRANCH
print("salvage-audit: branch=" .. BRANCH .. " patterns=" .. PATTERNS)
print("  ANCESTRY IS NOT USED as the integration test: a ref relayed by cherry-pick")
print("  is never an ancestor, yet its work is fully present. Content decides.")

local nrefs, nwith, nfiles = 0, 0, 0
for _, ref in ipairs(refs) do
    nrefs = nrefs + 1
    local short = ref:gsub("^refs/remotes/" .. REMOTE:gsub("%p", "%%%0") .. "/", "")
    local tip_epoch = tonumber(text.trim(git{ "log", "-1", "--format=%ct", ref }.stdout or "")) or 0
    -- STEP 1: candidates — what this ref changed since the merge base.
    local cand = {}
    for _, f in ipairs(text.lines(git{ "diff", "--name-only", BRANCH .. "..." .. ref }.stdout or "")) do
        if f ~= "" then cand[#cand + 1] = f end
    end
    local out = {}
    if #cand > 0 then
        -- STEP 2: is it REALLY different, or did the branch add the same bytes?
        local ref_blob = {}
        local argv = { "ls-tree", "-r", "--full-tree", ref, "--" }
        for _, f in ipairs(cand) do argv[#argv + 1] = f end
        for _, l in ipairs(text.lines(git(argv).stdout or "")) do
            local id, path = l:match("^%S+ %S+ (%x+)\t(.+)$")
            if id then ref_blob[path] = id end
        end
        for _, f in ipairs(cand) do
            local a, b = ref_blob[f], branch_blob[f]
            if a ~= b then
                -- STEP 3: direction. A file the BRANCH touched after this
                -- snapshot is the branch moving on, not the ref holding back.
                -- The branch's last touch of the path; for a path the branch
                -- no longer has, that is the commit that deleted it.
                local bt = tonumber(text.trim(git{ "log", "-1", "--format=%ct", BRANCH, "--", f }.stdout or "")) or 0
                if not b and bt <= tip_epoch then
                    out[#out + 1] = "    " .. f .. "  ABSENT-from-" .. branch_short .. " (ref holds it)"
                else
                    if bt > tip_epoch then
                        out[#out + 1] = "    " .. f .. "  " .. branch_short .. "-is-AHEAD (stale snapshot)"
                    else
                        out[#out + 1] = "    " .. f .. "  ref-may-be-AHEAD (predates no branch edit)"
                    end
                end
                nfiles = nfiles + 1
            end
        end
    end
    if #out > 0 then
        nwith = nwith + 1
        print("  " .. short)
        for _, l in ipairs(out) do print(l) end
    end
end

if nwith == 0 then
    print("  every ref is landed, superseded or stale — nothing outstanding.")
else
    print("  Only `ref-may-be-AHEAD` and `ABSENT` lines are candidates for a relay.")
    print("  A `" .. branch_short .. "-is-AHEAD` line means the branch moved past a stale snapshot.")
end
verdict.emit(string.format("ok:%s:%dr:%dw:%df:branch=%s", P, nrefs, nwith, nfiles, BRANCH), 0)
