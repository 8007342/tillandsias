# disk-usage-detection Specification

@trace spec:disk-usage-detection

## Status

active

## Requirements

### Requirement: Cache tooling reports disk pressure before eviction
<!-- req-id: 210d06d0 -->

Cache management tools MUST inspect Podman and filesystem usage before evicting images or cache directories.

#### Scenario: Disk usage is summarized

- **WHEN** cache management runs in diagnostic mode
- **THEN** it MUST report relevant image/cache size information
- **AND** it MUST distinguish measurement failure from an empty cache

### Requirement: The project over its disk share is named when space is short
<!-- req-id: 31244719 -->

When a forge starts and free space on podman's storage is under twice the
reserve (the reserve is the larger of 2 GiB and 15%), the host SHALL count what
it keeps per project: the cache, mirror, spec-index, picture and sound volumes,
and the forge containers' own files. A project holding more than an equal share
among the projects that hold at least 1 GiB SHALL be named in a desktop
notification with its size and its largest folder.

- It SHALL only warn. It SHALL NOT refuse or delay a forge start, and SHALL
  delete nothing.
- It SHALL count nothing while space is not short, and keep a count 30 minutes.
- One project alone SHALL get no share warning. It is told that the disk is
  short once free space is under the reserve.
- The same warning SHALL be shown at most once a day.

@trace spec:disk-usage-detection, order:3124-4qie

#### Scenario: One project nearly fills a shared drive

- **WHEN** space is short and one of three projects holds most of it
- **THEN** a notification names that project, its size and its largest folder
- **AND** its forge starts like the others

## Sources of Truth

- `cheatsheets/build/podman-image-management.md` - Podman image inspection and pruning
- `cheatsheets/runtime/podman.md` - Podman runtime operations
- `cheatsheets/runtime/wsl2-disk-elasticity.md` - Disk growth and reclamation context

