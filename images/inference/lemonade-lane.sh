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
# OPERATOR STORE (TILLANDSIAS_LEMONADE_STORE on the host): the launcher may
# bind-mount an existing Lemonade store over $LEMONADE_ROOT. Its layout is the
# one a bare-metal `lemond <store>/cache` uses: cache/ is lemond's positional
# cache_dir (user_models.json, bin/<backend>/), hf/hub is the HF cache. lemond's
# config_dir is the second positional; the bare-metal one lives outside the
# store, so here config/ is created fresh inside it. Weights are reused in
# place, never copied.
#
# OPT-OUT: TILLANDSIAS_LEMONADE=0 leaves the lane off; ollama is unaffected.
#
# FAILURE never takes ollama down: a lane that cannot start logs one line and
# returns, and the container keeps serving inference:11434.

# ENGINE, pinned and verified at FIRST RUN (order 2589-lmfr), the same way the
# entrypoint installs ollama: the image is microdnf-only at creation
# (litmus default-image-containerfile-shape), so the "embeddable" Lemonade
# tarball is fetched here, checked against its pinned SHA-256 BEFORE it is
# unpacked, and kept in the model volume so later starts skip the download.
# TO BUMP: change LEMONADE_VERSION and both digests together.
LEMONADE_VERSION="2026.50.5"
case "$(uname -m)" in
    x86_64 | amd64)  LEMONADE_ARCH="x64";   LEMONADE_SHA256="eea91c704f1aa83e88f1497a95f3cb4c394d480e1f67fa6dec436a3f3a499a7b" ;;
    aarch64 | arm64) LEMONADE_ARCH="arm64"; LEMONADE_SHA256="9cf51f6ac84ef3c4616fa5ebf5a11744e0d670fb127fbab4501f4c8498e87dcf" ;;
    *)               LEMONADE_ARCH="";      LEMONADE_SHA256="" ;;
esac
# lemond's web app (order 2874-i4tf): lemond serves its browser UI at / ONLY
# when resources/web-app exists beside the binary at start (upstream
# src/cpp/server/core/web_ui.cpp registers the / route behind an fs::exists),
# and the embeddable tarball above ships no web-app. The release's Fedora rpm
# of the SAME version carries it at /opt/share/lemonade-server/resources/web-app;
# the bundle is JS/CSS/fonts, identical across arches, so one pinned rpm serves
# both. Apache-2.0, a public release asset, no credentials.
LEMONADE_WEBAPP_ASSET="${LEMONADE_WEBAPP_ASSET:-lemonade-server-${LEMONADE_VERSION}-fc44.x86_64.rpm}"
LEMONADE_WEBAPP_SHA256="${LEMONADE_WEBAPP_SHA256:-a586a7c412a88b195cc973ff767c36a8b0d73d3e05c85b1d6142ce7d6d27c070}"
LEMONADE_RELEASE_BASE="${LEMONADE_RELEASE_BASE:-https://github.com/lemonade-sdk/lemonade/releases/download/v${LEMONADE_VERSION}}"
LEMONADE_TOOLS="${LEMONADE_TOOLS:-${OLLAMA_MODELS:-/home/ollama/.ollama/models/}.tools/lemonade/$LEMONADE_VERSION}"
LEMONADE_BIN="${LEMONADE_BIN:-$LEMONADE_TOOLS/lemond}"
LEMONADE_PORT="${LEMONADE_PORT:-13305}"
LEMONADE_ROOT="${LEMONADE_ROOT:-/home/ollama/.ollama/models/.lemonade}"

# FastFlowLM, Lemonade's flm:npu backend (order 2936-rsgq, slice of 543). Only
# with an NPU node passed in (2932-v7kd), and only by this pinned fetch: the
# lane locks lemond's own fetching (no_fetch_executables) once its llama.cpp
# backend is in place. Fetch-only, never vendored: LICENSE_BINARY.txt allows
# unmodified redistribution, but shipping it is an operator decision.
# 1.0.14 is the version Lemonade 2026.50.5 asks for (system-info
# download_filename). Its archive has no top folder; lemond reads
# cache/bin/flm/npu and its version.txt. TO BUMP: version and digest together,
# in step with LEMONADE_VERSION.
FLM_VERSION="1.0.14"
FLM_SHA256="${FLM_SHA256:-5b72ad4292e7348d6aa7170c26527aa5a5ea87a49557dd19290fadd4fbf3291c}"
FLM_URL="${FLM_URL:-https://github.com/FastFlowLM/FastFlowLM/releases/download/v${FLM_VERSION}/fastflowlm_${FLM_VERSION}_linux.tar.gz}"
FLM_ACCEL_DIR="${FLM_ACCEL_DIR:-/dev/accel}"

# Fetch, verify, then unpack the pinned engine. Returns non-zero (and logs one
# line with a reason=) on any refusal; never executes an unverified payload.
tillandsias_lemonade_install() {
    [ -x "$LEMONADE_BIN" ] && return 0
    if [ -z "$LEMONADE_SHA256" ]; then
        echo "[inference] lemonade: not started — no pinned SHA-256 for arch $(uname -m) reason=engine-integrity-refused:no-pinned-digest" >&2
        return 1
    fi
    if ! command -v sha256sum >/dev/null 2>&1; then
        echo "[inference] lemonade: not started — sha256sum unavailable, cannot verify the engine reason=engine-integrity-refused:no-verifier" >&2
        return 1
    fi
    _tli_tmp="$(mktemp -d 2>/dev/null)" || { echo "[inference] lemonade: not started — no temp dir" >&2; return 1; }
    _tli_name="lemonade-embeddable-${LEMONADE_VERSION}-ubuntu-${LEMONADE_ARCH}"
    if ! curl -fsSL --retry 2 -o "$_tli_tmp/lemonade.tar.gz" \
        "${LEMONADE_RELEASE_BASE}/${_tli_name}.tar.gz"; then
        echo "[inference] lemonade: not started — download of $LEMONADE_VERSION failed (ollama is unaffected)" >&2
        rm -rf "$_tli_tmp"; return 1
    fi
    _tli_got="$(sha256sum "$_tli_tmp/lemonade.tar.gz" 2>/dev/null | cut -d" " -f1)"
    if [ "$_tli_got" != "$LEMONADE_SHA256" ]; then
        echo "[inference] lemonade: not started — engine digest mismatch for $LEMONADE_VERSION/$LEMONADE_ARCH reason=engine-integrity-refused:payload-digest-mismatch" >&2
        rm -rf "$_tli_tmp"; return 1
    fi
    if ! mkdir -p "$LEMONADE_TOOLS.partial" \
        || ! tar -xzf "$_tli_tmp/lemonade.tar.gz" -C "$LEMONADE_TOOLS.partial" --strip-components=1; then
        echo "[inference] lemonade: not started — cannot unpack into $LEMONADE_TOOLS" >&2
        rm -rf "$_tli_tmp" "$LEMONADE_TOOLS.partial"; return 1
    fi
    rm -rf "$_tli_tmp" "$LEMONADE_TOOLS"
    mv "$LEMONADE_TOOLS.partial" "$LEMONADE_TOOLS"
    echo "[inference] lemonade: engine $LEMONADE_VERSION/$LEMONADE_ARCH verified (sha256 ok) and installed into the model volume" >&2
}

# Fetch, verify, then unpack the pinned FastFlowLM where lemond looks for it.
# Returns 0 with nothing to do when no NPU node is usable here or the pinned
# version is already in place; non-zero with a reason= on any refusal.
tillandsias_lemonade_flm_install() {
    _tlf_dir="$LEMONADE_ROOT/cache/bin/flm/npu"
    _tlf_npu=""
    for _tlf_node in "$FLM_ACCEL_DIR"/accel*; do
        if [ -r "$_tlf_node" ] && [ -w "$_tlf_node" ]; then _tlf_npu="$_tlf_node"; break; fi
    done
    [ -n "$_tlf_npu" ] || return 0
    [ "$(cat "$_tlf_dir/version.txt" 2>/dev/null)" = "v$FLM_VERSION" ] && return 0
    if ! command -v sha256sum >/dev/null 2>&1; then
        echo "[inference] lemonade: flm:npu not installed reason=engine-integrity-refused:no-verifier" >&2
        return 1
    fi
    _tlf_tmp="$(mktemp -d 2>/dev/null)" || { echo "[inference] lemonade: flm:npu not installed — no temp dir" >&2; return 1; }
    if ! curl -fsSL --retry 2 -o "$_tlf_tmp/flm.tar.gz" "$FLM_URL"; then
        echo "[inference] lemonade: flm:npu not installed — download of FastFlowLM $FLM_VERSION failed" >&2
        rm -rf "$_tlf_tmp"; return 1
    fi
    _tlf_got="$(sha256sum "$_tlf_tmp/flm.tar.gz" 2>/dev/null | cut -d" " -f1)"
    if [ "$_tlf_got" != "$FLM_SHA256" ]; then
        echo "[inference] lemonade: flm:npu not installed — FastFlowLM $FLM_VERSION digest mismatch reason=engine-integrity-refused:payload-digest-mismatch" >&2
        rm -rf "$_tlf_tmp"; return 1
    fi
    if ! mkdir -p "$_tlf_dir.partial" || ! tar -xzf "$_tlf_tmp/flm.tar.gz" -C "$_tlf_dir.partial"; then
        echo "[inference] lemonade: flm:npu not installed — cannot unpack into $_tlf_dir" >&2
        rm -rf "$_tlf_tmp" "$_tlf_dir.partial"; return 1
    fi
    printf 'v%s' "$FLM_VERSION" > "$_tlf_dir.partial/version.txt"
    rm -rf "$_tlf_tmp" "$_tlf_dir"
    mv "$_tlf_dir.partial" "$_tlf_dir"
    echo "[inference] lemonade: flm:npu $FLM_VERSION verified (sha256 ok) for $_tlf_npu" >&2
}

