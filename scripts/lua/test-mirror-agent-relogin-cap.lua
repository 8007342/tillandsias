#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:git-mirror-service, spec:tillandsias-vault, order:2568-k3yk, order:2854-k636
-- @env PATH OS
--
-- test-mirror-agent-relogin-cap.lua — hermetic fixture for 2568-k3yk, ported
-- from scripts/test-mirror-agent-relogin-cap.sh (2854-k636) with the same arms.
-- The git mirror's Vault Agent must not re-login with a dead SecretID until
-- Vault locks the AppRole out (5 failed logins in 15 minutes), and must never
-- give up on a Vault that is only down. A stub stands in for the official
-- Agent binary only; the production images/git/vault-agent-bootstrap.sh
-- supervises it. Each stub start is one login attempt. The stub prints the
-- stderr lines vault 1.18 agent printed in the tillandsias-git image (memo
-- 2026-12-09, dev server + approle). The bootstrap and the stub stay POSIX sh:
-- the bootstrap is the subject, and the stub stands in for the vault binary.
--
-- The stub's leak value travels as STUB_LEAK_VALUE: the runner refuses any
-- credential-shaped env NAME (LEAK_SECRET, class A) before a child starts.
--
-- Arms:
--   capped     3 auth refusals -> rc 75, refused:relogin-capped + why/remedy,
--              sink cleared (the probe then says agent-unauthenticated)
--   uncapped   negative control: cap 10 -> 10 refusals (> Vault's 5)
--   outage     3 connection-refused then success -> Agent running, count 0
--   sealed     8 x 503 sealed then success -> never capped
--   mixed      conn, auth, dns, auth, 503, auth -> capped on the 3rd AUTH only
--   reset      auth, auth, token-then-auth, auth, auth -> capped at run 5
--   unknown    an unrecognised failure counts as auth (fail closed) and logs
--              counted-unrecognised: with the Agent's error text
--   redacted   that line never carries the secret_id (UUID) or a token
--              (hvs./s.); capped at 300 chars
--   withheld   AppRole material that is not UUID-shaped withholds the text
--   quiet      negative control: recognised refusals and outages never log
--              counted-unrecognised:
--   signal     an Agent killed by a signal is not restarted
--   valid      a good SecretID logs in once and stays up
--   config     both Agent configs set exit_on_err = true
--
-- USAGE   tillandsias-plan script run scripts/lua/test-mirror-agent-relogin-cap.lua
-- GRAMMAR ok:mirror-agent-relogin-cap:<n> (exit 0) | violation:mirror-agent-relogin-cap:<n>-failed (exit 1)

local fixture = require "common.fixture"
local T = fixture.new("mirror-agent-relogin-cap")

local ROOT = fixture.repo_root()
local BOOT_REL = "images/git/vault-agent-bootstrap.sh"
if not fs.exists(BOOT_REL) then T:refuse("missing " .. BOOT_REL) end
local BOOTSTRAP = ROOT .. "/" .. BOOT_REL
local SH = fixture.posix_shell("/bin/sh")

local W = T:scratch()

-- STUB_PLAN: comma-separated outcome per attempt; the last one repeats.
--   conn dns sealed auth unknown  -> print that failure, exit 1
--   ok     -> write the sink, stay up
--   okauth -> write the sink, then fail a re-auth with a refusal
--   term   -> die of SIGTERM
local STUB = [=[#!/bin/sh
[ "${1:-}" = "agent" ] || exit 64
n=$(( $(cat "$STUB_COUNT" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_COUNT"
IFS=,
set -- $STUB_PLAN
unset IFS
if [ "$n" -le "$#" ]; then eval "o=\${$n}"; else eval "o=\${$#}"; fi
U='http://vault:8200/v1/auth/approle/login'
api() {
    echo '[ERROR] agent.auth.handler: error authenticating:' >&2
    echo '  error=' >&2
    echo '  | Error making API request.' >&2
    echo "  | URL: PUT $U" >&2
    echo "  | Code: $1. Errors:" >&2
    echo "  | * $2" >&2
}
case "$o" in
    conn) echo "[ERROR] agent.auth.handler: error authenticating: error=\"Put \\\"$U\\\": dial tcp 10.89.0.2:8200: connect: connection refused\" backoff=880ms" >&2; exit 1 ;;
    dns) echo "[ERROR] agent.auth.handler: error authenticating: error=\"Put \\\"$U\\\": dial tcp: lookup vault on 10.89.0.1:53: no such host\" backoff=880ms" >&2; exit 1 ;;
    sealed) api 503 'Vault is sealed'; exit 1 ;;
    auth) api 400 'invalid role or secret ID'; exit 1 ;;
    unknown) echo '[ERROR] agent: something new went wrong' >&2; exit 1 ;;
    leaky) pad=""; i=0; while [ "$i" -lt 80 ]; do pad="$pad pad"; i=$((i + 1)); done
        echo "[ERROR] agent: unexpected reply for secret_id=$STUB_LEAK_VALUE with client token hvs.CAESIFakeTokenK3yk0123456789 (s.legacyTokenK3yk)$pad" >&2; exit 1 ;;
    leaklit) echo "[ERROR] agent: unexpected reply quoting $STUB_LEAK_VALUE verbatim" >&2; exit 1 ;;
    ok) echo tok > "$VAULT_TOKEN_FILE"; while :; do sleep 1; done ;;
    okauth) echo tok > "$VAULT_TOKEN_FILE"; api 400 'invalid role or secret ID'; exit 1 ;;
    term) kill -TERM $$; sleep 5; exit 3 ;;
