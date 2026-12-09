#!/bin/sh
# @trace spec:git-mirror-service, spec:tillandsias-vault, order:2568-k3yk
#
# Hermetic fixture for order 2568-k3yk: the git mirror's Vault Agent must not
# re-login with a dead SecretID until Vault locks the AppRole out (5 failed
# logins in 15 minutes), and must never give up on a Vault that is only down.
# A stub stands in for the official Agent binary only; the production
# vault-agent-bootstrap supervises it. Each stub start is one login attempt.
# The stub prints the stderr lines vault 1.18 agent printed for each case in
# the tillandsias-git image (memo 2026-12-09, dev server + approle).
#
# POSIX sh on purpose: it runs under the image's busybox too:
#   podman run --rm --memory 512m -v <worktree>:/w:ro,z --entrypoint sh \
#     localhost/tillandsias-git:<tag> /w/scripts/test-mirror-agent-relogin-cap.sh
#
# Arms:
#   capped     3 auth refusals -> rc 75, refused:relogin-capped + why/remedy,
#              sink cleared (the probe then says agent-unauthenticated)
#   uncapped   negative control: cap 10 -> 10 refusals (> Vault's 5)
#   outage     3 connection-refused then success -> Agent running, count 0
#   sealed     8 x 503 sealed then success -> never capped
#   mixed      conn, auth, dns, auth, 503, auth -> capped on the 3rd AUTH only
#   reset      auth, auth, token-then-auth, auth, auth -> capped at run 5
#   unknown    an unrecognised failure counts as auth (fail closed) and logs
#              counted-unrecognised: with the Agent's error text
#   redacted   that line never carries the secret_id (UUID) or a token
#              (hvs./s.); AppRole material that is not UUID-shaped is withheld
#   quiet      negative control: recognised refusals and outages never log
#              counted-unrecognised:
#   signal     an Agent killed by a signal is not restarted
#   valid      a good SecretID logs in once and stays up
#   config     both Agent configs set exit_on_err = true

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BOOTSTRAP="$ROOT/images/git/vault-agent-bootstrap.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/relogin-cap.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
[ -r "$BOOTSTRAP" ] || fail "missing $BOOTSTRAP"

printf '%s\n' '{"role_id":"role-k3yk","secret_id":"secret-k3yk"}' > "$WORK/approle.json"
: > "$WORK/agent.hcl"

# STUB_PLAN: comma-separated outcome per attempt; the last one repeats.
#   conn dns sealed auth unknown  -> print that failure, exit 1
#   ok     -> write the sink, stay up
#   okauth -> write the sink, then fail a re-auth with a refusal
#   term   -> die of SIGTERM
cat > "$WORK/vault-stub" <<'STUB'
#!/bin/sh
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
        echo "[ERROR] agent: unexpected reply for secret_id=$LEAK_SECRET with client token hvs.CAESIFakeTokenK3yk0123456789 (s.legacyTokenK3yk)$pad" >&2; exit 1 ;;
    leaklit) echo "[ERROR] agent: unexpected reply quoting $LEAK_SECRET verbatim" >&2; exit 1 ;;
    ok) echo tok > "$VAULT_TOKEN_FILE"; while :; do sleep 1; done ;;
    okauth) echo tok > "$VAULT_TOKEN_FILE"; api 400 'invalid role or secret ID'; exit 1 ;;
    term) kill -TERM $$; sleep 5; exit 3 ;;
esac
exit 64
STUB
chmod +x "$WORK/vault-stub"

export VAULT_APPROLE_DOCUMENT="$WORK/approle.json"
export VAULT_AGENT_CONFIG="$WORK/agent.hcl"
export VAULT_AGENT_BIN="$WORK/vault-stub"
export VAULT_AGENT_RELOGIN_SPACING_SECS=0
export VAULT_AGENT_OUTAGE_BACKOFF_MIN_SECS=0
export VAULT_AGENT_OUTAGE_BACKOFF_MAX_SECS=0
export VAULT_TOKEN_FILE="$WORK/sink"

