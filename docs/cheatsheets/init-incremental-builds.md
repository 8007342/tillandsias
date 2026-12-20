# Init Incremental Builds

**Provenance**: `@trace spec:init-incremental-builds`  
**Spec**: `openspec/specs/init-incremental-builds/spec.md`  
**Change**: `openspec/changes/init-incremental-builds/`

## Overview

`tillandsias --init` now supports incremental builds — if an image build fails, re-running `--init` will skip already-successful images and only rebuild failed/pending ones.

## State File

**Location**: `$HOME/.cache/tillandsias/init-build-state.json`

**Format**:
```json
{
  "images": {"proxy": "success", "forge": "failed"},
  "image_source_digests": {"proxy": "..."},
  "image_identities": {},
  "runtime_asset_manifest_digest": "...",
  "timestamp": "2026-05-14T10:30:45.123456-07:00"
}
```

**Fields**:
- `images`: status per image (`success` or `failed`)
- `image_source_digests`, `image_identities`: what each image was built from, and its tags
- `runtime_asset_manifest_digest`: the digest of the files the images are built from
- `timestamp`: the last init run (RFC 3339)

## Usage

### Basic init (incremental)
```bash
tillandsias --init
```
- Skips an image when the store already has one built from the same content
- Only moves the tags when the content is the same but the version changed
- Builds images that failed, are missing, or whose content changed

### Force rebuild all
```bash
tillandsias --init --force
```
- Ignores state file, rebuilds all images from scratch
- State file is updated as each image completes

### Debug mode with failed log display
```bash
tillandsias --init --debug
```
- Shows verbose build output AND captures to `/tmp/tillandsias-init-<image>.log`
- At end of run, displays `tail -10` of each failed build's log
- Log files are created only for images that are actually built (not skipped)

## Implementation Details

| Component | File | Trace |
|------------|------|-------|
| Build loop | `run_init` in `crates/tillandsias-headless/src/main.rs` | `spec:init-incremental-builds` |
| State file | `InitBuildState` in the same file | `spec:init-incremental-builds` |
| Skip, retag or build | `decide_image_build` in `crates/tillandsias-core/src/image_builder.rs` | `spec:init-incremental-builds` |
| Debug logs | `init_log_file`, `cleanup_init_logs` in `main.rs` | `spec:init-incremental-builds` |

## Troubleshooting

### Reset state (rebuild all)
```bash
rm ~/.cache/tillandsias/init-build-state.json
tillandsias --init
```

### Check state file
```bash
cat ~/.cache/tillandsias/init-build-state.json | jq
```

### Debug a failed build
```bash
# Run with debug to capture logs
tillandsias --init --debug

# Check the log for a specific image
tail -50 /tmp/tillandsias-init-forge.log
```

### State file says "success" but image is missing
The init command looks in the image store before skipping. If the image was deleted by hand, it is rebuilt even though the state says "success".

## Log File Cleanup

Debug logs in `/tmp/` are removed when every image succeeds. After a failure they stay until:
- Manual deletion: `rm /tmp/tillandsias-init-*.log`
- System reboot (tmpfs/tmp cleanup)
- Next `--init --debug` run (overwritten per image)

## Cross-Platform Notes

- The state file is in `$XDG_CACHE_HOME/tillandsias/`, or `~/.cache/tillandsias/` when that is not set.
- On macOS and Windows, images are built inside the Linux guest, so the file is there, not on the host.

Debug logs always use `/tmp/` regardless of platform (familiar to users, writable).