# Fetch, verify, then unpack lemond's web app into resources/web-app beside
# the binary. Separate from the engine install so a volume that already holds
# the engine (every host before 2874-i4tf) gains the web app on next start.
# A refusal logs one line and returns non-zero; lemond still starts, API-only,
# and the tray's Lemonade item stays hidden (it requires GET / = text/html).
tillandsias_lemonade_webapp_install() {
    _tlw_dir="${LEMONADE_BIN%/*}/resources/web-app"
    [ -f "$_tlw_dir/index.html" ] && return 0
    if [ -z "$LEMONADE_WEBAPP_SHA256" ] || ! command -v sha256sum >/dev/null 2>&1; then
        echo "[inference] lemonade: web app not installed reason=webapp-integrity-refused:no-verifier" >&2
        return 1
    fi
    _tlw_tmp="$(mktemp -d 2>/dev/null)" || { echo "[inference] lemonade: web app not installed — no temp dir" >&2; return 1; }
    if ! curl -fsSL --retry 2 -o "$_tlw_tmp/webapp.rpm" "${LEMONADE_RELEASE_BASE}/${LEMONADE_WEBAPP_ASSET}"; then
        echo "[inference] lemonade: web app not installed — download of $LEMONADE_WEBAPP_ASSET failed" >&2
        rm -rf "$_tlw_tmp"; return 1
    fi
    _tlw_got="$(sha256sum "$_tlw_tmp/webapp.rpm" 2>/dev/null | cut -d" " -f1)"
    if [ "$_tlw_got" != "$LEMONADE_WEBAPP_SHA256" ]; then
        echo "[inference] lemonade: web app not installed — digest mismatch for $LEMONADE_WEBAPP_ASSET reason=webapp-integrity-refused:payload-digest-mismatch" >&2
        rm -rf "$_tlw_tmp"; return 1
    fi
    if ! mkdir -p "$_tlw_tmp/x" \
        || ! rpm2archive < "$_tlw_tmp/webapp.rpm" | tar -xzf - -C "$_tlw_tmp/x" ./opt/share/lemonade-server/resources/web-app \
        || [ ! -f "$_tlw_tmp/x/opt/share/lemonade-server/resources/web-app/index.html" ]; then
        echo "[inference] lemonade: web app not installed — cannot unpack $LEMONADE_WEBAPP_ASSET" >&2
        rm -rf "$_tlw_tmp"; return 1
    fi
    rm -rf "$_tlw_dir"
    if ! mkdir -p "${_tlw_dir%/*}" || ! mv "$_tlw_tmp/x/opt/share/lemonade-server/resources/web-app" "$_tlw_dir"; then
        echo "[inference] lemonade: web app not installed — cannot place it in $_tlw_dir" >&2
        rm -rf "$_tlw_tmp" "$_tlw_dir"; return 1
    fi
    rm -rf "$_tlw_tmp"
    echo "[inference] lemonade: web app $LEMONADE_VERSION verified (sha256 ok) and installed beside lemond" >&2
}

tillandsias_lemonade_lane() {
    if [ "${TILLANDSIAS_LEMONADE:-1}" = "0" ]; then
        echo "[inference] lemonade: off (TILLANDSIAS_LEMONADE=0)" >&2
        return 0
    fi
    if ! mkdir -p "$LEMONADE_ROOT/cache" "$LEMONADE_ROOT/config" "$LEMONADE_ROOT/hf" 2>/dev/null; then
        echo "[inference] lemonade: not started — cannot create $LEMONADE_ROOT in the model volume" >&2
        return 0
    fi
    # In the background, so a first-run download never delays ollama. The
    # subshell execs lemond, so the job supervise.sh signals IS lemond.
    (
        tillandsias_lemonade_install || exit 0
        tillandsias_lemonade_webapp_install || true
        tillandsias_lemonade_flm_install || true
        tillandsias_lemonade_provision &
        echo "[inference] lemonade: starting — forges reach http://inference:${LEMONADE_PORT}/api/v1" >&2
        # Order 2944-w9ms: lemond's output (and the llama-server output it
        # inherits) still reaches the container log, and is ALSO teed into
        # TILLANDSIAS_LANE_LEMOND_LOG so the lane can read llama.cpp's
        # "offloaded N/M layers to GPU" line after each load. lemond is still
        # the exec'd process; tee is its sibling reader on a fifo.
        _tll_lemond_log="${TILLANDSIAS_LANE_LEMOND_LOG:-/tmp/tillandsias-lemond.log}"
        if rm -f "$_tll_lemond_log.fifo" 2>/dev/null && mkfifo "$_tll_lemond_log.fifo" 2>/dev/null; then
            tee -a "$_tll_lemond_log" < "$_tll_lemond_log.fifo" &
            exec > "$_tll_lemond_log.fifo" 2>&1
        else
            echo "[inference] lemonade: note:lane:offload-log-unavailable — no fifo at $_tll_lemond_log.fifo; lemond output stays on the container log only" >&2
        fi
        HF_HOME="$LEMONADE_ROOT/hf" exec "$LEMONADE_BIN" \
            --host 0.0.0.0 --port "$LEMONADE_PORT" --no-broadcast --log-file disabled \
            "$LEMONADE_ROOT/cache" "$LEMONADE_ROOT/config"
    ) &
    LEMONADE_PID=$!
}

# The ONE llama.cpp backend this container uses (order 2557-9tjn): alternating
# ROCm and Vulkan loads on one iGPU hard-froze a host's display (memo,
# 2026-12-01). Vulkan when a render node is usable, else CPU. ROCm only on
# request (TILLANDSIAS_LEMONADE_BACKEND=rocm): on the 780M it measured no
# faster than Vulkan and its backend is 1.5 GB against 96 MB.
tillandsias_lemonade_backend() {
    case "${TILLANDSIAS_LEMONADE_BACKEND:-auto}" in
        cpu | vulkan | rocm | cuda) echo "$TILLANDSIAS_LEMONADE_BACKEND"; return 0 ;;
    esac
    # gpu-cuda tier (CDI nvidia.com/gpu=all): the NVIDIA card is the one GPU
    # this container sees, so its one backend is llamacpp:cuda. On a host whose
    # Lemonade store is mounted (TILLANDSIAS_LEMONADE_STORE) the cuda backend is
    # usually already under cache/bin/llamacpp/cuda and is reused, not fetched.
    # TILLANDSIAS_LANE_NVIDIA_DEV: the NVIDIA device probed (a test points it at a fixture).
    if [ "${TILLANDSIAS_INFERENCE_TIER:-}" = "gpu-cuda" ] || [ -e "${TILLANDSIAS_LANE_NVIDIA_DEV:-/dev/nvidia0}" ]; then
        echo cuda; return 0
    fi
    # TILLANDSIAS_LANE_DRI_GLOB: the render nodes probed (a test points it at a fixture).
    for _tlb_node in ${TILLANDSIAS_LANE_DRI_GLOB:-/dev/dri/renderD*}; do
        if [ -r "$_tlb_node" ] && [ -w "$_tlb_node" ]; then echo vulkan; return 0; fi
    done
    echo cpu
}

# The GPU runtime family of a llamacpp backend name (lemond 2026.48.3
# resources/backend_versions.json lists vulkan, rocm-stable, rocm-nightly, cuda,
# metal, cpu, and the vulkan/rocm builds nathanw and halobox).
_tll_backend_family() {
    case "$1" in
        vulkan | nathanw) printf '%s\n' vulkan ;;
        rocm | rocm-* | halobox) printf '%s\n' rocm ;;  # a family name, never the automatic pick
        *) echo "$1" ;;
    esac
}

# ONE GPU RUNTIME ON DISK (order 2557-9tjn). Selecting llamacpp.backend and
# locking downloads does not stop a /load that names "llamacpp_backend" from
# starting ANOTHER build the volume already holds (the bench pinned backends that
# way, cheatsheets/runtime/lemonade-linux-igpu-benchmark.md), and memo's volume
# held both ROCm and Vulkan when the display froze. So after the select, every
# other GPU llamacpp build in the volume is removed with `lemonade backends
# uninstall` (lemond's POST /api/v1/uninstall); cpu is kept, it never touches the
# GPU. A later start that pins another family installs it again (2933-f9n7 order).
# Only after a successful select: a failed select keeps the previous build, the
# one that serves the models. TILLANDSIAS_LEMONADE_PRUNE_BACKENDS: auto (default)
# prunes on every tier but gpu-cuda, whose volume may be the operator's own store
# (TILLANDSIAS_LEMONADE_STORE) and whose card does not drive the display; 1
# always, 0 never.
tillandsias_lemonade_prune_backends() {  # $1 the lemonade CLI, $2 the pinned backend
    case "${TILLANDSIAS_LEMONADE_PRUNE_BACKENDS:-auto}" in
        0 | off) return 0 ;;
        auto) [ "${TILLANDSIAS_INFERENCE_TIER:-}" = "gpu-cuda" ] && return 0 ;;
    esac
    _tlx_keep=$(_tll_backend_family "$2")
    for _tlx_b in vulkan nathanw rocm rocm-stable rocm-nightly halobox cuda metal; do
        [ -d "$LEMONADE_ROOT/cache/bin/llamacpp/$_tlx_b" ] || continue
        [ "$(_tll_backend_family "$_tlx_b")" = "$_tlx_keep" ] && continue
        if "$1" --host localhost --port "$LEMONADE_PORT" backends uninstall "llamacpp:$_tlx_b" >/dev/null 2>&1; then
            echo "[inference] lemonade: note:lane:backend-pruned:$_tlx_b (this container runs llamacpp:$2 only)" >&2
        else
            echo "[inference] lemonade: note:lane:backend-prune-failed:$_tlx_b — a /load naming it could still start a second GPU runtime" >&2
        fi
    done
    return 0
}

