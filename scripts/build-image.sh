#!/usr/bin/env bash
# Build container images directly with podman and source-hash caching.
# Usage: scripts/build-image.sh [forge|web|proxy|git|inference] [--force]
# @trace spec:forge-standalone-runner
#
# This script:
#   1. Checks if sources have changed since last build (staleness detection)
#   2. Builds with podman using pinned Containerfile bases
#   3. Tags the resulting image with a content hash and human aliases
#
# No toolbox dependency — works on any system with podman.
#
# Environment:
#   TILLANDSIAS_BUILD_VERBOSE=1   Show raw podman build output
#   TILLANDSIAS_BUILD_NO_CACHE=1  Diagnostic: pass podman build --no-cache
#   TILLANDSIAS_BUILD_TIMEOUT_SECS=<n>  Bound each podman build invocation
#     (default 1800s/30min). A package-manager layer that needs a genuine
#     network fetch (cache miss) can silently hang instead of failing fast
#     on hosts/sandboxes where a build container's direct egress is
#     blackholed by a firewall (no ECONNREFUSED, just silence) — see
#     plan/issues/build-image-vault-hang-offline-2026-07-06.md. A bounded
#     timeout turns that into a clear, actionable failure instead of an
#     indefinite hang, on any host — a fetch that completes fast still
#     completes fast; only a genuinely-stuck one is affected.

set -euo pipefail

# 1238-b825: --print-version answers before any podman requirement. Image TAGS
# keep v<VERSION> (the tray looks images up by it; `+` is not a legal tag
# character), so the derived label appears only in this build's log.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-build-version.sh"
if [[ "${1:-}" == "--print-version" ]]; then
    build_version_label "$(tr -d '[:space:]' < "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/VERSION")"
    exit 0
fi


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

# @trace spec:default-image, spec:dev-build, spec:podman-orchestration, spec:nix-builder

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"
require_podman

ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE_LAYER_POLICY="squash-new"
IMAGE_LAYER_POLICY_LABEL="io.tillandsias.image.layer-policy"
# Hash file must survive temp dir cleanup. Prefer a writable user cache, but
# fall back to the repo-local cache if the host cache is read-only.
CACHE_DIR=""
for _candidate_cache in \
    "$HOME/Library/Caches/tillandsias/build-hashes" \
    "$HOME/.cache/tillandsias/build-hashes" \
    "$ROOT/.nix-output"; do
    if mkdir -p "$_candidate_cache" 2>/dev/null && [[ -w "$_candidate_cache" ]]; then
        CACHE_DIR="$_candidate_cache"
        break
    fi
done
if [[ -z "$CACHE_DIR" ]]; then
    _error "Unable to create a writable build hash cache directory"
    exit 1
fi

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

_info()  { echo -e "${GREEN}[build-image]${NC} $*"; }
_warn()  { echo -e "${YELLOW}[build-image]${NC} $*"; }
_error() { echo -e "${RED}[build-image]${NC} $*" >&2; }
_step()  { echo -e "${CYAN}[build-image]${NC} $*"; }

