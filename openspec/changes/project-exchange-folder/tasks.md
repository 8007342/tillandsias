# Tasks — project-exchange-folder (3119-xdrv)

## Slice 1 — the folders on Linux
- [x] Hub, attach, detach and status, with folder rules
- [x] Both mounts in every working forge launch; the mount audit test names them
- [x] A command to attach, detach and show status
- [x] Live test by hand (macuahuitl, 2026-12-29): attach to a running container, read, refused write as forge user and root, swap, busy detach
- [ ] The same live test as a repeatable fixture

## Slice 2 — the tray
- [ ] "Share a folder…" in the project menu, through the desktop portal
- [ ] Remember the choice by drive identity; attach again at start and launch
- [ ] Say plainly when the drive is absent or busy

## Slice 3 — results
- [ ] Collect finished results: hash, copy, read back, rename, record
- [ ] Size limit that never deletes an unsaved result
- [ ] The same mounts in the studio and Blender containers

## Slice 4 — other systems
- [ ] Probe on a Mac: change the shared folder of a running guest
- [ ] Probe on Windows: mount one chosen folder read-only