# auto_evict off, for every profile (order 2954-yszu, operator-approved
# 2026-12-19; openspec/changes/local-model-resource-forecast). When active,
# lemond polls nvidia-smi every 2 s plus a 5 s tick and evicts at
# auto_evict_threshold_pct (0.9): a second eviction policy racing the lane's
# load gate. 2026.48.3 ships it false; whether 2026.50.5 does is unverified, so
# the lane sets it explicitly. Its own request: lemond drops every key of a
# request on a 400, so an older lemond that lacks the key must not take the
# other settings down with it. Idempotent (a plain set), and never fatal under
# set -e: an unknown key logs note:lane:auto-evict-unsupported, any other
# failure note:lane:auto-evict-set-failed.
tillandsias_lemonade_auto_evict_off() {
    _tlae_out="$("$1" --host localhost --port "$LEMONADE_PORT" config set auto_evict=false 2>&1)" && return 0
    case "$(printf '%s' "$_tlae_out" | tr '[:upper:]' '[:lower:]')" in
        *unknown*key* | *unknown*setting* | *unrecognized* | *unsupported* | *"not a valid"* | *"invalid key"*)
            echo "[inference] lemonade: note:lane:auto-evict-unsupported — this lemond has no auto_evict key; nothing to turn off" >&2 ;;
        *)
            echo "[inference] lemonade: note:lane:auto-evict-set-failed — auto_evict may still be on (lemond evicts at its own threshold)" >&2 ;;
    esac
    return 0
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
    # ctx_size (order 2557-9tjn): left at -1, lemond auto-tunes a chat model's
    # context to its maximum (194,438 for Qwen3-4B), and the KV cache alone then
    # needs ~30 GB: killed with 137 under a 16 GB cap, and on an iGPU taken from
    # the RAM the display shares. Measured on CPU 2026-12-05: 8k 3.1 GB,
    # 32k 6.7 GB, 64k 11.6 GB resident. 32k is the default; a forge that needs
    # more context asks for it per load.
    # -b/-ub 2048: an embedding input must fit one micro-batch; the 512 default
    # turned every chunk over 512 tokens into an HTTP 500 (measured 2026-12-01).
    "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" config set \
        "llamacpp.args=-b 2048 -ub 2048" \
        broadcast=false auto_check_model_updates=false \
        "max_loaded_models=${TILLANDSIAS_LEMONADE_MAX_LOADED:-3}" \
        "ctx_size=${TILLANDSIAS_LEMONADE_CTX:-32768}" >/dev/null 2>&1 \
        || echo "[inference] lemonade: config set failed" >&2
    # UNLOCK, INSTALL, SELECT, LOCK, in that order (order 2933-f9n7).
    #   unlock   the lock is saved in config.json, in the model volume, so it outlives
    #            the container and the GPU tier it was set for. A volume provisioned with
    #            vulkan refused cuda on every later start and served the old build:
    #            measured on an RTX 3070, Qwen3-4B at 11 tok/s where cuda gives 25.
    #   select   only AFTER the install: lemond answers 400 for a backend it does not
    #            hold, and drops every other key of that request with it.
    "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" config set no_fetch_executables=false >/dev/null 2>&1 \
        || echo "[inference] lemonade: could not unlock the backend set" >&2
    if "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" backends install "llamacpp:$_tlp_backend" >/dev/null 2>&1; then
        if "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" config set "llamacpp.backend=$_tlp_backend" >/dev/null 2>&1; then
            echo "[inference] lemonade: backend llamacpp:$_tlp_backend ready" >&2
            tillandsias_lemonade_prune_backends "$_tlp_cli" "$_tlp_backend"
        else
            echo "[inference] lemonade: backend llamacpp:$_tlp_backend installed but NOT selected — models run on the previous backend, if any" >&2
        fi
    else
        echo "[inference] lemonade: backend llamacpp:$_tlp_backend install failed — models run on the previous backend, if any; the next start retries" >&2
    fi
    # One GPU runtime per container (order 2557-9tjn): lemond may not fetch another,
    # so a /load that asks for a different llamacpp_backend fails instead of bringing
    # a second runtime onto the iGPU. Locked after a FAILED install too: the unlock
    # above must never outlive this step, and the next start retries the install.
    "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" config set no_fetch_executables=true >/dev/null 2>&1 \
        || echo "[inference] lemonade: could not lock the backend set" >&2
    tillandsias_lemonade_auto_evict_off "$_tlp_cli"
    # Qwen3-Embedding-0.6B: best recall per second on the spec corpus
    # (order 2556-3w7t; cheatsheets/runtime/lemonade-role-model-benchmark.md).
    # gpu-cuda: the linux-cuda role map's embedder and router instead
    # (images/default/local-models-roles.json); on a mounted operator store
    # both are usually present already and the pull is a no-op.
    _tlp_preload_default="Qwen3-Embedding-0.6B-GGUF"
    [ "${TILLANDSIAS_INFERENCE_TIER:-}" = "gpu-cuda" ] \
        && _tlp_preload_default="Qwen3-Embedding-4B-GGUF Qwen3-4B-Instruct-2507-GGUF"
    for _tlp_model in ${TILLANDSIAS_LEMONADE_PRELOAD-$_tlp_preload_default}; do
        if "$_tlp_cli" --host localhost --port "$LEMONADE_PORT" pull "$_tlp_model" >/dev/null 2>&1; then
            echo "[inference] lemonade: model $_tlp_model ready" >&2
        else
            echo "[inference] lemonade: model $_tlp_model pull failed" >&2
        fi
    done
    if [ "${TILLANDSIAS_INFERENCE_TIER:-}" = "gpu-cuda" ]; then
        tillandsias_lemonade_cuda_residency
        # Order 3020-2es6: once, after the residency (no timer).
        tillandsias_lemonade_ondemand_options
        # Order 2941-5cc6: keep that residency. This subshell is already in the
        # background, so the watch loops here for the container's life.
        tillandsias_lemonade_reapply_watch
    fi
    return 0
}

