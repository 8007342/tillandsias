# ARCHIVED 2026-12-06 (order 1935-uaez, tlatoanis-macbook-air). Shipped: build-macos-tray.sh, install-macos.sh, the entitlements and Info.plist, and the cosign-signed macos-release job (verified on v56.12.6.1). Synced, CORRECTED to what shipped (bundle id, SHA256SUMS-macos, VERSION-file version), as openspec/specs/macos-tray-build-and-release. NOT synced: the macos-build CI job (no ci.yml exists) and the release-notes install line plus the installer's cosign opt-in (carried to 2645-kwd8).

## 1. Entitlements + Info.plist scaffolding

- [x] 1.1 Create `crates/tillandsias-macos-tray/assets/Tillandsias.entitlements` with `com.apple.security.virtualization=true` and `com.apple.security.get-task-allow=true`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): assets/Tillandsias.entitlements; `codesign -d --entitlements -` on the installed v56.12.6.1 app lists both
- [x] 1.2 Audit `crates/tillandsias-macos-tray/assets/Info.plist.template` — confirm `@VERSION@`, `@VERSION_SHORT@`, `@MIN_MACOS@` placeholders exist; add `LSUIElement`, `NSPrincipalClass`, `CFBundleIdentifier=com.tillandsias.tray` if missing. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air), CORRECTED: the template has @VERSION@/@VERSION_SHORT@/@MIN_MACOS@ and LSUIElement; the bundle id SHIPPED as com.tlatoani.tillandsias.tray (install-macos.sh quits the app by it); no NSPrincipalClass, and the menubar app runs without one
- [x] 1.3 Create a placeholder `crates/tillandsias-macos-tray/assets/icon.icns` (a 1024×1024 "T" PNG → iconutil .iconset → .icns is acceptable; a future change replaces with real art). — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): assets/icon.icns (+ icon.png, tray-icon.png)

## 2. `scripts/build-macos-tray.sh`

- [x] 2.1 Create the script with `set -euo pipefail`, shebang `#!/usr/bin/env bash`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): scripts/build-macos-tray.sh, set -euo pipefail
- [x] 2.2 Arch gate: `[[ "$(uname -m)" == "arm64" ]] || { echo "error: build host must be Apple Silicon"; exit 1; }`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 2.3 Toolchain check: `rustup target list --installed | grep -q aarch64-apple-darwin || { echo "error: install with 'rustup target add aarch64-apple-darwin'"; exit 1; }`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 2.4 Resolve VERSION via `scripts/bump-version.sh --print`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air), CORRECTED: VERSION is read from the VERSION file through scripts/lib-build-version.sh (build label), not bump-version.sh --print
- [x] 2.5 `cargo build --release -p tillandsias-macos-tray --target aarch64-apple-darwin`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 2.6 Assemble bundle: `dist/Tillandsias.app/Contents/{MacOS,Resources}`; copy binary; copy icon; substitute `Info.plist.template` with `sed`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 2.7 Ad-hoc codesign with the entitlements file. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 2.8 Verify with `codesign --verify --deep --strict --verbose=2`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 2.9 Tar+gzip + write `dist/SHA256SUMS`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [-] 2.10 Print a one-line summary: `built dist/tillandsias-tray-<v>-macos-arm64.tar.gz (<sha256>)`. — no single "built …" line: the script reports version/label as it goes and writes the tarball line to dist/SHA256SUMS, which the release job renames SHA256SUMS-macos

## 3. `scripts/install-macos.sh`

- [x] 3.1 Arch + macOS-version gate per spec scenarios. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): arm64 + macOS ≥ 14 gates, messages as the spec says
- [x] 3.2 Resolve version: env `TILLANDSIAS_VERSION` overrides; default fetches latest via GitHub releases API (`gh release view --json tagName` if `gh` available, else `curl https://api.github.com/repos/8007342/tillandsias/releases/latest`). — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 3.3 Download tarball + `SHA256SUMS` to a tempdir. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 3.4 Verify SHA-256 via `shasum -a 256 -c SHA256SUMS`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 3.5 Determine install location (`/Applications/` if writable without sudo else `~/Applications/`). — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 3.6 Detect + cleanly stop a running previous tray; back up existing `.app` to `.app.bak`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): quits by bundle id via osascript, then pkill -TERM/-KILL; .app.bak backup
- [x] 3.7 Extract tarball to install location. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 3.8 Optional `--login-item` flag wires `osascript` to add to System Events login items. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 3.9 Print Gatekeeper right-click-Open hint (quarantine-gated since order 421: only when the installed .app carries com.apple.quarantine). — (already ticked, order 421) verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 3.10 `open -a Tillandsias.app`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): the v56.12.6.1 in-place smoke saw the installer reopen the app
- [-] 3.11 Add `--verify-cosign` opt-in flag that downloads the .cosign.bundle and runs `cosign verify-blob`; skip with informative message if cosign not installed. — NOT done: install-macos.sh has no --verify-cosign; carried to 2645-kwd8

## 4. CI `macos-build` job

