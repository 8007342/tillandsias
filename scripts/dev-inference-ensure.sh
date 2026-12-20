#!/usr/bin/env bash
# @trace spec:inference-container, spec:methodology-accountability
# freshness: auditor=linux-yoga-claude-20260816t185912z date=2026-08-16 verdict=refreshed scope=exercised live twice this cycle on Silverblue (cycle-preflight cold start -> tillandsias-dev-inference healthy with qwen2.5:0.5b + nomic-embed-text; reuse-if-running path on the post-ff re-run); lib-dev-env.sh caller wiring verified (dev/runtime split, verdict file, lock retake); still meaningful, sound, and complete for the 718-nkm2 contract
#
# Order 718-nkm2. Make local inference available to the DEVELOPMENT host's
# expert system, idempotently, so a cycle can call this at start and never think
# about it again.
#
# THIS IS NOT THE END-USER RUNTIME. The in-VM `tillandsias` distro, its podman
# enclave and its `tillandsias-inference` container are the product; they are
# fully wired, ephemeral and none of this touches them. This is the separate
# question of how the AGENT running on bare metal reaches an inference endpoint
# for its own expert system.
#
# WHY IN THE BUILD DISTRO AND NOT ON WINDOWS
#
# The MCP expert servers already run inside WSL2: `.mcp.json` launches
# `bash images/default/config-overlay/mcp/*.sh` and the bash that answers is
# WSL's — every envelope this host receives carries a `/mnt/c/...` citation_root
# and `target/release/tillandsias-plan` is an ELF. So the endpoint has to be
# reachable FROM THE DISTRO, and this WSL install is in `nat` mode:
#
#   * ollama on Windows  -> the distro must use the host GATEWAY ip, which moves
#     across reboots; and `semantic_expert.rs` parses the endpoint as a literal
#     SocketAddr, so a hostname cannot paper over it. It would work until the
#     next reboot and then silently return None.
#   * ollama in the distro -> 127.0.0.1:11434 on the servers' own loopback.
#     Nothing to discover, nothing to break on reboot.
#
# Native rather than containerized because this distro has no podman and no
# systemd, and images/inference/entrypoint.sh self-installs ollama anyway — a
# container here would add a runtime to gain isolation a dev dependency does not
# need.
#
# IDEMPOTENT AND EPHEMERAL, in that order. Every step asks before it acts, and
# the whole thing is safe to destroy: `rm -rf ~/.local/share/tillandsias-dev-inference`
# plus a kill, and the next run rebuilds it. Nothing here is precious.
#
# GRAMMAR (exactly one line on stdout)
#   ok:dev-inference-ready:<generate-model>:<embed-model>:lane=<bare-metal|container>
#   ok:dev-inference-started:<generate-model>:<embed-model>:lane=<bare-metal|container>
#                                        the lane that SERVED (1249-xngp)
#   blocked:no-engine:macos-native       macOS: no host-native engine answers
#   blocked:no-network                   cannot fetch the runtime or a model
#   blocked:install-failed:<detail>   e.g. runtime-download, pull-<model>, no-zstd
#   blocked:not-ready-after:<seconds>s
#   blocked:image-missing:build-inference   linux lane: no tillandsias-inference
#                                           image — run scripts/build-image.sh inference
#   blocked:container-start-failed:<cause> log=<path>
#                                        linux lane: podman refused the container;
#                                        <cause> is podman's last error line from
#                                        THIS attempt (1248-j6vd)
#   skip:unsupported-host                no lane was reasoned about for this host
#   skip:no-local-inference              operator kill switch (620-ca7g)
#
# --probe-fallback (1249-xngp): the container fallback's own health, on the
# next port, without touching the serving endpoint:
#   ok:fallback-healthy:container:port=<n>
#   blocked:fallback:(image-missing:build-inference|container-start-failed:<cause> log=<path>|not-ready-after:<s>s)
#   skip:no-container-fallback:<lane>    wsl-native / macos-native have none
#
# Exit 0 on ok/skip, 1 on blocked.
#
# LANES (2026-08-15, extends order 718-nkm2 to the Linux development host):
#   wsl-native       — the original 718-nkm2 design: no podman/systemd in the
#                      build distro, so ollama runs native on loopback.
#   linux-container  — bare-metal Linux WITH podman (the immutable Fedora
#                      hosts): the already-built tillandsias-inference image
#                      runs as the SEPARATE container `tillandsias-dev-inference`
#                      publishing loopback ${ENDPOINT_PORT} — separate name so
#                      the forge enclave's own `tillandsias-inference` lifecycle
#                      (--replace, no host publish, enclave DNS) never fights
#                      it; same model cache so multi-GB weights are shared.
#                      Idempotent: reuse-if-running, start-if-stopped,
#                      launch-if-missing, never duplicate.

