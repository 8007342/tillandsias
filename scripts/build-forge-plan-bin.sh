#!/usr/bin/env bash
# @trace order:1750-a4re, spec:command-policies
# Build tillandsias-plan as a static musl binary and stage it at
# images/default/policy-bin/tillandsias-plan, the forge image's Bash command-policy
# decider (/usr/local/lib/tillandsias/policy-bin/tillandsias-plan, run by
# images/default/bash-policy-hook). crates/tillandsias-embed/build.rs embeds it with
# the rest of images/, so every guest builds a forge that ships it.
#
# Called by scripts/build-sidecar.sh, so every lane that stages the router
# sidecar before compiling (build.sh, build-image.sh, build-macos-tray.sh,
# local-ci.sh, ...) stages this too. It mirrors that script: the target is
# derived from the machine (TILLANDSIAS_SIDECAR_TARGET overrides), a separate
# target dir avoids the parent cargo's lock, a content stamp skips an unchanged
# tree, and the output must be a Linux ELF of the target's arch before it is
# staged. The C toolchain is chosen below: mlua compiles Lua
# from C, which needs a musl C compiler (see THE C TOOLCHAIN).
#
# Exit: 0 staged, up to date or a named skip (TILLANDSIAS_FORGE_PLAN_OPTIONAL=1);
# 2 unsupported machine; 3/4 no/wrong artifact; 6 the decider cannot be built.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TARGET="$(bash "$SCRIPT_DIR/build-sidecar.sh" --print-target)"
# 1804-sccl: these are release + LTO musl cross builds whose bytes are
# stamp-digested and staged into images. Land run 181 died here with
# "sccache ... (exit status: 254)" on `-C linker-plugin-lto --target
# x86_64-unknown-linux-musl`, refusing build-sidecar. A cache wrapper buys little
# (two small crates, one target dir) and a wrapper failure is not a compile
# failure, so the ambient wrapper is scoped out. TILLANDSIAS_SIDECAR_SCCACHE=1 opts in.
[ "${TILLANDSIAS_SIDECAR_SCCACHE:-0}" = 1 ] || unset RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER CARGO_BUILD_RUSTC_WRAPPER
DEST="$ROOT/images/default/policy-bin/tillandsias-plan"
STAMP="$ROOT/images/default/policy-bin/.stamp"
if [ -n "${TILLANDSIAS_SIDECAR_TARGET_DIR:-}" ]; then
    TDIR="$TILLANDSIAS_SIDECAR_TARGET_DIR"
