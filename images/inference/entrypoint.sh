#!/bin/bash
set -e
# @trace spec:inference-container
# Entrypoint for the Tillandsias inference container.
# Starts ollama listening on all interfaces so forge containers can reach it.
# DISTRO: Fedora Minimal 43 — has curl (NOT wget), bash, pciutils.
#         Rust health checks use curl, not wget (see handlers.rs).

# ── Certificate Authority injection ──────────────────────────
# @trace spec:transparent-https-caching
# If the enclave CA cert is mounted at /etc/tillandsias/ca.crt (from orchestrate-enclave.sh),
# inject it into the system trust store so ollama and curl can use the tillandsias-proxy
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

# Bind to all interfaces — reachable from other containers in the enclave.
export OLLAMA_HOST=0.0.0.0:11434

# Resource limits — prevent OOM on constrained hosts.
# OLLAMA_MAX_LOADED_MODELS is NOT pinned here any more: order 392a derives it
# from the preload policy below (1 default-model slot + RAM-derived expert
# slots), and an operator-supplied value is respected verbatim. On a <8GB host
# the policy still yields exactly 1, i.e. the pre-392a behaviour.
#
# OLLAMA_NUM_PARALLEL is likewise NOT pinned here any more: order 406 derives it
# (with flash attention and the KV cache type) from the accelerator tier in
# engine-tuning.sh, sourced below. Hardcoding 1 here would have looked like an
# operator override and suppressed the tier policy.

# Shared model cache — persisted via volume mount.
export OLLAMA_MODELS=/home/ollama/.ollama/models/

# ── Default small models (0.3-1.5B) ───────────────────────────────
# @trace spec:inference-container
# @trace plan/issues/inference-firstrun-small-models-impl-2026-07-04.md (order 183)
# Operator directive: a fresh forge should have a few general-purpose 0.3-1.5B
# models available on first run (foundation for fine-tuning + forge build-test
# diagnostics). Pulled at container startup — NOT baked at build (keeps the image
# small) — into the host-mounted models cache (~/.cache/tillandsias/models), so
# only the first run downloads; subsequent starts load from the cached volume.
#
# All in the 0.3-1.5B envelope (the operator's "tiny-model-first" spec — llama3.2:3b
# was 3B and is replaced by llama3.2:1b). qwen2.5-coder:1.5b serves the "diagnose
# local build tests" use case. Idempotent (skip if cached), non-fatal (a failed
# pull degrades gracefully + retries next launch; Squid SSL-bump can EOF big
# manifests — see project memory project_squid_ollama_eof.md), and overridable via
# TILLANDSIAS_DEFAULT_MODELS (space-separated ollama tags).
DEFAULT_MODELS="${TILLANDSIAS_DEFAULT_MODELS:-qwen2.5:0.5b}"

# ── Preload policy (order 392a) ───────────────────────────────────
# @trace spec:inference-container
# Sourced BEFORE `ollama serve` because it exports OLLAMA_MAX_LOADED_MODELS,
# which ollama reads once at process start. Sets PRELOAD_POLICY,
# PRELOAD_MODELS, PRELOAD_EXPERT_SLOTS, PRELOAD_RAM_GB and builds the pinned
# `preload: policy=... models=... expert_slots=... max_loaded=... ram_gb=...`
# line. See images/inference/preload-policy.sh for the full rationale
# (eager/lazy/off, and why a 4GB host gets zero expert slots).
PRELOAD_POLICY_SH=/usr/local/bin/tillandsias-preload-policy.sh
if [ -r "$PRELOAD_POLICY_SH" ]; then
    # shellcheck source=preload-policy.sh
    . "$PRELOAD_POLICY_SH"
else
    # Older image without the policy file: fall back to the pre-392a shape so
    # the container still starts (never fail-closed on a policy helper).
    echo "[inference] WARN: $PRELOAD_POLICY_SH missing — falling back to eager preload, max_loaded=1" >&2
    PRELOAD_POLICY="eager"
    PRELOAD_MODELS="$DEFAULT_MODELS"
    PRELOAD_EXPERT_SLOTS=0
    PRELOAD_RAM_GB=0
    export OLLAMA_MAX_LOADED_MODELS=1
    PRELOAD_LINE="preload: policy=eager models=${DEFAULT_MODELS} expert_slots=0 max_loaded=1 ram_gb=0"
fi
# Order 2656-qc8s: PRELOAD_LINE is no longer echoed at startup. It named the
# legacy ollama tags (qwen2.5:0.5b) as "the preload" on hosts whose models are
# served and preloaded by Lemonade (lemonade-lane.sh logs "lemonade: model X
# ready" / "X resident"), so operators read it as the inference preload. The
# ollama side keeps its preload-state line below; `sh preload-policy.sh` still
# prints the pinned policy grammar on demand.

# ── Accelerator engine tuning (order 406) ─────────────────────────
# @trace spec:inference-container
# Sourced BEFORE `ollama serve` because it exports OLLAMA_FLASH_ATTENTION,
# OLLAMA_KV_CACHE_TYPE and OLLAMA_NUM_PARALLEL, all of which ollama reads once
# at process start. Prints the pinned
# `tuning: tier=... flash_attn=... kv_cache=... num_parallel=... vram_mb=...`
# line. See images/inference/engine-tuning.sh for the measured A/B that chose
# these values (30% VRAM saved at equal throughput on the CUDA lane) and why the
# vulkan/rocm lanes deliberately stay conservative.
ENGINE_TUNING_SH=/usr/local/bin/tillandsias-engine-tuning.sh
if [ -r "$ENGINE_TUNING_SH" ]; then
    # shellcheck source=engine-tuning.sh
    . "$ENGINE_TUNING_SH"
else
    # Older image without the tuning file: fall back to the pre-406 shape so the
    # container still starts (never fail-closed on a policy helper).
    echo "[inference] WARN: $ENGINE_TUNING_SH missing — falling back to untuned defaults" >&2
    export OLLAMA_NUM_PARALLEL=1
    # Order 527: never inherit ollama's residency default silently; the
    # shortest policy value is the safe one for an unknown tier.
    export OLLAMA_KEEP_ALIVE="${OLLAMA_KEEP_ALIVE:-5m}"
    TUNING_LINE="tuning: tier=${TILLANDSIAS_INFERENCE_TIER:-cpu} flash_attn=0 kv_cache=f16 num_parallel=1 vram_mb=0 keep_alive=${OLLAMA_KEEP_ALIVE}"
fi
echo "[inference] $TUNING_LINE"

# Persistent inventory of what preload actually warmed, written on the mounted
# model volume so a cold volume becomes a warm one for every later start.
PRELOAD_CHECKPOINT="${OLLAMA_MODELS}.preloaded"

