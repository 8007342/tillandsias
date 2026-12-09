#!/usr/bin/env bash
# ORDER 998-qrwu: the CA directory comes from the ONE declaration
# (images/default/ca-path.txt), never a literal — see scripts/lib-ca-path.sh.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-ca-path.sh"
# @trace spec:proxy-container, spec:enclave-network
# Diagnose proxy container startup issues

set -euo pipefail


# ORDER 799-tb7q — resolve `openssl` through the shared host-preferred /
# toolbox-fallback dispatch instead of assuming the host has the CLI.
#
# UNLIKE jq, OPENSSL WRITES FILES. The conversion is only safe because the
# toolbox shares /tmp with the host bidirectionally — VERIFIED on lenovinha
# 2026-08-26: a file the host wrote to /tmp is readable inside the container and
# vice versa, and every CERTS_DIR here is under /tmp (mktemp -d, or
# ${TILLANDSIAS_CA_DIR}). A caller whose write path is NOT shared would have the
# cert land where the caller cannot find it — a silent break, not an error.
# Re-check the path before converting any further openssl site.
# shellcheck source=scripts/lib/tool-dispatch.sh
# Resolve the lib by WALKING UP, not by a fixed depth (order 914-ahsy). The
# fixed form `dirname "${BASH_SOURCE[0]}"/lib/...` is correct only for a caller
# sitting directly in scripts/. From scripts/refusal-calibration/ it points at a
# lib that does not exist, the `|| true` swallows the miss, and the tool variable
# silently falls back to the bare name — a conversion that passes review, passes
# the suite, and changes nothing.
_td_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
while [ -n "$_td_dir" ] && [ "$_td_dir" != "/" ] && [ ! -f "$_td_dir/lib/tool-dispatch.sh" ]; do
    _td_dir="$(dirname "$_td_dir")"
done
if [ -f "$_td_dir/lib/tool-dispatch.sh" ]; then
    . "$_td_dir/lib/tool-dispatch.sh" 2>/dev/null || true
fi
if command -v resolve_tool >/dev/null 2>&1; then
    OPENSSL="$(resolve_tool openssl || printf 'openssl')"
else
    OPENSSL="openssl"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"
require_podman

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[proxy-diag]${NC} $*"; }
log_error() { echo -e "${RED}[proxy-diag]${NC} $*" >&2; }
log_step() { echo -e "${CYAN}[proxy-diag]${NC} $*"; }

# Get latest proxy image
PROXY_IMAGE=$(podman images --format "{{.Repository}}:{{.Tag}}" | grep tillandsias-proxy | sort -V | tail -1)
if [ -z "$PROXY_IMAGE" ]; then
    log_error "No proxy image found. Run './scripts/build-image.sh proxy' first."
    exit 1
fi

log_step "Proxy image: $PROXY_IMAGE"

# Create network if needed
# @trace spec:enclave-network, order:1118-zvai, order:972-a8vh
# See the note at the create call in scripts/run-forge-project.sh: --internal
# is what makes this an enclave, this is the same named network
# orchestrate-enclave.sh manages, and a network created here WITHOUT the flag
# makes that launcher refuse to start until it is removed by hand.
ENCLAVE_NET="tillandsias-enclave"
if ! podman network exists "$ENCLAVE_NET" 2>/dev/null; then
    log_step "Creating network: $ENCLAVE_NET (internal)"
    podman network create --driver bridge --internal --subnet "10.0.42.0/24" "$ENCLAVE_NET"
fi

# Clean up old container
CONTAINER="test-proxy-$$"
podman rm -f "$CONTAINER" 2>/dev/null || true

log_step "Launching proxy container: $CONTAINER"

# 2609-gt7x: the proxy receives NO certificate material; its listeners use a
# throwaway pair the entrypoint generates inside the container.

podman run \
    --interactive \
    --tty \
    --rm \
    --name "$CONTAINER" \
    --hostname proxy \
    --network "$ENCLAVE_NET" \
    --ip "10.0.42.2" \
    --cap-drop=ALL \
    --security-opt=no-new-privileges \
    --userns=keep-id \
    --pids-limit=32 \
    --read-only \
    --tmpfs=/tmp \
    --tmpfs=/var/run \
    "$PROXY_IMAGE"

log_info "Proxy diagnostic complete"