esac
exit 64
]=]
fs.write(W.rel .. "/vault-stub", STUB)
fs.write(W.rel .. "/agent.hcl", "")
fs.write(W.rel .. "/redirect.sh", 'o="$1"; e="$2"; shift 2; exec "$@" >"$o" 2>"$e"\n')
local function approle(secret)
    fs.write(W.rel .. "/approle.json", string.format('{"role_id":"role-k3yk","secret_id":"%s"}\n', secret))
end
approle("secret-k3yk")
local ch = proc.run{ argv = { "chmod", "+x", W.abs .. "/vault-stub" } }
if ch.code ~= 0 then T:refuse("chmod vault-stub: " .. tostring(ch.stderr)) end

local LEAK = "secret-k3yk"
local SINK_REL, SINK = W.rel .. "/sink", W.abs .. "/sink"

local function env_for(arm, plan, cap)
    return {
        PATH = env.get("PATH") or "/usr/bin:/bin",
        HOME = W.abs,
        TMPDIR = W.abs,
        STUB_PLAN = plan,
        STUB_COUNT = W.abs .. "/" .. arm .. ".count",
        STUB_LEAK_VALUE = LEAK,
        VAULT_APPROLE_DOCUMENT = W.abs .. "/approle.json",
        VAULT_AGENT_CONFIG = W.abs .. "/agent.hcl",
        VAULT_AGENT_BIN = W.abs .. "/vault-stub",
        VAULT_AGENT_RELOGIN_SPACING_SECS = "0",
        VAULT_AGENT_OUTAGE_BACKOFF_MIN_SECS = "0",
        VAULT_AGENT_OUTAGE_BACKOFF_MAX_SECS = "0",
        VAULT_TOKEN_FILE = SINK,
        VAULT_ROLE_ID_FILE = W.abs .. "/" .. arm .. ".role",
        VAULT_SECRET_ID_FILE = W.abs .. "/" .. arm .. ".secret",
        VAULT_AGENT_RUN_LOG = W.abs .. "/" .. arm .. ".runlog",
        VAULT_AGENT_RELOGIN_CAP = tostring(cap or 3),
    }
end
local function count(arm)
    local p = W.rel .. "/" .. arm .. ".count"
    return fs.exists(p) and tonumber(text.trim(fs.read(p))) or 0