# ── Proxy reachability guard (order 268) ────────────────────────────────
# The image bakes HTTP(S)_PROXY=http://proxy:3128 for enclave operation.
# Outside the enclave network (bare `podman run`, litmus shapes, dev loops)
# the name `proxy` does not resolve, and every network client — curl here
# AND the ollama daemon's own model pulls — dies before touching the wire
# (curl exit 5, the 2026-07-10 gate red). Enclave proxy-exemption class
# (orders 116/118/119): when the configured proxy host cannot resolve,
# clear the proxy env ONCE at startup and run direct; when it resolves
# (enclave shape), leave everything routed through Squid untouched.
_proxy_host="$(printf '%s' "${HTTP_PROXY:-${http_proxy:-}}" | sed -E 's|^[a-z]+://||; s|:[0-9]+/?$||')"
if [ -n "$_proxy_host" ] && ! getent hosts "$_proxy_host" >/dev/null 2>&1; then
    echo "[inference] configured proxy '$_proxy_host' does not resolve — running direct (non-enclave shape)"
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY
fi

# ── Self-install ollama ENGINE (FIRST_RUN into persistent model cache) ──
# @trace plan/issues/forge-firstrun-tool-migration-2026-07-04.md (order 180 ollama sub-slice)
# @trace spec:inference-container — order 406 engine payload
#
# ORDER 406 ROOT CAUSE (macuahuitl, live repro 2026-07-29). The release tarball is
# `bin/ollama` (37 MB) plus `lib/ollama/` (2101 MB). `lib/ollama/` is NOT optional
# "GPU runner libs": it holds **llama-server**, the binary ollama EXECS for every
# single model load, plus libggml/libllama and the CPU backends. Extracting only
# `bin/ollama` — the pre-406 behaviour, whose comment called the remainder skippable
# — left llama-server absent, so `ollama serve` bound :11434 and answered
# /api/version (healthcheck GREEN) while EVERY /api/generate returned HTTP 500
# "llama-server binary not found". That held on every host and every tier: the
# inference substrate could not serve one token, GPU or CPU.
#
# Only the per-accelerator BACKEND dirs are genuinely large, and exactly one of them
# is usable on any given host, so select instead of dropping the lot:
#
#   core (root of lib/ollama, ~30 MB)  llama-server + libggml/libllama + CPU backends
#   cuda_v13 (~844 MB)                 CUDA UMD >= 13
#   cuda_v12 (~1277 MB)                CUDA UMD 12
#   vulkan   (~51 MB)                  mobile/integrated GPUs and the AMD lane
#
# On this host that is 871 MB installed instead of 2138 MB, and the excluded
# backends could never have loaded anyway. Arch-aware (x86_64|aarch64). Fail-soft
# on download, FAIL-LOUD on a payload that cannot serve (guard below).
OLLAMA_BINDIR="${OLLAMA_MODELS}.tools/ollama"
OLLAMA_BIN="$OLLAMA_BINDIR/ollama"
# ollama resolves llama-server relative to the dir holding the ollama binary; the
# probe list includes `<bindir>/../lib/ollama/llama-server`, which is this path.
# Verified live: libdirs=ollama,cuda_v13 with the model fully resident in VRAM.
OLLAMA_TOOLSROOT="${OLLAMA_MODELS}.tools"
OLLAMA_LIBDIR="$OLLAMA_TOOLSROOT/lib/ollama"
OLLAMA_ENGINE_MANIFEST="$OLLAMA_TOOLSROOT/.engine-set"

# Which backend dirs does THIS host need? Derived from the effective tier the
# launcher passed (TILLANDSIAS_INFERENCE_TIER, already downgraded when podman
# cannot deliver the GPU — order 392) corroborated by the device nodes actually
# visible in the container. Echoes a space-separated set; empty means core-only.
_engine_wanted_backends() {
    _tier="${TILLANDSIAS_INFERENCE_TIER:-}"
    # Corroborate: a tier claiming cuda with no /dev/nvidia0 in the container gets
    # core-only rather than an 844 MB backend that can never load.
    case "$_tier" in
        gpu-cuda)
            [ -e /dev/nvidia0 ] || { echo ""; return 0; }
            _cuda_mm=""
            if command -v nvidia-smi >/dev/null 2>&1; then
                # "CUDA UMD Version : 13.3"; the older "CUDA Version" line carries a
                # deprecation suffix, so match a bare major.minor either way.
                _cuda_mm="$(nvidia-smi -q 2>/dev/null \
                    | grep -m1 -E 'CUDA (UMD )?Version' \
                    | grep -oE '[0-9]+\.[0-9]+' | head -n1)"
            fi
            _cuda_major="${_cuda_mm%%.*}"
            case "$_cuda_major" in
                ''|*[!0-9]*)
                    # Undetectable CUDA version: correctness over size — ship both
                    # majors and let ollama pick, rather than guess wrong and fall
                    # back to CPU on a GPU host.
                    echo "cuda_v13 cuda_v12" ;;
                *) if [ "$_cuda_major" -ge 13 ]; then echo "cuda_v13"; else echo "cuda_v12"; fi ;;
            esac
            ;;
        gpu-rocm)
            # This ollama release ships no rocm backend dir; Vulkan is the working
            # AMD lane (RamaLama's proven pattern, order 482).
            echo "vulkan" ;;
        gpu-vulkan) echo "vulkan" ;;
        *) echo "" ;;
    esac
}
OLLAMA_WANTED_BACKENDS="$(_engine_wanted_backends)"

# ── Engine slot (order 482b) ──────────────────────────────────────
# @trace spec:inference-engine-slots
# TILLANDSIAS_INFERENCE_ENGINE selects the engine behind the unchanged :11434
# endpoint. ollama stays the default (SLOT-3) until 482c records parity evidence.
# llama-server runs the payload's own llama-server with EXACTLY ONE backend, chosen
# here BEFORE the payload install so only that backend dir is installed and the
# engine set (.engine-set line 1) names it. See llama-server-lane.sh.
TILLANDSIAS_INFERENCE_ENGINE="${TILLANDSIAS_INFERENCE_ENGINE:-ollama}"
case "$TILLANDSIAS_INFERENCE_ENGINE" in
    ollama | llama-server) ;;
    *)
        echo "[inference] WARN: unknown TILLANDSIAS_INFERENCE_ENGINE='$TILLANDSIAS_INFERENCE_ENGINE' — using the default engine (ollama)" >&2
        TILLANDSIAS_INFERENCE_ENGINE=ollama
        ;;
esac
LLAMA_LANE_SH=/usr/local/bin/tillandsias-llama-server-lane.sh
if [ "$TILLANDSIAS_INFERENCE_ENGINE" = "llama-server" ]; then
    if [ ! -r "$LLAMA_LANE_SH" ]; then
        echo "[inference] FATAL: engine=llama-server but $LLAMA_LANE_SH is missing from this image — refusing rather than serving a different engine" >&2
        exit 1
    fi
    # shellcheck source=llama-server-lane.sh
    . "$LLAMA_LANE_SH"
    read -r LLAMA_BACKEND LLAMA_BACKEND_REASON <<EOF_SELECT
$(tillandsias_llama_backend_select)
EOF_SELECT
    OLLAMA_WANTED_BACKENDS="$(tillandsias_llama_backend_dir "$LLAMA_BACKEND")"
    echo "[inference] engine=llama-server backend=$LLAMA_BACKEND reason=$LLAMA_BACKEND_REASON"
fi

