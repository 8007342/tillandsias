-- @env PWD
-- @trace order:2222-xjgu, order:2849-7u9i
--
-- credential_plaintext_store.lua — slice 8 of porting scripts/check-credential-channel.sh to
-- Lua (coordinator ruling 2026-12-12, option b: every branch a byte-parity slice, then
-- repoint images/default/lib-common.sh ONCE at the end). The OPENING of the .sh's
-- credential_channel_verdict: the relative-store note (slice 3), then the plaintext-store
-- refusal. The .sh stays the guard; nothing calls this yet, and the driver gains no verb in
-- this slice (slices 4 and 5 edit it in open PRs).
--
-- A non-empty <common-git-dir>/.gh-credentials is a GitHub token in plaintext on durable
-- disk, which methodology/philosophy.yaml credentials_at_rest forbids on every host, so it
-- is REFUSED, not ranked, even when another channel works (2222-xjgu). The file is never
-- read: its size is asked of `test -s`, as the .sh asks `[ -s ]`. No token reaches Lua, so
-- the runner's credential env block (2847-6u6c) is not in play here.
--
-- M.verdict() returns "blocked:plaintext-credential-store", 1 with the .sh's stderr, or
-- nil when the verdict falls through to the channel arms.

local store_note = require("common.credential_store_note")
local M = {}

M.SEED_REMEDY = "    tillandsias --github-login   # the OPERATOR signs in (OS keyring); an agent never does (agents_never_sign_in)"

local function nonempty(path)
    local r = proc.run{ argv = { "test", "-s", path }, timeout_ms = 10000 }
    return r.status == "exited" and r.code == 0
end

function M.verdict()
    store_note.store_note()
    local git_dir = store_note.common_dir()
    if git_dir == nil or git_dir == "" then return nil end
    local cred_file = git_dir .. "/.gh-credentials"
    if not nonempty(cred_file) then return nil end
    log.raw("  a plaintext GitHub credential store is on disk: " .. cred_file)
    log.raw("  (contents not read). The rule: methodology/philosophy.yaml credentials_at_rest.")
    log.raw("  REMEDY (the operator; an agent neither signs in nor deletes credentials):")
    log.raw(M.SEED_REMEDY)
    for _, l in ipairs(store_note.REMOVAL) do log.raw(l) end
    log.raw("  why: a GitHub token is stored in plaintext on durable disk (credentials_at_rest forbids it on every host)")
    log.raw("  remedy: the operator signs in to the OS keyring (tillandsias --github-login), then removes the store helper and file with the two commands printed above")
    return "blocked:plaintext-credential-store", 1
end

return M
