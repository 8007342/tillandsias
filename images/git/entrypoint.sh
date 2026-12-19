#!/bin/bash
# 1922-rann: keep the launcher's notify socket for notify_ready ONLY, and hide it
# from every child. Vault and Vault Agent sd_notify READY=1 on their own start
# (measured: an event before unseal, and a mirror event before its seed), which
# would announce this service before it is ready.
TILLANDSIAS_NOTIFY_SOCKET="${NOTIFY_SOCKET:-}"
unset NOTIFY_SOCKET
set -e
# @trace spec:git-mirror-service
# Entrypoint for the Tillandsias git service container.
# Runs git daemon in foreground, serving all repositories under /srv/git.
# Forge containers push here; pre-receive relays to configured upstreams.
# DISTRO: Alpine 3.20 — bash installed explicitly via apk add bash.
#         Uses POSIX-compatible constructs only (no [[ ]], no arrays).

# @trace spec:runtime-diagnostics
# Try the canonical strategic log path first, fall back to /dev/null when the
# container is launched with --read-only and /strategic isn't a tmpfs.
SLOG=/strategic/service.log
{ echo "$(date -Is) [git-service] starting git daemon on port 9418" >> "$SLOG"; } 2>/dev/null || SLOG=/dev/null

# The production launcher leaves these unset.  The root/share overrides make
# the exact startup configuration path executable in an offline fixture; they
# do not weaken any receive policy.
GIT_SERVICE_ROOT="${TILLANDSIAS_GIT_SERVICE_ROOT:-/srv/git}"
GIT_SERVICE_SHARE="${TILLANDSIAS_GIT_SERVICE_SHARE:-/usr/local/share/git-service}"

echo "========================================"
echo "  tillandsias git service"
echo "  listening on :9418"
echo "  base-path: $GIT_SERVICE_ROOT"
echo "========================================"

# GitHub token credential discovery.
# @trace spec:tillandsias-vault, spec:podman-secrets-integration, spec:git-mirror-service
#
# The launcher mounts a launch-scoped AppRole document, not a fixed Vault
# client token. The official Vault Agent renews each 1h client token and
# re-authenticates after the 24h max TTL, atomically refreshing this tmpfs
# sink. vault-cli and every git credential-helper request read the current
# sink, so the original token expiring does not require a container relaunch.
VAULT_TOKEN_FILE="${VAULT_TOKEN_FILE:-/tmp/tillandsias-vault-token}"
VAULT_AGENT_BOOTSTRAP="${VAULT_AGENT_BOOTSTRAP:-/usr/local/bin/vault-agent-bootstrap}"
VAULT_AGENT_START_TIMEOUT="${VAULT_AGENT_START_TIMEOUT:-30}"
VAULT_AGENT_PID=""
export VAULT_TOKEN_FILE

start_vault_agent() {
    if [ ! -r /run/secrets/vault-approle ]; then
        if [ -n "${VAULT_ROLE:-}" ]; then
            echo "[vault-agent] AppRole mount is missing although VAULT_ROLE=${VAULT_ROLE}; refusing a credentialed mirror" >&2
            return 1
        fi
        echo "No Vault AppRole auto-auth source available; authenticated git operations will fail."
        return 0
    fi

    [ -x "$VAULT_AGENT_BOOTSTRAP" ] || {
        echo "[vault-agent] bootstrap missing or not executable: $VAULT_AGENT_BOOTSTRAP" >&2
        return 1
    }
    rm -f "$VAULT_TOKEN_FILE"
    # 1978-n8c6: wake on the sink being written, not on a one-second tick. The
    # agent wrote its token ~0.1 s after start and the old `sleep 1` held every
    # mirror start ~0.9 s longer (measured on yoga 2026-11-03). inotifyd starts
    # BEFORE the agent, so the write cannot fall between a check and the wait.
    # The 1 s read timeout is only the bound for noticing an agent that died;
    # no new cadence. Without inotifyd, the read is a plain `sleep 1`.
    _sink_events=""
    _sink_watch_pid=""
    if command -v inotifyd >/dev/null 2>&1; then
        _sink_events="/tmp/.vault-sink-events.$$"
        rm -f "$_sink_events"
        if mkfifo "$_sink_events" 2>/dev/null; then
            inotifyd - "$(dirname "$VAULT_TOKEN_FILE")":wy > "$_sink_events" 2>/dev/null &
            _sink_watch_pid=$!
            exec 8<>"$_sink_events"
        else
            _sink_events=""
        fi
    fi
    "$VAULT_AGENT_BOOTSTRAP" &
    VAULT_AGENT_PID=$!

    _deadline=$(( $(date +%s) + VAULT_AGENT_START_TIMEOUT ))
    _rc=2
    while [ "$(date +%s)" -lt "$_deadline" ]; do
        if [ -s "$VAULT_TOKEN_FILE" ]; then
            echo "[git-service] Vault Agent auto-auth ready (pid=$VAULT_AGENT_PID; renewable sink=$VAULT_TOKEN_FILE)"
            _rc=0
            break
        fi
        if ! kill -0 "$VAULT_AGENT_PID" 2>/dev/null; then
            wait "$VAULT_AGENT_PID" || true
            echo "[vault-agent] exited before writing a client-token sink" >&2
            _rc=1
            break
        fi
        if [ -n "$_sink_events" ]; then
            read -r -t 1 _sink_event <&8 || true
        else
            sleep 1
        fi
    done
    if [ -n "$_sink_watch_pid" ]; then
        kill "$_sink_watch_pid" 2>/dev/null || true
        exec 8<&-
        rm -f "$_sink_events"
    fi
    [ "$_rc" -eq 2 ] || return "$_rc"

    echo "[vault-agent] timed out after ${VAULT_AGENT_START_TIMEOUT}s waiting for auto-auth" >&2
    kill -TERM "$VAULT_AGENT_PID" 2>/dev/null || true
    wait "$VAULT_AGENT_PID" 2>/dev/null || true
    VAULT_AGENT_PID=""
    return 1
}

# 1998-mvrs (b): follow an enclave CA rotation without a mirror restart.
# Vault Agent loads its CA (vault-agent.hcl ca_cert, /etc/tillandsias/ca.crt,
# a symlink into the read-only ca-trust directory) once, when it builds its
# client, so after a rotation it kept the old CA and the mirror sat at
# agent-unauthenticated until restarted by hand (macuahuitl 2026-11-05).
# This watcher restarts the Agent when a VALID new CA appears. inotify on the
# directory (busybox inotifyd) when available, else a check once a minute,
# never faster (operator policy: non-real-time checks at minutes). An invalid
# certificate is reported once by name and the Agent keeps the CA it has;
# there is no restart loop.
CA_TRUST_DIR="${CA_TRUST_DIR:-/etc/tillandsias/ca-trust}"
CA_TRUST_POLL_SECS="${CA_TRUST_POLL_SECS:-60}"
case "$CA_TRUST_POLL_SECS" in ''|*[!0-9]*) CA_TRUST_POLL_SECS=60 ;; esac
[ "$CA_TRUST_POLL_SECS" -ge 60 ] || CA_TRUST_POLL_SECS=60
VAULT_AGENT_PID_FILE="${VAULT_AGENT_PID_FILE:-/tmp/tillandsias-vault-agent.pid}"

ca_trust_digest() {
    sha256sum "$CA_TRUST_DIR/intermediate.crt" 2>/dev/null | cut -c1-64
}