OLLAMA_ARCH=""
case "$(uname -m)" in
    x86_64 | amd64) OLLAMA_ARCH="amd64" ;;
    aarch64 | arm64) OLLAMA_ARCH="arm64" ;;
esac
# ORDER 1118-bscs/1118-d3b6 — PINNED VERSION, VERIFIED DIGEST.
#
# This read `releases/latest/download/...`, which is not a version at
# all: whatever GitHub resolved at CONTAINER START was downloaded,
# extracted, and EXECUTED inside the enclave. Two containers from the
# same image, started an hour apart, could run different code, and
# nothing recorded which. There was no checksum of any kind.
#
# PROVENANCE (order 521): these digests are a PIN, not an attestation.
# They were read from the GitHub release API by whoever bumped the version
# (trust on first fetch, at bump time); they prove the bytes downloaded
# now are the bytes the bumper saw, NOT that ollama signed them. The
# transport cannot vouch either: inside the enclave the TLS chain ends at
# the enclave's own CA (Squid bump). Whoever bumps OLLAMA_VERSION owns
# both digests.
#
# TO BUMP: change OLLAMA_VERSION and both digests together. The
# digests come from the release API and need no 1.4GB download:
#   curl -fsS https://api.github.com/repos/ollama/ollama/releases/tags/<tag> \
#     | jq -r '.assets[] | select(.name|test("ollama-linux-(amd64|arm64)\\.tar\\.zst$"))
#              | "\(.name) \(.digest)"'
# Leaving the version and a digest out of step fails closed below, so
# a half-done bump cannot ship.
OLLAMA_VERSION="v0.34.0"
case "$OLLAMA_ARCH" in
    amd64) OLLAMA_SHA256="cf95886728959aa09910bb34de5cca1cc5a8f68003b5597197d3f2c2d57c0804" ;;
    arm64) OLLAMA_SHA256="6a9e5b3650c2024d8a78da86b23876f6eea238657a3262d7e5ec0f3688c5d28e" ;;
    *)     OLLAMA_SHA256="" ;;
esac

# ── Installed-engine integrity (order 521) ─────────────────────────────
# images/inference/engine-integrity.sh owns the manifest grammar and the
# verdicts; see its header for what is and is not covered.
ENGINE_INTEGRITY_SH=/usr/local/bin/tillandsias-engine-integrity.sh
if [ -r "$ENGINE_INTEGRITY_SH" ]; then
    # shellcheck source=engine-integrity.sh
    . "$ENGINE_INTEGRITY_SH"
else
    # An image without the helper cannot vouch for the cache: refuse it, so the
    # check below forces a verified reinstall rather than trusting the cache.
    echo "[inference] WARN: $ENGINE_INTEGRITY_SH missing — the installed engine cannot be checked" >&2
    tillandsias_engine_id() { printf '%s %s sha256:%s\n' "$1" "$2" "$3"; }
    tillandsias_engine_record() { printf '%s\n' "$3" > "$2"; }
    tillandsias_engine_check() { echo "engine-integrity-refused:no-integrity-helper"; }