set -uo pipefail

# 1247-amcu: every refusal says why it refused and what would clear it, on
# stderr, so the verdict token on stdout stays what callers parse.
_afford() { printf '  why: %s\n  remedy: %s\n' "$1" "$2" >&2; }


# ORDER 799-tb7q — resolve `jq` through the shared host-preferred /
# toolbox-fallback dispatch instead of assuming the host has it.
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
    JQ="$(resolve_tool jq || printf 'jq')"
else
    JQ="jq"   # lib unavailable: preserve the previous behaviour exactly
fi

ENDPOINT_HOST="127.0.0.1"
ENDPOINT_PORT="${TILLANDSIAS_DEV_INFERENCE_PORT:-11434}"
ENDPOINT="http://${ENDPOINT_HOST}:${ENDPOINT_PORT}"
# Same generation model the forge defaults to, so a dev answer and a runtime
# answer are not quietly produced by different weights.
GEN_MODEL="${TILLANDSIAS_INFERENCE_MODEL:-qwen2.5:0.5b}"
EMBED_MODEL="${TILLANDSIAS_EMBED_MODEL:-nomic-embed-text}"
STATE_DIR="${TILLANDSIAS_DEV_INFERENCE_HOME:-$HOME/.local/share/tillandsias-dev-inference}"
BIN="$STATE_DIR/bin/ollama"
LOG="$STATE_DIR/serve.log"
READY_BUDGET_SECS="${TILLANDSIAS_DEV_INFERENCE_READY_SECS:-90}"
DEV_CONTAINER="tillandsias-dev-inference"
# ORDER 967-6ax6. The lane that CREATES the container names it, so the accel
# proof rungs (793-zumy) stop guessing. `probe_container_render_nodes()` used
# to hardcode `tillandsias-inference` — the PRODUCT runtime's name — and a dev
# host running only this lane therefore reported `accel_proof=-` while its
# devices were passed and its endpoint answered from inside the container.
# MEASURED on yoga 2026-09-02: /dev/kfd and /dev/dri present inside
# tillandsias-dev-inference, /api/ps answering, rung stuck at `-`.
#
# Exported rather than kept as a second name on the Rust side, because a list
# the binary keeps in sync with this script IS the drift. The consumer honours
# an explicit name on existence alone, the same rule plan-binary-probe.sh
# applies to TILLANDSIAS_PLAN_BIN.
export TILLANDSIAS_INFERENCE_CONTAINER="${TILLANDSIAS_INFERENCE_CONTAINER:-$DEV_CONTAINER}"

# Operator kill switch (620-ca7g): any value except "0" disables local
# inference, loudly, on every lane.
if [ -n "${TILLANDSIAS_NO_LOCAL_INFERENCE:-}" ] && [ "${TILLANDSIAS_NO_LOCAL_INFERENCE}" != "0" ]; then
    echo "skip:no-local-inference"
    exit 0
fi

