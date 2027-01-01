# A project exchange folder: the user's drive in, the forge's results out

## Why

Film, game and model projects need files that do not belong in Git, and a forge
has no place to share them with its user. Files enter today only through Git, and
results leave through Git or a container volume the user cannot find.

Operator direction, 2026-12-29: a mountpoint in every forge; the user chooses a
host folder or external drive in the tray while the forge runs; input folders are
read-only and output folders, which start empty, are writable. Large results are
controlled by id, not by source control; the pipelines that make them stay in Git.

Feasibility: `plan/issues/research/project-exchange-mount-2026-12-29.md`.

## What Changes

1. Every forge has `/exchange/input` (read-only) and `/exchange/output` (writable),
   one pair per project. Input is empty until the user picks a folder.
2. The user picks in the tray, through the desktop's own folder dialog. It takes
   effect in running forges, without root and without a restart.
3. Output is a folder on this host's own disk that Tillandsias creates empty. The
   tray copies finished results on to the chosen drive, and later to other places
   (a video channel, a file service), so a slow or missing drive never stops a render.
4. Each finished result is recorded by id, sha256, size, type and recipe.
5. The rule listing which mounts a forge may have gains this one, by name.

## Capabilities

### New Capabilities
- `project-exchange-folder`: the two folders, who may choose, attaching, detaching,
  collecting results and what happens when the drive is absent.

### Modified Capabilities
- `forge-as-only-runtime`: "Mount Categories Are Exhaustive" gains a fifth category.

## Impact

- `crates/tillandsias-headless`: a new module, the forge mounts, a command and the
  tray's project menu. The studio and Blender containers follow.
- Linux first. macOS and Windows wait for a probe on real hosts.
- Out of scope: pooled storage between hosts and uploads to video services. Both are
  being researched and would read from the same results.
