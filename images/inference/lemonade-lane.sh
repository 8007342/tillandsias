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
    if [ "${TILLANDSIAS_INFERENCE_TIER:-}" = "gpu-cuda" ] || [ -e /dev/nvidia0 ]; then
        echo cuda; return 0
    fi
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
    [ "${TILLANDSIAS_INFERENCE_TIER:-}" = "gpu-cuda" ] && tillandsias_lemonade_cuda_residency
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
# Read with a quoted heredoc: the args carry ' and " for lemond's own parser.
TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT=$(cat <<'RESIDENT'
Qwen3-Embedding-4B-GGUF|8192|-b 2048 -ub 2048 --parallel 4 --kv-unified
Qwen3-4B-Instruct-2507-GGUF|32768|-b 2048 -ub 512 -fa on -ctk q8_0 -ctv q8_0 --parallel 4 --kv-unified
Qwen4-35B-A3B-GGUF|262144|-b 2048 -ub 512 --n-cpu-moe 36 -fa on -ctk q8_0 -ctv q8_0 --spec-type draft-mtp --parallel 4 --kv-unified --kv-unified-per-slot 131072 --ctx-checkpoints 32 --cache-ram 8192 --chat-template-kwargs '{"preserve_thinking":true}' --reasoning-budget 4096 --reasoning-budget-message "Budget exhausted; answer now from the reasoning so far."
RESIDENT
)
tillandsias_lemonade_cuda_residency() {
    _tlr_base="http://127.0.0.1:$LEMONADE_PORT/api/v1"
    printf '%s\n' "${TILLANDSIAS_LEMONADE_CUDA_RESIDENT-$TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT}" |
        while IFS='|' read -r _tlr_model _tlr_ctx _tlr_args; do
            [ -n "$_tlr_model" ] || continue
            # JSON-escape the args: they carry " (2917-tgbj).
            _tlr_jargs=$(printf '%s' "$_tlr_args" | sed -e 's/[\\]/&&/g' -e 's/"/\\"/g')
            _tlr_body="{\"model_name\":\"$_tlr_model\",\"ctx_size\":$_tlr_ctx,\"llamacpp_args\":\"$_tlr_jargs\"}"
            if curl -fsS -m 30 -X POST "$_tlr_base/models/$_tlr_model/options" \
                -H 'content-type: application/json' -d "$_tlr_body" </dev/null >/dev/null 2>&1; then
                echo "[inference] lemonade: options saved for $_tlr_model (ctx $_tlr_ctx)" >&2
            else
                echo "[inference] lemonade: options for $_tlr_model not saved (not downloaded?)" >&2
                continue
            fi
            if curl -fsS -m 600 -X POST "$_tlr_base/load" -H 'content-type: application/json' \
                -d "{\"model_name\":\"$_tlr_model\"}" </dev/null >/dev/null 2>&1; then
                echo "[inference] lemonade: $_tlr_model resident" >&2
            else
                echo "[inference] lemonade: $_tlr_model preload failed" >&2
            fi
        done
}