# Lane selection. Refuse to install into a host no lane was reasoned about —
# the whole design rests on "the expert servers and this endpoint share a
# loopback".
if [ -n "${TILLANDSIAS_DEV_INFERENCE_LANE_OVERRIDE:-}" ]; then
    # TEST SEAM (1249-xngp): scripts/lua/test-dev-inference-lane.lua pins each
    # lane's verdict on any host. Never set outside that fixture.
    LANE="$TILLANDSIAS_DEV_INFERENCE_LANE_OVERRIDE"
elif grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
    LANE="wsl-native"
elif [ "$(uname -s 2>/dev/null)" = "Linux" ] && command -v podman >/dev/null 2>&1; then
    LANE="linux-container"
elif [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
    # ORDER 1249-xngp: on a macOS development host the bare-metal lane is a
    # host-native ollama (the operator's own install). This script does not
    # install one there; it reports whether one serves.
    LANE="macos-native"
else
    echo "skip:unsupported-host"
    exit 0
fi

# ORDER 1249-xngp. OPERATOR RULING 2026-09-18: prefer a BARE-METAL engine where
# one exists; the throwaway container is the FALLBACK, with its measured
# overhead. Because both are valid, every ok: verdict NAMES the lane that
# served (`:lane=bare-metal` or `:lane=container`). Before this, a host-native
# ollama answering the port read exactly like a healthy container, so
# macuahuitl's container lane was dead from 2026-08-17 (1248-j6vd) and nothing
# said so. The overhead the ruling accepts, measured on macuahuitl (A5000,
# qwen2.5:0.5b, scripts/bench-accel-lane.sh): warm decode ~10%, COLD start 19x,
# embedding 2.6x every rep. A baseline, not a fleet constant: re-measure per
# host class.
#
# Which lane serves an answering endpoint: on linux-container, the container
# when tillandsias-dev-inference is running, otherwise something host-native
# holds the port. On wsl-native and macos-native, always bare metal.
serving_lane() {
    if [ "$LANE" = "linux-container" ] \
        && [ "$(podman inspect -f '{{.State.Status}}' "$DEV_CONTAINER" 2>/dev/null)" = "running" ]; then
        echo "container"
    else
        echo "bare-metal"
    fi
}

api_up() { curl -fsS --max-time 2 "$ENDPOINT/api/version" >/dev/null 2>&1; }

have_model() { # <model>
    curl -fsS --max-time 5 "$ENDPOINT/api/tags" 2>/dev/null \
        | "$JQ" -e --arg m "$1" '.models[]?.name | select(. == $m or startswith($m + ":"))' \
            >/dev/null 2>&1
}

pull_model() { # <model> — native binary when present, else the serve API.
    # The API path covers the linux-container lane (the ollama binary lives
    # inside the container); /api/pull streams progress JSON, which the log
    # absorbs. Bounded: a model pull is minutes, never unbounded.
    if [ -x "$BIN" ]; then
        "$BIN" pull "$1" >>"$LOG" 2>&1
    else
        curl -fsS --max-time 1800 -X POST "$ENDPOINT/api/pull" \
            -d "$("$JQ" -cn --arg m "$1" '{name: $m}')" >>"$LOG" 2>&1
    fi
}

# ── linux-container lane ────────────────────────────────────────────────────
# Idempotent by construction: reuse-if-running, start-if-stopped,
# launch-if-missing, never duplicate (`podman container exists` gates the run).
# Returns 0 ensured, 1 podman refused, 2 no image built.
ensure_container() {
    if podman container exists "$DEV_CONTAINER" 2>/dev/null; then
        _ec_state="$(podman inspect -f '{{.State.Status}}' "$DEV_CONTAINER" 2>/dev/null || echo unknown)"
        if [ "$_ec_state" != "running" ]; then
            podman start "$DEV_CONTAINER" >>"$LOG" 2>&1 || return 1
        fi
        return 0
    fi
    # Newest VERSIONED local build only — never a mutable :latest reference
    # (container-base policy; build-image.sh always version-tags, so the
    # versioned glob is the complete candidate set).
    _ec_img="$(podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
        | grep '^localhost/tillandsias-inference:v' | sort -V | tail -1 || true)"
    [ -n "$_ec_img" ] || return 2
    # Same hardening and the SAME model cache as the runtime container
    # (build_inference_run_args), minus the enclave network and proxy — this
    # endpoint is for the agent on this machine, bound to loopback only.
    _ec_cache="$HOME/.cache/tillandsias/models"
    mkdir -p "$_ec_cache" 2>/dev/null || true

    # ACCELERATOR TIER (orders 406/408). The DEV endpoint used to launch with no
    # devices and no tier, so it ran CPU-only on every host — including the one
    # with a 24 GiB RTX A5000, whose `spec_answer` synthesis therefore degraded
    # to the retrieval-only floor for want of two arguments.
    #
    # ASK THE PRODUCT rather than re-deriving. `effective_inference_tier()`
    # already resolves the tier AND downgrades gpu-cuda -> cpu when no CDI spec
    # exists, and the runtime container path is already wired and unit-tested
    # against it (order 433). A second detection here would be a second thing to
    # drift — the mistake 704-zcgi centralised the podman probe to stop making.
    # The probe is cached (capabilities.json), so this is cheap.
    #
    # Absent binary, unreadable answer, or any surprise => cpu. A dev endpoint
    # that is merely slow beats one that fails to start.
    bash "$(dirname "${BASH_SOURCE[0]}")/nvidia-cdi-ensure.sh" >>"$LOG" 2>&1 || true
    _ec_tier="cpu"
    if command -v tillandsias >/dev/null 2>&1; then
        _ec_probe="$(tillandsias --capabilities 2>/dev/null \
            | grep -m1 -o '"legacy_tier"[[:space:]]*:[[:space:]]*"[^"]*"' \
            | sed 's/.*"\([^"]*\)"$/\1/')"
        [ -n "$_ec_probe" ] && _ec_tier="$_ec_probe"
    fi
    _ec_accel=""
    if [ "$_ec_tier" = "gpu-cuda" ]; then
        _ec_accel="--device=nvidia.com/gpu=all"
    elif [ "$_ec_tier" = "gpu-rocm" ]; then
        # ORDER 937-68n4 / the gpu-rocm half of the very bug the comment above
        # describes. That fix was written for CUDA and never extended, so the
        # fleet's gpu-rocm host spent three orders running CPU-only while this
        # script passed TILLANDSIAS_INFERENCE_TIER=gpu-rocm INTO the container.
        # The label announced an accelerator the container was never given —
        # and the label is why nobody noticed, because a tier that names the
        # wiring reads as evidence that the wiring happened.
        #
        # ROCm has no CDI spec to name, so the devices are passed directly:
        # /dev/kfd is the compute interface and /dev/dri carries the render
        # node. Both are needed; /dev/kfd alone enumerates no agent.
        _ec_accel="--device=/dev/kfd --device=/dev/dri"
    fi

    # ORDER 917-zkge — A WORKING LANE REFUSED BY POLICY.
    #
    # ollama ENUMERATES an integrated GPU and then discards it by default:
    #   "dropping integrated GPU; to enable, set OLLAMA_IGPU_ENABLE=1"
    #   id=0 library=Vulkan name=Vulkan0 description="AMD Radeon 840M Graphics"
    # That line is DEBUG level, so on a host whose ONLY GPU is integrated the
    # observable result is a silent fall back to CPU while every other signal
    # says the lane is configured: devices passed, ICD present, backend
    # installed, manifest recording core+vulkan.
    #
    # Reasonable default for a machine with a discrete card beside the iGPU;
    # wrong for this whole hardware class, where integrated IS the GPU. Set for
    # the AMD lanes only, so a discrete-GPU host keeps ollama's own preference.
    #
    # MEASURED on yoga (gfx1152 / RADV KRACKAN1), all fully placed, CPU baselines
    # taken on the same host with size_vram=0 verified as the control:
    #
    #   model         GPU decode      CPU decode      ratio
    #   qwen2.5:0.5b  86.4 tok/s      115.6 tok/s     0.75x  <- GPU is SLOWER
    #   llama3.2:3b   32.6 tok/s       25.2 tok/s     1.30x
    #   qwen2.5:7b    12.9 tok/s       12.2 tok/s     1.06x
    #
    # NOT a monotonic win — an inverted U with the benefit peaking mid-size:
    #   * 0.5b LOSES on the GPU. The model is small enough that dispatch and
    #     synchronisation overhead exceeds what the iGPU's parallelism buys, and
    #     12 CPU threads on a model this size are simply faster.
    #   * 3b is the sweet spot: big enough to amortise dispatch, small enough that
    #     compute still dominates.
    #   * 7b is bandwidth-bound. An iGPU shares the system memory bus, so the
    #     constraint that binds is identical on both lanes and the GPU cannot fix
    #     it (prefill DOES improve, 93 vs 52 tok/s — that part is compute-bound).
    #
    # TTFT (yoga, 0.5b, warm, wall clock to the first STREAMED token, 3 reps):
    #   GPU 33-34 ms   CPU 26-27 ms   -> 1.26x WORSE on the accelerated lane.
    # Direction agrees with yolanda's Windows pair (0.562s vs 0.108s), the
    # MAGNITUDE does not: 1.26x here against 5.2x there. Kept as two separate
    # numbers rather than averaged — an average of 1.26x and 5.2x would describe
    # no machine that exists and would read as more authoritative than either
    # measurement.
    #
    # AND THEY ARE NOT TWO POINTS ON ONE AXIS. This 1.26x is GPU-vs-CPU. Theirs is
    # HYBRID(NPU+iGPU)-vs-CPU, which varies the device count AND their kinds AND
    # the dispatch path at once. So the 5.2x is a HYBRID-DISPATCH cost measured on
    # one stack, not a property of accelerated lanes: a reader on a discrete-GPU
    # host should expect something nearer 1.26x. yolanda tried to isolate the
    # handoff cost with a GPU-only path and reported it untestable there — the
    # ryzenai-llm recipe ships CPU/NPU/Hybrid checkpoints and no GPU-only variant,
    # so the device count can vary 1->2 but not WHICH single device.
    #
    # CONSEQUENCE FOR THE DEFAULT MODEL, which is the operator-facing part: the
    # fleet default is qwen2.5:0.5b, and on this hardware class that model is
    # FASTER on the CPU. Enabling this lane is a regression for the default and a
    # win only from roughly 3b up. The flag is still set because the lane must
    # exist and be measurable, but a tier that routes 0.5b to the GPU here is
    # choosing the slower path.
    _ec_igpu=""
    case "$_ec_tier" in
        gpu-rocm|gpu-vulkan) _ec_igpu="--env=OLLAMA_IGPU_ENABLE=1" ;;
    esac

    # shellcheck disable=SC2086 # _ec_accel is one optional flag or empty
    podman run --detach --name "$DEV_CONTAINER" \
        --publish "${ENDPOINT_HOST}:${ENDPOINT_PORT}:11434" \
        --cap-drop=ALL --security-opt=no-new-privileges --security-opt=label=disable \
        --userns=keep-id --pids-limit=1024 \
        $_ec_accel \
        --env OLLAMA_DEBUG=1 \
        $_ec_igpu \
        --env TILLANDSIAS_INFERENCE_TIER="$_ec_tier" \
        --env OLLAMA_KEEP_ALIVE="${TILLANDSIAS_DEV_INFERENCE_KEEP_ALIVE:-30m}" \
        -v "$_ec_cache:/home/ollama/.ollama/models:rw" \
        "$_ec_img" >>"$LOG" 2>&1 && return 0

    # The accelerated launch failed. Retry on CPU rather than leave the host
    # without an endpoint, and say so — a silent downgrade here would recreate
    # exactly the condition this change exists to remove.
    if [ -n "$_ec_accel" ]; then
        echo "degraded:dev-inference:accel-launch-failed:retrying-cpu" >>"$LOG"
        podman rm -f "$DEV_CONTAINER" >>"$LOG" 2>&1 || true
        podman run --detach --name "$DEV_CONTAINER" \
            --publish "${ENDPOINT_HOST}:${ENDPOINT_PORT}:11434" \
            --cap-drop=ALL --security-opt=no-new-privileges --security-opt=label=disable \
            --userns=keep-id --pids-limit=1024 \
            --env OLLAMA_DEBUG=1 \
            --env TILLANDSIAS_INFERENCE_TIER=cpu \
            --env OLLAMA_KEEP_ALIVE="${TILLANDSIAS_DEV_INFERENCE_KEEP_ALIVE:-30m}" \
            -v "$_ec_cache:/home/ollama/.ollama/models:rw" \
            "$_ec_img" >>"$LOG" 2>&1 || return 1
        return 0
    fi
    return 1
}