elif [ -n "${CARGO_TARGET_DIR:-}" ]; then
    case "$CARGO_TARGET_DIR" in
        /* | [A-Za-z]:[/\\]*) TDIR="${CARGO_TARGET_DIR%/}-musl" ;;
        *) TDIR="$ROOT/${CARGO_TARGET_DIR%/}-musl" ;;
    esac
else
    TDIR="$ROOT/target-musl"
fi

_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | cut -d' ' -f1
    else
        shasum -a 256 | awk '{print $1}'
    fi
}

# Every input that decides the bytes: tillandsias-plan's path-dependency
# closure, the one script it include_str!s from outside its crate, the
# workspace manifest and lock, VERSION, the target and the toolchain.
input_digest() {
    local f rel mode
    {
        printf 'target:%s\n' "$TARGET"
        printf 'rustc:%s\n' "$(rustc -V 2>/dev/null || echo unknown)"
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            rel="${f#"$ROOT"/}"
            mode="$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f" 2>/dev/null || echo 0)"
            printf '%s:%s:%s\n' "$rel" "$mode" "$(_sha256 <"$f")"
        done < <(find "$ROOT/crates/tillandsias-plan" "$ROOT/crates/tillandsias-podman" \
            "$ROOT/crates/tillandsias-msg" "$ROOT/crates/tillandsias-exec" \
            "$ROOT/scripts/lua/fleet-activity.lua" "$ROOT/Cargo.toml" "$ROOT/Cargo.lock" "$ROOT/VERSION" \
            -type f -print 2>/dev/null)
    } | LC_ALL=C sort | _sha256
}

# ORDER 2683-3q5h: the commit the staged binary was built from, read by the
# forge (lib-common.sh forge_experts_use_image_binary) to decide whether the
# checkout's crates/tillandsias-plan is newer than the image's binary. The
# last commit under the crate, not HEAD, so an unrelated commit leaves this
# file (and the embedded image) unchanged. A dirty crate records nothing: the
# forge then treats the checkout as newer and builds in the background.
SOURCE_COMMIT="$ROOT/images/default/policy-bin/source-commit"
record_source_commit() {
    local c=""
    if [ -z "$(git -C "$ROOT" status --porcelain -- crates/tillandsias-plan 2>/dev/null)" ]; then
        c="$(git -C "$ROOT" log -1 --format=%H -- crates/tillandsias-plan 2>/dev/null || true)"
    fi
    [ "$(cat "$SOURCE_COMMIT" 2>/dev/null || true)" = "$c" ] && return 0
    printf '%s\n' "$c" >"$SOURCE_COMMIT"
}

if [ -f "$DEST" ] && [ -f "$STAMP" ] && [ "${TILLANDSIAS_SIDECAR_FORCE_REBUILD:-0}" != 1 ]; then
    want_in="$(sed -n 's/^inputs=//p' "$STAMP")"
    want_out="$(sed -n 's/^output=//p' "$STAMP")"
    if [ -n "$want_in" ] && [ "$(_sha256 <"$DEST")" = "$want_out" ] && [ "$(input_digest)" = "$want_in" ]; then
        echo "[build-forge-plan-bin] up-to-date: ${DEST}"
        record_source_commit
        exit 0
    fi
fi

# THE C TOOLCHAIN. mlua vendors Lua as C, and a glibc gcc cannot build it for
# musl: its headers rename fopen/fseeko/... to the *64 symbols musl does not
# export, so the link fails (measured on lenovinha, Fedora gcc, 2026-10-16).
# In order: a CC_<triple> the caller set; a musl gcc on PATH; cargo zigbuild
# (darwin, where build-macos-tray.sh already needs it); a pinned Debian rust
# container with musl-tools (podman hosts). With none, nothing is staged and a
# named warning says what the forge will do: refuse every Claude Bash command.
cc_var="CC_$(printf '%s' "$TARGET" | tr '-' '_')"
arch="${TARGET%%-*}"
# no_decider <token> <why> — the decider could not be built. LOUD by default
# (coordinator ruling on 1750-a4re): a forge image built without it refuses
# every Claude Bash command, which surfaces only at runtime, so every lane that
# builds an image must stop here. A compile-only lane (`build.sh --check`,
# `--test`, a bare debug build, local-ci, the litmus runner) sets
# TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 and gets a NAMED skip instead. The image
# and release lanes never set it (build.sh --install/--release/--ci-full,
# build-image.sh; the release builds the decider through nix).
no_decider() {
    # 2690-3msj: never honoured in a release build (the signal
    # lib-build-version.sh and release.yml use).
    if [ "${TILLANDSIAS_FORGE_PLAN_OPTIONAL:-0}" = 1 ] && [ "${TILLANDSIAS_RELEASE_BUILD:-}" = 1 ]; then
        echo "refused:forge-image:plan-optional-in-release — TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 is not honoured when TILLANDSIAS_RELEASE_BUILD=1 ($1: $2) (2690-3msj)" >&2
        echo "  why: a release build must carry the bash-policy decider; without it the forge refuses every Claude Bash command" >&2
        echo "  remedy: unset TILLANDSIAS_FORGE_PLAN_OPTIONAL for release builds (or unset TILLANDSIAS_RELEASE_BUILD for a compile-only lane)" >&2
        exit 6
    fi
    if [ "${TILLANDSIAS_FORGE_PLAN_OPTIONAL:-0}" = 1 ]; then
        echo "WARNING: TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 honoured: no bash-policy decider will be in a forge built from this tree (it refuses every Claude Bash command) and every tillandsias-plan helper is disabled (2690-3msj)" >&2
        echo "skip:forge-plan-bin:$1 — $2; ${DEST} not staged (a compile-only lane; an image built from this tree would refuse every Claude Bash command)" >&2
        exit 0
    fi
    echo "refused:forge-plan-bin:$1 — $2, so the forge's Bash policy decider cannot be built (1750-a4re)" >&2
    echo "  why: a forge image built without the decider refuses every Claude Bash command, and only at runtime" >&2
    echo "  remedy: install musl-gcc (Fedora: musl-gcc, Debian: musl-tools) or cargo-zigbuild, or run where podman can pull rust:<pin>-slim" >&2
    exit 6
}
# TILLANDSIAS_FORGE_PLAN_NO_HOST_TOOLCHAIN=1 ignores the host's musl gcc and
# cargo-zigbuild, as TILLANDSIAS_FORGE_PLAN_NO_CONTAINER=1 ignores podman: the
# seams test-forge-plan-bin-staging.lua uses to model a host with none, since a
# landing host may ship musl-gcc in /usr/bin (land run 129, 2026-10-17).
host_tc=1
[ "${TILLANDSIAS_FORGE_PLAN_NO_HOST_TOOLCHAIN:-0}" = 1 ] && host_tc=0
# No host cargo (Silverblue: cargo lives in the tillandsias-builder toolbox,
# land run 274 died on "cargo: command not found" because musl-gcc IS in
# /usr/bin): build through the toolbox, the same selection
# scripts/lua/plan-rebuild-remedy.lua makes. NO_HOST_TOOLCHAIN masks it too.
has_builder_toolbox() {
    command -v toolbox >/dev/null 2>&1 || return 1
    local l
    l="$(toolbox list -c 2>/dev/null)" || return 1
    grep -q 'tillandsias-builder' <<<"$l"
}
mode=""
if [ "$host_tc" = 1 ] && ! command -v cargo >/dev/null 2>&1 && [ -z "${TOOLBOX_PATH:-}" ] && has_builder_toolbox; then
    mode=toolbox
elif [ "$host_tc" = 1 ] && [ -n "${!cc_var:-}" ]; then
    mode=cargo
elif [ "$host_tc" = 1 ] && { command -v "${arch}-linux-musl-gcc" >/dev/null 2>&1 || command -v musl-gcc >/dev/null 2>&1; }; then
    mode=cargo
elif [ "$host_tc" = 1 ] && command -v cargo-zigbuild >/dev/null 2>&1; then
    mode=zigbuild
elif command -v podman >/dev/null 2>&1 && [ "${TILLANDSIAS_FORGE_PLAN_NO_CONTAINER:-0}" != 1 ]; then
    mode=container
fi
SRC="$TDIR/$TARGET/release/tillandsias-plan"
case "$mode" in
    cargo | zigbuild)
        if command -v rustup >/dev/null 2>&1; then
            rustup target list --installed | grep -qx "$TARGET" || rustup target add "$TARGET"
        fi
        sub=build
        [ "$mode" = zigbuild ] && sub=zigbuild
        echo "[build-forge-plan-bin] cargo $sub --release --target ${TARGET} -p tillandsias-plan"
        (cd "$ROOT" && CARGO_TARGET_DIR="$TDIR" cargo "$sub" --release --target "$TARGET" -p tillandsias-plan --bin tillandsias-plan)
        ;;
    toolbox)
        echo "[build-forge-plan-bin] no host cargo: cargo build --release --target ${TARGET} -p tillandsias-plan in the tillandsias-builder toolbox"
        if ! (cd "$ROOT" && toolbox run -c tillandsias-builder env CARGO_TARGET_DIR="$TDIR" \
                cargo build --release --target "$TARGET" -p tillandsias-plan --bin tillandsias-plan); then
            no_decider toolbox-build-failed "the tillandsias-builder toolbox build failed"
        fi
        ;;
    container)
        # The toolchain inside is the one rust-toolchain.toml pins (rustup reads
        # it from the mounted tree). The target dir persists under $TDIR.
        image="docker.io/library/rust:$(sed -n 's/^channel = "\(.*\)"/\1/p' "$ROOT/rust-toolchain.toml")-slim"
        # The registry lives in the user cache, never in the checkout: crates
        # carry their own .py helpers, and check-no-python-scripts scans the tree.
        registry="${XDG_CACHE_HOME:-$HOME/.cache}/tillandsias/forge-plan-cargo-registry"
        # Both bind sources must exist: podman refuses a missing one ("statfs
        # …/target-musl: no such file or directory"), which on a fresh checkout
        # with no musl gcc aborted build-sidecar.sh under set -e, so the router
        # sidecar was never staged and every cargo build panicked in
        # crates/tillandsias-embed/build.rs (measured, lenovinha, 2026-10-17).
        mkdir -p "$registry" "$TDIR"
        echo "[build-forge-plan-bin] no musl C toolchain on this host: building in ${image} (musl-tools)"
        if ! podman run --rm --security-opt label=disable \
            -v "$ROOT:/src" -v "$TDIR:/musl-target" -v "$registry:/usr/local/cargo/registry" \
            -w /src -e CARGO_TARGET_DIR=/musl-target "$image" sh -c \
            "apt-get -qq update >/dev/null && apt-get -qq install -y musl-tools >/dev/null 2>&1 \
             && rustup target add ${TARGET} >/dev/null 2>&1 \
             && cargo build --release --target ${TARGET} -p tillandsias-plan --bin tillandsias-plan"; then
            no_decider container-build-failed "the ${image} build failed (offline, or the image cannot be pulled)"
        fi
        ;;
    *)
        no_decider no-musl-toolchain "this host has no musl C compiler, no cargo-zigbuild and no podman"
        ;;
esac
[ -f "$SRC" ] || { echo "[build-forge-plan-bin] ERROR: build succeeded but no binary at $SRC" >&2; exit 3; }
strip "$SRC" 2>/dev/null || true

case "$TARGET" in
    x86_64-*) want_arch='x86-64' ;;
    aarch64-*) want_arch='aarch64' ;;
    *) want_arch='' ;;
esac
desc="$(file -b "$SRC")"
case "$desc" in
    ELF*) ;;
    *) echo "[build-forge-plan-bin] ERROR: not a Linux ELF, not staged: $desc" >&2; exit 4 ;;
esac
if [ -n "$want_arch" ] && ! grep -qi <<<"$desc" -- "$want_arch"; then
    echo "[build-forge-plan-bin] ERROR: '$desc' is not ${TARGET}: wrong-arch artifact, not staged" >&2
    exit 4
fi

if [ -f "$DEST" ] && cmp -s "$SRC" "$DEST"; then
    echo "[build-forge-plan-bin] staged copy already byte-identical: ${DEST}"
else
    install -m 0755 "$SRC" "$DEST"
    echo "[build-forge-plan-bin] staged: ${DEST} ($(du -h "$DEST" | cut -f1))"
fi
tmp="$(mktemp "${STAMP}.XXXXXX")"
printf '# forge tillandsias-plan evaluation stamp (1750-a4re). Gitignored; delete to rebuild.\ninputs=%s\noutput=%s\n' \
    "$(input_digest)" "$(_sha256 <"$DEST")" >"$tmp"
mv -f "$tmp" "$STAMP"
record_source_commit
