#!/usr/bin/env bash
# ORDER 998-qrwu: the CA directory comes from the ONE declaration
# (images/default/ca-path.txt), never a literal — see scripts/lib-ca-path.sh.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-ca-path.sh"
# @trace order:975-rsgm, order:2609-gt7x, spec:proxy-container
#
# check-enclave-ca-consistency.sh — RETIRED CHECK, kept as a stable verdict.
#
# WHAT IT USED TO ANSWER (975-rsgm): does the proxy's private key still match
# the certificate it is served? The proxy was given the enclave CA certificate
# by bind mount and the CA key by secret, signed bumped TLS with them, and died
# with `X509_check_private_key() failed` when the pair was regenerated apart.
#
# WHY THERE IS NOTHING LEFT TO CHECK (order 2609-gt7x, operator ruling
# 2026-12-05): the proxy no longer caches or intercepts TLS, so it receives NO
# CA material — no certificate bind, no key secret. Its listeners use a
# throwaway pair that images/proxy/entrypoint.sh generates inside the container
# at every start, so a certificate and a key can no longer be delivered apart,
# and a plain `podman start` of the proxy needs nothing from the host CA dir.
# The enclave CA itself is unchanged and still serves Vault, the router, the git
# mirror, the forge and inference; this script never checked those.
#
# It still answers, with a skip, because cycle-preflight, the service-health
# self-heal and the ca-ephemeral litmus test call it and read its one-line verdict. A
# skip is the honest verdict: it never reports a consistency nobody measured.
#
# Grammar (one line on stdout, nothing else), unchanged:
#   ^(ok:enclave-ca-consistent|absent:enclave-ca-bundle|desync:enclave-ca-key-secret|skip:[a-z0-9-]+)$
# Only the skip is emitted now.
set -uo pipefail

echo "skip:proxy-holds-no-enclave-ca"
exit 0
