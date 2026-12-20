#!/usr/bin/env bash
# ORDER 998-qrwu: the CA directory comes from the ONE declaration
# (images/default/ca-path.txt), never a literal — see scripts/lib-ca-path.sh.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-ca-path.sh"
# @trace spec:enclave-network, spec:proxy-container, spec:git-mirror-service, spec:inference-container, spec:default-image
# Orchestrate the complete enclave stack with network setup and diagnostics
# Usage: ./scripts/orchestrate-enclave.sh <project-path> <project-name>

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
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/common.sh"
PROJECT_PATH="${1:-.}"
PROJECT_NAME="${2:-$(basename "$PROJECT_PATH")}"
VERSION="$(tr -d '[:space:]' < "$PROJECT_ROOT/VERSION")"

# @trace spec:enclave-network
ENCLAVE_NET="tillandsias-enclave"
ENCLAVE_SUBNET="10.0.42.0/24"
EGRESS_NET="tillandsias-egress"  # order 1193-e6kv: the proxy alone also joins this one

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[orchestrate]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[orchestrate]${NC} $*"; }
log_error() { echo -e "${RED}[orchestrate]${NC} $*" >&2; }
log_step() { echo -e "${CYAN}[orchestrate]${NC} $*"; }

PROMPT_MODE="${TILLANDSIAS_OPENCODE_PROMPT:-}"
# TILLANDSIAS_STATUS_CHECK: set nonempty to opt into an extra Step 5
# health-check probe (proxy/git-service/inference connectivity from
# inside a throwaway forge container) before the interactive forge
# launch, and to make Step 4 skip inference runtime pulls and wait for
# inference health. Nothing in this tree sets it today (grep the repo) --
# an intentional, currently-unused activation seam, not dead code (see
# order 1170-e5im and scripts/lua/test-orchestrate-enclave.lua, whose arm 2
# proves this seam still behaves when the variable IS set).
STATUS_CHECK_MODE="${TILLANDSIAS_STATUS_CHECK:-}"
# ORDER 923-rmtw. Was a pasted copy, frozen at its pre-801-kqme value for
# eleven days: `git-service` still named after the Rust constant dropped it,
# `nix-cache` never added after 801-kqme added it. One definition now, kept in
# step with ENCLAVE_NO_PROXY_BASE by scripts/lua/test-enclave-proxy-lib.lua.
# shellcheck source=scripts/lib/enclave-proxy.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/enclave-proxy.sh"
if [ -n "$PROMPT_MODE" ]; then
    log_step "OpenCode prompt seed provided; launching the full enclave stack"
fi

# ===========================================================================
# Step 1: Network Setup
# ===========================================================================
log_step "Setting up enclave network..."

# Check if network exists
# @trace spec:enclave-network, order:972-a8vh
# --internal is a MUST in the enclave-network spec ("THEN the system MUST create
# it with `podman network create tillandsias-enclave --internal`"), and it is what
# makes the enclave an enclave: without it podman attaches a gateway and every
# member gets NAT egress, so the proxy stops being the only way out. The three
# Rust paths pass it (tillandsias-podman/src/client.rs, tillandsias-podman-cli,
# tillandsias-headless); this shell path did not, so WHICH BINARY created the
# network decided whether the isolation existed.
if ! podman network exists "$ENCLAVE_NET" 2>/dev/null; then
    log_info "Creating network: $ENCLAVE_NET ($ENCLAVE_SUBNET, internal)"
    podman network create \
        --driver bridge \
        --internal \
        --subnet "$ENCLAVE_SUBNET" \
        "$ENCLAVE_NET" || {
        log_error "Failed to create network"
        exit 1
    }