fi
# Stable set id for the manifest: core plus the sorted wanted backends.
OLLAMA_ENGINE_SET="core$(printf '%s' "$OLLAMA_WANTED_BACKENDS" | tr ' ' '\n' | sed '/^$/d' | sort | sed 's/^/+/' | tr -d '\n')"
# Order 521: the engine ID is the set PLUS the pinned version and payload
# digest, so a version bump on a warm cache reinstalls instead of silently
# serving the old engine, and the installed version is on record.
OLLAMA_ENGINE_ID="$(tillandsias_engine_id "$OLLAMA_ENGINE_SET" "$OLLAMA_VERSION" "${OLLAMA_SHA256:-none}")"
_engine_installed_id=""
[ -f "$OLLAMA_ENGINE_MANIFEST" ] && _engine_installed_id="$(sed -n '1p' "$OLLAMA_ENGINE_MANIFEST" 2>/dev/null)"
_engine_verdict="$(tillandsias_engine_check "$OLLAMA_TOOLSROOT" "$OLLAMA_ENGINE_MANIFEST" "$OLLAMA_ENGINE_ID")"
# Reinstall unless the installed engine is exactly the wanted, intact one: a
# missing binary or llama-server (the pre-406 payload), a changed backend set
# (a CPU-only host that gained a GPU, a driver major bump), a different
# version/digest, or any integrity refusal.
if [ ! -x "$OLLAMA_BIN" ] || [ ! -x "$OLLAMA_LIBDIR/llama-server" ] \
    || [ "$_engine_verdict" != "ok" ]; then
    echo "[inference] engine payload: need '$OLLAMA_ENGINE_ID' (have '${_engine_installed_id:-none}'; check=$_engine_verdict)"
    echo "[inference] Installing ollama binary (first run)..."
    # Order 313: NO error swallowing in this chain — the volume-ownership
    # EACCES (root-owned models bind-mount vs uid-1000 container) hid for
    # weeks behind 2>/dev/null while the failure was blamed on the proxy.
    # ORDER 1183-j9dk: FATAL HERE, not four lines downstream. This was
    # `|| echo WARN ... >&2` and then fell through — directly under a comment
    # saying "NO error swallowing in this chain". The run did still die, but as
    # `tar: ...: Cannot open: No such file or directory`, which names a missing
    # directory rather than the reason it is missing, and is preceded by
    # "will retry next launch (non-fatal)" describing a retry that can never
    # succeed because the cause is a permission structure, not a transient.
    #
    # Measured on macOS (tlatoanis-macbook-air, 2026-09-14): the models mount is
    # a virtiofs share that reaches the guest root-owned, and the container runs
    # as uid 1000. Note this is NOT repairable by mode alone — the share refuses
    # this uid at 0777 — so the diagnosis prints the uid AND the mount's owner
    # instead of advising a chmod that does nothing.
    if ! mkdir -p "$OLLAMA_BINDIR"; then
        echo "[inference] FATAL: cannot create $OLLAMA_BINDIR" >&2
        echo "[inference]   container uid=$(id -u) gid=$(id -g)" >&2
        echo "[inference]   mount: $(ls -ldn "$OLLAMA_MODELS" 2>&1 || true)" >&2
        echo "[inference]   the models mount must be writable by that uid." >&2
        echo "[inference]   Linux: podman volume ownership (order 313)." >&2
        echo "[inference]   macOS: virtiofs share ownership (order 1183-j9dk)." >&2
        exit 1
    fi
    if [ -n "$OLLAMA_ARCH" ]; then
        TMP_O="$(mktemp -d 2>/dev/null)" || true
        if [ -n "$TMP_O" ]; then
            # The image bakes HTTP(S)_PROXY=http://proxy:3128 for enclave
            # operation. Inside the enclave the proxy IS the only egress path
            # (no direct DNS), so a "retry direct" fallback is dead by design.
            # Order 486 (cold-start evidence 2026-07-24): a single fixed 10s
            # nap races proxy egress readiness — curl (7) means squid is not
            # serving yet, and curl (60) is squid bumping its OWN error page
            # because UPSTREAM egress is still unready, NOT a real CA problem.
            # Gate the download on a proven egress probe with bounded backoff;
            # an egress that never comes up fails loud but stays non-fatal
            # (the fail-loud guard below + launcher soft-degrade handle it).
            OLLAMA_URL="https://github.com/ollama/ollama/releases/download/${OLLAMA_VERSION}/ollama-linux-${OLLAMA_ARCH}.tar.zst"
            _egress_ok=0
            _egress_delay=2
            for _attempt in 1 2 3 4 5; do
                if curl -fsSI --max-time 15 -o /dev/null https://github.com/; then
                    _egress_ok=1
                    break
                fi
                if [ "$_attempt" -lt 5 ]; then
                    echo "[inference] proxy egress not ready (attempt $_attempt/5) — retrying in ${_egress_delay}s" >&2
                    sleep "$_egress_delay"
                    _egress_delay=$((_egress_delay * 2))
                fi
            done
            _ollama_dl=1
            if [ "$_egress_ok" -eq 1 ]; then
                curl -fsSL --max-time 600 --retry 2 --retry-delay 3 \
                    "$OLLAMA_URL" -o "$TMP_O/ollama.tar.zst" \
                    && _ollama_dl=0 \
                    || echo "[inference] download failed AFTER proven egress — genuine failure, not a proxy race" >&2
            else
                echo "[inference] FATAL: proxy egress never became ready within bounded backoff (5 probes) — skipping self-install this launch" >&2
            fi
            # VERIFY BEFORE EXTRACTING, AND FAIL CLOSED. The payload below is
            # unpacked and executed, so this is the last point at which an
            # unexpected artifact can be refused.
            #
            # DELIBERATELY UNLIKE scripts/install.sh, which says "sha256sum not
            # found; skipping checksum verification" and proceeds. That is a
            # defensible usability trade on a USER'S HOST, where the alternative
            # is an install that cannot run at all. It is the wrong trade here:
            # this is an enclave that EXECUTES what it fetched, and a missing
            # verifier is a reason to refuse, never a reason to trust. Skipping
            # on absence would leave the integrity gate switched off on exactly
            # the hosts whose tooling is unusual enough to lack sha256sum.
            if [ "$_ollama_dl" -eq 0 ]; then
                if [ -z "$OLLAMA_SHA256" ]; then
                    echo "[inference] FATAL: no pinned SHA-256 for arch '$OLLAMA_ARCH' — refusing to execute an unverified engine (1118-d3b6) reason=engine-integrity-refused:no-pinned-digest" >&2
                    _ollama_dl=1
                elif ! command -v sha256sum >/dev/null 2>&1; then
                    echo "[inference] FATAL: sha256sum unavailable — cannot verify the engine payload, refusing to execute it (1118-d3b6) reason=engine-integrity-refused:no-verifier" >&2
                    _ollama_dl=1
                else
                    _got_sha="$(sha256sum "$TMP_O/ollama.tar.zst" 2>/dev/null | cut -d" " -f1)"
                    if [ "$_got_sha" != "$OLLAMA_SHA256" ]; then
                        echo "[inference] FATAL: engine digest mismatch for $OLLAMA_VERSION/$OLLAMA_ARCH — refusing to execute (1118-d3b6) reason=engine-integrity-refused:payload-digest-mismatch" >&2
                        echo "[inference]   expected $OLLAMA_SHA256" >&2
                        echo "[inference]   got      ${_got_sha:-<none>}" >&2
                        rm -f "$TMP_O/ollama.tar.zst"
                        _ollama_dl=1
                    else
                        echo "[inference] engine payload verified: $OLLAMA_VERSION/$OLLAMA_ARCH sha256 ok"
                    fi
                fi
            fi
            if [ "$_ollama_dl" -eq 0 ]; then
                # Two STREAMING passes over the .zst (list, then extract) instead of
                # materialising the 2.1 GB intermediate .tar: peak extra disk is the
                # installed payload, not payload + 2.1 GB. Costs one extra decompress
                # (a few seconds) and buys ~2 GB of headroom on a constrained host.
                #
                # Pass 1: discover which backend dirs THIS release actually ships, so
                # a newly-added backend is neither silently installed nor able to
                # break the exclude list.
                _have_backends="$(zstd -dc "$TMP_O/ollama.tar.zst" 2>/dev/null \
                    | tar -tf - 2>/dev/null \
                    | sed -n 's|^lib/ollama/\([^/][^/]*\)/.*|\1|p' | sort -u)"
                echo "[inference] engine backends available: $(echo "$_have_backends" | tr '\n' ' ')"
                # Exclude every shipped backend dir that this host cannot use.
                set --
                for _b in $_have_backends; do
                    _keep=0
                    for _w in $OLLAMA_WANTED_BACKENDS; do
                        [ "$_b" = "$_w" ] && _keep=1
                    done
                    [ "$_keep" -eq 0 ] && set -- "$@" --exclude="lib/ollama/$_b"
                done
                # A wanted backend the release does not ship is a REAL mismatch: say
                # so rather than silently installing a CPU-only payload on a GPU host.
                for _w in $OLLAMA_WANTED_BACKENDS; do
                    echo "$_have_backends" | grep -qx "$_w" \
                        || echo "[inference] WARN: tier wants backend '$_w' but this ollama release does not ship it — inference will fall back to CPU" >&2
                done
                mkdir -p "$OLLAMA_LIBDIR" 2>/dev/null || true
                # Order 482b: a reinstall must CONVERGE on the wanted set. Extraction
                # adds files and never removes them, so a backend dir left by an
                # earlier set (another engine, a host that lost its GPU) would stay
                # beside the new one: two backends where the set names one.
                for _old_backend in "$OLLAMA_LIBDIR"/*/; do
                    [ -d "$_old_backend" ] || continue
                    _old_backend="${_old_backend%/}"
                    _keep=0
                    for _w in $OLLAMA_WANTED_BACKENDS; do
                        [ "${_old_backend##*/}" = "$_w" ] && _keep=1
                    done
                    if [ "$_keep" -eq 0 ]; then
                        echo "[inference] removing backend dir '${_old_backend##*/}' not in the wanted set '$OLLAMA_ENGINE_SET'"
                        rm -rf "$_old_backend"
                    fi
                done
                # Pass 2: extract bin/ollama + the selected slice of lib/ollama.
                if zstd -dc "$TMP_O/ollama.tar.zst" 2>/dev/null \
                    | tar -xf - -C "$OLLAMA_TOOLSROOT" "$@" bin/ollama lib/ollama \
                    && install -m 0755 "$OLLAMA_TOOLSROOT/bin/ollama" "$OLLAMA_BIN"; then
                    rm -rf "$OLLAMA_TOOLSROOT/bin"
                    if ! tillandsias_engine_record "$OLLAMA_TOOLSROOT" "$OLLAMA_ENGINE_MANIFEST" "$OLLAMA_ENGINE_ID"; then
                        echo "[inference] reason=engine-integrity-refused:record-failed — the verified engine could not be recorded; it will be refused below" >&2
                        rm -f "$OLLAMA_ENGINE_MANIFEST"
                    fi
                    echo "[inference] ollama $OLLAMA_ARCH engine '$OLLAMA_ENGINE_SET' installed ($(du -sh "$OLLAMA_LIBDIR" 2>/dev/null | cut -f1) libs) into model cache"
                else
                    echo "[inference] ollama install FAILED (see errors above) — will retry next launch (non-fatal)" >&2
                fi
            else
                # Order 521: this branch is reached by a failed download AND by a
                # refused payload; the reason= line above says which.
                echo "[inference] ollama engine NOT installed (download failed or payload refused, see reason= above) — will retry next launch (non-fatal)" >&2
            fi
            rm -rf "$TMP_O"
        fi
    else
        echo "[inference] unsupported arch $(uname -m) — relying on system ollama" >&2
    fi
