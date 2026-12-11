-- @trace order:2777-8kch
--
-- common/git.lua — git plumbing with ONE failure meaning (triage R3/L2).
--
--   local git = require "common.git"
--   git.rev("HEAD", dir)            -> sha | false (no such ref) | nil, why
--   git.git_dir(dir)                -> path | false (not a repository) | nil, why
--   git.branch(dir)                 -> name | false (detached HEAD) | nil, why
--   git.is_ancestor(a, b, dir)      -> true | false | nil, why
--   git.ls_remote(remote, ref, dir) -> sha | false (absent on the remote) | nil, why
--   git.push(remote, src, dst, dir) -> { landed, local_sha, remote_sha, rejected } | nil, why
--   git.run(args, {cwd, timeout_ms, env, stdin}) -> a common.proc result
--
-- THE CONVENTION: `false` is git's ANSWER ("no such ref", "not a repository",
-- "detached", "not an ancestor"); `nil, why` is NO answer (git missing,
-- timed out, killed, an exit git does not use for that question). A caller
-- that writes `if not git.rev(...)` folds the two again, so branch on
-- `== false` and refuse on `== nil`.
--
-- REPOSITORY VARIABLES ARE CLEARED. GIT_DIR, GIT_WORK_TREE,
-- GIT_INDEX_FILE, GIT_OBJECT_DIRECTORY, GIT_COMMON_DIR and GIT_NAMESPACE in the
-- environment beat `-C <dir>` and cwd. The runner already scrubs them from its
-- own environment (measured), but a caller-built env (copied from a hook, a
-- fixture) carried one straight to git, so a call made
-- with cwd = A answered about repository B (a decoy). Every call
-- here unsets them; a caller that means another repo passes its dir.
--
-- A PUSH LANDS ONLY BY EQUALITY: after `git push`, git.push reads the remote
-- ref with ls-remote and compares it to the local sha it pushed. Push output
-- is never parsed: "main -> main" appears in a REJECTED push too.

local cp = require "common.proc"
local M = {}

local AMBIENT = { "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
    "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX" }

function M.run(args, opts)
    opts = opts or {}
    local argv = { "git" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    -- env_unset alone is not enough: an explicit env entry wins over it
    -- (measured 2026-12-10), so the repository variables are dropped from the
    -- caller's env too
    local e
    if opts.env then
        local drop = {}
        for _, k in ipairs(AMBIENT) do drop[k] = true end
        e = {}
        for k, v in pairs(opts.env) do if not drop[k] then e[k] = v end end
    end
    return cp.run{ argv = argv, cwd = opts.cwd, env = e, env_unset = AMBIENT,
        stdin = opts.stdin, timeout_ms = opts.timeout_ms or 120000 }
end

local function first_line(s) return text.trim(((s or "") .. "\n"):match("([^\n]*)\n") or "") end
local function nowhy(r) return nil, "git " .. (r.argv and table.concat(r.argv, " ", 2) or "") .. ": " .. tostring(r.why) end

-- rev-parse --verify --quiet: exit 1 is "no such ref", git's answer.
function M.rev(ref, dir)
    local r = M.run({ "rev-parse", "--verify", "--quiet", ref .. "^{commit}" }, { cwd = dir })
    if r.outcome == "ran" then return first_line(r.stdout) end
    if r.outcome == "failed" and r.code == 1 then return false end
    return nowhy(r)
end

-- exit 128 saying the directory is not a repository is git's answer; any other
-- 128 is not. Git has three phrasings: no .git at all ("not a git repository"),
-- and a .git FILE that is malformed ("invalid gitfile format") or points at
-- nothing ("gitfile does not point to a valid repository"). The litmus
-- committable-branch-guard-shape builds the last one (2779-h9hn).
local NOT_A_REPO = {
    "not a git repository",
    "invalid gitfile format",
    "does not point to a valid repository",
}
function M.git_dir(dir)
    local r = M.run({ "rev-parse", "--absolute-git-dir" }, { cwd = dir })
    if r.outcome == "ran" then return first_line(r.stdout) end
    if r.outcome == "failed" and r.code == 128 then
        local e = (r.stderr or ""):lower()
        for _, p in ipairs(NOT_A_REPO) do
            if e:find(p, 1, true) then return false end
        end
    end
    return nowhy(r)
end

-- symbolic-ref --quiet: exit 1 means HEAD is detached, git's answer.
function M.branch(dir)
    local r = M.run({ "symbolic-ref", "--quiet", "--short", "HEAD" }, { cwd = dir })
    if r.outcome == "ran" then return first_line(r.stdout) end
    if r.outcome == "failed" and r.code == 1 then return false end
    return nowhy(r)
end

-- merge-base --is-ancestor: 0 yes, 1 no; 128 (a bad ref) is no answer.
function M.is_ancestor(a, b, dir)
    local r = M.run({ "merge-base", "--is-ancestor", a, b }, { cwd = dir })
    if r.outcome == "ran" then return true end
    if r.outcome == "failed" and r.code == 1 then return false end
    return nowhy(r)
end

-- --exit-code: 2 is "no matching ref", git's answer.
function M.ls_remote(remote, ref, dir, timeout_ms)
    local r = M.run({ "ls-remote", "--exit-code", remote, ref }, { cwd = dir, timeout_ms = timeout_ms or 60000 })
    if r.outcome == "ran" then return (first_line(r.stdout):match("^(%x+)")) or false end
    if r.outcome == "failed" and r.code == 2 then return false end
    return nowhy(r)
end

-- push src (a ref or sha) to dst (refs/heads/<x>); landed iff ls-remote then
-- reads exactly the sha that src named.
function M.push(remote, src, dst, dir, timeout_ms)
    local sha, why = M.rev(src, dir)
    if sha == nil then return nil, why end
    if sha == false then return nil, "git push: " .. src .. " names no commit" end
    local p = M.run({ "push", remote, sha .. ":" .. dst }, { cwd = dir, timeout_ms = timeout_ms or 300000 })
    if p.outcome == "could-not-run" then return nowhy(p) end
    local rsha, rwhy = M.ls_remote(remote, dst, dir)
    if rsha == nil then return nil, rwhy end
    local res = { local_sha = sha, remote_sha = rsha or nil, landed = (rsha == sha) }
    if not res.landed then
        res.rejected = (p.outcome == "failed") and ("push exited " .. tostring(p.code) .. ": " ..
            ((p.stderr or ""):match("!%s*%[[^%]]+%][^\n]*") or first_line(p.stderr))) or "the remote does not hold the pushed sha"
    end
    return res
end

return M
