#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:git-mirror-service, spec:tillandsias-vault, spec:podman-secrets-integration, order:2785-pn35
-- @env PATH OS
--
-- test-git-mirror-vault-agent-auto-auth.lua — hermetic order-424 fixture, ported
-- from scripts/test-git-mirror-vault-agent-auto-auth.sh (retired, 2785-pn35).
--
-- A stub Vault Agent writes successive client-token generations to the same
-- sink, modelling initial auth and max_ttl re-auth. The REAL bootstrap, relay
-- and credential helper (images/git/) must complete a push with the new
-- generation without restarting the Agent process. A deliberately absent sink
-- must fail closed, then recover when auto-auth refreshes it.
--
--   1 APPROLE   AppRole material reaches tmpfs files, never Agent argv
--   2 MAX-TTL   a relay push succeeds after re-auth (USR1 sent to the BOOTSTRAP,
--               which forwards it), with the Agent not restarted
--   3 EXPIRY    an absent sink fails closed with the Agent diagnosis, then a
--               refresh recovers
--   4 ARGV      AppRole and GitHub credentials stay out of git argv; the relay
--               still resets inherited credential helpers
--   5 CURL      vault-cli delivers the token to curl through a header file,
--               never argv
--   6 SHUTDOWN  entrypoint stops the Agent before revoking, installs its EXIT
--               trap before starting it, and fails loud on a missing AppRole
--   7 HOST-PIN  the helper refuses a non-allowlisted host (naming 1118-bscs)
--               and still serves an allowlisted one (the negative control)
--
-- The process boundary the .sh had through `&` and `$!` is a launcher that
-- records its own pid and then execs the production bootstrap, so the pid this
-- fixture signals and checks is the bootstrap's, as in the .sh.
--
-- Usage: tillandsias-plan script run scripts/lua/test-git-mirror-vault-agent-auto-auth.lua
-- Verdict: ok:git-mirror-vault-agent-auto-auth:7 arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("git-mirror-vault-agent-auto-auth")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local PATH0 = env.get("PATH") or "/usr/bin:/bin"
-- Windows runs no #! script by itself, and its PATH is a ";" list (830-t4qp).
local WIN = env.get("OS") == "Windows_NT"
local function runnable(argv)
    if WIN and argv[1]:sub(1, #ROOT + 1) == ROOT .. "/" then table.insert(argv, 1, fixture.direct_shell()) end
    return argv
end

local BOOTSTRAP = ROOT .. "/images/git/vault-agent-bootstrap.sh"
local AGENT_CONFIG = ROOT .. "/images/git/vault-agent.hcl"
local HELPER = ROOT .. "/images/git/git-credential-tillandsias.sh"
local RELAY = ROOT .. "/images/git/relay-refs.sh"
local ENTRYPOINT = ROOT .. "/images/git/entrypoint.sh"
local VAULT_CLI = ROOT .. "/images/git/vault-cli.sh"
for _, p in ipairs({ BOOTSTRAP, AGENT_CONFIG, HELPER, RELAY, ENTRYPOINT, VAULT_CLI }) do
    if not fs.exists(p:sub(#ROOT + 2)) then T:refuse("required fixture input missing: " .. p) end
end

local function run(argv, o)
    o = o or {}
    return proc.run({ argv = runnable(argv), env = o.env, cwd = o.cwd, stdin = o.stdin, timeout_ms = o.timeout_ms or 60000 })
end
local REAL_GIT = fixture.which("git", not WIN and PATH0 or nil) or ""
if REAL_GIT == "" then T:refuse("no git on PATH") end

local W = T:scratch("vault-agent")
local function wpath(rel) return W.abs .. "/" .. rel end
local function wwrite(rel, body, exec)
    fs.write(W.rel .. "/" .. rel, body)
    if exec then run({ "chmod", "+x", wpath(rel) }) end
end
local function wread(rel)
    local p = W.rel .. "/" .. rel
    return fs.exists(p) and fs.read(p) or nil
end
fs.mkdir(W.rel .. "/bin"); fs.mkdir(W.rel .. "/state"); fs.mkdir(W.rel .. "/home")
wwrite("vault-approle.json", '{"role_id":"role-id-order-424","secret_id":"secret-id-order-424"}\n')

-- Stub only the official Agent process boundary. The repository bootstrap,
-- relay and credential helper remain the production implementations.
wwrite("bin/vault-agent-stub", [[#!/bin/sh
set -eu
[ "${1:-}" = "agent" ] || exit 64
case "${2:-}" in -config=*) ;; *) exit 64 ;; esac

generation=1
write_generation() {
    tmp="${VAULT_TOKEN_SINK_FILE}.tmp.$$"
    printf 'agent-token-generation-%s\n' "$generation" > "$tmp"
    chmod 0400 "$tmp"
    mv "$tmp" "$VAULT_TOKEN_SINK_FILE"
}
reauthenticate() {
    generation=$((generation + 1))
    write_generation
}
trap reauthenticate USR1
printf '%s\n' "$*" > "$VAULT_AGENT_ARGV_LOG"
write_generation
while true; do sleep 1; done
]], true)
-- The launcher: record OUR pid, then become the bootstrap (same pid), as `&`
-- plus `$!` gave the .sh.
wwrite("launch-bootstrap.sh", '#!/bin/sh\nprintf "%s" "$$" > "$1"\nshift\nexec "$@"\n', true)

local E = {
    PATH = W.abs .. "/bin" .. (WIN and ";" or ":") .. PATH0,
    HOME = W.abs .. "/home",
    REAL_GIT = REAL_GIT,
    VAULT_APPROLE_DOCUMENT = wpath("vault-approle.json"),
    VAULT_ROLE_ID_FILE = wpath("state/role-id"),
    VAULT_SECRET_ID_FILE = wpath("state/secret-id"),
    VAULT_AGENT_CONFIG = AGENT_CONFIG,
    VAULT_AGENT_BIN = wpath("bin/vault-agent-stub"),
    VAULT_TOKEN_FILE = wpath("state/client-token"),
    VAULT_TOKEN_SINK_FILE = wpath("state/client-token"),
    VAULT_AGENT_ARGV_LOG = wpath("state/agent-argv"),
    GIT_CONFIG_NOSYSTEM = "1",
    GIT_CONFIG_GLOBAL = wpath("gitconfig"),
    GIT_ARGV_LOG = wpath("state/git-argv"),
    GIT_PASSWORD_LOG = wpath("state/git-passwords"),
}

local agent = proc.spawn({ argv = runnable({ wpath("launch-bootstrap.sh"), wpath("state/bootstrap.pid"), BOOTSTRAP }),
    env = E, timeout_ms = 600000 })
local function stop_agent()
    local pid = wread("state/bootstrap.pid")
    if pid and pid ~= "" then run({ "kill", "-TERM", pid }) end
    agent:kill()
end
local function fail_out(msg)
    stop_agent()
    T:arm("setup " .. msg, false, msg)
    T:finish()
end

local function wait_for(pred, what)
    for _ = 1, 80 do
        if pred() then return true end
        run({ "sleep", "0.1" })
    end
    fail_out("timed out waiting for " .. what)
end
local function generation_is(n)
    return wait_for(function()
        return text.trim(wread("state/client-token") or "") == "agent-token-generation-" .. n
    end, "token generation 'agent-token-generation-" .. n .. "'")
end
local function alive(pid) return pid ~= nil and pid ~= "" and run({ "kill", "-0", pid }).code == 0 end
local function signal_usr1(pid) return run({ "kill", "-USR1", pid }).code == 0 end

-- 1 APPROLE
wait_for(function() return (wread("state/bootstrap.pid") or "") ~= "" end, "the bootstrap's pid")
local PID = text.trim(wread("state/bootstrap.pid"))
generation_is(1)
local argv_log = wread("state/agent-argv") or ""
T:arm("1 APPROLE AppRole material reaches tmpfs files, never Agent argv",
    text.trim(wread("state/role-id") or "") == "role-id-order-424"
        and text.trim(wread("state/secret-id") or "") == "secret-id-order-424"
        and argv_log ~= ""
        and not argv_log:find("role-id-order-424", 1, true)
        and not argv_log:find("secret-id-order-424", 1, true),
    "role-id=" .. tostring(wread("state/role-id")) .. " argv=" .. argv_log)

-- vault-cli seam used by the production helper and relay. It reads whichever
-- Agent generation is current; a missing sink models the bounded expiry gap.
wwrite("bin/vault-cli", [[#!/bin/sh
set -eu
case "${1:-}" in
    read)
        [ -s "$VAULT_TOKEN_FILE" ] || exit 2
        printf 'github-%s' "$(cat "$VAULT_TOKEN_FILE")"
        ;;
    lookup-self)
        [ -s "$VAULT_TOKEN_FILE" ] || exit 2
        ;;
    *)
        exit 4
        ;;
esac
]], true)
-- The fake transport consumes Git's real credential-helper protocol but avoids
-- external network I/O; it records only argv and the helper's password.
wwrite("bin/git", [[#!/bin/sh
set -eu
case "${1:-} ${2:-}" in
    "remote get-url")
        exec "$REAL_GIT" "$@"
        ;;
esac
case "${1:-}" in
    fetch)
        printf 'fetch %s\n' "$*" >> "$GIT_ARGV_LOG"
        exit 0
        ;;
    push)
        printf 'push %s\n' "$*" >> "$GIT_ARGV_LOG"
        credential="$(
            printf 'protocol=https\nhost=github.com\n\n' \
                | "$GIT_CONFIG_VALUE_1" get
        )"
        password="$(printf '%s\n' "$credential" | sed -n 's/^password=//p')"
        [ -n "$password" ] || exit 1
        printf '%s\n' "$password" >> "$GIT_PASSWORD_LOG"
        exit 0
        ;;
    *)
        exec "$REAL_GIT" "$@"
        ;;