setup_arm() { # <arm> <plan> [cap]
    ARM="$1"
    export STUB_PLAN="$2" STUB_COUNT="$WORK/$1.count"
    export VAULT_ROLE_ID_FILE="$WORK/$1.role" VAULT_SECRET_ID_FILE="$WORK/$1.secret"
    export VAULT_AGENT_RUN_LOG="$WORK/$1.runlog"
    export VAULT_AGENT_RELOGIN_CAP="${3:-3}"
    rm -f "$VAULT_TOKEN_FILE"
}
run_arm() { # <arm> <plan> [cap]  -> RC COUNT, foreground to its exit
    setup_arm "$@"
    "$BOOTSTRAP" > "$WORK/$ARM.out" 2> "$WORK/$ARM.err"
    RC=$?
    COUNT="$(cat "$STUB_COUNT")"
}
run_until_token() { # <arm> <plan> -> BPID, background; fails without a token
    setup_arm "$@"
    "$BOOTSTRAP" > "$WORK/$ARM.out" 2> "$WORK/$ARM.err" &
    BPID=$!
    i=0
    while [ "$i" -lt 20 ] && [ ! -s "$VAULT_TOKEN_FILE" ]; do sleep 1; i=$((i + 1)); done
    [ -s "$VAULT_TOKEN_FILE" ] || { kill -TERM "$BPID" 2>/dev/null; fail "$ARM: no token sink after ${i}s"; }
    kill -0 "$BPID" 2>/dev/null || fail "$ARM: bootstrap exited although the Agent holds a token"
    COUNT="$(cat "$STUB_COUNT")"
}
stop_bg() { kill -TERM "$BPID" 2>/dev/null; wait "$BPID" 2>/dev/null; }
last_start_count() { # the count the newest start line reports
    grep -E 'refused logins in a row: [0-9]+ of' "$WORK/$ARM.out" > "$WORK/$ARM.starts"
    sed -n '$s/.*in a row: \([0-9]*\) of.*/\1/p' "$WORK/$ARM.starts"
}

run_arm capped auth
[ "$RC" -eq 75 ] || fail "capped: rc=$RC, want 75"
[ "$COUNT" -eq 3 ] || fail "capped: $COUNT logins, want 3 (Vault locks out at 5)"
grep -Fq 'refused:relogin-capped:3' "$WORK/capped.err" || fail "capped: no refused:relogin-capped verdict"
grep -Fq '  why:' "$WORK/capped.err" || fail "capped: verdict carries no why"
grep -Fq '  remedy:' "$WORK/capped.err" || fail "capped: verdict carries no remedy"
grep -Fq 'invalid role or secret ID' "$WORK/capped.err" || fail "capped: the Agent's stderr no longer reaches ours"
[ ! -e "$VAULT_TOKEN_FILE" ] || fail "capped: sink left behind; the probe would not say agent-unauthenticated"
echo "ok: capped arm: 3 refused logins, then refused:relogin-capped"

run_arm uncapped auth 10
[ "$RC" -eq 75 ] && [ "$COUNT" -eq 10 ] || fail "uncapped control: rc=$RC $COUNT logins, want 75 after 10"
echo "ok: negative control: cap 10 counts 10 refused logins (> Vault's 5)"

run_until_token outage conn,conn,conn,ok
[ "$COUNT" -eq 4 ] || { stop_bg; fail "outage: $COUNT starts, want 4"; }
[ "$(last_start_count)" = 0 ] || { stop_bg; fail "outage: count $(last_start_count), want 0"; }
stop_bg
echo "ok: outage arm: 3 connection-refused tries then a token; Agent running, count 0"

run_until_token sealed sealed,sealed,sealed,sealed,sealed,sealed,sealed,sealed,ok
[ "$COUNT" -eq 9 ] && [ "$(last_start_count)" = 0 ] || { stop_bg; fail "sealed: $COUNT starts, count $(last_start_count); want 9 and 0"; }
grep -Fq 'relogin-capped' "$WORK/sealed.err" && { stop_bg; fail "sealed: capped on an unavailable Vault"; }
stop_bg
echo "ok: sealed arm: 8 x 503 sealed never capped; token on the 9th"

run_arm mixed conn,auth,dns,auth,sealed,auth,conn
[ "$RC" -eq 75 ] && [ "$COUNT" -eq 6 ] || fail "mixed: rc=$RC after $COUNT starts, want 75 after 6 (3rd refusal)"
grep -Fq 'refused:relogin-capped:3' "$WORK/mixed.err" || fail "mixed: verdict does not say 3"
echo "ok: mixed arm: only the 3 auth refusals counted among 6 failures"

