#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:default-image, order:448, order:2741-u47a
--
-- sync-image-cheatsheets-for-commit.lua — the Lua port of
-- scripts/sync-image-cheatsheets-for-commit.sh (2741-u47a), run by the
-- pre-commit hook. The tracked images/default/cheatsheets/ copy is DERIVED from
-- the authored cheatsheets/ tree; a commit that edits cheatsheets/ and omits the
-- derived copy leaves every OTHER host unable to push (the v5 pre-push hook
-- refuses), so this re-syncs it into THIS commit. It never blocks: a missing or
-- failing stager is said loudly on stderr and the commit proceeds.
--
-- Verdict (stdout, the hook discards it):
--   skip:not-a-git-repo | skip:no-authored-cheatsheet-change
--   ok:cheatsheet-image-synced:<n derived files> | ok:cheatsheet-image-current
--   degraded:cheatsheet-image:stager-missing | degraded:cheatsheet-image:stage-failed
-- (the shell original said warn:stager-missing / warn:stage-failed; a Lua
-- verdict has no warn: prefix, and the hook reads only the exit status).

local function git(...)
    local argv = { "git" }
    for _, a in ipairs{ ... } do argv[#argv + 1] = a end
    return proc.run{ argv = argv, timeout_ms = 60000 }
end
local top = git("rev-parse", "--show-toplevel")
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.emit("skip:not-a-git-repo", 0) end

local function lines(s)
    local t = {}
    for l in (s or ""):gmatch("[^\n]+") do t[#t + 1] = l end
    return t
end
local authored = lines(git("-C", ROOT, "diff", "--cached", "--name-only", "--diff-filter=ACMRD", "--", "cheatsheets/").stdout)
if #authored == 0 then verdict.emit("skip:no-authored-cheatsheet-change", 0) end

local STAGER = ROOT .. "/scripts/stage-image-cheatsheets.sh"
if not fs.exists(STAGER) then
    log.raw("[cheatsheets] WARNING: this commit edits cheatsheets/ but " .. STAGER .. " is missing,\n"
        .. "[cheatsheets] so the tracked images/default/cheatsheets/ copy was NOT regenerated.\n"
        .. "[cheatsheets] The v5 pre-push hook will refuse EVERY host's push until it is synced.\n")
    verdict.emit("degraded:cheatsheet-image:stager-missing", 0)
end
-- Run through its own shebang (it is tracked 100755): no lib/ require, so this
-- also runs from a fixture's scratch checkout.
local staged = proc.run{ argv = { STAGER, "--stage" }, cwd = ROOT, timeout_ms = 300000 }
if staged.code ~= 0 then
    log.raw("[cheatsheets] WARNING: regenerating images/default/cheatsheets/ FAILED.\n"
        .. "[cheatsheets] This commit edits cheatsheets/, so the tracked derived copy is now stale,\n"
        .. "[cheatsheets] and the v5 pre-push hook will refuse EVERY host's push until it is synced.\n"
        .. "[cheatsheets] Remedy: scripts/stage-image-cheatsheets.sh --stage && git add -f images/default/cheatsheets\n")
    verdict.emit("degraded:cheatsheet-image:stage-failed", 0)
end
git("-C", ROOT, "add", "-f", "images/default/cheatsheets")
local synced = #lines(git("-C", ROOT, "diff", "--cached", "--name-only", "--", "images/default/cheatsheets/").stdout)
if synced > 0 then
    log.raw("[cheatsheets] " .. #authored .. " authored change(s) -> " .. synced
        .. " derived file(s) staged into this commit (order 448).\n")
    verdict.emit("ok:cheatsheet-image-synced:" .. synced, 0)
end
verdict.emit("ok:cheatsheet-image-current", 0)