install_runtime() {
    mkdir -p "$STATE_DIR/bin" "$STATE_DIR/models" || return 1
    local arch base
    case "$(uname -m)" in
        x86_64) arch=amd64 ;;
        aarch64 | arm64) arch=arm64 ;;
        *) echo "unsupported arch $(uname -m)" >&2; return 1 ;;
    esac
    base="https://ollama.com/download/ollama-linux-${arch}"

    # Current releases ship .tar.zst; .tgz is the legacy fallback and 404s on
    # anything recent — which is exactly what the first version of this script
    # hit. Mirror the vendor's own probe order rather than pinning a shape that
    # silently ages out.
    #
    # We deliberately do NOT pipe their install.sh to a shell: it wants systemd,
    # sudo and /usr/local. This distro has no systemd, and a dev dependency has
    # no business owning a root-scoped install. Same bits, our lifecycle.
    if curl --fail --silent --head --location --max-time 30 "${base}.tar.zst" >/dev/null 2>&1; then
        command -v zstd >/dev/null 2>&1 || { echo "zstd missing" >&2; return 1; }
        curl --fail --silent --show-error --location --max-time 900 "${base}.tar.zst"             | zstd -d | tar -xf - -C "$STATE_DIR" || return 1
    else
        curl --fail --silent --show-error --location --max-time 900 "${base}.tgz"             | tar -xzf - -C "$STATE_DIR" || return 1
    fi
    [ -x "$STATE_DIR/bin/ollama" ] || return 1
    return 0
}

