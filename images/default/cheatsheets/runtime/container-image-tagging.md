---
tags: [images, versioning, tagging, staleness, podman]
languages: [bash, rust]
since: 260505
last_verified: 2026-05-05
sources: []
authority: internal
status: current
tier: bundled
pull_recipe: null
summary_generated_by: specification
bundled_into_image: false
committed_for_project: false
---

# Container Image Tagging and Staleness Detection

@trace spec:user-runtime-lifecycle

**Use when**: Understanding how Tillandsias tags images with versions, detects stale images, and rebuilds on version mismatch.

## Provenance

- [Docker Image Tagging Best Practices](https://docs.docker.com/engine/reference/commandline/tag/) — Image naming and version conventions
- [Podman Image Inspection](https://docs.podman.io/en/latest/markdown/podman-image-inspect.1.html) — Querying image metadata
- [OCI Image Format Spec](https://github.com/opencontainers/image-spec) — Standard image metadata (Labels, version info)
- **Last updated:** 2026-05-05

## Image Naming Convention

Tillandsias uses a strict, versioned naming scheme:

```
tillandsias-<image-type>:<version>
│                       │           │
│                       │           └── Version tag (semantic, tied to binary)
│                       └── Image type (proxy, git, forge, inference, chromium-core, chromium-framework)
└── Registry-less bare name (stored in local podman, no docker.io/ prefix)
```

### Examples
```
tillandsias-proxy:v0.1.37.25
tillandsias-forge:v0.1.37.25
tillandsias-git:v0.1.37.25
tillandsias-inference:v0.1.37.25
tillandsias-chromium-core:v0.1.37.25
tillandsias-chromium-framework:v0.1.37.25
```

### Version Format
- **v** — literal prefix (OCI convention)
- **0.1** — Major.Minor (rarely changes; tracks public API stability)
- **37** — Change count (incremented by `/opsx:archive` workflow; tracks OpenSpec convergence)
- **25** — Build number (auto-incremented on every local build; globally monotonic)

**Source**: `VERSION` file at repository root. Baked into binary at compile time via `const TILLANDSIAS_FULL_VERSION`.

```bash
# Check the VERSION file
cat VERSION
# Output: 0.1.37.25

# In Rust, this becomes:
const TILLANDSIAS_FULL_VERSION: &str = "0.1.37.25";

// Image tag generated:
fn forge_image_tag() -> String {
    format!("tillandsias-forge:v{}", env!("TILLANDSIAS_FULL_VERSION"))
    // Returns: "tillandsias-forge:v0.1.37.25"
}
```

## Image Registry Location

All images are **bare-name, unqualified** (no registry prefix):

```
✓ CORRECT:   tillandsias-forge:v0.1.37.25
✗ WRONG:     localhost/tillandsias-forge:v0.1.37.25
✗ WRONG:     docker.io/tillandsias/forge:v0.1.37.25
```

**Why?** Tillandsias images are local-only, built and stored in podman's local storage (`~/.local/share/containers/`). They are never pushed to registries. Bare names tell podman to search local storage first, avoiding registry lookups and TTY prompts.

### Podman Local Storage Path
```
Image metadata:
~/.local/share/containers/storage/libpod/images/containers-conf.d/

Image layers:
~/.local/share/containers/storage/overlay-containers/
```

### Inspect Image Metadata
```bash
# List all Tillandsias images
podman images | grep tillandsias

# Inspect specific image
podman image inspect tillandsias-forge:v0.1.37.25

# Get image ID
podman image inspect tillandsias-forge:v0.1.37.25 --format '{{.ID}}'

# Check if image exists
podman image exists tillandsias-forge:v0.1.37.25 && echo "Found" || echo "Not found"
```

## Staleness Detection and Rebuild

The version tag does not decide whether an image is rebuilt. Its content does.

For each image, Tillandsias computes a digest of the files and build arguments that go into it, and compares that with the `io.tillandsias.image.source-digest` label on the images in the store:

| The store has | Tillandsias |
|---|---|
| An image with that digest and the current tags | Skips it |
| An image with that digest, but a tag is missing or stale | Only moves the tags |
| No image with that digest | Builds that image |

So a new version with unchanged content builds nothing, and images are decided one by one. `forge` also depends on `forge-base`, and `chromium-framework` on `chromium-core`: a change in the base rebuilds both.

Source: `decide_image_build` in `crates/tillandsias-core/src/image_builder.rs` and `run_init` in `crates/tillandsias-headless/src/main.rs`.

## Image Build Sources

### Method 1: Embedded in AppImage (Most Common)
```
User installs: ~/Applications/Tillandsias-v0.1.37.26.AppImage
    ↓
AppImage contains:
    ├── Binary (Rust/Tauri executable)
    ├── Containerfiles (images/proxy/Containerfile, images/git/Containerfile, etc.)
    ├── Nix flake definitions (flake.nix, flake.lock)
    └── Build scripts (scripts/build-image.sh)
    ↓
On first launch, tray extracts and builds images:
    $ podman build -f images/proxy/Containerfile -t tillandsias-proxy:v0.1.37.26 .
    $ podman build -f images/git/Containerfile -t tillandsias-git:v0.1.37.26 .
    ↓
Images stored in: ~/.local/share/containers/storage/
```

### Method 2: Serialized Image Data (Pre-built, Faster)
```
User installs: AppImage
    ↓
AppImage contains:
    ├── Binary
    ├── Serialized image tarballs:
    │   ├── tillandsias-proxy-v0.1.37.26.tar.gz
    │   ├── tillandsias-forge-v0.1.37.26.tar.gz
    │   └── ...
    └── Load script
    ↓
On first launch, tray loads images:
    $ podman load -i tillandsias-proxy-v0.1.37.26.tar.gz
    $ podman load -i tillandsias-forge-v0.1.37.26.tar.gz
    ↓
Images appear in local storage immediately (minutes → seconds)
```

### Method 3: Cloud Build (CI/CD)
```
Developer pushes to GitHub
    ↓
GitHub Actions runs: scripts/build-image.sh
    ↓
Images built in Ubuntu container, tagged, and pushed to artifact registry
    ↓
Release workflow downloads images and embeds in AppImage
    ↓
User gets pre-built, ready-to-load images
```

## Staleness and Cache Invalidation

### Cache Invalidation Triggers

| Trigger | What Happens | User Experience |
|---------|-------------|-----------------|
| **Binary updates** | Tray detects version mismatch, rebuilds all images | "Updating your development environment..." (1-3 min) |
| **`podman system prune -a`** | Images deleted from local storage | On next tray launch, automatic rebuild (1-3 min) |
| **User deletes ~/.local/share/containers/** | Same as above | On next tray launch, automatic rebuild |
| **Containerfile modified** | Developer rebuilds via `./build.sh`, new sources in git | Developer toolbox rebuilds, AppImage updated, user gets new binary |
| **Nix flake.lock updated** | Same as above | Automatic rebuild on next user launch |

### Source Staleness Check (Development)
```bash
# In developer toolbox, when building images:
scripts/build-image.sh forge

# Internally checks:
# 1. Does tillandsias-forge:v0.1.37.25 exist? Yes
# 2. Have sources changed since image was built? Hash check
# 3. If sources unchanged → skip rebuild (incremental layer cache wins)
# 4. If sources changed → rebuild, new image

# Result: Incremental builds; unchanged sources skip rebuild
```

## Querying Image Versions

### List All Tillandsias Images
```bash
podman images --filter "reference=tillandsias*"
```

### Get Specific Image Version
```bash
podman image inspect tillandsias-forge:v0.1.37.25 \
  --format '{{.RepoTags}}'
# Output: [tillandsias-forge:v0.1.37.25]
```

### Check Binary vs Image Version Mismatch
```bash
# Binary version
BINARY_VERSION=$(tillandsias --version | grep -oP 'v\K[0-9.]+')
echo "Binary: v$BINARY_VERSION"

# Image version
IMAGE_VERSION=$(podman image inspect tillandsias-forge | \
  grep -oP '"version":"v\K[0-9.]+"' | head -1)
echo "Image:  $IMAGE_VERSION"

# Compare
if [[ "$BINARY_VERSION" == "$IMAGE_VERSION" ]]; then
  echo "✓ Versions match"
else
  echo "✗ Version mismatch — images are stale"
fi
```

## Version Cleanup (Removing Old Images)

### Keep Latest Only
```bash
# Remove all images except the current version
CURRENT=$(tillandsias --version | grep -oP 'v\K[0-9.]+')

podman images | grep "tillandsias.*:v" | awk '{print $3}' | while read ID; do
  if ! podman image inspect "$ID" --format '{{.RepoTags}}' | grep -q "v$CURRENT"; then
    podman rmi "$ID"
  fi
done
```

### Remove All Tillandsias Images
```bash
podman rmi $(podman images | grep tillandsias | awk '{print $3}')
```

## Related Cheatsheets

- `runtime/ephemeral-lifecycle.md` — Container creation, caching, and cleanup lifecycle
- `build/container-image-building.md` — How images are built (Dockerfile, Nix, embedded)
- `build/build-lock-semantics.md` — Coordinating concurrent builds