else
    # REUSE IS NOT UNCONDITIONAL (order 972-a8vh, second exit criterion).
    # Adding the flag above fixes NEW networks and reaches no host that already
    # has one: `podman network exists` returns true, creation is skipped, and an
    # unisolated network survives every future launch. That is the same
    # installed-base gap as the proxy CA key left 0644 on hosts provisioned
    # before its fix — the code change does not reach what is already deployed.
    # The spec's "MUST be reused if already present" is about not churning the
    # network, not about reusing one that fails the isolation MUST.
    _net_internal="$(podman network inspect "$ENCLAVE_NET" \
        --format '{{.Internal}}' 2>/dev/null || echo unknown)"
    case "$_net_internal" in
        true)
            log_info "Network already exists: $ENCLAVE_NET (internal)"
            ;;
        false)
            log_error "Network $ENCLAVE_NET EXISTS BUT IS NOT INTERNAL — it was created without --internal, so every member has NAT egress and the proxy is not the only way out (order 972-a8vh, spec:enclave-network)."
            log_error "This is not repaired by relaunching: recreate it with"
            log_error "    podman network rm $ENCLAVE_NET && podman network create --driver bridge --internal --subnet $ENCLAVE_SUBNET $ENCLAVE_NET"
            log_error "Stop every container attached to it first. Refusing to reuse an unisolated enclave network."
            exit 1
            ;;
        *)
            log_error "Could not determine whether $ENCLAVE_NET is internal (podman network inspect returned '$_net_internal'). Refusing to assume isolation."
            exit 1
            ;;
    esac
fi

# @trace spec:enclave-network, order:1193-e6kv
# THE PROXY IS THE ONE DUAL-HOMED MEMBER. spec:enclave-network: "Only the proxy
# MUST additionally be attached to the egress network for external access", and
# the Rust launch path does exactly that (main.rs ensure_egress_network creates
# tillandsias-egress as a plain bridge; build_proxy_run_args passes
# ENCLAVE_EGRESS_NETS). This shell path created only the --internal network and
# started the proxy on it alone, so the proxy had no gateway and nothing in the
# enclave could reach the outside at all. The egress network is NOT internal:
# it is the proxy's way out, and the proxy is the only member attached to it.
if ! podman network exists "$EGRESS_NET" 2>/dev/null; then
    log_info "Creating network: $EGRESS_NET (bridge, the proxy's way out)"
    podman network create --driver bridge "$EGRESS_NET" || {
        log_error "Failed to create network $EGRESS_NET"
        exit 1
    }
else
    log_info "Network already exists: $EGRESS_NET"
fi

# ===========================================================================
# Step 1b: Certificate Authority Generation
# ===========================================================================
# @trace spec:transparent-https-caching, spec:proxy-container, spec:certificate-authority
# Generate ephemeral 30-day CA cert for entire enclave stack.
# Stored at ${TILLANDSIAS_CA_DIR}/ so it persists across container restarts
# within a session, but is wiped on host reboot (ephemeral-first security).
log_step "Setting up transparent HTTPS certificate authority..."

CERTS_DIR="${TILLANDSIAS_CA_DIR}"
mkdir -p "$CERTS_DIR"

# Idempotent: only generate if cert doesn't exist or is older than 25 days
if [ ! -f "$CERTS_DIR/intermediate.crt" ] || \
   [ $(find "$CERTS_DIR/intermediate.crt" -mtime +25 2>/dev/null | wc -l) -gt 0 ]; then
    log_info "Generating new 30-day CA certificate for enclave..."
    "$OPENSSL" req -x509 -newkey rsa:2048 -keyout "$CERTS_DIR/intermediate.key" \
        -out "$CERTS_DIR/intermediate.crt" -days 30 -nodes \
        -subj "/C=US/ST=Privacy/L=Local/O=Tillandsias/CN=Tillandsias CA" 2>/dev/null || {
        log_error "Failed to generate CA certificates"
        exit 1
    }
    chmod 644 "$CERTS_DIR/intermediate.crt"
    chmod 600 "$CERTS_DIR/intermediate.key"
    log_info "CA certificate generated: $CERTS_DIR/intermediate.crt (30 days)"
else
    log_info "Using existing CA certificate: $CERTS_DIR/intermediate.crt"
fi

# ===========================================================================
# Step 2: Proxy Container (critical path)
# ===========================================================================
log_step "Starting proxy container..."

PROXY_CONTAINER="tillandsias-proxy"
PROXY_IMAGE=$(podman images --format "{{.Repository}}:{{.Tag}}" | grep tillandsias-proxy | head -1)
if [ -z "$PROXY_IMAGE" ]; then
    log_error "Proxy image not found. Run './scripts/build-image.sh proxy' first."
    exit 1
fi

podman rm -f "$PROXY_CONTAINER" 2>/dev/null || true

# 2609-gt7x: the proxy receives NO certificate material. It no longer caches
# or intercepts TLS; its listeners use a throwaway pair the entrypoint makes
# inside the container. The CA above still serves every other consumer.