# Per-model load options for the gpu-cuda tier (order 2657-2i7f, spec:inference-
# policy-router): the linux-cuda profile of images/default/local-models-roles.json
# keeps router + embedder + coder resident on one 24 GB card. Saved with
# POST /api/v1/models/<id>/options (lemond 2026.50.5 writes them to
# config/recipe_options.json, merged flag-by-flag over the server-wide args),
# then loaded once: ruling (b), the HOST side preloads, the forge never /loads.
# Measured on macuahuitl (RTX A5000 24 GB, 62 GB RAM, Lemonade 2026.50.5 CUDA,
# 2026-12-09 bring-up; ~1030-token prompt, 256 tokens out, one run each):
#   --parallel 4 --kv-unified on all three: four slots share ONE KV pool of
#       ctx_size, so a single OpenCode turn can still reach the whole ctx_size window
#       and concurrent forge agents stop queueing behind each other.
#   Qwen3-4B-Instruct   ctx 65536, -ub 512, q8 KV   149 tok/s single stream,
#       341 tok/s aggregate at 4 streams (TTFT 0.20 s / 0.35 s)
#   Qwen4-35B-A3B       ctx 65536, --n-cpu-moe 36   29.8 / 11.3 tok/s per
#       stream, 22.2 / 34.7 tok/s aggregate; 36 keeps more experts on the
#       card than 99 (all in RAM) while still fitting beside the other two
#   Qwen3-Embedding-4B  ctx 8192, -ub 2048          no gain from -np (GPU-bound,
#       ~26 texts/s); --parallel 4 kept for uniform concurrency
#   total 23.4 GB of 24.5 GB VRAM with all three resident (at 65536/65536/8192).
# Re-sized 2026-12-15 (order 2875-3w9v; source: coordinator live measurement
# 2026-12-15 on macuahuitl via lemond /api/v1/load, operator-requested):
#   Qwen4-35B-A3B       ctx 65536 -> 131072 cost only ~+1.25 GB VRAM (hybrid
#       attention, cheap q8 KV); 196608 took 12.1 GB and lemond evicted the
#       embedder, so 131072 is the ceiling.
#   Qwen3-4B-Instruct   ctx 65536 -> 32768, freeing ~2.6 GB.
#   Qwen3-Embedding-4B  ctx 8192, unchanged.
#   total 22.3 GB of 24.5 GB VRAM with all three resident. These ctx_size
#   values are the role map's linux-cuda param_sets (check-lane-param-sets.lua).
# Each line: <model>|<ctx_size>|<llamacpp_args>. TILLANDSIAS_LEMONADE_CUDA_RESIDENT
# replaces the list ("" = save and load nothing). Fail-soft per model.
# Order 2917-tgbj (operator via coordinator 2026-12-16; sourced research):
#   Qwen4-35B-A3B       ctx 131072 -> 262144 (native, no YaRN); each of the 4
#       slots capped at 131072 (--kv-unified-per-slot, common/arg.cpp:1641 at
#       b12973); --ctx-checkpoints 32 (arg.cpp:1689) and --cache-ram 8192
#       (arg.cpp:1707) keep prompt-cache reuse; --chat-template-kwargs
#       preserve_thinking (arg.cpp:3603); --reasoning-budget 4096 (arg.cpp:3803,
#       the default a request's reasoning_budget_tokens overrides) and
#       --reasoning-budget-message (arg.cpp:3811). lemond 2026.50.5 appends
#       llamacpp_args after validate_custom_args (llamacpp_server.cpp:555-567);
#       none of these flags is reserved there; its parse_custom_args
#       (include/lemon/utils/custom_args.h:12) honours ' and " quoting.
#   UNMEASURED: the 2026-12-15 note above saw 196608 evict the embedder. The
#       macuahuitl verify list names checking that 262144 fits with the
#       embedder resident, and the load log's llama_kv_cache type (q8_0 vs f16).
# Order 2944-w9ms (coordinator 2026-12-18): -ngl 99 on all three (common/arg.cpp:2797
#   at b12973; not reserved by lemond 2026.50.5). lenovinha measured that without
#   it llama.cpp's automatic fit silently moves layers to RAM, 2.5-3x slower (a 9B
#   at 19 tok/s instead of 61; a 4B-MTP at 128k at 71 instead of 175). On Qwen4
#   -ngl 99 puts every layer on the card and --n-cpu-moe 36 then moves only the
#   chosen experts to RAM. ctx unchanged (operator: never reduce context).
# Order 2950-sviz (coordinator live test on macuahuitl, 2026-12-18): the three do
#   NOT fit 24 GB together at these ctx values with -ngl 99 everywhere. A manual
#   4B load beside Qwen4 (262144, -ngl 99, --n-cpu-moe 36) and the embedder failed,
#   lemond EVICTED ALL, and reloading Qwen4 then evicted the 4B: resident Qwen4 +
#   embedder = 20.5 GB. Before 2944-w9ms's -ngl 99 llama.cpp's auto-fit silently
#   spilled 4B layers to RAM, which is how it squeezed in. So the classifier runs on
#   the CPU (-ngl 0) at its ctx 32768 (never reduced): doris measured ~0.4 s per
#   classify turn on the CPU (#2501). RAM estimate: ~2.5 GB Q4 weights + q8_0 KV at
#   32768 (36 layers x 8 KV heads x 128 x K,V x 1.0625 B = ~77 KiB per token,
#   ~2.4 GiB) = ~5 GiB, against macuahuitl's 62 GB beside Qwen4's RAM experts and
#   --cache-ram 8192. No --threads: llama.cpp's default is used, as no thread count
#   is measured on macuahuitl. Qwen4 and the embedder keep -ngl 99.
#   2976-aghe: the CPU classifier gets --cache-ram 2048 (MiB): on macuahuitl
#   2026-12-19 the default cache grew ~134 MiB a prompt without a plateau, 1024
#   missed the return, 2048 held ~15 recent prompts (216 ms hit vs 1340 ms cold).
# Read with a quoted heredoc: the args carry ' and " for lemond's own parser.
TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT=$(cat <<'RESIDENT'
Qwen3-Embedding-4B-GGUF|8192|-b 2048 -ub 2048 -ngl 99 --parallel 4 --kv-unified
Qwen3-4B-Instruct-2507-GGUF|32768|-b 2048 -ub 512 -ngl 0 -fa on -ctk q8_0 -ctv q8_0 --parallel 4 --kv-unified --cache-ram 2048
Qwen4-35B-A3B-GGUF|262144|-b 2048 -ub 512 -ngl 99 --n-cpu-moe 36 -fa on -ctk q8_0 -ctv q8_0 --spec-type draft-mtp --parallel 4 --kv-unified --kv-unified-per-slot 131072 --ctx-checkpoints 32 --cache-ram 8192 --chat-template-kwargs '{"preserve_thinking":true}' --reasoning-budget 4096 --reasoning-budget-message "Budget exhausted; answer now from the reasoning so far."
RESIDENT
)
# Order 2940-tey7 (lenovinha, RTX 3070 Laptop 8 GB, measured 2026-12-17/20;
#   plan/issues/linux-cuda-small-measurement-2026-12-17.md): a card below 16 GiB,
#   or one whose size is unknown, takes linux-cuda-small, the list below. The
#   linux-cuda set does not fit 8 GB, and before this list the experts rungs put
#   Qwen3-14B beside a 4B there, both spilling to RAM. ONE chat LLM: Qwen3.5-4B-MTP
#   at 131072 (ctx never reduced; the first OpenCode turn is ~44.6k tokens), every
#   layer on the card (-ngl 99), the projector in RAM (--no-mmproj-offload): 6.9 GB,
#   142/255/361 tok/s at 1/2/4 streams. --cache-ram 1024: the default prompt cache
#   grew a llama-server to 1.85 GB RSS plus 7 GB swap on 13.5 GB RAM; 1024 stayed
#   flat (yolanda, 3013-ym4n). The 0.6B embedder runs in RAM (-ngl 0): 7.2 GB in all,
#   embed p90 47 ms.
TILLANDSIAS_LEMONADE_CUDA_SMALL_RESIDENT_DEFAULT=$(cat <<'RESIDENT'
Qwen3-Embedding-0.6B-GGUF|8192|-b 2048 -ub 2048 -ngl 0 --parallel 1
Qwen3.5-4B-MTP-GGUF|131072|-b 2048 -ub 512 -ngl 99 -fa on -ctk q8_0 -ctv q8_0 --spec-type draft-mtp --parallel 4 --kv-unified --cache-ram 1024 --no-mmproj-offload
RESIDENT
)
# Cards below this many MiB, or an unreadable size, take the SMALL list.
TILLANDSIAS_LANE_CUDA_LARGE_MIN_MIB=${TILLANDSIAS_LANE_CUDA_LARGE_MIN_MIB:-16384}

# The default resident list for this card: linux-cuda's, or linux-cuda-small's
# when the largest card is below TILLANDSIAS_LANE_CUDA_LARGE_MIN_MIB or unread.
tillandsias_lemonade_cuda_resident_default() {
    # TILLANDSIAS_LANE_CUDA_TOTAL_MIB: the card size, read instead of nvidia-smi (tests).
    _tlc_mib=${TILLANDSIAS_LANE_CUDA_TOTAL_MIB-$("${TILLANDSIAS_LANE_NVIDIA_SMI:-nvidia-smi}" --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null \
        | awk '$1 + 0 > m { m = $1 + 0 } END { if (m > 0) print m }')}
    if [ -n "$_tlc_mib" ] && [ "$_tlc_mib" -ge "$TILLANDSIAS_LANE_CUDA_LARGE_MIN_MIB" ]; then
        printf '%s\n' "$TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT"
    else
        printf '%s\n' "$TILLANDSIAS_LEMONADE_CUDA_SMALL_RESIDENT_DEFAULT"
    fi
}
# ---------------------------------------------------------------------------
# LOAD-TIME OFFLOAD NOTE (order 2944-w9ms). After every load the lane sends (the
# preload above and the re-apply below) it reads llama.cpp's
#   llm_load_tensors / load_tensors: offloaded N/M layers to GPU
# line for that model and logs note:lane:offload:<model>:<N>/<M>, plus
# note:lane:offload-partial:<model>:<N>/<M> when N < M and the line pins -ngl 99.
# WHERE THE LINE IS: lemond runs --log-file disabled, so its output and the
# llama-server output it inherits (log_level info) go to the container log, which
# the lane, inside the container, cannot read (`podman logs inference` is a host
# command). The lane therefore tees lemond's output into TILLANDSIAS_LANE_LEMOND_LOG
# (default /tmp/tillandsias-lemond.log, emptied past TILLANDSIAS_LANE_LEMOND_LOG_MAX
# bytes, 16 MiB). AND llama.cpp prints that line at INFO, which common/log.cpp
# (b12973) maps to verbosity 4 while llama-server's default threshold is 3: lemond
# itself adds -lv 4 only in debug (llamacpp_server.cpp: "At the default threshold
# they are suppressed"). TILLANDSIAS_LANE_LOAD_VERBOSITY is EMPTY (off) by
# default: set it to 4 to get the offload note (every load the lane sends then
# appends -lv 4). Off by default because -lv 4's log volume is unmeasured and the
# container log (podman logs) is NOT capped by the tee cap above; while it is
# off each load logs note:lane:offload-unknown:<model>:verbosity-off, once, and
# the log is not read. -lv is log verbosity, not a performance parameter, so it
# is not part of any param_set. Loads are serial from the lane (the load gate); a load another
# client starts at the same moment could interleave its line (the first line
# after the mark is taken).
_tll_send_args() {  # $1 the resident line's args -> the args sent to lemond
    if [ -n "${TILLANDSIAS_LANE_LOAD_VERBOSITY:-}" ]; then
        printf '%s -lv %s' "$1" "${TILLANDSIAS_LANE_LOAD_VERBOSITY:-}"
    else
        printf '%s' "$1"
    fi
}
# stdin -> the inside of a JSON string (2950-sviz): \ and " escaped, a tab as \t;
# one line (the args never carry a newline). Shared by the preload and the re-apply.
_tll_json_str() {
    sed -e 's/[\\]/\\\\/g' -e 's/"/\\"/g' -e 's/	/\\t/g'
}
_tll_lemond_log_path() { printf '%s' "${TILLANDSIAS_LANE_LEMOND_LOG:-/tmp/tillandsias-lemond.log}"; }
# The log's size in bytes now (0 if absent); empties it first when over the cap.
_tll_log_mark() {
    _tll_lp=$(_tll_lemond_log_path)
    _tll_sz=$(wc -c < "$_tll_lp" 2>/dev/null | tr -d ' ')
    if [ "${_tll_sz:-0}" -gt "${TILLANDSIAS_LANE_LEMOND_LOG_MAX:-16777216}" ]; then
        : > "$_tll_lp" 2>/dev/null || true; _tll_sz=0
    fi
    printf '%s' "${_tll_sz:-0}"
}
# $1 model, $2 the log mark taken before its /load, $3 its resident-line args.
tillandsias_lemonade_offload_note() {
    if [ -z "${TILLANDSIAS_LANE_LOAD_VERBOSITY:-}" ]; then
        echo "[inference] lemonade: note:lane:offload-unknown:$1:verbosity-off (set TILLANDSIAS_LANE_LOAD_VERBOSITY=4 for the offload line)" >&2
        return 0
    fi
    _tll_lp=$(_tll_lemond_log_path)
    if [ ! -r "$_tll_lp" ]; then
        echo "[inference] lemonade: note:lane:offload-unknown:$1:no-log ($_tll_lp unreadable; lemond output is on the container log only: podman logs inference)" >&2
        return 0
    fi
    _tll_sz=$(wc -c < "$_tll_lp" | tr -d ' ')
    _tll_from=$(( ${2:-0} + 1 ))
    [ "${_tll_sz:-0}" -lt "${2:-0}" ] && _tll_from=1
    _tll_nm=$(tail -c +"$_tll_from" "$_tll_lp" \
        | sed -n 's/.*offloaded \([0-9][0-9]*\)\/\([0-9][0-9]*\) layers to GPU.*/\1 \2/p' | head -n 1)
    if [ -z "$_tll_nm" ]; then
        echo "[inference] lemonade: note:lane:offload-unknown:$1:no-offload-line (llama.cpp prints it at -lv 4; TILLANDSIAS_LANE_LOAD_VERBOSITY=${TILLANDSIAS_LANE_LOAD_VERBOSITY:-})" >&2
        return 0
    fi
    _tll_n=${_tll_nm% *}; _tll_mm=${_tll_nm#* }
    echo "[inference] lemonade: note:lane:offload:$1:$_tll_n/$_tll_mm" >&2
    if [ "$_tll_n" -lt "$_tll_mm" ]; then
        case " $3 " in
            *" -ngl 99 "* | *" --gpu-layers 99 "* | *" --n-gpu-layers 99 "*)
                echo "[inference] lemonade: note:lane:offload-partial:$1:$_tll_n/$_tll_mm — the profile pins ngl 99 but llama.cpp kept $((_tll_mm - _tll_n)) layer(s) off the GPU" >&2 ;;
        esac
    fi
    return 0
}

