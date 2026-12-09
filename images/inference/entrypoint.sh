#!/bin/bash
set -e
# @trace spec:inference-container, order:2719-psdf
# Entrypoint for the Tillandsias inference container.
# Lemonade Server (lemond) is the ONE supervised inference server (2719-psdf).
# DISTRO: Fedora Minimal 44 — has curl (NOT wget), bash, pciutils.
#
# WHY ONE SERVER (2719-psdf). This image used to run the ollama daemon as the
# supervised main process with lemond beside it. Every model was already served
# by Lemonade (measured on macuahuitl, v56.12.7.4: the idle ollama daemon held
# 22.9 MB and no model), so two supervised servers only made "which one answered,
# which one died" ambiguous. Memory was never the case; diagnosis clarity was.
#
# THE ENCLAVE ADDRESSES ARE UNCHANGED:
#   http://inference:13305/api/v1   Lemonade's own (OpenAI-compatible) API
#   http://inference:11434          Lemonade's Ollama-compatible /api/* routes,
#                                   through a caddy reverse proxy (no model
#                                   server of its own), so every reader of the
#                                   old address keeps a live endpoint.
# ── Certificate Authority injection ──────────────────────────
# @trace spec:transparent-https-caching
# If the enclave CA cert is mounted at /etc/tillandsias/ca.crt (from orchestrate-enclave.sh),
# inject it into the system trust store so lemond and curl can use the tillandsias-proxy
# for transparent HTTPS caching.
if [ -f /etc/tillandsias/ca.crt ]; then
    # Fedora Minimal: anchor + update-ca-trust (NOT Debian's update-ca-certificates
    # + /usr/local/share/ca-certificates, which has NEVER worked on this image —
    # the command is absent and the failure was swallowed by || true).
    # Guard the mkdir in case we're running on an older image — `set -e` is active
    # and a Permission denied here exits the container immediately.
    # Order 525: this update CANNOT succeed as uid 1000 on this image — the
    # Containerfile chowns only source/anchors, so /etc/pki/ca-trust/extracted
    # stays root-owned under `USER 1000:1000`. It is attempted anyway (a future
    # image may fix the ownership) but its failure is now REPORTED once with its
    # rc instead of disappearing behind three separate `|| true`s.
    _trust_rc=0
    {
        mkdir -p /etc/pki/ca-trust/source/anchors/ \
            && cp /etc/tillandsias/ca.crt /etc/pki/ca-trust/source/anchors/tillandsias-ca.crt \
            && update-ca-trust
    } 2>/dev/null || _trust_rc=$?
    if [ "$_trust_rc" -ne 0 ]; then
        echo "[inference] WARN: system trust store not updated (rc=$_trust_rc, expected as uid $(id -u) on this image) — relying on SSL_CERT_FILE/CURL_CA_BUNDLE" >&2
    fi
    # Order 486: point curl at the mounted enclave CA so downloads verify
    # regardless of trust-store state (curl exit 60 otherwise).
    # Order 525: CURL_CA_BUNDLE fixes CURL ONLY. ollama is a Go binary and Go's
    # crypto/x509 reads SSL_CERT_FILE — which appeared NOWHERE in this image — so
    # with the trust store unwritable every `ollama pull` through squid's TLS bump
    # failed x509 verification. That failure is non-fatal, so it surfaced to the
    # agent as `inference_reason=no-models`, making "the enclave CA is not
    # trusted" indistinguishable from "nothing is cached yet". Two very different
    # faults, one message. Export the variable Go actually honours.
    #
    # Order 626 (this block): both variables REPLACE the default trust set —
    # they do not augment it. Pointing them at the enclave-CA-only file left
    # 146 public roots unloaded, so every SPLICED connection became
    # unverifiable. squid SPLICES github (order 313 recorded the real Sectigo
    # chain verifying against the system store), so the ollama self-install
    # egress probe failed all five attempts with `curl (60) unable to get local
    # issuer certificate` and the container exited 1 — on a completely healthy
    # proxy, while reporting "proxy egress not ready". Controlled repro on the
    # Windows field host 2026-08-09: same URL, same network, only this variable
    # changed — system store verifies github, enclave-CA-only fails 60, byte
    # identical to the container log.
    #
    # Concatenate instead: public roots THEN the enclave CA. That is exactly
    # what the trust store would have produced had it been writable, and it
    # verifies BOTH sides of squid's split behaviour — bumped endpoints (signed
    # by the enclave CA) and spliced ones (real public chains).
    _ca_bundle=/etc/tillandsias/ca.crt
    _ca_note="enclave-only"
    for _sys_bundle in /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem \
        /etc/ssl/certs/ca-bundle.crt; do
        [ -r "$_sys_bundle" ] || continue
        # ${TMPDIR:-/tmp} is writable at uid 1000 on this image; $HOME is not
        # guaranteed to be once the models volume is mounted beneath it.
        _ca_candidate="${TMPDIR:-/tmp}/tillandsias-ca-bundle.crt"
        if cat "$_sys_bundle" /etc/tillandsias/ca.crt >"$_ca_candidate" 2>/dev/null; then
            _ca_bundle="$_ca_candidate"
            _ca_note="system+enclave"
        fi
        break
    done
    if [ "$_ca_note" = "enclave-only" ]; then
        # Bumped endpoints still verify; spliced ones cannot. Loud, because
        # this is the exact silent state that exited the container above.
        echo "[inference] WARN: no combined CA bundle available — spliced upstreams (e.g. github) will fail verification" >&2
    fi
    export CURL_CA_BUNDLE="$_ca_bundle"
    export SSL_CERT_FILE="$_ca_bundle"
    # Some Go/OpenSSL paths consult a directory rather than a file; pointing it at
    # the anchors dir is harmless when the copy above failed and correct when it
    # succeeded.
    export SSL_CERT_DIR=/etc/pki/ca-trust/source/anchors
    echo "[inference] ca-trust: store_rc=$_trust_rc mode=$_ca_note bundle=$_ca_bundle certs=$(grep -c 'BEGIN CERTIFICATE' "$_ca_bundle" 2>/dev/null || echo '?')"