# Prints the reason a certificate is not a usable CA; prints nothing when it is.
ca_trust_invalid_reason() {
    _ct="$CA_TRUST_DIR/intermediate.crt"
    _ext="$(openssl x509 -in "$_ct" -noout -ext basicConstraints 2>/dev/null)" \
        || { echo "does not parse as an X.509 certificate"; return; }
    case "$_ext" in *CA:TRUE*) ;; *) echo "is not a CA certificate"; return ;; esac
    openssl x509 -in "$_ct" -noout -checkend 0 >/dev/null 2>&1 || echo "has expired"
}

restart_vault_agent_for_ca() {
    _old="$(cat "$VAULT_AGENT_PID_FILE" 2>/dev/null || true)"
    if [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null; then
        kill -TERM "$_old" 2>/dev/null || true
        _w=0
        while kill -0 "$_old" 2>/dev/null && [ "$_w" -lt 5 ]; do sleep 1; _w=$((_w + 1)); done
        kill -KILL "$_old" 2>/dev/null || true
    fi
    start_vault_agent
}

ca_trust_check() {
    _now="$(ca_trust_digest)"
    [ -n "$_now" ] || return 0
    [ "$_now" = "$CA_TRUST_SEEN" ] && return 0
    _why="$(ca_trust_invalid_reason)"
    if [ -n "$_why" ]; then
        if [ "$_now" != "$CA_TRUST_REFUSED" ]; then
            echo "[ca-trust] refused:ca_trust_invalid: the new enclave CA certificate $_why; Vault Agent keeps the previous CA" >&2
            CA_TRUST_REFUSED="$_now"
        fi
        return 0
    fi
    echo "[ca-trust] ok:ca-rotated:$(printf %.12s "$CA_TRUST_SEEN")->$(printf %.12s "$_now"): restarting Vault Agent on the new CA"
    CA_TRUST_SEEN="$_now"
    if restart_vault_agent_for_ca; then
        echo "[ca-trust] ok:vault-agent-restarted"
    else
        echo "[ca-trust] warn:vault-agent-restart-failed: see the [vault-agent] lines above" >&2
    fi
}

watch_ca_trust() {
    CA_TRUST_SEEN="$(ca_trust_digest)"
    CA_TRUST_REFUSED=""
    if command -v inotifyd >/dev/null 2>&1 && [ -d "$CA_TRUST_DIR" ]; then
        echo "[ca-trust] watching $CA_TRUST_DIR (inotify)"
        inotifyd - "$CA_TRUST_DIR:wmyn" | while read -r _ev; do ca_trust_check; done
    else
        echo "[ca-trust] watching $CA_TRUST_DIR every ${CA_TRUST_POLL_SECS}s (no inotifyd): a rotation leaves Vault Agent stale for up to that long"
        while sleep "$CA_TRUST_POLL_SECS"; do ca_trust_check; done
    fi
}

# CA certificate from podman secret.
# @trace spec:podman-secrets-integration, spec:git-mirror-service
# Git CLI uses GIT_SSL_CAINFO to trust custom CA certificates.
# This allows explicit-refspec git pushes to work through the enclave proxy.
if [ -f /run/secrets/tillandsias-ca-cert ]; then
    export GIT_SSL_CAINFO
    GIT_SSL_CAINFO=/run/secrets/tillandsias-ca-cert
    echo "CA certificate loaded from podman secret."
fi

# @trace spec:git-mirror-service, spec:secrets-management, spec:tillandsias-vault
# Upstream FETCH authentication (777-i7hf, live Windows repro 2026-08-16).
#
# Every upstream fetch this entrypoint performs — the empty-mirror seed, the
# startup retry/fast-forward fetches, and the periodic reconcile loop — used
# to run with NO credential helper. Only the push relay (relay-refs.sh) and
# the auth probe wired the Vault-backed helper. A PRIVATE upstream answers an
# anonymous fetch with 401; git, having no terminal, dies with "could not
# read Username for 'https://github.com'", and the mirror stays at ZERO refs
# forever while the port-level healthcheck keeps saying healthy — so every
# forge lane clones an empty repository and aborts (github.com/8007342/java,
# the first private upstream this stack served).
#
# Wire the helper ONCE here via git's documented environment form so every
# git child of this entrypoint (seed, retry-push fetches, reconciler ticks)
# inherits it. The empty first helper RESETS inherited helpers
# (credential.helper is additive, gitcredentials(7)) — the exact shape
# relay-refs.sh and probe-upstream-auth.sh already use. Public upstreams
# never trigger a credential challenge, so anonymous mirrors behave exactly
# as before; when Vault holds no token the helper fails loudly on stderr and
# GIT_TERMINAL_PROMPT=0 makes the fetch die crisply instead of probing a
# terminal that does not exist.
GIT_TERMINAL_PROMPT=0
GIT_CONFIG_COUNT=2
GIT_CONFIG_KEY_0=credential.helper
GIT_CONFIG_VALUE_0=""
GIT_CONFIG_KEY_1=credential.helper
GIT_CREDENTIAL_HELPER="${GIT_CREDENTIAL_HELPER:-/usr/local/bin/git-credential-tillandsias}"
GIT_CONFIG_VALUE_1="$GIT_CREDENTIAL_HELPER"
export GIT_TERMINAL_PROMPT GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 \
       GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1

# @trace spec:git-mirror-service
# Branch-namespace policy (rung 2, order 500): the DEFAULTS live HERE, in
# Tillandsias-owned config — the pre-receive hook CODE stays convention-
# neutral (the order-462 leak class) and reads these from its environment
# (entrypoint -> git daemon -> receive-pack -> hook). The grammar is the
# codified creation_regex from methodology/multi-host-development.yaml
# branch_namespaces; enforcement is WARN-ONLY at this rung (reject is a
# later rung). salvage/* skips the ledger-YAML gate (repair B4: a blocked
# agent must be able to land a half-edited tree for triage; validation
# re-runs at graduation/merge — rung-4 territory).
# All three defaults are UNSET-ONLY: a launcher serving a non-Tillandsias
# project may export them EMPTY to disable grammar warnings and gate
# exemptions entirely — the hook is silent when they are empty or absent.
TILLANDSIAS_DEFAULT_BRANCH_CREATION_REGEX='^refs/heads/(main|gh-pages|(linux|windows|osx)-next|release/[A-Za-z0-9._/-]+|revert-[A-Za-z0-9-]+|claude/[A-Za-z0-9._-]+|agent/[a-z0-9][a-z0-9-]{0,31}/[a-z0-9][a-z0-9._-]{0,47}/20[0-9]{6}-[a-z0-9][a-z0-9-]{0,47}|work/[0-9]{3,4}-[a-z0-9]{4}|salvage/[a-z0-9][a-z0-9-]{0,31}/20[0-9]{6}-[a-z0-9][a-z0-9-]{0,47})$'
if [ "${TILLANDSIAS_BRANCH_CREATION_REGEX+set}" != "set" ]; then
    TILLANDSIAS_BRANCH_CREATION_REGEX="$TILLANDSIAS_DEFAULT_BRANCH_CREATION_REGEX"
fi
if [ "${TILLANDSIAS_BRANCH_GRAMMAR_HINT+set}" != "set" ]; then
    TILLANDSIAS_BRANCH_GRAMMAR_HINT='main | linux-next | windows-next | osx-next | gh-pages | release/* | claude/* | revert-* | agent/<host>/<base>/<yyyymmdd>-<slug> | work/<order> | salvage/<host>/<yyyymmdd>-<slug>'
fi
if [ "${TILLANDSIAS_YAML_GATE_EXEMPT_REFS+set}" != "set" ]; then
    TILLANDSIAS_YAML_GATE_EXEMPT_REFS='refs/heads/salvage/* refs/heads/forge-snapshot/*'
fi
# The rescue-ref namespace the discipline check (1443-uit6) always admits, and
# how its messages name it. Config, not hook code, like every other branch
# convention (order-462 leak class; litmus:git-mirror-yaml-gate-shape).
if [ "${TILLANDSIAS_RESCUE_REF_GLOB+set}" != "set" ]; then
    TILLANDSIAS_RESCUE_REF_GLOB='salvage/*/*'
fi
if [ "${TILLANDSIAS_RESCUE_REF_HINT+set}" != "set" ]; then
    TILLANDSIAS_RESCUE_REF_HINT='salvage/<host>/<yyyymmdd>-<slug>'
fi
# Where the discipline seed lives (1490-zw87). A level-2 project carries its
# seed on the INTEGRATION branch long before the default branch (HEAD) gets it
# through a release, so reading HEAD first published level 0 for a level-2
# project on the first live mirror. Space-separated refs, tried in order,
# before HEAD. Config, not hook code (order-462 class).
if [ "${TILLANDSIAS_DISCIPLINE_SEED_REFS+set}" != "set" ]; then
    TILLANDSIAS_DISCIPLINE_SEED_REFS='refs/heads/linux-next'
fi
# CI workflow budget (order 598). UNSET-ONLY like the rest: an end-user project
# that legitimately runs its own GitHub Actions exports this EMPTY and the gate
# disappears. For Tillandsias, release.yml is the only workflow permitted to
# consume paid minutes — signing needs GitHub secrets, everything else runs on
# local hardware via scripts/release-preflight.sh and the pre-push gate.
if [ "${TILLANDSIAS_CI_WORKFLOW_ALLOWLIST+set}" != "set" ]; then
    TILLANDSIAS_CI_WORKFLOW_ALLOWLIST='release.yml'
fi
export TILLANDSIAS_BRANCH_CREATION_REGEX TILLANDSIAS_BRANCH_GRAMMAR_HINT TILLANDSIAS_YAML_GATE_EXEMPT_REFS TILLANDSIAS_RESCUE_REF_GLOB TILLANDSIAS_RESCUE_REF_HINT TILLANDSIAS_DISCIPLINE_SEED_REFS
export TILLANDSIAS_CI_WORKFLOW_ALLOWLIST
if [ -n "$TILLANDSIAS_BRANCH_CREATION_REGEX" ]; then
    echo "[git-service] branch-name grammar active (warn-only, rung 2); yaml-gate exempt refs: ${TILLANDSIAS_YAML_GATE_EXEMPT_REFS:-none}"
else
    echo "[git-service] branch-name grammar disabled (TILLANDSIAS_BRANCH_CREATION_REGEX is empty)"
fi

# @trace spec:git-mirror-service
# Seed the project's bare repo + install the receive hooks.
#
# The forge pushes via `git://git-service/<project>` (see
# `rewrite_origin_for_enclave_push` in images/default/lib-common.sh). The bare
# repo at /srv/git/<project> is what `git daemon --base-path=/srv/git` serves
# for the path `/<project>`. Without this block the daemon would respond with
# "fatal: '/<project>' does not appear to be a git repository" on the very
# first push.
#
# Idempotent: re-running on each container start only re-creates files that
# don't exist yet. The bare repo lives on a named podman volume mounted at
# /srv/git so committed objects survive container restarts.
if [ -n "$PROJECT" ]; then
    PROJECT_REPO="$GIT_SERVICE_ROOT/$PROJECT"
    if [ ! -d "$PROJECT_REPO" ]; then
        echo "[git-service] initializing bare repo at $PROJECT_REPO"
        git init --bare "$PROJECT_REPO"
        # @trace spec:git-mirror-service
        # Unborn-HEAD fix (2026-07-20): `git init --bare` points HEAD at
        # refs/heads/master (Alpine default). Upstream may have NO master, so
        # a clone of the seeded mirror exits 0 with "remote HEAD refers to
        # nonexistent ref" and an EMPTY working tree — which the order-452
        # guest assert then escalates to a deterministic crash of EVERY
        # harness launch. Point HEAD at the launcher-declared branch NOW
        # (symbolic-ref accepts unborn branches); the seed fetch below makes
        # it cloneable, and ensure-mirror-head repairs volumes created before
        # this fix. plan/issues/mirror-bare-repo-unborn-head-breaks-all-clones-2026-07-20.md
        if [ -n "$TILLANDSIAS_PROJECT_DEFAULT_BRANCH" ]; then
            git -C "$PROJECT_REPO" symbolic-ref HEAD "refs/heads/$TILLANDSIAS_PROJECT_DEFAULT_BRANCH"
            echo "[git-service] HEAD -> refs/heads/$TILLANDSIAS_PROJECT_DEFAULT_BRANCH (launcher default branch)"
        fi
    fi
    # @trace spec:git-mirror-service
    # Receive policy is an EVERY-START migration, not one-time initialization.
    # The bare repository is a persistent named volume, so placing these writes
    # in the creation branch silently left every pre-existing mirror permissive.
    # Pre-receive enforces stronger all-ref delete plus branch non-fast-forward
    # policy before the privileged relay; receive-pack evaluates these config
    # keys only after the hook and denyDeletes is branch-scoped in practice, so
    # repo config alone cannot prevent upstream/local split-brain.
    git -C "$PROJECT_REPO" config receive.denyNonFastForwards true
    git -C "$PROJECT_REPO" config receive.denyDeletes true
    git -C "$PROJECT_REPO" config receive.fsckObjects true
    echo "[git-service] enforced receive hardening on $PROJECT_REPO (deny ref deletes/branch rewinds; fsck objects)"
    # http.receivepack is deliberately NOT enabled (order 423/426). Git
    # documents it as enabling push "for all users, including anonymous users",
    # and the mirror serves no authenticated HTTP. All forge transport is
    # git:// (see write_forge_gitconfig, which injects
    # url.git://tillandsias-git/<project>.insteadOf). Leaving it on gave the
    # mirror a second anonymous write path with no consumer.
    git -C "$PROJECT_REPO" config --unset-all http.receivepack 2>/dev/null || true
    if [ -n "$TILLANDSIAS_PROJECT_REMOTE_URL" ]; then
        # Redact any embedded credentials in the URL we log (defense in depth;
        # the launcher should pass a clean URL).
        REDACTED_URL="$(echo "$TILLANDSIAS_PROJECT_REMOTE_URL" | sed -E 's#https://[^@/]+@#https://***@#')"
        echo "[git-service] setting $PROJECT_REPO origin to $REDACTED_URL"
        # 1977-xpus: set-url, never remove+add. `git remote remove` deletes the
        # remote's tracking refs, so on this persistent volume every warm start
        # re-listed every upstream branch as new and the forge waited 6.7-12 s
        # for it (measured on yoga 2026-11-03).
        if git -C "$PROJECT_REPO" remote get-url origin >/dev/null 2>&1; then
            git -C "$PROJECT_REPO" remote set-url origin "$TILLANDSIAS_PROJECT_REMOTE_URL"
        else
            git -C "$PROJECT_REPO" remote add origin "$TILLANDSIAS_PROJECT_REMOTE_URL"
        fi
        # @trace spec:git-mirror-service
        # Reconciliation fetches land in remote-tracking refs ONLY. The old
        # "+refs/*:refs/*" mapped upstream branches directly onto the mirror's
        # EXPORTED refs/heads/*, so a reconcile fetch run while upstream was
        # stale force-overwrote a just-received branch before the post-receive
        # hook relayed it — GitHub advanced, the mirror stayed behind, and only
        # an identical second push converged them (order 301). tagOpt=--no-tags
        # stops implicit tag writes during that reconcile fetch. Empty mirrors
        # are seeded with an explicit heads/tags refspec in the retry loop.
        git -C "$PROJECT_REPO" config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"
        git -C "$PROJECT_REPO" config remote.origin.tagOpt "--no-tags"
    else
        echo "[git-service] no TILLANDSIAS_PROJECT_REMOTE_URL set; pushes remain durable in the local-only mirror"
    fi
    # Hooks are Tillandsias-owned runtime code. Refresh them on every start so
    # existing named volumes cannot retain obsolete ack semantics after an
    # image upgrade.
    cp "$GIT_SERVICE_SHARE/post-receive-hook.sh" "$PROJECT_REPO/hooks/post-receive"
    cp "$GIT_SERVICE_SHARE/pre-receive-hook.sh" "$PROJECT_REPO/hooks/pre-receive"
    cp "$GIT_SERVICE_SHARE/relay-refs.sh" "$PROJECT_REPO/hooks/tillandsias-relay-refs"
    chmod +x "$PROJECT_REPO/hooks/post-receive" \
        "$PROJECT_REPO/hooks/pre-receive" \
        "$PROJECT_REPO/hooks/tillandsias-relay-refs"
    echo "[git-service] refreshed relay-verified receive hooks at $PROJECT_REPO/hooks"
fi

# Offline regression seam: execute the same existing-volume migration and hook
# refresh as a real start, then stop before Vault/daemon startup. The production
# launcher never sets this variable.
if [ "${TILLANDSIAS_GIT_SERVICE_SETUP_ONLY:-0}" = "1" ]; then
    echo "[git-service] setup-only startup complete"
    exit 0
fi

# @trace spec:git-mirror-service
# Retry-on-startup: re-push refs that may have been stranded from a previous
# session created by an older image with post-receive relay semantics.
#
# CRITICAL: We push EACH LOCAL BRANCH and EACH LOCAL TAG by name, NOT with
# `git push --mirror`. The mirror is a sparse cache holding only refs the
# forge has touched — `--mirror` would delete every branch and tag upstream
# that this enclave doesn't have, which nearly destroyed the upstream repo
# before wave 24. Always use the explicit per-ref form here.
#
# Errors are logged but don't block the daemon; the next forge commit will
# trigger the pre-receive relay, which fails the client push if upstream is
# still unavailable.
# Pick a writable log path. Under --read-only the bind-mounted /var/log/...
# isn't always available; fall through to /tmp (the image's tmpfs) or skip.
GIT_RETRY_LOG=""
for candidate in /var/log/tillandsias/git-push.log /tmp/git-push.log; do
    dir="$(dirname "$candidate")"
    if [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null; then
        if { : >> "$candidate"; } 2>/dev/null; then
            GIT_RETRY_LOG="$candidate"
            break
        fi
    fi
done
retry_msg() {
    local timestamp
    timestamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '?')"
    if [ -n "$GIT_RETRY_LOG" ]; then
        { echo "$timestamp $1" >> "$GIT_RETRY_LOG"; } 2>/dev/null || true
    fi
    echo "$1"
}

# @trace spec:git-mirror-service
# ensure-mirror-head repairs an unborn HEAD (see the script's header and
# plan/issues/mirror-bare-repo-unborn-head-breaks-all-clones-2026-07-20.md).
# ENSURE_HEAD is overridable so offline fixtures exercise the exact same
# implementation this entrypoint runs (same pattern as RELAY_REF below).
# Exit 3 (no heads yet — still seeding) is expected and non-fatal.
ENSURE_HEAD="${ENSURE_HEAD:-/usr/local/share/git-service/ensure-mirror-head}"
# 1910-nb6m: the empty-mirror seed, with transport retries (same override
# pattern, so fixtures run the exact script).
SEED_MIRROR="${SEED_MIRROR:-/usr/local/share/git-service/seed-mirror}"
ensure_mirror_head() {
    OUT="$("$ENSURE_HEAD" "$1" 2>&1)" && rc=0 || rc=$?
    [ -n "$OUT" ] && retry_msg "[git-mirror] $OUT"
    [ "$rc" -eq 3 ] && return 0
    return "$rc"
}

# @trace spec:git-mirror-service
# Order 449: continuous bounded-window reconcile. The mirror used to advance
# its EXPORTED heads from upstream only at container start (452) or on a push
# failure, so a host coordinator pushing DIRECT to origin left long-lived
# mirrors serving stale heads mid-session — a forge agent cloned stale,
# committed, and its push diverged (Hy3, live 2026-07-20). This loop runs the
# same NON-forced exported-head fast-forward every RECONCILE_INTERVAL seconds
# (default 120 — the "bounded window" of order 449's exit criterion), via the
# shared reconcile-exported-heads pass (RECONCILE_HEADS overridable so
# fixtures exercise the exact same implementation). Diverged heads carrying
# un-relayed agent commits are never clobbered (non-forced); offline
# upstreams keep serving last-known-good heads.
RECONCILE_HEADS="${RECONCILE_HEADS:-/usr/local/share/git-service/reconcile-exported-heads}"
MIRROR_RECONCILE_INTERVAL="${MIRROR_RECONCILE_INTERVAL:-120}"
MIRROR_RECONCILER_PID=""

# @trace spec:git-mirror-service
# Order 756-2jnj: non-mutating upstream WRITE-authorization probe. Publishes
# refs/tillandsias/upstream-auth/<state>/<epoch> in each mirror so the forge
# credential guard (scripts/check-credential-channel.sh) can require BOTH
# mirror reachability AND current upstream push authorization before worker
# drain — the 2026-08-15 forge lost two commits because a GitHub 403 surfaced
# only at the first push, hours in. Runs once after the startup sweep and on
# every reconciler tick, which bounds verdict staleness to
# MIRROR_RECONCILE_INTERVAL (the guard rejects verdicts older than its
# TILLANDSIAS_CRED_AUTH_MAX_AGE, default 900s). AUTH_PROBE is overridable so
# offline fixtures exercise the exact same implementation (RELAY_REF pattern).
AUTH_PROBE="${AUTH_PROBE:-/usr/local/share/git-service/probe-upstream-auth}"
run_auth_probe() {
    if [ ! -x "$AUTH_PROBE" ]; then
        retry_msg "[git-mirror] upstream-auth probe NOT run: $AUTH_PROBE missing"
        return 0
    fi
    OUT="$("$AUTH_PROBE" "$1" 2>&1)" || true
    [ -n "$OUT" ] && retry_msg "[git-mirror] upstream-auth: $OUT"
    return 0
}

# @trace spec:git-mirror-service
# Order 1350-ku7v (T1): publish the mirror's SYNC STATE on the same lifecycle
# as the auth verdict — once after the startup sweep and on every reconciler
# tick — so its staleness is bounded by MIRROR_RECONCILE_INTERVAL for the same
# reason the auth verdict's is.
#
# THE CADENCE IS THE RECONCILER'S ON PURPOSE, not a timer of its own. The
# reconciler tick is the moment the tracking refs this state is computed from
# have just been refreshed; publishing on any other schedule would report a
# distance measured against data of unrelated age, and "behind by 0" computed
# against an hour-old fetch is the exact false comfort this row was filed
# about.
#
# A MISSING PUBLISHER IS ANNOUNCED, NEVER SILENT. An absent sync-state must
# read to a consumer as not-current (fail closed), and a mirror that cannot
# publish one has to say so here — otherwise the only evidence is an absence,
# which is indistinguishable from a mirror nobody asked.
SYNC_STATE="${SYNC_STATE:-/usr/local/share/git-service/publish-sync-state}"
run_sync_state() {
    if [ ! -x "$SYNC_STATE" ]; then
        retry_msg "[git-mirror] sync-state NOT published: $SYNC_STATE missing"
        return 0
    fi
    OUT="$("$SYNC_STATE" "$1" 2>&1)" || true
    [ -n "$OUT" ] && retry_msg "[git-mirror] sync-state: $OUT"
    return 0
}

# @trace spec:git-mirror-service, spec:branch-discipline
# Order 1443-uit6: publish the branch discipline this mirror enforces as
# refs/tillandsias/discipline/<level>/<enforcement>/<derived>/<digest>/<epoch>,
# on the same lifecycle as the auth verdict and the sync state: once after the
# startup sweep and on every reconcile tick, right after the fetch that may
# have brought in a changed seed. A missing publisher is announced.
PUBLISH_DISCIPLINE="${PUBLISH_DISCIPLINE:-/usr/local/share/git-service/publish-discipline}"
run_publish_discipline() {
    if [ ! -x "$PUBLISH_DISCIPLINE" ]; then
        retry_msg "[git-mirror] discipline NOT published: $PUBLISH_DISCIPLINE missing"
        return 0
    fi
    OUT="$("$PUBLISH_DISCIPLINE" "$1" 2>&1)" || true
    [ -n "$OUT" ] && retry_msg "[git-mirror] discipline: $OUT"
    return 0
}

# @trace spec:git-mirror-service
# Order 1310-rec6 step 2: after the tick's fetch (reconcile) and the sync-state
# publish, decide BROKEN in the mirror's own terms: heads still unrelayed are
# retried and classified by the failing layer, with hysteresis, and published
# as refs/tillandsias/relay-state/*. Runs AFTER the fetch on purpose: judged on
# a stale tracking ref, every successful lane push reads as unrelayed.
PUBLISH_RELAY_STATE="${PUBLISH_RELAY_STATE:-/usr/local/share/git-service/publish-relay-state}"
run_publish_relay_state() {
    if [ ! -x "$PUBLISH_RELAY_STATE" ]; then
        retry_msg "[git-mirror] relay-state NOT published: $PUBLISH_RELAY_STATE missing"
        return 0
    fi
    OUT="$(RELAY_REF="$1/hooks/tillandsias-relay-refs" "$PUBLISH_RELAY_STATE" "$1" 2>&1)" || true
    [ -n "$OUT" ] && retry_msg "[git-mirror] relay-state: $OUT"
    return 0
}

start_mirror_reconciler() {
    if [ ! -x "$RECONCILE_HEADS" ]; then
        retry_msg "[git-mirror] periodic reconciler NOT started: $RECONCILE_HEADS missing"
        return 0
    fi
    (
        while true; do
            sleep "$MIRROR_RECONCILE_INTERVAL"
            for m in "$GIT_SERVICE_ROOT"/*; do
                [ -d "$m" ] || continue
                OUT="$("$RECONCILE_HEADS" "$m" 2>&1)" || true
                [ -n "$OUT" ] && retry_msg "[git-mirror] periodic: $OUT"
                # Refresh the upstream write-authorization verdict every tick
                # so the forge guard's freshness bound holds (order 756-2jnj).
                run_auth_probe "$m"
                # And the sync state, immediately after the reconcile that
                # refreshed the tracking refs it reads (order 1350-ku7v).
                run_sync_state "$m"
                run_publish_relay_state "$m"
                run_publish_discipline "$m"
            done
        done
    ) &
    MIRROR_RECONCILER_PID=$!
    echo "[git-service] periodic exported-head reconciler started (pid=$MIRROR_RECONCILER_PID, every ${MIRROR_RECONCILE_INTERVAL}s)"
}

# ── Order 437/441: START THE DAEMON FIRST ──────────────────────────────
# Clone-only forges (order 437) clone from git://tillandsias-git the instant
# they launch, and the per-ref startup retry-push (order 441) can take minutes
# over a large ref set. When the daemon started only AFTER that sweep, every
# forge launched during the sweep failed its clone with "connection refused"
# and crashed (live 2026-07-20: Codex and OpenCode both died on clone). The
# sweep is a BACKGROUND recovery task and must not gate the daemon that serves
# clones. So: Vault Agent + trap + daemon come up here; the sweep runs afterwards
# while the daemon already serves.
shutdown_git_service() {
    exit_status="${1:-0}"
    # This function is also the EXIT trap. Clear every trap before its final
    # exit so a startup error or daemon failure cannot recurse through cleanup,
    # and preserve the original nonzero status rather than hiding it as success.
    trap - EXIT SIGTERM SIGINT
    echo "[git-service] shutting down..."
    # Stop Agent before revoking its current sink token. Revoking first leaves
    # a race in which Agent observes the invalid token, re-authenticates, and
    # writes a fresh token between revoke-self and process termination.
    # 1998-mvrs (b): stop the CA watcher first, so it cannot restart the
    # Agent being stopped, and stop an Agent it restarted (known by its pid file).
    [ -n "${CA_TRUST_WATCH_PID:-}" ] && kill -TERM "$CA_TRUST_WATCH_PID" 2>/dev/null || true
    _restarted="$(cat "$VAULT_AGENT_PID_FILE" 2>/dev/null || true)"
    if [ -n "$_restarted" ] && [ "$_restarted" != "$VAULT_AGENT_PID" ]; then
        kill -TERM "$_restarted" 2>/dev/null || true
    fi
    if [ -n "$VAULT_AGENT_PID" ]; then
        kill -TERM "$VAULT_AGENT_PID" 2>/dev/null || true
        agent_waited=0
        while kill -0 "$VAULT_AGENT_PID" 2>/dev/null && [ "$agent_waited" -lt 5 ]; do
            sleep 1
            agent_waited=$((agent_waited + 1))
        done
        kill -KILL "$VAULT_AGENT_PID" 2>/dev/null || true
        wait "$VAULT_AGENT_PID" 2>/dev/null || true
        VAULT_AGENT_PID=""
    fi
    # With re-auth now quiesced, revoke the stable current sink token. The host
    # independently destroys the reusable SecretID accessor and removes its
    # Podman secret.
    if [ -s "$VAULT_TOKEN_FILE" ] && command -v vault-cli >/dev/null 2>&1; then
        vault-cli revoke-self >/dev/null 2>&1 || true
    fi
    for pid in "${CA_TRUST_WATCH_PID:-}" "$(cat "$VAULT_AGENT_PID_FILE" 2>/dev/null || true)" "${GIT_DAEMON_PID:-}" "$VAULT_AGENT_PID" "$MIRROR_RECONCILER_PID"; do
        [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null || true
    done
    exit "$exit_status"
}
trap 'shutdown_git_service $?' EXIT
trap 'shutdown_git_service 0' SIGTERM SIGINT

# Install cleanup before the first long-lived child starts. A signal or
# bootstrap error during Agent's bounded readiness wait must still quiesce the
# child, revoke any token sink it wrote, and leave a failing exit status.
start_vault_agent
start_mirror_reconciler
if [ -r /run/secrets/vault-approle ] && [ "${TILLANDSIAS_CA_TRUST_WATCH:-1}" = "1" ]; then
    watch_ca_trust &
    CA_TRUST_WATCH_PID=$!
fi
# receive-pack IS enabled — it is the forge's live push path (order 450).
#
# Order 423 removed --enable=receive-pack to close an "anonymous write path",
# but the authenticated replacement (order 322, smart HTTP) never shipped, so
# every forge push broke ("access denied or repository not exported"). Diagnosed
# by Hy3 in-forge 2026-07-20.
#
# The daemon remains anonymous inside the enclave: any reachable peer can still
# create branches or fast-forward them and make the privileged relay carry those
# updates upstream. Order 579 contains ref deletion/branch-rewind damage before that
# relay, but it is NOT client authentication or authorization. Order 322/451's
# per-agent authenticated transport remains the zero-trust fix; until then,
# receive-pack on the internal-only daemon is only the working interim path.
# The order-423 LIGHTTPD/git-http-backend removal stays — that WAS dead code and
# a genuine anonymous path; only this live daemon push path is restored.
git daemon \
    --reuseaddr \
    --export-all \
    --enable=receive-pack \
    --base-path="$GIT_SERVICE_ROOT" \
    --listen=0.0.0.0 \
    --port=9418 \
    --verbose &
GIT_DAEMON_PID=$!
echo "$(date -Is) [git-service] daemon listening on 9418 (clones available; startup sweep runs in background)" >> "$SLOG"

# ── Order 749-54pv (design T4+T5): authenticated ssh push lane ─────────────
# Behind TILLANDSIAS_MIRROR_SSHD=1 until the T11 staged migration flips the
# default. Failure is LOUD but non-fatal: the anonymous mirror lane above must
# keep serving clones; an absent ssh lane means pushes have no authenticated
# path, which the T13 litmus makes a named failure rather than a fallback.
# ── Order 1313-prin: the mirror's SECOND Vault identity (host-cert signer) ──
#
# sshd-identity.sh requests a host certificate from
# ssh-host-signer/sign/host-<mid>. The RELAY identity (git-mirror-agent) is
# refused there by design — its token carries only git-mirror-policy, and the
# per-mirror signer policy is deliberately NOT attached to that shared role,
# because one role carrying every mirror's policy would let project A's mirror
# sign project B's host certificates (D12). So signing needs its own identity,
# its own agent and its own sink, and the launcher points
# TILLANDSIAS_VAULT_TOKEN_FILE at that sink.
#
# MEASURED BEFORE THIS EXISTED (lenovinha 2026-09-20): the signer answered
# http=403 permission denied, and auth/token/lookup-self inside this container
# returned policies ["default","git-mirror-policy"].
#
# FAILS CLOSED BY CONSTRUCTION: if the signer material is absent, no signer
# sink is written, sshd-identity.sh finds no token at the path it was given and
# the lane stays ABSENT with the existing loud warning. It does NOT silently
# borrow the relay token — that would hand certificate-minting power to the
# identity that reaches GitHub.
start_signer_vault_agent() {
    _signer_doc="${TILLANDSIAS_SIGNER_APPROLE_DOCUMENT:-/run/secrets/vault-approle-signer}"
    if [ ! -r "$_signer_doc" ]; then
        echo "[vault-agent-signer] no signer AppRole material at $_signer_doc; the ssh push lane will stay ABSENT (1313-prin)" >&2
        return 1
    fi
    [ -x "$VAULT_AGENT_BOOTSTRAP" ] || {
        echo "[vault-agent-signer] bootstrap missing or not executable: $VAULT_AGENT_BOOTSTRAP" >&2
        return 1
    }
    _signer_sink="${TILLANDSIAS_VAULT_TOKEN_FILE:-/tmp/tillandsias-vault-signer-token}"
    rm -f "$_signer_sink"
    # The bootstrap takes every path from the environment, so the SAME script
    # drives both agents and nothing about it needed changing for this.
    VAULT_APPROLE_DOCUMENT="$_signer_doc" \
    VAULT_AGENT_CONFIG=/etc/tillandsias/vault-agent-signer.hcl \
    VAULT_ROLE_ID_FILE=/tmp/tillandsias-vault-signer-role-id \
    VAULT_SECRET_ID_FILE=/tmp/tillandsias-vault-signer-secret-id \
        "$VAULT_AGENT_BOOTSTRAP" &
    SIGNER_AGENT_PID=$!

    _waited=0
    while [ "$_waited" -lt "$VAULT_AGENT_START_TIMEOUT" ]; do
        if [ -s "$_signer_sink" ]; then
            echo "$(date -Is) [git-service] signer Vault Agent ready (pid=$SIGNER_AGENT_PID; sink=$_signer_sink)" >> "$SLOG"
            return 0
        fi
        # CAPTURE THE DEATH, do not assume the wait will end: an agent that
        # exits before writing its sink must be reported as that, not as a
        # timeout, because the two have different causes and different fixes.
        if ! kill -0 "$SIGNER_AGENT_PID" 2>/dev/null; then
            wait "$SIGNER_AGENT_PID" || true
            echo "[vault-agent-signer] exited before writing its client-token sink" >&2
            return 1
        fi
        sleep 1
        _waited=$((_waited + 1))
    done
    echo "[vault-agent-signer] timed out after ${VAULT_AGENT_START_TIMEOUT}s waiting for its sink" >&2
    return 1
}

if [ "${TILLANDSIAS_MIRROR_SSHD:-0}" = "1" ]; then
    start_signer_vault_agent || true
    if ! /usr/local/bin/sshd-identity.sh ensure; then
        echo "WARNING: fail:sshd-identity:ensure — authenticated push lane ABSENT; anonymous mirror continues (749-54pv; lane flip is T11)" >&2
        echo "$(date -Is) [git-service] WARNING sshd-identity ensure failed; ssh push lane absent" >> "$SLOG"
    else
        echo "$(date -Is) [git-service] sshd identity lane ready on ${TILLANDSIAS_SSHD_PORT:-2222}" >> "$SLOG"
    fi
fi

# Only do this on a real mirror tree (skip empty/init'ing service).
#
# Safety: build an explicit refspec list from this mirror's local refs.
# Anything not in /srv/git/<project>/refs/ is NOT touched upstream. We never
# pass `--mirror` or `--all` here because the mirror is sparse by design.
# ORDER 1968-psy9. THE PER-REF STARTUP RETRY-PUSH RUNS AFTER READY, AND NOT AT
# ALL WITHOUT AN UPSTREAM CREDENTIAL. MEASURED on yoga 2026-11-02: it walked
# 1489 refs one push each, every one refused "HTTPS upstream credential is
# unavailable", for 49.3 s, and READY waited for all of it, so every warm forge
# launch waited too. The seed fetch and the exported-head fast-forward above
# still run BEFORE READY (a forge must clone current heads); only this
# mirror->GitHub recovery relay moves after it.
#
# The credential test is relay-refs.sh's own: an https remote needs
# secret/github/token readable through the Vault Agent sink. Without it every
# per-ref push would fail the same way, so the whole sweep is ONE line. The next
# forge push relays through the live hook as before.
_startup_upstream_credential() {
    case "$1" in
        https://*) ;;
        *) return 0 ;;  # ssh / local remotes are not gated on the GitHub token
    esac
    command -v vault-cli >/dev/null 2>&1 || return 1
    [ -r "${VAULT_TOKEN_FILE:-/run/secrets/vault-token}" ] || return 1
    vault-cli read -field=token secret/github/token >/dev/null 2>&1
}

# startup_retry_push <mirror> <remote> <ref-count>
startup_retry_push() {
    mirror="$1"; REMOTE="$2"; REF_COUNT="$3"
    if ! _startup_upstream_credential "$REMOTE"; then
        retry_msg "[git-mirror] Startup retry-push SKIPPED: $mirror -> $REMOTE ($REF_COUNT ref(s)): no upstream credential, so every per-ref push would be refused. Run GitHub Login; the next forge push relays through the live hook."
        return 0
    fi
    # Per-ref relay (order 441): the OLD sweep fed ALL refs to one
    # `git push --atomic` call, so a single stranded (non-fast-forward) ref
    # rejected the ENTIRE transaction and no fast-forwardable ref was flushed.
    # We now relay each ref as its own atomic transaction: a fast-forwardable
    # ref reaches upstream even when a sibling ref is stranded, and a stranded
    # ref is logged BY NAME rather than silently failing the whole sweep. The
    # LIVE single-push path (relay-refs.sh) keeps its own `git push --atomic`
    # and the never-`--mirror`/`--all` invariant untouched.
    #
    # RELAY_REF is overridable (fixtures point it at a mock) so the per-ref
    # loop can be exercised offline.
    RELAY_REF="${RELAY_REF:-hooks/tillandsias-relay-refs}"
    retry_msg "[git-mirror] Startup retry-push: $mirror -> $REMOTE (refs=$REF_COUNT, per-ref)"
    stranded=""
    for ref in $(git -C "$mirror" for-each-ref --format='%(refname)' refs/heads refs/tags 2>/dev/null); do
        NEWSHA="$(git -C "$mirror" rev-parse "$ref")"
        # This is a startup recovery relay, not a receive-pack creation. Using
        # current==old lets the privileged helper verify the local ref exactly
        # before it constructs an upstream refspec.
        RECORD="${NEWSHA} ${NEWSHA} ${ref}"
        if OUTPUT="$(printf '%s\n' "$RECORD" | (cd "$mirror" && "${RELAY_REF}") 2>&1)"; then
            retry_msg "[git-mirror] Startup retry-push OK: $ref"
        else
            # ORDER 1350-ku7v. A STRANDED TAG IS EXPECTED, NOT A FAULT, and the
            # line has to say so or three of them after every cut read as three
            # failures. The pre-push refspec is heads-only
            # (`+refs/heads/*:refs/remotes/origin/*` in relay-refs.sh), so an
            # upstream tag move NEVER reaches this mirror; the sweep then offers
            # its own older tag, upstream refuses to clobber, and the ref is
            # stranded by design. Measured on lenovinha 2026-09-22:
            # latest/stable/unstable survived a full container restart while
            # upstream had moved. Tags are deliberately outside the sync state
            # (coordinator's ruling) until a consumer needs them from the mirror.
            case "$ref" in
                refs/tags/*)
                    retry_msg "[git-mirror] Startup retry-push STRANDED (expected, not a fault): $ref — the pre-push refspec is heads-only so upstream tag moves never reach this mirror; a cut leaves this stale by design (1350-ku7v) — $OUTPUT"
                    ;;
                *)
                    retry_msg "[git-mirror] Startup retry-push STRANDED (logged by name): $ref — $OUTPUT"
                    ;;
            esac
            stranded="${stranded:+$stranded }$ref"
        fi
    done
    if [ -n "$stranded" ]; then
        retry_msg "[git-mirror] Startup retry-push: $REF_COUNT ref(s) attempted; stranded=$stranded"
    fi
}

PENDING_RETRY_PUSH=""
for mirror in "$GIT_SERVICE_ROOT"/*; do
    [ -d "$mirror" ] || continue
    # Repair an unborn HEAD on ANY mirror before transport work — including
    # local-only mirrors (no origin) that skip the fetch paths below but
    # already hold forge-pushed heads a clone must be able to check out.
    ensure_mirror_head "$mirror" || true
    REMOTE="$(git -C "$mirror" remote get-url origin 2>/dev/null || true)"
    [ -n "$REMOTE" ] || continue

    # Seed an empty mirror or skip if it has no upstream
    if ! git -C "$mirror" rev-parse --quiet --verify HEAD >/dev/null 2>&1 \
       && [ -z "$(git -C "$mirror" for-each-ref --format='%(refname)' refs/heads refs/tags 2>/dev/null)" ]; then
        retry_msg "[git-mirror] Startup: $mirror has no refs but has origin. Fetching upstream to seed mirror."
        # @trace spec:git-mirror-service
        # Seed the exported refs explicitly. The configured default refspec only
        # populates refs/remotes/origin/* (safe reconciliation), which would
        # leave a fresh mirror with no cloneable heads/tags. This one-time seed
        # writes local heads and tags directly so clones over the git daemon see
        # them; subsequent reconcile fetches use the safe tracking refspec.
        # 1910-nb6m: seed-mirror retries a transport failure with backoff.
        if ! FETCH_OUTPUT="$("$SEED_MIRROR" "$mirror" 2>&1)"; then
            case "$FETCH_OUTPUT" in
                # @trace spec:git-mirror-service
                # 777-i7hf/731-eupn honesty: an auth refusal must never read
                # like "upstream empty". Name the credential channel so the
                # operator repairs Vault/GitHub login, not the upstream repo.
                *"could not read Username"*|*"terminal prompts disabled"*|*"Authentication failed"*|*"Invalid username or password"*|*"error: 401"*|*"error: 403"*)
                    retry_msg "[git-mirror] Seed fetch failed: UPSTREAM AUTH REFUSED — the upstream demands credentials (private repository?) and none were accepted. This is NOT an empty upstream. Check the [vault-agent] log and the Vault GitHub token (GitHub Login). $FETCH_OUTPUT"
                    ;;
                *"wrong version number"*|*"TLS connect error"*|*"SSL routines"*)
                    # 2832-kbtq: TLS to the proxy failed; measured on v56.12.12.1 darwin
                    # as 18 min of "wrong version number" behind a 1205 s silent gate.
                    SEED_NOT_READY="seed-failed:tls-to-proxy:$(basename "$mirror")"
                    retry_msg "[git-mirror] Seed fetch failed: TLS TO THE PROXY FAILED — the proxy answered something that is not TLS. Check tillandsias-proxy and this container's HTTPS_PROXY. $FETCH_OUTPUT"
                    ;;
                *)
                    retry_msg "[git-mirror] Seed fetch failed: $FETCH_OUTPUT"
                    ;;
            esac
            [ -n "${SEED_NOT_READY:-}" ] || SEED_NOT_READY="seed-failed:$(basename "$mirror")"
        fi
        # The seed just wrote refs/heads/* into a repo whose HEAD may still
        # point at a branch upstream never had (unborn-HEAD defect). Repoint
        # HEAD now so the very first clone checks out a real branch.
        ensure_mirror_head "$mirror" || true
        continue
    fi

    # 1977-xpus: one for-each-ref, not a `git rev-parse` per ref. The loop that
    # stood here built UPDATE_RECORDS, which nothing has read since 1968-psy9
    # moved the retry-push after READY, and it spawned git once per ref (1506
    # on the tillandsias mirror) ahead of READY on every start.
    REF_COUNT="$(git -C "$mirror" for-each-ref --format='x' refs/heads refs/tags 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$REF_COUNT" -eq 0 ]; then
        continue
    fi

    # @trace spec:git-mirror-service
    # Fetch upstream state before the retry push so we don't get rejected for
    # non-fast-forward when the mirror was behind GitHub during the previous
    # session's post-receive relay. A fetch failure is non-fatal — the push
    # will fail visibly and the next forge commit will trigger a fresh relay.
    FETCH_OUTPUT="$(git -C "$mirror" fetch origin 2>&1)" || retry_msg "[git-mirror] Startup retry-push fetch failed (non-fatal): $FETCH_OUTPUT"
    if [ -n "$FETCH_OUTPUT" ]; then
        retry_msg "[git-mirror] Startup retry-push fetch output: $FETCH_OUTPUT"
    fi

    # @trace spec:git-mirror-service
    # Coherence (order 449): advance this mirror's EXPORTED heads to upstream
    # where fast-forwardable, so a forge cloning over git:// gets CURRENT code.
    # The fetch above only populates refs/remotes/origin/* (tracking refs); the
    # cloneable refs/heads/* are NOT advanced by it. Without this step a mirror
    # left behind GitHub — e.g. the host pushed DIRECT to origin (order 449) —
    # keeps serving STALE heads; a forge then commits on stale and its push is
    # rejected non-fast-forward. That is the coherence break Hy3 hit 2026-07-20
    # and the reason concurrent forges could not push transparently.
    # NON-forced (NO leading '+'): a head carrying local un-relayed commits that
    # would need a rewind is LEFT ALONE (fetch reports "[rejected] non-fast-
    # forward") and is relayed UP by the per-ref push below. This is the
    # GitHub->mirror direction; the per-ref retry-push below is mirror->GitHub —
    # together they keep the mirror coherent both ways. Never --mirror/--all:
    # only the explicit exported refs/heads/* set (same sparse-mirror invariant
    # as the seed and relay paths).
    # 1977-xpus: from the tracking refs the fetch above just refreshed, not a
    # second round trip to upstream (measured on yoga: 140-159 ms against
    # 700-730 ms). Same non-forced refspec, so the same heads are left alone.
    FF_OUTPUT="$(git -C "$mirror" fetch . 'refs/remotes/origin/*:refs/heads/*' 2>&1)" || retry_msg "[git-mirror] Startup exported-head fast-forward (non-fatal; diverged heads relay UP below): $FF_OUTPUT"
    if [ -n "$FF_OUTPUT" ]; then
        retry_msg "[git-mirror] Startup exported-head fast-forward: $FF_OUTPUT"
    fi
    # New heads may have just arrived (e.g. an existing volume whose seed
    # predates the unborn-HEAD fix); make sure HEAD names a cloneable one.
    ensure_mirror_head "$mirror" || true

    # 1968-psy9: queued, not run here: startup_retry_push runs after READY.
    PENDING_RETRY_PUSH="${PENDING_RETRY_PUSH}${mirror}|${REMOTE}|${REF_COUNT}
"
done

# @trace spec:git-mirror-service
# Order 756-2jnj: publish the FIRST upstream write-authorization verdict now,
# so a forge that launches right after this mirror does not read an absent
# (= blocked) verdict for a whole reconcile interval. This loop runs for EVERY
# mirror — including local-only ones the sweep above skipped at its REMOTE
# check, which must still publish `local-only`.
for mirror in "$GIT_SERVICE_ROOT"/*; do
    [ -d "$mirror" ] || continue
    run_auth_probe "$mirror"
    # @trace spec:git-mirror-service
    # Order 1350-ku7v (T1): and the first sync state, for the same reason —
    # a forge launching right after this mirror must not read an absent
    # (= not-current) state for a whole reconcile interval. This is also the
    # publish that runs on a LOCAL-ONLY mirror, where the honest answer is
    # heads-unknown/no-tracking-data rather than silence.
    run_sync_state "$mirror"
    # Order 1443-uit6: the first discipline ref is published AFTER READY
    # (1978-n8c6): no forge reads the mirror's refs/tillandsias/discipline/* at
    # start (install-hooks reads the clone's own git dir, which never fetches
    # them), and it cost 0.3 s ahead of READY.
done

echo "$(date -Is) [git-service] startup sweep complete" >> "$SLOG"

# 1922-rann: announce readiness to the launcher. The launcher runs this
# container with `--sdnotify=container` and its own NOTIFY_SOCKET; podman/conmon
# relay this datagram there, so readiness is an event, not a probe. socat because
# BusyBox nc has no unix-socket mode. No socket = an older launcher.
notify_ready() {
    [ -n "$TILLANDSIAS_NOTIFY_SOCKET" ] || return 0
    printf 'READY=1\nSTATUS=%s' "$1" | socat -t1 - "UNIX-SENDTO:$TILLANDSIAS_NOTIFY_SOCKET" 2>/dev/null \
        || echo "[tillandsias] READY=1 not delivered to $TILLANDSIAS_NOTIFY_SOCKET" >&2
}

# 2832-kbtq: the one other datagram: `STATUS=not-ready:<reason>` ends the
# launcher's wait now (tillandsias-podman readiness NOT_READY_PREFIX).
notify_not_ready() {
    [ -n "$TILLANDSIAS_NOTIFY_SOCKET" ] || return 0
    printf 'STATUS=not-ready:%s' "$1" | socat -t1 - "UNIX-SENDTO:$TILLANDSIAS_NOTIFY_SOCKET" 2>/dev/null \
        || echo "[tillandsias] not-ready not delivered to $TILLANDSIAS_NOTIFY_SOCKET" >&2
}

# Ready means seeded: every mirror resolves HEAD and holds a concrete branch.
# An unseeded mirror sends nothing; the launcher's deadline turns that into one
# failed event with retry_after, never a forge cloning an empty mirror.
_mirrors_seeded=1
_mirror_count=0
for mirror in "$GIT_SERVICE_ROOT"/*; do
    [ -d "$mirror" ] || continue
    _mirror_count=$((_mirror_count + 1))
    if ! git -C "$mirror" rev-parse --quiet --verify HEAD >/dev/null 2>&1 \
        || [ -z "$(git -C "$mirror" for-each-ref --count=1 --format='%(refname)' refs/heads 2>/dev/null)" ]; then
        _mirrors_seeded=0
        echo "$(date -Is) [git-service] not ready: $mirror has no resolvable HEAD or branch" >> "$SLOG"
    fi
done
if [ "$_mirrors_seeded" -eq 1 ] && [ "$_mirror_count" -gt 0 ]; then
    notify_ready "mirror seeded ($_mirror_count)"
elif [ -n "${SEED_NOT_READY:-}" ]; then
    # 2832-kbtq: the seed gave up, so say so now; the launcher fails at once with
    # this reason instead of waiting out its deadline in silence.
    notify_not_ready "$SEED_NOT_READY"
fi

# 1978-n8c6: the first discipline ref, now that READY is out (see the sweep).
for mirror in "$GIT_SERVICE_ROOT"/*; do
    [ -d "$mirror" ] || continue
    run_publish_discipline "$mirror"
done

# 1968-psy9: the queued startup retry-pushes, after READY, in the background so
# the daemon (waited on below) keeps serving and READY was never held by them.
if [ -n "$PENDING_RETRY_PUSH" ]; then
    (
        printf '%s' "$PENDING_RETRY_PUSH" | while IFS='|' read -r _m _r _n; do
            [ -n "$_m" ] && startup_retry_push "$_m" "$_r" "$_n"
        done
    ) &
fi

# The git daemon, Vault Agent, and shutdown trap were all started ABOVE, before
# the startup sweep, so clones are served the instant the container is up (order
# 437/441). Nothing to start here — just wait on the daemon we already launched.

# Wait for the daemon (started before the sweep) to exit.
wait "$GIT_DAEMON_PID"