end
local function clear_sink() proc.run{ argv = { "rm", "-f", SINK } } end
local function has(s, lit) return (s or ""):find(lit, 1, true) ~= nil end

local errs = {} -- arm -> stderr, for the quiet control
-- Foreground to the bootstrap's exit.
local function run_arm(arm, plan, cap)
    clear_sink()
    local r = proc.run{ argv = { SH, BOOTSTRAP }, cwd = W.abs, env = env_for(arm, plan, cap), timeout_ms = 120000 }
    errs[arm] = r.stderr or ""
    return { rc = r.code, signal = r.signal, out = r.stdout or "", err = r.stderr or "", n = count(arm) }
end
local function sleep_s(s) proc.run{ argv = { "/bin/sleep", tostring(s) }, timeout_ms = s * 1000 + 5000 } end
-- Background until the Agent writes a token; returns the run, then stops it.
local function run_until_token(arm, plan)
    clear_sink()
    -- A killed handle returns no output, so the background bootstrap writes
    -- its stdout and stderr to scratch files through a redirect wrapper.
    local o_rel, e_rel = W.rel .. "/" .. arm .. ".out", W.rel .. "/" .. arm .. ".err"
    local h = proc.spawn{ argv = { SH, W.abs .. "/redirect.sh", W.abs .. "/" .. arm .. ".out", W.abs .. "/" .. arm .. ".err", SH, BOOTSTRAP },
        cwd = W.abs, env = env_for(arm, plan), timeout_ms = 120000 }
    local i = 0
    while i < 20 and not (fs.exists(SINK_REL) and fs.read(SINK_REL) ~= "") do sleep_s(1); i = i + 1 end
    local got_token = fs.exists(SINK_REL) and fs.read(SINK_REL) ~= ""
    local n = count(arm)
    local r = h:kill()
    local out = fs.exists(o_rel) and fs.read(o_rel) or ""
    local err = fs.exists(e_rel) and fs.read(e_rel) or ""
    errs[arm] = err
    -- Killed by us, not exited on its own: an early exit carries its own rc.
    local alive = r.signal ~= nil or r.code == nil or r.code > 128
    -- A kill on Windows reads as exit 1; a bootstrap that ended by itself has said why (830-t4qp).
    if env.get("OS") == "Windows_NT" and r.code == 1 then
        alive = true
        for _, s in ipairs{ "not restarting", "relogin-capped", "bootstrap failed", "cannot create" } do
            if has(out, s) or has(err, s) then alive = false end
        end
    end
    return { token = got_token, alive = alive, n = n, out = out, err = err, rc = r.code, signal = r.signal }
end
local function last_start_count(out)
    local last
    for c in out:gmatch("refused logins in a row: (%d+) of") do last = c end
    return last
end
local function desc(x) return string.format("rc=%s signal=%s n=%s", tostring(x.rc), tostring(x.signal), tostring(x.n)) end

local a = run_arm("capped", "auth")
T:arm("capped: 3 refused logins, then refused:relogin-capped with why/remedy, sink cleared",
    a.rc == 75 and a.n == 3 and has(a.err, "refused:relogin-capped:3") and has(a.err, "  why:")
        and has(a.err, "  remedy:") and has(a.err, "invalid role or secret ID") and not fs.exists(SINK_REL),
    desc(a) .. " err=" .. a.err:sub(1, 400))

a = run_arm("uncapped", "auth", 10)
T:arm("negative control: cap 10 counts 10 refused logins (> Vault's 5)", a.rc == 75 and a.n == 10, desc(a))

local b = run_until_token("outage", "conn,conn,conn,ok")
T:arm("outage: 3 connection-refused tries then a token; Agent running, count 0",
    b.token and b.alive and b.n == 4 and last_start_count(b.out) == "0",
    desc(b) .. " token=" .. tostring(b.token) .. " last=" .. tostring(last_start_count(b.out)))

