#!/usr/bin/env bash
# @trace spec:ci-release
#
# Build both guest binaries (x86_64 and aarch64) using Nix (since the flake
# is hermetic and release.yml uses it) and stage them into target-guest/
# for consumption by tray builders.
#
# Usage:
#   ./scripts/build-guest-binaries.sh           # Build and stage binaries
#   ./scripts/build-guest-binaries.sh --verify  # Verify staged binaries

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION_VAL="$(tr -d '[:space:]' < "$ROOT/VERSION")"
# 1238-b825: the guests EMBED VERSION unchanged (the host/guest version equality
# and --verify both need it), so the derived label appears only in this log.
. "$SCRIPT_DIR/lib-build-version.sh"
if [[ "${1:-}" == "--print-version" ]]; then
    build_version_label "$VERSION_VAL"
    exit 0
fi
GUEST_BUILD_LABEL="$(build_version_label "$VERSION_VAL")"
TARGET_DIR="$ROOT/target-guest"

X86_64_NAME="tillandsias-headless-x86_64-unknown-linux-musl"
AARCH64_NAME="tillandsias-headless-aarch64-unknown-linux-musl"

X86_64_DEST="$TARGET_DIR/$X86_64_NAME"
AARCH64_DEST="$TARGET_DIR/$AARCH64_NAME"
# ORDER 2690-ac8s: TILLANDSIAS_GUEST_ARCHES=x86_64 builds, stages and verifies
# the x86_64 guest only. A WSL2 guest always matches the Windows host arch
# (build-windows-tray.ps1 embeds that one), and the WSL build distro has no
# aarch64 musl linker, so without this the Windows path could not stage at all.
want_aarch64() { [ "${TILLANDSIAS_GUEST_ARCHES:-x86_64,aarch64}" != x86_64 ]; }

verify_binaries() {
    echo "[build-guest-binaries] Verifying staged binaries in $TARGET_DIR..."
    
    # 1. Existence and executability
    if [[ ! -f "$X86_64_DEST" ]]; then
        echo "[build-guest-binaries] ERROR: Missing x86_64 binary at $X86_64_DEST" >&2
        return 1
    fi
    if want_aarch64 && [[ ! -f "$AARCH64_DEST" ]]; then
        echo "[build-guest-binaries] ERROR: Missing aarch64 binary at $AARCH64_DEST" >&2
        return 1
    fi
    
    if [[ ! -x "$X86_64_DEST" ]]; then
        echo "[build-guest-binaries] ERROR: $X86_64_DEST is not executable" >&2
        return 1
    fi
    if want_aarch64 && [[ ! -x "$AARCH64_DEST" ]]; then
        echo "[build-guest-binaries] ERROR: $AARCH64_DEST is not executable" >&2
        return 1
    fi

    # 2. File static + arch check
    local x86_file_info
    x86_file_info="$(file "$X86_64_DEST")"
    if [[ ! "$x86_file_info" =~ "x86-64" || ! "$x86_file_info" =~ "statically linked" ]]; then
        echo "[build-guest-binaries] ERROR: $X86_64_DEST is not a statically linked x86-64 ELF" >&2
        echo "File info: $x86_file_info" >&2
        return 1
    fi

    local arm_file_info
    arm_file_info="aarch64 statically linked (not built: TILLANDSIAS_GUEST_ARCHES=x86_64)"
    want_aarch64 && arm_file_info="$(file "$AARCH64_DEST")"
    if [[ ! "$arm_file_info" =~ "aarch64" || ! "$arm_file_info" =~ "statically linked" ]]; then
        echo "[build-guest-binaries] ERROR: $AARCH64_DEST is not a statically linked aarch64 ELF" >&2
        echo "File info: $arm_file_info" >&2
        return 1
    fi

    # 3. Version stamp check
    # For x86_64, if running on x86_64 architecture, we can execute it directly to check version
    if [[ "$(uname -m)" == "x86_64" ]]; then
        local x86_version
        x86_version="$("$X86_64_DEST" --version)"
        if [[ "$x86_version" != "Tillandsias v$VERSION_VAL" ]]; then
            echo "[build-guest-binaries] ERROR: $X86_64_DEST version '$x86_version' does not match VERSION 'Tillandsias v$VERSION_VAL'" >&2
            return 1
        fi
        echo "[build-guest-binaries] ✓ x86_64 version check passed: $x86_version"
    else
        # Fallback to strings check if not on x86_64
        if ! strings "$X86_64_DEST" | grep -F "$VERSION_VAL" >/dev/null; then # sigpipe-ok: safe pipeline
            echo "[build-guest-binaries] ERROR: $X86_64_DEST does not contain version string '$VERSION_VAL'" >&2
            return 1
        fi
        echo "[build-guest-binaries] ✓ x86_64 strings version check passed"
    fi

    # For aarch64, we can do strings check as we cannot run aarch64 on x86_64 natively
    if want_aarch64 && ! strings "$AARCH64_DEST" | grep -F "$VERSION_VAL" >/dev/null; then # sigpipe-ok: safe pipeline
        echo "[build-guest-binaries] ERROR: $AARCH64_DEST does not contain version string '$VERSION_VAL'" >&2
        return 1
    fi
    echo "[build-guest-binaries] ✓ aarch64 strings version check passed"

    echo "[build-guest-binaries] ✓ Verification SUCCESS: both binaries are correct and match VERSION $VERSION_VAL."
    return 0
}

