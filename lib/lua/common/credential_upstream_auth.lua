-- @trace order:809-w2xy, order:886-qmdz, order:1310-rec6, order:2827-d6pu
--
-- credential_upstream_auth.lua — slice 1 of porting scripts/check-credential-channel.sh
-- to Lua (coordinator ruling 2026-12-12: stage modules with byte parity, then repoint,
-- as cycle-metrics was). This is the .sh's forge_upstream_auth_verdict: read the git
-- mirror's published write-authorization verdict and turn it into one verdict line.
-- The .sh stays the guard until the last slice repoints its callers.
--
-- THE REFS: refs/tillandsias/upstream-auth/<state>[/<reason>]/<epoch>, published by
-- the mirror's probe. The NEWEST epoch wins (strictly greater; the first seen on a
-- tie). Read with `git ls-remote <src>`, or for `podman-exec:<container>:<dir>` with
-- `podman exec <container> git -C <dir> for-each-ref` (the host lane, 1310-rec6).
--
-- VERDICTS (the return value; the caller prints it), with the .sh's exit codes:
--   ok:forge-git-mirror                      0   authorized | local-only, fresh
--   blocked:upstream-auth-unpublished        1   no verdict ref (CAUSE: which podman precondition)
--   blocked:upstream-auth-stale              1   newest older than TILLANDSIAS_CRED_AUTH_MAX_AGE (900)
--   blocked:upstream-push-unauthorized       1   denied (REASON: permission|unauthenticated|sso|...)
--   blocked:upstream-no-credential           1
--   blocked:upstream-agent-unauthenticated   1
--   blocked:upstream-auth-error              1   any other state
-- Every diagnostic goes to STDERR, byte-for-byte the .sh's (the messages below were
-- extracted from it by script, not retyped; test-credential-upstream-auth-parity.lua
-- holds them equal).
--
-- NAMED DIFFERENCE D1: the .sh bounds each probe with timeout(1)/gtimeout(1) and,
-- with neither (a stock Mac), refuses to run it and prints a coreutils remedy. The
-- runner bounds a child itself, so here there is nothing to refuse.

local M = {}

