-- @env PWD TILLANDSIAS_HOST_KIND TILLANDSIAS_CRED_SKIP_MIRROR_PROBE TILLANDSIAS_CRED_AUTH_PROBE_URL TILLANDSIAS_CRED_SKIP_AUTH_PROBE TILLANDSIAS_CRED_AUTH_MAX_AGE
-- @trace order:659-8faj, order:756-2jnj, order:1347-r9g8, order:2846-zu9e
--
-- credential_forge_channel.lua — slice 6 of porting scripts/check-credential-channel.sh to
-- Lua (coordinator ruling 2026-12-12, option b: every branch a byte-parity slice, then
-- repoint images/default/lib-common.sh ONCE at the end). The first sub-branch of the .sh's
-- credential_channel_verdict: the FORGE channel. The .sh stays the guard; nothing calls
-- this yet, and the driver gains no verb in this slice (slices 4 and 5 edit the driver in
-- open PRs; the fixture calls M.verdict() directly).
--
-- M.verdict() returns nil when TILLANDSIAS_HOST_KIND is not "forge" (the .sh falls
-- through to the host arms). In a forge the channel is the enclave git mirror:
--   - origin (git ls-remote --get-url origin) must be git://git-*/* (per-project mirrors,
--     659-8faj) or git://tillandsias-git/* (configs from before the rename), else
--     missing:no-credential-channel, 1, with the reason on stderr;
--   - TILLANDSIAS_CRED_SKIP_MIRROR_PROBE=1 (fixture seam) skips the network: the verdict
--     source TILLANDSIAS_CRED_AUTH_PROBE_URL is consulted if set, else ok:forge-git-mirror;
--   - otherwise origin must answer `git ls-remote <origin> HEAD` within 10 s (else
--     missing, 1), and then the mirror's upstream write-authorization verdict (slice 1,
--     756-2jnj) decides, unless the emergency valve TILLANDSIAS_CRED_SKIP_AUTH_PROBE=1
--     says ok:forge-git-mirror with a loud warning.
-- Returns line, code. Git runs in $PWD (see credential_store_note.lua).

local upstream = require("common.credential_upstream_auth")
local M = {}

local function set(name) local v = env.get(name) return (v ~= nil and v ~= "") and v or nil end
local function here() local c = env.get("PWD") return (c ~= nil and c:sub(1, 1) == "/") and c or nil end

-- The .sh's `case` globs git://git-*/* and git://tillandsias-git/*: a glob `*` matches
-- any run, "/" and the empty string included, so the first is "starts git://git- and has
-- a "/" somewhere after it" and the second is a bare prefix.
local function is_mirror(u)
    if u:sub(1, 10) == "git://git-" and u:find("/", 11, true) then return true end
    return u:sub(1, 22) == "git://tillandsias-git/"
end

function M.verdict()
    if set("TILLANDSIAS_HOST_KIND") ~= "forge" then return nil end
    local r = proc.run{ argv = { "git", "ls-remote", "--get-url", "origin" }, timeout_ms = 10000, cwd = here() }
    local origin = ((r.status == "exited" and r.code == 0) and (r.stdout or "") or ""):gsub("\n+$", "")
    if not is_mirror(origin) then
        log.raw("[check-credential-channel] TILLANDSIAS_HOST_KIND=forge but origin does not resolve to the enclave git mirror (effective origin: "
            .. (origin ~= "" and origin or "<missing>")
            .. "): no usable push channel. Fix the forge gitconfig injection or provide a forge credential channel; do NOT import host credentials.")
        return "missing:no-credential-channel", 1
    end
    if (set("TILLANDSIAS_CRED_SKIP_MIRROR_PROBE") or "0") == "1" then
        local src = set("TILLANDSIAS_CRED_AUTH_PROBE_URL")
        if src then return upstream.verdict(src) end
        return "ok:forge-git-mirror", 0
    end
    local probe = proc.run{ argv = { "git", "ls-remote", origin, "HEAD" }, timeout_ms = 10000, cwd = here() }
    if probe.status == "exited" and probe.code == 0 then
        if (set("TILLANDSIAS_CRED_SKIP_AUTH_PROBE") or "0") == "1" then
            log.raw("[check-credential-channel] WARNING: TILLANDSIAS_CRED_SKIP_AUTH_PROBE=1 — upstream write authorization is UNVERIFIED; a push may still 403 (order 756-2jnj).")
            return "ok:forge-git-mirror", 0
        end
        return upstream.verdict(set("TILLANDSIAS_CRED_AUTH_PROBE_URL") or origin)
    end
    log.raw("[check-credential-channel] TILLANDSIAS_HOST_KIND=forge but the git mirror is unreachable for this checkout (git ls-remote origin failed): no usable push channel. Fix the mirror export/DNS or provide a forge credential channel; do NOT import host credentials.")
    return "missing:no-credential-channel", 1
end

return M