start_serve() {
    mkdir -p "$STATE_DIR/models"
    # OLLAMA_HOST binds loopback ONLY. This endpoint is for the agent on this
    # machine; it is not a service and must not look like one.
    OLLAMA_HOST="${ENDPOINT_HOST}:${ENDPOINT_PORT}" \
    OLLAMA_MODELS="$STATE_DIR/models" \
    OLLAMA_KEEP_ALIVE="${TILLANDSIAS_DEV_INFERENCE_KEEP_ALIVE:-30m}" \
        nohup "$BIN" serve >>"$LOG" 2>&1 &
    disown 2>/dev/null || true
}

wait_ready() {
    local waited=0
    while [ "$waited" -lt "$READY_BUDGET_SECS" ]; do
        api_up && return 0
        sleep 2
        waited=$((waited + 2))
    done
    return 1
}

# ORDER 1249-xngp criterion 2: the FALLBACK's health, answerable without killing
# the preferred engine by hand (which is how 1248-j6vd was finally found). A
# throwaway container under its own name on the next port, brought up, asked
# /api/version, and removed. It never touches the serving endpoint.
if [ "${1:-}" = "--probe-fallback" ]; then
    if [ "$LANE" != "linux-container" ]; then
        echo "skip:no-container-fallback:$LANE"
        exit 0
    fi
    DEV_CONTAINER="tillandsias-dev-inference-probe"
    # The accelerator probe (`tillandsias --capabilities`, 967-6ax6) looks
    # inside the container this names: the PROBE container, never the serving
    # one (the Linux gate caught the probe exec-ing into the serving engine).
    export TILLANDSIAS_INFERENCE_CONTAINER="$DEV_CONTAINER"
    ENDPOINT_PORT=$((ENDPOINT_PORT + 1))
    ENDPOINT="http://${ENDPOINT_HOST}:${ENDPOINT_PORT}"
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    podman rm -f "$DEV_CONTAINER" >>"$LOG" 2>&1 || true
    _log_mark="$(wc -c <"$LOG" 2>/dev/null | tr -d ' ')"
    ensure_container
    _pf_rc=$?
    _pf_afford() { printf '  why: %s\n  remedy: %s\n' "$1" "$2" >&2; }
    if [ "$_pf_rc" -eq 2 ]; then
        _pf_afford "the container fallback has no tillandsias-inference image on this host, so a host without a bare-metal engine would have no inference" \
            "build it with scripts/build-image.sh inference, then re-run --probe-fallback"
        # affordance-ok: the why and remedy printed just above carry this verdict's affordance
        echo "blocked:fallback:image-missing:build-inference"
        exit 1
    elif [ "$_pf_rc" -ne 0 ]; then
        _cause="$(tail -c +"$(( ${_log_mark:-0} + 1 ))" "$LOG" 2>/dev/null \
            | grep -iE 'error|denied|no such|not found|failed' | tail -n 1 \
            | tr -d '\r' | tr '\t' ' ' | cut -c1-240)"
        podman rm -f "$DEV_CONTAINER" >>"$LOG" 2>&1 || true
        _pf_afford "podman refused to start the fallback container (the 1248-j6vd shape: invisible while a bare-metal engine serves)" \
            "fix the cause named in the verdict (full podman output in $LOG), then re-run --probe-fallback"
        # affordance-ok: the why and remedy printed just above carry this verdict's affordance
        echo "blocked:fallback:container-start-failed:${_cause:-no-error-line-in-log} log=$LOG"
        exit 1
    fi
    if ! wait_ready; then
        podman rm -f "$DEV_CONTAINER" >>"$LOG" 2>&1 || true
        _pf_afford "the fallback container started but its engine never answered within ${READY_BUDGET_SECS}s" \
            "read $LOG for the engine's start-up; a first run may need a longer TILLANDSIAS_DEV_INFERENCE_READY_SECS"
        # affordance-ok: the why and remedy printed just above carry this verdict's affordance
        echo "blocked:fallback:not-ready-after:${READY_BUDGET_SECS}s"
        exit 1
    fi
    podman rm -f "$DEV_CONTAINER" >>"$LOG" 2>&1 || true
    echo "ok:fallback-healthy:container:port=${ENDPOINT_PORT}"
    exit 0