# 1073-dqtx: is <tag> usable, not merely present? The one implementation is
# scripts/lua/verify-image-usable.lua (ported from verify-image-usable.sh,
# 2006-me5t), run on the plan binary resolved by execution. A host where no
# plan binary runs falls back to the single command that Lua wraps, so the
# check is never weaker than it was: `podman image inspect` is what touches
# the layers. Returns the verifier's exit code; with-nix-builder.sh calls it.
_verify_image_usable() {
    local _tag="$1" _plan=""
    _plan="$(cd "$ROOT" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _plan=""
    case "$_plan" in ./*) _plan="$ROOT/${_plan#./}" ;; esac
    if [[ -n "$_plan" ]]; then
        (cd "$ROOT" && "$_plan" script run scripts/lua/verify-image-usable.lua -- "$_tag")
        return $?
    fi
    # shellcheck disable=SC2086
    "${TILLANDSIAS_PODMAN:-podman}" ${TILLANDSIAS_PODMAN_ARGS:-} image inspect "$_tag" >/dev/null
}

_verbose_enabled() {
    [[ "${TILLANDSIAS_BUILD_VERBOSE:-0}" == "1" ]]
}

_verbose_info() {
    if _verbose_enabled; then
        _info "$@"
    fi
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
IMAGE_NAME="forge"
FLAG_FORCE=false
FLAG_TAG=""
FLAG_NO_CACHE="${TILLANDSIAS_BUILD_NO_CACHE:-false}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        forge|web|proxy|git|inference|router|chromium-core|chromium-framework|webkit|vault)
            IMAGE_NAME="$1"
            ;;
        --force)
            FLAG_FORCE=true
            ;;
        --no-cache|--diagnostic-no-cache)
            FLAG_NO_CACHE=true
            ;;
        --tag)
            shift
            FLAG_TAG="$1"
            ;;
        --help|-h)
            echo "Usage: scripts/build-image.sh [forge|web|proxy|git|inference|router|chromium-core|chromium-framework|webkit|vault] [--force] [--no-cache] [--tag <tag>]"
            echo ""
            echo "Build a container image using podman (Containerfile-based, reproducible)."
            echo ""
            echo "Arguments:"
            echo "  forge              Build the forge (dev environment) image (default)"
            echo "  web                Build the web server image"
            echo "  proxy              Build the enclave proxy image"
            echo "  git                Build the git service image"
            echo "  inference          Build the local LLM inference image"
            echo "  chromium-core      Build the secure browser container (minimal)"
            echo "  chromium-framework Build the debug browser container (with Node.js+Playwright)"
            echo "  vault              Build the HashiCorp Vault enclave container (Phase 3 POC)"
            echo "  --force            Rebuild even if sources haven't changed"
            echo "  --no-cache         Diagnostic rebuild with podman layer cache disabled"
            echo "  --tag <tag>        Override the canonical image tag (default: content hash)"
            echo "                     Human aliases still track v$(cat "$ROOT/VERSION") and :latest"
            echo ""
            echo "Note: This script uses podman build with embedded Containerfiles."
            echo "No Nix required. Normal builds reuse Podman layers and package caches."
            exit 0
            ;;
        *)
            _error "Unknown argument: $1 (try --help)"
            exit 1
            ;;
    esac
    shift
done

IMAGE_VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
if [[ -z "$IMAGE_VERSION" ]]; then
    _error "VERSION file is empty"
    exit 1
fi
IMAGE_BUILD_LABEL="$(build_version_label "$IMAGE_VERSION")"
IMAGE_LABEL_PREFIX="tillandsias-${IMAGE_NAME}"
IMAGE_VERSION_TAG="${IMAGE_LABEL_PREFIX}:v${IMAGE_VERSION}"
IMAGE_LATEST_TAG="${IMAGE_LABEL_PREFIX}:latest"

# ORDER 747-knbp — the launcher resolves images by the INSTALLED BINARY's
# version (`versioned_image_tag` -> localhost/tillandsias-<img>:v<version>),
# while this script tags from the checkout's VERSION file. On any host whose
# installed tray predates the checkout — which is precisely what "rebuild the
# image so my fix is live" means — the rebuild moved the human aliases onto the
# new version and `_remove_stale_image_tags` then DELETED the tag the installed
# binary launches by, leaving every forge launch dead on arrival.
#
# So the installed binary's version is a KEPT alias too, whenever it differs
# from VERSION. When the two agree (the common case) nothing extra is tagged and
# nothing is printed: the negative control stays silent.
_installed_binary_version() {
    local bin ver
    bin=""
    for candidate in "${TILLANDSIAS_INSTALLED_BIN:-}" "$HOME/.local/bin/tillandsias" "$(command -v tillandsias 2>/dev/null || true)"; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            bin="$candidate"
            break
        fi
    done
    [[ -n "$bin" ]] || return 1
    # `tillandsias --version` prints e.g. "Tillandsias v0.4.260826.1".
    ver="$("$bin" --version 2>/dev/null | head -1 | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)"
    ver="${ver#v}"
    [[ -n "$ver" ]] || return 1
    printf '%s' "$ver"
}

INSTALLED_VERSION="$(_installed_binary_version || true)"
IMAGE_INSTALLED_TAG=""
if [[ -n "$INSTALLED_VERSION" && "$INSTALLED_VERSION" != "$IMAGE_VERSION" ]]; then
    IMAGE_INSTALLED_TAG="${IMAGE_LABEL_PREFIX}:v${INSTALLED_VERSION}"
fi
USE_HUMAN_ALIASES=true
if [[ -n "$FLAG_TAG" ]]; then
    IMAGE_CANONICAL_TAG="$FLAG_TAG"
    USE_HUMAN_ALIASES=false
else
    IMAGE_CANONICAL_TAG=""
fi
# Staleness state is keyed by image name, not version, so version bumps do not
# force rebuilds when the source hash is unchanged.
HASH_FILE="$CACHE_DIR/.last-build-${IMAGE_NAME}.sha256"

# Verify Containerfile exists for the image type
case "$IMAGE_NAME" in
    web)       CONTAINERFILE="$ROOT/images/web/Containerfile" ;;
    proxy)     CONTAINERFILE="$ROOT/images/proxy/Containerfile" ;;
    git)       CONTAINERFILE="$ROOT/images/git/Containerfile" ;;
    inference) CONTAINERFILE="$ROOT/images/inference/Containerfile" ;;
    router)    CONTAINERFILE="$ROOT/images/router/Containerfile" ;;
    chromium-core) CONTAINERFILE="$ROOT/images/chromium/Containerfile.core" ;;
    chromium-framework) CONTAINERFILE="$ROOT/images/chromium/Containerfile.framework" ;;
    webkit)    CONTAINERFILE="$ROOT/images/webkit/Containerfile" ;;
    vault)     CONTAINERFILE="$ROOT/images/vault/Containerfile" ;;
    *)         CONTAINERFILE="$ROOT/images/default/Containerfile" ;;
esac

if [[ ! -f "$CONTAINERFILE" ]]; then
    _error "Containerfile not found at $CONTAINERFILE"
    exit 1
fi

# order 710-w9kc: the router image COPYs images/router/tillandsias-router-sidecar,
# a static-musl BUILD ARTIFACT that is gitignored and never committed. Stage a
# freshly-compiled sidecar into the build context before podman build, so a
# direct `build-image.sh router` succeeds without a prior full build.sh run.
if [[ "$IMAGE_NAME" == "router" ]]; then
    echo "[build-image] Staging router sidecar (build artifact — not committed)..."
    bash "$ROOT/scripts/build-sidecar.sh"
fi

# 2690-3msj: the forge image COPYs images/default/policy-bin/tillandsias-plan
# and its Containerfile refuses (refused:forge-image:no-plan-binary) when it is
# absent. Stage it here, loud on failure (build-forge-plan-bin.sh exits 6 with
# refused:forge-plan-bin:<why>), unless TILLANDSIAS_FORGE_PLAN_OPTIONAL=1.
if [[ "$IMAGE_NAME" == "forge" ]]; then
    echo "[build-image] Staging forge tillandsias-plan (build artifact — not committed)..."
    # TILLANDSIAS_FORGE_PLAN_STAGER: a fixture seam (test-build-image-installed-
    # version-alias.lua stubs it); unset, the real stager runs.
    bash "${TILLANDSIAS_FORGE_PLAN_STAGER:-$ROOT/scripts/build-forge-plan-bin.sh}"
fi

# ---------------------------------------------------------------------------
# Step 1: Aggressive stale-state cleanup + staleness detection
# ---------------------------------------------------------------------------
mkdir -p "$CACHE_DIR"
LOCK_FILE="$CACHE_DIR/.podman-build.lock"

_acquire_build_lock() {
    if command -v flock >/dev/null 2>&1; then
        exec 9>"$LOCK_FILE"
        _verbose_info "Waiting for image-build storage lock: $LOCK_FILE"
        flock 9
        _verbose_info "Acquired image-build storage lock"
    else
        _warn "flock not found; image builds are not cross-process serialized"
    fi
}

_remove_stale_hashes() {
    local hash
    shopt -s nullglob
    for hash in "$CACHE_DIR/.last-build-${IMAGE_NAME}.sha256" \
                "$CACHE_DIR/.last-build-tillandsias-${IMAGE_NAME}-"*.sha256; do
        if [[ "$hash" != "$HASH_FILE" ]]; then
            _verbose_info "Removing stale build hash: $(basename "$hash")"
            rm -f "$hash" 2>/dev/null || true
        fi
    done
    shopt -u nullglob
}

_is_kept_image_tag() {
    local candidate="$1"
    if [[ "$USE_HUMAN_ALIASES" == true ]]; then
        case "$candidate" in
            "$IMAGE_TAG"|"$IMAGE_VERSION_TAG"|"$IMAGE_LATEST_TAG")
                return 0
                ;;
        esac
        # ORDER 747-knbp: never reap the tag the installed binary launches by.
        if [[ -n "$IMAGE_INSTALLED_TAG" && "$candidate" == "$IMAGE_INSTALLED_TAG" ]]; then
            return 0
        fi
    else
        case "$candidate" in
            "$IMAGE_TAG")
                return 0
                ;;
        esac
    fi
    return 1
}

_remove_stale_image_tags() {
    local tags old_tag old_tag_normalized
    tags="$("$PODMAN" images --format "{{.Repository}}:{{.Tag}}" | grep "tillandsias-${IMAGE_NAME}:" || true)"
    for old_tag in $tags; do
        old_tag_normalized="${old_tag#localhost/}"
        if ! _is_kept_image_tag "$old_tag_normalized"; then
            _verbose_info "Removing stale image tag: $old_tag"
            if _verbose_enabled; then
                "$PODMAN" rmi -f "$old_tag" || true
            else
                "$PODMAN" rmi -f "$old_tag" >/dev/null 2>&1 || true
            fi
        fi
    done
}

# Clean up old hash files before any freshness shortcut. Stale hashes carry
# over across version bumps and create false "up to date" results.
# @trace spec:forge-staleness, spec:init-incremental-builds
_remove_stale_hashes

IMAGE_DIR="${CONTAINERFILE%/*}"
# 2924-5j9m: the source hash with no plan binary: a checkout where nothing is
# built yet. The same value as lib/lua/common/image_sources.lua, which says why
# each part is hashed; test-hash-image-sources.lua arm 13 holds the two equal.
# A git that fails is refused in both, never read as an empty list.
_hash_sources_without_plan() { # <image> <image dir> <root>
    local root="$3" rel="${2#"$3"/}" list line meta mode type f p sha=(sha256sum)
    local dirs=("$rel") copied=() manifest=("layer-policy:squash-new")
    command -v sha256sum >/dev/null 2>&1 || sha=(shasum -a 256)
    if [[ "$1" == forge ]]; then
        copied=(skills cheatsheets cheatsheet-sources)
        dirs+=("${copied[@]}")
    fi
    if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        list="$(git -C "$root" ls-files --others --exclude-standard -- "${dirs[@]}")" || return 1
        [[ -z "$list" ]] || { echo "untracked image source files: $list" >&2; return 1; }
        if [[ ${#copied[@]} -gt 0 ]]; then
            list="$(git -C "$root" ls-files --others --ignored --exclude-standard -- "${copied[@]}")" || return 1
            [[ -z "$list" ]] || { echo "ignored files would be copied into the image: $list" >&2; return 1; }
        fi
        list="$(git -C "$root" -c core.quotePath=false ls-files -s -- "${dirs[@]}")" || return 1
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            meta="${line%%$'\t'*}"; rel="${line#*$'\t'}"; mode="${meta%% *}"; meta="${meta#* }"
            case "$mode" in 120000) type=symlink ;; 100755|100644) type=file ;; *) type="" ;; esac
            if [[ -z "$type" || "$rel" == \"* ]]; then echo "unsupported image source: $line" >&2; return 1; fi
            p="$("${sha[@]}" < <(printf '%s' "$rel"))" || return 1
            manifest+=("${p%% *}:$type:$mode:${meta%% *}")
        done <<<"$list"
    else
        for rel in "${dirs[@]}"; do
            [[ -d "$root/$rel" ]] || continue
            while IFS= read -r -d '' f; do
                mode="$(stat -c '%a' "$f" 2>/dev/null)" || mode="$(stat -f '%Lp' "$f")" || return 1
                p="$("${sha[@]}" < <(printf '%s' "${f#"$root"/}"))" || return 1
                if [[ -L "$f" ]]; then type=symlink; line="$("${sha[@]}" < <(readlink "$f"))" || return 1
                else type=file; line="$("${sha[@]}" <"$f")" || return 1; fi
                manifest+=("${p%% *}:$type:$mode:${line%% *}")
            done < <(find "$root/$rel" \( -type f -o -type l \) -print0)
        done
    fi
    [[ ${#manifest[@]} -gt 1 ]] || { echo "no source files for image $1" >&2; return 1; }
    p="$("${sha[@]}" < <(LC_ALL=C sort < <(printf '%s\n' "${manifest[@]}")))" || return 1
    printf '%s\n' "${p%% *}"
}

_hash_plan="$(cd "$ROOT" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _hash_plan=""
case "$_hash_plan" in ./*) _hash_plan="$ROOT/${_hash_plan#./}" ;; esac
_hash_rc=0
if [[ -n "$_hash_plan" ]]; then
    CURRENT_HASH="$("$_hash_plan" script run "$SCRIPT_DIR/lua/hash-image-sources.lua" -- "$IMAGE_NAME" "$IMAGE_DIR" "$ROOT")" || _hash_rc=$?
    CURRENT_HASH="${CURRENT_HASH##*ok:image-sources:}"
else
    CURRENT_HASH="$(_hash_sources_without_plan "$IMAGE_NAME" "$IMAGE_DIR" "$ROOT")" || _hash_rc=$?
fi
if [[ "$_hash_rc" -ne 0 || -z "$CURRENT_HASH" ]]; then
    _error "the sources of image $IMAGE_NAME could not be hashed, so nothing was built: ${CURRENT_HASH##*$'\n'}"
    _error "  remedy: fix the cause printed above, then re-run"
    exit 1
fi

if [[ -z "$FLAG_TAG" ]]; then
    IMAGE_CANONICAL_TAG="${IMAGE_LABEL_PREFIX}:${CURRENT_HASH}"
fi
IMAGE_TAG="$IMAGE_CANONICAL_TAG"

_acquire_build_lock
_remove_stale_image_tags

_step "Building image: ${BOLD}${IMAGE_TAG}${NC}"

_source_tag=""
for _candidate in "$IMAGE_TAG" "$IMAGE_VERSION_TAG" "$IMAGE_LATEST_TAG"; do
    if "$PODMAN" image exists "$_candidate" 2>/dev/null; then
        _source_tag="$_candidate"
        break
    fi
done

_apply_alias_tags() {
    local source_tag="$1"
    [[ "$USE_HUMAN_ALIASES" == true ]] || return 0
    if [[ "$source_tag" != "$IMAGE_VERSION_TAG" ]]; then
        if "$PODMAN" image exists "$IMAGE_VERSION_TAG" 2>/dev/null; then
            _verbose_info "Removing stale version tag: $IMAGE_VERSION_TAG"
            "$PODMAN" rmi "$IMAGE_VERSION_TAG" >/dev/null 2>&1 || true
        fi
        _verbose_info "Tagging ${source_tag} -> ${IMAGE_VERSION_TAG}"
        "$PODMAN" tag "$source_tag" "$IMAGE_VERSION_TAG" >/dev/null 2>&1 || true
    fi
    if [[ "$source_tag" != "$IMAGE_LATEST_TAG" ]]; then
        if "$PODMAN" image exists "$IMAGE_LATEST_TAG" 2>/dev/null; then
            _verbose_info "Removing stale latest tag: $IMAGE_LATEST_TAG"
            "$PODMAN" rmi "$IMAGE_LATEST_TAG" >/dev/null 2>&1 || true
        fi
        _verbose_info "Tagging ${source_tag} -> ${IMAGE_LATEST_TAG}"
        "$PODMAN" tag "$source_tag" "$IMAGE_LATEST_TAG" >/dev/null 2>&1 || true
    fi
    # ORDER 747-knbp — version skew: also point the INSTALLED binary's tag at
    # this image, loudly, so the rebuild cannot orphan the launch path.
    if [[ -n "$IMAGE_INSTALLED_TAG" && "$source_tag" != "$IMAGE_INSTALLED_TAG" ]]; then
        if "$PODMAN" image exists "$IMAGE_INSTALLED_TAG" 2>/dev/null; then
            "$PODMAN" rmi "$IMAGE_INSTALLED_TAG" >/dev/null 2>&1 || true
        fi
        _info "Version skew: installed binary is v${INSTALLED_VERSION}, checkout VERSION is v${IMAGE_VERSION}; also aliasing ${IMAGE_INSTALLED_TAG} so the installed tray can still launch this image"
        "$PODMAN" tag "$source_tag" "$IMAGE_INSTALLED_TAG" >/dev/null 2>&1 || true
    fi
}

if [[ "$FLAG_FORCE" == false ]] && [[ -f "$HASH_FILE" ]]; then
    LAST_HASH="$(cat "$HASH_FILE")"
    if [[ "$CURRENT_HASH" == "$LAST_HASH" ]]; then
        # Verify the image actually exists in podman.
        # @trace spec:init-incremental-builds
        if [[ -n "$_source_tag" ]]; then
            if [[ "$_source_tag" != "$IMAGE_TAG" ]]; then
                _verbose_info "Tagging ${_source_tag} -> ${IMAGE_TAG}"
                "$PODMAN" tag "$_source_tag" "$IMAGE_TAG" >/dev/null 2>&1 || true
            fi
            _apply_alias_tags "$_source_tag"
            _remove_stale_image_tags
            _info "Image ${BOLD}${IMAGE_TAG}${NC} is up to date (sources unchanged)"
            exit 0
        fi
        _warn "Hash matches but image not found in podman, rebuilding..."
    fi
fi

if [[ "$FLAG_FORCE" == true ]]; then
    _info "Force rebuild requested"
fi

# ---------------------------------------------------------------------------
# Step 2: Build image (pure podman + cache mounting)
# ---------------------------------------------------------------------------
# @trace spec:user-runtime-lifecycle, spec:podman-orchestration, spec:init-incremental-builds
BUILD_START="$(date +%s)"

_step "Building ${BOLD}${IMAGE_TAG}${NC} via podman build (Containerfile)..."

# Detect distro from Containerfile for cache mounting
# @trace spec:user-runtime-lifecycle, spec:init-incremental-builds
_detect_distro() {
    local containerfile="$1"
    if grep -q "^FROM.*fedora" "$containerfile"; then
        echo "fedora"
    elif grep -q "^FROM.*debian\|^FROM.*ubuntu" "$containerfile"; then
        echo "debian"
    elif grep -q "^FROM.*alpine" "$containerfile"; then
        echo "alpine"
    else
        echo "unknown"
    fi
}

DISTRO="$(_detect_distro "$CONTAINERFILE")"
_info "Detected base distro: ${BOLD}${DISTRO}${NC}"

# Package-manager caches are intentionally retained across builds. Containerfile
# cache mounts can reuse this directory where supported; normal Podman layer
# reuse handles the rest. Use --no-cache only for diagnostics.
#
# NOTE on the "${FOO[@]+"${FOO[@]}"}" expansions below (NO_CACHE_ARGS,
# BUILD_ARGS, CACHE_MOUNT_ARGS): under `set -u`, bash < 4.4 (stock macOS
# ships 3.2) treats "${arr[@]}" on a zero-element array as an unset-variable
# error, not an empty expansion. CACHE_MOUNT_ARGS in particular is always
# empty today (declared, never appended to). The `+` conditional-expansion
# form sidesteps the bug on old bash while behaving identically on bash 4+.
# Discovered running litmus:image-build-convergence-shape on macOS for the
# first time — see
# plan/issues/litmus-full-suite-macos-first-run-findings-2026-07-06.md.
# @trace spec:user-runtime-lifecycle, spec:init-incremental-builds
CACHE_MOUNT_ARGS=()
PACKAGE_CACHE="$HOME/.cache/tillandsias/packages"
if [[ -n "${HOME:-}" ]]; then
    mkdir -p "$PACKAGE_CACHE"
fi

# Build args: pass a resolved chromium-core image reference for framework images
BUILD_ARGS=()
# 2690-3msj: the forge Containerfile's only opt-out from the staged-decider
# refusal; forwarded only when set, so the default build refuses.
if [[ "$IMAGE_NAME" == "forge" && "${TILLANDSIAS_FORGE_PLAN_OPTIONAL:-0}" == 1 ]]; then
    BUILD_ARGS+=(--build-arg "TILLANDSIAS_FORGE_PLAN_OPTIONAL=1")
fi
if [[ "$IMAGE_NAME" == "chromium-framework" ]]; then
    resolve_chromium_core_image() {
        local candidate
        for candidate in \
            "tillandsias-chromium-core:${CURRENT_HASH}" \
            "tillandsias-chromium-core:v${IMAGE_VERSION}" \
            "tillandsias-chromium-core:latest" \
            "localhost/tillandsias-chromium-core:${CURRENT_HASH}" \
            "localhost/tillandsias-chromium-core:v${IMAGE_VERSION}" \
            "localhost/tillandsias-chromium-core:latest"; do
            if "$PODMAN" image exists "$candidate" 2>/dev/null; then
                echo "$candidate"
                return 0
            fi
        done
        return 1
    }

    CHROMIUM_CORE_IMAGE="$(resolve_chromium_core_image || true)"
    if [[ -z "$CHROMIUM_CORE_IMAGE" ]]; then
        _error "No local chromium-core image found for the framework build."
        _error "Build chromium-core first, or ensure a matching local image tag is available."
        exit 1
    fi
    BUILD_ARGS+=(--build-arg "CHROMIUM_CORE_IMAGE=${CHROMIUM_CORE_IMAGE}")
fi

# Forge's Rust toolchain layer uses cargo-binstall, which queries the GitHub API
# per crate. Anonymous requests exhaust the 60/hour rate limit (HTTP 403) and,
# with compile fallback disabled, fail the build. Forward the host's gh token (if
# logged in) as a podman build secret so binstall authenticates (5000/hour). The
# secret is mount-only — never baked into an image layer. Degrades cleanly: no
# token -> prior anonymous behaviour.
# @trace spec:default-image, spec:forge-as-only-runtime
if [[ "$IMAGE_NAME" == "forge" ]]; then
    if [[ -z "${GITHUB_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
        GITHUB_TOKEN="$(gh auth token 2>/dev/null || true)"
    fi
    if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        export GITHUB_TOKEN
        BUILD_ARGS+=(--secret "id=gh_token,env=GITHUB_TOKEN")
        _info "Forwarding gh token to forge build (cargo-binstall GitHub API auth)"
    else
        _warn "No GITHUB_TOKEN / gh auth available; cargo-binstall may hit anonymous GitHub rate limits"
    fi
fi
BUILD_ISOLATION="${TILLANDSIAS_BUILD_ISOLATION:-chroot}"
# Reuse the host user namespace for the build container itself. This avoids
# rootless build startup depending on newuidmap on hosts where /run/user/* is
# constrained, while keeping the build runtime native Podman.
BUILD_USERNS="${TILLANDSIAS_BUILD_USERNS:-host}"

_podman_rootless_diagnostic() {
    local probe_log="$1"
    local current_user current_uid current_gid subuid_lines subgid_lines
    current_user="${USER:-$(id -un 2>/dev/null || echo unknown)}"
    current_uid="$(id -u 2>/dev/null || echo unknown)"
    current_gid="$(id -g 2>/dev/null || echo unknown)"
    subuid_lines="$(grep "^${current_user}:" /etc/subuid /etc/subgid 2>/dev/null || true)"

    _error "Rootless Podman namespace setup failed before image build completed."
    _error "The subordinate UID/GID mapping is present and overlap-safe, but the host refused to write the rootless uid_map."
    _error "User: ${current_user} uid=${current_uid} gid=${current_gid}"
    if [[ -n "$subuid_lines" ]]; then
        _info "subuid/subgid entries:"
        printf '%s\n' "$subuid_lines" >&2
    else
        _warn "No subuid/subgid entries found for ${current_user}"
    fi
    _error "Probe log: $probe_log"
}

# Image builds do NOT go through the proxy — SSL bump requires CA trust
# that build containers don't have. Proxy is for runtime containers only.
# @trace spec:user-runtime-lifecycle, spec:init-incremental-builds
BUILD_ARGS+=(--http-proxy=false)
# 1955-hq7k: an EXPLICIT build network. A default `podman build` RUN step does
# not apply the user's containers.conf pasta_options (measured on macuahuitl
# 2026-11-02: with --ipv4-only set and host IPv6 dead, `podman run` fetched in
# 1 s while a default build RUN step hung ~2 min per fetch; --network=private
# took 1 s). private is valid rootless (pasta) and rootful (netavark).
# 1955-chrn: but never with --isolation chroot, which podman refuses for any
# network other than host (scripts/lib/build-network.sh).
. "$SCRIPT_DIR/lib/build-network.sh"
while IFS= read -r _net_arg; do
    [ -n "$_net_arg" ] && BUILD_ARGS+=("$_net_arg")
done < <(build_network_args "$BUILD_ISOLATION")
# Squash only the layers created by this Containerfile. Keep inherited bases
# separate so forge shares forge-base and chromium-framework shares
# chromium-core; --squash-all would duplicate those multi-gigabyte roots.
BUILD_ARGS+=(--squash --label "${IMAGE_LAYER_POLICY_LABEL}=${IMAGE_LAYER_POLICY}")

BUILD_LOG="$ROOT/build-${IMAGE_NAME}.log"
BUILD_PROGRESS_LOG="$ROOT/build-${IMAGE_NAME}-progress.jsonl"
rm -f "$BUILD_LOG" "$BUILD_PROGRESS_LOG"
# ORDER 2172-stgc (build speed): RESTAGE ONLY WHEN SOMETHING DIFFERS. The
# unconditional rm -rf + cp below recreated four directories under
# images/default on every forge build — including the hermetic fixture
# test-build-image-installed-version-alias.sh, which drives this script against
# the REAL checkout. Recreating a directory bumps images/default's mtime, and
# tillandsias-embed's build script watches images/ recursively, so every gate
# that ran the fixture made the NEXT gate recompile embed, headless and their
# dependants (measured on yoga: a docs-only commit still compiled 7 units).
# The copies are plain (cp -rp, stage-image-cheatsheets.sh's dest is a copy of
# cheatsheets/), so `diff -rq` against each source is the exact currency test.
_forge_context_current() {
    local _d
    for _d in cheatsheets cheatsheet-sources skills research; do
        [ -d "$IMAGE_DIR/$_d" ] || return 1
        diff -rq "$ROOT/$_d" "$IMAGE_DIR/$_d" >/dev/null 2>&1 || return 1
    done
    return 0
}
if [[ "$IMAGE_NAME" == "forge" ]] && _forge_context_current; then
    _info "cheatsheets, skills and research in the build context are current; not restaged (2172-stgc)"
elif [[ "$IMAGE_NAME" == "forge" ]]; then
    _step "Refreshing cheatsheets and skills in build context..."
    rm -rf "$IMAGE_DIR/cheatsheets" "$IMAGE_DIR/cheatsheet-sources" "$IMAGE_DIR/skills" "$IMAGE_DIR/research"
    # Cheatsheet staging lives in ONE place so the tree litmus:
    # cheatsheet-host-image-sync verifies is the tree the image receives
    # (order 448). Do not inline the copy here again.
    "$SCRIPT_DIR/stage-image-cheatsheets.sh" --stage >/dev/null
    cp -rp "$ROOT/cheatsheet-sources" "$IMAGE_DIR/cheatsheet-sources"
    cp -rp "$ROOT/skills" "$IMAGE_DIR/skills"
    # Research library (spec:research-records) -> COPY research/ /opt/research/
    cp -rp "$ROOT/research" "$IMAGE_DIR/research"
fi
# Log preservation: the build output is kept in $ROOT/build-*.log for agent iteration

BUILD_TIMEOUT_SECS="${TILLANDSIAS_BUILD_TIMEOUT_SECS:-1800}"
# macOS ships no GNU timeout; coreutils installs it as gtimeout. With neither,
# the build runs untimed rather than not at all — the timeout is a guard
# against a hung network fetch, not a correctness requirement.
_resolve_timeout_bin() {
    if command -v timeout >/dev/null 2>&1; then
        printf 'timeout'
    elif command -v gtimeout >/dev/null 2>&1; then
        printf 'gtimeout'
    fi
}
TIMEOUT_BIN="$(_resolve_timeout_bin)"

# 1786-tzce: the shell twin of warm_keep_id_mapping in
# crates/tillandsias-headless/src/main.rs (1785-655p). On a rootless store
# whose overlay cannot shift IDs, podman copies the whole image into an
# ID-mapped layer at its first `--userns=keep-id` create, so the first enclave
# start of a fresh image paid that copy inside its 300 s start budget. Make the
# copy here, at build time. Same question as store_supports_shifting; a store
# that shifts or cannot say is not warmed. Best-effort: a failed warm only
# means the first start pays the copy, as before.
_warm_keep_id_mapping() {
    local tag="$1" shifting name
    shifting="$("$PODMAN" info --format '{{index .Store.GraphStatus "Supports shifting"}}' 2>/dev/null || true)"
    [[ "${shifting//[[:space:]]/}" == "false" ]] || return 0
    name="tillandsias-keepid-warm-${IMAGE_NAME:-image}-$$"
    if [[ -n "$TIMEOUT_BIN" ]]; then
        "$TIMEOUT_BIN" 600 "$PODMAN" create --userns=keep-id --name "$name" "$tag" true >/dev/null || _warn "keep-id warm of ${tag} failed; its first start pays the copy"
    else
        "$PODMAN" create --userns=keep-id --name "$name" "$tag" true >/dev/null || _warn "keep-id warm of ${tag} failed; its first start pays the copy"
    fi
    "$PODMAN" rm -f "$name" >/dev/null 2>&1 || true
}
_timeout_podman_build() {
    local rc=0
    if [[ -n "$TIMEOUT_BIN" ]]; then
        "$TIMEOUT_BIN" --signal=TERM --kill-after=10 "$BUILD_TIMEOUT_SECS" "$PODMAN" build "$@" || rc=$?
    else
        "$PODMAN" build "$@" || rc=$?
    fi
    if [[ "$rc" -eq 124 ]]; then
        _error "podman build timed out after ${BUILD_TIMEOUT_SECS}s (TILLANDSIAS_BUILD_TIMEOUT_SECS to adjust)."
        _error "A package-manager layer needing a genuine network fetch can hang"
        _error "indefinitely (rather than failing fast) if this host's build-container"
        _error "egress is blocked by a firewall without a fast ECONNREFUSED/DNS-error —"
        _error "see plan/issues/build-image-vault-hang-offline-2026-07-06.md."
    fi
    return "$rc"
}

NO_CACHE_ARGS=()
if [[ "$FLAG_NO_CACHE" == true || "$FLAG_NO_CACHE" == "1" ]]; then
    _warn "Diagnostic no-cache mode enabled; Podman layers will not be reused"
    NO_CACHE_ARGS+=(--no-cache)
fi

if [[ -f "$IMAGE_DIR/Containerfile.base" ]]; then
    _step "Building base image (Containerfile.base)..."
    BASE_IMAGE_TAG="${IMAGE_LABEL_PREFIX}-base:latest"
    if _verbose_enabled; then
        _timeout_podman_build \
            --format docker \
            --progress json \
            --isolation "$BUILD_ISOLATION" \
            --userns "$BUILD_USERNS" \
            --tag "$BASE_IMAGE_TAG" \
            "${NO_CACHE_ARGS[@]+"${NO_CACHE_ARGS[@]}"}" \
            "${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}" \
            "${CACHE_MOUNT_ARGS[@]+"${CACHE_MOUNT_ARGS[@]}"}" \
            -f "$IMAGE_DIR/Containerfile.base" \
            "$IMAGE_DIR/" | tee "$BUILD_PROGRESS_LOG"
    else
        if ! _timeout_podman_build \
            --format docker \
            --progress json \
            --isolation "$BUILD_ISOLATION" \
            --userns "$BUILD_USERNS" \
            --tag "$BASE_IMAGE_TAG" \
            "${NO_CACHE_ARGS[@]+"${NO_CACHE_ARGS[@]}"}" \
            "${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}" \
            "${CACHE_MOUNT_ARGS[@]+"${CACHE_MOUNT_ARGS[@]}"}" \
            -f "$IMAGE_DIR/Containerfile.base" \
            "$IMAGE_DIR/" >"$BUILD_PROGRESS_LOG" 2>&1; then
            _error "podman build failed for ${BASE_IMAGE_TAG}"
            _error "Last build log lines:"
            tail -80 "$BUILD_PROGRESS_LOG" >&2 || true
            exit 1
        fi
    fi
    BUILD_ARGS+=(--build-arg "BASE_IMAGE=localhost/${BASE_IMAGE_TAG}")
fi

if _verbose_enabled; then
    _timeout_podman_build \
        --format docker \
        --progress json \
        --isolation "$BUILD_ISOLATION" \
        --userns "$BUILD_USERNS" \
        --tag "$IMAGE_TAG" \
        "${NO_CACHE_ARGS[@]+"${NO_CACHE_ARGS[@]}"}" \
        "${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}" \
        "${CACHE_MOUNT_ARGS[@]+"${CACHE_MOUNT_ARGS[@]}"}" \
        -f "$CONTAINERFILE" \
        "$IMAGE_DIR/" | tee "$BUILD_PROGRESS_LOG"
else
    if ! _timeout_podman_build \
        --format docker \
        --progress json \
        --isolation "$BUILD_ISOLATION" \
        --userns "$BUILD_USERNS" \
        --tag "$IMAGE_TAG" \
        "${NO_CACHE_ARGS[@]+"${NO_CACHE_ARGS[@]}"}" \
        "${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}" \
        "${CACHE_MOUNT_ARGS[@]+"${CACHE_MOUNT_ARGS[@]}"}" \
        -f "$CONTAINERFILE" \
        "$IMAGE_DIR/" >"$BUILD_PROGRESS_LOG" 2>&1; then
        if grep -Eqi 'newuidmap|read-only file system|cannot set up namespace|uid_map' "$BUILD_PROGRESS_LOG"; then
            _podman_rootless_diagnostic "$BUILD_PROGRESS_LOG"
        fi
        _error "podman build failed for ${IMAGE_TAG}"
        _error "Last build log lines:"
        tail -80 "$BUILD_PROGRESS_LOG" >&2 || true
        exit 1
    fi
fi

_apply_alias_tags "$IMAGE_TAG"
_remove_stale_image_tags

    # Verify the image exists — retry briefly because podman storage may need
    # a moment to flush after a build completes (prevents false negatives).
    # @trace spec:default-image
    _image_found=false
    for _attempt in 1 2 3; do
        if "$PODMAN" image exists "$IMAGE_TAG" 2>/dev/null; then
            _image_found=true
            break
        fi
        _warn "Image ${IMAGE_TAG} not found on attempt ${_attempt}/3, retrying..."
        sleep 1
    done

    if [[ "$_image_found" == false ]]; then
        _error "Image ${IMAGE_TAG} not found after build + 3 retries. Something went wrong."
        exit 1
    fi

    # ORDER 1073-dqtx: EXISTENCE IS NOT USABILITY, and this script already had
    # the signal that says so — it threw it away.
    #
    # MEASURED on tlatoanis-macbook-air 2026-09-05: a forge build returned 0,
    # `podman image exists` returned 0, and `podman images` listed the tag at a
    # plausible 3.03 GB, while `podman inspect` and `podman run` both died with
    # `faccessat .../overlay/1854a58890...: no such file or directory`. Three
    # green signals over an artifact that could not start. It cleared under
    # --no-cache two minutes later with the same Containerfile, so the cause is
    # layer REUSE against a backing directory absent from storage.
    #
    # The summary block below ALREADY ran `image inspect` — for the size, under
    # `2>/dev/null || echo ""` — so the one command that would have caught this
    # was being discarded into a cosmetic field. Delegated to
    # scripts/lua/verify-image-usable.lua (via _verify_image_usable) so
    # build-image, its fixture and any other caller read the same
    # implementation rather than three drifting copies.
    # Exit captured into a variable rather than tested with `if !` (795-imz3).
    _verify_image_usable "$IMAGE_TAG" >/dev/null
    _usable_rc=$?
    if [[ $_usable_rc -ne 0 ]]; then
        _error "Image ${IMAGE_TAG} was built and EXISTS, but is not usable (1073-dqtx)."
        _error "  REMEDY: TILLANDSIAS_BUILD_NO_CACHE=1 $0 ${IMAGE_NAME:-<image>} --force"
        exit 1
    fi

    _warm_keep_id_mapping "$IMAGE_TAG"

    _remove_stale_image_tags
    "$PODMAN" image prune -f 2>/dev/null || true

# Create backward-compat symlink from build-*.log to the JSON progress log
if [[ -f "$BUILD_PROGRESS_LOG" ]]; then
    ln -sf "$(basename "$BUILD_PROGRESS_LOG")" "$BUILD_LOG"
fi

# ---------------------------------------------------------------------------
# Step 5: Save hash for staleness detection
# @trace spec:init-incremental-builds
# ---------------------------------------------------------------------------
echo "$CURRENT_HASH" > "$HASH_FILE"

# Clean up any transient tarball emitted by future build backends.
if [[ -n "${TARBALL_PATH:-}" ]]; then
    rm -f "$TARBALL_PATH"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
BUILD_END="$(date +%s)"
BUILD_DURATION=$(( BUILD_END - BUILD_START ))

# Get image size
IMAGE_SIZE="$("$PODMAN" image inspect "$IMAGE_TAG" --format '{{.Size}}' 2>/dev/null || echo "")"
if [[ -n "$IMAGE_SIZE" ]]; then
    SIZE_MB=$(( IMAGE_SIZE / 1024 / 1024 ))
    SIZE_DISPLAY="${SIZE_MB} MB"
else
    SIZE_DISPLAY="unknown"
    IMAGE_SIZE=0
fi

echo ""
_info "----------------------------------------------"
_info "Image:    ${BOLD}${IMAGE_TAG}${NC}"
if [[ "$USE_HUMAN_ALIASES" == true ]]; then
    if [[ -n "$IMAGE_INSTALLED_TAG" ]]; then
        _info "Aliases:  ${IMAGE_VERSION_TAG}, ${IMAGE_LATEST_TAG}, ${IMAGE_INSTALLED_TAG} (installed binary)"
    else
        _info "Aliases:  ${IMAGE_VERSION_TAG}, ${IMAGE_LATEST_TAG} (build label ${IMAGE_BUILD_LABEL})"
    fi
fi
_info "Size:     ${SIZE_DISPLAY}"
_info "Time:     ${BUILD_DURATION}s"
_info "----------------------------------------------"

# Telemetry extraction from podman JSON progress
# @trace plan:forge-build-telemetry-2026-06-20
_extract_build_telemetry() {
    local progress_log="$1"
    local parsed
    [[ -s "$progress_log" ]] || { echo "0|0|0"; return 0; }
    command -v jq &>/dev/null || { echo "0|0|0"; return 0; }

    parsed="$("$JQ" -r '
        if .progressDetail and .progressDetail.total and .id then
            "BYTES\t\(.id)\t\(.progressDetail.total)"
        elif .stream then
            if .stream | test("Using cache") then
                "CACHE_HIT"
            elif .stream | test("^Step ") then
                "STEP"
            else empty end
        else empty end
    ' "$progress_log" 2>/dev/null | sort -u -t $'\t' -k1,2 | awk -F'\t' '
    BEGIN { bytes=0; hits=0; steps=0 }
    /^BYTES/ { bytes+=$3 }
    /^CACHE_HIT/ { hits++ }
    /^STEP/ { steps++ }
    END { print bytes "|" hits "|" steps }
    ')" || { echo "0|0|0"; return 0; }
    echo "${parsed:-0|0|0}"
}

# Telemetry tracking — shell path (legacy)
TELEMETRY_DIR="$HOME/.cache/tillandsias/telemetry"
mkdir -p "$TELEMETRY_DIR"
METRICS_FILE="$TELEMETRY_DIR/build-metrics.jsonl"

# Extract per-step telemetry from podman progress log
TELEMETRY_EXTRACT="$(_extract_build_telemetry "$BUILD_PROGRESS_LOG")"
BYTES_DOWNLOADED="${TELEMETRY_EXTRACT%%|*}"
REST="${TELEMETRY_EXTRACT#*|}"
CACHE_HIT_COUNT="${REST%%|*}"
STEP_COUNT="${REST#*|}"
TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

# Legacy metrics format (backward compat)
echo "{\"timestamp\": \"$TS\", \"image\": \"$IMAGE_NAME\", \"duration_s\": $BUILD_DURATION, \"size_bytes\": $IMAGE_SIZE, \"hash\": \"$CURRENT_HASH\", \"bytes_downloaded\": ${BYTES_DOWNLOADED:-0}, \"cache_hits\": ${CACHE_HIT_COUNT:-0}, \"steps\": ${STEP_COUNT:-0}}" >> "$METRICS_FILE"
tail -n 500 "$METRICS_FILE" > "${METRICS_FILE}.tmp" && mv "${METRICS_FILE}.tmp" "$METRICS_FILE"

# Telemetry tracking — canonical ImageBuildEvent path (converged with Rust)
# @trace plan:forge-build-telemetry-2026-06-20, slice 2
if [[ -n "${XDG_STATE_HOME:-}" ]]; then
    CANONICAL_TELEMETRY_DIR="$XDG_STATE_HOME/tillandsias"
else
    CANONICAL_TELEMETRY_DIR="$HOME/.local/state/tillandsias"
fi
mkdir -p "$CANONICAL_TELEMETRY_DIR"
CANONICAL_METRICS_FILE="$CANONICAL_TELEMETRY_DIR/image-build-events.jsonl"

# Build decision: was this a build, skip, or force?
BUILD_DECISION="build"
BUILD_REASON="source_hash_changed"
if [[ "$FLAG_FORCE" == true ]]; then
    BUILD_DECISION="force"
    BUILD_REASON="user_requested"
elif [[ -f "$HASH_FILE" ]] && [[ "$CURRENT_HASH" == "$(cat "$HASH_FILE" 2>/dev/null || true)" ]]; then
    BUILD_DECISION="skip"
    BUILD_REASON="source_hash_unchanged"
fi

# Cache result based on telemetry extraction
CACHE_RESULT="unknown"
if [[ "$FLAG_NO_CACHE" == true || "$FLAG_NO_CACHE" == "1" ]]; then
    CACHE_RESULT="disabled"
elif [[ ${CACHE_HIT_COUNT:-0} -gt 0 && ${STEP_COUNT:-0} -gt 0 ]]; then
    CACHE_RESULT="partial"
elif [[ ${STEP_COUNT:-0} -eq 0 ]]; then
    CACHE_RESULT="unknown"
fi

PODMAN_VERSION="$("$PODMAN" version --format '{{.Version}}' 2>/dev/null || echo "unknown")"

# Generate a deterministic event_id from source hash + timestamp
CACHED_EVENT_ID="$(echo "${CURRENT_HASH}-${TS}" | sha256sum 2>/dev/null | cut -c1-16 || echo "unknown")"

echo "{\
\"timestamp\": \"$TS\", \
\"event_type\": \"image.built\", \
\"actor\": \"build-image.sh\", \
\"spec_trace\": \"plan:forge-build-telemetry-2026-06-20\", \
\"image_name\": \"${IMAGE_LABEL_PREFIX}\", \
\"image_tag\": \"${IMAGE_TAG}\", \
\"build_duration_seconds\": ${BUILD_DURATION}.0, \
\"build_status\": \"success\", \
\"builder\": \"podman-build\", \
\"image_size_bytes\": ${IMAGE_SIZE:-0}, \
\"schema_version\": 1, \
\"event_id\": \"${CACHED_EVENT_ID}\", \
\"source_digest\": \"${CURRENT_HASH}\", \
\"canonical_tag\": \"${IMAGE_CANONICAL_TAG}\", \
\"version_alias\": \"${IMAGE_VERSION_TAG}\", \
\"latest_alias\": \"${IMAGE_LATEST_TAG}\", \
\"decision\": \"${BUILD_DECISION}\", \
\"reason\": \"${BUILD_REASON}\", \
\"cache_policy\": \"auto\", \
\"cache_result\": \"${CACHE_RESULT}\", \
\"bytes_downloaded\": ${BYTES_DOWNLOADED:-0}, \
\"duration_ms\": $((BUILD_DURATION * 1000)), \
\"exit_code\": 0, \
\"podman_version\": \"${PODMAN_VERSION}\", \
\"host_platform\": \"linux\"\
}" >> "$CANONICAL_METRICS_FILE"

# Generate simple dashboard if it doesn't exist or update it
DASHBOARD_FILE="$ROOT/plan/metrics-dashboard.md"
# >>> generate-dashboard (2708-itkj; extracted and run by scripts/lua/test-generate-dashboard.lua)
# The generator is Lua since its port. It never fails the build, but it is never
# SILENT either: with no runnable plan binary it says, by name, that the
# dashboard was not regenerated. plan/metrics-dashboard.md is a committed repo
# file, not an image input, so a skipped regeneration cannot ship a stale
# dashboard inside an image; the committed history is kept (766-7zqf).
if [[ -f "$ROOT/scripts/lua/generate-dashboard.lua" ]]; then
    _gd_plan="$(cd "$ROOT" && . scripts/plan-binary-probe.sh && resolve_plan_binary 2>/dev/null)" || _gd_plan=""
    case "$_gd_plan" in ./*) _gd_plan="$ROOT/${_gd_plan#./}" ;; esac
    if [[ -n "$_gd_plan" ]]; then
        "$_gd_plan" script run "$ROOT/scripts/lua/generate-dashboard.lua" -- "$METRICS_FILE" "$DASHBOARD_FILE" || true
    else
        echo "skip:generate-dashboard:no-plan-binary — $DASHBOARD_FILE was not regenerated (build with cargo build --release -p tillandsias-plan)" >&2
    fi
fi
# <<< generate-dashboard

# Explicit success exit (podman build may return non-zero even on success)
exit 0
