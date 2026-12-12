-- @env PATH HOME PWD XDG_CONFIG_HOME TILLANDSIAS_CRED_AUTH_MAX_AGE TILLANDSIAS_HOST_KIND TILLANDSIAS_CCC_NO_LANE TILLANDSIAS_HOST_PUSH_HOST TILLANDSIAS_HOST_PUSH_DIR TILLANDSIAS_HOST_PUSH_PORT TILLANDSIAS_HOST_PUSH_PROJECT
-- @trace order:2827-d6pu, order:2837-5rte, order:2838-hhr4, order:2841-wg58, order:2842-hs72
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
--   2 (2837-5rte)  secret-service       lib/lua/common/credential_secret_service.lua,
--                  the .sh's _ccc_secret_service_state: not-applicable | unknown |
--                  serving | not-serving, printed as ok:credential-secret-service:<word>
--                  (exit 0, as the .sh function returns).
--   3 (2838-hhr4)  store-note | stamp-path   lib/lua/common/credential_store_note.lua,
--                  the .sh's _ccc_note_relative_store_helper (stderr note, verdict
--                  ok:credential-store-note:named|none) and _ccc_stamp_path (verdict
--                  ok:credential-stamp-path:<path>), with their helpers.
--   4 (2841-wg58)  record-pass <verdict> | reverify-report <verdict> <rc> | print-remedy
--                  lib/lua/common/credential_stamp.lua: the pass stamp, the reverify
--                  branch's died-mid-cycle report (verdict ok:credential-reverify:rc=<n>:<line>),
--                  and the seed remedy line.
--   5 (2842-hs72)  lane | with-lane <verdict> <rc>   lib/lua/common/credential_host_push_lane.lua:
--                  the host-push lane on proc.tcp_banner (verdict ok:credential-lane:rc=<n>:<line>).
--
-- Usage: tillandsias-plan script run scripts/lua/check-credential-channel.lua -- upstream-auth <src>
--        tillandsias-plan script run scripts/lua/check-credential-channel.lua -- secret-service
--        tillandsias-plan script run scripts/lua/check-credential-channel.lua -- store-note | stamp-path
--        tillandsias-plan script run scripts/lua/check-credential-channel.lua -- record-pass <verdict>
--        tillandsias-plan script run scripts/lua/check-credential-channel.lua -- reverify-report <verdict> <rc>
--        tillandsias-plan script run scripts/lua/check-credential-channel.lua -- print-remedy
--        tillandsias-plan script run scripts/lua/check-credential-channel.lua -- lane | with-lane <verdict> <rc>
-- Prints the one verdict line on stdout (diagnostics on stderr) and exits with the
-- .sh function's return code.

local a = arg or {}
if a[1] == "upstream-auth" and a[2] and a[2] ~= "" then
    local v, rc = require("common.credential_upstream_auth").verdict(a[2])
    verdict.emit(v, rc)
end
if a[1] == "secret-service" then
    -- The .sh prints a bare word; the runner requires a verdict line, so the driver
    -- says ok:credential-secret-service:<word> (D2 in the module header). The module
    -- returns the bare word, and that is what the guard will call.
    verdict.emit("ok:credential-secret-service:" .. require("common.credential_secret_service").state(), 0)
end
if a[1] == "store-note" then
    local h = require("common.credential_store_note").store_note()
    verdict.emit("ok:credential-store-note:" .. (h and "named" or "none"), 0)
end
if a[1] == "stamp-path" then
    verdict.emit("ok:credential-stamp-path:" .. require("common.credential_store_note").stamp_path(), 0)
end
if a[1] == "record-pass" and a[2] then
    require("common.credential_stamp").record_pass(a[2])
    verdict.emit("ok:credential-stamp:recorded", 0)
end
if a[1] == "reverify-report" and a[2] and tonumber(a[3]) then
    local v, rc = require("common.credential_stamp").reverify(a[2], tonumber(a[3]))
    verdict.emit("ok:credential-reverify:rc=" .. rc .. ":" .. v, 0)
end
if a[1] == "print-remedy" then
    for _, l in ipairs(require("common.credential_stamp").SEED_REMEDY) do out.line(l) end
    verdict.emit("ok:credential-print-remedy", 0)
end
if a[1] == "lane" then
    local v, rc = require("common.credential_host_push_lane").lane()
    verdict.emit("ok:credential-lane:rc=" .. rc .. ":" .. (v or ""), 0)
end
if a[1] == "with-lane" and a[2] and tonumber(a[3]) then
    local v, rc = require("common.credential_host_push_lane").with_lane(a[2], tonumber(a[3]))
    verdict.emit("ok:credential-lane:rc=" .. rc .. ":" .. (v or ""), 0)
end
log.raw("  usage: check-credential-channel.lua -- upstream-auth <src> | secret-service | store-note | stamp-path | record-pass <v> | reverify-report <v> <rc> | print-remedy | lane | with-lane <v> <rc>   (later slices add the rest; the .sh is the guard)")
verdict.emit("refused:credential-channel:usage", 2)
