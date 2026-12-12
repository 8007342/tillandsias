-- @env PWD
-- @trace order:892-aw9p, order:1052-548e, order:2222-xjgu, order:2841-wg58
--
-- credential_stamp.lua — slice 4 of porting scripts/check-credential-channel.sh to Lua
-- (coordinator ruling 2026-12-12, option b: every branch a byte-parity slice, then
-- repoint images/default/lib-common.sh ONCE at the end). The .sh stays the guard;
-- nothing calls this yet.
--
--   M.SEED_REMEDY       _ccc_seed_remedy_line: the one remedy line (no plaintext store,
--                       2222-xjgu); the .sh's `print-remedy` entry prints it.
--   M.record_pass(v)    _ccc_record_pass: write "<epoch> <verdict>\n" to the stamp under
--                       the common git dir (credential_store_note.stamp_path). Never fails.
--   M.reverify(v, rc)   the stamp half of the .sh's `reverify` branch, given the final
--                       verdict and its code: a pass is stamped and returned; a failure
--                       with a non-empty stamp is the credential DYING MID-CYCLE
--                       (calmecacpilli 2026-08-25), reported on stderr with the salvage
--                       path FIRST (892-aw9p), answering blocked:credential-expired-mid-cycle
--                       and 1; any other failure is returned as it came.
-- The verdict is an INPUT: it comes from the host-push lane, whose banner read needs a
-- TCP door the runner does not have, so the lane is a later slice.
--
-- Files go through `tee` and `cat` children: the stamp lives in the CALLER's repo,
-- which fs.* (confined to the runner's repo) may not reach.
--
-- NAMED DIFFERENCE D1: the driver verbs print the .sh's stdout line as the suffix of an
-- ok:credential-...: verdict line, with the .sh's exit code as rc=<n>, because the runner
-- only emits verdict-shaped lines. The module returns the .sh's line and code unchanged.

local note = require("common.credential_store_note")
local M = {}

M.SEED_REMEDY = {
    [[    tillandsias --github-login   # the OPERATOR signs in (OS keyring); an agent never does (agents_never_sign_in)]],
}

local function here()
    local cwd = env.get("PWD")
    return (cwd ~= nil and cwd:sub(1, 1) == "/") and cwd or nil
end

function M.record_pass(v)
    local f = note.stamp_path()
    if f == "" then return end
    proc.run{ argv = { "tee", f }, stdin = os.time() .. " " .. v .. "\n", timeout_ms = 10000, cwd = here() }
end

-- `cut -d' ' -f<n>` over the file, as $( ) captures it: a line with no space is passed
-- whole, and trailing newlines are dropped.
local function cut(s, n)
    local out = {}
    for _, l in ipairs(text.lines(s)) do
        if l:find(" ", 1, true) then
            local fields = {}
            for fld in (l .. " "):gmatch("([^ ]*) ") do fields[#fields + 1] = fld end
            out[#out + 1] = fields[n] or ""
        else
            out[#out + 1] = l
        end
    end
    return ((table.concat(out, "\n")):gsub("\n+$", ""))
end

local function afford(why, remedy) log.raw("  why: " .. why); log.raw("  remedy: " .. remedy) end

function M.reverify(v, rc)
    if rc == 0 then
        M.record_pass(v)
        return v, 0
    end
    local r = proc.run{ argv = { "cat", note.stamp_path() }, timeout_ms = 10000, cwd = here() }
    local body = (r.status == "exited" and r.code == 0) and (r.stdout or "") or ""
    if body == "" then return v, rc end
    local thn, was = cut(body, 1), cut(body, 2)
    local age = (thn == "" or thn:find("[^0-9]")) and "unknown" or ((os.time() - tonumber(thn)) .. "s")
    log.raw("[check-credential-channel] THE CREDENTIAL DIED DURING THIS CYCLE.")
    log.raw("  It verified " .. age .. " ago (" .. (was ~= "" and was or "ok") .. ") and does not verify now.")
    log.raw("  This is NOT an absent channel and NOT a ref-state refusal (886-qmdz):")
    log.raw("  it worked, and then stopped. A keyring token expiring mid-cycle is the")
    log.raw("  measured shape (calmecacpilli, 2026-08-25, ~50 minutes in).")
    log.raw("  YOUR WORK IS RECOVERABLE. Do NOT discard it to get unstuck:")
    log.raw("    scripts/salvage-dirty-worktree.sh <slug>   # pushes a COPY, cannot touch the worktree")
    log.raw("  Commits already made are safe on the local branch; they need a push, not a redo.")
    log.raw("  Report blocked with the salvage ref rather than exiting clean.")
    log.raw("  REMEDY for the credential itself:")
    log.raw("    tillandsias --github-login   # the OPERATOR re-seeds; an agent never runs gh auth refresh/login (1025-a896)")
    for _, l in ipairs(M.SEED_REMEDY) do log.raw(l) end
    afford("the credential that verified at cycle start no longer pushes, so this cycle's work cannot land",
        "salvage uncommitted work first (the command above), then the operator re-seeds the GitHub token with tillandsias --github-login (device flow, so it can rotate; or --with-token); an agent never runs gh auth login/refresh (1025-a896)")
    return "blocked:credential-expired-mid-cycle", 1
end

return M
