#!/usr/bin/env bash
# @trace spec:git-mirror-service, spec:tillandsias-vault, order:2568-k3yk
#
# Hermetic fixture for order 2568-k3yk: the git mirror's Vault Agent must not
# re-login with a dead SecretID until Vault locks the AppRole out (5 failed
# logins in 15 minutes). A stub stands in for the official Agent binary only;
# the production vault-agent-bootstrap supervises it. Each stub start is one
# login attempt, appended to a counter file.
#
# Arms:
#   capped     dead SecretID -> 3 logins, rc 75, refused:relogin-capped with
#              why/remedy, sink cleared (agent-unauthenticated next probe)
#   uncapped   negative control: cap raised to 10 -> 10 logins (> 5); proves
#              the counter measures what the cap bounds
#   valid      a good SecretID logs in on the first attempt and stays up
#   reset      a run that wrote a token resets the count
#   signal     an Agent killed by a signal is not restarted (CA-rotation path)
#   config     both Agent configs set exit_on_err = true (without it the Agent
#              retries a dead SecretID in-process, unbounded)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP="$ROOT/images/git/vault-agent-bootstrap.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/relogin-cap.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
[[ -r "$BOOTSTRAP" ]] || fail "missing $BOOTSTRAP"

printf '%s\n' '{"role_id":"role-k3yk","secret_id":"secret-k3yk"}' > "$WORK/approle.json"
: > "$WORK/agent.hcl"

# Stub Agent. STUB_MODE: dead (fail login), valid (write sink, stay up),
# first-ok (attempt 1 writes the sink then exits 1; later attempts fail),
# self-term (dies of SIGTERM).
cat > "$WORK/vault-stub" <<'STUB'
#!/bin/sh
[ "${1:-}" = "agent" ] || exit 64
n=$(( $(cat "$STUB_COUNT" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_COUNT"
case "$STUB_MODE" in
    dead) echo "error authenticating: invalid role or secret ID" >&2; exit 1 ;;
    valid) echo tok > "$VAULT_TOKEN_FILE"; while :; do sleep 1; done ;;
    first-ok) [ "$n" -eq 1 ] && echo tok > "$VAULT_TOKEN_FILE"; exit 1 ;;
    self-term) kill -TERM $$; sleep 5; exit 3 ;;
esac
exit 64
STUB
chmod +x "$WORK/vault-stub"

export VAULT_APPROLE_DOCUMENT="$WORK/approle.json"
export VAULT_AGENT_CONFIG="$WORK/agent.hcl"
export VAULT_AGENT_BIN="$WORK/vault-stub"
export VAULT_AGENT_RELOGIN_SPACING_SECS=0
export VAULT_TOKEN_FILE="$WORK/sink"

run_arm() { # <arm> <mode> [cap]
    local arm="$1"
    export STUB_MODE="$2" STUB_COUNT="$WORK/$arm.count"
    export VAULT_ROLE_ID_FILE="$WORK/$arm.role" VAULT_SECRET_ID_FILE="$WORK/$arm.secret"
    export VAULT_AGENT_RELOGIN_CAP="${3:-3}"
    rm -f "$VAULT_TOKEN_FILE"
    set +e
    "$BOOTSTRAP" > "$WORK/$arm.out" 2> "$WORK/$arm.err"
    RC=$?
    set -e
    COUNT="$(cat "$STUB_COUNT")"
}

run_arm capped dead
[[ "$RC" -eq 75 ]] || fail "capped: rc=$RC, want 75"
[[ "$COUNT" -eq 3 ]] || fail "capped: $COUNT logins, want 3 (Vault locks out at 5)"
grep -Fq 'refused:relogin-capped:3' "$WORK/capped.err" || fail "capped: no refused:relogin-capped verdict"
grep -Fq '  why:' "$WORK/capped.err" || fail "capped: verdict carries no why"
grep -Fq '  remedy:' "$WORK/capped.err" || fail "capped: verdict carries no remedy"
[[ ! -e "$VAULT_TOKEN_FILE" ]] || fail "capped: sink left behind; the probe would not say agent-unauthenticated"
echo "ok: capped arm: 3 logins, then refused:relogin-capped"

run_arm uncapped dead 10
[[ "$COUNT" -eq 10 ]] || fail "uncapped control: $COUNT logins, want 10"
echo "ok: negative control: cap 10 counts 10 logins (> Vault's 5)"

run_arm reset first-ok
[[ "$RC" -eq 75 && "$COUNT" -eq 4 ]] || fail "reset: rc=$RC count=$COUNT, want 75 after 4 (1 good + 3 failed)"
echo "ok: reset arm: a token-writing run resets the count"

run_arm signal self-term
[[ "$RC" -gt 128 && "$COUNT" -eq 1 ]] || fail "signal: rc=$RC count=$COUNT, want rc>128 after 1"
echo "ok: signal arm: an Agent killed by a signal is not restarted"

# valid: runs in the background; the sink appears after ONE login.
export STUB_MODE=valid STUB_COUNT="$WORK/valid.count" VAULT_AGENT_RELOGIN_CAP=3
export VAULT_ROLE_ID_FILE="$WORK/valid.role" VAULT_SECRET_ID_FILE="$WORK/valid.secret"
rm -f "$VAULT_TOKEN_FILE"
"$BOOTSTRAP" > "$WORK/valid.out" 2>&1 &
BPID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
    [[ -s "$VAULT_TOKEN_FILE" ]] && break
    sleep 1
done
[[ -s "$VAULT_TOKEN_FILE" ]] || { kill -TERM "$BPID" 2>/dev/null; fail "valid: no token sink"; }
kill -TERM "$BPID"
wait "$BPID" 2>/dev/null || true
[[ "$(cat "$STUB_COUNT")" -eq 1 ]] || fail "valid: $(cat "$STUB_COUNT") logins, want 1"
echo "ok: valid control: one login, token written"

for hcl in vault-agent.hcl vault-agent-signer.hcl; do
    grep -Eq '^[[:space:]]*exit_on_err = true' "$ROOT/images/git/$hcl" \
        || fail "config: images/git/$hcl lacks exit_on_err = true; the Agent would retry a dead SecretID in-process"
done
echo "ok: config arm: both Agent configs exit on a failed login"

echo "PASS: mirror Vault Agent re-login capped below Vault lockout (order 2568-k3yk)"