if ! podman run \
    --detach \
    --name "$PROXY_CONTAINER" \
    --hostname proxy \
    --network "$ENCLAVE_NET" \
    --network "$EGRESS_NET" \
    --cap-drop=ALL \
    --security-opt=no-new-privileges \
    --security-opt=label=disable \
    --userns=keep-id \
    --pids-limit=32 \
    --env "DEBUG_PROXY=1" \
    "$PROXY_IMAGE" 2>&1 | tee /tmp/proxy-start.log; then
    log_error "Failed to start proxy container"
    podman logs "$PROXY_CONTAINER" 2>&1 | tail -20
    exit 1
fi

log_info "Proxy container started: $PROXY_CONTAINER"

# Health check: wait for port 3128
log_step "Checking proxy health on :3128..."
for i in {1..15}; do
    if podman exec "$PROXY_CONTAINER" nc -zv 127.0.0.1 3128 &>/dev/null; then
        log_info "✓ Proxy responding on :3128 (attempt $i)"
        break
    fi
    if [ $i -eq 15 ]; then
        log_error "✗ Proxy not responding after 15 attempts"
        podman logs "$PROXY_CONTAINER" 2>&1 | tail -30
        exit 1
    fi
    sleep 1
done

PROMPT_MODE="${TILLANDSIAS_OPENCODE_PROMPT:-}"
if [ -n "$PROMPT_MODE" ]; then
    log_step "OpenCode prompt seed provided; continuing with standard enclave startup"
fi

# ===========================================================================
# Step 3: Git Mirror Container
# ===========================================================================
log_step "Starting git mirror container..."

    GIT_CONTAINER="tillandsias-git-$PROJECT_NAME"
    GIT_IMAGE=$(podman images --format "{{.Repository}}:{{.Tag}}" | grep "tillandsias-git" | grep -v framework | head -1)
    if [ -z "$GIT_IMAGE" ]; then
        log_warn "Git image not found, skipping"
    else
        podman rm -f "$GIT_CONTAINER" 2>/dev/null || true

        if ! podman run \
            --detach \
            --name "$GIT_CONTAINER" \
            --hostname "git-$PROJECT_NAME" \
            --network-alias git-service \
            --network "$ENCLAVE_NET" \
        --cap-drop=ALL \
        --security-opt=no-new-privileges \
        --security-opt=label=disable \
        --userns=keep-id \
        --pids-limit=64 \
            --read-only \
            --env "PROJECT=$PROJECT_NAME" \
            --env "GIT_TRACE=1" \
            --volume "tillandsias-mirror-$PROJECT_NAME:/srv/git" \
            --mount "type=bind,source=$CERTS_DIR/intermediate.crt,target=/etc/tillandsias/ca.crt,readonly=true" \
            "$GIT_IMAGE" \
        /usr/bin/git daemon --verbose --listen=0.0.0.0 --base-path=/srv/git 2>&1 | tee /tmp/git-start.log; then
        log_error "Failed to start git mirror container"
        exit 1
    fi

    log_info "Git mirror container started: $GIT_CONTAINER"

    # @trace spec:socket-container-orchestration
    log_step "Waiting for git daemon readiness..."
    if ! podman wait --condition=healthy "$GIT_CONTAINER"; then
        log_error "Git daemon '${GIT_CONTAINER}' failed health check"
        log_error "Image may be incomplete. Rebuild: scripts/build-image.sh git"
        exit 1
    fi
    log_info "✓ Git daemon ready"
fi