local MSG = {
    [1] = [==[[check-credential-channel] The git mirror is reachable but publishes NO upstream write-authorization verdict (refs/tillandsias/upstream-auth/*). Authorization is UNPROVEN, so worker drain must not start (order 756-2jnj).]==],
    [2] = [==[[check-credential-channel] CAUSE: the running mirror image carries NO probe-upstream-auth, so it CANNOT publish a verdict. If this host runs a published release older than the probe, rebuilding the container does NOT help — the tray rebuilds the image from the assets embedded in the installed binary and overwrites any hand-built image (order 783-6rik). Remedy: install a build/release that contains images/git/probe-upstream-auth.sh. Note the mirror relay still ACCEPTS pushes, so this blocks worker drain, not fail-loud bookkeeping.]==],
    [3] = [==[[check-credential-channel] CAUSE: PRECONDITION 3 (service). The mirror container is RUNNING and its image HAS probe-upstream-auth, so the probe exists and is not publishing — it is failing or has not run. Remedy: inspect the tillandsias-git container logs; if it still publishes nothing, repair the mirror's Vault GitHub token. Do NOT rebuild the image; it is not the missing link.]==],
    [4] = [==[[check-credential-channel] CAUSE: PRECONDITION 2 (container). A tillandsias-git container EXISTS but is not running: ${_ccc_detail}. A stopped service publishes nothing. Remedy: start it and read its exit reason; rebuilding the image will not start a container.]==],
    [5] = [==[[check-credential-channel] CAUSE: PRECONDITION 2 (container). The image ${_ccc_detail} exists but there is NO tillandsias-git container in this stack, running or exited. The chain is: no container -> no service -> no probe run -> no refs, and rebuilding the image cannot affect any link in it (order 798-c4mq, measured on macuahuitl where the image was two days NEWER than the probe and carried it byte-for-byte). Remedy: bring the stack up so the mirror service is created.]==],
    [6] = [==[[check-credential-channel] CAUSE: PRECONDITION 1 (image). No tillandsias-git image exists on this host at all, so no mirror container can be created. Remedy: build or install one, then bring the stack up.]==],
    [7] = [==[[check-credential-channel] CAUSE: podman is not on PATH here, so none of the three preconditions (image built / container created / service healthy) can be inspected. This says nothing about the mirror.]==],
    [8] = [==[[check-credential-channel] CAUSE: could not determine which precondition is unmet (image built / container created / service healthy). Inspect podman state directly rather than assuming staleness.]==],
    [9] = { [==[the mirror has published no upstream write-authorization verdict, so whether a push can land is unproven]==], [==[bring the stack up so the mirror container exists and runs its probe (the CAUSE line above names the missing precondition), then re-run this guard]==] },
    [10] = [==[[check-credential-channel] The mirror's upstream write-authorization verdict is ${age}s old (max ${max_age}s). A stale 'authorized' proves nothing about the CURRENT token epoch — the 2026-08-15 loss happened exactly because authorization was assumed rather than fresh. Check the mirror's probe loop (images/git/entrypoint.sh) before draining workers.]==],
    [11] = { [==[the mirror's newest authorization verdict is older than TILLANDSIAS_CRED_AUTH_MAX_AGE, and a stale 'authorized' proves nothing about the current token]==], [==[check the mirror's reconcile/probe loop (a running lane refreshes it every tick), then re-run; do not drain workers on a stale verdict]==] },
    [12] = [==[[check-credential-channel] The mirror is reachable but upstream currently REFUSES its credential (mirror-published verdict: denied). This is the 2026-08-15 403 state: a push at end of cycle WILL fail, so stop BEFORE worker drain. Fix the GitHub credential in Vault (secret/github/token) or its repo permission; do NOT import host credentials.]==],
    [13] = [==[[check-credential-channel] REASON=permission — upstream ACCEPTED the credential and then refused the write. Check in THIS ORDER, because the fleet has already been caught by the first one: (1) IS THE TOKEN EXPIRED? On 2026-08-15 the refusal read 'Permission to 8007342/tillandsias.git denied to 8007342' and the cause was an EXPIRED PAT (809-w2xy, operator, 2026-08-19) — so 'permission denied' here does NOT mean the scope is wrong. (2) Does the token carry repo write to 8007342/tillandsias? (3) Is the account still a collaborator? Renew at github.com/settings/tokens, then re-seed Vault secret/github/token; do NOT import host credentials.]==],
    [14] = [==[[check-credential-channel] REASON=unauthenticated — upstream did not accept the credential AS a credential (401 / 'Authentication failed' / no username). This is a MISSING or MALFORMED token rather than an insufficient one, so widening scopes will not help: re-seed Vault secret/github/token with a valid PAT.]==],
    [15] = [==[[check-credential-channel] REASON=sso — the organization enforces SAML single sign-on and this token has not been AUTHORIZED for it. The token may be valid and correctly scoped: authorize it for the org at github.com/settings/tokens (Configure SSO). Renewing or rescoping without authorizing will change nothing. NOTE: this class has never been observed on this fleet; it is classified from GitHub's documented wording, so if you are reading it, capture the upstream message on 809-w2xy.]==],
    [16] = [==[[check-credential-channel] REASON is unavailable: this mirror publishes the pre-809-w2xy verdict shape (denied/<epoch>, no reason segment), so WHICH refusal it hit is unknown from here. Read the mirror's [upstream-auth] log for the upstream message, and note the mirror image predates the reason-carrying probe.]==],
    [17] = [==[[check-credential-channel] REASON=$best_reason — not a reason this guard knows. The mirror is newer than this checkout's guard; read the mirror's [upstream-auth] log for the upstream message.]==],
    [18] = { [==[GitHub refused the mirror's credential (the REASON line above says how)]==], [==[the operator re-seeds the GitHub token with tillandsias --github-login (device flow, so it can rotate; or --with-token); an agent never runs gh auth login/refresh (1025-a896); for reason=sso, authorize the token for the org instead]==] },
    [19] = [==[[check-credential-channel] The mirror is reachable but has NO upstream credential readable from Vault (mirror-published verdict: no-credential). A push would fail with 'run GitHub Login' — stop BEFORE worker drain and restore the Vault-provided GitHub token.]==],
    [20] = { [==[the mirror reached Vault and Vault holds no GitHub token, so every push would fail]==], [==[the operator re-seeds the GitHub token with tillandsias --github-login (device flow, so it can rotate; or --with-token); an agent never runs gh auth login/refresh (1025-a896)]==] },
    [21] = [==[[check-credential-channel] The mirror is reachable but its OWN Vault client token is dead (mirror-published verdict: agent-unauthenticated), so it cannot read ANY credential and the GitHub token's state is UNKNOWN. Do NOT run GitHub Login — that repairs a different failure. Inspect the mirror's [vault-agent] log: if its AppRole login is failing with 'invalid role or secret ID', the SecretID was destroyed while this mirror kept running (order 828-k3mq) and the fix is to recreate the mirror, not to touch the GitHub credential. Repeated failed logins also trip Vault's user-lockout, so quiesce the retry loop before re-issuing anything.]==],
    [22] = { [==[the mirror's own Vault client token is dead, so it cannot read any credential; the GitHub token's state is unknown]==], [==[read the mirror's [vault-agent] log; a failing AppRole login means recreate the mirror (relaunch the lane), NOT GitHub Login]==] },
    [23] = [==[[check-credential-channel] The mirror's upstream write-authorization probe could not run: the mirror has NO LOCAL HEADS to probe with, so it is unseeded or its seed fetch is failing — this is NOT a network failure and NOT a credential refusal. Authorization is unproven and will stay unproven until the mirror seeds. Read the mirror's seed log for an UPSTREAM AUTH REFUSED line (777-i7hf) before touching any credential.]==],
    [24] = [==[[check-credential-channel] The mirror's upstream write-authorization probe could not run: a head exists but does not RESOLVE, which is a damaged mirror rather than an unseeded one. Authorization is unproven; inspect the mirror's object store rather than the credential.]==],
    [25] = [==[[check-credential-channel] The mirror's upstream write-authorization probe reported '$best_state' — the advertisement was attempted and its output matched no known authorization token, so this reads as a network or transport failure. Authorization is unproven; stop BEFORE worker drain and inspect the mirror's [upstream-auth] log.]==],
    [26] = [==[[check-credential-channel] The mirror's upstream write-authorization probe reported '$best_state' — it could not determine authorization (network/transport failure?). Authorization is unproven; stop BEFORE worker drain and inspect the mirror's [upstream-auth] log.]==],
    [27] = { [==[the mirror's authorization probe could not decide (unseeded, damaged or unreachable), so authorization is unproven]==], [==[read the mirror's [upstream-auth] and seed logs for the cause named above, fix that, then re-run; do not touch the credential first]==] },
}
M.MSG = MSG

local PREFIX = "refs/tillandsias/upstream-auth/"

local function run(argv, timeout_ms) return proc.run{ argv = argv, timeout_ms = timeout_ms or 10000 } end
local function first_line(s) return ((s or ""):match("^[^\n]*")) or "" end
-- the .sh's interpolations, filled exactly where the text names them
local function fill(s, v)
    return (s:gsub("%${age}", v.age or ""):gsub("%${max_age}", v.max_age or ""):gsub("%${_ccc_detail}", v.detail or "")
        :gsub("%$best_state", v.state or ""):gsub("%$best_reason", v.reason or ""))
end
local function say(i, v) log.raw(fill(MSG[i], v or {})) end
local function afford(i, v) local a = MSG[i]; log.raw("  why: " .. fill(a[1], v or {})); log.raw("  remedy: " .. fill(a[2], v or {})) end

-- `<sha> <refname>` lines -> newest { state, reason, epoch } or nil
function M.newest(lines)
    local best
    for _, l in ipairs(text.lines(lines or "")) do
        local refname = l:match("^%s*%S+%s+(.-)%s*$")      -- `read -r _sha refname`
        if refname and refname ~= "" and refname:sub(1, #PREFIX) == PREFIX then
            local rest = refname:sub(#PREFIX + 1)
            local state = rest:match("^[^/]*")
            local epoch = rest:match("[^/]*$")
            local middle = rest:find("/", 1, true) and rest:sub(rest:find("/", 1, true) + 1) or rest
            middle = middle:match("^(.*)/[^/]*$") or middle
            local reason = (middle ~= rest and middle ~= epoch) and middle or ""
            if epoch:match("^%d+$") and state ~= "" then
                local e = tonumber(epoch)
                if not best or e > best.epoch then best = { state = state, reason = reason, epoch = e } end
            end
        end
    end
    return best
end

local function read_lines(src)
    local spec = src:match("^podman%-exec:(.*)$")
    if spec then
        local ctr, dir = spec:match("^([^:]*):(.*)$")
        if not ctr then ctr, dir = spec, spec end
        return run{ "podman", "exec", ctr, "git", "-C", dir, "for-each-ref", "--format=%(objectname) %(refname)", PREFIX }.stdout or ""
    end
    return run{ "git", "ls-remote", src, PREFIX .. "*" }.stdout or ""
end

-- which of the three preconditions (image / container / service) is unmet
local function podman_state()
    local probe = run{ "podman", "--version" }
    -- raw proc.run reports a program that is not on PATH as status=spawn_failed (`command -v podman` in the .sh)
    if probe.status == "spawn_failed" then return "no-podman", "" end
    local running = first_line(run{ "podman", "ps", "--filter", "name=tillandsias-git", "--format", "{{.Image}}" }.stdout)
    local any = first_line(run{ "podman", "ps", "-a", "--filter", "name=tillandsias-git", "--format", "{{.Names}} {{.Status}}" }.stdout)
    local img = ""
    for _, l in ipairs(text.lines(run{ "podman", "images", "--format", "{{.Repository}}:{{.Tag}}" }.stdout or "")) do
        if l:find("tillandsias-git", 1, true) then img = l; break end
    end
    if running ~= "" then
        local ls = run({ "podman", "run", "--rm", "--entrypoint", "ls", running, "/usr/local/share/git-service/" }, 120000).stdout or ""
        for _, l in ipairs(text.lines(ls)) do
            if l:sub(1, 19) == "probe-upstream-auth" then return "running-probe-present", "" end
        end
        return "running-probe-absent", ""
    elseif any ~= "" then return "container-stopped", any
    elseif img ~= "" then return "image-only", img
    end
    return "no-image", ""
end

local CAUSE = { ["running-probe-absent"] = 2, ["running-probe-present"] = 3, ["container-stopped"] = 4,
    ["image-only"] = 5, ["no-image"] = 6, ["no-podman"] = 7 }
local REASON = { permission = 13, unauthenticated = 14, sso = 15, [""] = 16 }
local ERROR_REASON = { ["no-local-heads"] = 23, ["unresolvable-head"] = 24, transport = 25 }

-- the .sh's forge_upstream_auth_verdict(src): -> verdict line, exit code
function M.verdict(src, now)
    local best = M.newest(read_lines(src))
    if not best then
        local state, detail = podman_state()
        say(1); say(CAUSE[state] or 8, { detail = detail }); afford(9)
        return "blocked:upstream-auth-unpublished", 1
    end
    local v = { state = best.state, reason = best.reason }
    now = now or os.time()
    local age = now - best.epoch
    local max_age = tonumber(env.get("TILLANDSIAS_CRED_AUTH_MAX_AGE") or "") or 900
    if age > max_age then
        v.age, v.max_age = tostring(age), tostring(max_age)
        say(10, v); afford(11, v)
        return "blocked:upstream-auth-stale", 1
    end
    local s = best.state
    if s == "authorized" or s == "local-only" then return "ok:forge-git-mirror", 0 end
    if s == "denied" then
        say(12, v); say(REASON[best.reason] or 17, v); afford(18, v)
        return "blocked:upstream-push-unauthorized", 1
    end
    if s == "no-credential" then say(19, v); afford(20, v); return "blocked:upstream-no-credential", 1 end
    if s == "agent-unauthenticated" then say(21, v); afford(22, v); return "blocked:upstream-agent-unauthenticated", 1 end
    say(ERROR_REASON[best.reason] or 26, v); afford(27, v)
    return "blocked:upstream-auth-error", 1
end

return M
