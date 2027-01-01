# Design — project exchange folder (3119-xdrv)

## Measured on macuahuitl, podman 6.2.1 rootless, 2026-12-29

With the options a forge really has, `--userns=keep-id` included. A first round
without it gave wrong ownership results; those are withdrawn.

| Question | Result |
|---|---|
| Attach to a running container without root | Works: a shared hub in podman's mount namespace, given to the container `rslave` |
| Make it read-only after attaching | Does NOT reach the container. Prepare a read-only mount first, then attach that |
| Forge user writes to a folder attached writable | Works: the forge user IS the host user (uid 1000 to 1000) |
| Write to a folder attached read-only | Refused for the forge user and for container root |
| A result the forge sets to mode 600 | The user can read it: same owner |
| Write to `/exchange` itself (hub read-only, output mounted inside it) | Refused |
| Detach while a file is open | `target is busy` |

So only the mount protects the picked folder. Nothing about ownership does.

## Decisions

- **D1 One pair per project.** A hub shared by all forges would let one project read
  or damage another's files. The user may pick the same folder for two projects.
- **D2 Output is local.** Local disk keeps renders fast and a missing drive cannot
  stop one. The tray copies on.
- **D3 The hub is read-only in the forge** and output is mounted inside it, so
  nothing can be written beside the two folders.
- **D4 "Saved" has one meaning.** The copy was flushed to the destination, read back,
  its sha256 matched, and it was renamed into place. Anything less says so.
- **D5 Names by content.** On the drive: `tillandsias/<project>/objects/<sha256>`.
  The project's Git holds the manifest. No links or owners are relied on.
- **D6 Only the user chooses.** An agent may ask for a folder. It cannot name one.
- **D7 A busy input is reported,** with the choice to wait or detach anyway.
- **D8 The choice is remembered by drive identity and path,** not path alone, so a
  different drive at the same place is not attached silently.

## Risks

- The mounts end when podman's namespace ends (reboot, `podman system migrate`).
  The tray attaches again at start and at forge launch. A forge started before the
  current hub mount needs a relaunch to see later folders; the command says so.
- An output folder can fill the disk. It has a limit, and a copy that is not yet
  saved elsewhere is never deleted to make room.