fi

# ── Proxy reachability guard (order 268) ────────────────────────────────
# The image bakes HTTP(S)_PROXY=http://proxy:3128 for enclave operation.
# Outside the enclave network (bare `podman run`, litmus shapes, dev loops)
# the name `proxy` does not resolve, and every network client — curl here
# AND lemond's own model and backend pulls — dies before touching the wire
# (curl exit 5, the 2026-07-10 gate red). Enclave proxy-exemption class
# (orders 116/118/119): when the configured proxy host cannot resolve,
# clear the proxy env ONCE at startup and run direct; when it resolves
# (enclave shape), leave everything routed through Squid untouched.
_proxy_host="$(printf '%s' "${HTTP_PROXY:-${http_proxy:-}}" | sed -E 's|^[a-z]+://||; s|:[0-9]+/?$||')"
if [ -n "$_proxy_host" ] && ! getent hosts "$_proxy_host" >/dev/null 2>&1; then
    echo "[inference] configured proxy '$_proxy_host' does not resolve — running direct (non-enclave shape)"
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY
fi

# ── Model volume (order 313, 1183-j9dk) ─────────────────────────────────
# The host mounts its model cache here (build_inference_run_args). Lemonade keeps
# its engine, backends, config and weights under it, so a container rebuild keeps
# every download.
MODELS_DIR=/home/ollama/.ollama/models/
LEMONADE_ROOT="${LEMONADE_ROOT:-${MODELS_DIR}.lemonade}"
export LEMONADE_ROOT
# A mount this uid cannot write fails HERE, naming the ownership, not later as
# a missing directory.
if ! mkdir -p "$LEMONADE_ROOT"; then
    echo "[inference] FATAL: cannot create $LEMONADE_ROOT" >&2
    echo "[inference]   container uid=$(id -u) gid=$(id -g)" >&2
    echo "[inference]   mount: $(ls -ldn "$MODELS_DIR" 2>&1 || true)" >&2
    echo "[inference]   the models mount must be writable by that uid." >&2
    echo "[inference]   Linux: podman volume ownership (order 313)." >&2
    echo "[inference]   macOS: virtiofs share ownership (order 1183-j9dk)." >&2
    exit 1
fi