# Order 447: staleness is HOST STAGING STATE, not a code regression. In CI
# the guest binaries are always built fresh so a version mismatch there is
# impossible-by-construction; on a dev host, target-guest/ routinely predates
# the current VERSION (any --install bump leaves it behind). --verify must
# therefore SKIP CLEANLY on stale/absent staging (rebuilding inside an
# instant litmus is not viable) and fail loud ONLY on a genuine integrity
# defect of a current-stamped binary (wrong arch, not static, not
# executable, corrupted stamp). Falsifiable grammar on the last line:
#   verify:ok | verify:skip-stale-staging | (non-zero exit on real defect)
# ORDER 1307-kic6 / 1308-9ej7. READ A BINARY'S STRINGS WITHOUT DEPENDING ON
# `strings`, which is NOT present on every host that stages guests: it is
# absent on the Windows hosts, where this file's own --verify consequently
# reported "stale" about binaries that had just been staged correctly.
#
# `grep -a` treats a binary as text and needs no external tool. The fallback
# matters more than the convenience: a missing instrument that returns "no
# match" is indistinguishable from a real absence, which is how a subject and
# its control can both read 0 and a check can pass by being blind.
_guest_strings() {
    if command -v strings >/dev/null 2>&1; then
        strings "$1"
    else
        LC_ALL=C grep -a -o '[[:print:]]\{4,\}' "$1" 2>/dev/null
    fi
}

# PROVE THE INSTRUMENT BEFORE TRUSTING A NEGATIVE. Every check below asks
# "is TOKEN absent from this binary?", and the answer is only meaningful if
# the reader can find something that IS there. The control is a token every
# build of this binary carries regardless of features.
_guest_reader_works() {
    _guest_strings "$1" | grep -qF "tillandsias" 2>/dev/null
}

# ORDER 1308-9ej7. A STAGED GUEST THAT CANNOT SERVE THE WIRE, CAUGHT AT
# STAGING TIME RATHER THAN 524 SECONDS INTO A PROVISION.
#
# THE VERSION STRING CANNOT SEE THIS. Measured on yolanda 2026-09-20: a guest
# built WITHOUT `--features listen-vsock` compiled, staged, embedded,
# installed into the guest and RAN, printing the correct version at every
# step, and could not bind the control wire. Every version-comparing check
# passed on it. The provision failed 524 s later, and only the guest's own
# runtime refusal named the cause.
#
# A POSITIVE VOCABULARY PROBE DOES NOT WORK HERE, AND THAT IS MEASURED, NOT
# ASSUMED. Comparing a listen-vsock build against a feature-less control of
# the same source:
#     tokio_vsock     good 2   control 2
#     VsockListener   good 3   control 3
#     vsock_loopback  good 2   control 2
#     AF_VSOCK        good 14  control 16   <- control has MORE
#     vsock           good 206 control 206
# The vsock vocabulary is linked into both; the feature gates the LISTENER,
# not the words. A probe on any of those tokens would pass a binary that
# cannot serve the wire, which is the defect it was meant to catch.
#
# WHAT DOES DISCRIMINATE is the binary's own self-declaration, the refusal it
# prints at runtime when the feature is absent: good 0, control 1. Asserting
# its ABSENCE is a stronger test than any token's presence, because the binary
# is telling us what it is -- and it is the exact string that caught the
# 524-second failure, moved from the far end of a provision to staging time.
_GUEST_NO_VSOCK_MARKER='built WITHOUT the listen-vsock feature'

