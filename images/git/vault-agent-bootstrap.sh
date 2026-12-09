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

# ORDER 2568-k3yk: bound AppRole re-logins below Vault's lockout threshold,
# without giving up on a Vault that is merely down.
# Left to itself the Agent retried a dead SecretID with its own backoff, every
# few minutes, for hours (calmecacpilli 2026-12-01). Vault locks an AppRole
# out after 5 failed logins in 15 minutes, and that lockout also refuses the
# correctly provisioned replacement until it lapses. The Agent config sets
# `exit_on_err = true`, so ONE failed login ends the Agent process; this loop
# is the only thing that starts another, and it reads the Agent's stderr to
# decide what the failure was. Strings measured from vault 1.18 agent in this
# image (memo 2026-12-09, dev server + approle):
#   outage  "connect: connection refused", "no such host", "i/o timeout",
#           "Code: 503" (sealed / standby), "Code: 500|502|504", "EOF"
#           -> never counted; bounded exponential backoff, retried forever
#   auth    "Code: 400" / "Code: 403" from PUT .../auth/approle/login
#           ("invalid role or secret ID", "permission denied", "login attempts
#           exceeded") -> counted; after VAULT_AGENT_RELOGIN_CAP in a row, stop
#   other   an unrecognised failure is counted as auth: a misread outage costs
#           a restart by hand, a misread refusal costs the lockout
# A run that wrote the client-token sink resets the count (Vault also resets
# its counter on a good login). On the cap it clears the sink so the
# upstream-auth probe publishes agent-unauthenticated, and leaves the repair
# (fresh AppRole material, 2568-ut8k) to the host. Default cap 3 < Vault's 5.
SINK_FILE="${VAULT_TOKEN_FILE:-/tmp/tillandsias-vault-token}"
RELOGIN_CAP="${VAULT_AGENT_RELOGIN_CAP:-3}"
RELOGIN_SPACING_SECS="${VAULT_AGENT_RELOGIN_SPACING_SECS:-20}"
OUTAGE_BACKOFF_MIN_SECS="${VAULT_AGENT_OUTAGE_BACKOFF_MIN_SECS:-15}"
OUTAGE_BACKOFF_MAX_SECS="${VAULT_AGENT_OUTAGE_BACKOFF_MAX_SECS:-300}"
RUN_LOG="${VAULT_AGENT_RUN_LOG:-/tmp/tillandsias-vault-agent-run.log}"
AGENT_CHILD=""
TEE_CHILD=""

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

# classify_exit <run-log> -> prints outage | auth
classify_exit() {
    if grep -Eq 'Code: (400|403)\.|invalid role or secret ID|permission denied|login attempts exceeded' "$1"; then
        echo auth
    elif grep -Eq 'connection refused|no such host|i/o timeout|connection reset|Code: (500|502|503|504)\.|[Vv]ault is sealed|context deadline exceeded|: EOF' "$1"; then
        echo outage
    else
        echo unrecognised
    fi
}

# report_unrecognised <run-log>: one container-log line carrying the Agent's
# error text, so a new failure shape can be added to classify_exit. Redacted
# first: UUIDs (role_id / secret_id shape), Vault tokens (hvs. hvb. hvr. s. b.)
# and any long opaque run become placeholders; if the AppRole material or the
# sink's token still appears literally, the text is withheld entirely. Never
# prints a file's contents. Capped at 300 characters.
report_unrecognised() {
    _raw="$(sed -n -E \
        -e '/[Ee][Rr][Rr][Oo][Rr]/!d' \
        -e 's/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/<uuid>/g' \
        -e 's/(^|[^A-Za-z0-9])(hvs|hvb|hvr|s|b)\.[A-Za-z0-9_-]{6,}/\1<token>/g' \
        -e 's/[A-Za-z0-9+\/_=-]{32,}/<opaque>/g' \
        -e p "$1")"
    for _f in "$ROLE_ID_FILE" "$SECRET_ID_FILE" "$SINK_FILE"; do
        [ -s "$_f" ] || continue
        _v="$(cat "$_f")"
        [ "${#_v}" -ge 4 ] || continue
        case "$_raw" in *"$_v"*) _raw="<withheld: the error text contains AppRole or token material>" ;; esac
    done
    set -f
    # shellcheck disable=SC2086  # word-split on purpose: joins lines, squeezes blanks
    set -- $_raw
    set +f
    _one="$*"
    printf '[vault-agent] counted-unrecognised: %.300s\n' "${_one:-<no error line>}" >&2
}

_fifo="${RUN_LOG}.fifo"
_failed=0
_backoff="$OUTAGE_BACKOFF_MIN_SECS"
while :; do
    echo "[vault-agent] starting auto-auth (renew + re-auth enabled; refused logins in a row: $_failed of $RELOGIN_CAP)"
    # The Agent's stderr still reaches ours, through tee, and is kept per run
    # so its exit can be classified.
    : > "$RUN_LOG"
    rm -f "$_fifo"
    mkfifo "$_fifo" || { echo "[vault-agent] cannot create $_fifo" >&2; exit 1; }
    tee -a "$RUN_LOG" < "$_fifo" >&2 &
    TEE_CHILD=$!
    "$VAULT_AGENT_BIN" agent -config="$VAULT_AGENT_CONFIG" 2> "$_fifo" &
    AGENT_CHILD=$!
    # A trapped signal interrupts `wait`; wait again until the child is gone.
    _rc=0
    while :; do
        wait "$AGENT_CHILD"
        _rc=$?
        kill -0 "$AGENT_CHILD" 2>/dev/null || break
    done
    AGENT_CHILD=""
    wait "$TEE_CHILD" 2>/dev/null
    TEE_CHILD=""
    rm -f "$_fifo"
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
        _backoff="$OUTAGE_BACKOFF_MIN_SECS"
    fi
    # Any token the dead Agent left behind has expired: that is why it re-logged in.
    rm -f "$SINK_FILE"
    _kind="$(classify_exit "$RUN_LOG")"
    # Unrecognised failures count as refusals (fail closed), and say so.
    [ "$_kind" = unrecognised ] && report_unrecognised "$RUN_LOG"
    if [ "$_kind" = outage ]; then
        _wait="$_backoff"
        _backoff=$((_backoff * 2))
        [ "$_backoff" -le "$OUTAGE_BACKOFF_MAX_SECS" ] || _backoff="$OUTAGE_BACKOFF_MAX_SECS"
        echo "[vault-agent] Vault unreachable or unavailable (rc=$_rc); not a refused login, not counted; next login in ${_wait}s"
    else
        _failed=$((_failed + 1))
        _wait="$RELOGIN_SPACING_SECS"
        if [ "$_failed" -ge "$RELOGIN_CAP" ]; then
            echo "[vault-agent] refused:relogin-capped:$_failed refused AppRole logins in a row; not retrying" >&2
            echo "  why: Vault locks the AppRole out after 5 failed logins in 15 minutes, and that lockout also refuses a correctly provisioned replacement" >&2
            echo "  remedy: recreate the mirror with fresh AppRole material (tillandsias --ensure-enclave, order 2568-ut8k); the upstream-auth ref now reads agent-unauthenticated. Do NOT run GitHub Login." >&2
            exit 75
        fi
        echo "[vault-agent] AppRole login refused (rc=$_rc; $_failed of $RELOGIN_CAP); next login in ${_wait}s"
    fi
    sleep "$_wait" &
    AGENT_CHILD=$!
    wait "$AGENT_CHILD" 2>/dev/null
    AGENT_CHILD=""
done
