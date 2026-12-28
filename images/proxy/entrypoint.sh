#!/bin/bash
# 1922-rann: keep the launcher's notify socket for notify_ready ONLY, and hide it
# from every child. Vault and Vault Agent sd_notify READY=1 on their own start
# (measured: an event before unseal, and a mirror event before its seed), which
# would announce this service before it is ready.
TILLANDSIAS_NOTIFY_SOCKET="${NOTIFY_SOCKET:-}"
unset NOTIFY_SOCKET
set -e
# @trace spec:proxy-container
# Entrypoint for the Tillandsias egress proxy container (allowlist / tier gate
# and *.localhost forwarder). It caches nothing and intercepts no TLS.
# DISTRO: Alpine 3.22 — bash installed explicitly via apk add bash.
#         Uses POSIX-compatible constructs only (no [[ ]], no arrays).

# Order 2609-gt7x (operator ruling 2026-12-05): this container no longer
# receives the enclave CA or its private key, and has no cache and no
# certificate database to initialise. The enclave CA still exists and still
# signs the local HTTPS chain (Vault, the router's previews, the git mirror);
# squid is simply no longer one of its consumers.
#
# The `ssl-bump` listeners in squid.conf and tier-ports.conf exist to PEEK at
# the ClientHello and then splice or terminate. Squid will not parse such a
# listener without a certificate, so a throwaway self-signed pair is generated
# here at every start: private to this container, 0600, in the runtime dir,
# gone with the container. Nothing trusts it and no spliced client ever sees
# it. Generated BEFORE any squid invocation, because every one parses the
# config, which names these paths.
LISTENER_DIR=/var/run/squid
mkdir -p "$LISTENER_DIR"
rm -f "$LISTENER_DIR/listener.crt" "$LISTENER_DIR/listener.key"
(
    umask 077
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -subj "/CN=tillandsias-proxy-listener (throwaway, untrusted)" \
        -keyout "$LISTENER_DIR/listener.key" \
        -out "$LISTENER_DIR/listener.crt" 2>/dev/null
) || {
    echo "ERROR: could not generate the throwaway listener certificate in $LISTENER_DIR"
    exit 1
}
chmod 600 "$LISTENER_DIR/listener.key" "$LISTENER_DIR/listener.crt"
echo "Throwaway listener certificate generated (never leaves this container)."

echo "========================================"
echo "  tillandsias proxy (peek + splice, no cache, no interception)"
echo "  strict:     :3128"
echo "  permissive: :3129 (provisioned, NOT routed — order 245 P6)"
echo "  tier ports: :3130-3135, one per egress tier (2041-i3nk; images/proxy/tier-ports.conf)"
echo "========================================"

# Parse only after the listener pair exists. This turns malformed ACL/action
# syntax into a bounded startup failure instead of a partially running proxy
# with an accidental egress policy.
echo "Validating Squid configuration..."
squid -k parse

# 767-es4w: squid does NOT run as PID 1 any more — squid-supervisor does, with
# squid as its child. Two reasons, and the second is the one that cost two days:
#   * a real mid-service crash is now counted, named on both streams, and
#     restarted under a flap cap instead of leaving the container Exited(139)
#     with nothing watching;
#   * squid segfaults inside exit() on EVERY ordered shutdown (measured on 6.9
#     and 6.12, idle, this host, 2026-08-17 — after it has already logged
#     "Exiting normally"), so before this wrapper a `podman stop` and a real
#     death were the same Exited(139). The supervisor names that teardown
#     crash separately and normalises its exit code to 0, which is what makes
#     a future Exited(139) on this container mean something again.
# 1922-rann: announce readiness to the launcher. The launcher runs this
# container with `--sdnotify=container` and its own NOTIFY_SOCKET; podman/conmon
# relay this datagram there, so readiness is an event, not a probe. socat because
# BusyBox nc has no unix-socket mode. No socket = an older launcher.
notify_ready() {
    [ -n "$TILLANDSIAS_NOTIFY_SOCKET" ] || return 0
    printf 'READY=1\nSTATUS=%s' "$1" | socat -t1 - "UNIX-SENDTO:$TILLANDSIAS_NOTIFY_SOCKET" 2>/dev/null \
        || echo "[tillandsias] READY=1 not delivered to $TILLANDSIAS_NOTIFY_SOCKET" >&2
}

# squid has no notify hook, so a one-shot watcher reads the kernel's listen
# table (no connection, nothing in squid's log) and announces once, then exits.
# Bounded at 60 s; past that it sends nothing and the launcher's deadline speaks.
(
    port_hex="$(printf '%04X' 3128)"
    i=0
    while [ "$i" -lt 300 ]; do
        for table in /proc/net/tcp /proc/net/tcp6; do
            [ -r "$table" ] || continue
            if awk -v p=":$port_hex" '$4 == "0A" && substr($2, length($2) - 4) == p { f = 1 } END { exit f ? 0 : 1 }' "$table"; then
                notify_ready "proxy listening"
                exit 0
            fi
        done
        i=$((i + 1))
        sleep 0.2
    done
) &

exec /usr/local/bin/squid-supervisor squid squid -N