# ===========================================================================
# Step 4: Inference Container (non-blocking)
# ===========================================================================
log_step "Starting inference container (non-blocking)..."

    INFERENCE_CONTAINER="tillandsias-inference"
    INFERENCE_IMAGE=$(podman images --format "{{.Repository}}:{{.Tag}}" | grep "tillandsias-inference" | grep -v "sha256-" | head -1)
    mkdir -p "$HOME/.cache/tillandsias/models"
    podman rm -f "$INFERENCE_CONTAINER" 2>/dev/null || true
    inference_env_args=()
    # Order 826-gsjg: the product's build_inference_run_args passes
    # --device=nvidia.com/gpu=all and exports the effective tier (main.rs:4201,
    # pinned by the source-window test at :15308). This script passed NEITHER, so
    # a stack brought up here ran CPU-only on a GPU host and said nothing.
    #
    # Same resolution the dev endpoint already uses (dev-inference-ensure.sh):
    # ask the PRODUCT for the tier, default cpu on any surprise, and attach the
    # device only when the tier actually says gpu-cuda — the fleet is gaining
    # hosts with no CDI at all, where an unconditional --device is a hard failure.
    bash "$SCRIPT_DIR/nvidia-cdi-ensure.sh" >/dev/null 2>&1 || true
    _oe_tier="cpu"
    if command -v tillandsias >/dev/null 2>&1; then
        _oe_probe="$(tillandsias --capabilities 2>/dev/null \
            | grep -m1 -o '"legacy_tier"[[:space:]]*:[[:space:]]*"[^"]*"' \
            | sed 's/.*"\([^"]*\)"$/\1/')"
        [ -n "$_oe_probe" ] && _oe_tier="$_oe_probe"
    fi
    inference_env_args+=(--env "TILLANDSIAS_INFERENCE_TIER=$_oe_tier")
    if [ "$_oe_tier" = "gpu-cuda" ]; then
        inference_env_args+=(--device=nvidia.com/gpu=all)
    fi
    if [ -n "$STATUS_CHECK_MODE" ]; then
        inference_env_args+=(--env "TILLANDSIAS_INFERENCE_SKIP_RUNTIME_PULLS=1")
    fi

    if ! podman run \
        --detach \
        --name "$INFERENCE_CONTAINER" \
        --hostname inference \
        --network-alias inference \
        --network "$ENCLAVE_NET" \
        --cap-drop=ALL \
        --security-opt=no-new-privileges \
        --security-opt=label=disable \
        --userns=keep-id \
        --pids-limit=1024 \
        --env "OLLAMA_DEBUG=1" \
        "${inference_env_args[@]}" \
        -v "$HOME/.cache/tillandsias/models:/home/ollama/.ollama/models:rw" \
        --mount "type=bind,source=$CERTS_DIR/intermediate.crt,target=/etc/tillandsias/ca.crt,readonly=true" \
        "$INFERENCE_IMAGE" \
        /usr/bin/ollama serve >/tmp/inference-start.log 2>&1; then
        log_error "Failed to start inference container"
        exit 1
    fi

    log_info "Inference container spawned (background)"

    if [ -n "$STATUS_CHECK_MODE" ]; then
        log_step "Waiting for inference container health..."
        if ! podman inspect "$INFERENCE_CONTAINER" >/dev/null 2>&1; then
            for _ in {1..10}; do
                if podman inspect "$INFERENCE_CONTAINER" >/dev/null 2>&1; then
                    break
                fi
                sleep 1
            done
        fi
        if ! podman wait --condition=healthy "$INFERENCE_CONTAINER"; then
            log_error "Inference container '$INFERENCE_CONTAINER' failed health check"
            podman logs "$INFERENCE_CONTAINER" 2>&1 | tail -30
            exit 1
        fi
        log_info "✓ Inference container healthy"
    fi

# ===========================================================================
# Step 5: Forge Container
# (pids-limit 4096, not 512 — 667-se87/959-fpc5: one installer fork storm
# pinned pids.peak at exactly 512 on two floor hosts; builds measured
# 3.5-6.6% of the ceiling. Value-aligned with the Rust launchers; the
# rationale travels with every site so no copy looks intentionally lower.)
# ===========================================================================
log_step "Starting forge container..."

