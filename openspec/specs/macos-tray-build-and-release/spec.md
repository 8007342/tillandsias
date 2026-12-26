<!-- @trace spec:macos-tray-build-and-release -->
# macos-tray-build-and-release Specification

## Status

active

## Purpose

How the macOS tray becomes a signed, curl-installable `Tillandsias.app`: the
bundle build script, the bundle's Info.plist and entitlements, the installer,
and the release job that signs and publishes it. Synced 2026-12-06 from the
archived change macos-tray-build-and-release (1935-uaez), corrected to what
shipped and verified on the v56.12.6.1 release.

## Requirements

### Requirement: `scripts/build-macos-tray.sh` produces a signed `Tillandsias.app` bundle
<!-- req-id: d7b653f4 -->

`scripts/build-macos-tray.sh` SHALL refuse a host that is not an Apple Silicon or Intel Mac or lacks the `aarch64-apple-darwin` Rust target, read the version from the `VERSION` file (through `scripts/lib-build-version.sh`), build `tillandsias-macos-tray` in release mode for `aarch64-apple-darwin` whatever the build host, refuse a tray binary that is not arm64, embed the aarch64 router sidecar, assemble `dist/Tillandsias.app` with the binary, icon and substituted `Info.plist`, ad-hoc codesign it with the entitlements, verify the signature, and write `dist/tillandsias-tray-<version>-macos-arm64.tar.gz` with its line in `dist/SHA256SUMS`.

@trace spec:macos-tray-build-and-release

#### Scenario: A build yields a verifiable signed bundle
- **WHEN** the script runs on an Apple Silicon or Intel macOS host with the Rust target installed
- **THEN** `codesign --verify --deep --strict` on the produced `Tillandsias.app` SHALL exit zero
- **AND** `dist/SHA256SUMS` SHALL hold the tarball's digest

#### Scenario: A host that cannot build is refused by name
- **WHEN** `uname -m` is neither `arm64` nor `x86_64`, or the `aarch64-apple-darwin` target is not installed
- **THEN** the script SHALL exit non-zero naming which precondition failed

### Requirement: `Tillandsias.app` Info.plist and entitlements contract
<!-- req-id: 11320e60 -->

The bundle's `Info.plist` SHALL carry `CFBundleIdentifier = com.tlatoani.tillandsias.tray`, the full and short versions substituted from `@VERSION@` and `@VERSION_SHORT@`, `LSMinimumSystemVersion` from `@MIN_MACOS@` (`14.0`), and `LSUIElement = true`, so the app lives in the menu bar and not the Dock. The signed app SHALL carry `com.apple.security.virtualization`, without which `Virtualization.framework` rejects the process, and `com.apple.security.get-task-allow`.

@trace spec:macos-tray-build-and-release, spec:macos-native-tray

#### Scenario: The published app keeps its entitlements
- **WHEN** `codesign -d --entitlements -` runs on an installed release `Tillandsias.app`
- **THEN** the output SHALL list `com.apple.security.virtualization` and `com.apple.security.get-task-allow`

### Requirement: `scripts/install-macos.sh` is the curl-installable entry point
<!-- req-id: 2b03418c -->

`scripts/install-macos.sh`, run as `curl -fsSL <url> | bash`, SHALL refuse hosts that are not Apple Silicon or run macOS older than 14, take the version from `TILLANDSIAS_VERSION` or else the latest release, download the tarball and `SHA256SUMS-macos` and verify the tarball's sha256 (printing `sha256: ok (<hex>)`), install into `/Applications` if writable or `~/Applications`, quit a running tray (by bundle id, then a TERM/KILL fallback) and keep the previous app as `Tillandsias.app.bak`, register a login item only with `--login-item`, print the Gatekeeper hint only when the installed app carries `com.apple.quarantine`, and open the app.

@trace spec:macos-tray-build-and-release

#### Scenario: A pinned install verifies and opens the release
- **WHEN** `TILLANDSIAS_VERSION=<tag> bash install-macos.sh` runs on an Apple Silicon macOS 14+ host
- **THEN** it SHALL print `sha256: ok (<hex>)` matching that release's `SHA256SUMS-macos`, install the app, and open it

#### Scenario: Re-install replaces the previous version cleanly
- **WHEN** the installer runs over an existing install
- **THEN** the running tray SHALL be asked to quit, the old app backed up to `Tillandsias.app.bak`, and the new one opened

### Requirement: The `macos-release` job signs and publishes the macOS artifacts
<!-- req-id: f66fc261 -->

`.github/workflows/release.yml` SHALL have a `macos-release` job on a GitHub-hosted Intel Mac (`macos-15-intel`), after the Linux `release` job, that runs `scripts/build-macos-tray.sh`, signs the tarball with Cosign keyless OIDC, and uploads `tillandsias-tray-<version>-macos-arm64.tar.gz`, its `.cosign.bundle`, `install-macos.sh`, and `SHA256SUMS-macos` (which lists both the tarball and `install-macos.sh`) to the release.

@trace spec:macos-tray-build-and-release, spec:ci-release, spec:binary-signing

#### Scenario: The published tarball verifies against the release workflow's identity
- **WHEN** `cosign verify-blob --bundle <tarball>.cosign.bundle` runs on a downloaded release tarball with the identity of this repository's `release.yml` and the GitHub Actions OIDC issuer
- **THEN** verification SHALL succeed

## Invariants

### Invariant: The macOS tarball is listed in SHA256SUMS-macos
- **ID**: macos-tray-build-and-release.invariant.tarball-in-macos-sums
- **Expression**: `release.assets contains tillandsias-tray-<v>-macos-arm64.tar.gz IMPLIES SHA256SUMS-macos lists it`
- **Measurable**: true