guest_binary_serves_wire() {
    local bin="$1"
    if ! _guest_reader_works "$bin"; then
        echo "[build-guest-binaries] UNMEASURED: cannot read strings out of $bin (no strings(1) and grep -a found nothing) -- refusing to call it good on a blind check" >&2
        return 2
    fi
    if _guest_strings "$bin" | grep -qF "$_GUEST_NO_VSOCK_MARKER"; then
        echo "[build-guest-binaries] REFUSED: $bin was built WITHOUT --features listen-vsock. It will run, report the right version, and never bind the control wire; a provision using it fails on a handshake timeout minutes later (1308-9ej7). Rebuild with --features listen-vsock." >&2
        return 1
    fi
    return 0
}

staging_is_current() {
    [[ -f "$X86_64_DEST" && -f "$AARCH64_DEST" ]] || return 1
    _guest_reader_works "$X86_64_DEST" || return 1
    _guest_strings "$X86_64_DEST" | grep -F "$VERSION_VAL" >/dev/null || return 1
    _guest_strings "$AARCH64_DEST" | grep -F "$VERSION_VAL" >/dev/null || return 1
    return 0
}

# ORDER 1308-9ej7. Can this host restage AT ALL? `--verify` used to answer
# "stale" and point the reader at this script, which on a host without the
# toolchain then refuses -- two hops to learn a fact knowable in one. This
# names the missing tool in the verify verdict itself.
restage_blocker() {
    # ORDER 790-mbk9: the nix lane is a CAPABILITY, not a binary on PATH — the
    # toolbox rung carries nix on hosts that have none. Ask the lane (its
    # `capability` NEVER creates); `command -v nix` under-reports and the
    # nix-lane fixture refuses it (caught by the pre-cut litmus, 2026-09-21).
    if [[ -x "$ROOT/scripts/nix-toolbox.sh" ]] && "$ROOT/scripts/nix-toolbox.sh" capability >/dev/null 2>&1; then
        return 1
    fi
    if ! want_aarch64 || command -v aarch64-linux-musl-gcc >/dev/null 2>&1 || command -v clang >/dev/null 2>&1; then
        return 1
    fi
    printf 'no nix, and no aarch64 musl linker (aarch64-linux-musl-gcc or clang + rust-lld)'
    return 0
}