fi
# Order 521: execute ONLY an engine the integrity check vouches for. A stale
# engine (fully recorded and intact, but not the pinned version — e.g. the
# reinstall after a bump failed) is served and reported; anything refused is
# NOT put on PATH, so the fail-loud guard below exits and the next launch
# retries, while the forge launch itself proceeds degraded (order 486).
_engine_verdict="$(tillandsias_engine_check "$OLLAMA_TOOLSROOT" "$OLLAMA_ENGINE_MANIFEST" "$OLLAMA_ENGINE_ID")"
case "$_engine_verdict" in
    ok)
        echo "[inference] engine integrity: ok ($OLLAMA_ENGINE_ID)"
        ;;
    stale:*)
        echo "[inference] WARN: reason=engine-stale — serving the previously verified engine '${_engine_verdict#stale:}', not the pinned '$OLLAMA_ENGINE_ID'" >&2
        ;;
    *)
        echo "[inference] FATAL: reason=$_engine_verdict — refusing to execute the engine in $OLLAMA_TOOLSROOT" >&2
        ;;
esac
if [ -x "$OLLAMA_BIN" ]; then
    case "$_engine_verdict" in
        ok | stale:*) export PATH="$OLLAMA_BINDIR:$PATH" ;;
    esac
fi

# CA certificate from podman secret for HTTPS trust.
# @trace spec:podman-secrets-integration, spec:inference-container
# Ollama may need to trust the enclave proxy's CA when pulling models through it.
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
echo "  listening on :11434"
echo "  models:  $OLLAMA_MODELS"
echo "  GPU:     $GPU_STATUS"
echo "  NPU:     $NPU_STATUS"
echo "========================================"

# @trace spec:inference-container, spec:zen-default-with-ollama-analysis-pool
# Seed the bind-mounted models cache from /opt/baked-models/ if T0/T1
# manifests aren't already present in the cache. The cache survives
# container restarts (host-mounted volume), so this only fires the first
# time on a host that's never run a forge before.
if [ -d /opt/baked-models ]; then
    BAKED_MANIFEST=/opt/baked-models/manifests/registry.ollama.ai/library/qwen2.5/0.5b
    USER_MANIFEST=$OLLAMA_MODELS/manifests/registry.ollama.ai/library/qwen2.5/0.5b
    if [ -f "$BAKED_MANIFEST" ] && [ ! -f "$USER_MANIFEST" ]; then
        echo "[inference] Seeding model cache from /opt/baked-models (first run)..."
        # cp -an: archive (preserve perms/links) + no-clobber. tar fallback if cp -n unsupported.
        cp -an /opt/baked-models/. "$OLLAMA_MODELS/" 2>/dev/null \
            || (cd /opt/baked-models && tar cf - . | tar xf - -C "$OLLAMA_MODELS")
        echo "[inference] Cache seeded"
    fi
fi

# @trace spec:inference-container — order 268 fail-loud guard
# Without any ollama binary (self-install failed and none baked/system),
# every later step is a confusing `command not found` cascade ending in a
# banner-then-die exit 127. Exit early with one clear line instead; the
# container dying IS the "retry next launch" mechanism.
if ! command -v ollama >/dev/null 2>&1; then
    echo "[inference] FATAL: no ollama binary available (self-install failed, or the engine was refused — see the reason= line above) — exiting so the next launch retries" >&2
    exit 1
fi

# @trace spec:inference-container — order 406 fail-loud guard
# `command -v ollama` was the WRONG thing to assert. ollama execs a separate
# llama-server binary for every model load, so a payload with `ollama` but no
# llama-server serves /api/version happily (healthcheck GREEN, launcher READY)
# and 500s on every single /api/generate. That is a silent, total inference
# outage wearing a healthy badge — precisely the "no ambiguous state" boundary
# this project forbids. Assert the binary that actually serves tokens.
if [ ! -x "$OLLAMA_LIBDIR/llama-server" ]; then
    echo "[inference] FATAL: engine payload incomplete — no executable llama-server at $OLLAMA_LIBDIR/llama-server." >&2
    echo "[inference]   ollama would bind :11434 and answer /api/version while EVERY model load returns HTTP 500." >&2
    echo "[inference]   Exiting so the next launch re-installs the engine (see order 406)." >&2
    exit 1
fi
# Tier truth: report the backend set that is actually installed, so an agent is
# never promised a GPU the engine cannot use. Corroborated against the dirs on
# disk, not against the tier string alone.
_installed_backends="$(find "$OLLAMA_LIBDIR" -maxdepth 1 -mindepth 1 -type d -printf '%f ' 2>/dev/null)"
echo "[inference] engine: set=$OLLAMA_ENGINE_SET backends=[${_installed_backends:-core-only}] llama-server=ok"

