#!/bin/sh
# @trace order:2555-xx2m, spec:inference-container
#
# lemonade-lane.sh — start Lemonade Server, the inference container's ONE
# supervised server (2719-psdf). Sourced by entrypoint.sh, which then supervises
# $LEMONADE_PID: supervise.sh waits on lemond and forwards SIGTERM to it and to
# every background job (the provisioner and the :11434 compatibility shim).
#
# ADDRESS. lemond listens on every interface OF THIS CONTAINER, which sits on the
# internal enclave network only and publishes no port. Forges reach it by name:
#     http://inference:13305/api/v1
# The host never reaches it over TCP; the tray uses `podman exec` (a socket
# channel).
#
# :11434, the address the ollama daemon used to own, stays answered: caddy
# reverse-proxies it to lemond's Ollama-compatible /api/* routes
# (tillandsias_ollama_compat_shim). caddy serves no model; it is the address.
#
# STATE lives in the model volume, so a container rebuild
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
# NO OPT-OUT of its own: lemond is the only server here. A host that wants no
# local inference sets TILLANDSIAS_NO_LOCAL_INFERENCE, and the launcher does not
# create this container at all.
#
# FAILURE is fatal: a lane that cannot install or start lemond logs one line with
# its reason= and returns non-zero, and entrypoint.sh exits so the next launch
# retries (the launcher's readiness wait reports DEGRADED meanwhile).

# ENGINE, pinned and verified at FIRST RUN (order 2589-lmfr), the same way the
# entrypoint used to install ollama: the image is microdnf-only at creation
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
LEMONADE_TOOLS="${LEMONADE_TOOLS:-${MODELS_DIR:-/home/ollama/.ollama/models/}.tools/lemonade/$LEMONADE_VERSION}"
LEMONADE_BIN="${LEMONADE_BIN:-$LEMONADE_TOOLS/lemond}"
LEMONADE_PORT="${LEMONADE_PORT:-13305}"
LEMONADE_ROOT="${LEMONADE_ROOT:-/home/ollama/.ollama/models/.lemonade}"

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
        "https://github.com/lemonade-sdk/lemonade/releases/download/v${LEMONADE_VERSION}/${_tli_name}.tar.gz"; then
        echo "[inference] lemonade: not started — download of $LEMONADE_VERSION failed reason=engine-download-failed" >&2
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

tillandsias_lemonade_lane() {
    if ! mkdir -p "$LEMONADE_ROOT/cache" "$LEMONADE_ROOT/config" "$LEMONADE_ROOT/hf" 2>/dev/null; then
        echo "[inference] lemonade: not started — cannot create $LEMONADE_ROOT in the model volume reason=models-volume-unwritable" >&2
        return 1
    fi
    # In the FOREGROUND (2719-psdf): with no other server in the container, a
    # first-run download delays readiness instead of racing it. Later starts
    # find the verified engine in the model volume and skip the fetch.
    tillandsias_lemonade_install || return 1
    tillandsias_lemonade_provision &
    echo "[inference] lemonade: starting — forges reach http://inference:${LEMONADE_PORT}/api/v1" >&2
    # The subshell execs lemond, so the PID supervise.sh waits on IS lemond.
    (
        HF_HOME="$LEMONADE_ROOT/hf" exec "$LEMONADE_BIN" \
            --host 0.0.0.0 --port "$LEMONADE_PORT" --no-broadcast --log-file disabled \
            "$LEMONADE_ROOT/cache" "$LEMONADE_ROOT/config"
    ) &
    LEMONADE_PID=$!
}

# :11434 (2719-psdf): the address the ollama daemon used to own, kept for every
# reader of it (forge discovery, embeddings, the launcher's readiness probe).
# caddy reverse-proxies it to lemond's Ollama-compatible /api/* routes; it holds
# no model and makes no decision. A shim that cannot start is logged, not fatal:
# Lemonade's own API on :13305 is unaffected.
LEMONADE_COMPAT_SHIM="${LEMONADE_COMPAT_SHIM:-/usr/local/share/tillandsias/lemonade-ollama.Caddyfile}"
tillandsias_ollama_compat_shim() {
    if ! command -v caddy >/dev/null 2>&1 || [ ! -r "$LEMONADE_COMPAT_SHIM" ]; then
        echo "[inference] lemonade: :11434 shim not started — caddy or $LEMONADE_COMPAT_SHIM missing reason=shim-missing (Lemonade still answers :${LEMONADE_PORT})" >&2
        return 0
    fi
    LEMONADE_PORT="$LEMONADE_PORT" caddy run --adapter caddyfile --config "$LEMONADE_COMPAT_SHIM" &
    echo "[inference] lemonade: :11434 answers through lemond's Ollama-compatible routes" >&2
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
# the background: a slow or failed download never delays lemond or the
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
        "llamacpp.backend=$_tlp_backend" "llamacpp.args=-b 2048 -ub 2048" \
        broadcast=false auto_check_model_updates=false \
        "max_loaded_models=${TILLANDSIAS_LEMONADE_MAX_LOADED:-3}" \
        "ctx_size=${TILLANDSIAS_LEMONADE_CTX:-32768}" >/dev/null 2>&1 \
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
#       ctx_size, so a single OpenCode turn still gets the whole 65536 window
#       and concurrent forge agents stop queueing behind each other.
#   Qwen3-4B-Instruct   ctx 65536, -ub 512, q8 KV   149 tok/s single stream,
#       341 tok/s aggregate at 4 streams (TTFT 0.20 s / 0.35 s)
#   Qwen4-35B-A3B       ctx 65536, --n-cpu-moe 36   29.8 / 11.3 tok/s per
#       stream, 22.2 / 34.7 tok/s aggregate; 36 keeps more experts on the
#       card than 99 (all in RAM) while still fitting beside the other two
#   Qwen3-Embedding-4B  ctx 8192, -ub 2048          no gain from -np (GPU-bound,
#       ~26 texts/s); --parallel 4 kept for uniform concurrency
#   total 23.4 GB of 24.5 GB VRAM with all three resident.
# Each line: <model>|<ctx_size>|<llamacpp_args>. TILLANDSIAS_LEMONADE_CUDA_RESIDENT
# replaces the list ("" = save and load nothing). Fail-soft per model.
TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT='Qwen3-Embedding-4B-GGUF|8192|-b 2048 -ub 2048 --parallel 4 --kv-unified
Qwen3-4B-Instruct-2507-GGUF|65536|-b 2048 -ub 512 -fa on -ctk q8_0 -ctv q8_0 --parallel 4 --kv-unified
Qwen4-35B-A3B-GGUF|65536|-b 2048 -ub 512 --n-cpu-moe 36 -fa on -ctk q8_0 -ctv q8_0 --spec-type draft-mtp --parallel 4 --kv-unified'
tillandsias_lemonade_cuda_residency() {
    _tlr_base="http://127.0.0.1:$LEMONADE_PORT/api/v1"
    printf '%s\n' "${TILLANDSIAS_LEMONADE_CUDA_RESIDENT-$TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT}" |
        while IFS='|' read -r _tlr_model _tlr_ctx _tlr_args; do
            [ -n "$_tlr_model" ] || continue
            _tlr_body="{\"model_name\":\"$_tlr_model\",\"ctx_size\":$_tlr_ctx,\"llamacpp_args\":\"$_tlr_args\"}"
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
