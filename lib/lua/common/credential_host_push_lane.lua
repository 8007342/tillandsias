-- @env PWD HOME XDG_CONFIG_HOME TILLANDSIAS_HOST_KIND TILLANDSIAS_CCC_NO_LANE TILLANDSIAS_HOST_PUSH_HOST TILLANDSIAS_HOST_PUSH_DIR TILLANDSIAS_HOST_PUSH_PORT TILLANDSIAS_HOST_PUSH_PROJECT
-- @trace order:1456-ib6i, order:1310-rec6, order:2842-hs72
--
-- credential_host_push_lane.lua — slice 5 of porting scripts/check-credential-channel.sh
-- to Lua (coordinator ruling 2026-12-12, option b: every branch a byte-parity slice, then
-- repoint images/default/lib-common.sh ONCE at the end). The .sh stays the guard;
-- nothing calls this yet. Four .sh functions:
--
--   M.banner(port)        _ccc_lane_banner: the first 7 bytes the lane's sshd sends on
--                         127.0.0.1:<port>, bounded at 3 s, through proc.tcp_banner
--                         (2842-mnh8; the .sh used bash /dev/tcp). nil if none.
--   M.relay_state(proj)   _ccc_relay_state: the mirror's published relay-state segment
--                         (ok/none/0, broken/credential/1, ...) or "".
--   M.lane(banner)        _ccc_host_push_lane: is the host-push lane WIRED (known_hosts
--                         with a @cert-authority line, this host's key and AppRole, an
--                         sshd answering SSH-2.0) and does its upstream take a push (the
--                         mirror's upstream-auth verdict, slice 1) through a mirror that
--                         is not BROKEN? Returns line, code: 0 ok:host-push-lane:<alias>,
--                         2 with the refusal to name, 1 with no line (not wired).
--   M.with_lane(v, rc, banner)  _ccc_verdict_with_lane, given the keyring path's verdict
--                         (credential_channel_verdict, a later slice): a pass stands; a
--                         failure is replaced by a wired lane's answer (0 or 2), with the
--                         keyring's answer on stderr.
-- `banner` is injectable (default M.banner), as the .sh made _ccc_lane_banner its own
-- function "so a fixture can stand in for a listener".
--
-- NAMED DIFFERENCE D1: the .sh reads the banner with `timeout 3 bash -c 'exec 3<>/dev/tcp/
-- 127.0.0.1/<port> && head -c 7 <&3'`; here proc.tcp_banner reads at most 7 bytes within
-- 3 s, loopback only. A peer that sends fewer than 7 bytes and then holds the connection
-- open: the .sh is killed at 3 s (no banner); here the call times out (no banner). Same answer.

local upstream = require("common.credential_upstream_auth")
local note = require("common.credential_store_note")
local M = {}

local function set(name) local v = env.get(name) return (v ~= nil and v ~= "") and v or nil end
local function here() local c = env.get("PWD") return (c ~= nil and c:sub(1, 1) == "/") and c or nil end
local function run(argv) return proc.run{ argv = argv, timeout_ms = 10000, cwd = here() } end
local function ok(r) return r.status == "exited" and r.code == 0 end
local function afford(why, remedy) log.raw("  why: " .. why); log.raw("  remedy: " .. remedy) end

function M.banner(port)
    local r = proc.tcp_banner{ host = "127.0.0.1", port = tonumber(port), timeout_ms = 3000, max_bytes = 7 }
    if r.status ~= "read" then return nil end
    return r.bytes
end

function M.relay_state(project)
    local r = run{ "podman", "exec", "tillandsias-git-" .. project, "git", "-C", "/srv/git/" .. project,
        "for-each-ref", "--count=1", "--format=%(refname)", "refs/tillandsias/relay-state" }
    for _, l in ipairs(text.lines(r.stdout or "")) do
        local seg = l:match("^refs/tillandsias/relay%-state/(.*)$")
        if seg then return seg end
    end
    return ""
end

local function readable(p) return ok(run{ "test", "-r", p }) end

-- awk '/^@cert-authority/ { print $2; exit }'
local function cert_alias(kh)
    local r = run{ "cat", kh }
    for _, l in ipairs(text.lines(r.stdout or "")) do
        if l:sub(1, 15) == "@cert-authority" then
            local f = {}
            for w in l:gmatch("[^ \t]+") do f[#f + 1] = w end
            return f[2] or ""
        end
    end
    return ""
end

function M.lane(banner)
    banner = banner or M.banner
    if set("TILLANDSIAS_HOST_KIND") == "forge" then return nil, 1 end
    if (set("TILLANDSIAS_CCC_NO_LANE") or "0") == "1" then return nil, 1 end
    local host = set("TILLANDSIAS_HOST_PUSH_HOST")
    if not host then
        local r = run{ "hostname", "-s" }
        host = ((r.stdout or ""):gsub("\n+$", ""))
    end
    if host == "" then return nil, 1 end
    local dir = set("TILLANDSIAS_HOST_PUSH_DIR")
        or ((set("XDG_CONFIG_HOME") or ((env.get("HOME") or "") .. "/.config")) .. "/tillandsias/host-push")
    local kh = dir .. "/known_hosts"
    if not (readable(kh) and readable(dir .. "/" .. host .. ".ed25519") and readable(dir .. "/" .. host .. ".approle.json")) then
        return nil, 1
    end
    local alias = cert_alias(kh)
    if alias == "" then return nil, 1 end
    local port = set("TILLANDSIAS_HOST_PUSH_PORT") or "2223"
    if banner(port) ~= "SSH-2.0" then return nil, 1 end
    local project = set("TILLANDSIAS_HOST_PUSH_PROJECT")
    if not project then
        -- basename "$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")"
        local cd = note.common_dir() or ""
        local parent = cd:match("^(.*)/[^/]+/*$")
        if cd == "" then parent = "." elseif parent == "" then parent = "/" elseif not parent then parent = "." end
        project = parent == "/" and "/" or (parent:match("([^/]+)/*$") or parent)
    end
    local v = upstream.verdict("podman-exec:tillandsias-git-" .. project .. ":/srv/git/" .. project)
    if v:sub(1, 3) ~= "ok:" then return v, 2 end
    local rstate = M.relay_state(project)
    if rstate:sub(1, 7) == "broken/" then
        local cls = rstate:sub(8):match("^[^/]*")
        if cls == "credential" then
            afford("the mirror cannot relay to GitHub at the credential layer (two failing ticks), so every push through the lane is refused",
                "the operator re-seeds the GitHub token (tillandsias --github-login); the mirror recovers on its next ok tick, no restart")
        else
            afford("the mirror cannot relay to GitHub at the " .. cls .. " layer (two failing ticks), so every push through the lane is refused",
                "fix the mirror from this host: restore its connectivity to upstream (tillandsias --sync <project> shows when it answers); it recovers on the next ok tick")
        end
        return "blocked:mirror-broken:" .. cls, 2
    end
    return "ok:host-push-lane:" .. alias, 0
end

function M.with_lane(v, rc, banner)
    if rc == 0 then return v, 0 end
    local lane, lrc = M.lane(banner)
    if lrc == 0 then
        log.raw("[check-credential-channel] keyring path: " .. v .. " — pushing through the host-push lane instead (1456-ib6i)")
        return lane, 0
    elseif lrc == 2 then
        log.raw("[check-credential-channel] keyring path: " .. v .. "; the host-push lane is wired but its upstream refuses (1456-ib6i)")
        return lane, 1
    end
    return v, rc
end

return M