fi

started="no"

if ! api_up; then
    if [ "$LANE" = "macos-native" ]; then
        echo "  why: no inference engine answers ${ENDPOINT}, and on macOS this script does not install one" >&2
        echo "  remedy: start the host-native ollama (\`ollama serve\`, or its app), then re-run" >&2
        # affordance-ok: the why and remedy printed just above carry this verdict's affordance
        echo "blocked:no-engine:macos-native"
        exit 1
    fi
    if [ "$LANE" = "linux-container" ]; then
        mkdir -p "$STATE_DIR" 2>/dev/null || true
        # ORDER 1248-j6vd criterion 2. Mark the log BEFORE the attempt, so the
        # refusal can quote what podman said during THIS start and not an older
        # failure. The bare `blocked:container-start-failed` sent a host into a
        # full manual diagnosis whose answer (a stale CDI spec) was one line in
        # serve.log all along.
        _log_mark="$(wc -c <"$LOG" 2>/dev/null | tr -d ' ')"
        ensure_container
        case "$?" in
            0) ;;
            2) _afford "the container lane needs the tillandsias-inference image and this host has none" "build it with scripts/build-image.sh inference, then re-run scripts/dev-inference-ensure.sh"; echo "blocked:image-missing:build-inference"; exit 1 ;;
            *)
                _cause="$(tail -c +"$(( ${_log_mark:-0} + 1 ))" "$LOG" 2>/dev/null \
                    | grep -iE 'error|denied|no such|not found|failed' | tail -n 1 \
                    | tr -d '\r' | tr '\t' ' ' | cut -c1-240)"
                _afford "podman refused to start the dev inference container; the verdict quotes the first error line podman wrote this run" "fix the cause named in the verdict (full podman output in ${LOG}), then re-run"; echo "blocked:container-start-failed:${_cause:-no-error-line-in-log} log=$LOG"
                exit 1 ;;
        esac
        started="yes"
        # First-ever start may exceed the budget while the image's entrypoint
        # self-installs the ollama runtime; the ensure is idempotent, so the
        # NEXT call converges to ready without re-doing anything.
        wait_ready || { _afford "the dev inference container started but its engine never answered within ${READY_BUDGET_SECS}s" "read ${LOG} for the engine's start-up; a first run that self-installs may need a longer TILLANDSIAS_DEV_INFERENCE_READY_SECS"; echo "blocked:not-ready-after:${READY_BUDGET_SECS}s"; exit 1; }
    else
        if [ ! -x "$BIN" ]; then
            curl -fsS --max-time 5 -o /dev/null https://ollama.com 2>/dev/null || {
                _afford "the ollama runtime is not installed here and ollama.com cannot be reached to fetch it" "connect this host to the network (or install ollama by hand at ${BIN}), then re-run"; echo "blocked:no-network"
                exit 1
            }
            install_runtime || { _afford "the ollama runtime download or unpack failed, so there is no engine to start" "read ${LOG}, check free space under the state dir, then re-run (the install is idempotent)"; echo "blocked:install-failed:runtime-download"; exit 1; }
        fi
        start_serve
        started="yes"
        wait_ready || { _afford "the bare-metal ollama started but never answered within ${READY_BUDGET_SECS}s" "read ${LOG} for the engine's start-up, or raise TILLANDSIAS_DEV_INFERENCE_READY_SECS, then re-run"; echo "blocked:not-ready-after:${READY_BUDGET_SECS}s"; exit 1; }
    fi