esac
]], true)
wwrite("gitconfig", ""); wwrite("state/git-argv", ""); wwrite("state/git-passwords", "")

local MIRROR = wpath("mirror.git")
local GE = { PATH = PATH0, HOME = W.abs .. "/home", GIT_CONFIG_NOSYSTEM = "1", GIT_CONFIG_GLOBAL = wpath("gitconfig"),
    GIT_AUTHOR_NAME = "fixture", GIT_AUTHOR_EMAIL = "fixture@example.invalid",
    GIT_COMMITTER_NAME = "fixture", GIT_COMMITTER_EMAIL = "fixture@example.invalid" }
run({ REAL_GIT, "init", "-q", "--bare", MIRROR }, { env = GE })
run({ REAL_GIT, "-C", MIRROR, "remote", "add", "origin", "https://github.com/org/repo.git" }, { env = GE })
local EMPTY_TREE = text.trim(run({ REAL_GIT, "-C", MIRROR, "mktree" }, { env = GE, stdin = "" }).stdout or "")
local DUMMY = text.trim(run({ REAL_GIT, "-C", MIRROR, "commit-tree", EMPTY_TREE, "-m", "relay-fixture" }, { env = GE }).stdout or "")
local OID = text.trim(run({ REAL_GIT, "-C", MIRROR, "hash-object", "--stdin" }, { env = GE, stdin = "" }).stdout or "")
if EMPTY_TREE == "" or DUMMY == "" or OID == "" then fail_out("could not build the mirror's relay record") end
local RECORD = string.rep("0", #OID) .. " " .. DUMMY .. " refs/heads/main\n"

-- The relay takes its helper's PATH from GIT_CREDENTIAL_HELPER (default
-- /usr/local/bin/..., absent on a host). The script runner never passes a
-- credential-shaped NAME to a child (2029-39bt), even one holding a path, so a
-- wrapper sets it to the repo's helper and execs the production relay.
wwrite("bin/run-relay", "#!/bin/sh\nGIT_CREDENTIAL_HELPER='" .. HELPER .. "'\nexport GIT_CREDENTIAL_HELPER\nexec '"
    .. RELAY .. "' \"$@\"\n", true)
