#!/usr/bin/env bash
# =============================================================================
# Tillandsias — macOS tray build script
#
# Builds tillandsias-macos-tray for Apple Silicon, assembles the .app bundle
# with Info.plist substitution + ad-hoc codesign + virtualization entitlement,
# tars it into dist/, writes SHA256SUMS, and prints a one-line summary.
#
# Outputs:
#   dist/Tillandsias.app                                            (signed bundle)
#   dist/tillandsias-tray-<version>-macos-arm64.tar.gz              (release artifact)
#   dist/SHA256SUMS                                                 (line per artifact)
#
# Usage:
#   scripts/build-macos-tray.sh
#   scripts/build-macos-tray.sh --check-host    sections 1-2 only, builds nothing
#
# Prereqs: macOS on Apple Silicon or Intel, the pinned Rust toolchain with the
# aarch64-apple-darwin target, zig, cargo-zigbuild, codesign, lipo, tar, shasum.
# The product is always arm64, whatever the build host (3095-ce5n).
#
# @trace spec:macos-tray-build-and-release, spec:macos-native-tray
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

# 1238-b825: the label this build stamps on --version and the tarball name
# (VERSION itself is never written; see scripts/lib-build-version.sh).
# --print-version answers without building, on any host.
. "$SCRIPT_DIR/lib-build-version.sh"
if [[ "${1:-}" == "--print-version" ]]; then
    build_version_label "$(tr -d '[:space:]' < VERSION)"
    exit 0
fi
if command -v brew >/dev/null 2>&1 && brew --prefix rustup >/dev/null 2>&1; then
    PATH="$(brew --prefix rustup)/bin:$PATH"
fi
PATH="$HOME/.cargo/bin:$PATH"

say() { printf '  %s\n' "$*"; }
die() { printf '  ERROR: %s\n' "$*" >&2; exit 1; }

# ── 1. Host arch gate ────────────────────────────────────────────────────
[[ "$(uname -s)" == "Darwin" ]] || die "build-macos-tray.sh must run on macOS (uname -s is $(uname -s))"
# ORDER 3095-ce5n: GitHub's hosted arm64 Macs had no capacity for four cuts
# (12-09 to 12-25), so the release builds on a hosted Intel Mac. Both hosts
# build the same arm64 product through one explicit --target.
TRAY_TARGET="aarch64-apple-darwin"
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
    arm64|x86_64) ;;
    *) die "build host must be an Apple Silicon or Intel Mac (uname -m must be arm64 or x86_64; got $HOST_ARCH)" ;;
esac
# The sidecar runs in the guest of an Apple Silicon Mac. build-sidecar.sh takes
# its target from uname -m, so an Intel host would embed an x86-64 sidecar the
# aarch64 guest cannot exec. Pinned here, never derived.
export TILLANDSIAS_SIDECAR_TARGET="aarch64-unknown-linux-musl"

# ── 2. Toolchain check ───────────────────────────────────────────────────
command -v cargo    >/dev/null || die "cargo not in PATH (install Rust: https://rustup.rs)"
command -v codesign >/dev/null || die "codesign not in PATH (install Xcode Command Line Tools)"
command -v lipo     >/dev/null || die "lipo not in PATH (install Xcode Command Line Tools)"
command -v shasum   >/dev/null || die "shasum not in PATH"
command -v zig      >/dev/null || die "zig not in PATH (install via brew install zig)"
command -v cargo-zigbuild >/dev/null || die "cargo-zigbuild not in PATH (install via cargo install cargo-zigbuild)"