- [-] 4.1 Edit `.github/workflows/ci.yml`: add a `macos-build` job with `runs-on: macos-latest`. — superseded: the repository has no ci.yml at all; macOS is built by release.yml's macos-release job and by scripts/build-macos-tray.sh on dev hosts behind the local gates
- [-] 4.2 Steps: actions/checkout@v4 → setup Rust stable + aarch64-apple-darwin target → cargo cache → run `scripts/build-macos-tray.sh`. — superseded with 4.1
- [-] 4.3 Upload `dist/tillandsias-tray-*-macos-arm64.tar.gz` as a workflow artifact named `macos-tray-build`. — superseded with 4.1
- [-] 4.4 Confirm Linux job is unchanged. — superseded with 4.1

## 5. Release `macos-release` job

- [x] 5.1 Edit `.github/workflows/release.yml`: add `macos-release` job with `runs-on: macos-latest`, `needs: build-linux` (so Linux runs first; failures don't auto-block macOS but the dependency captures the typical happy-path ordering). — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): release.yml macos-release, runs-on macos-latest, needs: release
- [x] 5.2 Resolve VERSION same way the Linux job does. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 5.3 Run `scripts/build-macos-tray.sh`. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 5.4 Cosign keyless OIDC sign — reuse the existing setup-cosign-installer pattern. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air)
- [x] 5.5 Upload to the release: tarball, .cosign.bundle, install-macos.sh, SHA256SUMS for the macOS artifact. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air), CORRECTED: the macOS sums file is SHA256SUMS-macos (it also lists install-macos.sh); the v56.12.6.1 release carries all four
- [-] 5.6 Update release notes generation to include the macOS curl-install command (per spec Requirement 7). — NOT done for tagged releases: the v56.12.6.1 body has no install-macos.sh curl line (only the unstable channel notes do); carried to 2645-kwd8

## 6. Cargo.toml pin

- [-] 6.1 In `crates/tillandsias-macos-tray/Cargo.toml`, pin `objc2-virtualization` to a specific patch version under `[target.'cfg(target_os = "macos")'.dependencies]`. — superseded: Cargo.toml says objc2-virtualization = "0.2" and the checked-in Cargo.lock pins the exact version, which is what the pin was for
- [x] 6.2 Confirm `Cargo.lock` is checked in and the pinned version resolves cleanly. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): Cargo.lock is tracked

## 7. Spec sync

- [x] 7.1 Run `openspec validate macos-tray-build-and-release` — expect "valid". — see 8.1
- [x] 7.2 Run `/opsx:sync macos-tray-build-and-release` to add `macos-tray-build-and-release` as a new spec in `openspec/specs/`. — synced 2026-12-06 (1935-uaez) by hand, CORRECTED to what shipped, as openspec/specs/macos-tray-build-and-release. NOT synced: the macos-build CI requirement (superseded, no ci.yml) and the release-notes requirement (carried to 2645-kwd8)
- [-] 7.3 Cross-reference `openspec/specs/macos-native-tray/spec.md` and `openspec/specs/ci-release/spec.md` to point at the new capability. — macos-native-tray and ci-release name the scripts and release job directly; the new spec carries spec:macos-native-tray and spec:ci-release in its @trace lines

## 8. Verify

- [x] 8.1 `openspec validate macos-tray-build-and-release` returns "valid". — openspec validate on the synced spec: see the PR
- [x] 8.2 Local on dev Mac: `scripts/build-macos-tray.sh` produces a valid `.app`; `codesign --verify --deep --strict dist/Tillandsias.app` passes. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air) on the PUBLISHED artifact: `codesign --verify --deep --strict` on the installed v56.12.6.1 /Applications/Tillandsias.app: valid on disk, satisfies its Designated Requirement
- [x] 8.3 Double-click the .app from Finder; right-click-Open if Gatekeeper blocks; menubar icon appears. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): the v56.12.6.1 tray runs as a menubar app (in-place smoke PASS, attested)
- [x] 8.4 `scripts/install-macos.sh` works against a test-release tag (manual `gh release create`). — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): install-macos.sh installed v56.12.6.1 with both sha256 matching (attested smoke)
- [-] 8.5 CI: push a no-op commit, observe `macos-build` job green; download artifact; inspect it locally. — superseded with 4.x (no CI job)
- [x] 8.6 Release dry-run: `gh workflow run release.yml -f version=v0.2.260524.7-rc1` on a throwaway tag; observe `.tar.gz` and `.cosign.bundle` uploaded. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): the real v56.12.6.1 release run uploaded the tarball, its .cosign.bundle and install-macos.sh
- [x] 8.7 `cosign verify-blob --bundle <bundle> <tarball>` exits zero. — verified 2026-12-06 (1935-uaez, tlatoanis-macbook-air): `cosign verify-blob` on the v56.12.6.1 tarball with identity ^…/release.yml@ and the GitHub Actions issuer: Verified OK

## 9. Archive

- [x] 9.1 After Phases 1–5 of the v0.0.1 plan complete and a real release ships, run `/opsx:archive macos-tray-build-and-release`. — archived 2026-12-06 (1935-uaez)