# ---------------------------------------------------------------------------
# LOAD GATE AND LOAD-RATE FLOOR (order 2557-9tjn). Every /load the lane sends
# (the preload below and the re-apply further down) goes through this one gate:
#   SERIAL  one load at a time per container: flock on
#           $TILLANDSIAS_LANE_LOAD_STATE/lock, waited for at most
#           TILLANDSIAS_LANE_LOAD_LOCK_WAIT_S (900 s: one 600 s load timeout plus
#           margin); past that the load fails with note:lane:load-gate-timeout and
#           the caller's own failure path (preload failed, re-apply backoff) runs.
#   FLOOR   a load that would EVICT waits until TILLANDSIAS_LANE_LOAD_FLOOR_S
#           have passed since the previous evicting load on this device ended,
#           and logs note:lane:load-floor-wait:<model>:<s>. It waits, bounded by
#           the floor itself; it is never dropped.
#   EVICTS  the model is not in /health's all_models_loaded AND the loaded count
#           has reached max_loaded_models (TILLANDSIAS_LEMONADE_MAX_LOADED, 3), or
#           /health did not answer (assume the worst). A model already resident,
#           or one that fits a free slot, is not delayed.
# DEFAULT 20 s, UNMEASURED. The only number on record is the failure: loads every
# 3-6 s, alternating ROCm and Vulkan on memo's 780M, hard-froze the display
# (2026-12-01, row 2557-9tjn). No safe spacing has been measured. 20 s is more
# than three times the slowest churn seen, and it is the figure proposed in
# 2568-tj5m Q3 for the tray's floor (2568-ghcn), still awaiting the operator's
# ruling; this lane value is provisional and gives way to that ruling.
# Configurable: TILLANDSIAS_LANE_LOAD_FLOOR_S (0 turns the floor off; the lock
# stays). Per device: TILLANDSIAS_LANE_LOAD_DEVICE (gpu0), one GPU per container.
# SCOPE: the lane's own loads. A forge never loads (FORGE-ROUTER-8); loads that
# lemond starts on a client's request are 2568-ghcn's, at the tray.
_tll_load_floor_s() {
    _tlf=${TILLANDSIAS_LANE_LOAD_FLOOR_S:-20}
    case "$_tlf" in '' | *[!0-9]*) _tlf=20 ;; esac
    printf '%s' "$_tlf"
}
# 0 (true) when loading $1 would evict another model. $2 the gate's state dir.
_tll_load_evicts() {
    curl -fsS -m 10 "http://${LEMONADE_HOST:-localhost}:$LEMONADE_PORT/api/v1/health" \
        -o "$2/health.json" </dev/null 2>/dev/null || return 0
    _tle_n=0
    for _tle_m in $(_tll_objects "$2/health.json" all_models_loaded | while IFS= read -r _tle_o; do
        _tll_field "$_tle_o" model_name; echo; done); do
        [ "$_tle_m" = "$1" ] && return 1
        _tle_n=$((_tle_n + 1))
    done
    [ "$_tle_n" -ge "${TILLANDSIAS_LEMONADE_MAX_LOADED:-3}" ]
}
# $1 model, $2 the JSON body, $3 the load's timeout in s. The /load's own rc.
tillandsias_lemonade_gated_load() {
    _tlg_dir="${TILLANDSIAS_LANE_LOAD_STATE:-/tmp/tillandsias-lane-load}"
    mkdir -p "$_tlg_dir" 2>/dev/null || true
    (
        if command -v flock >/dev/null 2>&1; then
            if ! flock -w "${TILLANDSIAS_LANE_LOAD_LOCK_WAIT_S:-900}" 9; then
                echo "[inference] lemonade: note:lane:load-gate-timeout:$1 — another lane load held the gate for ${TILLANDSIAS_LANE_LOAD_LOCK_WAIT_S:-900} s" >&2
                exit 1
            fi
        else
            echo "[inference] lemonade: note:lane:load-gate-unserialised:$1 (no flock in this image)" >&2
        fi
        _tlg_floor=$(_tll_load_floor_s)
        _tlg_stamp="$_tlg_dir/last-evicting.${TILLANDSIAS_LANE_LOAD_DEVICE:-gpu0}"
        _tlg_evicts=0
        if _tll_load_evicts "$1" "$_tlg_dir"; then
            _tlg_evicts=1
            _tlg_last=$(cat "$_tlg_stamp" 2>/dev/null || echo 0)
            case "$_tlg_last" in '' | *[!0-9]*) _tlg_last=0 ;; esac
            _tlg_wait=$((_tlg_last + _tlg_floor - $(date +%s)))
            [ "$_tlg_wait" -gt "$_tlg_floor" ] && _tlg_wait=$_tlg_floor  # a stamp from the future
            if [ "$_tlg_wait" -gt 0 ]; then
                echo "[inference] lemonade: note:lane:load-floor-wait:$1:$_tlg_wait" >&2
                sleep "$_tlg_wait"
            fi
        fi
        # 2950-sviz: the rc kept explicitly, so errexit never skips the stamp.
        _tlg_rc=0
        curl -fsS -m "$3" -X POST "http://${LEMONADE_HOST:-localhost}:$LEMONADE_PORT/api/v1/load" \
            -H 'content-type: application/json' -d "$2" </dev/null >/dev/null 2>&1 || _tlg_rc=$?
        # Stamped when the load ENDS, failed or not: a failed load churned the GPU too.
        [ "$_tlg_evicts" = 1 ] && date +%s > "$_tlg_stamp"
        exit "$_tlg_rc"
    ) 9>"$_tlg_dir/lock"
}

tillandsias_lemonade_cuda_residency() {
    _tlr_base="http://${LEMONADE_HOST:-localhost}:$LEMONADE_PORT/api/v1"
    printf '%s\n' "${TILLANDSIAS_LEMONADE_CUDA_RESIDENT-$(tillandsias_lemonade_cuda_resident_default)}" |
        while IFS='|' read -r _tlr_model _tlr_ctx _tlr_args; do
            [ -n "$_tlr_model" ] || continue
            # JSON-escape the args: they carry " (2917-tgbj).
            _tlr_jargs=$(_tll_send_args "$_tlr_args" | _tll_json_str)
            _tlr_body="{\"model_name\":\"$_tlr_model\",\"ctx_size\":$_tlr_ctx,\"llamacpp_args\":\"$_tlr_jargs\"}"
            if curl -fsS -m 30 -X POST "$_tlr_base/models/$_tlr_model/options" \
                -H 'content-type: application/json' -d "$_tlr_body" </dev/null >/dev/null 2>&1; then
                echo "[inference] lemonade: options saved for $_tlr_model (ctx $_tlr_ctx)" >&2
            else
                echo "[inference] lemonade: options for $_tlr_model not saved (not downloaded?)" >&2
                continue
            fi
            _tlr_mark=$(_tll_log_mark)
            if tillandsias_lemonade_gated_load "$_tlr_model" "{\"model_name\":\"$_tlr_model\"}" 600; then
                echo "[inference] lemonade: $_tlr_model resident" >&2
                tillandsias_lemonade_offload_note "$_tlr_model" "$_tlr_mark" "$_tlr_args"
            else
                echo "[inference] lemonade: $_tlr_model preload failed" >&2
            fi
        done
}

