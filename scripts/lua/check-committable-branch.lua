-- @env PATH HOME PWD XDG_CONFIG_HOME GIT_CEILING_DIRECTORIES
-- @env GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM
-- @env GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL
-- @trace spec:meta-orchestration, order:476, order:1005-m6rz, order:1247-cbg7, order:2041-i3nk
--
-- check-committable-branch.lua — the executable Committable Branch Guard (plan
-- order 476). Ported from check-committable-branch.sh (shell-to-lua, paid by
-- 2041-i3nk); the verdict grammar, the exit codes and the stderr affordances
-- are unchanged.
--
-- Makes "Release: `main` through PR only" a check with a pass/fail exit code
-- instead of advisory prose. Breach record: commit 34e60965 — an antigravity
-- forge cycle running ON `main` pushed a ~42k-line plan/index.yaml
-- reserialization straight to origin/main (reverted via PR #81; see
-- plan/issues/main-branch-direct-push-guard-2026-07-24.md).
--
-- The checkout is committable when HEAD is on a named branch that is not
-- `main` and this host can author a commit. Detached HEAD and non-repo
-- directories fail closed: a committable cycle needs a branch it can push.
--
-- One line on stdout, matching
--   ^(ok:branch-[A-Za-z0-9._/-]+|blocked:(committable-cycle-on-main|detached-head|not-a-git-repo|no-git-identity))$
-- exit 0 (committable) or 1 (blocked). Why and remedy go to stderr.
--
--   ok:branch-<name>                   HEAD is on branch <name> (not main)
--   blocked:committable-cycle-on-main  HEAD is on main — commit/push forbidden
--   blocked:detached-head              detached HEAD — nothing to push
--   blocked:not-a-git-repo             cwd is not inside a git worktree
--   blocked:no-git-identity            `git var GIT_AUTHOR_IDENT` fails
--
-- This gates COMMITTABLE cycles only; reading on a `main` checkout is fine.
--
-- Branch: `git symbolic-ref --quiet --short HEAD` names the branch even when
-- it is unborn (fresh `git init -b main`) and fails on a detached HEAD.
--
-- Identity (1005-m6rz, measured on pirria-cachyos 2026-09-04: a host with no
-- identity ran a whole release smoke and failed only at the commit). The
-- instrument is `git var GIT_AUTHOR_IDENT`, git's own resolution — config,
-- then environment, then auto-detection — which fails exactly when a commit
-- would. That is why the git identity variables are declared @env above: the
-- runtime clears the environment, and git must see the same one the caller
-- will commit with (1428-v4tt: a forge exports them).
--
-- USAGE  tillandsias-plan script run scripts/lua/check-committable-branch.lua
--        (run from the checkout you mean to commit in; it reads $PWD)

-- 1247-cbg7: the remedy names the RULE and a command shape, never a hardcoded
-- branch: this guard runs in any project's checkout.
local function afford(why, remedy)
    io.stderr:write("  why: " .. why .. "\n  remedy: " .. remedy .. "\n")
end

-- The CALLER's directory, explicitly. Outside a checkout the runtime runs a
-- child in the plan binary's own checkout, not the caller's (measured: an
-- un-anchored port answered ok:branch-<that checkout's branch> from a plain
-- directory, where the .sh failed closed). So every git call is -C PWD, and a
-- caller with no PWD is refused as not-a-git-repo: fail closed.
local CWD = env.get("PWD") or ""

local function git(args)
    local argv = { "git", "-C", CWD }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return proc.run({ argv = argv, timeout_ms = 30000 })
end

if CWD == "" or git({ "rev-parse", "--git-dir" }).code ~= 0 then
    local pwd = CWD ~= "" and CWD or "this directory"
    afford("a committable cycle commits and pushes, and " .. pwd .. " is not inside a git checkout",
        "cd into the checkout you mean to commit in (git clone it first if there is none), then re-run this guard")
    verdict.emit("blocked:not-a-git-repo", 1)
end

local sr = git({ "symbolic-ref", "--quiet", "--short", "HEAD" })
local branch = sr.code == 0 and text.trim(sr.stdout or "") or ""
if branch == "" then
    afford("HEAD is detached, so a commit made here belongs to no branch and there is nothing to push",
        "git switch <branch> to work on an existing one, or git switch -c <topic> to keep this commit on a new one, then re-run")
    verdict.emit("blocked:detached-head", 1)
end
if branch == "main" then
    afford("main advances only through a reviewed PR merge (breach 34e60965, order 476), so no cycle commits on it directly",
        "git switch -c <topic> (or switch to this project's integration branch: see the forge's branch rules, or git branch -r), commit there, and land on main through a PR")
    verdict.emit("blocked:committable-cycle-on-main", 1)
end
if git({ "var", "GIT_AUTHOR_IDENT" }).code ~= 0 then
    io.stderr:write("  This host cannot author a commit, so it cannot claim or push.\n"
        .. "  Set an identity for this checkout (repo-local, not --global):\n"
        .. "    git config user.name  \"<name>\"\n"
        .. "    git config user.email \"<email>\"\n"
        .. "  Then re-run this guard; it is the same check git makes at commit time.\n")
    verdict.emit("blocked:no-git-identity", 1)
end
verdict.emit("ok:branch-" .. branch, 0)