# ── llama-server slot handoff (order 482b) ────────────────────────
# Everything below this block is the ollama slot (serve, pulls, inventory). The
# llama-server slot replaces it: verify the exactly-one-backend closure against
# what is INSTALLED, make the pinned T0 model available (verified), then hand off
# to the supervised llama-server + caddy pair, which never returns.
if [ "$TILLANDSIAS_INFERENCE_ENGINE" = "llama-server" ]; then
    _llama_pin="$(tillandsias_llama_backend_pin "$OLLAMA_LIBDIR" "$LLAMA_BACKEND")"
    if [ -n "$_llama_pin" ]; then
        export GGML_BACKEND_PATH="$_llama_pin"
    else
        unset GGML_BACKEND_PATH
    fi
    _llama_set="$(sed -n '1p' "$OLLAMA_ENGINE_MANIFEST" 2>/dev/null | cut -d' ' -f1)"
    _llama_verdict="$(tillandsias_llama_backend_verdict "$OLLAMA_LIBDIR" "$LLAMA_BACKEND" "$_llama_set" "${GGML_BACKEND_PATH:-}")"
    if [ "$_llama_verdict" != "ok" ]; then
        echo "[inference] FATAL: reason=$_llama_verdict — llama-server would not run exactly the selected backend '$LLAMA_BACKEND'; exiting so the next launch reinstalls" >&2
        exit 1
    fi
    echo "[inference] llama-server backend closure: ok (set=$_llama_set backend=$LLAMA_BACKEND pin=${GGML_BACKEND_PATH:-none})"
    TIERS_SH=/usr/local/share/tillandsias/tiers/tiers.sh
    # shellcheck source=tiers/tiers.sh
    [ -r "$TIERS_SH" ] && . "$TIERS_SH"
    _llama_model_id=""
    command -v tillandsias_tier_models >/dev/null 2>&1 \
        && _llama_model_id="$(tillandsias_tier_models T0)"
    if [ -z "$_llama_model_id" ]; then
        echo "[inference] FATAL: reason=tier-table-unavailable — no T0 model id for the llama-server slot" >&2
        exit 1
    fi
    # Tier models above T0 are pinned per shard by 482-igky; until a row is pinned it
    # is refused by name, so an operator who opted into tier pulls sees why.
    if [ "${TILLANDSIAS_INFERENCE_TIER_PULLS:-0}" = "1" ]; then
        _llama_ram_gb=$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo 0)
        _llama_tier="$(tillandsias_tier_classify 0 "$_llama_ram_gb" 2>/dev/null)" || _llama_tier=T1
        for _llama_id in $(tillandsias_tier_models "${_llama_tier:-T1}"); do
            [ "$_llama_id" = "$_llama_model_id" ] && continue
            tillandsias_llama_gguf_pin "$_llama_id" >/dev/null \
                || echo "[inference] reason=engine-integrity-refused:gguf-unpinned:$_llama_id — tier ${_llama_tier} row not served by llama-server until pinned (482-igky)" >&2
        done
    fi
    if ! _llama_model="$(tillandsias_llama_gguf_ensure "$_llama_model_id" "${OLLAMA_MODELS}.gguf")"; then
        echo "[inference] FATAL: no verified model for the llama-server slot — exiting so the next launch retries (forge launch degrades, order 486)" >&2
        exit 1
    fi
    tillandsias_llama_serve "$OLLAMA_LIBDIR/llama-server" "$_llama_model" "$LLAMA_BACKEND" "$_llama_model_id"
fi

# @trace spec:inference-container
# Start ollama in background so we can pre-pull models before going live.
ollama serve &
OLLAMA_PID=$!

# Wait for ollama to accept connections.
for i in $(seq 1 30); do
    if ollama list &>/dev/null 2>&1; then
        break
    fi
    sleep 1
done

# ── Tier-tagged tool-capable model pre-pulls ────────────────────
# @trace spec:inference-container, spec:zen-default-with-ollama-analysis-pool
# The DEFAULT small set (0.3-1.5B) is pulled first-run under the eager preload
# policy (see the block below). LARGER tier models (T2+: qwen2.5:7b … 32b) are
# sized by this ladder; pull failures stay non-fatal — Squid SSL bump tends to
# EOF on big ollama manifest pulls (see project memory project_squid_ollama_eof.md).
# All ship tool-capable models. RECONCILED (order 392a): the old NOTE — "on a
# 16GB laptop RAM_GB>=16 selects T2 and background-pulls qwen2.5:7b, which
# conflicts with the tiny-model-first envelope" — is now fixed. The ladder still
# CLASSIFIES the host (the tier= line below is the report), but the pulls
# themselves are OPT-IN via TILLANDSIAS_INFERENCE_TIER_PULLS=1, so the small
# default set is the baseline on every host and multi-GB models never evict the
# expert slots reserved by the preload policy.

# Detect runtime tier from RAM (CPU) and GPU VRAM, pick the highest.
RAM_GB=$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo 0)
VRAM_MB=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 || echo 0)
VRAM_GB=$(( ${VRAM_MB:-0} / 1024 ))

# Order 482d: the ladder is DATA (images/inference/tiers/tier-table.tsv, the
# one shared T0-T5 source both engine slots read); tiers.sh resolves it. No
# tier row may be written inline here again — litmus:inference-tier-table-migration
# refuses one.
TIERS_SH=/usr/local/share/tillandsias/tiers/tiers.sh
TIER="T1"
if [ -r "$TIERS_SH" ]; then
    # shellcheck source=tiers/tiers.sh
    . "$TIERS_SH"
    TIER="$(tillandsias_tier_classify "$VRAM_GB" "$RAM_GB")" || TIER="T1"
    [ -n "$TIER" ] || TIER="T1"
else
    echo "[inference] WARN: $TIERS_SH missing — tier table unavailable, classifying T1 and skipping tier pulls" >&2
fi

echo "[inference] tier=$TIER (RAM ${RAM_GB}GB, VRAM ${VRAM_GB}GB)"

# ── Model preload (order 392a) ────────────────────────────────────
# @trace spec:inference-container
# @trace plan/issues/inference-firstrun-small-models-impl-2026-07-04.md (order 183)
#
# Runs AFTER `ollama serve` is already answering /api/version, so it NEVER
# gates a lane launch: the launcher's readiness gate waits only for the API and
# is warn-and-continue (order 486). What preload DOES gate is the WARM state
# the forge startup context reports — `READY (models=N, warm=<csv>)` is
# asserted only once a model is genuinely cached, and an endpoint answering
# with zero models reports `NOT-READY (no-models: …)` instead, which agents
# can branch on.
#
# The set and the policy come from preload-policy.sh (sourced above):
# eager pulls PRELOAD_MODELS now; lazy/off pull nothing here.
_prev_inventory=""
if [ -r "$PRELOAD_CHECKPOINT" ]; then
    _prev_inventory="$(tr '\n' ' ' < "$PRELOAD_CHECKPOINT" 2>/dev/null | sed 's/  */ /g; s/^ //; s/ *$//')"
fi
if [ -n "$_prev_inventory" ]; then
    echo "[inference] preload checkpoint: warm volume ($_prev_inventory)"
else
    echo "[inference] preload checkpoint: none (cold volume)"
fi

if [ "$PRELOAD_POLICY" != "eager" ]; then
    echo "[inference] preload policy=$PRELOAD_POLICY — no startup pulls (models are served from the mounted cache only)"
fi

# ── Pull-failure classification (order 525, exit criterion 3) ─────
#
# WHY A CLASSIFIER RATHER THAN A LOG LINE. A failed pull and an empty cache
# reach the agent as the SAME token: `inference_reason=no-models`, whose detail
# string names three causes at once (preload pending, a lazy/off policy, or a
# failed pull) and tells the reader to go and read the container logs. Order
# 525's first two criteria fixed the TLS trust itself; this one is about the
# state being AMBIGUOUS, which is a defect independent of the TLS bug — two very
# different faults must not share one message.
#
# `tillandsias_classify_pull_failure` turns a pull's own output into ONE stable
# token, so `podman logs tillandsias-inference` answers the question the
# no-models message asks the operator to go and answer:
#
#   pull-failed-tls-untrusted  x509 / certificate verification — the enclave CA
#                              is not trusted by the engine's TLS stack. This is
#                              order 525's original fault and the one that used
#                              to masquerade as an empty cache.
#   pull-failed-unreachable    DNS or connect refused — the proxy or network is
#                              down, not a trust problem.
#   pull-failed-not-found      the registry answered and does not have it: a
#                              wrong model name, not an infrastructure fault.
#   pull-failed-other          anything else, still named and still falsifiable
#                              rather than swallowed.
#
# The tail of the real output is echoed with the token, because a classifier
# that hides its evidence is only a nicer-looking swallow.
tillandsias_classify_pull_failure() {
    _cls_out="$1"
    case "$_cls_out" in
        *x509*|*"certificate signed by unknown authority"*|*"certificate verify failed"*|*"tls: failed to verify"*|*"unable to get local issuer"*)
            printf 'pull-failed-tls-untrusted' ;;
        *"no such host"*|*"connection refused"*|*"dial tcp"*|*"i/o timeout"*)
            printf 'pull-failed-unreachable' ;;
        *"file does not exist"*|*"model not found"*|*"pull model manifest"*404*)
            printf 'pull-failed-not-found' ;;
        *)
            printf 'pull-failed-other' ;;
    esac
}