FORGE_CONTAINER="tillandsias-$PROJECT_NAME-forge"
podman rm -f "$FORGE_CONTAINER" 2>/dev/null || true

    if [ -n "$STATUS_CHECK_MODE" ]; then
        log_step "Status-check mode enabled; probing service health from inside forge container"
        if ! podman run \
            --rm \
            --name "$FORGE_CONTAINER" \
            --hostname "forge-$PROJECT_NAME" \
            --network "$ENCLAVE_NET" \
            --cap-drop=ALL \
            --security-opt=no-new-privileges \
            --security-opt=label=disable \
            --userns=keep-id \
            --pids-limit=4096 \
            --entrypoint /bin/bash \
            --env "http_proxy=http://proxy:3128" \
            --env "https_proxy=http://proxy:3128" \
            --env "HTTP_PROXY=http://proxy:3128" \
            --env "HTTPS_PROXY=http://proxy:3128" \
            --env "no_proxy=$ENCLAVE_NO_PROXY" \
            --env "NO_PROXY=$ENCLAVE_NO_PROXY" \
            --env "PATH=/usr/local/bin:/usr/bin" \
            --env "HOME=/home/forge" \
            --env "USER=forge" \
            --env "PROJECT=$PROJECT_NAME" \
            -v "$PROJECT_PATH:/home/forge/src/$PROJECT_NAME:rw" \
            --mount "type=bind,source=$CERTS_DIR/intermediate.crt,target=/etc/tillandsias/ca.crt,readonly=true" \
            "tillandsias-forge:v${VERSION}" \
            -lc '
                set -euo pipefail
                check_port() {
                    local host="$1"
                    local port="$2"
                    local label="$3"
                    local attempt=0
                    local max_attempts=20
                    while [ "$attempt" -lt "$max_attempts" ]; do
                        if command -v nc >/dev/null 2>&1; then
                            if nc -z -w 1 "$host" "$port" >/dev/null 2>&1; then
                                echo "[status-check] $label online"
                                return 0
                            fi
                        elif (exec 3<>"/dev/tcp/$host/$port") >/dev/null 2>&1; then
                            exec 3<&- 3>&-
                            echo "[status-check] $label online"
                            return 0
                        fi
                        attempt=$((attempt + 1))
                        sleep 1
                    done
                    echo "[status-check] $label offline after ${max_attempts}s" >&2
                    return 1
                }

                check_inference() {
                    local attempt=0
                    local max_attempts=20
                    while [ "$attempt" -lt "$max_attempts" ]; do
                        if command -v curl >/dev/null 2>&1; then
                            if curl -fsS -m 2 "http://inference:11434/api/version" >/dev/null 2>&1; then
                                echo "[status-check] inference online"
                                return 0
                            fi
                        elif (exec 3<>"/dev/tcp/inference/11434") >/dev/null 2>&1; then
                            exec 3<&- 3>&-
                            echo "[status-check] inference online"
                            return 0
                        fi
                        attempt=$((attempt + 1))
                        sleep 1
                    done
                    echo "[status-check] inference offline after ${max_attempts}s" >&2
                    return 1
                }

                echo "[status-check] running inside forge container"
                check_port proxy 3128 proxy
                check_port git-service 9418 git
                check_inference
                echo "[status-check] forge online"
            '; then
            log_error "Status check container exited with error"
            exit 1
        fi
    fi

# ORDER 1170-e5im: the forge launch below used to sit inside the
# STATUS_CHECK_MODE guard above -- a variable
# the dead-env-branch detector (now scripts/lua/check-dead-env-branches.lua) reported READ and never
# ASSIGNED anywhere in this tree, so the guard was never true on a real
# invocation and this launch never ran. It must run unconditionally; see
# scripts/lua/test-orchestrate-enclave.lua, whose mutation-control arm rewraps
# exactly this block (between the two markers below) to prove the fixture
# still catches the regression if it comes back.
# forge-launch-unconditional-begin
if ! podman run \
    --interactive \
    --tty \
    --rm \
    --name "$FORGE_CONTAINER" \
    --hostname "forge-$PROJECT_NAME" \
    --network "$ENCLAVE_NET" \
    --cap-drop=ALL \
    --security-opt=no-new-privileges \
    --security-opt=label=disable \
    --userns=keep-id \
    --pids-limit=4096 \
    --env "http_proxy=http://proxy:3128" \
    --env "https_proxy=http://proxy:3128" \
    --env "HTTP_PROXY=http://proxy:3128" \
    --env "HTTPS_PROXY=http://proxy:3128" \
    --env "no_proxy=$ENCLAVE_NO_PROXY" \
    --env "NO_PROXY=$ENCLAVE_NO_PROXY" \
    --env "PATH=/usr/local/bin:/usr/bin" \
    --env "HOME=/home/forge" \
    --env "USER=forge" \
    --env "PROJECT=$PROJECT_NAME" \
    --env "TILLANDSIAS_OPENCODE_PROMPT=$PROMPT_MODE" \
    -v "$PROJECT_PATH:/home/forge/src:rw" \
    --mount "type=bind,source=$CERTS_DIR/intermediate.crt,target=/etc/tillandsias/ca.crt,readonly=true" \
    "tillandsias-forge:v${VERSION}" \
    /bin/bash; then
    log_error "Forge container exited with error"
    exit 1
fi
# forge-launch-unconditional-end

# ===========================================================================
# Cleanup
# ===========================================================================
log_step "Cleaning up containers..."
podman rm -f "$PROXY_CONTAINER" "$GIT_CONTAINER" "$INFERENCE_CONTAINER" 2>/dev/null || true

log_info "Orchestration complete"