# ORDER 1562-tc7p: build with the PINNED toolchain or not at all. rustup applies
# rust-toolchain.toml by itself; this refuses the cases where it would not (a
# non-rustup cargo first on PATH, or a RUSTUP_TOOLCHAIN override), because a
# bundle built on another rustc is the one no gate measured.
PINNED_RUST="$(sed -n 's/^channel *= *"\([^"]*\)".*/\1/p' rust-toolchain.toml)"
ACTIVE_RUST="$(rustc --version | awk '{print $2}')"
[[ -n "$PINNED_RUST" ]] || die "rust-toolchain.toml names no channel — the pin is the single source of the build toolchain (1562-tc7p)"
[[ "$ACTIVE_RUST" == "$PINNED_RUST" ]] || die "rustc $ACTIVE_RUST is active but rust-toolchain.toml pins $PINNED_RUST (1562-tc7p). Use a rustup-managed cargo and unset RUSTUP_TOOLCHAIN"
say "rustc $ACTIVE_RUST (pinned by rust-toolchain.toml)"

[[ -d "$(rustc --print sysroot)/lib/rustlib/$TRAY_TARGET" ]] \
    || die "the $TRAY_TARGET Rust target is not installed (rustup target add $TRAY_TARGET)"

if [[ "${1:-}" == "--check-host" ]]; then
    echo "ok:build-macos-tray-host:host=$HOST_ARCH:target=$TRAY_TARGET:sidecar=$TILLANDSIAS_SIDECAR_TARGET"
    exit 0
fi

# ── 3. Resolve version ──────────────────────────────────────────────────
[[ -f VERSION ]] || die "VERSION file not found at $ROOT/VERSION"
VERSION="$(cat VERSION | tr -d '[:space:]')"
VERSION_SHORT="$(echo "$VERSION" | cut -d. -f1-2)"
# The operator-facing label; Info.plist keeps VERSION (Apple's numeric form).
BUILD_LABEL="$(build_version_label "$VERSION")"
export TILLANDSIAS_BUILD_VERSION_LABEL="$BUILD_LABEL"
MIN_MACOS="14.0"
say "version: $VERSION  label: $BUILD_LABEL  short: $VERSION_SHORT  min_macos: $MIN_MACOS"

# ── 3b. Stage the router sidecar ────────────────────────────────────────
# MUST run before the first cargo invocation. crates/tillandsias-embed/build.rs
# lists images/router/tillandsias-router-sidecar in its `required` runtime
# assets (build.rs:93) and panics at build.rs:104 when it is absent.
#
# Order 710-w9kc un-committed that binary and made it a build artifact, adding
# the staging call to build.sh (_stage_router_sidecar_if_compiling) and to
# scripts/build-image.sh:174 — but not here, and this script is the macOS
# product build. Nothing caught it because the removal only deletes the file
# from git: every host that had already built kept its copy on disk, so the
# break is invisible locally and certain on a fresh clone.
#
# Reproduced on this host 2026-08-13 by moving the artifact aside:
#   thread 'main' panicked at crates/tillandsias-embed/build.rs:13:
#   required runtime asset missing: .../images/router/tillandsias-router-sidecar
# — an error naming a runtime asset, for what is really a missing build step.
#
# Cheap to call unconditionally: build-sidecar.sh exits early when the staged
# binary is newer than the sidecar crates, Cargo.lock and VERSION.
say "staging router sidecar (build artifact — not committed) …"
bash "$ROOT/scripts/build-sidecar.sh" >&2

# ── 3b. Guest binaries FIRST, and their digests ─────────────────────────
#
# ORDER 1084-x8ya — THE ORDERING IS THE POINT, DO NOT MOVE THIS BELOW THE TRAY
# BUILD. The tray must be keyed to the guest it ships: the guest self-hashes
# the binary it runs, so the host has to derive its half of the host↔guest PSK
# from the SHA-256 of that same guest asset. That digest therefore has to be
# known while the TRAY is compiling, because build.rs bakes it in — and it must
# never be read from a host file at runtime, or the host would agree with
# whatever guest happens to be on disk and hide exactly the skew that must stay
# visible.
#
# Until 2026-09-12 the guests were built in step 5, AFTER the tray, as part of
# .app assembly. At tray-build time the guest did not exist yet, so build.rs
# could not have hashed it even if it had tried — and every host derived from
# its own exe instead. The handshake then failed on every macOS and Windows
# install with a perfectly equal (build_version, wire_version, hop) triple.
#
# The binaries land in target-guest/ here; step 5 copies them into the bundle.
GUEST_ASSET_AARCH64="tillandsias-headless-aarch64-unknown-linux-musl"
GUEST_ASSET_X86_64="tillandsias-headless-x86_64-unknown-linux-musl"

build_guest_binary() {
    local target="$1"
    local asset_name="$2"
    local bin_path="$ROOT/target/${target}/release/tillandsias"
    say "cargo zigbuild --release -p tillandsias-headless --features listen-vsock --target ${target} …"
    cargo zigbuild --release -p tillandsias-headless --features listen-vsock --target "$target" --bin tillandsias >&2
    [[ -x "$bin_path" ]] || die "expected guest binary at $bin_path after zigbuild"
    # Canonical staging, which the litmus:guest-binary-embed-integrity contract
    # (scripts/build-guest-binaries.sh --verify) reads: this script bypasses
    # build-guest-binaries.sh, and an empty target-guest/ failed that litmus on
    # every macOS host sweep.
    install -m 0755 "$bin_path" "$ROOT/target-guest/$asset_name"
}

guest_digest() { # guest_digest <asset_name> -> lowercase hex sha256
    shasum -a 256 "$ROOT/target-guest/$1" | awk '{print $1}'
}

mkdir -p "$ROOT/target-guest"
build_guest_binary "aarch64-unknown-linux-musl" "$GUEST_ASSET_AARCH64"
build_guest_binary "x86_64-unknown-linux-musl" "$GUEST_ASSET_X86_64"

# Exported for crates/tillandsias-macos-tray/build.rs. A release macOS tray
# REFUSES TO BUILD without these (it would otherwise be a tray that cannot
# handshake with its own guest), so the refusal names this script.
export TILLANDSIAS_GUEST_DIGEST_AARCH64_MUSL="$(guest_digest "$GUEST_ASSET_AARCH64")"
export TILLANDSIAS_GUEST_DIGEST_X86_64_MUSL="$(guest_digest "$GUEST_ASSET_X86_64")"
say "guest digests: aarch64=${TILLANDSIAS_GUEST_DIGEST_AARCH64_MUSL:0:12}… x86_64=${TILLANDSIAS_GUEST_DIGEST_X86_64_MUSL:0:12}…"

# ── 4. Build ────────────────────────────────────────────────────────────
say "cargo build --release -p tillandsias-macos-tray --target $TRAY_TARGET …"
cargo build --release -p tillandsias-macos-tray --target "$TRAY_TARGET" >&2

BIN_PATH="$ROOT/target/$TRAY_TARGET/release/tillandsias-tray"
[[ -x "$BIN_PATH" ]] || die "expected binary at $BIN_PATH after release build"
BIN_ARCHS="$(lipo -archs "$BIN_PATH")"
[[ "$BIN_ARCHS" == "arm64" ]] || die "the tray binary is '$BIN_ARCHS', not arm64 (3095-ce5n)"
say "tray binary: $BIN_ARCHS, built on $HOST_ARCH"

# ── 5. Assemble .app bundle ─────────────────────────────────────────────
DIST="$ROOT/dist"
APP="$DIST/Tillandsias.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN_PATH" "$APP/Contents/MacOS/tillandsias-tray"

# Substitute Info.plist template.
TEMPLATE="$ROOT/crates/tillandsias-macos-tray/assets/Info.plist.template"
[[ -f "$TEMPLATE" ]] || die "Info.plist.template missing at $TEMPLATE"
sed \
    -e "s/@VERSION@/${VERSION}/g" \
    -e "s/@VERSION_SHORT@/${VERSION_SHORT}/g" \
    -e "s/@MIN_MACOS@/${MIN_MACOS}/g" \
    "$TEMPLATE" > "$APP/Contents/Info.plist"

# Icons: Use the PNGs generated by generate-icons.py.
ICON_ICNS_SRC="$ROOT/crates/tillandsias-macos-tray/assets/icon.icns"
TRAY_ICON_SRC="$ROOT/crates/tillandsias-macos-tray/assets/tray-icon.png"

if [[ -f "$ICON_ICNS_SRC" ]]; then
    cp "$ICON_ICNS_SRC" "$APP/Contents/Resources/icon.icns"
fi

if [[ -f "$TRAY_ICON_SRC" ]]; then
    cp "$TRAY_ICON_SRC" "$APP/Contents/Resources/tray-icon.png"
fi

# Guest binaries: bundle the matching Linux headless build for both supported
# guest architectures so the tray can stage the exact same revision into the
# shared host tree before VM boot.
GUEST_DIR="$APP/Contents/Resources/guest"
mkdir -p "$GUEST_DIR"

# Built in step 3b, BEFORE the tray, so their digests could be baked into it
# (order 1084-x8ya). Copy, do not rebuild: a rebuild here could produce bytes
# that differ from the ones the tray was keyed to, which is the same
# handshake failure with a harder-to-see cause.
for asset in "$GUEST_ASSET_AARCH64" "$GUEST_ASSET_X86_64"; do
    install -m 0755 "$ROOT/target-guest/$asset" "$GUEST_DIR/$asset"
done

# The tray is keyed to these exact bytes. Prove the bundled copy still hashes
# to what was exported before the tray compiled, so a mismatch is caught here
# rather than as an unexplained "phase never reached Ready" on an operator's
# machine.
[[ "$(guest_digest "$GUEST_ASSET_AARCH64")" == "$TILLANDSIAS_GUEST_DIGEST_AARCH64_MUSL" ]] \
    || die "bundled aarch64 guest does not match the digest the tray was keyed to"
[[ "$(guest_digest "$GUEST_ASSET_X86_64")" == "$TILLANDSIAS_GUEST_DIGEST_X86_64_MUSL" ]] \
    || die "bundled x86_64 guest does not match the digest the tray was keyed to"

# ── 6. Ad-hoc codesign with entitlements ────────────────────────────────
ENTITLEMENTS="$ROOT/crates/tillandsias-macos-tray/assets/Tillandsias.entitlements"
[[ -f "$ENTITLEMENTS" ]] || die "Tillandsias.entitlements missing at $ENTITLEMENTS"
# SIGNING IDENTITY. Ad-hoc by default — that is what a machine without a
# Developer ID can do, and it is enough: com.apple.security.virtualization is
# NOT a restricted entitlement, so an ad-hoc signature runs VZ fine (vfkit,
# lima and Code-Hex/vz all ship this way). What ad-hoc CANNOT do is satisfy
# Gatekeeper on a quarantined download, which is why install-macos.sh clears
# the attribute instead of arguing with it.
#
# Set TILLANDSIAS_MACOS_SIGN_IDENTITY to a "Developer ID Application: NAME
# (TEAMID)" string once enrollment completes and this becomes a real signature.
# UNSET, EVERY BYTE OF THE OLD BEHAVIOUR IS PRESERVED — the release path must
# not change shape on the day a credential appears in someone's keychain.
SIGN_IDENTITY="${TILLANDSIAS_MACOS_SIGN_IDENTITY:--}"

# get-task-allow lets a debugger attach; it is dev-only and NOTARIZATION
# REJECTS ANY BUILD CARRYING IT. Rather than keep two entitlement files that
# can drift, derive the release one by deleting that single key.
SIGN_ENTITLEMENTS="$ENTITLEMENTS"
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    SIGN_ENTITLEMENTS="$(mktemp -t tillandsias-entitlements).plist"
    cp "$ENTITLEMENTS" "$SIGN_ENTITLEMENTS"
    /usr/libexec/PlistBuddy -c "Delete :com.apple.security.get-task-allow" \
        "$SIGN_ENTITLEMENTS" 2>/dev/null || true
    say "codesign (Developer ID: $SIGN_IDENTITY), get-task-allow stripped"
else
    say "codesign (ad-hoc) with $ENTITLEMENTS"
fi

# --timestamp is required for notarization and harmless ad-hoc, EXCEPT that an
# ad-hoc signature cannot carry one — so it is only added for a real identity.
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    codesign --force --sign "$SIGN_IDENTITY" \
        --entitlements "$SIGN_ENTITLEMENTS" \
        --options runtime \
        --timestamp \
        "$APP" >&2
else
    codesign --force --sign - \
        --entitlements "$SIGN_ENTITLEMENTS" \
        --options runtime \
        "$APP" >&2
fi

# Verify
say "verify signature"
codesign --verify --deep --strict --verbose=2 "$APP" >&2

# Check entitlement present
ENTITLE_DUMP="$(codesign -d --entitlements - "$APP" 2>&1 || true)"
grep -q <<<"$ENTITLE_DUMP" 'com.apple.security.virtualization' \
    || die "com.apple.security.virtualization entitlement NOT present after sign"

# ── 6b. Notarize + staple (only with a real identity AND notary creds) ──
#
# Deliberately gated on BOTH: a Developer ID signature is necessary but not
# sufficient — Gatekeeper wants a notarization ticket too, and a stapled ticket
# is what makes the app open with no network. Absent either, this block is a
# no-op and the build is exactly what it was before.
#
# The ticket is stapled to the .app BEFORE the tarball is made: `stapler`
# cannot staple an archive, so stapling after packaging would silently produce
# an un-stapled release that works only while Apple's notary service is
# reachable — the kind of green that fails in someone else's airport lounge.
# ORDER 2031-z4rm: the .p8 path is TILLANDSIAS_NOTARY_KEY_FILE. It used to be
# TILLANDSIAS_NOTARY_KEY, a name spelled like a credential although it holds a
# path, which the Lua door's credential filter would drop. The old name is read
# for one transition window, with a warning, so a Mac whose environment still
# exports it keeps notarizing.
NOTARY_KEY_FILE="${TILLANDSIAS_NOTARY_KEY_FILE:-}"
if [[ -z "$NOTARY_KEY_FILE" && -n "${TILLANDSIAS_NOTARY_KEY:-}" ]]; then
    NOTARY_KEY_FILE="$TILLANDSIAS_NOTARY_KEY"
    say "warn: TILLANDSIAS_NOTARY_KEY is deprecated (2031-z4rm); export TILLANDSIAS_NOTARY_KEY_FILE instead"
fi
if [[ "$SIGN_IDENTITY" != "-" && -n "$NOTARY_KEY_FILE" \
      && -n "${TILLANDSIAS_NOTARY_KEY_ID:-}" && -n "${TILLANDSIAS_NOTARY_ISSUER:-}" ]]; then
    command -v xcrun >/dev/null || die "xcrun not in PATH (needed to notarize)"
    NOTARY_ZIP="$DIST/Tillandsias-notarize.zip"
    say "notarize: submitting (this waits for Apple's verdict)"
    ditto -c -k --keepParent "$APP" "$NOTARY_ZIP"
    if ! xcrun notarytool submit "$NOTARY_ZIP" \
            --key "$NOTARY_KEY_FILE" \
            --key-id "$TILLANDSIAS_NOTARY_KEY_ID" \
            --issuer "$TILLANDSIAS_NOTARY_ISSUER" \
            --wait >&2; then
        rm -f "$NOTARY_ZIP"
        die "notarization FAILED — run: xcrun notarytool log <submission-id> --key ... for the reason"
    fi
    rm -f "$NOTARY_ZIP"
    say "notarize: stapling the ticket to the bundle"
    xcrun stapler staple "$APP" >&2 || die "stapler staple failed"
    # Prove it: this is the only check that distinguishes a notarized build
    # from a signed-but-unnotarized one, and it is the whole point of the step.
    spctl -a -vvv -t exec "$APP" >&2 || die "spctl assessment rejected the stapled app"
    say "notarize: accepted and stapled"
elif [[ "$SIGN_IDENTITY" != "-" ]]; then
    say "notarize: SKIPPED (identity set, but TILLANDSIAS_NOTARY_KEY_FILE/_KEY_ID/_ISSUER not all set)"
    say "          the app is Developer-ID signed but NOT notarized — Gatekeeper will still block a quarantined copy"
fi

# ── 7. Tarball + SHA256 ─────────────────────────────────────────────────
TAR_NAME="tillandsias-tray-${BUILD_LABEL}-macos-arm64.tar.gz"
TAR_PATH="$DIST/$TAR_NAME"
( cd "$DIST" && tar -czf "$TAR_NAME" Tillandsias.app )

SHA="$(shasum -a 256 "$TAR_PATH" | awk '{print $1}')"
echo "${SHA}  ${TAR_NAME}" > "$DIST/SHA256SUMS"

# ── 8. Summary ──────────────────────────────────────────────────────────
SIZE_BYTES="$(stat -f%z "$TAR_PATH")"
SIZE_MB="$(echo "scale=2; $SIZE_BYTES / 1048576" | bc)"
say "built ${TAR_NAME} (${SIZE_MB} MiB, sha256 ${SHA})"
say "bundle: $APP"
say "tarball: $TAR_PATH"
