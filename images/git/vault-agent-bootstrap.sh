#!/bin/sh
# @trace spec:tillandsias-vault, spec:git-mirror-service
#
# Convert the launcher-provided AppRole JSON document into tmpfs files and
# exec the official Vault Agent. Credential values are never placed in argv or
# environment variables. Vault Agent owns renewal plus max_ttl re-authentication
# and atomically refreshes the file sink consumed by vault-cli.

set -u

APPROLE_DOCUMENT="${VAULT_APPROLE_DOCUMENT:-/run/secrets/vault-approle}"
ROLE_ID_FILE="${VAULT_ROLE_ID_FILE:-/tmp/tillandsias-vault-role-id}"
SECRET_ID_FILE="${VAULT_SECRET_ID_FILE:-/tmp/tillandsias-vault-secret-id}"
VAULT_AGENT_CONFIG="${VAULT_AGENT_CONFIG:-/etc/tillandsias/vault-agent.hcl}"
VAULT_AGENT_BIN="${VAULT_AGENT_BIN:-/usr/local/bin/vault}"

fail() {
    echo "[vault-agent] auto-auth bootstrap failed: $*" >&2
    exit 1
}

[ -r "$APPROLE_DOCUMENT" ] \
    || fail "AppRole document is not readable at $APPROLE_DOCUMENT"
[ -r "$VAULT_AGENT_CONFIG" ] \
    || fail "Vault Agent config is not readable at $VAULT_AGENT_CONFIG"
[ -x "$VAULT_AGENT_BIN" ] \
    || fail "Vault Agent binary is not executable at $VAULT_AGENT_BIN"

umask 077
jq -er '.role_id | strings | select(length > 0)' \
    "$APPROLE_DOCUMENT" > "$ROLE_ID_FILE" \
    || fail "AppRole document has no non-empty role_id"
jq -er '.secret_id | strings | select(length > 0)' \
    "$APPROLE_DOCUMENT" > "$SECRET_ID_FILE" \
    || fail "AppRole document has no non-empty secret_id"
chmod 0400 "$ROLE_ID_FILE" "$SECRET_ID_FILE"

# ORDER 2568-k3yk: bound AppRole re-logins below Vault's lockout threshold.
# Left to itself the Agent retried a dead SecretID with its own backoff, every
# few minutes, for hours (calmecacpilli 2026-12-01). Vault locks an AppRole
# out after 5 failed logins in 15 minutes, and that lockout also refuses the
# correctly provisioned replacement until it lapses. The Agent config sets
# `exit_on_err = true`, so ONE failed login ends the Agent process; this loop
# is the only thing that starts another, and it counts. A run that writes the
# client-token sink resets the count (Vault also resets its counter on a good
# login). After VAULT_AGENT_RELOGIN_CAP consecutive failed runs it stops,
# clears the sink so the upstream-auth probe publishes agent-unauthenticated
# at once, and leaves the repair (fresh AppRole material, 2568-ut8k) to the
# host. With the default cap of 3 the count can never reach Vault's 5.
SINK_FILE="${VAULT_TOKEN_FILE:-/tmp/tillandsias-vault-token}"
RELOGIN_CAP="${VAULT_AGENT_RELOGIN_CAP:-3}"
RELOGIN_SPACING_SECS="${VAULT_AGENT_RELOGIN_SPACING_SECS:-20}"
AGENT_CHILD=""

forward() {
    [ -n "$AGENT_CHILD" ] && kill "-$1" "$AGENT_CHILD" 2>/dev/null
    return 0
}
stop_child() {
    forward TERM
    [ -n "$AGENT_CHILD" ] && wait "$AGENT_CHILD" 2>/dev/null
    exit 143
}
trap 'forward USR1' USR1
trap 'forward HUP' HUP
trap stop_child TERM INT

_failed=0
while :; do
    echo "[vault-agent] starting auto-auth (renew + re-auth enabled; failed logins in a row: $_failed of $RELOGIN_CAP)"
    "$VAULT_AGENT_BIN" agent -config="$VAULT_AGENT_CONFIG" &
    AGENT_CHILD=$!
    # A trapped signal interrupts `wait`; wait again until the child is gone.
    _rc=0
    while :; do
        wait "$AGENT_CHILD"
        _rc=$?
        kill -0 "$AGENT_CHILD" 2>/dev/null || break
    done
    AGENT_CHILD=""
    if [ "$_rc" -eq 0 ]; then
        echo "[vault-agent] Agent exited cleanly; not restarting"
        exit 0
    fi
    # Killed by a signal: someone else owns this restart (the CA-rotation
    # watcher kills the Agent by its pid file and starts a new bootstrap).
    if [ "$_rc" -gt 128 ]; then
        echo "[vault-agent] Agent stopped by signal (rc=$_rc); not restarting"
        exit "$_rc"
    fi
    if [ -s "$SINK_FILE" ]; then
        _failed=0
    else
        _failed=$((_failed + 1))
    fi
    # Any token the dead Agent left behind has expired: that is why it re-logged in.
    rm -f "$SINK_FILE"
    if [ "$_failed" -ge "$RELOGIN_CAP" ]; then
        echo "[vault-agent] refused:relogin-capped:$_failed failed AppRole logins in a row; not retrying" >&2
        echo "  why: Vault locks the AppRole out after 5 failed logins in 15 minutes, and that lockout also refuses a correctly provisioned replacement" >&2
        echo "  remedy: recreate the mirror with fresh AppRole material (tillandsias --ensure-enclave, order 2568-ut8k); the upstream-auth ref now reads agent-unauthenticated. Do NOT run GitHub Login." >&2
        exit 75
    fi
    echo "[vault-agent] Agent exited rc=$_rc; next login in ${RELOGIN_SPACING_SECS}s"
    sleep "$RELOGIN_SPACING_SECS" &
    AGENT_CHILD=$!
    wait "$AGENT_CHILD" 2>/dev/null
    AGENT_CHILD=""
done
