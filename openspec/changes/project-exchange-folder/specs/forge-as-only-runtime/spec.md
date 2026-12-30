## MODIFIED Requirements

### Requirement: Mount Categories Are Exhaustive

Mount sources passed to a forge container MUST belong to exactly one of these
categories:

1. **Canonical project workspace** — the directory the user selected as the
   project root, mounted at `/home/forge/src/<project>`.
2. **CA cert directory** — the ephemeral certs dir produced by
   `ensure_enclave_for_project`, mounted read-only.
3. **`tmpfs`** — declared via `--tmpfs` for ephemeral storage inside the
   container.
4. **`mktemp -d` tempdir** — a fresh, per-launch host tempdir for control
   sockets or short-lived state, cleaned up on container exit.
5. **Project exchange folder** — the project's hub and output folder that
   Tillandsias creates, mounted under `/exchange`. A folder the user picked
   appears inside the hub, read-only (`project-exchange-folder`).

The user's `$HOME` (or any subdirectory thereof other than the canonical
project workspace, the certs dir and the exchange folder) MUST NEVER be
bind-mounted into the forge. Host config (`~/.config`), host caches
(`~/.cache`), and host secrets stores MUST be unreachable from inside the forge.

#### Scenario: Bind-mount audit of a forge launch

- **WHEN** the launcher constructs `ContainerSpec` for any forge mode
- **THEN** every `-v`/`--mount`/`--tmpfs` argument MUST resolve to one of
  the five categories above
- **AND** no path under the user's `$HOME` outside the project workspace and
  the exchange folder MUST appear as a bind-mount source
- **AND** host-mounted project launches MUST set
  `TILLANDSIAS_PROJECT_HOST_MOUNT=1`
- **AND** forge entrypoints MUST treat that mount as authoritative project
  state and MUST NOT remove or clone over `/home/forge/src/<project>`
- **AND** the `launch_forge_agent_does_not_mount_user_home` regression test
  MUST hold