local function relay()
    local r = run({ wpath("bin/run-relay") }, { env = E, cwd = MIRROR, stdin = RECORD })
    return r.code == 0 and r.status == "exited", (r.stdout or "") .. (r.stderr or "")
end
local function last_password()
    local ls = text.lines(wread("state/git-passwords") or "")
    return ls[#ls] or ""
end

-- 2 MAX-TTL
local ok1, log1 = relay()
local first = text.lines(wread("state/git-passwords") or "")
signal_usr1(PID)
generation_is(2)
local ok2, log2 = relay()
T:arm("2 MAX-TTL a relay push succeeds after re-auth, the Agent not restarted",
    ok1 and first[1] == "github-agent-token-generation-1"
        and ok2 and last_password() == "github-agent-token-generation-2"
        and text.trim(wread("state/bootstrap.pid") or "") == PID and alive(PID),
    "relay1=" .. tostring(ok1) .. " relay2=" .. tostring(ok2) .. " last=" .. last_password()
        .. " alive=" .. tostring(alive(PID)) .. " | " .. log1:sub(-300) .. " | " .. log2:sub(-300))

-- 3 EXPIRY
run({ "rm", "-f", wpath("state/client-token") })
local okx, logx = relay()
signal_usr1(PID)
generation_is(3)
local ok3, log3 = relay()
T:arm("3 EXPIRY an absent sink fails closed with the Agent diagnosis, then a refresh recovers",
    not okx and logx:find("Vault Agent token is expired or unavailable", 1, true) ~= nil
        and ok3 and last_password() == "github-agent-token-generation-3",
    "expired-ok=" .. tostring(okx) .. " recovered=" .. tostring(ok3) .. " last=" .. last_password()
        .. " | " .. logx:sub(-300) .. " | " .. log3:sub(-300))

-- 4 ARGV
local gargv = wread("state/git-argv") or ""
local relay_src = fs.read("images/git/relay-refs.sh") or ""
T:arm("4 ARGV AppRole and GitHub credentials stay out of git argv",
    gargv ~= "" and not gargv:find("role-id-order-424", 1, true)
        and not gargv:find("secret-id-order-424", 1, true)
        and not gargv:find("github-agent-token-generation-", 1, true)
        and relay_src:find('GIT_CONFIG_VALUE_0=""', 1, true) ~= nil,
    "git-argv=" .. gargv:sub(1, 400))

-- 5 CURL
wwrite("bin/curl", [[#!/bin/sh
set -eu
printf '%s\n' "$@" > "$CURL_ARGV_LOG"
header_source=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --header)
            shift
            header_source="${1:-}"
            ;;
    esac
    shift
done
case "$header_source" in
    @*) cat "${header_source#@}" > "$CURL_HEADER_CAPTURE" ;;
    *) exit 65 ;;
esac
printf '{"data":{"ttl":3600}}\n'
]], true)
wwrite("state/ca.crt", "")
local token = text.trim(wread("state/client-token") or "")
local CE = {}
for k, v in pairs(E) do CE[k] = v end
CE.CURL_ARGV_LOG = wpath("state/curl-argv")
CE.CURL_HEADER_CAPTURE = wpath("state/curl-header")
CE.VAULT_CACERT = wpath("state/ca.crt")
CE.VAULT_ADDR = "https://vault.example.invalid:8200"
local lk = run({ VAULT_CLI, "lookup-self", "-field=ttl" }, { env = CE })
local cargv = wread("state/curl-argv") or ""
local hdr = text.lines(wread("state/curl-header") or "")
local hdr_ok = false
for _, l in ipairs(hdr) do if l == "X-Vault-Token: " .. token then hdr_ok = true end end
T:arm("5 CURL vault-cli delivers the Agent token to curl through a header file, never argv",
    token ~= "" and text.trim(lk.stdout or "") == "3600" and cargv ~= ""
        and not cargv:find(token, 1, true) and hdr_ok,
    "ttl=" .. text.trim(lk.stdout or "") .. " header-ok=" .. tostring(hdr_ok) .. " err=" .. (lk.stderr or ""):sub(-300))