# ---------------------------------------------------------------------------
# PROFILE RE-APPLY WATCH (order 2941-5cc6, follow-up of 2935-w5e4 / #2531).
# Incident 2026-12-17 on macuahuitl (linux-cuda): a failed cold load made lemond
# "evict all models and retry"; the profile came back with the wrong ctx and
# without the embedder. The forge router only DETECTS that (note
# router:profile-drift): it never loads (FORGE-ROUTER-8, 2799-px3k). The host
# side owns load, so the re-apply lives here, beside the preload above.
#
# Every TILLANDSIAS_LANE_REAPPLY_INTERVAL_S (15 s) one GET /health is compared
# with the resident list. DRIFT is any of:
#   missing    a resident-list model that is downloaded but not loaded
#   wrong ctx  a resident-list model loaded at another ctx_size than its line
#   stray      a model NOT on the list, of TILLANDSIAS_LANE_STRAY_GB (8) GB or
#              more, or of unknown size: on a single-GPU host it holds the
#              VRAM the profile needs
# A model still loading/evicting means lemond is mid-change: the tick waits.
# RE-APPLY, in an order that never overflows VRAM: unload every stray, unload
# every wrong-ctx model, THEN load in resident-list order (embedder first, so
# the Local Experts recover fastest, then the classifier, then the primary),
# each with its saved options re-saved and sent with the /load at its ctx.
# Logged as note:lane:profile-reapplied:<models> (or reapply-failed).
# BOUNDS: at most TILLANDSIAS_LANE_REAPPLY_MAX (3) re-applies per 600 s, then
# note:lane:reapply-throttled once per window; after a failed re-apply the next
# waits BACKOFF_S * 2^(fails-1) (cap 600 s) plus a random jitter of 0..BACKOFF_S.
# OPERATOR STOPGAP: TILLANDSIAS_LANE_REAPPLY=0, or the file
# $LEMONADE_ROOT/config/manual-residency (live: `podman exec inference touch
# ...`), makes the tick do nothing at all, not even the health GET.
# TIERS: gpu-cuda only. The other tiers preload nothing (they pull only, and
# lemond loads the embedder on first use), so there is nothing to put back and
# nothing churns on an iGPU.
tillandsias_lemonade_reapply_disabled() {
    [ "${TILLANDSIAS_LANE_REAPPLY:-1}" = "0" ] && return 0
    [ -e "$LEMONADE_ROOT/config/manual-residency" ] && return 0
    return 1
}

# Print each object of the JSON array under "$2" in the JSON file $1, one per
# line. Strings are skipped while counting braces: the args carry {"..."}.
_tll_objects() {
    tr -d '\n\r' < "$1" | awk -v key="\"$2\"" '{
        i = index($0, key); if (!i) exit
        s = substr($0, i + length(key)); n = length(s); d = 0; q = 0; e = 0; o = ""
        for (j = 1; j <= n; j++) {
            c = substr(s, j, 1)
            if (d >= 2) o = o c
            if (q) { if (e) e = 0; else if (c == "\\") e = 1; else if (c == "\"") q = 0; continue }
            if (c == "\"") q = 1
            else if (c == "[" || c == "{") { d++; if (d == 2) o = c }
            else if (c == "]" || c == "}") { d--; if (d == 1) { print o; o = "" } else if (d == 0) exit }
        }
    }'
}
# The value of key $2 in the one-line JSON object $1 (its last occurrence; strings unquoted).
_tll_field() {
    printf '%s\n' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\).*/\1/p" | head -n 1
}

_tll_post() {  # $1 path, $2 body, $3 timeout
    curl -fsS -m "$3" -X POST "$_tll_base$1" -H 'content-type: application/json' \
        -d "$2" </dev/null >/dev/null 2>&1
}

# Echo "<model> <ctx> <status>" per loaded model into $1; non-zero if /health fails.
_tll_loaded() {
    curl -fsS -m 10 "$_tll_base/health" -o "$_tll_dir/health.json" </dev/null 2>/dev/null || return 1
    _tll_objects "$_tll_dir/health.json" all_models_loaded | while IFS= read -r _tll_o; do
        _tll_n=$(_tll_field "$_tll_o" model_name)
        [ -n "$_tll_n" ] || continue
        _tll_c=$(_tll_field "$_tll_o" ctx_size)
        _tll_s=$(_tll_field "$_tll_o" status)
        echo "$_tll_n ${_tll_c:-0} ${_tll_s:-ready}"
    done > "$1"
}

# FIT GUARD (order 2950-sviz; the rule of the router's cold-load guard, 2935-w5e4,
# coldLoadRefused in images/default/opencode-router.mjs: catalogue size in GB *
# 1024 * 1.1 against the free memory of the device the model is placed on; unknown
# size or unknown free memory beside a resident model does not fit). Added here:
# the KV cache at the line's ctx: MiB per 1k tokens of ctx at f16, from THE one
# table, kv_mib_per_1k_f16 in images/default/local-models-roles.json (order
# 2953-a6cq; sources in its _kv_mib_per_1k_f16_why), times the cache type of the
# line's args, the mean of its -ctk and -ctv halves: q8_0 17/32, q4_0 9/32, else
# f16 (1); the router's kvMib applies the same rule. That file is not in this
# container, so the table is rendered below as model|MiB lines (`default` for
# every other model); scripts/lua/test-kv-table-shared.lua holds it equal to the
# role map. As loaded on linux-cuda (q8_0): Qwen4 20.19, Qwen3-4B 76.5 MiB.
# Placement: a line with -ngl 0 is a CPU model (free RAM), else GPU (free VRAM).
# Free memory: lemond GET /system-info (the router's keys), else nvidia-smi for
# the GPU, /proc/meminfo MemAvailable for the CPU. With nothing resident a load
# evicts nothing, so it is sent. A model that does not fit is skipped and logged
# once per change as note:lane:reapply-wont-fit:<model>:<need>/<free> (MiB);
# a resident is never unloaded to make room. Also skipped when the loaded count
# would pass TILLANDSIAS_LEMONADE_MAX_LOADED (lemond would evict to make a slot).
TILLANDSIAS_LANE_KV_MIB_PER_1K_F16_DEFAULT='Qwen4-35B-A3B-GGUF|38
default|144'
# $1 model id, $2 its load args -> MiB of KV cache per 1k tokens of ctx.
_tll_kv_per_1k() {
    printf '%s\n' "${TILLANDSIAS_LANE_KV_MIB_PER_1K_F16-$TILLANDSIAS_LANE_KV_MIB_PER_1K_F16_DEFAULT}" \
        | awk -F'|' -v m="$1" -v a=" $2 " '
            function half(re,   t) {
                t = ""
                if (match(a, re)) { t = substr(a, RSTART, RLENGTH); sub(/^ +-[-a-z]+[ =]+/, "", t); sub(/ +$/, "", t) }
                return t == "q8_0" ? 17 / 32 : t == "q4_0" ? 9 / 32 : 1
            }
            $1 == m && b == "" { b = $2 }
            $1 == "default" { d = $2 }
            END {
                if (b == "") b = (d == "" ? 144 : d)
                k = half(" (-ctk|--cache-type-k)[ =]+[^ ]+ ")
                v = half(" (-ctv|--cache-type-v)[ =]+[^ ]+ ")
                printf "%.6g", b * (k + v) / 2
            }'
}
_tll_free_mib() {  # $1 gpu|cpu -> whole MiB free, or nothing when unknown
    _tlf_re='free_vram|vram_free|available_vram'
    [ "$1" = cpu ] && _tlf_re='free_ram|ram_free|available_ram|free_memory|available_memory'
    _tlf_v=""
    if curl -fsS -m 5 "$_tll_base/system-info" -o "$_tll_dir/system-info.json" </dev/null 2>/dev/null; then
        _tlf_v=$(tr -d '\n\r' < "$_tll_dir/system-info.json" \
            | grep -oiE "\"($_tlf_re)(_gb|_mb|_mib|_bytes)?\"[[:space:]]*:[[:space:]]*[0-9.]+" | head -n 1 \
            | awk -F: '{ k = tolower($1); v = $2 + 0
                if (k ~ /_mi?b"$/) m = v; else if (k ~ /_bytes"$/) m = v / 1048576; else m = v * 1024
                printf "%d", m }')
    fi
    if [ -z "$_tlf_v" ] && [ "$1" = gpu ]; then
        _tlf_v=$("${TILLANDSIAS_LANE_NVIDIA_SMI:-nvidia-smi}" --query-gpu=memory.free --format=csv,noheader,nounits 2>/dev/null \
            | head -n 1 | tr -dc '0-9')
    fi
    if [ -z "$_tlf_v" ] && [ "$1" = cpu ]; then
        _tlf_v=$(awk '$1 == "MemAvailable:" { printf "%d", $2 / 1024 }' "${TILLANDSIAS_LANE_MEMINFO:-/proc/meminfo}" 2>/dev/null)
    fi
    printf '%s' "$_tlf_v"
}
# THE FIT RULE (order 3020-2es6: factored out of the guard below so every caller,
# and the relay guard of 3012-zenj, uses one rule): $1 model, $2 catalogue size in
# GB, $3 ctx, $4 load args -> MiB the model needs (weights * 1.1 + KV at that ctx),
# or "unknown" when the size is unknown.
_tll_need_mib() {
    _tlnm_kv=$(_tll_kv_per_1k "$1" "$4")
    awk -v g="$2" -v c="${3:-0}" -v k="${_tlnm_kv:-144}" \
        'BEGIN { if (g == "" || g + 0 <= 0) { print "unknown"; exit } printf "%d", g * 1024 * 1.1 + c / 1024 * k }'
}
# $@ the missing models -> those that fit, in order, on stdout; notes on stderr.
_tll_fit_filter() {
    # The strays this tick unloads first do not count, and their VRAM is freed.
    _tlff_n=$(awk -v s=" $_tll_stray " 'index(s, " " $1 " ") == 0' "$_tll_dir/loaded" 2>/dev/null | wc -l | tr -d ' ')
    _tlff_freed=0
    for _tlff_s in $_tll_stray; do
        _tlff_freed=$(awk -v m="$_tlff_s" -v f="$_tlff_freed" '$1 == m && $2 + 0 > 0 { f += $2 * 1024 } END { printf "%d", f }' "$_tll_dir/catalog")
    done
    _tlff_gpu=""; _tlff_cpu=""; _tlff_gq=0; _tlff_cq=0; _tlff_out=""
    for _tlff_m in "$@"; do
        _tlff_line=$(awk -F'|' -v m="$_tlff_m" '$1 == m { print; exit }' "$_tll_dir/want")
        _tlff_ctx=$(printf '%s' "$_tlff_line" | cut -d'|' -f2)
        _tlff_args=$(printf '%s' "$_tlff_line" | cut -d'|' -f3-)
        _tlff_dev=gpu
        case " $_tlff_args " in *" -ngl 0 "* | *" --gpu-layers 0 "* | *" --n-gpu-layers 0 "*) _tlff_dev=cpu ;; esac
        _tlff_gb=$(awk -v m="$_tlff_m" '$1 == m { print $2; exit }' "$_tll_dir/catalog")
        _tlff_need=$(_tll_need_mib "$_tlff_m" "$_tlff_gb" "${_tlff_ctx:-0}" "$_tlff_args")
        _tlff_why=""
        if [ "$_tlff_n" -gt 0 ]; then
            if [ "$_tlff_n" -ge "${TILLANDSIAS_LEMONADE_MAX_LOADED:-3}" ]; then
                _tlff_why="slots"
            else
                if [ "$_tlff_dev" = gpu ]; then
                    if [ -z "$_tlff_gpu" ]; then
                        _tlff_gpu=$(_tll_free_mib gpu)
                        [ -n "$_tlff_gpu" ] && _tlff_gpu=$((_tlff_gpu + _tlff_freed))
                    fi
                    _tlff_free=$_tlff_gpu; _tlff_q=$_tlff_gq
                else
                    [ -n "$_tlff_cpu" ] || _tlff_cpu=$(_tll_free_mib cpu)
                    _tlff_free=$_tlff_cpu; _tlff_q=$_tlff_cq
                fi
                if [ "$_tlff_need" = unknown ] || [ -z "$_tlff_free" ] \
                    || [ $((_tlff_need + _tlff_q)) -gt "$_tlff_free" ]; then
                    _tlff_why="$_tlff_need/${_tlff_free:-unknown}"
                fi
            fi
        fi
        if [ -n "$_tlff_why" ]; then
            _tlff_said=$(cat "$_tll_dir/wont-fit.$_tlff_m" 2>/dev/null)
            if [ "$_tlff_said" != "$_tlff_dev:$_tlff_why" ]; then
                echo "[inference] lemonade: note:lane:reapply-wont-fit:$_tlff_m:$_tlff_why (MiB on the $_tlff_dev; a resident is never evicted to make room)" >&2
                printf '%s' "$_tlff_dev:$_tlff_why" > "$_tll_dir/wont-fit.$_tlff_m" 2>/dev/null || true
            fi
            continue
        fi
        rm -f "$_tll_dir/wont-fit.$_tlff_m" 2>/dev/null
        [ "$_tlff_need" = unknown ] && _tlff_need=0
        if [ "$_tlff_dev" = gpu ]; then _tlff_gq=$((_tlff_gq + _tlff_need)); else _tlff_cq=$((_tlff_cq + _tlff_need)); fi
        [ "$_tlff_n" -gt 0 ] && _tlff_n=$((_tlff_n + 1))
        _tlff_out="$_tlff_out $_tlff_m"
    done
    printf '%s' "$_tlff_out"
}