# Status-check mode (order 524): the launcher asks for no runtime model pulls.
if [ "${TILLANDSIAS_INFERENCE_SKIP_RUNTIME_PULLS:-0}" = "1" ]; then
    echo "[inference] status-check mode: no runtime model pulls"
    export TILLANDSIAS_LEMONADE_PRELOAD=""
fi

# CA certificate from podman secret for HTTPS trust.
# @trace spec:podman-secrets-integration, spec:inference-container
# lemond may need to trust the enclave proxy's CA when pulling models through it.
# Curl (used by health checks) also respects this variable.
if [ -f /run/secrets/tillandsias-ca-cert ]; then
    export CURL_CA_BUNDLE
    CURL_CA_BUNDLE=/run/secrets/tillandsias-ca-cert
    echo "[inference] CA certificate loaded from podman secret."
fi

# @trace spec:inference-container
# Detect GPU at runtime (devices passed through via --device flags)
GPU_STATUS="CPU only"
if [ -e /dev/nvidia0 ]; then
    GPU_STATUS="NVIDIA ($(ls /dev/nvidia[0-9]* 2>/dev/null | wc -l) device(s))"
elif [ -e /dev/kfd ]; then
    GPU_STATUS="AMD ROCm"
fi

# ORDER 1118-d3b6 — NPU TELEMETRY, REPORTED HONESTLY RATHER THAN IMPLIED.
#
# openspec/specs/inference-container/spec.md:165-179 specifies "NPU tier rows
# are additive and engine-gated", with N1/N2 selected only when
# `spec:accel-capability-probe` reports a usable NPU. Before this line the string
# `npu` appeared NOWHERE in this entrypoint: the spec described telemetry the
# runtime never emitted, and the silence read as "the rows are satisfied" to
# anyone checking. A spec claiming a capability the runtime does not report is
# the same defect class as configuration asserting what the code does not do.
#
# PASSTHROUGH IS DEFERRED, NOT IMPLEMENTED, and the row's deliverable permits
# exactly that ("Implement OR DEFER NPU device passthrough"). No --device flag
# routes an NPU into this container today, and adding one is a feature behind
# accel-capability-probe rather than a bug fix. What is fixed here is the LIE OF
# OMISSION: the banner now states what is actually true, so a reader comparing
# spec to runtime sees `none (passthrough not implemented)` instead of nothing
# at all and drawing their own conclusion.
#
# DEVICE NODES, not a probe: Intel VPU/NPU presents as /dev/accel/accel* (and
# older stacks as /dev/vpu*), AMD XDNA as /dev/xdna*. Absence of a node is
# reported as absence of a usable NPU, which is the honest reading — this
# container cannot see a device nobody passed in.
NPU_STATUS="none (passthrough not implemented — 1118-d3b6)"
for _npu_node in /dev/accel/accel0 /dev/vpu0 /dev/xdna0; do
    if [ -e "$_npu_node" ]; then
        NPU_STATUS="device present at ${_npu_node} (engine support unverified)"
        break
    fi
done

echo "========================================"
echo "  tillandsias inference"
echo "  lemonade: :13305 (api/v1), :11434 (Ollama-compatible routes)"
echo "  models:  $MODELS_DIR"
echo "  GPU:     $GPU_STATUS"
echo "  NPU:     $NPU_STATUS"
echo "========================================"


# Lemonade Server: install (pinned, verified), start, provision (order 2555-xx2m,
# 2589-lmfr). lemond is a background job whose PID the lane records; a lane that
# cannot start it is fatal, because there is no other server to fall back to.
# shellcheck source=lemonade-lane.sh
. /usr/local/bin/tillandsias-lemonade-lane.sh
if ! tillandsias_lemonade_lane; then
    echo "[inference] FATAL: Lemonade did not start (see the lemonade: line above); exiting so the next launch retries" >&2
    exit 1
fi
tillandsias_ollama_compat_shim

# Wait on lemond and pass SIGTERM/SIGINT on to it and every background job
# (order 1859-v5iv: a bare `wait` here ignored `podman stop` and the container
# was SIGKILLed with 137). See supervise.sh.
# shellcheck source=supervise.sh
. /usr/local/bin/tillandsias-supervise.sh
tillandsias_supervise "$LEMONADE_PID"
