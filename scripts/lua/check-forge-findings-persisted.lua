#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_FINDINGS_REMOTE_REF
-- @trace order:741-3y48, order:737-zcj5, order:743-rhr4, order:743-yej2, order:2761-h4fg
-- @trace spec:meta-orchestration
--
-- check-forge-findings-persisted.lua: refuse to let a cycle end with findings
-- that only exist on a filesystem about to be destroyed (order 741-3y48).
-- Ported from scripts/check-forge-findings-persisted.sh (2761-h4fg,
-- shell-to-lua): every verdict line and exit code is the .sh's. Its in-file
-- `fixture` mode moved to scripts/lua/test-forge-findings-persisted.lua, which
-- runs the same scenarios against this file and the pre-port .sh side by side.
--
-- WHY. On 2026-08-15 an in-forge review agent wrote three well-formed fragments
-- into plan/index.d/, the ledger accepted them, and the forge tore down: its
-- checkout is a container-local clone, ephemeral BY DESIGN, and nothing gave the
-- durable output a path off that substrate. They reached the ledger only because
-- a human happened to read stdout. A cycle cannot fix that by being careful; it
-- needs something that refuses.
--
-- WHAT COUNTS AS A FINDING: anything under plan/ (743-rhr4). The first version
-- enumerated four directories, and an in-forge review immediately filed into
-- plan/forge-improvements/proposals/ and got ok:no-findings while losing work.
-- git's ignore rules already exclude generated content, so the whole tree
-- cannot create the false alarms the negative control forbids.
--
-- THE UPSTREAM MUST BE A REMOTE-TRACKING REF (743-yej2). @{upstream} may point
-- at a LOCAL branch; trusting it made the gate green over work that lived only
-- on container-local refs. A detached HEAD or upstream-less branch in a repo
-- that HAS a remote is unproven, and for a gate unproven is a refusal.
--
-- VERDICT GRAMMAR (pinned by litmus:forge-findings-persistence-shape):
--   ^(ok:(no-findings|findings-persisted)|unpersisted:[a-z-]+(,[a-z-]+)*|skip:[a-z0-9-]+)$
--   ok:no-findings          nothing pending (filed nothing, or all of it is on the remote)
--   ok:findings-persisted   --since given, findings landed in that range, all on the remote
--   unpersisted:uncommitted / unpushed / no-remote-tracking (comma-joined when several)
--   skip:not-a-git-repo / skip:no-remote
-- Exit: 0 ok, 1 unpersisted, 3 skip, 2 usage. A GATE, not advisory: an
-- unpersisted finding is work already done being thrown away.
--
-- NEGATIVE CONTROL, the hard requirement: a cycle that files nothing prints
-- ok:no-findings and creates no artifact.
--
-- WHICH REPOSITORY. The .sh judged its caller's cwd. Here every probe is a
-- proc.run in the runner's default cwd: the repository root found from the
-- caller's cwd, else from this script's own path, or TILLANDSIAS_REPO_ROOT. A
-- forge runs it from inside its checkout, where the two are the same tree.
-- They differ in ONE case, measured on yoga 2026-12-10: run from a directory
-- outside any repository, the .sh said skip:not-a-git-repo (3) and this judges
-- the checkout the script lives in (whose findings are the ones at stake).
-- With the script outside a repository too, the runner itself answers
-- could-not-run:script-run:no-repository-root, also exit 3.
-- TWO SMALL DIFFERENCES besides: a usage error prints refused:usage on stdout
-- (the .sh printed only the usage line, on stderr; both exit 2); and the
-- .sh's in-file `fixture` mode is now test-forge-findings-persisted.lua.
--
-- Usage: tillandsias-plan script run scripts/lua/check-forge-findings-persisted.lua [-- --since <ref>]
-- Seam: TILLANDSIAS_FINDINGS_REMOTE_REF overrides the remote ref compared against.

local FINDING_PATHS = { "plan" }

local function run(argv)
    return proc.run({ argv = argv, timeout_ms = 60000 })
end
local function git(args)
    local argv = { "git" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = run(argv)
    return r.code == 0, r.stdout or ""
end

local function usage()
    log.raw("usage: check-forge-findings-persisted.sh [--since <ref>]\n")
    verdict.emit("refused:usage", 2)
end

local SINCE = ""
local args = arg or {}
local i = 1
while i <= #args do
    if args[i] == "--since" then
        SINCE = args[i + 1] or ""
        if SINCE == "" then usage() end
        i = i + 2
    else
        usage()
    end
end

if not git({ "rev-parse", "--git-dir" }) then verdict.emit("skip:not-a-git-repo", 3) end

-- Only paths that exist here: an off-Tillandsias project has none and must not
-- be told it has unpersisted findings.
local existing = {}
for _, p in ipairs(FINDING_PATHS) do
    if run({ "test", "-e", p }).code == 0 then existing[#existing + 1] = p end
end
if #existing == 0 then verdict.emit("ok:no-findings", 0) end
local function with_paths(args_)
    args_[#args_ + 1] = "--"
    for _, p in ipairs(existing) do args_[#args_ + 1] = p end
    return args_
end

local reasons = {}

-- 1. Uncommitted: anything status-visible under a finding path, tracked or not.
local _, st = git(with_paths({ "status", "--porcelain", "--untracked-files=all" }))
if text.trim(st) ~= "" then reasons[#reasons + 1] = "uncommitted" end

-- 2. Unpushed: committed, but not on a REMOTE-TRACKING ref (743-yej2).
local okb, b = git({ "symbolic-ref", "--short", "HEAD" })
local branch = okb and text.trim(b) or ""
local remote_ref = env.get("TILLANDSIAS_FINDINGS_REMOTE_REF") or ""
if remote_ref == "" and branch ~= "" then
    local oku, up = git({ "rev-parse", "--symbolic-full-name", "@{upstream}" })
    up = oku and text.trim(up) or ""
    if up:sub(1, 13) == "refs/remotes/" then remote_ref = up end
    if remote_ref == "" and git({ "rev-parse", "--verify", "--quiet", "refs/remotes/origin/" .. branch }) then
        remote_ref = "refs/remotes/origin/" .. branch
    end
end

if remote_ref == "" then
    if #reasons > 0 then verdict.emit("unpersisted:" .. table.concat(reasons, ","), 1) end
    -- A repo WITH a remote and no remote-tracking ref: persistence is unproven,
    -- which for a gate is a refusal (a detached HEAD once read as skip, exit 3).
    local _, remotes = git({ "remote" })
    if text.trim(remotes) ~= "" then verdict.emit("unpersisted:no-remote-tracking", 1) end
    -- A genuinely remote-less repo (a scratch clone, never a forge).
    verdict.emit("skip:no-remote", 3)
end

local function count(range)
    local ok, n = git(with_paths({ "rev-list", "--count", range }))
    return ok and (tonumber(text.trim(n)) or 0) or 0
end
if count(remote_ref .. "..HEAD") > 0 then reasons[#reasons + 1] = "unpushed" end
if #reasons > 0 then verdict.emit("unpersisted:" .. table.concat(reasons, ","), 1) end

-- Clean. "Filed and persisted" only when the caller supplied the cycle's start.
if SINCE ~= "" and git({ "rev-parse", "--verify", "--quiet", SINCE }) and count(SINCE .. "..HEAD") > 0 then
    verdict.emit("ok:findings-persisted", 0)
end
verdict.emit("ok:no-findings", 0)
