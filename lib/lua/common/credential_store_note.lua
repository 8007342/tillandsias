-- @env PWD
-- @trace order:2222-xjgu, order:1409-65d5, order:2838-hhr4
--
-- credential_store_note.lua — slice 3 of porting scripts/check-credential-channel.sh to
-- Lua (coordinator ruling 2026-12-12, option b: every branch a byte-parity slice, then
-- repoint images/default/lib-common.sh ONCE at the end). The .sh stays the guard;
-- nothing calls this yet. Four .sh functions:
--
--   M.common_dir()   _ccc_common_dir: the ABSOLUTE common git dir (one store serves
--                    every worktree, 1409-65d5), or nil outside a repo.
--   M.stamp_path()   _ccc_stamp_path: <common dir>/tillandsias-credential-verified,
--                    or ./tillandsias-credential-verified outside a repo.
--   M.store_note()   _ccc_note_relative_store_helper: the first repo-local
--                    credential.helper that is `store` or `store <args>` keeps a GitHub
--                    token in PLAINTEXT on disk (2222-xjgu, credentials_at_rest). It is
--                    named on stderr with the operator's removal lines
--                    (_ccc_store_removal_lines). It never deletes anything and never
--                    changes the verdict; it returns the helper it named, or nil.
--
-- THE CALLER'S DIRECTORY, EXPLICITLY. The .sh's git runs where the guard was called. A
-- runner child with no cwd runs at the repository root of the RUNNER's own checkout,
-- whatever the caller's directory, so outside a repo this answered the runner's
-- checkout (measured on this slice's first fixture run). Git runs in $PWD, as
-- check-version-bump-isolation.lua does; with no PWD it falls back to the runner default.
--
-- No named differences: the parity fixture holds stderr and the stamp path byte-equal.

local M = {}

local function git(args)
    local argv = { "git" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local cwd = env.get("PWD")
    return proc.run{ argv = argv, timeout_ms = 10000, cwd = (cwd ~= nil and cwd:sub(1, 1) == "/") and cwd or nil }
end

function M.common_dir()
    local r = git{ "rev-parse", "--path-format=absolute", "--git-common-dir" }
    if r.status ~= "exited" or r.code ~= 0 then return nil end
    return ((r.stdout or ""):gsub("\n+$", ""))
end

function M.stamp_path()
    return (M.common_dir() or ".") .. "/tillandsias-credential-verified"
end

-- Printed verbatim for the operator (a quoted heredoc in the .sh, so the $( ) is literal).
M.REMOVAL = {
    [[    git config --local --unset-all credential.helper '^store']],
    [[    rm -f "$(git rev-parse --path-format=absolute --git-common-dir)/.gh-credentials"]],
}

function M.store_note()
    local r = git{ "config", "--local", "--get-all", "credential.helper" }
    local all = (r.status == "exited" and r.code == 0) and (r.stdout or "") or ""
    local h
    for _, l in ipairs(text.lines(all)) do
        if l == "store" or l:sub(1, 6) == "store " then h = l; break end
    end
    if not h then return nil end
    log.raw("note:credential-helper-plaintext-store:" .. h)
    log.raw("  a store helper keeps a GitHub token in plaintext on disk (credentials_at_rest).")
    log.raw("  The operator removes it after signing in to the keyring:")
    for _, l in ipairs(M.REMOVAL) do log.raw(l) end
    return h
end

return M