# ON-DEMAND LOAD OPTIONS (order 3020-2es6, part B of 3019-w9zn; agreed with doris
# under 3012-zenj, managed loads). A downloaded chat model outside the resident
# list loads ON DEMAND when a request names it, with lemond's global defaults
# (ctx 32768, -b 2048 -ub 2048, no -ngl): on lenovinha's 8 GB card that spilled a
# 14B and a 4B to RAM. Once, at preload (no timer), after the residency, for every
# such model this saves options that fill ONLY what is missing; a value someone
# saved is never changed or lowered:
#   ctx_size      max(32768, TILLANDSIAS_LEMONADE_CTX) when none is saved;
#   llamacpp_args "-b 2048 -ub 2048 -ngl 99" only when its need (_tll_need_mib at
#                 that ctx, f16 KV) plus headroom (max 1024 MiB, a tenth of free)
#                 fits the free VRAM measured now; otherwise none: with an unknown
#                 fit a guessed -ngl 99 that fails makes lemond evict EVERY model.
# Resident models (their param_sets) are not touched. On by default (operator,
# 2026-12-20); off with TILLANDSIAS_LANE_ONDEMAND_OPTIONS=0/off/false. Each decision is one note:lane line.
tillandsias_lemonade_ondemand_options() {
    # ON by default: the operator's decision on lenovinha, 2026-12-20 (flag row
    # 3021-z3t9 closed as decided). Off with 0/off/false.
    case "$(printf '%s' "${TILLANDSIAS_LANE_ONDEMAND_OPTIONS:-}" | tr 'A-Z' 'a-z')" in
        0 | off | false) return 0 ;;
    esac
    _tll_base="http://${LEMONADE_HOST:-localhost}:$LEMONADE_PORT/api/v1"
    _tll_dir="${TILLANDSIAS_LANE_REAPPLY_STATE:-/tmp/tillandsias-lane-reapply}"
    mkdir -p "$_tll_dir" 2>/dev/null || return 0
    curl -fsS -m 10 "$_tll_base/models" -o "$_tll_dir/ondemand-models.json" </dev/null 2>/dev/null || {
        echo "[inference] lemonade: note:lane:ondemand-options-skipped:models-unreadable" >&2; return 0; }
    # The resident list in force (2940-tey7's card-size choice when present).
    if command -v tillandsias_lemonade_cuda_resident_default >/dev/null 2>&1; then
        _tloo_list=$(tillandsias_lemonade_cuda_resident_default)
    else
        _tloo_list=$TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT
    fi
    _tloo_want=$(printf '%s\n' "${TILLANDSIAS_LEMONADE_CUDA_RESIDENT-$_tloo_list}" | cut -d'|' -f1)
    _tloo_floor=32768
    [ "${TILLANDSIAS_LEMONADE_CTX:-0}" -gt "$_tloo_floor" ] 2>/dev/null && _tloo_floor=$TILLANDSIAS_LEMONADE_CTX
    _tloo_free=$(_tll_free_mib gpu)
    _tll_objects "$_tll_dir/ondemand-models.json" data > "$_tll_dir/ondemand-objects"
    while IFS= read -r _tloo_o; do
        _tloo_m=$(_tll_field "$_tloo_o" id)
        [ -n "$_tloo_m" ] || continue
        [ "$(_tll_field "$_tloo_o" downloaded)" = true ] || continue
        case "$_tloo_o" in *'"embeddings"'* | *'"embedding"'* | *'"reranking"'* | *'"image"'* | *'"tts"'* | *'"transcription"'* | *'"audio"'*) continue ;; esac
        case "$_tloo_o" in *'"chat"'* | *'"tool-calling"'*) ;; *) continue ;; esac
        printf '%s\n' "$_tloo_want" | grep -qxF "$_tloo_m" && continue
        _tloo_ctx=$(_tll_field "$_tloo_o" ctx_size)
        _tloo_args=$(printf '%s\n' "$_tloo_o" | sed -n 's/.*"llamacpp_args"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
        if [ -n "$_tloo_ctx" ] && [ -n "$_tloo_args" ]; then
            echo "[inference] lemonade: note:lane:ondemand-options:$_tloo_m:kept (saved by someone else)" >&2
            continue
        fi
        _tloo_c=${_tloo_ctx:-$_tloo_floor}
        _tloo_a=$_tloo_args; _tloo_why=kept
        if [ -z "$_tloo_args" ]; then
            _tloo_need=$(_tll_need_mib "$_tloo_m" "$(_tll_field "$_tloo_o" size)" "$_tloo_c" "")
            if [ "$_tloo_need" = unknown ] || [ -z "$_tloo_free" ]; then
                _tloo_why="no-ngl:fit-unknown"
            elif [ $((_tloo_need + (_tloo_free / 10 > 1024 ? _tloo_free / 10 : 1024))) -le "$_tloo_free" ]; then
                _tloo_a="-b 2048 -ub 2048 -ngl 99"; _tloo_why="ngl99:$_tloo_need/$_tloo_free"
            else
                _tloo_why="no-ngl:$_tloo_need/$_tloo_free"
            fi
        fi
        _tloo_body="{\"model_name\":\"$_tloo_m\",\"ctx_size\":$_tloo_c"
        [ -n "$_tloo_a" ] && _tloo_body="$_tloo_body,\"llamacpp_args\":\"$(printf '%s' "$_tloo_a" | _tll_json_str)\""
        _tloo_body="$_tloo_body}"
        if _tll_post "/models/$_tloo_m/options" "$_tloo_body" 30; then
            echo "[inference] lemonade: note:lane:ondemand-options:$_tloo_m:ctx=$_tloo_c:$_tloo_why" >&2
        else
            echo "[inference] lemonade: note:lane:ondemand-options-not-saved:$_tloo_m" >&2
        fi
    done < "$_tll_dir/ondemand-objects"
    return 0
}