# Report a failed pull with its classification and the evidence behind it.
tillandsias_report_pull_failure() {
    _rpf_label="$1"; _rpf_model="$2"; _rpf_out="$3"
    _rpf_reason="$(tillandsias_classify_pull_failure "$_rpf_out")"
    echo "[inference] $_rpf_label $_rpf_model pull FAILED reason=$_rpf_reason — will retry next launch (non-fatal)" >&2
    if [ "$_rpf_reason" = "pull-failed-tls-untrusted" ]; then
        # Name the remedy at the moment of failure: this is the exact state
        # order 525 was filed for, and it is invisible from the forge side,
        # where the probe only sees zero models.
        echo "[inference] $_rpf_label $_rpf_model: the enclave CA is NOT trusted by the engine's TLS stack (SSL_CERT_FILE=${SSL_CERT_FILE:-unset}). An agent probing this container will see inference_reason=no-models, which is NOT an empty cache — it is a trust failure (order 525)." >&2
    fi
    printf '%s\n' "$_rpf_out" | tail -3 | sed 's/^/[inference]   pull-output| /' >&2
}

for _model in $PRELOAD_MODELS; do
    if ollama list 2>/dev/null | grep -q "$_model"; then
        echo "[inference] default model $_model ready (cached)"
    else
        echo "[inference] pulling default model $_model (first run)..."
        if _pull_out="$(ollama pull "$_model" 2>&1)"; then
            printf '%s\n' "$_pull_out"
            echo "[inference] default model $_model ready"
        else
            tillandsias_report_pull_failure "default model" "$_model" "$_pull_out"
        fi
    fi
done

# ── Embedding model pre-pull (order 919-vvyv exit criterion 1) ────
# @trace spec:inference-container
# The L1 spec-RAG tier needs an EMBEDDING model, and until now nothing pulled
# one. `nomic-embed-text` reached working forges only because it happened to be
# in the host-mounted model cache; on a genuinely cold volume the embed call
# returned `model "nomic-embed-text" not found, try pulling it first` and the
# whole retrieval tier was dead with no signal but a typed refusal (919-vvyv D1).
#
# DELIBERATELY NOT ADDED TO DEFAULT_MODELS. That literal is pinned by
# litmus:zen-default-with-ollama-shape, and order 168 narrowed it to a single
# ~400MB chat model to stop a real OOM container-death on constrained hosts.
# This is a separate 274MB pull with its own name and its own report line, so
# the chat envelope and the retrieval prerequisite can never be confused for
# each other — and so a host that wants neither can turn this one off alone.
#
# Same rules as the default set: skipped when cached, non-fatal on failure
# (classified through the same reporter, retried next launch), and overridable.
# The NAME must match what the query path asks for — lib-common.sh and
# lib-dev-env.sh both default TILLANDSIAS_EMBED_MODEL to `nomic-embed-text`, and
# an index embedded with one model and queried with another 404s while looking
# exactly like a missing index (760-hzi4 defect i).
EMBED_MODEL_PULL="${TILLANDSIAS_EMBED_MODEL:-nomic-embed-text}"
if [ "${TILLANDSIAS_INFERENCE_EMBED_PULL:-1}" = "0" ]; then
    echo "[inference] embed model pull disabled (TILLANDSIAS_INFERENCE_EMBED_PULL=0) — L1 retrieval stays unavailable unless $EMBED_MODEL_PULL is already cached"
elif ollama list 2>/dev/null | grep -q "$EMBED_MODEL_PULL"; then
    echo "[inference] embed model $EMBED_MODEL_PULL ready (cached)"
else
    echo "[inference] pulling embed model $EMBED_MODEL_PULL (first run)..."
    if _pull_out="$(ollama pull "$EMBED_MODEL_PULL" 2>&1)"; then
        printf '%s\n' "$_pull_out"
        echo "[inference] embed model $EMBED_MODEL_PULL ready"
    else
        tillandsias_report_pull_failure "embed model" "$EMBED_MODEL_PULL" "$_pull_out"
    fi
fi

# ── Warm-model inventory + checkpoint (order 392a) ────────────────
# The authoritative warm set is what `ollama list` reports, not what preload
# intended — a failed pull must never be recorded as warm. The inventory is
# checkpointed onto the MOUNTED model volume so a cold volume becomes a warm
# one for every subsequent start (and so a restart can see, before any network
# call, what the last successful preload achieved).
_inventory="$(ollama list 2>/dev/null | awk 'NR > 1 && $1 != "" { print $1 }' | sort -u)"
_warm_count=0
_warm_csv=""
for _m in $_inventory; do
    _warm_count=$((_warm_count + 1))
    _warm_csv="${_warm_csv},${_m}"
done
_warm_csv="$(printf '%s' "$_warm_csv" | sed 's/^,//')"
[ -n "$_warm_csv" ] || _warm_csv="-"

_checkpoint_state="skipped"
if [ "$_warm_count" -gt 0 ]; then
    if printf '%s\n' "$_inventory" > "$PRELOAD_CHECKPOINT" 2>/dev/null; then
        _checkpoint_state="written"
    else
        _checkpoint_state="unwritable"
    fi
fi

# PINNED GRAMMAR (litmus:inference-model-preload-policy) — one line:
#   [inference] preload-state: warm=<N> models=<csv|-> policy=<eager|lazy|off>
#               expert_slots=<N> max_loaded=<N> checkpoint=<written|skipped|unwritable>
echo "[inference] preload-state: warm=$_warm_count models=$_warm_csv policy=$PRELOAD_POLICY expert_slots=$PRELOAD_EXPERT_SLOTS max_loaded=$OLLAMA_MAX_LOADED_MODELS checkpoint=$_checkpoint_state"