run_arm reset auth,auth,okauth,auth,auth
[ "$RC" -eq 75 ] && [ "$COUNT" -eq 5 ] || fail "reset: rc=$RC after $COUNT, want 75 after 5"
echo "ok: reset arm: a token-writing run resets the count"

run_arm unknown unknown
[ "$RC" -eq 75 ] && [ "$COUNT" -eq 3 ] || fail "unknown: rc=$RC after $COUNT, want 75 after 3"
echo "ok: unknown arm: an unrecognised failure counts as a refusal (fail closed)"

grep -Fq '[vault-agent] counted-unrecognised: [ERROR] agent: something new went wrong' "$WORK/unknown.err" \
    || fail "unknown: no counted-unrecognised: line carrying the Agent's error text"
echo "ok: unknown arm: counted-unrecognised: carries the Agent's error text"

LEAK_SECRET=3f2a9c4e-1b7d-4e8f-9a6b-2c5d7e8f0a1b
printf '{"role_id":"role-k3yk","secret_id":"%s"}\n' "$LEAK_SECRET" > "$WORK/approle.json"
export LEAK_SECRET
run_arm redacted leaky
[ "$RC" -eq 75 ] && [ "$COUNT" -eq 3 ] || fail "redacted: rc=$RC after $COUNT, want 75 after 3 (still counted)"
grep -Fq 'counted-unrecognised:' "$WORK/redacted.err" || fail "redacted: no counted-unrecognised: line"
grep -F 'counted-unrecognised:' "$WORK/redacted.err" > "$WORK/redacted.lines"
grep -Fq "$LEAK_SECRET" "$WORK/redacted.lines" && fail "redacted: the secret_id reached the log"
grep -Fq 'hvs.CAESIFakeToken' "$WORK/redacted.lines" && fail "redacted: an hvs. token reached the log"
grep -Fq 's.legacyToken' "$WORK/redacted.lines" && fail "redacted: an s. token reached the log"
grep -Fq 'secret_id=<uuid>' "$WORK/redacted.lines" || fail "redacted: secret_id not replaced by <uuid>"
grep -Fq 'client token <token>' "$WORK/redacted.lines" || fail "redacted: hvs. token not replaced by <token>"
# "[vault-agent] counted-unrecognised: " is 36 chars; the text is capped at 300.
while IFS= read -r l; do [ "${#l}" -eq 336 ] || fail "redacted: line of ${#l} chars, want 336 (36 + the 300-char cap)"; done < "$WORK/redacted.lines"
echo "ok: redacted arm: secret_id and hvs./s. tokens replaced, capped at 300, still counted"

LEAK_SECRET=secret-k3yk
printf '{"role_id":"role-k3yk","secret_id":"%s"}\n' "$LEAK_SECRET" > "$WORK/approle.json"
run_arm withheld leaklit
grep -Fq 'counted-unrecognised: <withheld: the error text contains AppRole or token material>' "$WORK/withheld.err" \
    || fail "withheld: non-UUID AppRole material was not withheld"
grep -F 'counted-unrecognised:' "$WORK/withheld.err" > "$WORK/withheld.lines"
grep -Fq "$LEAK_SECRET" "$WORK/withheld.lines" && fail "withheld: the secret_id reached the log"
echo "ok: withheld arm: literal AppRole material withholds the whole text"

for a in capped uncapped mixed reset sealed outage; do
    grep -Fq 'counted-unrecognised:' "$WORK/$a.err" && fail "quiet: $a logged counted-unrecognised: for a recognised failure"
done
echo "ok: quiet control: recognised refusals and outages never log counted-unrecognised:"

run_arm signal term
[ "$RC" -gt 128 ] && [ "$COUNT" -eq 1 ] || fail "signal: rc=$RC count=$COUNT, want rc>128 after 1"
echo "ok: signal arm: an Agent killed by a signal is not restarted"

run_until_token valid ok
stop_bg
[ "$COUNT" -eq 1 ] || fail "valid: $COUNT logins, want 1"
echo "ok: valid control: one login, token written"

for hcl in vault-agent.hcl vault-agent-signer.hcl; do
    grep -Eq '^[[:space:]]*exit_on_err = true' "$ROOT/images/git/$hcl" \
        || fail "config: images/git/$hcl lacks exit_on_err = true; the Agent would retry a dead SecretID in-process"
done
echo "ok: config arm: both Agent configs exit on a failed login"

echo "PASS: mirror Vault Agent re-login capped below Vault lockout (order 2568-k3yk)"
