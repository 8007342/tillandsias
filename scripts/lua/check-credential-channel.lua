-- @env PATH HOME TILLANDSIAS_CRED_AUTH_MAX_AGE
-- @trace order:2827-d6pu
--
-- check-credential-channel.lua — the Lua port of scripts/check-credential-channel.sh,
-- assembled slice by slice (coordinator ruling 2026-12-12: stage modules with byte
-- parity, then repoint, as cycle-metrics was). NOTHING CALLS THIS YET: the .sh is
-- the guard until the last slice repoints its callers and retires it.
--
-- Slices landed:
--   1 (2827-d6pu)  upstream-auth <src>   lib/lua/common/credential_upstream_auth.lua,
--                  the .sh's forge_upstream_auth_verdict: the git mirror's published
--                  write-authorization verdict (<src> is a git URL/path, or
--                  podman-exec:<container>:<dir> for the host lane).
--
-- Usage: tillandsias-plan script run scripts/lua/check-credential-channel.lua -- upstream-auth <src>
-- Prints the one verdict line on stdout (diagnostics on stderr) and exits with the
-- .sh function's return code.

local a = arg or {}
if a[1] == "upstream-auth" and a[2] and a[2] ~= "" then
    local v, rc = require("common.credential_upstream_auth").verdict(a[2])
    verdict.emit(v, rc)
end
log.raw("  usage: check-credential-channel.lua -- upstream-auth <src>   (later slices add the rest; the .sh is the guard)")
verdict.emit("refused:credential-channel:usage", 2)