# ── Embedding model for the spec RAG pipeline (order 919-vvyv) ────────────
# spec_answer / expert-serve embed queries via /v1/embeddings on THIS
# endpoint, and scripts/spec-index-ensure.sh embeds the corpus the same way.
# Before this block nothing ever pulled an embedding model, so on a cold
# volume the ENTIRE RAG pipeline was dead until someone pulled it by hand:
# `curl .../api/embeddings -d '{"model":"nomic-embed-text",...}'` returned
# "model not found, try pulling it first" (919-vvyv, measured on a fresh
# forge). Deliberately NOT added to DEFAULT_MODELS: that literal is pinned
# (order 168 tiny-model-first; litmus:zen-default-with-ollama-shape), and an
# embedder is not a generation model — nomic-embed-text is 137M params /
# ~274MB, holds no expert slot hostage, and answers no /api/generate.
# BACKGROUNDED so it never delays the serve handoff below; a failed pull
# degrades soft and retries next launch, same contract as every other pull
# here. The forge startup context carries the state with no new grammar: the
# model appears in `inference_warm=` once cached, and the capability line's
# embed_endpoint= field (712-r5x8) reports the endpoint half.
EMBED_MODEL="${TILLANDSIAS_EMBED_MODEL:-nomic-embed-text}"
if [ -n "${TILLANDSIAS_INFERENCE_SKIP_RUNTIME_PULLS:-}" ]; then
    echo "[inference] status-check mode — skipping embed model pull ($EMBED_MODEL)"
elif [ "$PRELOAD_POLICY" != "eager" ]; then
    # lazy/off opted out of startup pulls; under `off` nothing may ever pull.
    echo "[inference] preload policy=$PRELOAD_POLICY — skipping embed model pull ($EMBED_MODEL)"
elif ollama list 2>/dev/null | grep -q "$EMBED_MODEL"; then
    echo "[inference] embed model $EMBED_MODEL ready (cached)"
else
    echo "[inference] pulling embed model $EMBED_MODEL in background (first run)..."
    (
        if _pull_out="$(ollama pull "$EMBED_MODEL" 2>&1)"; then
            printf '%s\n' "$_pull_out"
            echo "[inference] embed model $EMBED_MODEL ready"
        else
            tillandsias_report_pull_failure "embed model" "$EMBED_MODEL" "$_pull_out"
        fi
    ) &
fi

# ── Larger tier pulls — OPT-IN (order 392a) ───────────────────────
# Reconciles the long-standing NOTE above: on a 16GB laptop the tier ladder
# selected T2 and background-pulled qwen2.5:7b, which contradicts the
# tiny-model-first envelope AND fills the loaded-model slots the EXPERTS family
# (milestone 391) needs. Tier pulls are now opt-in via
# TILLANDSIAS_INFERENCE_TIER_PULLS=1; the small default set stays the baseline
# on every host. TILLANDSIAS_INFERENCE_SKIP_RUNTIME_PULLS (status-check mode)
# and a non-eager preload policy both keep them off regardless.
if [ -n "${TILLANDSIAS_INFERENCE_SKIP_RUNTIME_PULLS:-}" ]; then
    echo "[inference] status-check mode — skipping runtime pulls"
elif [ "$PRELOAD_POLICY" != "eager" ]; then
    echo "[inference] preload policy=$PRELOAD_POLICY — skipping runtime tier pulls"
elif [ "${TILLANDSIAS_INFERENCE_TIER_PULLS:-0}" != "1" ]; then
    echo "[inference] tier pulls opt-in (set TILLANDSIAS_INFERENCE_TIER_PULLS=1) — skipping runtime tier pulls"
else
    # Order 482d: pull what the shared table says this tier adds above the T0
    # baseline (the baseline is the DEFAULT_MODELS set, pulled above), smallest
    # first, each resolved through the ollama adapter. A logical id the adapter
    # cannot map is reported and skipped — never pulled under a guessed name.
    _tier_extra=""
    if command -v tillandsias_tier_models >/dev/null 2>&1; then
        _tier_base=" $(tillandsias_tier_models T0) "
        for _tier_id in $(tillandsias_tier_models "$TIER"); do
            case "$_tier_base" in *" $_tier_id "*) continue ;; esac
            _tier_extra="$_tier_id $_tier_extra"
        done
    fi
    if [ -n "$_tier_extra" ]; then
        (
            for _tier_id in $_tier_extra; do
                if ! _tier_tag="$(tillandsias_tier_artifact ollama "$_tier_id")"; then
                    echo "[inference] tier $TIER: $_tier_tag — no ollama mapping, not pulled" >&2
                    continue
                fi
                ollama pull "$_tier_tag" \
                    && echo "[inference] $TIER ($_tier_tag) ready" \
                    || echo "[inference] $TIER ($_tier_tag) pull failed (squid SSL-bump EOF likely; non-fatal)" >&2
            done
            echo "[inference] runtime tier pulls complete"
        ) &
    else
        echo "[inference] tier=$TIER adds nothing above the T0 baseline — no runtime pulls"
    fi
fi

# ── Decode floor (order 793-a8e7 S3) ─────────────────────────────
# On the WSL2 Vulkan opt-in lane, models below the decode floor are pinned
# all-CPU (num_gpu 0); on every other tier, any pin recorded earlier is undone,
# so turning the opt-in off leaves no residue. See decode-floor-pin.sh. Runs
# with serve up and the default set in place; a model pulled later (the
# backgrounded embed pull included) is reconciled at the next start.
if [ -n "${TILLANDSIAS_INFERENCE_SKIP_RUNTIME_PULLS:-}" ]; then
    echo "[inference] status-check mode — skipping decode-floor reconcile"
elif [ -r /usr/local/bin/tillandsias-decode-floor-pin.sh ]; then
    # shellcheck source=decode-floor-pin.sh
    . /usr/local/bin/tillandsias-decode-floor-pin.sh
    echo "[inference] $(tillandsias_decode_floor_reconcile "$OLLAMA_TOOLSROOT/.decode-floor-pins")"
    # ── GPU stall watchdog (order 1648-gy9z, 793-a8e7 S4) ──────────
    # Opt-in lane only. A runner that stops making progress is killed and its
    # model quarantined to the CPU through the pin record above; a runner it
    # cannot read is logged as blind and left alone. See gpu-stall-watchdog.sh.
    if [ "${TILLANDSIAS_INFERENCE_TIER:-}" = "gpu-vulkan" ] \
        && [ -r /usr/local/bin/tillandsias-gpu-stall-watchdog.sh ]; then
        # shellcheck source=gpu-stall-watchdog.sh
        . /usr/local/bin/tillandsias-gpu-stall-watchdog.sh
        (
            tillandsias_gpu_stall_watchdog "$OLLAMA_TOOLSROOT/.gpu-stall" \
                "$OLLAMA_TOOLSROOT/.decode-floor-pins" 2>&1 | sed -u 's/^/[inference] /'
        ) &
        echo "[inference] gpu-stall watchdog: on (stall=${TGW_STALL_S:-120}s tick=${TGW_TICK_S:-10}s)"
    fi
fi

# Lemonade Server beside ollama (order 2555-xx2m): enclave-only on
# inference:13305, a background job so supervise.sh forwards SIGTERM to it.
# shellcheck source=lemonade-lane.sh
. /usr/local/bin/tillandsias-lemonade-lane.sh
tillandsias_lemonade_lane

# Wait on ollama as PID 1 and pass SIGTERM/SIGINT on to it and every
# background job (order 1859-v5iv: a bare `wait` here ignored `podman stop`
# and the container was SIGKILLed with 137). See supervise.sh.
# shellcheck source=supervise.sh
. /usr/local/bin/tillandsias-supervise.sh
tillandsias_supervise "$OLLAMA_PID"