b = run_until_token("sealed", "sealed,sealed,sealed,sealed,sealed,sealed,sealed,sealed,ok")
T:arm("sealed: 8 x 503 sealed never capped; token on the 9th",
    b.token and b.alive and b.n == 9 and last_start_count(b.out) == "0" and not has(b.err, "relogin-capped"),
    desc(b) .. " last=" .. tostring(last_start_count(b.out)))

a = run_arm("mixed", "conn,auth,dns,auth,sealed,auth,conn")
T:arm("mixed: only the 3 auth refusals counted among 6 failures",
    a.rc == 75 and a.n == 6 and has(a.err, "refused:relogin-capped:3"), desc(a))

a = run_arm("reset", "auth,auth,okauth,auth,auth")
T:arm("reset: a token-writing run resets the count", a.rc == 75 and a.n == 5, desc(a))

a = run_arm("unknown", "unknown")
T:arm("unknown: an unrecognised failure counts as a refusal (fail closed)", a.rc == 75 and a.n == 3, desc(a))
T:arm("unknown: counted-unrecognised: carries the Agent's error text",
    has(a.err, "[vault-agent] counted-unrecognised: [ERROR] agent: something new went wrong"), a.err:sub(1, 400))

LEAK = "3f2a9c4e-1b7d-4e8f-9a6b-2c5d7e8f0a1b"
approle(LEAK)
a = run_arm("redacted", "leaky")
local lines = {}
for l in a.err:gmatch("[^\n]+") do if has(l, "counted-unrecognised:") then lines[#lines + 1] = l end end
local joined = table.concat(lines, "\n")
local lens_ok = #lines > 0
-- "[vault-agent] counted-unrecognised: " is 36 chars; the text is capped at 300.
for _, l in ipairs(lines) do if #l ~= 336 then lens_ok = false end end
T:arm("redacted: secret_id and hvs./s. tokens replaced, capped at 300, still counted",
    a.rc == 75 and a.n == 3 and #lines > 0 and not has(joined, LEAK) and not has(joined, "hvs.CAESIFakeToken")
        and not has(joined, "s.legacyToken") and has(joined, "secret_id=<uuid>") and has(joined, "client token <token>")
        and lens_ok,
    desc(a) .. " lines=" .. joined:sub(1, 400))

LEAK = "secret-k3yk"
approle(LEAK)
a = run_arm("withheld", "leaklit")
lines = {}
for l in a.err:gmatch("[^\n]+") do if has(l, "counted-unrecognised:") then lines[#lines + 1] = l end end
joined = table.concat(lines, "\n")
T:arm("withheld: literal AppRole material withholds the whole text",
    has(joined, "counted-unrecognised: <withheld: the error text contains AppRole or token material>")
        and not has(joined, LEAK),
    joined:sub(1, 400))

local loud = {}
for _, arm in ipairs{ "capped", "uncapped", "mixed", "reset", "sealed", "outage" } do
    if has(errs[arm], "counted-unrecognised:") then loud[#loud + 1] = arm end
end
T:arm("quiet control: recognised refusals and outages never log counted-unrecognised:", #loud == 0, table.concat(loud, " "))

a = run_arm("signal", "term")
T:arm("signal: an Agent killed by a signal is not restarted",
    ((a.rc ~= nil and a.rc > 128) or a.signal ~= nil) and a.n == 1, desc(a))

b = run_until_token("valid", "ok")
T:arm("valid control: one login, token written", b.token and b.n == 1, desc(b))

local bad = {}
for _, hcl in ipairs{ "vault-agent.hcl", "vault-agent-signer.hcl" } do
    local src = fs.read("images/git/" .. hcl) or ""
    local hit = false
    for l in src:gmatch("[^\n]+") do if l:match("^%s*exit_on_err = true") then hit = true end end
    if not hit then bad[#bad + 1] = hcl end
end
T:arm("config: both Agent configs exit on a failed login", #bad == 0, "missing exit_on_err = true in " .. table.concat(bad, " "))

T:finish()
