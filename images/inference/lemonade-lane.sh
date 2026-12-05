#!/bin/sh
# @trace order:2555-xx2m, spec:inference-container
#
# lemonade-lane.sh — start Lemonade Server beside ollama in the inference
# container. Sourced by entrypoint.sh after ollama is up and before
# tillandsias_supervise, so supervise.sh forwards SIGTERM to lemond as one of
# the container's background jobs.
#
# ADDRESS. lemond listens on every interface OF THIS CONTAINER, which sits on the
# internal enclave network only and publishes no port. Forges reach it by name:
#     http://inference:13305/api/v1
# The host never reaches it over TCP; the tray uses `podman exec` (a socket
# channel), exactly as it does for ollama.
#
# STATE lives in the model volume, beside ollama's, so a container rebuild
# keeps downloaded backends and weights:
#     $LEMONADE_ROOT/cache   lemond's cache dir (backends under bin/)
#     $LEMONADE_ROOT/config  lemond's config.json
#     $LEMONADE_ROOT/hf      Hugging Face weights (HF_HOME)
#
# OPT-OUT: TILLANDSIAS_LEMONADE=0 leaves the lane off; ollama is unaffected.
#
# FAILURE never takes ollama down: a lane that cannot start logs one line and
# returns, and the container keeps serving inference:11434.

LEMONADE_BIN="${LEMONADE_BIN:-/opt/lemonade/lemond}"
LEMONADE_PORT="${LEMONADE_PORT:-13305}"
LEMONADE_ROOT="${LEMONADE_ROOT:-/home/ollama/.ollama/models/.lemonade}"

tillandsias_lemonade_lane() {
    if [ "${TILLANDSIAS_LEMONADE:-1}" = "0" ]; then
        echo "[inference] lemonade: off (TILLANDSIAS_LEMONADE=0)" >&2
        return 0
    fi
    if [ ! -x "$LEMONADE_BIN" ]; then
        echo "[inference] lemonade: not started — $LEMONADE_BIN is missing from this image" >&2
        return 0
    fi
    if ! mkdir -p "$LEMONADE_ROOT/cache" "$LEMONADE_ROOT/config" "$LEMONADE_ROOT/hf" 2>/dev/null; then
        echo "[inference] lemonade: not started — cannot create $LEMONADE_ROOT in the model volume" >&2
        return 0
    fi
    HF_HOME="$LEMONADE_ROOT/hf" "$LEMONADE_BIN" \
        --host 0.0.0.0 --port "$LEMONADE_PORT" --no-broadcast --log-file disabled \
        "$LEMONADE_ROOT/cache" "$LEMONADE_ROOT/config" &
    LEMONADE_PID=$!
    echo "[inference] lemonade: started (pid $LEMONADE_PID) — forges reach http://inference:${LEMONADE_PORT}/api/v1" >&2
    tillandsias_lemonade_provision &
}

# The ONE llama.cpp backend this container uses (order 2557-9tjn): alternating
# ROCm and Vulkan loads on one iGPU hard-froze a host's display (memo,
# 2026-12-01). Vulkan when a render node is usable, else CPU. ROCm only on
# request (TILLANDSIAS_LEMONADE_BACKEND=rocm): on the 780M it measured no
# faster than Vulkan and its backend is 1.5 GB against 96 MB.
tillandsias_lemonade_backend() {
    case "${TILLANDSIAS_LEMONADE_BACKEND:-auto}" in
        cpu | vulkan | rocm) echo "$TILLANDSIAS_LEMONADE_BACKEND"; return 0 ;;
    esac
    for _tlb_node in /dev/dri/renderD*; do
        if [ -r "$_tlb_node" ] && [ -w "$_tlb_node" ]; then echo vulkan; return 0; fi
    done
    echo cpu
}

# Configure lemond, install its backend and pull the default models. Runs in
# the background: a slow or failed download never delays ollama or the
# container's health, and each step logs its own outcome.
tillandsias_lemonade_provision() {
    _tlp_cli="${LEMONADE_BIN%/*}/lemonade"
    _tlp_i=0
    until "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" status >/dev/null 2>&1; do
        _tlp_i=$((_tlp_i + 1))
        if [ "$_tlp_i" -ge 60 ]; then
            echo "[inference] lemonade: provision skipped — lemond did not answer within 60 s" >&2
            return 0
        fi
        sleep 1
    done
    _tlp_backend="$(tillandsias_lemonade_backend)"
    # max_loaded_models (order 2557-9tjn): the freeze came from two clients
    # evicting each other from the single default slot. Three slots let an
    # embedder and two chat models stay resident, so mixed traffic never
    # churns loads on the shared GPU.
    # -b/-ub 2048: an embedding input must fit one micro-batch; the 512 default
    # turned every chunk over 512 tokens into an HTTP 500 (measured 2026-12-01).
    "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" config set \
        "llamacpp.backend=$_tlp_backend" "llamacpp.args=-b 2048 -ub 2048" \
        broadcast=false auto_check_model_updates=false \
        "max_loaded_models=${TILLANDSIAS_LEMONADE_MAX_LOADED:-3}" >/dev/null 2>&1 \
        || echo "[inference] lemonade: config set failed" >&2
    if "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" backends install "llamacpp:$_tlp_backend" >/dev/null 2>&1; then
        echo "[inference] lemonade: backend llamacpp:$_tlp_backend ready" >&2
        # One GPU runtime per container (order 2557-9tjn): once the pinned
        # backend is in place, lemond may not fetch another, so a /load that
        # asks for a different llamacpp_backend fails instead of bringing a
        # second runtime onto the iGPU.
        "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" config set no_fetch_executables=true >/dev/null 2>&1 \
            || echo "[inference] lemonade: could not lock the backend set" >&2
    else
        echo "[inference] lemonade: backend llamacpp:$_tlp_backend install failed — lemonade answers /models but cannot load" >&2
    fi
    # Qwen3-Embedding-0.6B: best recall per second on the spec corpus
    # (order 2556-3w7t; cheatsheets/runtime/lemonade-role-model-benchmark.md).
    for _tlp_model in ${TILLANDSIAS_LEMONADE_PRELOAD-Qwen3-Embedding-0.6B-GGUF}; do
        if "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" pull "$_tlp_model" >/dev/null 2>&1; then
            echo "[inference] lemonade: model $_tlp_model ready" >&2
        else
            echo "[inference] lemonade: model $_tlp_model pull failed" >&2
        fi
    done
}