# One watch step. Returns 0 always; its outcome is the log line.
tillandsias_lemonade_reapply_tick() {
    tillandsias_lemonade_reapply_disabled && return 0
    _tll_base="http://${LEMONADE_HOST:-localhost}:$LEMONADE_PORT/api/v1"
    _tll_dir="${TILLANDSIAS_LANE_REAPPLY_STATE:-/tmp/tillandsias-lane-reapply}"
    mkdir -p "$_tll_dir" 2>/dev/null || return 0
    _tll_now=$(date +%s)
    _tll_next=$(cat "$_tll_dir/next" 2>/dev/null || echo 0)
    [ "$_tll_now" -lt "${_tll_next:-0}" ] && return 0
    printf '%s\n' "${TILLANDSIAS_LEMONADE_CUDA_RESIDENT-$(tillandsias_lemonade_cuda_resident_default)}" \
        | grep '|' > "$_tll_dir/want" || return 0
    _tll_loaded "$_tll_dir/loaded" || return 0
    # lemond is mid-change (loading, evicting): never fight it.
    awk '$3 == "loading" || $3 == "evicting" || $3 == "downsizing" { b = 1 } END { exit !b }' "$_tll_dir/loaded" && return 0
    _tll_missing=""; _tll_wrong=""; _tll_stray=""
    while IFS='|' read -r _tll_m _tll_ctx _tll_args; do
        _tll_have=$(awk -v m="$_tll_m" '$1 == m { print $2; exit }' "$_tll_dir/loaded")
        if [ -z "$_tll_have" ]; then _tll_missing="$_tll_missing $_tll_m"
        elif [ "$_tll_have" -gt 0 ] && [ "$_tll_have" != "$_tll_ctx" ]; then _tll_wrong="$_tll_wrong $_tll_m"
        fi
    done < "$_tll_dir/want"
    _tll_others=$(awk 'NR == FNR { split($0, f, "|"); w[f[1]] = 1; next } !($1 in w) { print $1 }' "$_tll_dir/want" "$_tll_dir/loaded")
    [ -z "$_tll_missing$_tll_wrong$_tll_others" ] && return 0
    # Only now the catalogue: sizes for the strays, and which missing models are
    # downloaded at all (one never pulled is not drift; the lane does not pull here).
    curl -fsS -m 10 "$_tll_base/models" -o "$_tll_dir/models.json" </dev/null 2>/dev/null || return 0
    _tll_objects "$_tll_dir/models.json" data | while IFS= read -r _tll_o; do
        echo "$(_tll_field "$_tll_o" id) $(_tll_field "$_tll_o" size)"
    done > "$_tll_dir/catalog"
    _tll_dl=""
    for _tll_m in $_tll_missing; do
        awk -v m="$_tll_m" '$1 == m { f = 1 } END { exit !f }' "$_tll_dir/catalog" && _tll_dl="$_tll_dl $_tll_m"
    done
    _tll_missing="$_tll_dl"
    for _tll_m in $_tll_others; do
        awk -v m="$_tll_m" -v g="${TILLANDSIAS_LANE_STRAY_GB:-8}" \
            '$1 == m { f = 1; if ($2 == "" || $2 + 0 >= g + 0) big = 1 } END { exit !(big || !f) }' "$_tll_dir/catalog" \
            && _tll_stray="$_tll_stray $_tll_m"
    done
    # 2950-sviz: never a load that does not fit (it made lemond evict ALL).
    _tll_missing=$(_tll_fit_filter $_tll_missing)
    [ -z "$_tll_missing$_tll_wrong$_tll_stray" ] && return 0
    echo "[inference] lemonade: note:lane:profile-drift missing=[${_tll_missing# }] wrong_ctx=[${_tll_wrong# }] stray=[${_tll_stray# }]" >&2
    # The cap: re-applies in the last 600 s.
    # 2950-sviz: window is created first. On the first drift it did not exist, awk
    # exited 2, and the entrypoint's inherited set -e killed the watch here.
    [ -f "$_tll_dir/window" ] || : > "$_tll_dir/window" 2>/dev/null || true
    awk -v t="$_tll_now" '$1 > t - 600' "$_tll_dir/window" > "$_tll_dir/window.new" 2>/dev/null || true
    mv "$_tll_dir/window.new" "$_tll_dir/window" 2>/dev/null || true
    if [ "$(wc -l < "$_tll_dir/window")" -ge "${TILLANDSIAS_LANE_REAPPLY_MAX:-3}" ]; then
        _tll_said=$(cat "$_tll_dir/throttle-said" 2>/dev/null || echo 0)
        if [ "$_tll_said" -le $((_tll_now - 600)) ]; then
            echo "[inference] lemonade: note:lane:reapply-throttled — ${TILLANDSIAS_LANE_REAPPLY_MAX:-3} re-applies in 10 min; residency left as is until the window clears" >&2
            echo "$_tll_now" > "$_tll_dir/throttle-said"
        fi
        return 0
    fi
    echo "$_tll_now" >> "$_tll_dir/window"
    # Free VRAM first: strays, then the wrong-ctx models.
    for _tll_m in $_tll_stray $_tll_wrong; do
        _tll_post /unload "{\"model_name\":\"$_tll_m\"}" 120 \
            || echo "[inference] lemonade: unload of $_tll_m failed" >&2
    done
    _tll_done=""; _tll_ok=1
    while IFS='|' read -r _tll_m _tll_ctx _tll_args; do
        case " $_tll_missing $_tll_wrong " in *" $_tll_m "*) ;; *) continue ;; esac
        _tll_jargs=$(_tll_send_args "$_tll_args" | _tll_json_str)
        _tll_body="{\"model_name\":\"$_tll_m\",\"ctx_size\":$_tll_ctx,\"llamacpp_args\":\"$_tll_jargs\"}"
        _tll_post "/models/$_tll_m/options" "$_tll_body" 30 || true
        _tll_mark=$(_tll_log_mark)
        if tillandsias_lemonade_gated_load "$_tll_m" "$_tll_body" 600; then
            _tll_done="$_tll_done,$_tll_m"
            tillandsias_lemonade_offload_note "$_tll_m" "$_tll_mark" "$_tll_args"
        else
            _tll_ok=0
            echo "[inference] lemonade: re-apply load of $_tll_m failed" >&2
        fi
    done < "$_tll_dir/want"
    if [ "$_tll_ok" = 1 ]; then
        echo 0 > "$_tll_dir/fails"; echo 0 > "$_tll_dir/next"
        echo "[inference] lemonade: note:lane:profile-reapplied:${_tll_done#,}" >&2
    else
        _tll_f=$(( $(cat "$_tll_dir/fails" 2>/dev/null || echo 0) + 1 ))
        echo "$_tll_f" > "$_tll_dir/fails"
        _tll_b=${TILLANDSIAS_LANE_REAPPLY_BACKOFF_S:-15}
        _tll_wait=$_tll_b; _tll_i=1
        while [ "$_tll_i" -lt "$_tll_f" ] && [ "$_tll_wait" -lt 600 ]; do _tll_wait=$((_tll_wait * 2)); _tll_i=$((_tll_i + 1)); done
        [ "$_tll_wait" -gt 600 ] && _tll_wait=600
        _tll_r=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
        _tll_wait=$((_tll_wait + ${_tll_r:-0} % (_tll_b + 1)))
        echo $((_tll_now + _tll_wait)) > "$_tll_dir/next"
        echo "[inference] lemonade: note:lane:reapply-failed:${_tll_done#,} fails=$_tll_f retry_in=${_tll_wait}s" >&2
    fi
    return 0
}

tillandsias_lemonade_reapply_watch() {
    [ "${TILLANDSIAS_INFERENCE_TIER:-}" = "gpu-cuda" ] || return 0
    if tillandsias_lemonade_reapply_disabled; then
        echo "[inference] lemonade: note:lane:reapply-disabled (TILLANDSIAS_LANE_REAPPLY=0 or config/manual-residency); checked again every tick" >&2
    fi
    # 2950-sviz: entrypoint.sh runs under set -e and this background job inherits
    # it; one failing command in a tick killed the watch silently on macuahuitl.
    # The loop runs in its own subshell with errexit off, so a tick's failure stays
    # in that tick, and an exit for any other reason is logged.
    (
        set +e
        trap 'echo "[inference] lemonade: note:lane:reapply-watch-exited:$?" >&2' EXIT
        while :; do
            sleep "${TILLANDSIAS_LANE_REAPPLY_INTERVAL_S:-15}"
            _tll_log_mark >/dev/null  # 2944-w9ms: keeps the teed lemond log under its cap
            tillandsias_lemonade_reapply_tick
            [ -n "${TILLANDSIAS_LANE_REAPPLY_TICKS:-}" ] && {  # test seam: stop after N ticks
                TILLANDSIAS_LANE_REAPPLY_TICKS=$((TILLANDSIAS_LANE_REAPPLY_TICKS - 1))
                [ "$TILLANDSIAS_LANE_REAPPLY_TICKS" -gt 0 ] || exit 0
            }
        done
    )
}