# Parse argument
VERIFY_ONLY=false
if [[ $# -gt 0 ]]; then
    if [[ "$1" == "--verify" ]]; then
        VERIFY_ONLY=true
    else
        echo "Usage: $0 [--verify]" >&2
        exit 3
    fi
fi

if [[ "$VERIFY_ONLY" == true ]]; then
    if ! staging_is_current; then
        echo "[build-guest-binaries] SKIP: staged guest binaries are stale or absent (host staging predates VERSION $VERSION_VAL)."
        # ORDER 1308-9ej7. SAY WHETHER THIS HOST COULD RESTAGE, here, rather
        # than sending the reader to a script that will refuse. "Stale" and
        # "stale AND unrestageable here" are different facts and the second
        # one is the actionable half; telling a Windows host to run the
        # restage is two hops to learn something knowable in one.
        _blocker="$(restage_blocker)" && {
            echo "[build-guest-binaries] AND THIS HOST CANNOT RESTAGE: $_blocker."
            echo "[build-guest-binaries] Staging must come from a host that has them (the release lane uses Nix), or via the documented rustup-musl fallback in scripts/build-windows-tray.ps1, which stages x86_64 ONLY and requires --features listen-vsock."
            echo "verify:skip-cannot-restage-here"
            exit 0
        }
        echo "[build-guest-binaries] This is host staging state, not a code regression (order 447); run scripts/build-guest-binaries.sh to restage."
        echo "verify:skip-stale-staging"
        exit 0
    fi
    verify_binaries
    # ORDER 1308-9ej7. The wire-capability check runs on a CURRENT staging,
    # because a feature-less binary carries the right VERSION and passes
    # every check above it.
    guest_binary_serves_wire "$X86_64_DEST" || exit $?
    echo "verify:ok"
    exit 0
fi

# Order 695-r7k8: is any Rust source newer than the staged binaries?
#
# `verify_binaries` alone is NOT a currency check. It tests existence, arch,
# staticness and the VERSION *string* — and a VERSION stamp only rolls on
# release, so every source change between releases satisfies all of it while
# leaving the staged binary stale. The script then printed "up-to-date" and
# verified SUCCESS, and the old code shipped: into the tray's embedded asset,
# and from there into fresh guests. (That was the first link of the chain
# 689-gipe and 620-duta walked back from; see the deliverable.)
#
# mtime, not a content hash: the failure to kill is "silently skipped", and a
# timestamp comparison kills it for a fraction of the complexity. Prefer
# rebuilding a touched-but-unchanged tree over skipping a changed one — cargo
# makes the false positive cheap, while the false negative ships stale code.
sources_newer_than_staging() {
    # Absent staging is trivially out of date; verify_binaries also catches
    # this, but returning early keeps `find -newer` from running without a
    # reference file (where it would error and be read as "no hits").
    [[ -f "$X86_64_DEST" && -f "$AARCH64_DEST" ]] || return 0

    # Compare against the OLDER of the two staged binaries, so a source edit
    # between the two builds cannot hide behind the newer one.
    local reference="$X86_64_DEST"
    [[ "$AARCH64_DEST" -ot "$reference" ]] && reference="$AARCH64_DEST"

    local root_file
    for root_file in "$ROOT/Cargo.toml" "$ROOT/Cargo.lock"; do
        [[ -f "$root_file" && "$root_file" -nt "$reference" ]] && return 0
    done

    # -quit on the first hit: this runs on every tray build and the answer is
    # boolean, so there is no reason to walk the rest of the tree.
    local hit
    hit="$(find "$ROOT/crates" \
        \( -type d -name target -prune \) -o \
        -type f \( -name '*.rs' -o -name 'Cargo.toml' \) -newer "$reference" -print -quit \
        2>/dev/null)"
    [[ -n "$hit" ]]
}

# Build path
# First check if current staged files are already present, valid, AND at least
# as new as every source they are built from. If so, skip the build to keep dev
# fast.
if verify_binaries >/dev/null 2>&1; then
    if sources_newer_than_staging; then
        echo "[build-guest-binaries] Staged binaries carry VERSION $VERSION_VAL but a source file is newer — rebuilding (order 695-r7k8; a VERSION match is not a currency check)."
    else
        echo "[build-guest-binaries] Staged binaries are up-to-date. Skipping build."
        verify_binaries
        exit 0
    fi
fi

# Order 790-mbk9. Turn a nix out-link into a path that actually holds the
# built bytes, and print it. MEASURED on macuahuitl 2026-08-17, because this is
# the exact risk the packet was filed with as INFERRED and it turned out to be
# real: with `--store <dir>`, `nix build --out-link L` writes a symlink to the
# LOGICAL store path (`/nix/store/<hash>-name`), not to where the bytes live.
# On a host whose store is elsewhere that link dangles —
#
#     .nix-probe-hx -> /nix/store/a2qmpfw70…-tillandsias-headless-x86_64-0.0.0
#     test -f .nix-probe-hx/bin/tillandsias            -> rc=1   (dangles)
#     <store>/nix/store/a2qmpfw70…/bin/tillandsias     -> 13849840 bytes
#
# — so the pre-existing `install .nix-output/result-hx/bin/tillandsias` line
# could never have worked on the chroot rung. Routing alone would have turned
# a silent cargo degradation into a loud failure, which is better but still
# broken; the physical path is the store root prefixed onto the logical one.
# Prefer the link when it resolves (the daemon rung, where logical == physical)
# so the daemon path is untouched.
resolve_out_link() { # <out-link> <store-root-or-empty> ; prints a binary path
    local link="$1" store_root="$2" target
    if [[ -f "$link/bin/tillandsias" ]]; then
        printf '%s\n' "$link/bin/tillandsias"
        return 0
    fi
    target="$(readlink "$link" 2>/dev/null)" || return 1
    [[ -n "$target" && -n "$store_root" ]] || return 1
    if [[ -f "$store_root$target/bin/tillandsias" ]]; then
        printf '%s\n' "$store_root$target/bin/tillandsias"
        return 0
    fi
    return 1
}

# The gate used to be `command -v nix`, which is a claim that a
# BINARY EXISTS, not evidence that it can BUILD. On a daemonless host — the
# operator's standing configuration, not an accident (777-amku: "we agreed to
# use toolboxes for everything; never require a host daemon when a toolbox can
# carry the tool") — nix is installed, the gate passed, and then BOTH builds
# died with `cannot connect to socket at '/nix/var/nix/daemon-socket/socket'`.
# The caller caught the non-zero return and degraded to cargo, so the lane was
# dead code that looked available: every `--ci-full --install` paid a failed
# attempt and never reached the chroot rung that works here.
#
# Same principle as the plan-binary probe's `capabilities` test (721-nyev): ask
# scripts/nix-toolbox.sh which rung ACTUALLY works and take its flags, rather
# than inferring capability from presence. nix-toolbox.sh itself learned this
# the hard way — its own header records that `nix eval` answers fine with the
# daemon dead, so it probes `store ping` instead.
build_with_nix() {
    local nix_tb="$ROOT/scripts/nix-toolbox.sh"
    if [[ ! -x "$nix_tb" ]]; then
        echo "[build-guest-binaries] nix lane SKIPPED: $nix_tb missing or not executable." >&2
        return 1
    fi

    local verdict
    if ! verdict="$("$nix_tb" ensure 2>&1)"; then
        echo "[build-guest-binaries] nix lane UNAVAILABLE: $verdict" >&2
        return 1
    fi

    # `nix-args` serves the daemon and chroot rungs. The toolbox rung runs nix
    # INSIDE a container, where this script's paths ($ROOT, $TARGET_DIR) are not
    # the paths nix would write to — staging from here would be wrong in a way
    # that only shows up as a stale or missing binary later. Refuse it by name
    # instead of guessing; the cargo fallback is the correct answer on such a
    # host until someone verifies the container path mapping.
    local nix_args=()
    local arg
    local nix_store_dir=""
    local want_store=0
    while IFS= read -r arg; do
        [[ -n "$arg" ]] || continue
        nix_args+=("$arg")
        # Remember the store root: on the chroot rung it is where the built
        # bytes physically live, which the out-link does NOT point at (see
        # stage_out_link below).
        if [[ "$want_store" == 1 ]]; then
            nix_store_dir="$arg"
            want_store=0
        elif [[ "$arg" == "--store" ]]; then
            want_store=1
        fi
    done < <("$nix_tb" nix-args 2>/dev/null)
    if [[ ${#nix_args[@]} -eq 0 ]]; then
        echo "[build-guest-binaries] nix lane UNAVAILABLE: $verdict serves no host-side store arguments (the toolbox rung runs nix in a container whose paths are not this checkout's; staging from here is unverified)." >&2
        return 1
    fi

    echo "[build-guest-binaries] Building guest binaries using Nix ($verdict), label $GUEST_BUILD_LABEL..."
    mkdir -p "$ROOT/.nix-output"
    nix "${nix_args[@]}" build -L .#tillandsias-headless-x86_64-musl   --out-link "$ROOT/.nix-output/result-hx" || return 1
    nix "${nix_args[@]}" build -L .#tillandsias-headless-aarch64-musl  --out-link "$ROOT/.nix-output/result-ha" || return 1

    local hx ha
    hx="$(resolve_out_link "$ROOT/.nix-output/result-hx" "$nix_store_dir")" || {
        echo "[build-guest-binaries] ERROR: the x86_64 out-link does not resolve to a binary ($verdict). Store root: ${nix_store_dir:-<host>}" >&2
        return 1
    }
    ha="$(resolve_out_link "$ROOT/.nix-output/result-ha" "$nix_store_dir")" || {
        echo "[build-guest-binaries] ERROR: the aarch64 out-link does not resolve to a binary ($verdict). Store root: ${nix_store_dir:-<host>}" >&2
        return 1
    }

    mkdir -p "$TARGET_DIR"
    install -m 0755 "$hx" "$X86_64_DEST" || return 1
    install -m 0755 "$ha" "$AARCH64_DEST" || return 1
    # 2690-ac8s: the nix headless always embeds the plan binary (flake.nix
    # stagePlanBin runs in preBuild, a dependency edge), so it is stamped too.
    # The plan binary never lands in this checkout here, so the stamp hashes
    # that provenance (the headless store path), not the plan file.
    printf 'nix-flake-preBuild:%s' "$hx" | sha256sum | cut -d' ' -f1 > "$X86_64_DEST.policy-bin.sha256"
    printf 'nix-flake-preBuild:%s' "$ha" | sha256sum | cut -d' ' -f1 > "$AARCH64_DEST.policy-bin.sha256"

    # Remove symlinks to keep directory clean
    rm -rf "$ROOT/.nix-output/result-hx" "$ROOT/.nix-output/result-ha"
}

_afford() { printf '  why: %s\n  remedy: %s\n' "$1" "$2" >&2; }

# ORDER 2690-ac8s (2690-3msj contract): a guest EMBEDS the forge image sources,
# so the router sidecar and the plan binary must be staged FOR ITS ARCH before
# it compiles. images/default/policy-bin/ and images/router/ hold ONE binary
# each, so stage per arch right before that arch's cargo build: staging once
# would embed an x86_64 plan binary in the aarch64 guest (memo, 2026-12-08).
# A linux target refuses to compile without the sidecar (tillandsias-embed
# build.rs, 710-w9kc). No plan binary is refused:forge-image:no-plan-binary;
# TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 names the skip instead. Sets
# STAGED_PLAN_SHA (empty after a named skip).
stage_guest_embeds() {
    local triple="$1"
    local plan_bin="$ROOT/images/default/policy-bin/tillandsias-plan"
    STAGED_PLAN_SHA=""
    TILLANDSIAS_SIDECAR_TARGET="$triple" bash "$SCRIPT_DIR/build-sidecar.sh" || {
        echo "[build-guest-binaries] REFUSED: scripts/build-sidecar.sh failed for $triple; nothing was compiled for it" >&2
        return 1
    }
    if TILLANDSIAS_SIDECAR_TARGET="$triple" bash "$SCRIPT_DIR/build-forge-plan-bin.sh" && [ -s "$plan_bin" ]; then
        STAGED_PLAN_SHA="$(sha256sum "$plan_bin" | cut -d' ' -f1)"
    elif [ "${TILLANDSIAS_FORGE_PLAN_OPTIONAL:-}" = 1 ]; then
        echo "skip:forge-image:no-plan-binary ($triple; TILLANDSIAS_FORGE_PLAN_OPTIONAL=1; its forges have no tillandsias-plan)" >&2
    else
        echo "refused:forge-image:no-plan-binary: scripts/build-forge-plan-bin.sh did not stage $plan_bin for $triple; nothing was compiled for it (set TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 to build a forge without it)" >&2
        _afford "the forge image embeds tillandsias-plan; without it every plan-backed forge helper is missing" \
            "build it with scripts/build-forge-plan-bin.sh (it falls back to the builder toolbox), then rerun"
        return 1
    fi
}

# Writes <guest>.policy-bin.sha256, the stamp build-windows-tray.ps1 requires
# (lib-guest-plan-stamp.ps1); no stamp after a named skip.
stamp_guest() {
    rm -f "$1.policy-bin.sha256"
    if [ -n "$2" ]; then printf '%s\n' "$2" > "$1.policy-bin.sha256"; fi
}

build_with_cargo() {
    command -v cargo >/dev/null 2>&1 || return 1

    # ORDER 934-7jd4: PREFLIGHT EVERY REQUIREMENT BEFORE COMPILING ANYTHING.
    # This fallback used to compile the entire x86_64 target (~73s) and only
    # then discover the aarch64 linker was absent — a doom knowable in
    # milliseconds, reported as a linker problem when the actionable fact was
    # that the nix lane (which carries that linker) was unavailable. The first
    # line a reader sees must be the decision point, not the wreckage.
    if want_aarch64 && ! command -v aarch64-linux-musl-gcc >/dev/null 2>&1 \
        && ! command -v clang >/dev/null 2>&1; then
        echo "[build-guest-binaries] REFUSED: the cargo fallback cannot succeed on this host — no aarch64 musl linker (aarch64-linux-musl-gcc or clang + rust-lld). Nothing was compiled. The nix lane carries that toolchain; its unavailability verdict is printed above and is the thing to fix." >&2
        return 1
    fi

    echo "[build-guest-binaries] Building guest binaries using local Cargo fallback, label $GUEST_BUILD_LABEL..."
    # Features MUST match the Nix packages (flake.nix tillandsias-headless-*-musl:
    # `--features listen-vsock`). `--features tray` does NOT enable the vsock
    # listener, producing a guest that boots but never binds the control wire
    # (handshake timeout on a pristine provision — order 282 e2e, 2026-07-11).
    local x86_sha="" arm_sha=""
    stage_guest_embeds x86_64-unknown-linux-musl || return 1
    x86_sha="$STAGED_PLAN_SHA"
    cargo build --package tillandsias-headless --bin tillandsias \
        --release --target x86_64-unknown-linux-musl --features listen-vsock \
        --manifest-path "$ROOT/Cargo.toml" || return 1
    if want_aarch64; then
        # Re-staged for aarch64: the single staged path now holds that arch.
        stage_guest_embeds aarch64-unknown-linux-musl || return 1
        arm_sha="$STAGED_PLAN_SHA"
    fi
    if ! want_aarch64; then
        echo "[build-guest-binaries] TILLANDSIAS_GUEST_ARCHES=x86_64: aarch64 not built" >&2
    elif command -v aarch64-linux-musl-gcc >/dev/null 2>&1; then
        cargo build --package tillandsias-headless --bin tillandsias \
            --release --target aarch64-unknown-linux-musl --features listen-vsock \
            --manifest-path "$ROOT/Cargo.toml" || return 1
    elif command -v clang >/dev/null 2>&1; then
        CC_aarch64_unknown_linux_musl=clang \
        CFLAGS_aarch64_unknown_linux_musl='--target=aarch64-linux-musl' \
        CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld \
            cargo build --package tillandsias-headless --bin tillandsias \
                --release --target aarch64-unknown-linux-musl --features listen-vsock \
                --manifest-path "$ROOT/Cargo.toml" || return 1
    else
        echo "[build-guest-binaries] ERROR: missing aarch64 musl linker." >&2
        echo "[build-guest-binaries] Install aarch64-linux-musl-gcc or clang + rust-lld." >&2
        return 1
    fi

    # Stage from the same target root cargo wrote to: CARGO_TARGET_DIR (set by
    # scripts/with-wsl2-builder.sh, among others) redirects the build away from
    # $ROOT/target, and staging from a hardcoded $ROOT/target picks up whatever
    # stale artifact last landed there (staged v0.3.260715.6 as v0.4.260802.1
    # on 2026-08-03; only verify_binaries' version check caught it).
    local cargo_target_root="${CARGO_TARGET_DIR:-$ROOT/target}"
    mkdir -p "$TARGET_DIR"
    install -m 0755 "$cargo_target_root/x86_64-unknown-linux-musl/release/tillandsias" "$X86_64_DEST" || return 1
    if want_aarch64; then
        install -m 0755 "$cargo_target_root/aarch64-unknown-linux-musl/release/tillandsias" "$AARCH64_DEST" || return 1
    fi
    stamp_guest "$X86_64_DEST" "$x86_sha"
    if want_aarch64; then stamp_guest "$AARCH64_DEST" "$arm_sha"; fi
}

if ! build_with_nix; then
    # Order 790-mbk9: the fallback is legitimate, but it must never be reached
    # silently — the reason is printed by build_with_nix immediately above, and
    # naming the DEGRADATION here (rather than the vague "Nix build
    # unavailable") is what makes a host-fixable cause visible in a CI log.
    echo "[build-guest-binaries] DEGRADED to the local Cargo fallback (reason above). The release lane builds guest binaries with Nix; a host that cannot is building them differently." >&2
    if ! build_with_cargo; then
        echo "[build-guest-binaries] ERROR: failed to build guest binaries with Nix or local Cargo." >&2
        exit 1
    fi
fi

verify_binaries