stop_agent()

-- 6 SHUTDOWN (source assertions on the production entrypoint)
local ep = fs.read("images/git/entrypoint.sh") or ""
local window = ep:match("\nshutdown_git_service%(%) {\n(.-)\n}\n") or ""
local function line_of(hay, needle)
    local i = 0
    for _, l in ipairs(text.lines(hay)) do
        i = i + 1
        if l:find(needle, 1, true) then return i end
    end
end
local function line_eq(hay, exact)
    local i = 0
    for _, l in ipairs(text.lines(hay)) do
        i = i + 1
        if l == exact then return i end
    end
end
local stop_l = line_of(window, 'kill -TERM "$VAULT_AGENT_PID"')
local revoke_l = line_of(window, "vault-cli revoke-self")
local trap_l = line_of(ep, "trap 'shutdown_git_service $?' EXIT")
local start_l = line_eq(ep, "start_vault_agent")
T:arm("6 SHUTDOWN Agent stops before revoke, the EXIT trap precedes its start, a missing AppRole fails loud",
    stop_l ~= nil and revoke_l ~= nil and stop_l < revoke_l
        and trap_l ~= nil and start_l ~= nil and trap_l < start_l
        and ep:find("refusing a credentialed mirror", 1, true) ~= nil,
    ("stop=%s revoke=%s trap=%s start=%s"):format(tostring(stop_l), tostring(revoke_l), tostring(trap_l), tostring(start_l)))

-- 7 HOST-PIN (1161-42pc): the production helper must refuse a non-allowlisted
-- host, with the token never printed; the allowlisted host is the negative
-- control that keeps the refusal from passing for a helper that refuses all.
local pin = run({ HELPER, "get" }, { env = E, stdin = "protocol=https\nhost=github.example.invalid\n\n" })
run({ "chmod", "u+w", wpath("state/client-token") })  -- the Agent left it 0400, which Windows enforces
wwrite("state/client-token", "agent-token-generation-4\n")
local okh = run({ HELPER, "get" }, { env = E, stdin = "protocol=https\nhost=github.com\n\n" })
T:arm("7 HOST-PIN the helper refuses a non-allowlisted host (1118-bscs) and still serves github.com",
    pin.code ~= 0 and not (pin.stdout or ""):find("password=", 1, true)
        and (pin.stderr or ""):find("1118-bscs", 1, true) ~= nil
        and ("\n" .. (okh.stdout or "")):find("\npassword=", 1, true) ~= nil,
    "pin rc=" .. tostring(pin.code) .. " err=" .. (pin.stderr or ""):sub(-200) .. " allowlisted=" .. (okh.stdout or ""):sub(1, 60))

T:finish()