fi

# Models are pulled only when absent, so the common path costs one /api/tags
# call. A pull failure is reported as an environment fault rather than silently
# leaving the tier half-present.
for m in "$GEN_MODEL" "$EMBED_MODEL"; do
    have_model "$m" && continue
    pull_model "$m" || { _afford "the engine could not pull a model this tier needs, so the expert tier would be half-present" "check network and free space, then run ollama pull <model> by hand to see its error (TILLANDSIAS_INFERENCE_MODEL / TILLANDSIAS_EMBED_MODEL name the models)"; echo "blocked:install-failed:pull-$m"; exit 1; }
    have_model "$m" || { _afford "the pull reported success but the engine does not list the model afterwards" "re-run; if it repeats, list the engine's models (ollama list) and check the model name in TILLANDSIAS_INFERENCE_MODEL / TILLANDSIAS_EMBED_MODEL"; echo "blocked:install-failed:absent-after-pull-$m"; exit 1; }
done

if [ "$started" = "yes" ]; then
    echo "ok:dev-inference-started:${GEN_MODEL}:${EMBED_MODEL}:lane=$(serving_lane)"
else
    echo "ok:dev-inference-ready:${GEN_MODEL}:${EMBED_MODEL}:lane=$(serving_lane)"
fi
exit 0
